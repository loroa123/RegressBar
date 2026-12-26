# RegressBar

[中文](README.md) · **English**

A native macOS menu-bar system monitor: CPU / memory & swap / disk / temperature & battery / network quality. Hover the icon for a detailed panel. Pure Swift, no third-party dependencies.

![panel](docs/screenshot.en.png)

<details><summary>Dark mode</summary>

![panel dark](docs/screenshot-dark.en.png)

</details>

## Features

- **Menu bar**: a mini CPU trend plus percentage, optionally with network latency/throughput appended; the dot at the top left = memory/disk/temperature alert, the dot at the bottom right = network alert.
- **CPU**: total usage, per-core usage, top CPU consumers.
- **Memory & disk**: swap, memory pressure, compressed memory, free disk space; a "real memory" ranking aggregated by app (phys_footprint, including compressed/swapped-out pages); a disk I/O ranking and a cumulative-writes ranking.
- **Temperature & battery**: CPU/SSD/battery temperature (IOHID, no sudo needed), charge level, cycle count, health.
- **Network quality**: Wi-Fi link (signal/SNR/rate), latency trends and packet loss for direct domestic / via tunnel / overseas paths, DNS; automatically discovers local proxy ports and measures domestic/overseas TLS time-to-first-byte separately; per-port traffic table.
- **System throughput**: whole-machine disk read/write, paging rate, GPU utilization.
- **Customizable panel layout**: drag to reorder, move modules between columns, show/hide each module.
- **UI language & appearance**: language can be 中文 / English / System; appearance can be Light / Dark / System.
- **Test progress panel (optional)**: reads a `status.json` and shows test-suite progress and "who is running tests" (pytest/vitest/jest etc. processes attributed to whoever launched them).
- **Local test tasks** can be started manually or connected to Codex and Claude Code. The panel shows case progress, queue status, wait reasons, elapsed time, estimates and recent failures.
- Opens on hover and closes when you move away without stealing focus. Closing the panel pauses chart updates and history reads, and reduces process sampling. The menu bar checks only a small file for test progress.

## Panel layout

The panel supports one, two, or three columns. Select “Customize layout” at the bottom of the panel, drag modules between columns, or use the eye icon to hide them. A column with no visible modules collapses automatically. Select “Done” when finished. When content exceeds the available screen height, move the pointer over a column to scroll it independently.

The examples use sample data. The one- and two-column examples show a selection of modules; use the layout editor to show or move the others.

| One column | Two columns |
| --- | --- |
| ![One-column layout](docs/layout-one.en.png) | ![Two-column layout](docs/layout-two.en.png) |

The three-column layout is shown at the top of this page.

## Installation

1. Download `RegressBar-<version>.dmg` from [Releases](../../releases) and drag RegressBar into Applications.
2. **First launch**: this project has no Apple Developer ID signature or notarization (ad-hoc signed), so macOS will block it. Choose either:
   - In Applications, right-click RegressBar → Open → then click "Open";
   - Or run in a terminal: `xattr -dr com.apple.quarantine /Applications/RegressBar.app`
3. The new icon may land in the hidden area of the menu bar; hold ⌘ and drag it to a visible position.

Verification: the Release includes a `.sha256` file; run `shasum -a 256 -c RegressBar-<version>.dmg.sha256`.

To maintain an installation in `~/Applications` from this checkout, download the DMG and `.sha256` from the same Release and run `bash scripts/install-release.sh /path/to/RegressBar-<version>.dmg`. The script verifies the package, replaces and restarts the app, then confirms the new version is running from that location. Building or publishing a DMG leaves the running installation in place.

Requirements: macOS 13+ (uses Swift Charts), Apple silicon and Intel (universal).

## Build from source

Only Xcode or the Command Line Tools are needed:

```bash
bash build.sh        # native architecture, outputs build/RegressBar.app, and runs the built-in self-test
bash build.sh dist   # universal + DMG, outputs dist/RegressBar-<version>.dmg
```

After building, run `python3 scripts/test-task-runner.py` and `python3 scripts/test-agent-hooks.py` to check queueing, interruption, hooks, progress and results in a temporary directory with isolated client settings.

Use the following commands to check the task panel with synthetic records.

```bash
swiftc -swift-version 5 -parse-as-library Sources/{TestTasks,TestProgress,TestHooks,TestlockReader}.swift scripts/test-task-feed.swift -o build/test-task-feed
build/test-task-feed
```

Builds are ad-hoc signed by default, and the signature differs on every build, so menu-bar managers such as Bartender and Barbee treat a reinstalled icon as a new one and hide it. For personal use you can create a self-signed code-signing certificate and specify it at build time: `RB_SIGN_IDENTITY="certificate name" bash build.sh`. Once the signing identity is stable, the icon position is no longer lost.

Debug flags: `--dump` (print one sample without UI), `--snapshot <dir>` (render the panel to PNG), `--selftest` (deterministic self-test), `--open` (expand the panel on launch).

For public screenshots, use `--snapshot <dir> --demo --lang en` (`--lang zh` for Chinese). Demo mode uses sample data. Without `--demo`, screenshots can show local processes, network details, and test activity.

## Configuration (optional)

`~/.config/regressbar/config.json`; every field may be omitted:

```json
{
  "statusPath": "~/.config/regressbar/live/status.json",
  "runsPath": "~/.config/regressbar/runs",
  "externalDrive": { "name": "MyDisk", "dependents": ["模型缓存", "备份"] },
  "forbiddenHosts": ["192.0.2.1"]
}
```

