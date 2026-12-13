# therma — State

**Status:** v0.1 publish-ready — M0–M3 + P0/P1/P2 hardening + OSS release prep done and verified on `Mac14,9` M2 Pro (103 tests in 20 suites passing, 0 compiler warnings)
**Updated:** 2026-12-13

## Verified Hardware Probe (`Mac14,9` M2 Pro, macOS 27.2 / Swift 6.4)

Run via `.build/debug/therma-probe` (strictly read-only; Macs Fan Control was active during the probe, confirming live forced-mode telemetry).

### 1. AppleSMC (`2429` total keys)
All fan RPM and temperature keys use 4-byte little-endian IEEE 754 `flt `; fan count and mode use 1-byte `ui8 `.

| Key | Value | SMC Type | Size | Notes |
| --- | --- | --- | --- | --- |
| `FNum` | `2` | `ui8 ` | 1 | Two fans present |
| `Ftst` | *unavailable* | — | — | Key does **not** exist on `Mac14,9` |
| `F0Ac` | `4396.79` RPM | `flt ` | 4 | Fan 0 actual RPM |
| `F0Mn` | `2317.00` RPM | `flt ` | 4 | Fan 0 min RPM |
| `F0Mx` | `6800.00` RPM | `flt ` | 4 | Fan 0 max RPM |
| `F0Tg` | `4394.00` RPM | `flt ` | 4 | Fan 0 target RPM |
| `F0Md` | `1` | `ui8 ` | 1 | Fan 0 mode (`0` = auto, `1` = forced; MFC active) |
| `F1Ac` | `4741.52` RPM | `flt ` | 4 | Fan 1 actual RPM |
| `F1Mn` | `2317.00` RPM | `flt ` | 4 | Fan 1 min RPM |
| `F1Mx` | `6800.00` RPM | `flt ` | 4 | Fan 1 max RPM |
| `F1Tg` | `4762.00` RPM | `flt ` | 4 | Fan 1 target RPM |
| `F1Md` | `1` | `ui8 ` | 1 | Fan 1 mode (`0` = auto, `1` = forced; MFC active) |

### 2. SMC Temperature Sensors (`218` readable `flt ` keys in 15..120 °C)
Key sensor groups observed on `Mac14,9`:
- **CPU P/E clusters:** `Tp00`–`Tp2I` (48–66 °C), `Te04`/`Te05`/`Te06` (46.8–55.2 °C), aggregate `TCMb` (58.8 °C) / `TCMz` (65.9 °C)
- **GPU:** `Tg0W/X`, `Tg0e/f`, `Tg0i/j`, `Tg1g/h`, `Tg1k/l` (46.3–53.3 °C)
- **NAND / SSD:** `TH0a`, `TH0b`, `TH0x` (24.9 °C, matches NVMe SMART 24 °C)
- **Battery:** `TB0T`, `TB1T`, `TB2T` (21.8–22.2 °C)
- **Airflow / Chassis / Palm rest:** `TaLP`/`TaLT`/`TaLW`/`TaRF`/`TaRT`/`TaRW`, `Ts0P` (21.4 °C), `Ts1P` (19.6 °C), `TAOL` (21.7 °C)
- **Wireless:** `TW0P` (39.6 °C)
- **Thermal state (`ProcessInfo`):** `nominal`

### 3. Battery (`AppleSmartBattery`)
- `CycleCount`: `338`
- `MaxCapacity`: `100%`, `CurrentCapacity`: `100%`
- `IsCharging`: `false`, `ExternalConnected`: `true`
- `Voltage / Amperage`: `12638 mV / 0 mA`
- **Quirk:** Top-level `DesignCapacity`, `AppleRawMaxCapacity`, and `Temperature` returned `n/a` via `IORegistryEntryCreateCFProperties` on this OS/machine (likely nested inside `BatteryData` or renamed, e.g., `NominalChargeCapacity` / `VirtualTemperature`). Battery temp is already cleanly available from SMC `TB0T`/`TB1T`/`TB2T`.

### 4. NVMe SSD SMART (`IONVMeSMARTInterface` via `NVMeSMARTLib`)
- **Readable without root:** **Yes** (`service=NS_01`, `APPLE SSD AP0512Z`, FW `591.40.3`)
- **Percentage Used (wear):** `1%`
- **Available Spare:** `100%` (threshold `99%`)
- **Temperature:** `24 °C`
- **Data Read / Written:** `61.24 TB` / `33.61 TB`
- **Power On Hours:** `1043` | **Power Cycles:** `392` | **Unsafe Shutdowns:** `15`
- **Media Errors:** `0` | **Critical Warning:** `0x0`

