# Changelog

All notable changes are documented here. Format: [Keep a Changelog](https://keepachangelog.com/en/1.1.0/). Versioning: [SemVer](https://semver.org/).

## [Unreleased]

## [0.1.1] - 2026-12-13

### Fixed
- Set SO_NOSIGPIPE on Unix domain sockets in HelperServer, ThermaHelperClient, and raw socket tests to prevent SIGPIPE crashes on peer disconnects.

## [0.1.0] - 2026-12-13

First public release:

- Menu-bar app with profiles (Auto/Smart/Performance/Silent), manual override with timer, app triggers, launch at login.
- Root helper `thermad` with 6 s watchdog, whitelisted and clamped SMC writes.
- Monitoring: temperatures, fans, thermal state, SSD SMART, battery.
- `therma-probe --report` and `thermad --self-test` for hardware compatibility reports.
- In-app "Install helper…" flow.
- Notify-only update checker (GitHub Releases).
- Bundle IDs renamed to `io.github.gitpash.therma` / `io.github.gitpash.thermad`.
- Verified only on `Mac14,9`. Ad-hoc signed, not notarized.
- Open-source scaffolding: LICENSE (MIT), SECURITY, CONTRIBUTING, CODE_OF_CONDUCT, docs, GitHub CI/release workflows and issue templates.
