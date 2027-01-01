# Changelog

All notable changes to Portly are documented here. Format loosely follows
[Keep a Changelog](https://keepachangelog.com/).

## [Unreleased]

### Fixed
- **A force-kill could hit the wrong process** if the one being stopped exited during the wait and macOS gave its pid to a new process. Restart, `portly kill --force` and the "still running" notification now also check the process's start time

## [0.8.0] - 2026-09-23

### Added
- **Force kill** — a process still running 5s after SIGTERM gets a notification with a Force Kill button; right-click → "Force kill (SIGKILL)"; `portly kill <port>` now waits for the exit and reports a survivor, and `--force` SIGKILLs it
- **Captured output** — servers Portly starts (restart, relaunch from history or a notification, `workspace up`) log to `~/Library/Logs/Portly/<name>.log` instead of vanishing; right-click → "Show log" tails the log live in the panel, and `portly logs <port> [-f]` does the same from a terminal
- **Actionable notifications** — Relaunch (dead pinned port), Restart / Open (failing pinned port), Kill (idle port), Open (new port), Force Kill (stalled kill). Actions check the process's exact start time, so a reused pid is never signalled. Notifications now also show while Portly is the active app
- **Project group actions** — Restart all / Stop all buttons on each project's section header
- **`portly://` URL scheme** — `show[?search=]`, `open`, `copy`, `pin`, `unpin`, `kill`, `force-kill`, `restart`; kill/restart links ask for confirmation unless trusted in Settings
- **Workspace dependencies** — `.portly.json` services may be objects with `run`, `port` and `dependsOn`; `workspace up` starts them in dependency order, waiting for each dependency's port (`--timeout`), skips ones already listening, and rejects unknown dependencies and cycles
- **Memory trend** — resident memory in MB next to %MEM, and a per-process sparkline that turns orange on sustained growth

- **Raycast extension** (`integrations/raycast`) — "Listening Ports" (search; open, copy URL, restart, kill/force-kill with confirmation, pin, show in Portly) and "Copy Free Port"
- Process ancestry now shows each wrapper by the name it runs as (`npm run dev`), and a login shell (`-zsh`) is correctly recognized as a boundary for "kill process tree"

### Fixed
- **`portly workspace status` crashed** ("Duplicate values for key") whenever several processes shared a port — pre-fork servers like `gunicorn -w 4`, or `SO_REUSEPORT`. All holders are now listed
- **Restart, relaunch-from-history and tunnels couldn't find Homebrew/nvm tools** when Portly was launched from Finder (launchd's minimal PATH), and reported success anyway because `/usr/bin/env` itself had started. Executables are now resolved against the user's login-shell PATH, the child gets that PATH too (so `#!/usr/bin/env node` shebangs work), and a missing command is reported as a failure with a notification
- **`Shell.succeeds` ignored exit status**, so a missing `cloudflared` read as installed and a failed `docker stop`/`docker restart` read as success
- **CLI `portly kill` / `workspace down` on a Docker-forwarded port SIGTERMed `com.docker.backend`**, taking down every container's port forwarding. They now `docker stop` the matched container, as the app already did
- **Restart relaunched after a fixed 0.5s**, racing slow graceful shutdowns into EADDRINUSE (or Vite drifting to 5174). It now waits for the old process to exit, escalating to SIGKILL after 5s
- Closing the panel by clicking elsewhere left polling at the 2s "visible" rate forever
- The git branch was cached for the life of a process, so `git checkout` under a running dev server went unnoticed
- The per-process context cache never evicted dead pids
- Menu bar CPU/MEM counted a process once per port it listened on
- Auto-update installed without verification when a release had no `.dmg.sha256`; it now refuses, and also checks the new bundle's code signature against the running app's Team ID. Hashing, mounting and copying no longer block the main thread
- History is written atomically, so a crash mid-save can't wipe it
- `.localhost` proxy: reads are now paced by the receiving side (a slow client used to make the proxy buffer a whole response in memory), and every request on a keep-alive connection shows up in the request log — the proxy now follows `Content-Length` and chunked bodies to find where the next request starts
- Throughput sampling: a nettop restart could race the previous run's output parsing
- Submodules' relative `gitdir:` paths resolved against the wrong directory, losing the branch
- **Resolving the git project could loop forever** for a process whose working directory isn't inside a repo, on Foundation versions where the parent of `/` is `/..` rather than `/` — hanging the scan and growing memory until the process was killed (this is what silently killed the test run on CI's macOS 15)
- A timed-out helper process that ignored SIGTERM could hang the caller
- **Child processes inherited every stray descriptor Portly had open**, including other helpers' pipes: with several helpers running at once, one could hold another's pipe open so its reader timed out (this is what made `Shell` tests fail on CI), and a relaunched dev server pinned Portly's descriptors for its whole lifetime. Helpers and relaunched servers are now spawned with only stdin/stdout/stderr, in their own process group, and reaped when they exit

