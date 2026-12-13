# Architecture

## Modules (SwiftPM, Swift 6)

| Target | Kind | Role |
|---|---|---|
| `CThermaIO` | C library | Thin IOKit shim: AppleSMC read calls, AppleSmartBattery, NVMe SMART. No write selector. |
| `ThermaCore` | library | `SMCClient` (read-only), `SMCWriter` (whitelisted writes, used by `thermad` only), `FanController` (state machine + watchdog), `HelperServer` / `ThermaHelperClient`, `Profiles` (curves, hysteresis, EMA, override, triggers, `ThermaBrain`), `Monitor`, `SystemMaintenance`. |
| `ThermaApp` | executable | SwiftUI `MenuBarExtra` app. Unprivileged. |
| `thermad` | executable | Root LaunchDaemon. Owns the unix socket and the only SMC write path. |
| `therma-probe` | executable | Read-only CLI for inspection and hardware reports. |

## Processes

```mermaid
flowchart LR
    App["ThermaApp"] -- "unix socket, JSON lines" --> D["thermad (root)"]
    D --> W["SMCWriter (whitelist + clamp)"] --> SMC[(AppleSMC)]
    App --> R["SMCClient (read-only)"] --> SMC
    P["therma-probe"] --> R
```

## IPC protocol

Socket `/var/run/therma.sock`, one JSON object per line, one JSON response per line.

```json
{"cmd":"ping"}
{"cmd":"status"}
{"cmd":"set","rpm":[3000,3200]}
{"cmd":"auto"}
```

- `set` carries one target RPM per fan; `thermad` clamps each to the fan's `Mn`/`Mx`.
- Any valid command counts as a heartbeat. The app sends them periodically.
- Oversized or malformed lines are rejected with an error response.
- `thermad` options: `--socket PATH`, `--mode OCTAL`, `--watchdog SECONDS`, `--dry-run` (fake SMC). `thermad --self-test` is added in v0.1.

## Control loop

Every ~2 s `ThermaBrain` (in the app) reads sensors and picks an effective mode in this precedence: manual override > manual profile choice > app trigger > profile. The profile curve maps a temperature to a fraction of the fan range; an EMA smooths readings, hysteresis avoids flapping, and ramps are rate-limited (+25% of range per 2 s). The result is sent as `set`, or `auto` for the Auto profile. Fixed-percentage overrides have a temperature safety ceiling; missing sensors mean `auto`.

## Safety invariants

1. Only `thermad` writes the SMC; only keys `F{i}Md` and `F{i}Tg`.
2. Targets are always clamped to the SMC-reported `Mn`/`Mx`.
3. Auto is restored on: watchdog timeout (6 s), last client disconnect, SIGTERM/SIGINT, daemon startup, and failed writes.
4. The watchdog clock is monotonic across sleep.
5. App and probe link no write code path.
6. `thermad` refuses to unlink a non-socket at its socket path and refuses to start twice.
