## What and why

## Checklist
- [ ] `swift build` has no warnings and `swift test` passes (no hardware or root needed)
- [ ] `SMCClient` / `CThermaIO` remain read-only
- [ ] SMC writes still go only through the `SMCWriter` whitelist (`F{i}Md`, `F{i}Tg`); any new key is justified and tested
- [ ] Every new path that can force fans restores auto on exit/failure
- [ ] Docs / CHANGELOG updated if behaviour changed
- [ ] Tested on hardware (model + macOS): <!-- or "not applicable" -->
