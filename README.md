# therma

Lightweight native macOS menu-bar thermal/fan controller and system maintenance utility for Apple Silicon MacBook Pros (starting with `Mac14,9` M2 Pro).

## Architecture

Two-process privilege-separated design:
1. **Menu-bar UI app** (unprivileged): SwiftUI `MenuBarExtra` displaying fan RPMs, key SoC/battery/chassis temperatures, thermal pressure, battery health, and NVMe SSD wear. Sends desired fan policy/targets to the helper over XPC.
2. **Privileged helper (`SMAppService` daemon)** (root): Owns SMC fan control writes with a mandatory **heartbeat fail-safe** — if the UI process crashes or stops sending heartbeats within the timeout window, the helper automatically restores all fans to macOS automatic control (`F{i}Md = 0`).

## MVP Milestones

- **M0 (Current — Read-Only Probe):** SwiftPM library (`ThermaCore`) + strictly read-only CLI (`therma-probe`) to verify `AppleSMC` fan keys/types, temperature sensors, thermal state, `AppleSmartBattery`, and NVMe SMART wear on `Mac14,9`.
- **M1 (Menu-Bar Monitor):** Unprivileged SwiftUI menu-bar app showing live temps, fan RPMs, battery health, and SSD wear (still read-only).
- **M2 (Privileged Fan Control + Fail-Safe):** Root helper with XPC protocol, heartbeat watchdog, safe RPM clamps, and manual/curve fan control.
- **M3 (System Maintenance):** Lightweight maintenance widgets (SSD wear trends, battery cycle/capacity history, sleep/thermal diagnostics).

## Usage (M0 Read-Only Probe)

```bash
swift build
.build/debug/therma-probe
```

`therma-probe` performs **read-only** IOKit/SMC queries only and never writes to SMC keys.

## Usage (M1 menu-bar app, read-only)

```bash
swift test
scripts/build-app.sh
open build/Therma.app
```

The app is ad-hoc signed and not sandboxed (App Sandbox blocks AppleSMC). The app itself never writes SMC keys; writes go through `thermad` (see M2/M3 below).

## M2 + M3: fan control (implemented, needs live test)

- `thermad` (root LaunchDaemon, `Sources/thermad`): the only SMC writer. Whitelist `F{i}Md` (0/1) and `F{i}Tg` (RPM clamped to the SMC's Mn/Mx). Unix socket `/var/run/therma.sock` (0666), line-delimited JSON: `{"cmd":"set","rpm":[f0,f1]}`, `{"cmd":"auto"}`, `{"cmd":"ping"}`, `{"cmd":"status"}`. 6 s dead-man watchdog, auto on disconnect/SIGTERM/SIGINT/startup. `--dry-run` uses a fake SMC; `--socket PATH` for tests.
- `ThermaCore`: `FanController` (state machine + watchdog), `HelperServer`/`ThermaHelperClient`, `Profiles.swift` (Auto/Smart/Performance/Silent curves, hysteresis engine, manual override with timer, app triggers, `ThermaBrain`).
- App: profile picker, manual slider/Max now/timer, helper status, trigger list, launch at login.
- Install/test: [docs/INSTALL-AND-TEST.md](docs/INSTALL-AND-TEST.md). `scripts/build-app.sh` produces `build/Therma.app` (+ `build/Therma.zip`), with `thermad` in `Contents/Resources/`.
