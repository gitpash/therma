# Testing on another Mac

Checklist for testing a release on a second Apple Silicon Mac. Nothing here is verified on that machine yet, so go in expecting surprises. Keep a terminal open the whole time.

## Prepare
- [ ] Note the model: `sysctl -n hw.model` and `sw_vers`.
- [ ] Quit Macs Fan Control or any other fan tool.
- [ ] Save your work; you may need to reboot if something misbehaves (reboot resets SMC fan mode).

## Install
- [ ] Download `Therma-<version>-macos-arm64.zip` and `SHA256SUMS.txt` from Releases. `shasum -a 256 -c SHA256SUMS.txt` (ignore lines for files you did not download).
- [ ] Unzip, move `Therma.app` to `/Applications`.
- [ ] `xattr -dr com.apple.quarantine /Applications/Therma.app` (or System Settings > Privacy & Security > Open Anyway).

## Read-only first
- [ ] Download the `therma-probe` tarball, run `./therma-probe --report > report.txt`. Skim it for personal data.
- [ ] Open Therma without the helper. Do temperatures and fan RPMs look plausible?

## Write path
- [ ] `sudo thermad --self-test` (from the bundle: `/Applications/Therma.app/Contents/Resources/thermad`). Note the result and any error.
- [ ] In Therma click **Install helper…**, enter the admin password. Status should become "Helper connected".
- [ ] Choose Performance: fans should climb within a few seconds. Choose Silent, then Auto.
- [ ] **Max now**, then Cancel.
- [ ] Kill test: `pkill -9 ThermaApp`. Within ~6 s `therma-probe` should show `F0Md=0` (auto).
- [ ] Sleep the Mac, wake it: fans should be in auto until the app reconnects.

## Emergency
- Fans stuck high: `sudo launchctl bootout system/io.github.gitpash.thermad`, or reboot.
- Log: `/var/log/therma-thermad.log`.

## Uninstall
- [ ] `sudo /Applications/Therma.app/Contents/Resources/uninstall-helper.sh` if bundled, otherwise `sudo scripts/uninstall-helper.sh` from the source checkout. Delete the app.

## Send back
- Model identifier, macOS version, `report.txt`, `--self-test` output, whether each checklist item passed, and the last lines of `/var/log/therma-thermad.log` if anything failed. Use the **Hardware report** issue template.
