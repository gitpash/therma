# Security Policy

## Threat model

Therma ships a root LaunchDaemon (`thermad`, label `io.github.gitpash.thermad`). Anything that runs as root and listens on a socket deserves scrutiny.

**What `thermad` can do:** write SMC keys `F{i}Md` (0/1) and `F{i}Tg` (RPM, clamped to the fan's `Mn`/`Mx`). Nothing else: other keys are rejected by the `SMCWriter` whitelist. It does not execute commands, load files, or accept paths from clients.

**Interface:** unix domain socket `/var/run/therma.sock`, line-delimited JSON, bounded line length. Commands: `set`, `auto`, `ping`, `status`.

**Trust boundary:** the socket is reachable by local users (mode 0666 by default). A hostile local process can therefore set fan speed within hardware limits, or return fans to auto. The worst realistic outcomes are noise, a hotter machine for up to the watchdog window per request stream, or denial of service of the helper. The 6 s watchdog, hardware clamps and macOS's own thermal protections limit the damage. A peer-uid check on the socket (only root and the console user may talk to it) is part of v0.1 hardening; see the [CHANGELOG](CHANGELOG.md) for whether it has shipped.

**Not in scope / known limitations**

- Releases are ad-hoc signed and not notarized. Verify downloads with `SHA256SUMS.txt` and prefer building from source if in doubt.
- The helper binary is installed by an admin-authorised step; a user who can already write as root can obviously replace it.
- Third-party software writing to the SMC can misbehave on untested hardware (see [docs/COMPATIBILITY.md](docs/COMPATIBILITY.md)). That is a safety limitation, not a vulnerability, unless it is triggerable by an unprivileged attacker.

## Reporting a vulnerability

Please use GitHub's **private vulnerability reporting**: Security tab of https://github.com/gitpash/therma > "Report a vulnerability". Do not open a public issue for security problems.

Include: version, macOS version, hardware model, reproduction steps, and impact. This is a hobby project maintained by one person; expect a best-effort response.

## Supported versions

Only the latest release.
