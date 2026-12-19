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
- Opens on hover and closes when you move away, without stealing focus; with the panel closed it uses about 0.5% of one core and 24 MB.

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

Requirements: macOS 13+ (uses Swift Charts), Apple silicon and Intel (universal).

## Build from source

Only Xcode or the Command Line Tools are needed:

```bash
bash build.sh        # native architecture, outputs build/RegressBar.app, and runs the built-in self-test
bash build.sh dist   # universal + DMG, outputs dist/RegressBar-<version>.dmg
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

- `statusPath` / `runsPath`: the test progress file and the output directory; if not set, the test panel is empty.
- `externalDrive`: when set, the panel shows whether the external drive is mounted and its free space; when it is not mounted, the `dependents` are named. If not set, nothing is shown.
- `forbiddenHosts`: hosts (IPv4 literals) that network probing will never connect to.

Custom network probes: `~/.config/regressbar/net.json`

```json
{"targets":[{"label":"我的服务","host":"127.0.0.1","port":8000},
            {"label":"网关 ICMP","host":"192.168.1.1","kind":"icmp"}]}
```

Only IPv4 literals are accepted in the configuration. Probing LAN addresses triggers the macOS "Local Network" permission prompt, so the router is not probed by default.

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
