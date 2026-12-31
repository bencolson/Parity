# Safety & Verification

Built with assistance from coding agents, directed, reviewed, and shot-tested by a working digital tech, DIT, and software developer. Every change runs 219 automated tests in [CI](.github/workflows/ci.yml) before merging, and you don't need to take any of it on trust.

## What Parity guarantees

- Your master session stays read-only during backups. Parity only writes to a session when you explicitly trigger a card repair, recovery, or backup-only capture recovery, and never overwrites an existing file ([`OperatorSafetyTests`](Packages/ParityCore/Tests/ParityCoreTests/RobustnessTests.swift), [`BackupSafetyTests`](Packages/ParityCore/Tests/ParityCoreTests/BackupSafetyTests.swift)).
- Nothing is silently deleted on a backup. Removed or replaced files move into `_Parity/<timestamp>/`, `.cosessiondb` keeps a 10-version history, and prompted `_Parity` rotation refuses to delete camera RAWs or videos that no longer exist in `Capture` or `Selects` ([`BackupSyncTests`](Packages/ParityCore/Tests/ParityCoreTests/BackupSyncTests.swift), [`BackupArchiveReclaimerTests`](Packages/ParityCore/Tests/ParityCoreTests/BackupArchiveReclaimerTests.swift)).
- Cards are read-only by default. Even with card clearing enabled, Parity refuses to delete any frame whose session copy differs or became a `crxp` stub ([`OperatorSafetyTests`](Packages/ParityCore/Tests/ParityCoreTests/RobustnessTests.swift)).
- Every copy is verified off disk before commit. Files stream to a temp file, flush, evict from the macOS page cache (`F_NOCACHE`), hash back off the drive with `xxHash64`, pass CR3 structure checks, and commit atomically via `rename(2)` plus directory `F_FULLFSYNC` ([`CommitPipelineTests`](Packages/ParityCore/Tests/ParityCoreTests/CommitPipelineTests.swift), [`BackupSafetyTests`](Packages/ParityCore/Tests/ParityCoreTests/BackupSafetyTests.swift)).
- Damaged or settling sources never overwrite healthy backups. Proxy stubs, corrupted CR3s, settling files, primary bit-rot, and `.cosessiondb` files failing `PRAGMA quick_check` are skipped or held ([`AdversarialRegressionTests`](Packages/ParityCore/Tests/ParityCoreTests/AdversarialRegressionTests.swift), [`BackupClashTests`](Packages/ParityCore/Tests/ParityCoreTests/BackupClashTests.swift)).
- Safety Holds and Safe to Format fail closed. Backup-only captures, bulk changes, and wrong-session alerts stop for explicit Trial Sync approval on the Mac; Parity Squawk cannot override them ([`Issue60RegressionTests`](Packages/ParityCore/Tests/ParityCoreTests/Issue60RegressionTests.swift), [`FormatGateSafetyTests`](Packages/ParityCore/Tests/ParityCoreTests/FormatGateSafetyTests.swift)).

## Check it yourself

- Start in Verify Only mode alongside ChronoSync, OffShoot, or Mirror for a few shoots. Parity won't write a byte while you check that it agrees with your workflow.
- Recheck any file's checksum independently. Every copied file is logged in `<BackupSession>/_Parity/Logs/` with its 16-character `xxHash64` digest, which matches `xxhsum -H64 <file>` (`brew install xxhash`).
- Run the test suite locally with `swift test --package-path Packages/ParityCore` (all 219 tests run in a few seconds).

Every release is Developer ID signed, Apple notarized, and tested as a beta first. Data-safety bugs are always prioritized first; report them via [GitHub Issues](https://github.com/bencolson/Parity/issues/new).
