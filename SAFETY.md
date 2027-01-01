# Safety & Verification

Built with assistance from coding agents, directed, reviewed, and shot-tested by a working digital tech, DIT, and software developer. Every change runs the automated test suite in [CI](.github/workflows/ci.yml) before merging, and you don't need to take any of it on trust.

## How Parity is designed to protect your files

These are the rules Parity's code is written to follow, each with the tests that check it. They describe how Parity is designed to behave, not a promise that it can't go wrong: see [No warranty](#no-warranty) below.

- Your master session stays read-only during backups. Parity only writes to a session when you trigger a card repair, recovery, or backup-only capture recovery, and it is built not to overwrite existing files ([`OperatorSafetyTests`](Packages/ParityCore/Tests/ParityCoreTests/RobustnessTests.swift), [`BackupSafetyTests`](Packages/ParityCore/Tests/ParityCoreTests/BackupSafetyTests.swift)).
- Backups archive rather than delete. Removed or replaced files move into `_Parity/<timestamp>/`, `.cosessiondb` keeps a 10-version history, and prompted `_Parity` rotation refuses to delete camera RAWs or videos that no longer exist in `Capture` or `Selects` ([`BackupSyncTests`](Packages/ParityCore/Tests/ParityCoreTests/BackupSyncTests.swift), [`BackupArchiveReclaimerTests`](Packages/ParityCore/Tests/ParityCoreTests/BackupArchiveReclaimerTests.swift)).
- Cards are read-only by default. With card clearing enabled, Parity refuses to delete a frame whose session copy differs or became a `crxp` stub ([`OperatorSafetyTests`](Packages/ParityCore/Tests/ParityCoreTests/RobustnessTests.swift)).
- Copies are checked off disk before commit. Files stream to a temp file, flush, evict from the macOS page cache (`F_NOCACHE`), hash back off the drive with `xxHash64`, pass CR3 structure checks, and commit atomically via `rename(2)` plus directory `F_FULLFSYNC` ([`CommitPipelineTests`](Packages/ParityCore/Tests/ParityCoreTests/CommitPipelineTests.swift), [`BackupSafetyTests`](Packages/ParityCore/Tests/ParityCoreTests/BackupSafetyTests.swift)).
- Damaged or settling sources are held back from overwriting backups. Proxy stubs, corrupted CR3s, settling files, primary bit-rot, and `.cosessiondb` files failing `PRAGMA quick_check` are skipped or held ([`AdversarialRegressionTests`](Packages/ParityCore/Tests/ParityCoreTests/AdversarialRegressionTests.swift), [`BackupClashTests`](Packages/ParityCore/Tests/ParityCoreTests/BackupClashTests.swift)).
- Safety Holds and Safe to Format fail closed. Backup-only captures, bulk changes, and wrong-session alerts stop for explicit Trial Sync approval on the Mac, and Parity Squawk can't override them ([`Issue60RegressionTests`](Packages/ParityCore/Tests/ParityCoreTests/Issue60RegressionTests.swift), [`FormatGateSafetyTests`](Packages/ParityCore/Tests/ParityCoreTests/FormatGateSafetyTests.swift)).

## Check it yourself

- Start in Verify Only mode alongside ChronoSync, OffShoot, or Mirror for a few shoots. In that mode Parity checks the backup drive without copying anything to it, so you can see it agrees with your workflow before letting it sync.
- Recheck any file's checksum independently. Every copied file is logged in `<BackupSession>/_Parity/Logs/` with its 16-character `xxHash64` digest, which matches `xxhsum -H64 <file>` (`brew install xxhash`).
- Run the test suite locally with `swift test --package-path Packages/ParityCore`. It takes a few seconds.

Every release is Developer ID signed, Apple notarized, and tested as a beta first. Data-safety bugs take priority; report them via [GitHub Issues](https://github.com/bencolson/Parity/issues/new).

## No warranty

Parity is free software, provided "as is" and without warranty of any kind, as set out in sections 15 to 17 of the [GPL-3.0](LICENSE). You use it at your own risk.

No backup or verification tool can rule out data loss: drives fail, cables get pulled, and software has bugs. Keep more than one independent backup, check what matters to you before formatting a card or wiping a drive, and treat Parity as one part of your workflow rather than the only safeguard.
