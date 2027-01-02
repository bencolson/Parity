import Foundation
import os
import SQLite3

// MARK: - Planner

public enum BackupPlanner {
    private struct FileEntry {
        var relativePath: String
        var canonicalKey: String
        var url: URL
        var size: UInt64
        var mtime: Double
        var inode: UInt64?
        var isCR3: Bool
        var isSQLiteSessionDB: Bool
        var frameKey: String?
        /// Set for staged moves: the original relative path, used when archiving.
        var archivePath: String? = nil
    }

    /// Deterministic hidden partial-transfer filename beside `destinationURL`.
    public static func partialURL(for destinationURL: URL) -> URL {
        destinationURL.deletingLastPathComponent()
            .appendingPathComponent(".\(destinationURL.lastPathComponent).parity-part")
    }

    /// Computes a full one-way sync plan from `primarySession` to `destination`.
    /// Never modifies either drive. Safe to run off the main thread.
    public static func plan(
        primarySession: SessionRef,
        destination: BackupDestination,
        store: IndexStore?,
        policy inputPolicy: BackupSyncPolicy = BackupSyncPolicy(),
        openCaptureOneSessionURL: URL? = nil,
        allowCreateDestinationRoot: Bool = false,
        destinationProfileOverride: BackupVolumeProfile? = nil,
        availableDestinationBytesOverride: UInt64? = nil,
        regularBackups: [BackupDestination] = [],
        isSameDrive: ((URL, URL) -> Bool)? = nil,
        now: Date = Date()
    ) -> BackupSyncPlan {
        let policy = inputPolicy.effectivePolicy(for: destination)
        let fm = FileManager.default
        let primaryRoot = primarySession.url.standardizedFileURL.resolvingSymlinksInPath()
        let rawBackupRoot = destination.backupURL.standardizedFileURL

        func fail(_ issue: BackupPreflightIssue, srcProfile: BackupVolumeProfile = BackupVolumeProfile(), profile: BackupVolumeProfile = BackupVolumeProfile()) -> BackupSyncPlan {
            BackupSyncPlan(
                destination: destination, primaryRoot: primaryRoot, backupRoot: rawBackupRoot, policy: policy,
                sourceProfile: srcProfile, volumeProfile: profile, preflightIssue: issue, preflightWarnings: [],
                copies: [], moves: [], archives: [], skipped: [], staleTempFiles: [],
                destinationFileCount: 0, destinationCaseSensitive: profile.isCaseSensitive,
                totalBytesToCopy: 0, netAdditionalBytesNeeded: 0, availableDestinationBytes: nil,
                requiresBulkRemovalConfirmation: false, plannedAt: now
            )
        }

        // 1. Verify primary root exists.
        var isDir: ObjCBool = false
        guard fm.fileExists(atPath: primaryRoot.path, isDirectory: &isDir), isDir.boolValue else {
            return fail(.sourceMissing)
        }

        // Top-level names on the primary (lowercased). A destination folder that also exists here is
        // user data, never a third-party backup artifact.
        let primaryTopLevelNames = Set(((try? fm.contentsOfDirectory(atPath: primaryRoot.path)) ?? []).map { $0.lowercased() })

        // 2. Check mount without triggering network auto-mount.
        guard let volumeURL = BackupVolumeCheck.mountedVolume(for: rawBackupRoot) else {
            return fail(.driveNotConnected)
        }

        // 3. Guard against swapped drives sharing the same volume name (fail closed if UUID unreadable).
        if let expectedUUID = destination.volumeUUID {
            let actualUUID = try? volumeURL.resourceValues(forKeys: [.volumeUUIDStringKey]).volumeUUIDString
            if actualUUID != expectedUUID {
                return fail(.volumeUUIDMismatch(expected: expectedUUID, actual: actualUUID ?? "unknown"))
            }
        }

        // 4. Verify destination root exists (unless creating a brand-new folder was explicitly allowed).
        var dstIsDir: ObjCBool = false
        let dstExists = fm.fileExists(atPath: rawBackupRoot.path, isDirectory: &dstIsDir)
        if !dstExists {
            if !allowCreateDestinationRoot {
                return fail(.destinationFolderMissing)
            }
        } else if !dstIsDir.boolValue {
            return fail(.destinationFolderMissing)
        }

        let backupRoot = dstExists ? rawBackupRoot.resolvingSymlinksInPath() : rawBackupRoot

        // A sync mirrors the session, archiving whatever else is there: never point that at a whole drive.
        if BackupDiscovery.isVolumeRoot(backupRoot) {
            return fail(.destinationIsWholeDrive)
        }

        // 5. Refuse to write into a backup session currently open in Capture One.
        if let openURL = openCaptureOneSessionURL?.standardizedFileURL.resolvingSymlinksInPath(),
           openURL == backupRoot {
            return fail(.destinationOpenInCaptureOne)
        }

        // 6. Probe read/write permissions and read-only mounts cleanly before walking trees.
        let probeURL = dstExists ? backupRoot : volumeURL
        if (try? probeURL.resourceValues(forKeys: [.volumeIsReadOnlyKey]).volumeIsReadOnly) == true {
            return fail(.permissionDenied("Backup drive is mounted read-only"))
        }
        if dstExists {
            do {
                _ = try fm.contentsOfDirectory(atPath: backupRoot.path)
            } catch let err as NSError {
                if err.domain == NSPOSIXErrorDomain && (err.code == Int(EPERM) || err.code == Int(EACCES)) {
                    return fail(.permissionDenied(err.localizedDescription))
                }
                if err.domain == NSCocoaErrorDomain && err.code == NSFileReadNoPermissionError {
                    return fail(.permissionDenied(err.localizedDescription))
                }
            }
            if access(backupRoot.path, W_OK) != 0 {
                let err = errno
                if err == EROFS {
                    return fail(.permissionDenied("Backup drive is mounted read-only"))
                }
                if err == EACCES || err == EPERM {
                    return fail(.permissionDenied("Backup folder is not writable"))
                }
            }
        }

        let sourceProfile = BackupVolumeProfile.probe(at: primaryRoot)
        let profile = destinationProfileOverride ?? BackupVolumeProfile.probe(at: dstExists ? backupRoot : volumeURL)
        let caseSensitive = profile.isCaseSensitive
        let effectiveTolerance = max(policy.mtimeTolerance, profile.timestampTolerance)
        func canonicalKey(_ relPath: String) -> String {
            let nfc = relPath.precomposedStringWithCanonicalMapping
            return caseSensitive ? nfc : nfc.lowercased()
        }

        // 7. Scan primary tree (detecting case/Unicode collisions, unreadable folders, and filesystem incompatibilities).
        var primaryEntries: [String: FileEntry] = [:] // canonicalKey -> FileEntry
        var skipped: [BackupSyncPlan.SkippedItem] = []
        var skippedPrimaryFrameKeys = Set<String>()
        var incompatiblePaths: [String] = []
        var unreadablePrimaryPrefixes: [String] = []
        var preflightWarnings: [String] = []
        if let readErr = scanPrimary(
            root: primaryRoot, store: store, policy: policy, sourceProfile: sourceProfile, profile: profile, now: now,
            canonicalKey: canonicalKey, entries: &primaryEntries, skipped: &skipped,
            skippedPrimaryFrameKeys: &skippedPrimaryFrameKeys,
            incompatiblePaths: &incompatiblePaths,
            unreadablePrefixes: &unreadablePrimaryPrefixes,
            warnings: &preflightWarnings
        ) {
            return fail(.permissionDenied(readErr), srcProfile: sourceProfile, profile: profile)
        }

        // 8. Scan destination tree (if it exists).
        var dstEntries: [String: FileEntry] = [:]
        var staleTemps: [URL] = []
        if dstExists {
            if let readErr = scanDestination(
                root: backupRoot, store: store, primaryTopLevelNames: primaryTopLevelNames,
                includeCaptureOneCaches: policy.includeCaptureOneCaches,
                canonicalKey: canonicalKey, entries: &dstEntries, tempFiles: &staleTemps,
                warnings: &preflightWarnings
            ) {
                return fail(.permissionDenied(readErr), srcProfile: sourceProfile, profile: profile)
            }
        }

        // 9. Match same-path entries, collect unmatched primaries & strictly orphaned destinations.
        var copies: [BackupSyncPlan.CopyItem] = []
        var moves: [BackupSyncPlan.MoveItem] = []
        var archives: [BackupSyncPlan.ArchiveItem] = []
        var unmatchedPrimaries: [FileEntry] = []
        var orphanedDestinations: [FileEntry] = []

        let partials = store?.backupPartials(destinationID: destination.id) ?? [:]
        let manifest = store?.backupManifest(destinationID: destination.id) ?? [:]
        let frameChecks = store?.backupHashes(destinationID: destination.id) ?? [:]
        let fileChecks = store?.backupFileChecks(destinationID: destination.id) ?? [:]
        /// Returns the current mismatch record when a checksum comparison found this backup copy differs
        /// from the session copy and neither file has changed since (altered without size/date changing).
        func knownMismatchRecord(_ src: FileEntry, _ dst: FileEntry) -> BackupHashRecord? {
            let record = src.isCR3 ? src.frameKey.flatMap { frameChecks[$0] } : fileChecks[src.relativePath]
            guard let record, !record.matched,
                  let ps = FileStamp.of(src.url), let bs = FileStamp.of(dst.url),
                  record.isCurrent(primary: ps, backup: bs) else { return nil }
            return record
        }
        var activePartialPaths = Set<String>()

        // Primary files skipped this pass (settling, damaged/stub CR3, offline placeholder, symlink) still
        // exist on the primary. Their backup copies must stay put: archiving them would strip the backup
        // of exactly the files most at risk (a CR3 damaged on the primary, an evicted cloud file).
        // Their resumable partials are kept too, so a settling file doesn't lose transfer progress.
        let skippedKeys = Set(skipped.map { canonicalKey($0.relativePath) })
        for s in skipped {
            activePartialPaths.insert(partialURL(for: backupRoot.appendingPathComponent(s.relativePath)).standardizedFileURL.path)
        }
        let primaryFrameKeys = Set(primaryEntries.values.compactMap(\.frameKey)).union(skippedPrimaryFrameKeys)
        let manifestCanonicalPaths = Set(manifest.keys.map(canonicalKey))

        for (key, src) in primaryEntries {
            if let dst = dstEntries[key] {
                // Case-only rename on a case-insensitive volume (same canonical key, different spelling).
                let caseRename = src.relativePath.precomposedStringWithCanonicalMapping != dst.relativePath.precomposedStringWithCanonicalMapping
                if caseRename {
                    moves.append(BackupSyncPlan.MoveItem(
                        fromRelativePath: dst.relativePath,
                        toRelativePath: src.relativePath,
                        sourceURL: src.url,
                        fromDestinationURL: dst.url,
                        toDestinationURL: backupRoot.appendingPathComponent(src.relativePath),
                        size: src.size,
                        sourceMtime: src.mtime,
                        sourceInode: src.inode,
                        frameKey: src.frameKey,
                        isCaseOnlyRename: true
                    ))
                }
                let needsUpdate: Bool
                if src.isSQLiteSessionDB {
                    // In WAL mode, Capture One edits update `-wal` before checkpointing `.cosessiondb`,
                    // and the standalone backup DB size can legitimately differ from the live WAL DB.
                    let effectiveMtime = effectiveSQLiteMtime(for: src.url, baseMtime: src.mtime)
                    needsUpdate = (dst.size == 0 && src.size > 0) || abs(effectiveMtime - dst.mtime) > effectiveTolerance
                } else {
                    needsUpdate = src.size != dst.size || abs(src.mtime - dst.mtime) > effectiveTolerance
                }
                var isRepair = false
                if !needsUpdate && !src.isSQLiteSessionDB, let mismatch = knownMismatchRecord(src, dst) {
                    // Self-healing guard: only overwrite the backup copy automatically when a prior
                    // known-good checksum (from sync manifest or a prior verified match) proves the
                    // primary still matches it and the backup diverged. Otherwise hold the copy and warn
                    // so a corrupted primary or unverified third-party copy is never silently overwritten.
                    if let knownHash = manifest[src.relativePath]?.xxh64 ?? mismatch.xxh64 {
                        if let primaryHash = try? XXHash64.hashFile(src.url, noCache: true).hex16,
                           let backupHash = try? XXHash64.hashFile(dst.url, noCache: true).hex16 {
                            if primaryHash == knownHash && backupHash != knownHash {
                                isRepair = true
                            } else if backupHash == knownHash && primaryHash != knownHash {
                                preflightWarnings.append("\(src.relativePath): primary copy no longer matches its last verified checksum while the backup copy still matches; backup copy was left untouched.")
                            } else {
                                preflightWarnings.append("\(src.relativePath): primary and backup copies differ and neither matches the last verified checksum; backup copy was left untouched.")
                            }
                        } else {
                            preflightWarnings.append("\(src.relativePath): could not re-read copies to determine which side diverged; backup copy was left untouched.")
                        }
                    } else {
                        preflightWarnings.append("\(src.relativePath): primary and backup copies differ with no prior verified checksum; backup copy was left untouched.")
                    }
                }
                if needsUpdate || isRepair {
                    let dstURL = backupRoot.appendingPathComponent(src.relativePath)
                    var replacesBackupOnly = false
                    if !isRepair && src.isCR3 && dst.isCR3 {
                        let relFolder = (src.relativePath as NSString).deletingLastPathComponent
                        if ProjectScanner.bucket(forRelativeFolder: relFolder) != .trash,
                           let dstIns = try? CR3Inspector.inspect(url: dst.url),
                           dstIns.health == .intact,
                           let dstKey = dstIns.key?.description,
                           dstKey != src.frameKey,
                           !primaryFrameKeys.contains(dstKey) {
                            replacesBackupOnly = true
                        }
                    }
                    let remaining = remainingBytes(
                        for: src, destinationURL: dstURL, destinationID: destination.id,
                        partials: partials, store: store, activePartialPaths: &activePartialPaths
                    )
                    copies.append(BackupSyncPlan.CopyItem(
                        relativePath: src.relativePath,
                        sourceURL: src.url,
                        destinationURL: dstURL,
                        sourceSize: src.size,
                        sourceMtime: src.mtime,
                        sourceInode: src.inode,
                        isOverwrite: true,
                        isRepair: isRepair,
                        isSQLiteSessionDB: src.isSQLiteSessionDB,
                        isCR3: src.isCR3,
                        frameKey: src.frameKey,
                        replacesBackupOnlyCapture: replacesBackupOnly,
                        bytesRemaining: remaining
                    ))
                }
            } else {
                unmatchedPrimaries.append(src)
            }
        }

        for (key, dst) in dstEntries where primaryEntries[key] == nil {
            if skippedKeys.contains(key) { continue }
            if unreadablePrimaryPrefixes.contains(where: { key == $0 || key.hasPrefix($0 + "/") }) { continue }
            let comps = dst.relativePath.split(separator: "/").map(String.init)
            if BackupExclusions.isThirdPartyBackupArtifact(relativeComponents: comps, primaryTopLevelNames: primaryTopLevelNames) {
                continue
            }
            orphanedDestinations.append(dst)
        }

        // 10. Rename / move matching strictly from orphaned destinations (never steals live duplicates).
        var matchedPrimaryKeys = Set<String>()
        var matchedOrphanKeys = Set<String>()

        // Pass A: CR3 matching by FrameKey (camera serial + shutter time + exact size), and
        // backup-only capture detection for any orphaned destination CR3s.
        // Inspect orphaned destination CR3s in parallel (cached in `file_cache`) whenever any
        // orphaned CR3s exist on the destination — still zero destination CR3 reads on normal
        // incremental syncs where nothing is orphaned.
        let orphanCR3Candidates = orphanedDestinations.filter(\.isCR3)
        let hasUnmatchedPrimaryCR3 = unmatchedPrimaries.contains(where: { $0.isCR3 && $0.frameKey != nil })
        var orphanCR3ByFrameKey: [String: [FileEntry]] = [:]
        var orphanCR3FrameKeyByCanonical: [String: String] = [:]
        if !orphanCR3Candidates.isEmpty {
            let resolvedOrphans = inspectDestinationCR3s(orphanCR3Candidates, store: store)
            for o in resolvedOrphans {
                if let fk = o.frameKey {
                    orphanCR3FrameKeyByCanonical[o.canonicalKey] = fk
                    if hasUnmatchedPrimaryCR3 {
                        orphanCR3ByFrameKey[fk, default: []].append(o)
                    }
                }
            }
        }
        for src in unmatchedPrimaries where src.isCR3 {
            guard let fk = src.frameKey,
                  var candidates = orphanCR3ByFrameKey[fk], !candidates.isEmpty else { continue }
            if let idx = candidates.firstIndex(where: { !matchedOrphanKeys.contains($0.canonicalKey) && $0.size == src.size }) {
                let orphan = candidates.remove(at: idx)
                orphanCR3ByFrameKey[fk] = candidates
                matchedPrimaryKeys.insert(src.canonicalKey)
                matchedOrphanKeys.insert(orphan.canonicalKey)
                moves.append(BackupSyncPlan.MoveItem(
                    fromRelativePath: orphan.relativePath,
                    toRelativePath: src.relativePath,
                    sourceURL: src.url,
                    fromDestinationURL: orphan.url,
                    toDestinationURL: backupRoot.appendingPathComponent(src.relativePath),
                    size: src.size,
                    sourceMtime: src.mtime,
                    sourceInode: src.inode,
                    frameKey: fk,
                    isCaseOnlyRename: false
                ))
            }
        }

        // Pass B: Non-CR3 matching by primary inode (from manifest) or exact size + quickHash + full xxHash64.
        let remainingPrimaries = unmatchedPrimaries.filter { !matchedPrimaryKeys.contains($0.canonicalKey) && !$0.isCR3 && $0.size > 0 }
        let remainingOrphans = orphanedDestinations.filter { !matchedOrphanKeys.contains($0.canonicalKey) && !$0.isCR3 && $0.size > 0 }

        if !remainingPrimaries.isEmpty && !remainingOrphans.isEmpty {
            // B1: Inode match via manifest (instant when file was renamed/moved on primary).
            // Require persistent source inodes and matching mtime so a renamed + mid-file-edited file
            // isn't blindly moved without checking its contents.
            if sourceProfile.supportsPersistentInodes {
                var orphanByInode: [UInt64: [FileEntry]] = [:]
                for o in remainingOrphans {
                    if let inode = manifest[o.relativePath]?.primaryInode {
                        orphanByInode[inode, default: []].append(o)
                    }
                }
                for src in remainingPrimaries {
                    guard let inode = src.inode, let candidates = orphanByInode[inode] else { continue }
                    if let orphan = candidates.first(where: {
                        !matchedOrphanKeys.contains($0.canonicalKey)
                            && $0.size == src.size
                            && abs($0.mtime - src.mtime) <= effectiveTolerance
                    }),
                       quickHashesMatch(src.url, orphan.url, size: src.size) {
                        matchedPrimaryKeys.insert(src.canonicalKey)
                        matchedOrphanKeys.insert(orphan.canonicalKey)
                        moves.append(BackupSyncPlan.MoveItem(
                            fromRelativePath: orphan.relativePath,
                            toRelativePath: src.relativePath,
                            sourceURL: src.url,
                            fromDestinationURL: orphan.url,
                            toDestinationURL: backupRoot.appendingPathComponent(src.relativePath),
                            size: src.size,
                            sourceMtime: src.mtime,
                            sourceInode: src.inode,
                            frameKey: nil,
                            isCaseOnlyRename: false
                        ))
                    }
                }
            }

            // B2: Size + quickHash + full xxHash64 fallback (works even for backups started by other tools).
            var orphansBySize: [UInt64: [FileEntry]] = [:]
            for o in remainingOrphans where !matchedOrphanKeys.contains(o.canonicalKey) {
                orphansBySize[o.size, default: []].append(o)
            }
            for src in remainingPrimaries where !matchedPrimaryKeys.contains(src.canonicalKey) {
                guard let candidates = orphansBySize[src.size], !candidates.isEmpty else { continue }
                guard let srcQuick = quickHash(src.url, size: src.size) else { continue }
                var srcFull: UInt64?
                for orphan in candidates where !matchedOrphanKeys.contains(orphan.canonicalKey) {
                    guard let oQuick = quickHash(orphan.url, size: orphan.size), oQuick == srcQuick else { continue }
                    let sHash: UInt64
                    if let cached = srcFull {
                        sHash = cached
                    } else if let h = try? XXHash64.hashFile(src.url, noCache: false) {
                        srcFull = h; sHash = h
                    } else {
                        break
                    }
                    guard let oHash = try? XXHash64.hashFile(orphan.url, noCache: false), oHash == sHash else { continue }
                    matchedPrimaryKeys.insert(src.canonicalKey)
                    matchedOrphanKeys.insert(orphan.canonicalKey)
                    moves.append(BackupSyncPlan.MoveItem(
                        fromRelativePath: orphan.relativePath,
                        toRelativePath: src.relativePath,
                        sourceURL: src.url,
                        fromDestinationURL: orphan.url,
                        toDestinationURL: backupRoot.appendingPathComponent(src.relativePath),
                        size: src.size,
                        sourceMtime: src.mtime,
                        sourceInode: src.inode,
                        frameKey: nil,
                        isCaseOnlyRename: false
                    ))
                    break
                }
            }
        }

        // 11. Remaining unmatched primaries become copies; remaining orphans become archives/deletions.
        for src in unmatchedPrimaries where !matchedPrimaryKeys.contains(src.canonicalKey) {
            let dstURL = backupRoot.appendingPathComponent(src.relativePath)
            let remaining = remainingBytes(
                for: src, destinationURL: dstURL, destinationID: destination.id,
                partials: partials, store: store, activePartialPaths: &activePartialPaths
            )
            copies.append(BackupSyncPlan.CopyItem(
                relativePath: src.relativePath,
                sourceURL: src.url,
                destinationURL: dstURL,
                sourceSize: src.size,
                sourceMtime: src.mtime,
                sourceInode: src.inode,
                isOverwrite: false,
                isSQLiteSessionDB: src.isSQLiteSessionDB,
                isCR3: src.isCR3,
                frameKey: src.frameKey,
                bytesRemaining: remaining
            ))
        }

        for orphan in orphanedDestinations where !matchedOrphanKeys.contains(orphan.canonicalKey) {
            let archivePath = orphan.archivePath ?? orphan.relativePath
            let frameKey = orphan.isCR3 ? orphanCR3FrameKeyByCanonical[orphan.canonicalKey] : nil
            let relFolder = (archivePath as NSString).deletingLastPathComponent
            let bucket = ProjectScanner.bucket(forRelativeFolder: relFolder)
            let isBackupOnly: Bool
            if orphan.isCR3 {
                isBackupOnly = frameKey != nil
                    && !primaryFrameKeys.contains(frameKey!)
                    && bucket != .trash
            } else if Self.isNonCR3CameraCapture(orphan.relativePath),
                      bucket == .capture || bucket == .selects {
                // Without a FrameKey, distinguish user-deleted clips (present in our sync manifest)
                // from captures that never reached primary (absent from manifest).
                isBackupOnly = !manifestCanonicalPaths.contains(orphan.canonicalKey)
            } else {
                isBackupOnly = false
            }
            archives.append(BackupSyncPlan.ArchiveItem(
                relativePath: orphan.relativePath,
                destinationURL: orphan.url,
                size: orphan.size,
                archiveRelativePath: archivePath,
                isCR3: orphan.isCR3,
                frameKey: frameKey,
                isBackupOnlyCapture: isBackupOnly
            ))
        }

        // Order copies so camera captures always back up ahead of sidecars and caches, newest first.
        copies.sort(by: BackupSyncPlan.CopyItem.isHigherPriority)
        moves.sort { $0.toRelativePath < $1.toRelativePath }
        archives.sort { $0.relativePath < $1.relativePath }

        // Client-drive safety guard: before removing or replacing any file on a client drive
        // (other than regenerable Capture One caches or backup-only captures handled by Safety Hold),
        // confirm a qualifying regular Sync backup already has a recorded, checksum-verified copy
        // of the version about to be removed or replaced. Uncovered changes wait; new files still copy.
        var deferredForRegularBackup: [BackupSyncPlan.DeferredClientChange] = []
        var waitingOnRegularBackups: [String] = []
        if destination.isClientDrive {
            let sameDriveCheck = isSameDrive ?? BackupDiscovery.isOnSameDrive
            let qualifyingRegulars = ClientDrivePolicy.qualifyingRegularBackups(
                for: destination, among: regularBackups, isSameDrive: sameDriveCheck
            )
            var keptCopies: [BackupSyncPlan.CopyItem] = []
            keptCopies.reserveCapacity(copies.count)
            for c in copies {
                guard c.isOverwrite, !c.isRepair, !c.replacesBackupOnlyCapture,
                      !BackupExclusions.isCaptureOneCachePath(c.relativePath) else {
                    keptCopies.append(c)
                    continue
                }
                let existingDst = dstEntries[canonicalKey(c.relativePath)]
                let covered: Bool
                if c.isSQLiteSessionDB {
                    covered = ClientDrivePolicy.regularBackupHasSessionDB(
                        relativePath: c.relativePath,
                        clientDBMtime: existingDst?.mtime ?? 0,
                        tolerance: effectiveTolerance,
                        regularBackups: qualifyingRegulars,
                        store: store
                    )
                } else {
                    covered = ClientDrivePolicy.regularBackupHasVerifiedCopy(
                        ofClientFileAt: c.destinationURL,
                        relativePath: c.relativePath,
                        size: existingDst?.size ?? 0,
                        frameKey: c.frameKey,
                        clientDestinationID: destination.id,
                        regularBackups: qualifyingRegulars,
                        store: store
                    )
                }
                if covered {
                    keptCopies.append(c)
                } else {
                    deferredForRegularBackup.append(.init(
                        relativePath: c.relativePath, kind: .replacement, size: existingDst?.size ?? c.sourceSize
                    ))
                }
            }
            copies = keptCopies

            var keptArchives: [BackupSyncPlan.ArchiveItem] = []
            keptArchives.reserveCapacity(archives.count)
            for a in archives {
                guard !a.isBackupOnlyCapture,
                      !BackupExclusions.isCaptureOneCachePath(a.relativePath) else {
                    keptArchives.append(a)
                    continue
                }
                let existingDst = dstEntries[canonicalKey(a.relativePath)]
                let covered: Bool
                if a.relativePath.lowercased().hasSuffix(".cosessiondb") {
                    covered = ClientDrivePolicy.regularBackupHasSessionDB(
                        relativePath: a.relativePath,
                        clientDBMtime: existingDst?.mtime ?? 0,
                        tolerance: effectiveTolerance,
                        regularBackups: qualifyingRegulars,
                        store: store
                    )
                } else {
                    covered = ClientDrivePolicy.regularBackupHasVerifiedCopy(
                        ofClientFileAt: a.destinationURL,
                        relativePath: a.relativePath,
                        size: a.size,
                        frameKey: a.frameKey,
                        clientDestinationID: destination.id,
                        regularBackups: qualifyingRegulars,
                        store: store
                    )
                }
                if covered {
                    keptArchives.append(a)
                } else {
                    deferredForRegularBackup.append(.init(
                        relativePath: a.relativePath, kind: .removal, size: a.size
                    ))
                }
            }
            archives = keptArchives

            if !deferredForRegularBackup.isEmpty {
                let names = qualifyingRegulars.map(\.volumeName)
                waitingOnRegularBackups = names.isEmpty
                    ? regularBackups.filter { $0.primarySessionID == destination.primarySessionID && $0.role == .regular && $0.id != destination.id }.map(\.volumeName)
                    : names
                let waitingLabel = waitingOnRegularBackups.isEmpty ? "the regular backup" : waitingOnRegularBackups.joined(separator: ", ")
                let count = deferredForRegularBackup.count
                preflightWarnings.append("Waiting for \(waitingLabel) to catch up before removing or replacing \(count.formatted()) \(count == 1 ? "file" : "files") on \(destination.volumeName). New files will still copy.")
            }
        }

        // Keep only stale temp files that do NOT belong to an active resumable copy.
        let staleToClean = staleTemps.filter { !activePartialPaths.contains($0.standardizedFileURL.path) }

        // 12. Block-rounded space calculation with safety headroom & pre-flight free-space check.
        // When space is short for the full plan, keep the highest-priority / newest files that fit
        // (captures first, newest first) and report the rest instead of copying nothing.
        func copyNetBytes(_ c: BackupSyncPlan.CopyItem) -> UInt64 {
            let roundedRem = profile.roundedBlockSize(c.bytesRemaining)
            if c.isOverwrite && !policy.archiveReplacedFiles && !c.isSQLiteSessionDB {
                let existingSize = dstEntries[canonicalKey(c.relativePath)]?.size ?? 0
                let delta = c.sourceSize > existingSize ? profile.roundedBlockSize(c.sourceSize - existingSize) : 0
                // Safe temp swap briefly needs the full new file size alongside the old copy.
                return max(roundedRem, delta)
            }
            return roundedRem
        }

        var netNeeded: UInt64 = copies.reduce(UInt64(0)) { $0 &+ copyNetBytes($1) }
        let available = availableDestinationBytesOverride ?? BackupVolumeCheck.availableCapacity(at: dstExists ? backupRoot : volumeURL)
        var issue: BackupPreflightIssue? = nil
        var spaceSkippedCopies: [BackupSyncPlan.CopyItem] = []
        if let avail = available, netNeeded > 0 {
            let headroom = max(policy.spaceHeadroomBytes, UInt64(Double(netNeeded) * policy.spaceHeadroomRatio))
            let requiredWithHeadroom = netNeeded &+ headroom
            if requiredWithHeadroom > avail {
                var fitting: [BackupSyncPlan.CopyItem] = []
                var notFitting: [BackupSyncPlan.CopyItem] = []
                var runningNet: UInt64 = 0
                for c in copies {
                    let cost = copyNetBytes(c)
                    let candidateNet = runningNet &+ cost
                    let candidateHeadroom = max(policy.spaceHeadroomBytes, UInt64(Double(candidateNet) * policy.spaceHeadroomRatio))
                    if candidateNet &+ candidateHeadroom <= avail {
                        fitting.append(c)
                        runningNet = candidateNet
                    } else {
                        notFitting.append(c)
                    }
                }
                if fitting.isEmpty {
                    issue = .insufficientSpace(needed: requiredWithHeadroom, available: avail)
                } else {
                    copies = fitting
                    spaceSkippedCopies = notFitting
                    netNeeded = runningNet
                    for nf in notFitting {
                        skipped.append(.init(relativePath: nf.relativePath, reason: .insufficientSpace))
                    }
                    let fmt = ByteCountFormatter()
                    fmt.countStyle = .file
                    let skippedBytes = notFitting.reduce(UInt64(0)) { $0 &+ $1.bytesRemaining }
                    preflightWarnings.append(
                        "Low space on \(destination.volumeName): copying \(fitting.count.formatted()) \(fitting.count == 1 ? "file" : "files") that fit; \(notFitting.count.formatted()) \(notFitting.count == 1 ? "file" : "files") (\(fmt.string(fromByteCount: Int64(skippedBytes)))) couldn't fit."
                    )
                }
            }
        }
        let sortedIncompatible = incompatiblePaths.sorted()
        if issue == nil, !sortedIncompatible.isEmpty {
            if copies.isEmpty && moves.isEmpty && archives.isEmpty {
                issue = .incompatiblePaths(sortedIncompatible)
            } else {
                let first = sortedIncompatible[0]
                let extra = sortedIncompatible.count > 1 ? " (+\(sortedIncompatible.count - 1) more)" : ""
                preflightWarnings.append("Skipped \(sortedIncompatible.count.formatted()) incompatible \(sortedIncompatible.count == 1 ? "file" : "files"): \(first)\(extra)")
            }
        }
        let totalCopyBytes = copies.reduce(UInt64(0)) { $0 &+ $1.bytesRemaining }
        skipped.sort { $0.relativePath < $1.relativePath }

        if !profile.supportsExtendedAttributes {
            preflightWarnings.append("\(profile.filesystemType.uppercased()) does not support macOS extended attributes; Finder tags will be skipped.")
        }

        // 13. Bulk-removal guard (evaluated AFTER rename matching so reorganizations never false-alarm).
        let dstCount = dstEntries.count
        let bulkRemoval = dstCount > 0
            && archives.count >= policy.bulkRemovalMinCount
            && (Double(archives.count) / Double(dstCount)) >= policy.bulkRemovalThresholdRatio

        var plan = BackupSyncPlan(
            destination: destination,
            primaryRoot: primaryRoot,
            backupRoot: backupRoot,
            policy: policy,
            sourceProfile: sourceProfile,
            volumeProfile: profile,
            preflightIssue: issue,
            preflightWarnings: preflightWarnings,
            copies: copies,
            moves: moves,
            archives: archives,
            skipped: skipped,
            staleTempFiles: staleToClean,
            destinationFileCount: dstCount,
            destinationCaseSensitive: caseSensitive,
            totalBytesToCopy: totalCopyBytes,
            netAdditionalBytesNeeded: netNeeded,
            availableDestinationBytes: available,
            requiresBulkRemovalConfirmation: bulkRemoval,
            plannedAt: now
        )
        plan.incompatiblePaths = sortedIncompatible
        plan.spaceSkippedCopies = spaceSkippedCopies
        plan.deferredForRegularBackup = deferredForRegularBackup
        plan.waitingOnRegularBackups = waitingOnRegularBackups
        if policy.excludeSessionTrash && dstExists {
            plan.hasExcludedTrashDirectory = fm.fileExists(
                atPath: backupRoot.appendingPathComponent("Trash", isDirectory: true).path
            )
        }
        return plan
    }