## Quirks & Architecture Notes
1. **No `Ftst` key on `Mac14,9`:** Unlike some older Apple Silicon / Intel Macs where `Ftst` unlocks manual fan mode, `Mac14,9` does not expose `Ftst` at all; manual control is governed directly by `F{i}Md` (`ui8 `, `0` = auto, `1` = forced) + `F{i}Tg` (`flt `).
2. **All read-only telemetry works unprivileged (non-root):** SMC reads, `AppleSmartBattery`, and NVMe SMART (`IONVMeSMARTInterface`) all succeed without `sudo`, as long as the app is **not** App Sandbox-restricted (App Sandbox blocks `IOServiceOpen(AppleSMC)` with `0xe00002e2`).
3. **Thermal sensor filtering:** `Tf*` contains outlier virtual/model keys (`Tf05`/`Tf15`/`Tf25` ~15 °C, `Tf06`/`Tf16`/`Tf26` ~80–89 °C) — M1 UI should use curated sensor groups (`Tp*` max/avg, `Tg*` max/avg, `TH0a`, `TB0T`, `Ts0P`) rather than raw `T*` max.

## Complexity Estimate
- **M1 (Unprivileged Menu-Bar Monitor):** Low (~1–2 sessions). Reuse `ThermaCore` directly in a SwiftUI `MenuBarExtra` app; resolve `BatteryData` raw mAh fields.
- **M2 (Privileged Helper + Heartbeat Fail-Safe):** Medium (~2–3 sessions). Requires code-signed `SMAppService` daemon, XPC protocol, strict RPM clamping (`[F{i}Mn, F{i}Mx]`), heartbeat watchdog restoring `F{i}Md = 0` on disconnect/timeout, and controlled testing with Macs Fan Control stopped.
- **M3 (System Maintenance):** Low (~1 session). SSD TBW/wear tracking and battery health snapshot history.

## Next Steps
1. Inspect `AppleSmartBattery`'s `BatteryData` dictionary to extract `DesignCapacity` / `AppleRawMaxCapacity` (mAh health %).
2. Build M1: lightweight SwiftUI `MenuBarExtra` app (`ThermaApp`) displaying live CPU/GPU/SSD/battery temps, fan RPMs, thermal state, battery cycles/health, and NVMe SSD wear (strictly read-only).
3. Design M2 XPC + `SMAppService` privileged helper spec with heartbeat fail-safe before writing any SMC fan control code.

## M1 Status (2026-12-12)
- `ThermaCore`: `Monitor` actor -> `SensorSnapshot` (curated groups Tp*/Te*/Tg*/TH0a-b/TB0T-TB2T/Ts0P-Ts1P with avg+max, 15..120 C filter, Tf* ignored; fans; thermalState; battery incl. nested `BatteryData` fallback; NVMe SMART refreshed every 60 s). Poll every 2 s off the main actor.
- `ThermaApp`: SwiftUI `MenuBarExtra` (.window), label e.g. `62° 4400`; popover with fans, temps, Maintenance, mock policy picker (disabled, "control arrives in M2"), Quit.
- Strictly read-only: no SMC write path exists (`CThermaIO` has no write selector). Safe next to Macs Fan Control.
- Tests: `swift test` (Swift Testing, grouping/filter/format) pass.

### How to run
```bash
swift test
scripts/build-app.sh      # -> build/Therma.app (LSUIElement, local.therma.app, ad-hoc signed, no sandbox)
open build/Therma.app
```

### Known gaps
- UI not visually verified by the agent (only launch/no-crash check); battery health depends on `BatteryData`/`NominalChargeCapacity` presence — verify in the popover.
- No launch-at-login, no history/trends, no thermalState change notifications.
- Fan policy picker is a mock; control is M2.

