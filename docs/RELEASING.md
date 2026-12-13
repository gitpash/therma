# Releasing

Maintainer notes. Releases are built by GitHub Actions from a tag.

## Cut a release

1. Move `[Unreleased]` entries in `CHANGELOG.md` under a new `## [X.Y.Z] - YYYY-MM-DD` heading.
2. Make sure CI is green on `main`.
3. Tag and push:
   ```bash
   git tag vX.Y.Z
   git push origin vX.Y.Z
   ```
4. The `release` workflow (`.github/workflows/release.yml`):
   - derives `VERSION` from the tag (strips `v`),
   - runs `scripts/build-app.sh`,
   - creates `build/Therma-<version>-macos-arm64.zip`, a `therma-probe` tarball and `SHA256SUMS.txt`,
   - creates the GitHub Release with those assets via `gh release create`. Notes include the unnotarized/quarantine instructions.
5. Download the zip on a clean Mac, verify the checksum, run through [TESTING-ON-ANOTHER-MAC.md](TESTING-ON-ANOTHER-MAC.md).

The workflow expects `scripts/build-app.sh` to honour the `VERSION` environment variable and to output `build/Therma-$VERSION-macos-arm64.zip`. If the script names its output differently, adjust the workflow.

## Current signing status

Ad-hoc signed (`codesign -s -`), not notarized. Users must clear quarantine or use "Open Anyway".

## Later: Developer ID, notarization, Sparkle

Requires a paid Apple Developer Program membership.

1. Create a Developer ID Application certificate; store it (base64 `.p12`) and its password as repository secrets.
2. In the workflow, import it into a temporary keychain and sign with `codesign --options runtime --timestamp -s "Developer ID Application: ..."` (inside-out: `thermad` first, then the app).
3. Notarize: `xcrun notarytool submit Therma.zip --apple-id ... --team-id ... --password <app-specific> --wait`, then `xcrun stapler staple Therma.app` and re-zip.
4. Move the helper to `SMAppService.daemon` (needs a signed bundle with the plist in `Contents/Library/LaunchDaemons`).
5. Add Sparkle for in-app updates (EdDSA key in secrets, appcast hosted on GitHub Pages or Releases). Replaces the notify-only checker.