- `statusPath` and `runsPath` point to an external scheduler’s progress file and output directory. Local tasks work without either setting.
- `externalDrive`: when set, the panel shows whether the external drive is mounted and its free space; when it is not mounted, the `dependents` are named. If not set, nothing is shown.
- `forbiddenHosts`: hosts (IPv4 literals) that network probing will never connect to.

Custom network probes: `~/.config/regressbar/net.json`

```json
{"targets":[{"label":"我的服务","host":"127.0.0.1","port":8000},
            {"label":"网关 ICMP","host":"192.168.1.1","kind":"icmp"}]}
```

Only IPv4 literals are accepted in the configuration. Probing LAN addresses triggers the macOS "Local Network" permission prompt, so the router is not probed by default.

## Local test tasks

**Manual runs** From your test project, run `/path/to/RegressBar.app/Contents/MacOS/RegressBar --run-test -- pytest -v` with the actual app path.

**Automatic capture** starts disabled. Keep a build that supports this feature in a stable location. Right-click its menu-bar icon, open **Connect test commands** and select Codex or Claude Code. Select the same client again to disconnect it before moving or deleting the app.

- The switch adds one Bash `PreToolUse` hook to the current user's `~/.codex/hooks.json` or `~/.claude/settings.json` and preserves other settings. It honors `CODEX_HOME` and `CLAUDE_CONFIG_DIR`. Review the new entry in Codex with `/hooks`, or start a new Claude Code session. A checkmark indicates that the hook is configured. The client still manages approval.
- The hook checks Bash commands locally. It recognizes simple calls such as `pytest`, `python -m unittest`, `python tests/test_demo.py`, `uv run pytest`, `go test`, `swift test`, `cargo test`, `node --test` and `npm test`. It skips pipelines, redirections, multiline scripts, watch flags and known scheduler wrappers. Other terminals, MCP tools and already-running processes stay outside the queue.
- To inspect configuration from the command line, pass `--test-hooks status codex` to the same executable. Replace `status` with `enable` or `disable` to switch it on or off. Replace `codex` with `claude` for Claude Code.

**Progress and queueing** Both entry points share a local queue. Jobs run one at a time and return stdout, stderr and the exit status to the caller. Quitting the menu-bar app leaves the runner active. Press Ctrl+C to interrupt the command. Force-killing the runner can leave child processes behind. If automatic capture cannot create the queue, the original command runs directly.

Progress depends on what the test tool prints. `pytest -v` usually reports the selected total and percentage. `pytest -q` and `unittest` may print only dots, so the panel shows the completed count. With no recognizable output, the panel shows status and elapsed time. Estimates use the median of the last five successful runs of the same command in the same directory. The first run has no estimate.

**Recent results** starts collapsed each time the panel opens. Click the heading to show or hide the last four results by completion time, with up to three failed tests per result. Running and queued jobs remain visible above the heading.

**Record a single Python script** Run `/path/to/RegressBar.app/Contents/MacOS/RegressBar --record-script -- python3 -u example.py`. The command runs immediately outside the test queue and passes through stdout, stderr and the exit code. The panel shows the filename, state, timing and result. Ordinary Python scripts require an explicit request to record them.

**Show existing Testlock jobs** Right-click the menu-bar icon and select **Show Testlock tasks (read-only)**. The option starts off and works independently of the client hooks. Local and Testlock jobs share the four recent result slots. `Codex · Testlock` identifies a Testlock record for a job initiated by Codex. Turning this on leaves the way other tests run unchanged. Most scripts report only time and exit status. Percentages require a known total. Time remaining requires a duration estimate.

While the panel is open, the existing refresh cycle checks active records in `~/.local/state/testlock` about every three seconds. History reads cover only the last 64 KiB and occur when the file changes. Each refresh checks up to eight running jobs and eight entries per queue. Partial or incompatible records may be skipped. Closing the panel or hiding **Regression tests** pauses these checks. Expanding an exit code reads one size-limited job summary and extracts recognized diagnostic types. If no summary is available, check the original terminal or Testlock job output. RegressBar leaves the Testlock scheduler untouched and keeps external records out of its own history. To check the current settings and counts once without displaying commands, run the same executable with `--task-counts`.

**Local records** Automatic capture and explicitly recorded scripts share the last 100 finished jobs in the macOS user temporary directory, which the system may clear. Records include the client, framework or script filename, timings, status, exit code and a digest for matching previous runs. Captured tests also include counts and recognized failure names. Temporary records omit full arguments, working directories and raw output. Manual `--run-test` records under `~/.local/state/regressbar/tasks` include arguments, working directory and result summaries. Keep secrets out of those fields. RegressBar does not upload test data.

## Test progress file format

RegressBar only reads `status.json`; any test scheduler that writes the structure below will be displayed (see [`docs/status.example.json`](docs/status.example.json) for an example; field definitions are in `LiveStatus` / `LiveSuite` in `Sources/RegressBar.swift`; the file must be written atomically, is updated about every 1.5 seconds while running, and is treated as interrupted if not updated for more than 15 seconds).

## Known limitations

- Temperature reading uses private IOKit symbols (`dlsym`); when they are unavailable, it degrades as a whole to "sensor unavailable". For this reason it is not suitable for the App Store.
- Network probes measure the experience of the RegressBar process itself; if your proxy software routes by process name, results may differ from your browser.
- `phys_footprint` and "who is running tests" can only see processes of the same user.
- No SMART/temperature for external drives.

## Changelog

See [CHANGELOG.md](CHANGELOG.md).

## License

MIT
