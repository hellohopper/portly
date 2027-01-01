import PortlyCore
import Foundation
import Combine
import AppKit

@MainActor
final class PortStore: ObservableObject {
    let history = HistoryStore()

    @Published private(set) var ports: [PortInfo] = []
    /// The last scan before the ignore filter -- needed wherever "is this port taken?"
    /// must reflect reality rather than what the user chose to hide.
    private(set) var unfilteredPorts: [PortInfo] = []
    @Published private(set) var pinnedPorts: Set<Int> = Defaults.intSet(PortStore.pinnedPortsDefaultsKey)

    private var timer: Timer?
    /// The panel is closed the vast majority of the time, and a hidden list doesn't
    /// need second-by-second freshness -- but notifications and idle tracking still
    /// need *some* cadence, so back off rather than stopping.
    private static let visiblePollInterval: TimeInterval = 2.0
    private static let hiddenPollInterval: TimeInterval = 15.0
    private var pollInterval: TimeInterval = PortStore.hiddenPollInterval
    static let pinnedPortsDefaultsKey = "pinnedPorts"
    private var hasCompletedInitialScan = false
    /// Guards against overlapping scans (the 2s timer and user actions like kill/ignore
    /// each trigger their own refresh) applying results out of completion order -- only
    /// the most-recently-started scan's results are allowed to land.
    private var refreshGeneration = 0

    /// Git/project context rarely changes for the lifetime of a process, so cache it per pid
    /// instead of re-resolving (which shells out to lsof + reads files) on every poll.
    private var projectContextCache: [Int32: PortEnricher.ProjectContext] = [:]
    /// Set when a refresh is triggered by an ignore-list edit: the resulting diff is an
    /// artifact of the filter changing, not of ports actually opening or closing.
    private var suppressDiffNotificationsOnce = false

    @Published var ignoredProcessNames: Set<String> = Defaults.stringSet(PortStore.ignoredProcessNamesDefaultsKey)
    @Published var portLabels: [Int: String] = Defaults.intKeyedStrings(PortStore.portLabelsDefaultsKey)
    @Published var proxyNames: [Int: String] = Defaults.intKeyedStrings(PortStore.proxyNamesDefaultsKey)
    @Published var isLocalhostProxyEnabled: Bool = Defaults.bool(PortStore.proxyEnabledDefaultsKey) {
        didSet {
            guard isLocalhostProxyEnabled != oldValue else { return }
            Defaults.set(isLocalhostProxyEnabled, for: Self.proxyEnabledDefaultsKey)
            if isLocalhostProxyEnabled {
                startLocalhostProxy()
            } else {
                proxyStartupError = nil
                LocalhostProxyServer.shared.stop()
            }
        }
    }
    /// Set when the proxy listener fails to bind (e.g. port 7777 already in use by
    /// something else) so Settings can tell the user instead of it silently doing nothing.
    @Published private(set) var proxyStartupError: String?
    @Published var hasAlert: Bool = false
    @Published private(set) var searchFocusRequestID = UUID()
    /// port -> latest health probe result (absent = not an HTTP server).
    @Published private(set) var healthResults: [Int: HealthChecker.Health] = [:]
    /// Merged `.portly.json` config from every project in the current scan.
    @Published private(set) var projectConfig = ProjectConfigResolver.Config()
    /// Ports a project declared but that nothing is listening on, or that a *different*
    /// project currently holds -- the "yesterday's server still owns 3000" case.
    @Published private(set) var portConflicts: [PortConflict] = []
    /// port -> label contributed by a project's .portly.json; user labels take precedence.
    @Published private(set) var projectConfigLabels: [Int: String] = [:]

    /// The label to show for a port: the user's manual label wins over .portly.json.
    func effectiveLabel(for port: Int) -> String? {
        PortLabelResolver.effectiveLabel(for: port, manual: portLabels, fromConfig: projectConfigLabels)
    }

    /// Whether a row survives the search field, labels included.
    func matchesSearch(_ info: PortInfo, needle: String) -> Bool {
        PortLabelResolver.matches(info, needle: needle, manual: portLabels, fromConfig: projectConfigLabels)
    }

