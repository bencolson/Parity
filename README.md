# Parity

[![CI](https://github.com/bencolson/Parity/actions/workflows/ci.yml/badge.svg?branch=dev)](https://github.com/bencolson/Parity/actions/workflows/ci.yml)
[![Latest release](https://img.shields.io/github/v/release/bencolson/Parity)](https://github.com/bencolson/Parity/releases/latest)
[![Downloads](https://img.shields.io/github/downloads/bencolson/Parity/total)](https://github.com/bencolson/Parity/releases)
[![License: GPL-3.0](https://img.shields.io/github/license/bencolson/Parity)](LICENSE)
[![macOS 14+](https://img.shields.io/badge/macOS-14%2B-blue?logo=apple)](https://github.com/bencolson/Parity/releases/latest)

An open-source macOS menu bar app for Canon wireless tethering into Capture One. Parity checks that every frame on your camera cards reached the session intact, and repairs or recovers any frame that did not.

Wireless tethering into Capture One can fail silently. A transfer can land as a `crxp` proxy stub—same filename, same file size, valid preview, but zero-filled RAW data past the first 128 KB—or never arrive at all. Parity catches both.

## Download

Download the latest signed and notarized build from [GitHub Releases](https://github.com/bencolson/Parity/releases/latest) (macOS 14+). Updates are delivered automatically via Sparkle.

## What It Does

- **Detects incomplete and dropped transfers.** Watches active Capture One sessions (or added project folders) for unreplaced `crxp` proxies and Canon frame-number gaps, and notifies you which camera card is needed.
- **Shows card coverage.** Tracks verified, unchecked, and incomplete frames on a per-day, per-camera timeline and lists the time ranges still needing cards.
- **Matches cards automatically.** Scans any mounted SD or CFexpress card with a `DCIM/` folder and matches frames by capture identity (timestamp, body serial, and exact size)—unaffected by Capture One renaming or misconfigured camera clocks.
- **Repairs proxies in place.** Replaces incomplete files under their existing Capture One filenames so `.cos` edits, ratings, and crops stay intact, then clears stale preview caches.
- **Recovers missing frames.** Lets you review thumbnails of frames that never transferred, skip test shots, and copy the rest into `Capture/Recovered` or the neighboring Capture folder.
- **Safe to Format check.** Confirms a card has no unresolved proxies, missing frames, anomalies, or unreviewed non-CR3 media (such as `.MP4`, `.CRM`, or `.JPG` files anywhere on the card) before formatting. Memory cards are treated as read-only unless card clearing is enabled in Settings.
- **External backups & wrap notes.** Automatically detects matching Capture One sessions on connected external drives, runs CR3 integrity (and optional `xxHash64`) checks against them, and copies concise wrap notes for handoff.

| Card File | Session State | Result |
|---|---|---|
| Intact CR3 | Intact in Capture or Selects | In Session |
| Intact CR3 | Intact in Trash | In Trash (not re-imported) |
| Intact CR3 | `crxp` stub | Incomplete (repair in place) |
| Intact CR3 | Not present | Missing (review and recover) |
| Intact CR3 | Same moment, different bytes | Anomaly (manual review) |
| Any | Outside project shoot days | Other Shoots (ignored) |

## Verification & Privacy

- **Structural validation & checksums.** Session CR3s are checked for a valid `ftypcrx ` header, clean ISOBMFF box boundaries, and non-zero payload samples. Every repaired or recovered file is streamed to a temporary file, flushed with `F_FULLFSYNC`, verified with `xxHash64`, and atomically renamed into place.
- **Diagnostics.** Optional crash reports and diagnostics can be disabled in Settings › Verification. File and folder names are stripped before anything leaves your Mac.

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

Signing, Sparkle, and Sentry keys are optional and live in the git-ignored `Config/Secrets.xcconfig`; the app builds and runs without them. The matching, scanning, and file-handling logic lives in the `ParityCore` Swift package, which has its own test suite:

```sh
swift test --package-path Packages/ParityCore
```

### Branches

- `dev` is where work happens. Branch from it and open pull requests against it.
- `main` only moves when a release is cut: `dev` is merged in and the release is tagged from `main`, so `main` always matches the latest release.

### Pull requests

- Open an issue first for anything bigger than a small fix, so we can agree on the approach.
- Put logic in `ParityCore` and add tests for it; keep the app target to UI and system integration.
- Parity handles the only copy of someone's photos. Changes must keep its guarantees: cards stay read-only unless card clearing is enabled, files are never overwritten without verification, and nothing is reported as safe that hasn't been checked.
- Follow the [Human Interface Guidelines](https://developer.apple.com/design/human-interface-guidelines/) for UI changes, and include a before/after screenshot.
- CI runs the core tests and an unsigned build on every pull request; both must pass.

Contributions are accepted under the [Contributor License Agreement](CLA.md): you keep the copyright in your work, and grant the project the right to distribute it under the GPL-3.0 and under commercial licences. Every accepted contribution stays available under the GPL-3.0. Tick the agreement box in the pull request template; a CI check confirms it.

## License

Parity is licensed under the [GNU General Public License v3.0](LICENSE). It is free to use on personal and commercial shoots. For commercial licensing in closed-source products, please get in touch.

Parity is an independent project and is not affiliated with, endorsed by, or sponsored by Capture One A/S or Canon Inc.