## M2 + M3 Status (2026-12-12)
- **Live SMC write verified on `Mac14,9` M2 Pro by owner:** `F0Md=1`/`F1Md=1` + `F0Tg`/`F1Tg` worked on the first try with no `Ftst` unlock required.
- `thermad` (`Sources/thermad`): root helper, `--socket PATH --mode OCTAL --watchdog SEC --dry-run`. Writes isolated in `SMCWriter.swift` (`SMCWriter` protocol, `SMCWriteGuard` whitelist, `GuardedSMCWriter` clamp, `InMemorySMCWriter` fake, `RealSMCWriter`). Real writer also verifies SMC type/size (`ui8 `/1, `flt `/4) before writing.
- Protocol/controller/server/client in `ThermaCore` (`FanController.swift`, `HelperServer.swift`). Socket 0666 (documented rationale in `HelperServer`). Watchdog 6 s, auto on last-client-disconnect, SIGTERM/SIGINT and startup. `auto` while not forced is a no-op (doesn't fight other tools).
- `Profiles.swift`: Apple Silicon M2 Pro tuned curves (`Mac14,9`, fans 2317–6800 RPM, `Tjmax ~105 °C`):
  - **Smart:** `60 °C → 0%`, `72 °C → 25%`, `82 °C → 55%`, `92 °C → 100%` (below 60 °C stays Auto / 0 RPM; ~4200 RPM at 78 °C).
  - **Performance:** `52 °C → 15%`, `65 °C → 40%`, `78 °C → 75%`, `88 °C → 100%` (proactive cooling without jet noise at 65–72 °C).
  - **Silent:** `68 °C → 0%`, `82 °C → 20%`, capped at `maxFraction = 0.20` (~3210 RPM), latched `safetyTemp = 95 °C` (release at `< 91 °C` via `safetyRelease = 4 °C`).
  - **EMA smoothing + hysteresis (`FanPolicyEngine`):** gentle EMA (`tempAlpha = 0.35`, disabled if `>= 1`) dampens brief single-core spikes for `up`/`down` curve evaluation, while `safetyTemp` checks `max(rawTemp, smoothedTemp)` so emergency spikes `≥ 95 °C` trigger immediately without EMA delay. Hysteresis: 3 °C down, 10 s dwell for decreases, +25 %/-10 % range per 2 s step.
  - Manual override (% or Max now, timer; not persisted, fixed % has `overrideSafetyTemp = 95 °C` ceiling, no sensors ⇒ auto); triggers (manual profile choice beats trigger until trigger apps quit; override beats both); settings JSON `~/Library/Application Support/Therma/settings.json` (profile + trigger list).
- App: control loop every 2 s (ping probe → brain → set/auto). Helper unreachable ⇒ no commands, banner shown; sensors unreadable ⇒ auto.
- Tests: 73 Swift Testing tests in 13 suites (incl. hardening suite: watchdog/sleep jump, shutdown race, concurrent multi-client stress, idle-client eviction, chunked/pipelined/fuzz socket inputs, backward clock jump, Performance->Silent clamp, SMC `decodeValue` overflow safety, battery health, corrupt settings backup).
- Packaging: `scripts/build-app.sh` → `build/Therma.app` (+`Contents/Resources/thermad`), `build/Therma.zip` (0 compiler warnings); `scripts/install-helper.sh` / `uninstall-helper.sh` (sudo, owner only).

## Hardening Pass (2026-12-12)
- **P0 — Watchdog, App Nap, Shutdown & Socket Security:**
  - `FanController`: switched default clock to `CLOCK_MONOTONIC_RAW` (advances across macOS sleep), stopped refreshing `lastMessage` on bare `connectionOpened()`, added `shuttingDown` guard rejecting post-shutdown `.set`, rate-limited repeated `tick()` failure logs (max 1/30s).
  - `HelperServer` / `ThermaHelperClient`: `lstat` socket-type check before `unlink`, double-`start()` guard, `SO_SNDTIMEO` (2s), `EINTR` retry on read/write, `POLLERR`/`POLLNVAL` loop exit, immediate disconnect on `.tooLong`, idle-client timeout eviction (`max(watchdog*2, 15)`s, configurable for tests), serialized client mutable state onto `queue`.
  - `thermad`: `SIGPIPE` ignored, strict CLI arg validation (exit 64 on missing/invalid values), `server.stop()` before `controller.shutdown()`, `withExtendedLifetime(sources) { dispatchMain() }`.
  - `ThermaApp`: App Nap assertion (`ProcessInfo.beginActivity`) while running, removed blind heartbeat timer (2s control loop is sole heartbeat), monotonic clock for `ThermaBrain` ticks + `NSWorkspace.didWakeNotification` engine reset, invalid fan limit fallback to `.auto`, helper error surfacing + engine reset on send failure, Launch-at-Login status refresh on popover open (incl. `.requiresApproval`).
- **P1/P2 — IOKit Leaks, Overflow Safety, Policy & Persistence:**
  - `therma_io.c`: fixed `while` condition order in `therma_read_nvme_smart` to prevent leaking the `(maxEntries + 1)`-th `io_service_t` and ensured `iterator` release on error paths.
  - `SMCClient` / `SMCWriter` / `Monitor`: safe `Int(exactly: value.rounded())` float decoding, monotonic `smartInterval`, non-sticky empty `tempKeys`, automatic `SMCClient` reconnect on `SMCError.callFailed`.
  - `SystemMaintenance`: removed invalid `maxCapacity` (%) fallback from `BatteryInfo.healthPercent`.
  - `Profiles`: immediate cap clamp when switching to lower-`maxFraction` profile (e.g. `Performance` → `Silent`), direct transition to `.auto` when stepping below curve start (`c - maxStepDown <= eps`), backward clock jump guard on `minDwell`, corrupt `settings.json` backup to `settings.json.corrupt` on decode failure.
  - `scripts/install-helper.sh`: removed redundant `launchctl kickstart -k` after `bootstrap`.
- **Control Center UI Redesign (2026-12-12):**
  - Redesigned `ThermaApp` menu-bar label (`fan` / `fan.fill` SF Symbol + monospaced temp/RPM) and popover (`300 pt` compact width, native Light/Dark card styling, single-row header with helper status dot + thermal state capsule, conditional warning banner, 4 Control Center mode tiles with active trigger badge + conditional override/trigger status strip, compact telemetry card with 4pt fan progress bars + tooltips + 3 key CPU/GPU/SSD temp chips, 4 `@AppStorage`-persisted collapsible sections for Manual Control / All Sensors / App Triggers with human app names / System Health, and mini-switch Launch at login + Quit footer).
  - Refactored into separate SwiftUI `View` structs with narrow inputs per Apple's `swiftui-specialist` guidelines while preserving 100% of `ThermaModel` logic. Verified `swift test` (73/73) and `scripts/build-app.sh` with 0 warnings.

## v0.1 Publish Readiness (2026-12-13)
- **Reverse-DNS identifiers:** migrated to `io.github.gitpash.therma` (app bundle ID) and `io.github.gitpash.thermad` (LaunchDaemon label/plist/binary; log remains `/var/log/therma-thermad.log`). `install-helper.sh` and `uninstall-helper.sh` automatically bootout and remove legacy `local.therma.thermad` if present.
- **Capability & safety:** `FanCapabilityProbe` (`.controllable` / `.fanless` / `.unsupported(reason)`), read-back verification in `FanController.setLocked`, `thermad --self-test` & `--version`, `therma-probe --report` sanitized compatibility report.
- **App UX (`ThermaApp.swift`):**
  - Fanless / unsupported Macs disable mode tiles & manual control and display a calm non-alarming capability notice (`No controllable fans` / `Unsupported: <reason>`).
  - In-app `HelperInstaller` (`osascript … with administrator privileges`) wired to `Install helper…` / `Reinstall helper…` / `Uninstall helper…` in the warning banner and System Health section, with version-mismatch detection (`helperVersion != ThermaVersion.current`).
  - Notify-only `UpdateChecker` (GitHub Releases API, 24 h rate limit, persisted opt-out toggle in System Health, unobtrusive `Update vX.Y.Z` link in footer opening GitHub in browser).
- **Packaging (`scripts/build-app.sh`):** stamps `ThermaVersion.current` for the duration of the release build (restoring `Version.swift` on exit), bundles `thermad` + `install-helper.sh` + `uninstall-helper.sh` into `Therma.app/Contents/Resources/`, ad-hoc signs, and produces `build/Therma.app`, `build/Therma-${VERSION}-macos-arm64.zip` (+ `build/Therma.zip`), `build/therma-probe-${VERSION}-macos-arm64.tar.gz`, and `build/SHA256SUMS.txt`.
- **OSS docs & CI:** `README.md`, `LICENSE` (MIT), `SECURITY.md`, `CONTRIBUTING.md`, `CHANGELOG.md`, `docs/COMPATIBILITY.md`, `docs/TESTING-ON-ANOTHER-MAC.md`, `.github/` templates & workflows.
- **Verification:** `swift test` (103 tests / 20 suites, 0 warnings), `VERSION=0.1.0 scripts/build-app.sh` (0 warnings, `shasum -a 256 -c SHA256SUMS.txt` OK), `.build/debug/therma-probe --report` and `.build/debug/thermad --dry-run --version` OK.

### Open risks
- Ad-hoc signed app/daemon (no Developer ID notarization); Gatekeeper first-launch note documented in `README.md`.
- Live hardware testing so far covers `Mac14,9` (M2 Pro, macOS 27.2.x); M3/M4 models remain untested until community reports arrive.
- UI layout not visually inspected by the agent (compile + release build verified).