    static let ignoredProcessNamesDefaultsKey = "ignoredProcessNames"
    static let portLabelsDefaultsKey = "portLabels"
    static let proxyNamesDefaultsKey = "localhostProxyNames"
    static let proxyEnabledDefaultsKey = "localhostProxyEnabled"

    func start() {
        // Resolving the user's PATH asks a login shell, which can take a moment --
        // do it now, off the main thread, rather than on the first Restart click.
        Task.detached(priority: .utility) { _ = ExecutableResolver.searchPath }
        NetworkThroughputResolver.shared.start()
        if isLocalhostProxyEnabled {
            startLocalhostProxy()
        }
        refresh()
        restartTimer()
    }

    private func restartTimer() {
        timer?.invalidate()
        timer = Timer.scheduledTimer(withTimeInterval: pollInterval, repeats: true) { [weak self] _ in
            Task { @MainActor in
                self?.refresh()
            }
        }
    }

    /// Called when the menu bar panel opens or closes.
    func setPanelVisible(_ isVisible: Bool) {
        let interval = isVisible ? Self.visiblePollInterval : Self.hiddenPollInterval
        guard interval != pollInterval else { return }
        pollInterval = interval
        if isVisible { refresh() }
        // nettop exits on its own occasionally; opening the panel is a natural point
        // to notice and bring throughput sampling back.
        if NetworkThroughputResolver.shared.needsRestart {
            NetworkThroughputResolver.shared.start()
        }
        restartTimer()
    }

    func stop() {
        timer?.invalidate()
        timer = nil
        NetworkThroughputResolver.shared.stop()
        LocalhostProxyServer.shared.stop()
    }

    func refresh() {
        refreshGeneration += 1
        let generation = refreshGeneration

        Task.detached { [weak self] in
            let scanned = PortScanner.scan().sorted { $0.port < $1.port }
            guard let self else { return }

            // Read the cache once, rather than hopping to the main actor per port.
            let contextCache = await MainActor.run { self.projectContextCache }
            let result = await PortEnricher.enrich(scanned, contextCache: contextCache)

            let allEnriched = result.ports
            let finalConfigLabels = result.projectConfigLabels
            let finalConfig = result.projectConfig
            let finalConfigsByRoot = result.configsByProjectRoot
            let finalRootByPort = result.projectRootByPort
            let newContexts = result.contextCache
            await MainActor.run {
                // A newer refresh already started (and may have already landed its
                // results) -- applying this older, slower one now would go backwards.
                guard generation == self.refreshGeneration else { return }

                self.projectContextCache = newContexts

                let allEnriched = self.attachMemoryHistory(allEnriched)
                let finalEnriched = allEnriched.filter {
                    !self.ignoredProcessNames.contains($0.processName.lowercased())
                }

                // Diff against the *unfiltered* previous list, filtered the same way it
                // is now: otherwise adding a name to the ignore list reads as "those
                // ports all closed" (bogus history) and removing it reads as "brand new
                // ports" (a burst of notifications for servers running for hours).
                if self.hasCompletedInitialScan {
                    let diff = PortDiffer.diff(old: self.ports, new: finalEnriched, pinned: self.pinnedPorts)
                    if self.suppressDiffNotificationsOnce {
                        self.suppressDiffNotificationsOnce = false
                    } else {
                        self.history.record(
                            opened: diff.newPorts,
                            closed: diff.closedPorts,
                            replaced: diff.replacedPorts
                        )
                        diff.newPorts.forEach(NotificationManager.notifyNewPort)
                        // A pinned port that vanished because its process was just added to
                        // the ignore list didn't actually die -- don't alert on those.
                        let trulyDead = diff.deadPinnedPorts.filter {
                            !self.ignoredProcessNames.contains($0.processName.lowercased())
                        }
                        if !trulyDead.isEmpty {
                            trulyDead.forEach(NotificationManager.notifyPinnedPortDied)
                            self.hasAlert = true
                        }
                    }
                }
                self.hasCompletedInitialScan = true

                self.ports = finalEnriched
                self.unfilteredPorts = allEnriched
                self.projectConfigLabels = finalConfigLabels
                self.projectConfig = finalConfig
                self.portConflicts = PortConflictDetector.conflicts(
                    configsByProjectRoot: finalConfigsByRoot,
                    projectRootByPort: finalRootByPort,
                    ports: finalEnriched
                )

                self.refreshHealthStatuses(for: finalEnriched)
                self.syncProxyRoutes()
                self.trackIdlePorts(finalEnriched)
            }
        }
    }

