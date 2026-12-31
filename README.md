# Parity

[![CI](https://github.com/bencolson/Parity/actions/workflows/ci.yml/badge.svg?branch=dev)](https://github.com/bencolson/Parity/actions/workflows/ci.yml)
[![Latest release](https://img.shields.io/github/v/release/bencolson/Parity)](https://github.com/bencolson/Parity/releases/latest)
[![Downloads](https://img.shields.io/github/downloads/bencolson/Parity/total)](https://github.com/bencolson/Parity/releases)
[![License: GPL-3.0](https://img.shields.io/github/license/bencolson/Parity)](LICENSE)
[![macOS 14+](https://img.shields.io/badge/macOS-14%2B-blue?logo=apple)](https://github.com/bencolson/Parity/releases/latest)

An open-source macOS menu bar app for Capture One sessions: a **wireless tether watchdog** for Canon shoots and a **verified backup manager** for Capture One sessions.

Wireless tethering into Capture One can fail silently—a transfer can land as a `crxp` proxy stub (same filename, same file size, valid preview, zero-filled RAW data past the first 128 KB) or never arrive at all. Parity catches both, repairs or recovers frames from camera cards, and keeps your Capture One sessions synced and `xxHash64`-verified across external backup drives through wrap. On shoots without Canon wireless tethering, you can skip card verification per session and use Parity purely to manage and verify Capture One session backups.

## Download

Download the latest signed and notarized build from [GitHub Releases](https://github.com/bencolson/Parity/releases/latest) (macOS 14+). Updates are delivered automatically via Sparkle.

## What It Does

### Wireless Tether & Card Verification

- **Detects incomplete and dropped transfers.** Watches active Capture One sessions (or added project folders) for unreplaced `crxp` proxies and jumps in each camera's shot counter, and notifies you which camera card is needed. The counter check covers Canon CR3 and also reads Nikon NEF, Sony ARW, Fujifilm RAF, Phase One IIQ, and camera JPEGs in the session; the card, repair, and Safe to Format checks below are for CR3 only.
- **Shows card coverage.** Tracks verified, skipped, unchecked, and incomplete frames on a per-day, per-camera timeline and lists the time ranges still needing cards. Card verification can be skipped for a whole session.
- **Matches cards automatically.** Scans any mounted SD or CFexpress card with a `DCIM/` folder and matches frames by capture identity (timestamp, body serial, and exact size)—unaffected by Capture One renaming or misconfigured camera clocks.
- **Repairs proxies in place.** Replaces incomplete files under their existing Capture One filenames so `.cos` edits, ratings, and crops stay intact, then clears stale preview caches after Capture One quits.
- **Recovers missing frames.** Lets you review thumbnails of frames that never transferred, skip test shots, and copy the rest into `Capture/Recovered` or the neighboring Capture folder.
- **Safe to Format check.** Checks a card has no unresolved proxies, missing frames, anomalies, or unreviewed non-CR3 media (such as `.MP4`, `.CRM`, or `.JPG` files anywhere on the card) before formatting. Memory cards are treated as read-only unless card clearing is enabled in Settings.

| Card File | Session State | Result |
|---|---|---|
| Intact CR3 | Intact in Capture or Selects | In Session |
| Intact CR3 | Intact in Trash | In Trash (not re-imported) |
| Intact CR3 | `crxp` stub | Incomplete (repair in place) |
| Intact CR3 | Not present | Missing (review and recover) |
| Intact CR3 | Same moment, different bytes | Anomaly (manual review) |
| Any | Outside project shoot days | Other Shoots (ignored) |

### Session Backup & Integrity

- **Automatic discovery & freshly formatted drives.** Discovers matching Capture One sessions on connected external drives within seconds of a copy appearing, suggests matching folders for new sessions on known drives, and offers newly formatted drives (1 TB+ in Disk Utility) as backup destinations in the menu and via notification.
- **Verify Only or Sync per destination.** Choose **Verify Only** or one-way **Sync** when adding each backup (or set a default for all new backups in **Settings › Backups**). Selecting a drive always targets `<drive>/<session name>/`, never the whole drive. Same-drive backups are allowed with a clear warning that they won't survive that drive failing.
- **Full-session one-way sync.** Copies RAWs, video clips, `CaptureOne/Settings*` adjustments, `Output/` exports, and live-safe `.cosessiondb` SQLite snapshots while skipping Capture One preview caches, `_Parity`, and NAS snapshot/recycle directories. Starts automatically when shooting pauses, yields immediately when shooting resumes, resumes interrupted large files mid-transfer without re-reading copied bytes, and can fan out a single source read across multiple backup drives simultaneously. Transfer parameters tune automatically per drive, with overrides for small and large files in **Settings › Advanced**.
- **Zero-copy moves & `_Parity` archiving.** Matches renamed or moved CR3s by camera metadata and other files by inode/hash so moves happen in place on the backup drive without re-copying. Removed or overwritten files move into `<BackupSession>/_Parity/<timestamp>/` instead of being permanently deleted (configurable in **Settings › Backups**).
- **Trial Sync & substantial-change holds.** Automatically holds syncs that propose bulk removals or large overwrites/archives and opens a resizable **Trial Sync** window listing every planned copy, overwrite, move, archive, and skip so you can inspect and confirm before anything changes on disk.
- **Wrong-session & backup-only guards.** Warns immediately if a backup session is opened in Capture One instead of the master session on internal storage (without following the backup as the primary session), and alerts if any frames exist only on backup storage without a copy in the master session—protecting them from being archived by sync.
- **Background verification & self-healing.** Verifies CR3s, video clips, sidecars, and exports byte-for-byte with `xxHash64` while shooting is idle, pausing cleanly mid-file if shooting resumes. Tracks file change times (`ctime`) to catch silent corruption or files altered by other tools even when modified dates stay the same, repairs damaged backup copies automatically on the next sync, and fixes timestamp-only drift in place without recopying.
- **Slow drive alerts.** Tells you when a backup drive drops below half its normal write speed for 30 seconds or more—typically an SSD's write cache filling up—and remembers each drive's usual speed so it also notices drives that are already slow when a backup starts.
- **Transfer logs & wrap report.** Writes human-readable daily transfer logs for backup runs, and copies a concise wrap summary of card coverage, anomalies, and backup status to the clipboard—showing live progress and posting a notification when a long backup check finishes.

> **Looking for a more customisable DIT backup tool?** Parity is focused on Capture One sessions and intentionally stays lightweight and opinionated. For more customisable or comprehensive backup and offload workflows (such as dedicated DIT work), I recommend [Mirror](https://mirror.fainimade.com/capture-one-backup/) (Brian Faini) or [OffShoot](https://hedge.co/products/offshoot).

## Parity Squawk for iPhone & iPad

**Parity Squawk** is the companion app for Parity, built for an iPhone in your pocket or an iPad mini on the cart. It's in development and not yet on the App Store.

- **Status at a glance.** The session, card, backup drives, timeline and any notices, laid out like Parity's menu bar panel. On an iPad mini in landscape they spread across two columns.
- **Wrap report.** Read the wrap report on the phone, copy it, or share it straight to email or messages.
- **Alerts.** Wrong session open, dropped frames, incomplete transfers, low space, checksum mismatches and more, with the ones that can cost frames sent as Time Sensitive. Each kind can be turned off.
- **Back up from the set.** **Back Up Now**, **Pause** and **Verify Checksums** from the phone. A backup on a Safety Hold says why it stopped and how to sort it out on the Mac, where those decisions always stay.
- **Private by design.** Pair by scanning a code in Parity on the Mac (**Settings › Squawk**), with no account. Messages are end-to-end encrypted (Curve25519 and ChaCha20-Poly1305), so neither Apple nor the relay can read session, client or drive names. Each phone is paired as a **Controller** or a read-only **Viewer**.

Pairing with the Mac arrives in a coming Parity update. Until then the app runs on a built-in demo. Progress is tracked in [#105](https://github.com/bencolson/Parity/issues/105).

## Verification, Safety & Privacy

Built with assistance from coding agents, directed, reviewed, and shot-tested by a working digital tech, DIT, and software developer. See [SAFETY.md](SAFETY.md) for how Parity is designed to protect your files, the automated tests that check each rule, and how to check Parity's output independently with Verify Only mode or `xxhsum`.

- **Structural validation, preflight checks & checksums.** Session CR3s are checked for a valid `ftypcrx ` header, clean ISOBMFF box boundaries, and non-zero payload samples. Before syncing, Parity probes destination volumes for free space, FAT32 4 GB limits, case-sensitivity collisions, and open Capture One backup sessions. Every repaired, recovered, or synced file is streamed to a temporary file, flushed to disk, verified with native `xxHash64`, and atomically committed into place, with `ctime`-tracked records to detect later tampering.
- **Diagnostics.** Optional crash reports and anonymous release-health session counts can be disabled in **Settings › Advanced**. File paths and known media or session filenames are stripped before anything leaves your Mac.

## Contributing

Bug reports, field reports from real shoots, and pull requests are all welcome.

### Reporting a problem

[Open an issue](https://github.com/bencolson/Parity/issues/new) and include:

- Parity, macOS, and Capture One versions
- Camera model(s) and how you were transferring (wireless tether, FTP, cable, card import)
- What Parity showed and what you expected. A screenshot of the menu bar panel helps.

If Parity reported a frame as missing, the ⓘ next to the count gives file names, locations, and the frames around it; pasting that into the issue saves a round trip. Leave out anything you'd rather not share, such as client or session names. Please don't attach CR3 files unless asked.

Security issues: please report them privately through [GitHub security advisories](https://github.com/bencolson/Parity/security/advisories/new) rather than a public issue. See [SECURITY.md](SECURITY.md).

### Building from source

Requires Xcode 26 and [XcodeGen](https://github.com/yonaskolb/XcodeGen) (`brew install xcodegen`).

```sh
xcodegen generate
open Parity.xcodeproj
```

The `Parity` scheme builds the Mac app and `ParityiOS` builds Parity Squawk. Signing, Sparkle, and Sentry keys are optional and live in the git-ignored `Config/Secrets.xcconfig`; the app builds and runs without them. The matching, scanning, and file-handling logic lives in the `ParityCore` Swift package, alongside `ParityCompanionProtocol` (what the Mac and Parity Squawk exchange, and its encryption). Both have test suites:

```sh
swift test --package-path Packages/ParityCore
```

### Branches

- `dev` is where work happens. Branch from it and open pull requests against it.
- `main` only moves when a release is cut: `dev` is merged in and the release is tagged from `main`, so `main` always matches the latest release.

### Pull requests

- Open an issue first for anything bigger than a small fix, so we can agree on the approach.
- Put logic in `ParityCore` and add tests for it; keep the app target to UI and system integration.
- Parity handles the only copy of someone's photos. Changes must keep its safety rules: cards stay read-only unless card clearing is enabled, files aren't overwritten without verification, and nothing is reported as safe that hasn't been checked.
- Follow the [Human Interface Guidelines](https://developer.apple.com/design/human-interface-guidelines/) for UI changes, and include a before/after screenshot.
- CI runs the core tests and an unsigned build on every pull request; both must pass.

Contributions are accepted under the [Contributor License Agreement](CLA.md): you keep the copyright in your work, and grant the project the right to distribute it under the GPL-3.0 and under commercial licences. Every accepted contribution stays available under the GPL-3.0. Tick the agreement box in the pull request template; a CI check confirms it.

## License

Parity is licensed under the [GNU General Public License v3.0](LICENSE). It is free to use on personal and commercial shoots. For commercial licensing in closed-source products, please get in touch.

Parity is provided "as is", without warranty of any kind (sections 15 to 17 of the licence). Keep independent backups and check what matters before formatting a card or wiping a drive; see [SAFETY.md](SAFETY.md#no-warranty).

Parity is an independent project and is not affiliated with, endorsed by, or sponsored by Capture One A/S or Canon Inc.
