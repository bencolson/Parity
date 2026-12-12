# Parity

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

## License

Parity is licensed under the [GNU General Public License v3.0](LICENSE). It is free to use on personal and commercial shoots. For commercial licensing in closed-source products, please get in touch.

Parity is an independent project and is not affiliated with, endorsed by, or sponsored by Capture One A/S or Canon Inc.