    // MARK: - Memory trend

    private var memoryTrend = MemoryTrend()

    /// Records this scan's resident memory per process and hands each row its
    /// history, so a slowly leaking dev server shows as a rising line.
    private func attachMemoryHistory(_ ports: [PortInfo]) -> [PortInfo] {
        var readings: [Int32: UInt64] = [:]
        for info in ports {
            if let bytes = info.residentBytes { readings[info.pid] = bytes }
        }
        memoryTrend.record(readings)
        return ports.map { info in
            var info = info
            info.memoryHistory = memoryTrend.history(for: info.pid)
            return info
        }
    }

    // MARK: - Idle port alerts

    @Published var isIdlePortAlertsEnabled: Bool = Defaults.bool(PortStore.idleAlertsEnabledDefaultsKey) {
        didSet {
            guard isIdlePortAlertsEnabled != oldValue else { return }
            Defaults.set(isIdlePortAlertsEnabled, for: Self.idleAlertsEnabledDefaultsKey)
            if !isIdlePortAlertsEnabled {
                idleState = IdlePortTracker.Snapshot()
            }
        }
    }
    /// Only consulted while `isIdlePortAlertsEnabled` is also on -- a separate toggle
    /// so turning on notifications never silently starts killing processes too.
    @Published var isIdlePortAutoKillEnabled: Bool = Defaults.bool(PortStore.idleAutoKillEnabledDefaultsKey) {
        didSet {
            guard isIdlePortAutoKillEnabled != oldValue else { return }
            Defaults.set(isIdlePortAutoKillEnabled, for: Self.idleAutoKillEnabledDefaultsKey)
        }
    }

    /// Off by default: the menu bar is contested real estate, so showing more than
    /// the icon has to be asked for.
    @Published var showsPinnedStatusInMenuBar: Bool = Defaults.bool(PortStore.menuBarStatusDefaultsKey) {
        didSet {
            guard showsPinnedStatusInMenuBar != oldValue else { return }
            Defaults.set(showsPinnedStatusInMenuBar, for: Self.menuBarStatusDefaultsKey)
        }
    }
    static let menuBarStatusDefaultsKey = "showsPinnedStatusInMenuBar"

    /// Worst health across pinned ports, for the menu bar icon: nil when nothing is
    /// pinned or nothing has been probed yet.
    var pinnedHealthSummary: HealthChecker.Category? {
        let categories = pinnedPorts.compactMap { healthResults[$0]?.category }
        guard !categories.isEmpty else { return nil }
        if categories.contains(.failing) { return .failing }
        if categories.contains(.warning) { return .warning }
        if categories.contains(.slow) { return .slow }
        return .healthy
    }

    /// Off by default, same reasoning as `showsPinnedStatusInMenuBar`: the menu bar
    /// icon is the one thing every user sees whether they asked for it or not.
    @Published var showsResourceSummaryInMenuBar: Bool = Defaults.bool(PortStore.menuBarResourceSummaryDefaultsKey) {
        didSet {
            guard showsResourceSummaryInMenuBar != oldValue else { return }
            Defaults.set(showsResourceSummaryInMenuBar, for: Self.menuBarResourceSummaryDefaultsKey)
        }
    }
    static let menuBarResourceSummaryDefaultsKey = "showsResourceSummaryInMenuBar"

    /// Combined CPU/MEM across every tracked port, for an at-a-glance "is something
    /// eating my machine" without opening the panel. nil until the first poll with
    /// process metrics has landed.
    var resourceSummary: (cpuPercent: Double, memPercent: Double)? {
        // Rows are per port, but CPU/MEM are per process: a server listening on three
        // ports must be counted once, not three times.
        var seenPids = Set<Int32>()
        let samples = ports.compactMap { info -> (Double, Double)? in
            guard seenPids.insert(info.pid).inserted,
                  let cpu = info.cpuPercent, let mem = info.memPercent else { return nil }
            return (cpu, mem)
        }
        guard !samples.isEmpty else { return nil }
        return (samples.reduce(0) { $0 + $1.0 }, samples.reduce(0) { $0 + $1.1 })
    }

