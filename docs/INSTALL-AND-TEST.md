# Therma — install & live test (M2/M3)

Therma = menu-bar app (`Therma.app`, unprivileged) + root helper `thermad` (LaunchDaemon). The app computes fan targets;
the helper is the only thing that writes SMC (`F{i}Md`, `F{i}Tg` only, RPM clamped to the SMC's Mn/Mx).
**Dead-man switch:** if the helper hears nothing for 6 s, or the last client disconnects, or it gets SIGTERM/SIGINT,
all fans go back to automatic (`F{i}Md = 0`).

Nothing here was run against real hardware by the agent: the live test is yours.

## 0. Build
```bash
swift test               # 103 tests, no root/hardware needed
scripts/build-app.sh     # -> build/Therma.app (+ thermad & helper scripts), release zips, SHA256SUMS.txt
```

## 1. Install the helper
1. **Quit Macs Fan Control** (and any other fan tool) — two writers will fight.
2. Either click **Install helper…** in the app popover, or run `sudo scripts/install-helper.sh`.
   Prints each step; installs `/Library/PrivilegedHelperTools/io.github.gitpash.thermad`, writes
   `/Library/LaunchDaemons/io.github.gitpash.thermad.plist`, removes any legacy `local.therma.thermad`, `launchctl bootstrap system`, waits for `/var/run/therma.sock`.
   Re-running is safe. Log: `/var/log/therma-thermad.log`.
3. `ls -l /var/run/therma.sock` → `srw-rw-rw-` (mode 0666: any local process may talk to it; it can only set fan speed
   within hardware limits or return to auto, and the watchdog caps the damage).

## 2. Live test checklist
1. `open build/Therma.app`. Popover → "Helper connected" (green). If it says "Helper not installed — click Install helper…", click the button or re-run step 1.
2. Note the baseline: fans mode `auto`, RPM in the popover.
3. Choose **Performance**. Within ~2–6 s the temp-driven target should appear (rate-limited ramp, +25 % of range per 2 s). Fan badge → `forced`, RPM climbs toward target. Cross-check with `sudo powermetrics --samplers smc -n1` or `therma-probe` (`.build/debug/therma-probe`, read-only; shows `F0Md=1`, `F0Tg`).
4. Try **Max now** (RPM → ~6800) then **Cancel**; try **Manual** 50 % with timer 15 min (just check it shows "Override ends HH:MM").
5. **Kill test:** `pkill -9 ThermaApp` → within ~6 s (or immediately: socket closes) `therma-probe` shows `F0Md=0`, fans spin down under macOS control. Also check `/var/log/therma-thermad.log` ("last client disconnected…" / "watchdog…").
6. Silent: pick it; fans stay ≤ 35 % of range unless CPU/GPU ≥ 92 °C.
7. App triggers: add a bundle id (e.g. `com.apple.TextEdit`), pick Smart; open that app → mode label "Performance (app trigger)"; quit it → back to Smart. Picking a profile manually while the app runs wins until the app quits.
8. `sudo launchctl bootout system/io.github.gitpash.thermad` (sends SIGTERM) → fans back to auto.
9. Launch at login toggle: toggle on/off (needs the app in a stable location like /Applications to stick).

## 3. Uninstall
```bash
sudo scripts/uninstall-helper.sh    # stops daemon (fans → auto), removes binary, plist, socket, log
```
Remove the app and `~/Library/Application Support/Therma/` if wanted.

## If something goes wrong
- Fans stuck high/forced: `sudo launchctl bootout system/io.github.gitpash.thermad` (restores auto), or reboot — SMC mode resets on reboot.
- Writes fail (log shows `IOConnectCallStructMethod ... root required?` or SMC result errors): Apple Silicon firmware may require
  extra unlock for `F{i}Md`; capture the log line and report it. thermad then restores auto and reports an error to the app.
- Dry run without hardware: `thermad --dry-run --socket /tmp/t.sock` (fake SMC, prints nothing to the SMC), then `echo '{"cmd":"ping"}' | nc -U /tmp/t.sock`.