    // MARK: Scanning helpers

    private static let scanKeys: [URLResourceKey] = [
        .isRegularFileKey, .isDirectoryKey, .isSymbolicLinkKey,
        .fileSizeKey, .contentModificationDateKey, .fileResourceIdentifierKey,
    ]

    private static func scanPrimary(
        root: URL,
        store: IndexStore?,
        policy: BackupSyncPolicy,
        sourceProfile: BackupVolumeProfile,
        profile: BackupVolumeProfile,
        now: Date,
        canonicalKey: (String) -> String,
        entries: inout [String: FileEntry],
        skipped: inout [BackupSyncPlan.SkippedItem],
        skippedPrimaryFrameKeys: inout Set<String>,
        incompatiblePaths: inout [String],
        unreadablePrefixes: inout [String],
        warnings: inout [String]
    ) -> String? {
        let rootParts = root.pathComponents
        let fm = FileManager.default
        do {
            _ = try fm.contentsOfDirectory(atPath: root.path)
        } catch {
            return "Could not open session folder for reading: \(error.localizedDescription)"
        }
        var fatalReadError: String?
        var localUnreadableRelPaths: [String] = []
        var localWarnings: [String] = []
        guard let e = fm.enumerator(
            at: root,
            includingPropertiesForKeys: scanKeys,
            options: [],
            errorHandler: { url, error in
                let std = url.standardizedFileURL
                if std == root.standardizedFileURL || BackupVolumeCheck.mountedVolume(for: root) == nil {
                    fatalReadError = "Could not read \(url.lastPathComponent): \(error.localizedDescription)"
                    return false
                }
                let parts = std.pathComponents
                if parts.starts(with: rootParts), parts.count > rootParts.count {
                    let relPath = Array(parts.dropFirst(rootParts.count)).joined(separator: "/")
                    localUnreadableRelPaths.append(relPath)
                    localWarnings.append("Skipped unreadable folder '\(relPath)' on session drive (backup copies under it were left untouched): \(error.localizedDescription)")
                } else {
                    fatalReadError = "Could not read \(url.lastPathComponent): \(error.localizedDescription)"
                    return false
                }
                return true
            }
        ) else { return "Could not open session folder for reading." }

        var pendingCR3: [PendingCR3] = []
        for case let rawURL as URL in e {
            let rv = try? rawURL.resourceValues(forKeys: Set(scanKeys))
            let url = rawURL.standardizedFileURL
            let parts = url.pathComponents
            guard parts.starts(with: rootParts), parts.count > rootParts.count else { continue }
            let relParts = Array(parts.dropFirst(rootParts.count))
            let relPath = relParts.joined(separator: "/")
            let name = relParts.last ?? ""

            if rv?.isSymbolicLink == true {
                if rv?.isDirectory == true { e.skipDescendants() }
                skipped.append(.init(relativePath: relPath, reason: .symlink))
                continue
            }
            if rv?.isDirectory == true {
                if policy.excludeSessionTrash && BackupExclusions.isSessionTrash(relativeComponents: relParts) {
                    // Collect intact CR3 keys from Trash so frames intentionally moved to Trash are
                    // removed cleanly from the client drive instead of being flagged as backup-only.
                    collectIntactCR3Keys(in: url, store: store, into: &skippedPrimaryFrameKeys)
                    e.skipDescendants()
                } else if BackupExclusions.shouldSkipDirectory(
                    relativeComponents: relParts,
                    includeCaptureOneCaches: policy.includeCaptureOneCaches,
                    excludeSessionTrash: policy.excludeSessionTrash
                ) {
                    e.skipDescendants()
                }
                continue
            }
            guard rv?.isRegularFile == true else { continue }
            if BackupExclusions.shouldSkipFile(name: name) { continue }

            let size = UInt64(max(0, rv?.fileSize ?? 0))
            let mtime = rv?.contentModificationDate?.timeIntervalSince1970 ?? 0
            let isCR3 = url.pathExtension.lowercased() == "cr3"
            let isDB = url.pathExtension.lowercased() == "cosessiondb"

            // Skip offline/dataless cloud placeholders without forcing a download.
            if ProjectScanner.isDataless(url) {
                if isCR3, let cached = store?.cachedInspection(path: url.path, size: size, mtime: mtime),
                   cached.header != .crxpStub, cached.health == .intact, let fk = cached.key?.description {
                    skippedPrimaryFrameKeys.insert(fk)
                }
                skipped.append(.init(relativePath: relPath, reason: .offlinePlaceholder))
                continue
            }

            // Skip files currently being written (within settleWindow), except `.cosessiondb` which uses SQLite backup.
            // Only a window around "now" counts: a file stamped far in the future (wrong camera/NAS clock)
            // is not being written, and treating it as settling would keep it out of the backup forever.
            let age = now.timeIntervalSince1970 - mtime
            if !isDB, policy.settleWindow > 0, age < policy.settleWindow, age > -policy.settleWindow {
                if isCR3 {
                    // Only mask backup-only status when the settling primary copy is already an intact CR3;
                    // a settling `crxp` stub must never hide an intact backup-only original.
                    if let cached = store?.cachedInspection(path: url.path, size: size, mtime: mtime),
                       cached.header != .crxpStub, cached.health == .intact, let fk = cached.key?.description {
                        skippedPrimaryFrameKeys.insert(fk)
                    } else if let ins = try? CR3Inspector.inspect(url: url),
                              ins.health == .intact, let fk = ins.key?.description {
                        skippedPrimaryFrameKeys.insert(fk)
                    }
                }
                skipped.append(.init(relativePath: relPath, reason: .settling))
                continue
            }

            let inode = fileInode(url)
            if let reason = profile.validateEntry(relativePath: relPath, size: size) {
                incompatiblePaths.append(reason)
                skipped.append(.init(relativePath: relPath, reason: .incompatiblePath))
                continue
            }

            if isCR3 {
                if let cached = store?.cachedInspection(path: url.path, size: size, mtime: mtime), cached.header != .crxpStub {
                    switch cached.health {
                    case .intact:
                        let ck = canonicalKey(relPath)
                        if let existing = entries[ck], existing.relativePath != relPath {
                            incompatiblePaths.append("Case or Unicode path collision on destination: '\(existing.relativePath)' vs '\(relPath)'")
                            skipped.append(.init(relativePath: relPath, reason: .incompatiblePath))
                            continue
                        }
                        entries[ck] = FileEntry(
                            relativePath: relPath, canonicalKey: ck, url: url,
                            size: size, mtime: mtime, inode: inode,
                            isCR3: true, isSQLiteSessionDB: false, frameKey: cached.key?.description
                        )
                    case .proxyStub:
                        // Do NOT add stub/corrupt keys to `skippedPrimaryFrameKeys`: if the stub was renamed
                        // while the only intact copy sits at the old path on backup, it MUST stay protected as backup-only.
                        skipped.append(.init(relativePath: relPath, reason: .proxyStub))
                    case .corrupt, .truncated, .notCR3:
                        skipped.append(.init(relativePath: relPath, reason: .damagedCR3))
                    }
                } else {
                    pendingCR3.append(PendingCR3(relativePath: relPath, url: url, size: size, mtime: mtime, inode: inode))
                }
                continue
            }

            let ck = canonicalKey(relPath)
            if let existing = entries[ck], existing.relativePath != relPath {
                incompatiblePaths.append("Case or Unicode path collision on destination: '\(existing.relativePath)' vs '\(relPath)'")
                skipped.append(.init(relativePath: relPath, reason: .incompatiblePath))
                continue
            }
            entries[ck] = FileEntry(
                relativePath: relPath, canonicalKey: ck, url: url,
                size: size, mtime: mtime, inode: inode,
                isCR3: false, isSQLiteSessionDB: isDB, frameKey: nil
            )
        }

        if !pendingCR3.isEmpty {
            let sortedPending = pendingCR3.sorted { $0.relativePath < $1.relativePath }
            final class InspectBox: @unchecked Sendable {
                let lock = NSLock()
                var nextIndex = 0
                var results: [Int: Inspection?] = [:]
            }
            let box = InspectBox()
            let maxWorkers = sourceProfile.isRotational ? 1 : (sourceProfile.isLocal ? min(4, max(1, ProcessInfo.processInfo.activeProcessorCount)) : 2)
            let workers = min(maxWorkers, sortedPending.count)
            DispatchQueue.concurrentPerform(iterations: workers) { _ in
                while true {
                    box.lock.lock()
                    let idx = box.nextIndex
                    if idx >= sortedPending.count {
                        box.lock.unlock()
                        return
                    }
                    box.nextIndex += 1
                    box.lock.unlock()

                    let item = sortedPending[idx]
                    let ins = try? CR3Inspector.inspect(url: item.url)
                    box.lock.lock()
                    box.results[idx] = ins
                    box.lock.unlock()
                }
            }

            var toCache: [(path: String, size: UInt64, mtime: Double, inspection: Inspection)] = []
            toCache.reserveCapacity(sortedPending.count)
            for (idx, item) in sortedPending.enumerated() {
                guard let ins = box.results[idx] ?? nil else {
                    skipped.append(.init(relativePath: item.relativePath, reason: .damagedCR3))
                    continue
                }
                if ins.header != .crxpStub {
                    toCache.append((item.url.path, item.size, item.mtime, ins))
                }
                switch ins.health {
                case .intact:
                    let ck = canonicalKey(item.relativePath)
                    if let existing = entries[ck], existing.relativePath != item.relativePath {
                        incompatiblePaths.append("Case or Unicode path collision on destination: '\(existing.relativePath)' vs '\(item.relativePath)'")
                        skipped.append(.init(relativePath: item.relativePath, reason: .incompatiblePath))
                        continue
                    }
                    entries[ck] = FileEntry(
                        relativePath: item.relativePath, canonicalKey: ck, url: item.url,
                        size: item.size, mtime: item.mtime, inode: item.inode,
                        isCR3: true, isSQLiteSessionDB: false, frameKey: ins.key?.description
                    )
                case .proxyStub:
                    skipped.append(.init(relativePath: item.relativePath, reason: .proxyStub))
                case .corrupt, .truncated, .notCR3:
                    skipped.append(.init(relativePath: item.relativePath, reason: .damagedCR3))
                }
            }
            if !toCache.isEmpty {
                store?.storeInspections(toCache)
            }
        }
        unreadablePrefixes.append(contentsOf: localUnreadableRelPaths.map(canonicalKey))
        warnings.append(contentsOf: localWarnings)
        return fatalReadError
    }