    static let idleAlertsEnabledDefaultsKey = "idlePortAlertsEnabled"
    static let idleAutoKillEnabledDefaultsKey = "idlePortAutoKillEnabled"
    private let idleTracker = IdlePortTracker()
    private var idleState = IdlePortTracker.Snapshot()

    private func trackIdlePorts(_ ports: [PortInfo]) {
        guard isIdlePortAlertsEnabled else { return }
        let result = idleTracker.advance(
            ports: ports,
            // Monotonic, so a sleep/wake cycle can't be mistaken for hours of silence.
            now: ProcessInfo.processInfo.systemUptime,
            hasThroughputData: NetworkThroughputResolver.shared.hasSamples,
            state: idleState
        )
        idleState = result.state

        for info in result.idle {
            if isIdlePortAutoKillEnabled {
                NotificationManager.notifyIdlePortKilled(info)
                kill(info)
            } else {
                NotificationManager.notifyIdlePort(info)
            }
        }
    }


    /// Probes run concurrently with the 2s poll, so without a generation guard a slow
    /// probe can resume after a newer one and overwrite fresher results -- which then
    /// re-fires the same regression alert on the next comparison.
    private var healthGeneration = 0

    private func refreshHealthStatuses(for ports: [PortInfo]) {
        let tcpPorts = ports.filter(\.isTCP).map(\.port)
        // Per-port probe targets: a project can point at its real health endpoint
        // instead of "/", and mark ports it serves over TLS.
        var targets: [Int: HealthChecker.Target] = [:]
        for port in tcpPorts {
            let target = projectConfig.healthTarget(for: port)
            if target != .default { targets[port] = target }
        }

        // Databases and other wire-protocol services never answer HTTP; probe those
        // with a raw TCP handshake instead of burning the HTTP timeout on them.
        let tcpOnlyLabels: Set<String> = ["Postgres", "Redis", "MySQL", "MongoDB"]
        let tcpOnlyPorts = Set(ports.filter { tcpOnlyLabels.contains($0.frameworkLabel ?? "") }.map(\.port))

        healthGeneration += 1
        let generation = healthGeneration
        Task {
            let newResults = await HealthChecker.shared.health(
                for: tcpPorts, targets: targets, tcpOnlyPorts: tcpOnlyPorts
            )
            guard generation == healthGeneration else { return }

            let regressed = HealthRegressionDetector.regressions(
                old: healthResults.compactMapValues(\.statusCode),
                new: newResults.compactMapValues(\.statusCode),
                pinned: pinnedPorts
            )
            healthResults = newResults
            for port in regressed {
                guard let info = ports.first(where: { $0.port == port }),
                      let result = newResults[port],
                      let statusCode = result.statusCode else { continue }
                NotificationManager.notifyHealthRegression(info, statusCode: statusCode)
            }
        }
    }

    func clearAlert() {
        hasAlert = false
    }

    /// A port from the common dev-server ranges (3000s/5000s/8000s) that nothing is
    /// currently listening on. Excludes ports held by *ignored* processes too --
    /// `ports` is the filtered list, so suggesting from it alone would happily hand
    /// back a port that a hidden process (commonly a Docker forward) already owns.
    func suggestFreePort() -> Int? {
        FreePortFinder.suggest(excluding: Set(unfilteredPorts.map(\.port)))
    }

    typealias ExportableProject = ProjectConfigExporter.Project

    /// Projects among the currently-listed ports that have at least one manual label,
    /// grouped by git root -- candidates to write/update a team-shared `.portly.json` for.
    func exportableProjects() -> [ExportableProject] {
        ProjectConfigExporter.exportableProjects(ports: ports, manualLabels: portLabels)
    }

    @discardableResult
    func exportProjectConfig(_ project: ExportableProject) -> URL? {
        ProjectConfigExporter.write(project)
    }

