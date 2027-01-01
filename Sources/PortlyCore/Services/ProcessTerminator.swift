import Foundation
#if canImport(Darwin)
import Darwin
#endif

/// SIGTERM with a deadline.
///
/// Restart used to SIGTERM and relaunch after a fixed 0.5s. A dev server that takes
/// longer to shut down gracefully (Next.js, anything draining connections) still held
/// the port, so the new copy failed with EADDRINUSE -- or, worse, Vite quietly moved
/// to 5174. This waits for the process to really be gone, escalating to SIGKILL if
/// it ignores the polite request.
public enum ProcessTerminator {

    /// Whether `pid` is a live (non-zombie) process. A zombie has already released
    /// its sockets; it's only waiting for its parent to reap it.
    public static func isAlive(_ pid: Int32) -> Bool {
        guard kill(pid, 0) == 0 || errno == EPERM else { return false }
        var info = proc_bsdinfo()
        let size = Int32(MemoryLayout<proc_bsdinfo>.size)
        guard proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &info, size) == size else {
            // Can't inspect it (another user's process); kill(0) said it exists.
            return true
        }
        return info.pbi_status != UInt32(SZOMB)
    }

    /// When the process started, to the microsecond -- unlike a pid, this can't be
    /// reused, so a stored (pid, startTime) pair identifies one specific process.
    /// Actions triggered long after the fact (a notification button) check it
    /// before signalling anything.
    public static func startTime(of pid: Int32) -> TimeInterval? {
        var info = proc_bsdinfo()
        let size = Int32(MemoryLayout<proc_bsdinfo>.size)
        guard proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &info, size) == size else { return nil }
        return TimeInterval(info.pbi_start_tvsec) + TimeInterval(info.pbi_start_tvusec) / 1_000_000
    }

    /// Whether `pid` is still the process that started at `startTime`.
    public static func isSameProcess(_ pid: Int32, startedAt startTime: TimeInterval) -> Bool {
        guard let current = self.startTime(of: pid) else { return false }
        return abs(current - startTime) < 0.001
    }

    /// One specific process, identified when the value is created. macOS can give a
    /// pid to a new process as soon as the old one exits, so after waiting on a pid
    /// "something is alive there" doesn't mean it's still the process we meant.
    public struct Target: Sendable {
        public let pid: Int32
        let wasAlive: Bool
        /// Nil for a process we can't inspect (another user's).
        let startTime: TimeInterval?

        public init(_ pid: Int32) {
            self.init(pid: pid, wasAlive: isAlive(pid), startTime: ProcessTerminator.startTime(of: pid))
        }

        init(pid: Int32, wasAlive: Bool, startTime: TimeInterval?) {
            self.pid = pid
            self.wasAlive = wasAlive
            self.startTime = startTime
        }

        /// False once the process has exited, even if its pid now belongs to another.
        public var isRunning: Bool {
            guard wasAlive, isAlive(pid) else { return false }
            // A process in the middle of exiting can't be inspected either, and may not
            // have let go of its port yet, so "unreadable" still counts as running.
            guard let startTime, let current = ProcessTerminator.startTime(of: pid) else { return true }
            return abs(current - startTime) < 0.001
        }
    }

    /// Polls until every pid has exited or `timeout` passes. True when all are gone.
    public static func waitForExit(
        _ pids: [Int32],
        timeout: TimeInterval,
        pollInterval: TimeInterval = 0.05
    ) async -> Bool {
        await waitForExit(pids.map { Target($0) }, timeout: timeout, pollInterval: pollInterval)
    }

    public static func waitForExit(
        _ targets: [Target],
        timeout: TimeInterval,
        pollInterval: TimeInterval = 0.05
    ) async -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while true {
            if !targets.contains(where: \.isRunning) { return true }
            if Date() >= deadline { return false }
            try? await Task.sleep(nanoseconds: UInt64(pollInterval * 1_000_000_000))
        }
    }

    public enum Outcome: Sendable, Equatable {
        /// Every process exited after SIGTERM.
        case terminated
        /// At least one ignored SIGTERM past the grace period and was SIGKILLed.
        case killed
        /// Something survived even SIGKILL (e.g. stuck in uninterruptible I/O, or not ours to signal).
        case survived
    }

    /// SIGTERM, wait up to `grace`, then SIGKILL whatever is left (when `escalate`).
    public static func terminate(
        _ pids: [Int32],
        grace: TimeInterval = 5,
        escalate: Bool = true
    ) async -> Outcome {
        await terminate(Set(pids).map { Target($0) }, grace: grace, escalate: escalate)
    }

    static func terminate(_ targets: [Target], grace: TimeInterval, escalate: Bool) async -> Outcome {
        for target in targets where target.isRunning { kill(target.pid, SIGTERM) }
        if await waitForExit(targets, timeout: grace) { return .terminated }
        guard escalate else { return .survived }

        // Checked again right before the signal: SIGKILL gives no chance to clean up,
        // so it must never reach a process that merely inherited the pid.
        let stubborn = targets.filter(\.isRunning)
        for target in stubborn where target.isRunning { kill(target.pid, SIGKILL) }
        return await waitForExit(stubborn, timeout: 2) ? .killed : .survived
    }

    /// Blocking variant for the synchronous CLI.
    public static func terminateBlocking(
        _ pids: [Int32],
        grace: TimeInterval = 5,
        escalate: Bool = true
    ) -> Outcome {
        let semaphore = DispatchSemaphore(value: 0)
        let box = OutcomeBox()
        Task.detached {
            box.value = await terminate(pids, grace: grace, escalate: escalate)
            semaphore.signal()
        }
        semaphore.wait()
        return box.value
    }

    private final class OutcomeBox: @unchecked Sendable {
        var value: Outcome = .survived
    }
}