    /// Inspects intact CR3s inside a skipped `Trash` directory so their FrameKeys remain known to
    /// backup-only detection on client drives (a trashed frame is intentionally excluded, not backup-only).
    private static func collectIntactCR3Keys(in dir: URL, store: IndexStore?, into keys: inout Set<String>) {
        let fm = FileManager.default
        guard let e = fm.enumerator(
            at: dir,
            includingPropertiesForKeys: [.isRegularFileKey, .isDirectoryKey, .isSymbolicLinkKey, .fileSizeKey, .contentModificationDateKey],
            options: []
        ) else { return }
        for case let rawURL as URL in e {
            let rv = try? rawURL.resourceValues(forKeys: [.isRegularFileKey, .isDirectoryKey, .isSymbolicLinkKey, .fileSizeKey, .contentModificationDateKey])
            if rv?.isSymbolicLink == true {
                if rv?.isDirectory == true { e.skipDescendants() }
                continue
            }
            guard rv?.isRegularFile == true else { continue }
            guard rawURL.pathExtension.lowercased() == "cr3" else { continue }
            let url = rawURL.standardizedFileURL
            let size = UInt64(max(0, rv?.fileSize ?? 0))
            let mtime = rv?.contentModificationDate?.timeIntervalSince1970 ?? 0
            if let cached = store?.cachedInspection(path: url.path, size: size, mtime: mtime),
               cached.header != .crxpStub, cached.health == .intact, let fk = cached.key?.description {
                keys.insert(fk)
            } else if let ins = try? CR3Inspector.inspect(url: url),
                      ins.health == .intact, let fk = ins.key?.description {
                keys.insert(fk)
                if ins.header != .crxpStub {
                    store?.storeInspections([(url.path, size, mtime, ins)])
                }
            }
        }
    }

