# Security Policy

## Reporting a vulnerability

Please report security issues privately through [GitHub's private vulnerability reporting](https://github.com/bencolson/Parity/security/advisories/new), not in a public issue. Only the maintainer can see the report.

Include what you found, how to reproduce it, and which Parity version you used. You'll get an acknowledgement within a few days. Once a fix is released, you'll be credited in the advisory unless you'd rather not be.

## What counts

Parity reads memory cards and writes into Capture One sessions, so the most serious issues are ones that could:

- delete, overwrite or corrupt photos on a card or in a session
- report a card as Safe to Format when it isn't
- tamper with or bypass update signature checks (Sparkle)
- send file paths, media/session filenames, or other personal data off the Mac when diagnostics are meant to strip them

## Supported versions

Only the latest release gets security fixes. Parity updates itself through Sparkle, so the fix reaches users with the next release.
