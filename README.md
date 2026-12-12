# Parity

A macOS menu bar app for Canon wireless tethering into Capture One. It checks that every frame on the cards actually reached the session intact, and rebuilds or recovers any frame that didn't.

Wireless tether into Capture One fails silently. A shot can arrive as a **crxp proxy**: the file has the correct size and shows a preview, but past the first 128 KB the RAW data is all zeros. File counts, filenames and sizes all look fine. A shot can also never arrive at all. Parity catches both.

## What it does

- **Flags proxy files** in the session as they appear (header `crxpcrxp` instead of `ftypcrx `) and sends a notification naming the camera body to grab the card from.
- **Asks for cards.** Each shoot day gets a timeline with one lane per camera body: green means checked against a card, grey means no card seen yet, red means proxy only. "Cards to insert" lists the body and time range of every stretch not yet covered by a card.
- **Scans any inserted SD or CFexpress card** automatically (any volume with a `DCIM/`, never a hardcoded `/Volumes/EOS_DIGITAL`). It matches every CR3 by capture identity: DateTimeOriginal + SubSec + body serial + exact size. Filenames, file sizes and mtimes are never used as the match key.
- **Rebuilds proxies in place** from the card. The file keeps its Capture One name, so `.cos` edits, ratings and crops stay attached. Then Parity clears the stale `.cop/.cot/.cof` preview caches so Capture One regenerates previews. If Capture One is running, that happens when it quits.
- **Recovers frames that never transferred** into `<Session>/Capture/Recovered`, keeping the camera filename. A thumbnail review comes first, so test shots can be skipped.
- **Ignores older shoots** on reused cards. A card file only counts if it falls on a shoot day present in the sessions (plus a 3-hour buffer).
- **Compensates for wrong camera clocks.** Wireless tether lands each file within seconds, so the median gap between EXIF time and file creation time is that body's clock error. Parity detects it per body serial (wrong timezone, a clock two weeks behind) and corrects for it.
- **Safe to Format gate** per card. A card shows "Safe to format" only when it has no proxies left to rebuild, no unreviewed missing shots, no anomalies, and no proxies in its time span missing from it. Bodies are assumed to write to both slots as backups.
- **Optional card clearing.** Parity can delete verified shots from the card (xxHash64 compared with the session copy first) plus shots you skipped in review, so the card goes back into the camera empty. Files from other shoots are a separate, explicit action. Parity never writes to a card otherwise.

| Card file | Session state | Result |
|---|---|---|
| Intact CR3 | Intact copy in Capture/Selects | ✅ In session |
| Intact CR3 | Intact copy in Trash | Reported as trashed, not re-imported |
| Intact CR3 | crxp stub with same identity | **Rebuild in place** |
| Intact CR3 | nothing | **Missing**, review then recover |
| Intact CR3 | same moment, different bytes | Anomaly for manual review |
| Any | outside shoot days | Ignored |

## Verification

- **Valid CR3 = complete.** A session file counts as intact when it has an `ftypcrx ` header, an ISOBMFF box chain that ends exactly at EOF (catches truncation), and no zero-filled blocks among ten payload samples.
- **xxHash64 on every write.** Repairs and recoveries go card → hidden temp file in the destination folder → `F_FULLFSYNC` → hash the source stream and re-read the temp from disk → atomic `rename` → re-hash the final file. Every operation is appended to `~/Library/Application Support/Parity/audit.jsonl`.
- **Optional xxHash64 on everything** (Settings › Verification) compares every intact shot byte-for-byte with its card copy before the card can be formatted.

### Shutter count vs. serial

Parity identifies bodies by **BodySerialNumber** (EXIF 0xA431), falling back to the Canon MakerNote internal serial. It does not use shutter count. Canon CR3 files don't reliably carry a shutter actuation count, and a global count wouldn't help anyway: (serial, DateTimeOriginal, SubSecTimeOriginal, size) already identifies every frame, even at 30 fps. Parity also reads the MakerNote **FileNumber** (the camera's own frame counter, which survives Capture One renaming) for future gap detection.

## Architecture

```
Packages/ParityCore   zero-dependency Swift package (unit-tested)
  CR3Inspector        ISOBMFF walk, Canon uuid → CMT1/CMT2/CMT3 TIFF parse, crxp detection, preview JPEG
  XXHash64            streaming xxHash64
  Project             session discovery, cached incremental scan, clock calibration, shoot window
  Cards               DCIM discovery (volume UUID), sequential read-only scan
  Reconciler          decision tree + Safe-to-Format gate
  Timeline            per-day/per-body coverage lanes + card requests
  Operator            repair / recover / verify / delete, preview-cache purge
  IndexStore          SQLite cache + resolutions (~/Library/Application Support/Parity)
Parity/               SwiftUI MenuBarExtra app, Sparkle, Sentry, SMAppService
```

## Building

Requires Xcode 16+ and [XcodeGen](https://github.com/yonaskolb/XcodeGen) (`brew install xcodegen`).

```sh
swift test --package-path Packages/ParityCore    # core tests
xcodegen generate && open Parity.xcodeproj       # app
```

Debug builds skip Sparkle (no signing key) and Sentry (no DSN). `PARITY_SNAPSHOT=/tmp/p.png` renders the menu panel to a PNG after launch. To generate a demo session and card:

```sh
PARITY_FIXTURE_DIR=/tmp/parity-demo swift test --package-path Packages/ParityCore --filter writeDemoFixture
hdiutil create -fs ExFAT -volname EOS_DIGITAL -srcfolder /tmp/parity-demo/Card /tmp/card.dmg && hdiutil attach /tmp/card.dmg
```

## Releasing (GitHub Releases + Sparkle)

Push a `v*` tag. `.github/workflows/release.yml` tests, archives, signs with Developer ID, notarizes, staples, builds `appcast.xml` (keeping history), uploads dSYMs to Sentry, and publishes the GitHub Release. The app reads `https://github.com/bencolson/Parity/releases/latest/download/appcast.xml` and checks and installs updates automatically by default.

One-time setup, as repository secrets:

| Secret | Source |
|---|---|
| `SPARKLE_PUBLIC_KEY`, `SPARKLE_PRIVATE_KEY` | `./scripts/setup-sparkle-keys.sh` |
| `MACOS_CERTIFICATE_P12`, `MACOS_CERTIFICATE_PASSWORD` | Developer ID Application cert exported as .p12, base64 |
| `APPLE_TEAM_ID` | developer.apple.com › Membership |
| `ASC_KEY_ID`, `ASC_ISSUER_ID`, `ASC_KEY_P8` | App Store Connect API key (notarization) |
| `SENTRY_DSN` | Sentry project › Client Keys |
| `SENTRY_AUTH_TOKEN`, `SENTRY_ORG`, `SENTRY_PROJECT` | optional, for dSYM upload |

Diagnostics: Sentry captures crashes, app hangs, operation errors and 20% of traces. Users can switch it off in Settings. File and folder paths are scrubbed before anything is sent.
