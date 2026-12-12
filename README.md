# Parity

An open-source macOS menu bar app for Canon wireless tethering into Capture One. Parity checks that every frame on your camera cards reached the Capture One session intact, and repairs or recovers any frame that did not.

Wireless tethering into Capture One can fail silently. A transfer can land as a `crxp` proxy stub—same filename, same file size, valid preview, but zero-filled RAW data past the first 128 KB—or fail to arrive altogether. Parity detects both.

## Features

- **Incomplete transfer detection.** Watches Capture One sessions for `crxp` proxy files (`crxpcrxp` header instead of `ftypcrx `) and sends a notification identifying the camera body whose card is needed.
- **Per-day timeline and card requests.** Displays a timeline per shoot day with one lane per camera body (verified, unchecked, or incomplete). **Cards Needed** lists each camera body and time range not yet checked against a card.
- **Automatic card scanning.** Scans any mounted SD or CFexpress volume containing a `DCIM/` directory. Matches every CR3 by capture identity (`DateTimeOriginal` + sub-seconds + body serial + exact file size), independent of Capture One renaming.
- **In-place proxy repair.** Replaces incomplete proxy files from the card under their existing Capture One filenames so `.cos` adjustments, ratings, and crops remain attached. Clears stale `.cop`, `.cot`, and `.cof` preview caches (after Capture One quits if it is running).
- **Missing frame recovery.** Opens a thumbnail review window for frames that never transferred, allowing you to skip test shots and recover selected frames into `<Session>/Capture/Recovered` using their original camera filenames.
- **Shoot-day filtering.** Ignores files from older shoots on reused cards outside the active project's shoot window (with a 3-hour buffer).
- **Camera clock compensation.** Estimates per-body clock offset from the median gap between EXIF capture time and wireless file arrival time, compensating automatically for misconfigured camera clocks or timezones.
- **Safe to Format check.** Marks a card safe to format only when no incomplete files remain to repair, no missing frames or anomalies await review, and no incomplete files within the card's time range are absent from the card.
- **Optional card clearing.** Optionally deletes verified and skipped frames from the card (with byte-for-byte checksum verification enabled by default). Files from other shoots require a separate confirmation. Parity treats memory cards as read-only unless card clearing is enabled in Settings.

| Card File | Session State | Result |
|---|---|---|
| Intact CR3 | Intact copy in Capture or Selects | In Session |
| Intact CR3 | Intact copy in Trash | In Trash (not re-imported) |
| Intact CR3 | `crxp` stub with matching identity | Incomplete (repair in place) |
| Intact CR3 | Not present | Missing (review and recover) |
| Intact CR3 | Same capture moment, different bytes | Anomaly (manual review) |
| Any | Outside project shoot days | Other Shoots (ignored) |

## Verification

- **Structural CR3 validation.** A session file counts as intact when it carries an `ftypcrx ` header, has an ISOBMFF box chain ending cleanly at EOF, and contains no zero-filled blocks across ten payload samples.
- **Checksum-verified writes.** Repairs and recoveries stream from the card to a hidden temporary file in the destination directory, `F_FULLFSYNC` to disk, verify the xxHash64 digest against the source, atomically rename into place, and re-verify the final file. Every operation is logged to `~/Library/Application Support/Parity/audit.jsonl`.
- **Optional full-card checksum verification.** Enable **Verify checksums for all frames** in Settings › Verification to require a byte-for-byte xxHash64 check of every intact frame before marking a card safe to format.

## Architecture

```text
Packages/ParityCore   Zero-dependency Swift package (unit-tested)
  CR3Inspector        ISOBMFF walk, Canon CMT1/CMT2/CMT3 TIFF metadata, crxp detection, preview JPEG
  XXHash64            Streaming xxHash64
  Project             Session discovery, incremental SQLite cache, clock calibration, shoot window
  Cards               DCIM volume discovery (by volume UUID) and read-only scanning
  Reconciler          Matching logic and Safe to Format gate
  Timeline            Per-day, per-body coverage lanes and card requests
  Operator            Repair, recover, verify, delete, and preview-cache purge
  IndexStore          SQLite index and resolution state (~/Library/Application Support/Parity)

Parity/               SwiftUI MenuBarExtra macOS app (Sparkle, Sentry, SMAppService)
```

## Building from Source

Requires macOS 14+, Xcode 16+, and [XcodeGen](https://github.com/yonaskolb/XcodeGen) (`brew install xcodegen`).

```sh
swift test --package-path Packages/ParityCore
xcodegen generate
open Parity.xcodeproj
```

Debug builds work without signing keys, Sparkle configuration, or a Sentry DSN.

To generate a synthetic demo session and card volume for local testing:

```sh
PARITY_FIXTURE_DIR=/tmp/parity-demo swift test --package-path Packages/ParityCore --filter writeDemoFixture
hdiutil create -fs ExFAT -volname EOS_DIGITAL -srcfolder /tmp/parity-demo/Card /tmp/card.dmg
hdiutil attach /tmp/card.dmg
```

Setting `PARITY_SNAPSHOT=/tmp/parity.png` when launching a Debug build renders the expanded menu bar popover to a PNG after initial scanning.

## Releasing

Parity can be built and signed locally with `scripts/release.sh` or automatically via GitHub Actions when pushing a `v*` tag (`.github/workflows/release.yml`).

### Local Release Build

Put local build secrets in `Config/Secrets.xcconfig` (git-ignored) or pass them as environment variables:

```sh
VERSION=v0.1.0 ./scripts/release.sh all
```

Available steps in `scripts/release.sh`:

- `build` — generates the Xcode project, archives a signed Release build with full dSYMs, exports `build/export/Parity.app`, and verifies code signing.
- `notarize` — submits `Parity.app` to Apple notarization (using `NOTARY_PROFILE` from Keychain or `ASC_KEY_*`), staples and validates Gatekeeper, and writes `build/Parity-<version>.zip`.
- `dsym` — uploads `build/Parity.xcarchive/dSYMs` (with sources) to Sentry via `sentry-cli`.
- `appcast` — generates an EdDSA-signed Sparkle `appcast.xml`.
- `all` — runs `build`, `notarize`, `dsym`, and `appcast` in sequence.

### GitHub Actions Release

Push a `v*` tag to run tests, build, sign, notarize, upload dSYMs to Sentry, update the Sparkle appcast, and publish a GitHub Release. Configure the following repository secrets:

| Secret | Source |
|---|---|
| `SPARKLE_PUBLIC_KEY`, `SPARKLE_PRIVATE_KEY` | `./scripts/setup-sparkle-keys.sh` |
| `MACOS_CERTIFICATE_P12`, `MACOS_CERTIFICATE_PASSWORD` | Developer ID Application certificate (`.p12`, base64) |
| `APPLE_TEAM_ID` | Apple Developer Membership |
| `ASC_KEY_ID`, `ASC_ISSUER_ID`, `ASC_KEY_P8` | App Store Connect API key for notarization |
| `SENTRY_DSN` | Sentry project Client Keys |
| `SENTRY_AUTH_TOKEN`, `SENTRY_ORG`, `SENTRY_PROJECT` | Sentry dSYM upload (optional) |

## Privacy & Diagnostics

Crash reports and diagnostics can be toggled off at any time in Settings › Verification. File and folder paths are scrubbed before any diagnostic payload leaves the Mac.