### Changed
- Port scanning reads sockets straight from the kernel (libproc) instead of spawning `lsof` — ~6ms instead of ~140ms per refresh, with `lsof` kept as a fallback. Connected UDP client sockets (e.g. a browser's QUIC connections) are no longer listed as listening ports
- The process table (CPU, memory, uptime, ancestry) and command lines are read from the kernel instead of `ps` (~5ms instead of ~60ms). Steady-state refreshes now spawn no helper processes at all; `ps` remains a fallback. %CPU is measured over the refresh interval rather than ps's decaying average
- Health probes back off (10s → 20s → 40s → 60s) for ports that never answer HTTP, and overlapping refreshes no longer probe the same port twice
- `portly wait` checks with a loopback connect instead of a full scan every 250ms
- Removed the unused `UptimeResolver.elapsedSeconds` / `ProcessMetricsResolver.metrics` `ps` wrappers

## [0.7.0] - 2026-08-30

### Added
- Share via tunnel — right-click a port to expose it over the internet with a Cloudflare quick tunnel (`cloudflared tunnel --url`, no account required). Requires `cloudflared` on PATH; Portly doesn't bundle or install it
- `.localhost` request log — right-click a `.localhost`-mapped port to see the requests the proxy has forwarded (method, path, time)
- `portly workspace up|down|status` — `.portly.json` gains a `"commands"` map (a mini Procfile); `up` starts everything, `down` kills the project's declared ports, `status` shows which are up
- `portly remote <host> [args...]` — runs `portly` on another machine over ssh (defaults to `list`)
- Optional menu bar CPU/MEM summary (combined across every tracked port), alongside the existing pinned-health glyph

## [0.6.0] - 2026-08-29

### Fixed
- Auto-updater now verifies the downloaded DMG's SHA-256 against the release's published `.dmg.sha256` before mounting and installing it, rather than installing whatever came back
- **Idle auto-kill could SIGTERM every dev server on wake.** Idle time was measured against a wall clock while throughput sampling stops during sleep, so a laptop that slept overnight woke to find every port "idle for 15 hours" and killed them. Idle time is now measured monotonically, and nothing is judged idle while throughput sampling is unavailable
- **Idle timers were keyed by port number**, so a new process starting on a port a stale one had just vacated inherited its idle clock and could be killed a minute after launch. Keyed on pid+port now
- **Kill/restart on a Docker-forwarded port hit the wrong process** — `com.docker.backend`, the host-side forwarder shared by every container, rather than the container itself. Those rows now go through `docker stop` / `docker restart`
- **Every shell-out could deadlock.** `stderr` was piped but never read, so a child that filled the 64KB pipe buffer (e.g. `lsof` warning about unreachable network mounts) blocked forever, freezing the port list permanently. All subprocess calls now drain both pipes and time out
- **A hung Docker daemon stalled all refreshes**, even with no Docker ports listed — `docker ps` ran unconditionally and without a timeout
- **nettop dying left the app spinning at 100% CPU** on an EOF loop, with throughput frozen at its last values forever
- **Toggling the `.localhost` proxy off and on left a dead listener**: the old listener's cancellation cleared the new one's only reference, silently killing the proxy while Settings still reported it healthy
- **Restart re-ran command lines through `sh -c`**, so arguments containing spaces were re-split, `*` was glob-expanded, and `;`/`&&`/`$` were interpreted. It now execs argv directly
- The `.localhost` proxy tore down the connection on a client half-close, truncating the response for any client using the standard write-then-`shutdown` pattern
- Adding to (or removing from) the ignore list no longer fabricates "port closed" history entries and a burst of "new port" notifications
- Health probes now carry a generation guard, so a slow probe can't overwrite fresher results and re-fire the same failure alert
- The project/branch cache is validated against process start time, so a reused pid no longer shows a stale project — which sent "open in editor" and restart to the wrong directory
- "Suggest free port" no longer suggests a port held by an ignored process
- Two ports can no longer be given the same `.localhost` name (which left the target up to dictionary ordering)
- "Kill process tree" matches editor/browser helper processes by family, so a chain reaching e.g. `Code Helper (Renderer)` or a non-Terminal emulator no longer SIGTERMs the editor
- Docker containers publishing a port *range* (`-p 8000-8002:...`) now resolve a container name on every row in the range
- Selection, keyboard focus, and ⌘⌫ were keyed by port number, so when two processes listened on the same port (on different local addresses) acting on one row could kill the *other* process. These now use row identity (pid+port)
- A port changing hands between two polls (a crash-and-respawn, or a restart completing inside one interval) left no trace at all in port history; it's now recorded as a "replaced" event — still without falsely alerting that a pinned port died

### Changed
- The Homebrew cask now declares `auto_updates true`, a macOS Ventura minimum, a fuller `zap` (Application Support, Saved Application State), and quits the app on uninstall
- Releases now bump `hellohopper/homebrew-portly` automatically (requires the tap repo's `HOMEBREW_TAP_TOKEN` secret)
- The CLI now shares the app's enrichment pipeline (`PortEnricher`) instead of reimplementing a subset of it, so `portly list` gains Docker container names and process ancestry, and the two can no longer drift apart
- One `lsof` covers both TCP and UDP, taking the steady-state subprocess count per refresh from 4 to 3
- A process's working directory now comes from `proc_pidinfo` rather than an `lsof` call per newly-seen pid — the last place where subprocess count grew with the number of listening ports
- Hiding a process via the ignore list re-filters the existing list instead of triggering a full rescan
- `PortStore` shed the update cycle (`UpdateCoordinator`), config export (`ProjectConfigExporter`), and its hand-rolled UserDefaults codecs (`Defaults`); `PortRow` takes the store rather than eighteen forwarded parameters
- Polling backs off from 2s to 15s while the menu bar panel is closed, and the per-refresh subprocess count dropped from 6 to 4 (one `ps` snapshot now covers uptime, CPU, memory and the process tree; resolving a process's project no longer runs `lsof` twice)
- Settings no longer walks the filesystem for git roots on every render, and the editor lookup is resolved once instead of per row
- `FrameworkDetector` recognizes Astro, SvelteKit, Remix, Storybook, Laravel, Phoenix, Spring Boot, Go (Air/Gin), and Postgres/Redis/MySQL/MongoDB

### Added
- Database health badge — Postgres, Redis, MySQL, and MongoDB ports get a raw TCP-handshake probe (`TCP` badge) instead of a permanent failing HTTP badge
- "Reveal owning terminal" now recognizes iTerm2 (selects the exact tab/session, like Terminal.app) and activates Warp, Ghostty, WezTerm, Alacritty, kitty, Hyper, or Rio when one of those owns the process
- `portly run -- <cmd>` — runs a dev server with `$PORT` set to a free port, falling back automatically if a requested `--port` is already taken
- `portly completions zsh` / `portly completions fish` — prints a shell completion script for the CLI
- `.localhost` proxy — name a port from the globe icon on its row and open it as `name.localhost:7777` instead of hunting down the real port number. Off by default; toggle in Settings. Loopback-only, single fixed port, no elevated privileges required
- Free port suggestion in Settings — picks an unused port from the common 3000/5000/8000 dev ranges based on the current scan
- Notification when a *pinned* port's HTTP status crosses into 5xx, not just when it stops listening
- The search field is now focused automatically when the menu bar panel opens
- "Open in editor" action (VS Code, Cursor, Zed, Sublime Text) alongside the existing "Reveal owning terminal"
- Docker-forwarded ports now show the actual container name (via `docker ps`), not just a generic Docker badge
- Export current manual labels as a shareable `.portly.json`, from Settings — merges with (rather than clobbers) whatever the file already has
- `portly watch` — CLI mode that re-renders the port table every 2s until interrupted
- Network throughput sparkline next to the CPU/MEM line, showing a recent trend instead of just the instantaneous rate
- LAN exposure badge — ports bound to all interfaces (rather than loopback) are flagged, and searchable as `exposed`. Also shown as a `BIND` column in the CLI and included in exports
- `portly wait <port> [--timeout <seconds>]` — blocks until something is listening, for use in scripts (exits 1 on timeout)
- `portly free` — prints an unused port, for `PORT=$(portly free)`
- `portly restart <port>` and `portly kill <port> --tree`
- Health checks can target a real endpoint: `.portly.json` gains `"health": {"8000": "/api/health"}` and `"https": {"3000": true}`, so an API that 404s on `/` stops showing a permanent orange badge. TLS validation is relaxed for loopback only
- The health badge now reflects response time too — yellow when a server answers but slowly, the wedged-server case a status code alone can't show
- Port conflict detection: `.portly.json` gains `"expects": [3000]`, and when a declared port is held by a *different* project a banner names both and offers to free it
- "Show connected clients" — see what is actually talking to a port, named by process where resolvable. Runs on demand, never in the poll loop
- Closed ports now record their command line, so a killed (or idle-auto-killed) server can be relaunched from the history popover
- "Open log file" for detached processes with no terminal tab to reveal, and "Copy docker logs command" for container-backed ports
- Optional menu bar health glyph for pinned ports (off by default)
- Idle port alerts (off by default) — notifies when a port has seen no network traffic for 30 minutes; an optional, separately-toggled "also auto-kill" mode is available for anyone who wants it

## [0.5.2] - 2026-07-04

### Fixed
- Overlapping port scans (2s timer + kill/restart/ignore actions each triggering their own) could apply out of completion order, letting an older, slower scan silently overwrite fresher results and flash the list backward
- A port's row identity changed when its TCP and UDP listeners merged into "TCP+UDP", causing SwiftUI to treat the merge as a new row instead of updating in place (breaking row animation and in-progress keyboard focus)

## [0.5.1] - 2026-07-04

### Fixed
- `portly version` printed "dev" instead of the real version when run via the Homebrew-installed `portly` symlink (the normal way anyone would invoke it) — `Bundle.main` was resolving off the symlink path rather than the actual binary location

## [0.5.0] - 2026-07-03

### Added
- `portly` CLI companion, shipped inside the app bundle — `portly list` (table or `--json`), `portly kill <port>`. Homebrew installs the command automatically; manual installs can symlink `Portly.app/Contents/MacOS/portly-cli`
- HTTP health badge — TCP ports are HEAD-probed and show their status code (green 2xx/3xx, orange 4xx, red 5xx)
- Process tree context — rows show their wrapper chain (e.g. `npm → node`) as a tooltip, with a "Kill process tree" context-menu action that never touches shells or terminals
- `.portly.json` project config — check in `{ "labels": { "3000": "web frontend" } }` at a repo's root to auto-label ports for the whole team (manual labels still win)
- Port history — rolling log of open/close events with timestamps, persisted across launches, behind a clock icon in the footer
- Keyboard navigation — ↑/↓ move a highlighted row (works while searching), Enter opens in browser, ⌘⌫ kills, Esc clears the search
- "Copy as curl" context-menu action

### Changed
- Shared scanning/enrichment logic split into a PortlyCore library backing both the app and the CLI

### Fixed
- Daemons running from `/` no longer show a bogus "/" project badge

## [0.4.1] - 2026-07-03

### Fixed
- "Download & Install" now stages the new app bundle in a writable temp directory before swapping it in — replacing directly from the read-only DMG mount failed at the final step
- Network throughput samples are no longer dropped for processes whose names contain commas
- Bulk kill now kills every selected port, including selected rows hidden by an active search filter
- Search matches custom per-port labels
- Ignoring a pinned process no longer fires a false "pinned port stopped" notification

## [0.4.0] - 2026-07-02

### Added
- Live network throughput (↓/↑ bytes per second) per port, shown alongside CPU/MEM. Backed by a single long-running `nettop -d` process rather than re-launching it every poll, since `nettop` takes several seconds to start up.

## [0.3.1] - 2026-07-01

### Added
- One-click "Download & Install" in the update banner — downloads the latest release's DMG, swaps the running app bundle in place, and relaunches automatically. Falls back to opening the release page when the app isn't running from `/Applications` (e.g. a dev build) or no DMG asset is published.

## [0.3.0] - 2026-07-01

### Added
- Launch at Login toggle (via `SMAppService`)
- Menu bar icon tints red when a pinned port dies, and clears once you open the menu
- Ignore list — right-click a port to hide it (and its process) from the list going forward, manage the list from Settings
- Export the current port list as JSON or CSV
- Quick restart — kill a process and relaunch its exact command line in the same working directory
- Custom global hotkey — rebind the toggle shortcut (default ⌘⇧P) from Settings
- Per-port custom labels (e.g. "staging API") that persist across launches
- New Settings popover (gear icon in the footer) consolidating the above

## [0.2.0] - 2026-07-01

### Added
- Search/filter box in the dropdown — matches port, process name, framework label, project name, and git branch
- Pin favorites to the top of the list; remaining ports grouped alphabetically by project (with an "Other" bucket)
- Notifications when a new port starts listening, or when a pinned port stops unexpectedly
- Docker awareness — flags ports forwarded through Docker Desktop's host process with a badge, and makes them searchable via "docker"
- Bulk selection: select multiple rows and kill them in one action
- In-app update check against GitHub Releases, with a banner linking to the new version when available

## [0.1.0] - 2026-07-01

Initial release.

### Added
- Live list of listening TCP/UDP ports, refreshed every 2s, deduped across IPv4/IPv6 and merged into one row when a process listens on both protocols for the same port
- Git project context — repo name and current branch, resolved from the process's working directory (including worktree checkouts)
- Uptime, CPU%, and memory% per process, plus a color-coded energy indicator
- Framework-aware labeling (Vite, Next.js, Rails, Django, Flask, FastAPI, Node, Bun, Deno, and more)
- Kill a process, reveal its owning Terminal.app tab, open `localhost:<port>` in the browser, or copy the URL
- Global hotkey (Cmd+Shift+P) to toggle the menu
- System/Light/Dark theme toggle
- DMG installer, SHA-256 checksum publishing, and a Homebrew tap (`hellohopper/portly`)
- MIT license, showcase website ([hellohopper.github.io/portly](https://hellohopper.github.io/portly/))

[0.5.2]: https://github.com/hellohopper/portly/releases/tag/v0.5.2
[0.5.1]: https://github.com/hellohopper/portly/releases/tag/v0.5.1
[0.5.0]: https://github.com/hellohopper/portly/releases/tag/v0.5.0
[0.4.1]: https://github.com/hellohopper/portly/releases/tag/v0.4.1
[0.4.0]: https://github.com/hellohopper/portly/releases/tag/v0.4.0
[0.3.1]: https://github.com/hellohopper/portly/releases/tag/v0.3.1
[0.3.0]: https://github.com/hellohopper/portly/releases/tag/v0.3.0
[0.2.0]: https://github.com/hellohopper/portly/releases/tag/v0.2.0
[0.1.0]: https://github.com/hellohopper/portly/releases/tag/v0.1.0