    /// Bumped each time the menu bar panel opens, so the view can refocus the
    /// search field even though it's the same SwiftUI hierarchy being re-shown
    /// (the popover's content view isn't recreated on each show).
    func requestSearchFocus() {
        searchFocusRequestID = UUID()
    }

    func kill(_ info: PortInfo) {
        kill([info])
    }

    func kill(_ infos: [PortInfo]) {
        // A Docker-forwarded port's pid is `com.docker.backend`, the host-side
        // forwarder shared by *every* container -- SIGTERMing it would either do
        // nothing visible or take down all Docker port forwarding, never the one
        // container the user meant. Route those through the daemon instead.
        let (containerised, native) = infos.reduce(into: ([String](), [PortInfo]())) { result, info in
            if info.isDockerManaged, let name = info.dockerContainerName {
                result.0.append(name)
            } else {
                result.1.append(info)
            }
        }

        watchForStalledExit(native)
        terminate(native.map(\.pid))

        guard !containerised.isEmpty else { return }
        Task {
            for name in Set(containerised) {
                _ = await DockerContainerResolver.shared.stop(containerName: name)
            }
            refresh()
        }
    }

    /// Kills the process together with its wrapper ancestors (e.g. the `npm run dev`
    /// that spawned the `node` server), outermost first so nothing respawns the leaf.
    func killTree(_ info: PortInfo) {
        watchForStalledExit([info])
        terminate(info.ancestry.reversed().map(\.pid) + [info.pid])
    }