    private struct PendingCR3: Sendable {
        let relativePath: String
        let url: URL
        let size: UInt64
        let mtime: Double
        let inode: UInt64?
    }

    /// Inspects orphaned destination CR3s in parallel (reusing & populating `file_cache`) strictly for rename matching.
    private static func inspectDestinationCR3s(_ orphans: [FileEntry], store: IndexStore?) -> [FileEntry] {
        var resolved = orphans
        var uncachedIndices: [Int] = []
        for i in resolved.indices {
            let o = resolved[i]
            if let cached = store?.cachedInspection(path: o.url.path, size: o.size, mtime: o.mtime), cached.header != .crxpStub {
                if cached.health == .intact {
                    resolved[i].frameKey = cached.key?.description
                }
            } else {
                uncachedIndices.append(i)
            }
        }
        guard !uncachedIndices.isEmpty else { return resolved }

        final class OrphanInspectBox: @unchecked Sendable {
            let lock = NSLock()
            var nextPos = 0
            var inspections: [(index: Int, inspection: Inspection)] = []
        }
        let box = OrphanInspectBox()
        let snapshot = resolved
        let indices = uncachedIndices
        let workers = min(8, max(1, ProcessInfo.processInfo.activeProcessorCount), indices.count)
        DispatchQueue.concurrentPerform(iterations: workers) { _ in
            while true {
                box.lock.lock()
                let pos = box.nextPos
                if pos >= indices.count {
                    box.lock.unlock()
                    return
                }
                box.nextPos += 1
                box.lock.unlock()

                let idx = indices[pos]
                let o = snapshot[idx]
                do {
                    let ins = try CR3Inspector.inspect(url: o.url)
                    box.lock.lock()
                    box.inspections.append((idx, ins))
                    box.lock.unlock()
                } catch {
                    // Unreadable/damaged destination orphans are ineligible for rename matching and will be archived/replaced.
                    Logger(subsystem: "com.paritycapture.Parity", category: "BackupPlanner")
                        .debug("Skipping destination CR3 rename inspection for \(o.relativePath): \(error.localizedDescription)")
                }
            }
        }

        var toCache: [(path: String, size: UInt64, mtime: Double, inspection: Inspection)] = []
        for (idx, ins) in box.inspections {
            let o = resolved[idx]
            if ins.header != .crxpStub {
                toCache.append((o.url.path, o.size, o.mtime, ins))
            }
            if ins.health == .intact {
                resolved[idx].frameKey = ins.key?.description
            }
        }
        if !toCache.isEmpty {
            store?.storeInspections(toCache)
        }
        return resolved
    }

