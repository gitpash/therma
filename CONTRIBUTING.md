# Contributing

Thanks for helping. Therma touches firmware-level fan control, so a few rules are strict.

## Setup

- Swift 6 toolchain (swift-tools-version 6.0), macOS 14+ deployment target, Apple Silicon.
- `swift build && swift test`

## Rules

1. **Tests must not need hardware or root.** Use the fake SMC / `--dry-run` paths. `swift test` must pass on a CI runner (macOS VM without fans).
2. **`SMCClient` is read-only.** It and `CThermaIO` must never gain a write path. The app and `therma-probe` link them.
3. **`SMCWriter` is the only writer and stays whitelisted.** Only `F{i}Md` and `F{i}Tg`, values validated and clamped. Adding a key to the whitelist needs a justification in the PR, a unit test, and evidence from real hardware.
4. **Every exit path restores auto.** New code paths that can leave fans forced need a watchdog or explicit restore, with a test.
5. Warnings are errors in CI. Keep strict concurrency clean.
6. No secrets, no telemetry, no network calls except the notify-only update check.

## Hardware reports (most valuable contribution)

1. Build or download a release, see [docs/TESTING-ON-ANOTHER-MAC.md](docs/TESTING-ON-ANOTHER-MAC.md).
2. Run `therma-probe --report` and `sudo thermad --self-test` (see [docs/COMPATIBILITY.md](docs/COMPATIBILITY.md)).
3. Open an issue with the **Hardware report** template and paste the output. Review it first: it should contain no personal data, but check.

## Pull requests

Small, focused, with tests. Fill in the PR template. Be kind: see [CODE_OF_CONDUCT.md](CODE_OF_CONDUCT.md).