    /// SIGKILL, for a process that ignored SIGTERM. Docker rows still go through the
    /// daemon -- SIGKILLing the shared forwarder is even worse than SIGTERMing it.
    func forceKill(_ info: PortInfo) {
        if info.isDockerManaged {
            kill(info)
            return
        }
        Darwin.kill(info.pid, SIGKILL)
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) { [weak self] in
            self?.refresh()
        }
    }

    /// Five seconds after a SIGTERM, anything still alive gets a notification
    /// offering a force kill -- otherwise a wedged server just silently stays put
    /// and the row keeps reappearing. Call it before signalling, while each pid still
    /// belongs to the process being stopped.
    private func watchForStalledExit(_ infos: [PortInfo]) {
        let byPid = Dictionary(infos.map { ($0.pid, $0) }, uniquingKeysWith: { first, _ in first })
        guard !byPid.isEmpty else { return }
        let targets = byPid.keys.map { ProcessTerminator.Target($0) }
        Task {
            if await ProcessTerminator.waitForExit(targets, timeout: 5) { return }
            for target in targets where target.isRunning {
                if let info = byPid[target.pid] { NotificationManager.notifyKillStalled(info) }
            }
        }
    }

    /// Restarts every distinct process among `infos` -- a project's "Restart all".
    /// One server listening on two ports is still one restart.
    func restartAll(_ infos: [PortInfo]) {
        var seen = Set<Int32>()
        for info in infos where seen.insert(info.pid).inserted {
            restart(info)
        }
    }

    private func terminate(_ pids: [Int32]) {
        guard !pids.isEmpty else { return }
        for pid in pids {
            Darwin.kill(pid, SIGTERM)
        }
        // Give the processes a moment to exit, then refresh.
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) { [weak self] in
            self?.refresh()
        }
    }

    /// Kills the process and relaunches its exact command line in the same working
    /// directory. Useful for bouncing a dev server without retyping the run command.
    func restart(_ info: PortInfo) {
        if info.isDockerManaged, let containerName = info.dockerContainerName {
            Task {
                _ = await DockerContainerResolver.shared.restart(containerName: containerName)
                refresh()
            }
            return
        }

        guard let commandLine = info.commandLine else { return }
        let workingDirectory = info.workingDirectory

        // Relaunching while the old process still holds the port just fails with
        // EADDRINUSE (or makes Vite drift to 5174), so wait for it to really exit.
        Task {
            let outcome = await ProcessTerminator.terminate([info.pid])
            guard outcome != .survived else {
                NotificationManager.notifyRestartBlocked(info)
                refresh()
                return
            }
            let logName = NotificationManager.launchLogName(
                project: info.projectName, process: info.processName, port: info.port
            )
            if !ProcessLauncher.launch(commandLine: commandLine, workingDirectory: workingDirectory, logName: logName) {
                NotificationManager.notifyLaunchFailed(commandLine: commandLine)
            }
            try? await Task.sleep(nanoseconds: 500_000_000)
            refresh()
        }
    }

    /// Starts a port that has already closed, from what history recorded about it.
    /// `restart` can't do this: it needs a live process to read the command line from.
    @discardableResult
    func relaunch(_ event: HistoryStore.Event) -> Bool {
        guard let commandLine = event.commandLine else { return false }
        let launched = ProcessLauncher.launch(
            commandLine: commandLine,
            workingDirectory: event.workingDirectory,
            logName: NotificationManager.launchLogName(
                project: event.projectName, process: event.processName, port: event.port
            )
        )
        if launched {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { [weak self] in
                self?.refresh()
            }
        } else {
            NotificationManager.notifyLaunchFailed(commandLine: commandLine)
        }
        return launched
    }

    func ignoreProcessName(_ processName: String) {
        ignoredProcessNames.insert(processName.lowercased())
        Defaults.set(ignoredProcessNames, for: Self.ignoredProcessNamesDefaultsKey)
        // Hiding rows needs no rescan: the answer is already in `unfilteredPorts`, and
        // re-running the whole pipeline just to drop rows is wasted work. Reapplying
        // the filter locally also avoids a diff that reads as "those ports closed".
        applyIgnoreFilter()
    }

    func unignoreProcessName(_ processName: String) {
        ignoredProcessNames.remove(processName.lowercased())
        Defaults.set(ignoredProcessNames, for: Self.ignoredProcessNamesDefaultsKey)
        // Un-hiding can reveal ports the last scan didn't retain details for, so this
        // direction does need fresh data -- but the reappearing rows have been running
        // all along and must not be announced as new.
        suppressDiffNotificationsOnce = true
        refresh()
    }

    /// Re-derives the visible list from the last scan, without rescanning.
    private func applyIgnoreFilter() {
        ports = unfilteredPorts.filter { !ignoredProcessNames.contains($0.processName.lowercased()) }
        syncProxyRoutes()
    }


    func setLabel(_ label: String, for port: Int) {
        let trimmed = label.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty {
            portLabels.removeValue(forKey: port)
        } else {
            portLabels[port] = trimmed
        }
        Defaults.set(portLabels, for: Self.portLabelsDefaultsKey)
    }


    enum ProxyNameError: Equatable {
        case invalid
        case alreadyUsed(port: Int)
    }

    /// Sets (or, if `name` is empty, clears) the `.localhost` proxy name for a port.
    /// Rejects anything that isn't a valid DNS label, and anything already claimed by
    /// another port -- two ports sharing a name would leave which server
    /// `name.localhost` reaches down to dictionary ordering, flipping between refreshes.
    @discardableResult
    func setProxyName(_ name: String, for port: Int) -> ProxyNameError? {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if trimmed.isEmpty {
            proxyNames.removeValue(forKey: port)
        } else {
            guard LocalhostProxyServer.isValidName(trimmed) else { return .invalid }
            if let conflicting = proxyNames.first(where: { $0.value == trimmed && $0.key != port }) {
                return .alreadyUsed(port: conflicting.key)
            }
            proxyNames[port] = trimmed
        }
        Defaults.set(proxyNames, for: Self.proxyNamesDefaultsKey)
        syncProxyRoutes()
        return nil
    }


    private func startLocalhostProxy() {
        LocalhostProxyServer.shared.onStateChange = { [weak self] state in
            Task { @MainActor in
                guard let self else { return }
                switch state {
                case .failed(let message):
                    self.proxyStartupError = message
                case .listening:
                    self.proxyStartupError = nil
                case .stopped:
                    break
                }
            }
        }
        LocalhostProxyServer.shared.start()
        syncProxyRoutes()
    }

    /// Pushes the current name -> port table to the proxy, dropping any name whose
    /// port isn't actually listening over TCP right now (a dead mapping would just
    /// dead-end the connection, but skipping it lets a *new* process on that name
    /// take over cleanly instead of racing a stale entry).
    private func syncProxyRoutes() {
        guard isLocalhostProxyEnabled else { return }
        LocalhostProxyServer.shared.updateRoutes(
            LocalhostProxyServer.routes(names: proxyNames, livePorts: ports)
        )
    }

    // MARK: - Notification actions

    func perform(_ action: NotificationAction) {
        switch action {
        case .openInBrowser(let port):
            openInBrowser(port: port)
        case .kill(let ref):
            if let info = liveProcess(ref) { kill(info) }
        case .forceKill(let ref):
            if let info = liveProcess(ref) { forceKill(info) }
        case .restart(let ref):
            if let info = liveProcess(ref) { restart(info) }
        case .relaunch(let commandLine, let workingDirectory, let logName):
            // A relaunch into a port something else has since claimed would just fail.
            if ProcessLauncher.launch(commandLine: commandLine, workingDirectory: workingDirectory, logName: logName) {
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { [weak self] in
                    self?.refresh()
                }
            } else {
                NotificationManager.notifyLaunchFailed(commandLine: commandLine)
            }
        }
    }

    /// The row a notification referred to, if that exact process is still running.
    /// A reused pid (different start time) is a different process and is left alone.
    private func liveProcess(_ ref: ProcessRef) -> PortInfo? {
        if let startTime = ref.startTime, !ProcessTerminator.isSameProcess(ref.pid, startedAt: startTime) {
            return nil
        }
        return unfilteredPorts.first { $0.pid == ref.pid && $0.port == ref.port }
    }

    func openInBrowser(port: Int) {
        guard let url = URL(string: "http://localhost:\(port)") else { return }
        NSWorkspace.shared.open(url)
    }

    // MARK: - portly:// links

    /// Off by default: any web page can try to open a portly:// link, so killing or
    /// restarting through one asks first unless the user opted out.
    @Published var trustsURLSchemeActions: Bool = Defaults.bool(PortStore.trustsURLSchemeDefaultsKey) {
        didSet {
            guard trustsURLSchemeActions != oldValue else { return }
            Defaults.set(trustsURLSchemeActions, for: Self.trustsURLSchemeDefaultsKey)
        }
    }
    static let trustsURLSchemeDefaultsKey = "trustsURLSchemeActions"

    /// Text a `portly://show?search=` link asked the panel to search for.
    @Published private(set) var pendingSearch: String?

    func consumePendingSearch() -> String? {
        defer { pendingSearch = nil }
        return pendingSearch
    }

    /// Carries out a link that's already been confirmed where needed. Returns false
    /// when nothing is listening on the port it names.
    @discardableResult
    func perform(_ command: PortlyURLCommand) -> Bool {
        if case .show(let search) = command {
            pendingSearch = search
            return true
        }
        guard let port = command.port else { return false }
        // Prefer the TCP listener: that's the one a URL, restart or kill means.
        let matches = unfilteredPorts.filter { $0.port == port }.sorted { $0.isTCP && !$1.isTCP }
        switch command {
        case .show:
            return true
        case .open:
            openInBrowser(port: port)
            return true
        case .copy:
            let pasteboard = NSPasteboard.general
            pasteboard.clearContents()
            pasteboard.setString("http://localhost:\(port)", forType: .string)
            return true
        case .pin:
            if !pinnedPorts.contains(port) { togglePin(port) }
            return true
        case .unpin:
            if pinnedPorts.contains(port) { togglePin(port) }
            return true
        case .kill:
            guard !matches.isEmpty else { return false }
            kill(matches)
            return true
        case .forceKill:
            guard !matches.isEmpty else { return false }
            matches.forEach(forceKill)
            return true
        case .restart:
            guard let target = matches.first else { return false }
            restart(target)
            return true
        }
    }

    func togglePin(_ port: Int) {
        if pinnedPorts.contains(port) {
            pinnedPorts.remove(port)
        } else {
            pinnedPorts.insert(port)
        }
        Defaults.set(pinnedPorts, for: Self.pinnedPortsDefaultsKey)
    }


}
