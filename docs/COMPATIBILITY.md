# Compatibility

| Model identifier | Machine | macOS | Status | Notes |
|---|---|---|---|---|
| `Mac14,9` | MacBook Pro 14" (M2 Pro) | 27.x | **Verified** | 2 fans, 2317-6800 RPM, no `Ftst` key |
| `Mac14,10` | MacBook Pro 16" (M2 Pro) | - | Untested | |
| `Mac14,5`, `Mac14,6` | MacBook Pro 14"/16" (M2 Max) | - | Untested | |
| `Mac15,x` | M3 family | - | Untested | See hypotheses below |
| `Mac16,x` | M4 family | - | Untested | See hypotheses below |
| Fanless Macs (e.g. MacBook Air) | Apple Silicon | - | Monitoring only | Detected as fanless (`FNum=0`); fan controls disabled |
| Intel Macs | - | - | Out of scope | |

## What "verified" means

On that exact model and macOS version, a human ran the live test (see [INSTALL-AND-TEST.md](INSTALL-AND-TEST.md)): the helper installs, profile changes move the fans, `Max now` reaches the maximum, killing the app returns fans to auto, and uninstalling restores everything. "Untested" does not mean "broken", only that nobody has confirmed it.

## Known risks on M3/M4 (hypotheses, not facts)

- Some reports for newer Apple Silicon suggest that writing `F{i}Md` may require an unlock key (commonly called `Ftst`) first. On `Mac14,9` that key does not exist and is not needed. Therma does not write it, and will only do so in a later release if verified on real hardware.
- On newer macOS/SoC combinations the system thermal daemon (`thermalmonitord`) might override or reset manual fan targets shortly after they are written. If so, fan control would appear to "not stick".
- Fan counts, RPM ranges and sensor key names differ between models; temperature groupings may be incomplete.

If writes fail, `thermad` restores auto and reports an error; it should not leave fans forced.

## Submit a hardware report

1. Read-only probe (no root):
   ```bash
   therma-probe --report > therma-report.txt
   ```
   (`--report` is part of v0.1; on older builds run plain `therma-probe`.)
2. Helper self-test (root; exercises the write path with restore):
   ```bash
   sudo thermad --self-test
   ```
   Close other fan tools first. Fans may briefly change speed, then return to auto.
3. Open an issue using the **Hardware report** template, paste both outputs, add the macOS version and whether fans responded in the app.

Step-by-step: [TESTING-ON-ANOTHER-MAC.md](TESTING-ON-ANOTHER-MAC.md).