    private static func scanDestination(
        root: URL,
        store: IndexStore?,
        primaryTopLevelNames: Set<String>,
        includeCaptureOneCaches: Bool = false,
        canonicalKey: (String) -> String,
        entries: inout [String: FileEntry],
        tempFiles: inout [URL],
        warnings: inout [String]
    ) -> String? {
        let rootParts = root.pathComponents
        let fm = FileManager.default
        var fatalReadError: String?
        var localWarnings: [String] = []
        guard let e = fm.enumerator(
            at: root,
            includingPropertiesForKeys: scanKeys,
            options: [],
            errorHandler: { url, error in
                let std = url.standardizedFileURL
                if std == root.standardizedFileURL || BackupVolumeCheck.mountedVolume(for: root) == nil {
                    fatalReadError = "Could not read \(url.lastPathComponent): \(error.localizedDescription)"
                    return false
                }
                let parts = std.pathComponents
                if parts.starts(with: rootParts), parts.count > rootParts.count {
                    let relPath = Array(parts.dropFirst(rootParts.count)).joined(separator: "/")
                    localWarnings.append("Skipped unreadable folder '\(relPath)' on backup drive: \(error.localizedDescription)")
                    return true
                }
                fatalReadError = "Could not read \(url.lastPathComponent): \(error.localizedDescription)"
                return false
            }
        ) else { return "Could not open backup folder for reading." }

        for case let rawURL as URL in e {
            let rv = try? rawURL.resourceValues(forKeys: Set(scanKeys))
            let url = rawURL.standardizedFileURL
            let parts = url.pathComponents
            guard parts.starts(with: rootParts), parts.count > rootParts.count else { continue }
            let relParts = Array(parts.dropFirst(rootParts.count))
            let relPath = relParts.joined(separator: "/")
            let name = relParts.last ?? ""

            if rv?.isSymbolicLink == true {
                if rv?.isDirectory == true { e.skipDescendants() }
                continue
            }
            if rv?.isDirectory == true {
                if BackupExclusions.shouldSkipDirectory(relativeComponents: relParts, includeCaptureOneCaches: includeCaptureOneCaches)
                    || BackupExclusions.isThirdPartyBackupArtifact(relativeComponents: relParts, primaryTopLevelNames: primaryTopLevelNames) {
                    e.skipDescendants()
                }
                continue
            }
            guard rv?.isRegularFile == true else { continue }
            if BackupExclusions.isParityTempFile(name: name) {
                tempFiles.append(url)
                continue
            }

            // A move interrupted mid-stage: keep it as an orphan under its real (hidden) path so rename
            // matching can put it back where it belongs, or archive it under its original name.
            var archivePath: String?
            var logicalName = name
            if BackupExclusions.isParityStagedMove(name: name) {
                guard let original = BackupExclusions.stagedMoveOriginalName(name) else { continue }
                logicalName = original
                archivePath = (Array(relParts.dropLast()) + [original]).joined(separator: "/")
            } else if BackupExclusions.shouldSkipFile(name: name) {
                continue
            }

            let size = UInt64(max(0, rv?.fileSize ?? 0))
            let mtime = rv?.contentModificationDate?.timeIntervalSince1970 ?? 0
            let ext = (logicalName as NSString).pathExtension.lowercased()
            let isCR3 = ext == "cr3"
            let isDB = archivePath == nil && ext == "cosessiondb"

            let ck = canonicalKey(relPath)
            entries[ck] = FileEntry(
                relativePath: relPath, canonicalKey: ck, url: url,
                size: size, mtime: mtime, inode: fileInode(url),
                isCR3: isCR3, isSQLiteSessionDB: isDB, frameKey: nil,
                archivePath: archivePath
            )
        }
        warnings.append(contentsOf: localWarnings)
        return fatalReadError
    }

