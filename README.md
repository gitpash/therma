# Therma

A native macOS menu-bar fan controller and maintenance monitor for Apple Silicon MacBooks.

> [!CAUTION]
> **Use at your own risk. Verified on exactly one machine: `Mac14,9` (MacBook Pro 14" M2 Pro, macOS 27.x).**
> Therma writes to the SMC with root privileges. Fan control on other Apple Silicon models (especially M3/M4) is **untested** and may not work, or may behave unexpectedly. Read [docs/COMPATIBILITY.md](docs/COMPATIBILITY.md) first. The software is provided without warranty (see [LICENSE](LICENSE)).

## Screenshots

<!-- Screenshots will be added under docs/images/. None are published yet. -->
_No screenshots yet. They will live in `docs/images/`._

## Features

- Menu-bar popover: fan RPMs, SoC/battery/chassis temperatures, thermal pressure state.
- Profiles: **System** (hand control back to macOS), **Smart** (recommended), **Performance**, **Silent**. Temperature-driven curves with hysteresis and EMA smoothing, rate-limited ramps.
- Manual override: fixed percentage or "Max now", optional timer.
- App triggers: switch to Performance while chosen apps (by bundle id) are running.
- Launch at login.
- Maintenance monitor: SSD SMART wear (NVMe), battery health and cycles, system thermal state.
- Read-only CLI `therma-probe` for inspecting SMC keys, sensors, battery and SSD without any write path.

- In-app updates: periodic GitHub Releases check, manual **Check now**, and 1-click **Update & Relaunch** with SHA-256 verification.

Part of the v0.1 release work (see [CHANGELOG](CHANGELOG.md)): `therma-probe --report`, `thermad --self-test`, and the in-app "Install helper…" flow.

## How it works

Two processes, split by privilege:

```mermaid
flowchart LR
    subgraph user[User session]
        App["ThermaApp (SwiftUI menu bar)<br/>profiles, curves, UI"]
    end
    subgraph root[root LaunchDaemon]
        D["thermad<br/>FanController + watchdog"]
    end
    App -- "JSON lines over unix socket<br/>/var/run/therma.sock" --> D
    D -- "whitelisted writes<br/>F{i}Md, F{i}Tg (clamped)" --> SMC[(AppleSMC)]
    App -- "read-only IOKit" --> SMC
```

The app decides *what* the fans should do. `thermad` is the only component that writes to the SMC, and it only accepts a narrow set of commands.

**Safety model**

- **Watchdog:** if `thermad` hears nothing for 6 seconds, it restores macOS automatic control.
- **Disconnect:** when the last client disconnects, fans return to auto.
- **Signals and startup:** SIGTERM/SIGINT and daemon startup also restore auto.
- **Sleep:** the watchdog clock keeps counting across sleep, so a stale session after wake falls back to auto.
- **Whitelist:** only `F{i}Md` (mode) and `F{i}Tg` (target RPM) can be written. Nothing else in the SMC is touched.
- **Clamp:** target RPM is clamped to the fan's own `Mn`/`Mx` read from the SMC.
- The app and `therma-probe` have no SMC write path at all.

Details: [docs/ARCHITECTURE.md](docs/ARCHITECTURE.md).

## Requirements

- Apple Silicon Mac (Intel is out of scope).
- macOS 14 or later to build; the verified configuration is macOS 27.x on `Mac14,9`.
- Quit other fan tools (e.g. Macs Fan Control) before use: two writers will fight.

## Install

### From a release

1. Download `Therma-<version>-macos-arm64.zip` from [Releases](https://github.com/gitpash/therma/releases) and check it against `SHA256SUMS.txt`.
2. Unzip and move `Therma.app` to `/Applications`.
3. The build is **ad-hoc signed and not notarized** (no paid Apple Developer account), so Gatekeeper will block it. Either:
   - `xattr -dr com.apple.quarantine /Applications/Therma.app`, or
   - open it once, then System Settings > Privacy & Security > **Open Anyway**.
4. Launch Therma and click **Install helper…** (admin password prompt). This installs the root daemon `thermad` as a LaunchDaemon (`io.github.gitpash.thermad`).
   Alternative from a source checkout: `sudo scripts/install-helper.sh`.

Without the helper the app is a read-only monitor.

### Updating

Therma checks GitHub Releases automatically (once every 24 hours, opt-out in **System Health**) and also provides a manual **Check now** button. When a newer release is available, click **Update & Relaunch** in the popover banner: Therma downloads the release archive and `SHA256SUMS.txt` over HTTPS, verifies the SHA-256 digest and `CFBundleIdentifier`, swaps the app bundle in place (with rollback on failure), and relaunches. Because builds are ad-hoc signed and not Apple-notarized, the trust model is HTTPS from GitHub Releases plus SHA-256 verification against `SHA256SUMS.txt`. If in-place replacement isn't possible (e.g. App Translocation or a read-only folder), Therma falls back to opening the release page.

### Uninstall

```bash
sudo scripts/uninstall-helper.sh   # stops the daemon (fans -> auto), removes binary, plist, socket, log
```

Then delete `Therma.app` and, optionally, `~/Library/Application Support/Therma/`.

## Build from source

Requires the Xcode / Swift 6 toolchain.

```bash
swift build
swift test                  # hardware-free, no root needed
scripts/build-app.sh        # -> build/Therma.app and a zip
.build/debug/therma-probe   # read-only probe
```

## Usage

- Pick a profile in the popover. **System** (the default on first launch) hands fan control back to macOS; pick **Smart** for recommended everyday Therma control.

| Profile | Trigger / curve | Behavior | When to use |
| --- | --- | --- | --- |
| **System** | macOS built-in | Hands fan control back to macOS (default on first launch) | Stock Apple curve, or when using Therma as a monitor only |
| **Smart (Recommended)** | 60 °C → 92 °C (max) | Silent below 60 °C, ramps smoothly to 100% at 92 °C | Recommended everyday Therma profile |
| **Performance** | 52 °C → 88 °C (max) | Proactive cooling from 52 °C, reaches 100% at 88 °C | Heavy sustained load, builds, or gaming (also used by App Triggers) |
| **Silent** | 68 °C → 82 °C (20% cap) | Quiet cap (~20%) above 68 °C; safety override to 100% at ≥ 95 °C | Quiet environments where low fan noise matters most |

- **Manual:** set a percentage or "Max now", optionally with a timer; the override beats profiles and triggers. Fixed percentages have a temperature safety ceiling, and with no sensors available Therma goes back to auto.
- **Triggers:** add an app's bundle id (e.g. `com.apple.TextEdit`); while it runs you get Performance. Choosing a profile manually wins until the trigger app quits.
- Settings are stored in `~/Library/Application Support/Therma/settings.json`.

A full live-test walkthrough: [docs/INSTALL-AND-TEST.md](docs/INSTALL-AND-TEST.md).

## Compatibility

Only `Mac14,9` is verified. See [docs/COMPATIBILITY.md](docs/COMPATIBILITY.md) for the matrix and how to submit a hardware report.

## Safety FAQ

**What if the app crashes?** The socket closes or heartbeats stop; `thermad` returns fans to auto immediately or within 6 s.

**What if the helper dies?** If it is killed hard, the SMC may keep the last forced setting until something resets it. The daemon is `KeepAlive` and restores auto on startup. If fans look stuck: `sudo launchctl bootout system/io.github.gitpash.thermad`, or reboot (SMC fan mode resets on reboot). This hard-kill case is not fully tested; report anything odd.

**How do I remove it completely?** See Uninstall above.

**Can it damage my Mac?** Targets are clamped to the fan's own limits and macOS thermal protections stay in place, but this is third-party software writing to firmware-level keys. No guarantee is given.

## Roadmap

See [docs/ROADMAP.md](docs/ROADMAP.md).

## Contributing and security

[CONTRIBUTING.md](CONTRIBUTING.md), [SECURITY.md](SECURITY.md), [CODE_OF_CONDUCT.md](CODE_OF_CONDUCT.md).

## License

[MIT](LICENSE), Copyright (c) 2026 Pavel Luzanov.

## Credits and non-affiliation

Not affiliated with, endorsed by, or sponsored by Apple Inc. or the makers of Macs Fan Control. Mac, MacBook, macOS and Apple Silicon are trademarks of Apple Inc.