    private static func fileInode(_ url: URL) -> UInt64? {
        var st = stat()
        guard lstat(url.path, &st) == 0 else { return nil }
        return UInt64(st.st_ino)
    }

    private static func effectiveSQLiteMtime(for dbURL: URL, baseMtime: Double) -> Double {
        let walPath = dbURL.path + "-wal"
        if let attrs = try? FileManager.default.attributesOfItem(atPath: walPath),
           let walDate = attrs[.modificationDate] as? Date {
            return max(baseMtime, walDate.timeIntervalSince1970)
        }
        return baseMtime
    }

    private static func remainingBytes(
        for entry: FileEntry,
        destinationURL: URL,
        destinationID: String,
        partials: [String: BackupPartialRecord],
        store: IndexStore?,
        activePartialPaths: inout Set<String>
    ) -> UInt64 {
        let partURL = partialURL(for: destinationURL).standardizedFileURL
        guard let attrs = try? FileManager.default.attributesOfItem(atPath: partURL.path),
              let onDiskSize = attrs[.size] as? UInt64,
              onDiskSize > 0 else {
            return entry.size
        }

        // Case 1: Clean pause checkpoint with matching size/mtime.
        if let rec = partials[entry.relativePath],
           rec.sourceSize == entry.size,
           abs(rec.sourceMtime - entry.mtime) <= 1.0,
           rec.bytesWritten > 0, rec.bytesWritten < entry.size,
           onDiskSize >= rec.bytesWritten {
            activePartialPaths.insert(partURL.path)
            return entry.size - rec.bytesWritten
        }

        // Case 2: Unclean crash with persisted stride digests on disk. Strides describe the bytes of the
        // source as it was when they were written, so they only count while the source is unchanged.
        if let rec = partials[entry.relativePath],
           rec.sourceSize == entry.size,
           abs(rec.sourceMtime - entry.mtime) <= 1.0,
           let strides = store?.backupStrides(destinationID: destinationID, relativePath: entry.relativePath),
           !strides.isEmpty {
            let maxValidEnd = strides
                .filter {
                    $0.strideOffset <= onDiskSize
                        && $0.strideLength <= onDiskSize - $0.strideOffset
                        && $0.strideOffset <= entry.size
                        && $0.strideLength <= entry.size - $0.strideOffset
                }
                .map { $0.strideOffset + $0.strideLength }
                .max() ?? 0
            if maxValidEnd > 0 {
                activePartialPaths.insert(partURL.path)
                return entry.size - maxValidEnd
            }
        }
        return entry.size
    }

    /// Fast 64 KB head + 64 KB tail xxHash64 fingerprint for pre-filtering non-CR3 rename candidates.
    static func quickHash(_ url: URL, size: UInt64) -> UInt64? {
        guard let reader = try? FileReader(url: url, noCache: false) else { return nil }
        let sample = 65_536
        var h = XXHash64()
        guard let head = try? reader.read(at: 0, count: sample) else { return nil }
        h.update(head)
        if size > UInt64(sample) {
            let tailOffset = size > UInt64(sample * 2) ? size - UInt64(sample) : UInt64(sample)
            if let tail = try? reader.read(at: tailOffset, count: sample) {
                h.update(tail)
            }
        }
        return h.digest()
    }

    private static func quickHashesMatch(_ a: URL, _ b: URL, size: UInt64) -> Bool {
        guard let ha = quickHash(a, size: size), let hb = quickHash(b, size: size) else { return false }
        return ha == hb
    }

    /// Non-CR3 camera RAW, video, and still capture extensions protected by backup-only detection.
    static func isNonCR3CameraCapture(_ relativePath: String) -> Bool {
        let ext = (relativePath as NSString).pathExtension.lowercased()
        return CaptureFormats.isNonCR3Capture(extension: ext)
    }
}
