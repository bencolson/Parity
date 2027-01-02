import Foundation
import os
import SQLite3

// MARK: - Executor

public enum BackupSyncer {
    /// Executes a planned one-way sync using the adaptive three-path data plane:
    /// - Path A: Same-volume APFS copy-on-write clone (when `policy.allowSameVolumeClone` is enabled).
    /// - Path B: Bounded cached small-file worker pool (`< 2 MiB`) with batched `F_BARRIERFSYNC`.
    /// - Path C: Page-aligned `AlignedSlabPool` streaming with `F_PREALLOCATE`, `F_RDADVISE`, two-mode
    ///   resumable checkpoints, and pipelined 1.5× uncached read-back verification on distinct SSDs.
    public static func execute(
        plan inputPlan: BackupSyncPlan,
        store: IndexStore?,
        audit: AuditLog?,
        allowBulkRemoval: Bool = false,
        allowBackupOnlyArchive: Bool = false,
        allowSubstantialChanges: Bool = false,
        approval: BackupSyncApproval? = nil,
        gate: ExecutionGate? = nil,
        shouldStop: (@Sendable () -> Bool)? = nil,
        bandwidthLimiter: IOBandwidthLimiter? = nil,
        throttleProgress: Bool = false,
        progress: (@Sendable (BackupSyncProgress) -> Void)? = nil
    ) -> BackupSyncResult {
        let recorder = writeSpeedRecorder(for: inputPlan, store: store)
        var result = run(
            plan: inputPlan, store: store, audit: audit, allowBulkRemoval: allowBulkRemoval,
            allowBackupOnlyArchive: allowBackupOnlyArchive, allowSubstantialChanges: allowSubstantialChanges,
            approval: approval, gate: gate, shouldStop: shouldStop, writeSpeed: recorder,
            bandwidthLimiter: bandwidthLimiter,
            throttleProgress: throttleProgress, progress: progress)
        result.writeSpeed = finish(recorder, store: store)
        return result
    }

    /// nil for network shares (their writes land in memory first) and intentionally throttled
    /// background passes (where paced speed shouldn't trigger false slow-drive warnings).
    static func writeSpeedRecorder(for plan: BackupSyncPlan, store: IndexStore?) -> WriteSpeedRecorder? {
        guard plan.hasWork, plan.tuning.largeFileUncached, !plan.policy.backgroundThrottled else { return nil }
        // Plain free space: `availableCapacity` adds what macOS could reclaim, which the drive still sees as used.
        let volume = BackupVolumeCheck.mountedVolume(for: plan.backupRoot)
        let values = try? volume?.resourceValues(forKeys: [.volumeAvailableCapacityKey, .volumeUUIDStringKey])
        // The volume's own ID, so one drive is recognised across sessions, renames and ports.
        let driveID = values?.volumeUUIDString ?? plan.destination.volumeUUID
        return WriteSpeedRecorder(freeBytes: values?.volumeAvailableCapacity.map { UInt64(max(0, $0)) },
                                  driveID: driveID, usual: driveID.flatMap { store?.usualWriteSpeed(driveID: $0) })
    }

    /// Ends the recording, remembering the drive's speed once enough was written to trust it.
    static func finish(_ recorder: WriteSpeedRecorder?, store: IndexStore?) -> WriteSpeed? {
        guard let recorder, let speed = recorder.finish() else { return nil }
        if let id = recorder.driveID, speed.samples.count >= WriteSpeed.slowSamples {
            store?.recordWriteSpeed(driveID: id, speed.normal)
        }
        return speed
    }

    /// Logs a file that couldn't be backed up and describes it as "relative/path: reason" (see `BackupIssue`).
    static func failure(_ item: BackupSyncPlan.CopyItem, _ error: Error, plan: BackupSyncPlan, audit: AuditLog?) -> String {
        var reason = error.localizedDescription
        if case .sourceIO(_, ENOENT)? = error as? ParityError, FileManager.default.fileExists(atPath: plan.primaryRoot.path) {
            reason = "Moved, renamed or deleted in the session while the backup was running. The next backup will pick up the change."
        }
        audit?.append(.init(action: "backup-error", source: item.sourceURL.path, destination: item.destinationURL.path, note: reason))
        return "\(item.relativePath): \(reason)"
    }

    static func run(
        plan inputPlan: BackupSyncPlan,
        store: IndexStore?,
        audit: AuditLog?,
        allowBulkRemoval: Bool = false,
        allowBackupOnlyArchive: Bool = false,
        allowSubstantialChanges: Bool = false,
        approval: BackupSyncApproval? = nil,
        gate: ExecutionGate? = nil,
        shouldStop: (@Sendable () -> Bool)? = nil,
        writeSpeed: WriteSpeedRecorder? = nil,
        priorCopyFailures: Bool = false,
        bandwidthLimiter: IOBandwidthLimiter? = nil,
        throttleProgress: Bool = false,
        progress: (@Sendable (BackupSyncProgress) -> Void)? = nil,
        injectDestinationError: (@Sendable (String) -> Error?)? = nil
    ) -> BackupSyncResult {
        let audit = logAudit(audit, for: inputPlan)
        var result = BackupSyncResult(destination: inputPlan.destination)

        func stopped() -> Bool {
            if let gate {
                if !gate.waitIfPaused() { return true }
            }
            return shouldStop?() == true
        }

        if let issue = inputPlan.preflightIssue {
            result.preflightIssue = issue
            result.finishedAt = Date()
            return result
        }
        var heldForConfirmation = false
        var heldBackupOnly = false
        var heldBulkRemoval = false
        if let approval {
            if !approval.approves(inputPlan) {
                heldForConfirmation = true
                heldBackupOnly = inputPlan.requiresBackupOnlyConfirmation && !approval.approvesBackupOnly(inputPlan)
                heldBulkRemoval = inputPlan.requiresBulkRemovalConfirmation && !approval.approvesArchives(inputPlan)
            }
        } else {
            if inputPlan.requiresBackupOnlyConfirmation && !allowBackupOnlyArchive {
                heldBackupOnly = true
                heldForConfirmation = true
            }
            if inputPlan.requiresBulkRemovalConfirmation && !allowBulkRemoval {
                heldBulkRemoval = true
                heldForConfirmation = true
            }
            if inputPlan.requiresSubstantialChangeConfirmation && !allowSubstantialChanges {
                heldForConfirmation = true
            }
        }
        if heldForConfirmation {
            // Brand-new files that don't exist on the backup yet still copy safely while
            // overwrites, moves, archives, and deletions wait for explicit review.
            if let additive = inputPlan.additiveOnlyPlan() {
                var partial = run(
                    plan: additive,
                    store: store,
                    audit: audit,
                    allowBulkRemoval: false,
                    allowBackupOnlyArchive: false,
                    allowSubstantialChanges: false,
                    approval: nil,
                    gate: gate,
                    shouldStop: shouldStop,
                    writeSpeed: writeSpeed,
                    priorCopyFailures: priorCopyFailures,
                    bandwidthLimiter: bandwidthLimiter,
                    throttleProgress: throttleProgress,
                    progress: progress,
                    injectDestinationError: injectDestinationError
                )
                partial.confirmationBlocked = true
                partial.backupOnlyBlocked = heldBackupOnly
                partial.bulkRemovalBlocked = heldBulkRemoval
                return partial
            }
            result.confirmationBlocked = true
            result.backupOnlyBlocked = heldBackupOnly
            result.bulkRemovalBlocked = heldBulkRemoval
            if !inputPlan.spaceSkippedCopies.isEmpty {
                result.spaceSkippedCount = inputPlan.spaceSkippedCopies.count
                result.spaceSkippedBytes = inputPlan.spaceSkippedCopies.reduce(UInt64(0)) { $0 &+ $1.bytesRemaining }
            }
            if !inputPlan.incompatiblePaths.isEmpty {
                result.incompatibleSkippedCount = inputPlan.incompatiblePaths.count
                result.incompatibleSkippedReasons = inputPlan.incompatiblePaths
            }
            if !inputPlan.deferredForRegularBackup.isEmpty {
                result.deferredForRegularBackupCount = inputPlan.deferredForRegularBackup.count
                result.waitingOnRegularBackups = inputPlan.waitingOnRegularBackups
            }
            result.finishedAt = Date()
            return result
        }

        // Record any non-fatal skipped items (low-space partial plan or incompatible filenames)
        // so callers and logs report what couldn't copy alongside what did.
        if !inputPlan.spaceSkippedCopies.isEmpty {
            result.spaceSkippedCount = inputPlan.spaceSkippedCopies.count
            result.spaceSkippedBytes = inputPlan.spaceSkippedCopies.reduce(UInt64(0)) { $0 &+ $1.bytesRemaining }
            let fmt = ByteCountFormatter()
            fmt.countStyle = .file
            audit?.append(.init(
                action: "backup-warning",
                destination: inputPlan.backupRoot.path,
                note: "Low space: \(result.spaceSkippedCount) \(result.spaceSkippedCount == 1 ? "file" : "files") (\(fmt.string(fromByteCount: Int64(result.spaceSkippedBytes)))) couldn't fit"
            ))
        }
        if !inputPlan.incompatiblePaths.isEmpty {
            result.incompatibleSkippedCount = inputPlan.incompatiblePaths.count
            result.incompatibleSkippedReasons = inputPlan.incompatiblePaths
            audit?.append(.init(
                action: "backup-warning",
                destination: inputPlan.backupRoot.path,
                note: "Skipped \(result.incompatibleSkippedCount) incompatible \(result.incompatibleSkippedCount == 1 ? "file" : "files"): \(inputPlan.incompatiblePaths.prefix(3).joined(separator: "; "))"
            ))
        }
        if !inputPlan.deferredForRegularBackup.isEmpty {
            result.deferredForRegularBackupCount = inputPlan.deferredForRegularBackup.count
            result.waitingOnRegularBackups = inputPlan.waitingOnRegularBackups
            let waiting = inputPlan.waitingOnRegularBackups.isEmpty ? "regular backup" : inputPlan.waitingOnRegularBackups.joined(separator: ", ")
            audit?.append(.init(
                action: "backup-warning",
                destination: inputPlan.backupRoot.path,
                note: "Held \(result.deferredForRegularBackupCount) client-drive \(result.deferredForRegularBackupCount == 1 ? "change" : "changes") until \(waiting) catches up"
            ))
        }

        // Backup copies rewritten with identical bytes but new dates (a Finder copy, a sync tool that
        // doesn't keep dates) only need their dates corrected, not a full copy plus an archived duplicate.
        // Runs only once the plan is cleared to run (after the holds above).
        var prepared = inputPlan
        if !inputPlan.identicalOverwritesResolved {
            let resolved = resolveIdenticalOverwrites(
                inputPlan, store: store, audit: audit,
                shouldStop: { (gate.map { !$0.waitIfPaused() } ?? false) || shouldStop?() == true }, progress: progress)
            prepared = resolved.plan
            result.datesCorrectedCount = resolved.corrected
        }
        let plan = prepared

        let fm = FileManager.default
        let backupRoot = plan.backupRoot
        let throttledIO = plan.policy.backgroundThrottled
        let effectiveLimiter: IOBandwidthLimiter? = bandwidthLimiter ?? (
            throttledIO
                ? IOBandwidthLimiter(bytesPerSecond: IOBandwidthLimiter.recommendedBytesPerSecond(for: plan.sourceProfile, policy: plan.policy))
                : nil
        )
        let baseTuning = plan.tuning
        if throttledIO {
            // Run on a dedicated POSIX Thread rather than Swift Concurrency's cooperative pool:
            // macOS rejects `setiopolicy_np(IOPOL_TYPE_DISK, IOPOL_SCOPE_THREAD, ...)` with EINVAL
            // on GCD/cooperative pool threads, whereas a dedicated Thread honours IOPOL_THROTTLE
            // and switches cleanly back to IOPOL_DEFAULT the moment shooting pauses.
            final class ResultBox: @unchecked Sendable { var value: BackupSyncResult? }
            let box = ResultBox()
            let done = DispatchSemaphore(value: 0)
            let initialResult = result
            let thread = Thread {
                var r = initialResult
                PosixIOHints.setThreadThrottledIO(effectiveLimiter?.isEnabled ?? true)
                box.value = runBody(
                    plan: plan, result: &r, fm: FileManager.default, backupRoot: backupRoot, tuning: baseTuning,
                    throttledIO: throttledIO, limiter: effectiveLimiter, store: store, audit: audit,
                    gate: gate, shouldStop: shouldStop, writeSpeed: writeSpeed,
                    priorCopyFailures: priorCopyFailures, throttleProgress: throttleProgress,
                    progress: progress, injectDestinationError: injectDestinationError
                )
                done.signal()
            }
            thread.name = "com.paritycapture.parity.sync-throttled"
            thread.qualityOfService = .userInitiated
            thread.start()
            done.wait()
            return box.value ?? result
        }
        return runBody(
            plan: plan, result: &result, fm: fm, backupRoot: backupRoot, tuning: baseTuning,
            throttledIO: throttledIO, limiter: effectiveLimiter, store: store, audit: audit,
            gate: gate, shouldStop: shouldStop, writeSpeed: writeSpeed,
            priorCopyFailures: priorCopyFailures, throttleProgress: throttleProgress,
            progress: progress, injectDestinationError: injectDestinationError
        )
    }

    private static func runBody(
        plan: BackupSyncPlan,
        result: inout BackupSyncResult,
        fm: FileManager,
        backupRoot: URL,
        tuning: IoTuningProfile,
        throttledIO: Bool,
        limiter: IOBandwidthLimiter?,
        store: IndexStore?,
        audit: AuditLog?,
        gate: ExecutionGate?,
        shouldStop: (@Sendable () -> Bool)?,
        writeSpeed: WriteSpeedRecorder?,
        priorCopyFailures: Bool,
        throttleProgress: Bool,
        progress: (@Sendable (BackupSyncProgress) -> Void)?,
        injectDestinationError: (@Sendable (String) -> Error?)?
    ) -> BackupSyncResult {
        func stopped() -> Bool {
            if let gate {
                if !gate.waitIfPaused() { return true }
            }
            return shouldStop?() == true
        }
        func isCurrentlyThrottled() -> Bool {
            throttledIO && (limiter?.isEnabled ?? true)
        }

        // Ensure backup root exists (for newly approved folder suggestions).
        if !fm.fileExists(atPath: backupRoot.path) {
            do {
                try fm.createDirectory(at: backupRoot, withIntermediateDirectories: true)
            } catch {
                result.errors.append("Create backup folder: \(error.localizedDescription)")
                result.finishedAt = Date()
                return result
            }
        }

        // Clean up stale temp/partial files left by earlier abandoned runs.
        for stale in plan.staleTempFiles where (try? fm.removeItem(at: stale)) != nil {
            audit?.append(.init(action: "backup-temp-cleanup", destination: stale.path, note: "left by an earlier interrupted run"))
        }

        let totalFiles = plan.moves.count + plan.copies.count + plan.archives.count
        let totalBytes = plan.totalBytesToCopy
        let estimator: ThroughputEstimator? = progress.map { cb in
            ThroughputEstimator(
                destinationID: plan.destination.id,
                volumeName: plan.destination.volumeName,
                filesTotal: totalFiles,
                bytesTotal: totalBytes,
                slowDrive: { writeSpeed?.slowDrive },
                onSnapshot: cb
            )
        }
        if throttleProgress { estimator?.start() }
        defer { estimator?.stop(emitFinal: true) }

        let emit: @Sendable (String, String?) -> Void = { phase, file in
            estimator?.setPhase(phase, file: file)
            if !throttleProgress { estimator?.tick() }
        }

        let addProgressBytes: @Sendable (UInt64, String, String?) -> Void = { delta, phase, file in
            estimator?.setPhase(phase, file: file)
            estimator?.addBytes(delta)
            if !throttleProgress { estimator?.tick() }
        }

        let addProgressFiles: @Sendable (Int) -> Void = { count in
            estimator?.addFiles(count)
            if !throttleProgress { estimator?.tick() }
        }

        let expectedDestDevID = plan.volumeProfile.deviceID
        let expectedDestUUID = plan.destination.volumeUUID ?? plan.volumeProfile.volumeUUID
        let checkDisconnected: @Sendable (Error) -> Bool = { error in
            BackupIOErrors.isDestinationDisconnected(
                error,
                backupRoot: backupRoot,
                expectedDeviceID: expectedDestDevID,
                expectedVolumeUUID: expectedDestUUID
            )
        }
        let ioErrors = ConsecutiveIOErrorTracker()
        let recordDestinationFailure: @Sendable (Error) -> Bool = { error in
            ioErrors.recordFailure(error)
        }
        func noteDriveFailingIfTripped() {
            guard ioErrors.tripped, !result.driveFailing else { return }
            result.driveFailing = true
            let msg = "\(plan.destination.volumeName) had \(ioErrors.limit) I/O errors in a row — the drive may be failing; backup stopped early."
            result.errors.append(msg)
            audit?.append(.init(action: "backup-warning", destination: backupRoot.path, note: msg))
        }

        // Thread-safe tracking of touched parent dirs, archive root, and incremental commit batches
        // (shared by small-file pool & pipelined large-file verifier).
        final class SyncSharedState: @unchecked Sendable {
            let lock = NSLock()
            /// Serializes directory fsync + SQLite batch writes so no record is ever written before
            /// its parent directory has finished flushing.
            let flushLock = NSLock()
            var touchedParentDirs = Set<URL>()
            var touchedRelativeDirs = Set<String>()
            var archiveFolderUsed: URL?
            /// Directories changed (by a commit, move or archive) since they were last flushed.
            var dirsAwaitingSync = Set<URL>()
            var durabilityUnconfirmed = false
            var manifestBatch: [BackupManifestRecord] = []
            var hashBatch: [String: BackupHashRecord] = [:]
            var fileCheckBatch: [String: BackupHashRecord] = [:]
            var lastBatchFlushAt = Date()
            var copiedCount = 0
            var bytesCopied: UInt64 = 0
            var clonedCount = 0
            var repairedCount = 0
            var resumedZeroRereadCount = 0
            var strideRecoveredCount = 0
            var datesNotPreserved = false
            var metadataDegraded = false
        }
        let shared = SyncSharedState()

        let noteTouchedParent: @Sendable (String, URL) -> Void = { relativePath, destinationURL in
            shared.lock.lock()
            shared.touchedParentDirs.insert(destinationURL.deletingLastPathComponent().standardizedFileURL)
            shared.dirsAwaitingSync.insert(destinationURL.deletingLastPathComponent().standardizedFileURL)
            var rel = (relativePath as NSString).deletingLastPathComponent
            while !rel.isEmpty && rel != "." && rel != "/" {
                shared.touchedRelativeDirs.insert(rel)
                let parent = (rel as NSString).deletingLastPathComponent
                if parent == rel { break }
                rel = parent
            }
            shared.lock.unlock()
        }

        // Lazy timestamped archive folder: created only if an archive move actually occurs.
        let runStamp = archiveTimestamp(Date())
        let runArchiveRoot = backupRoot
            .appendingPathComponent(BackupExclusions.archiveFolderName, isDirectory: true)
            .appendingPathComponent(runStamp, isDirectory: true)
        let archiveLock = NSLock()

        let archiveFile: @Sendable (URL, String) throws -> URL = { fileURL, relativePath in
            archiveLock.lock()
            defer { archiveLock.unlock() }
            let target = uniqueArchiveURL(base: runArchiveRoot.appendingPathComponent(relativePath))
            try FileManager.default.createDirectory(at: target.deletingLastPathComponent(), withIntermediateDirectories: true)
            try FileManager.default.moveItem(at: fileURL, to: target)
            shared.lock.lock()
            shared.archiveFolderUsed = runArchiveRoot
            // A move changes both directories; both need flushing for it to survive a power cut.
            shared.touchedParentDirs.insert(target.deletingLastPathComponent().standardizedFileURL)
            shared.dirsAwaitingSync.insert(target.deletingLastPathComponent().standardizedFileURL)
            shared.dirsAwaitingSync.insert(fileURL.deletingLastPathComponent().standardizedFileURL)
            shared.lock.unlock()
            audit?.append(.init(action: "backup-archive", source: fileURL.path, destination: target.path))
            return target
        }

        /// Flushes every directory changed since the last call, so the renames and moves in them
        /// survive a power cut. Done before recording copies or moves in the index, so the index never
        /// says a copy is verified before its directory entry is on disk.
        let syncAwaitingDirectories: @Sendable () -> Void = {
            shared.flushLock.lock()
            defer { shared.flushLock.unlock() }
            shared.lock.lock()
            let dirs = shared.dirsAwaitingSync
            shared.dirsAwaitingSync.removeAll()
            shared.lock.unlock()
            var unconfirmed = false
            for dir in dirs where FileManager.default.fileExists(atPath: dir.path) {
                if !AttributePreserver.fsyncDirectory(dir) { unconfirmed = true }
            }
            if unconfirmed {
                shared.lock.lock(); shared.durabilityUnconfirmed = true; shared.lock.unlock()
            }
        }

        func mergeSharedTallies() {
            shared.lock.lock()
            result.copiedCount += shared.copiedCount; shared.copiedCount = 0
            result.bytesCopied &+= shared.bytesCopied; shared.bytesCopied = 0
            result.clonedCount += shared.clonedCount; shared.clonedCount = 0
            result.repairedCount += shared.repairedCount; shared.repairedCount = 0
            result.resumedZeroRereadCount += shared.resumedZeroRereadCount; shared.resumedZeroRereadCount = 0
            result.strideRecoveredCount += shared.strideRecoveredCount; shared.strideRecoveredCount = 0
            if shared.datesNotPreserved { result.datesNotPreserved = true }
            if shared.metadataDegraded { result.metadataDegraded = true }
            if shared.durabilityUnconfirmed { result.durabilityUnconfirmed = true }
            if result.archiveFolderURL == nil { result.archiveFolderURL = shared.archiveFolderUsed }
            shared.lock.unlock()
        }

        func finishEarly() -> BackupSyncResult {
            // Stopped (shooting resumed) or the drive went: flush what was committed so far, if the
            // drive is still there, rather than leaving it to the end-of-run flush that won't happen.
            if !result.disconnected { syncAwaitingDirectories() }
            mergeSharedTallies()
            if result.durabilityUnconfirmed {
                audit?.append(.init(action: "backup-warning", destination: backupRoot.path,
                                    note: "Destination filesystem didn't confirm writes were flushed to disk"))
            }
            result.finishedAt = Date()
            return result
        }

        // MARK: Phase 1 — Cycle-safe moves & renames

        if !plan.additiveOnly && !plan.moves.isEmpty {
            emit("Moving renamed files", nil)
            // Stage any move whose source is targeted by another move (breaks both cycles and upward/downward
            // rename chains regardless of execution order) or is a case-only rename.
            let destCaseSensitive = plan.destinationCaseSensitive
            func key(_ p: String) -> String {
                let nfc = p.precomposedStringWithCanonicalMapping
                return destCaseSensitive ? nfc : nfc.lowercased()
            }
            let toKeys = Set(plan.moves.map { key($0.toRelativePath) })
            let existingManifest = store?.backupManifest(destinationID: plan.destination.id) ?? [:]

            // On case-insensitive destinations, renaming a parent folder in case only (`Output/day1` -> `Output/Day1`)
            // cannot be done by `createDirectory(Output/Day1)` + file moves, because the existing `Output/day1`
            // directory keeps its old spelling and the next sync would emit the same case-only move forever.
            // Rename any case-changed parent directories top-down through a temporary staging name first.
            var failedDirRenameKeys = Set<String>()
            if !destCaseSensitive {
                struct DirCaseRename {
                    let depth: Int
                    let canonicalFull: String
                    let parentComponents: [String]
                    let fromComponent: String
                    let toComponent: String
                }
                var dirRenamesByKey: [String: DirCaseRename] = [:]
                for m in plan.moves {
                    let fromDirs = Array(m.fromRelativePath.split(separator: "/").map(String.init).dropLast())
                    let toDirs = Array(m.toRelativePath.split(separator: "/").map(String.init).dropLast())
                    let common = min(fromDirs.count, toDirs.count)
                    for d in 0..<common {
                        let fc = fromDirs[d].precomposedStringWithCanonicalMapping
                        let tc = toDirs[d].precomposedStringWithCanonicalMapping
                        guard fc.lowercased() == tc.lowercased() else { break }
                        if fc != tc {
                            let canonicalFull = toDirs[0...d].map { $0.precomposedStringWithCanonicalMapping.lowercased() }.joined(separator: "/")
                            if dirRenamesByKey[canonicalFull] == nil {
                                dirRenamesByKey[canonicalFull] = DirCaseRename(
                                    depth: d,
                                    canonicalFull: canonicalFull,
                                    parentComponents: Array(toDirs[0..<d]),
                                    fromComponent: fromDirs[d],
                                    toComponent: toDirs[d]
                                )
                            }
                        }
                    }
                }
                for dr in dirRenamesByKey.values.sorted(by: { ($0.depth, $0.canonicalFull) < ($1.depth, $1.canonicalFull) }) {
                    if stopped() {
                        result.interrupted = true; return finishEarly()
                    }
                    var parentURL = backupRoot
                    for c in dr.parentComponents { parentURL = parentURL.appendingPathComponent(c, isDirectory: true) }
                    let oldDirURL = parentURL.appendingPathComponent(dr.fromComponent, isDirectory: true)
                    let newDirURL = parentURL.appendingPathComponent(dr.toComponent, isDirectory: true)
                    let stageDirURL = parentURL.appendingPathComponent(".\(dr.fromComponent).\(UUID().uuidString.prefix(8))\(BackupExclusions.stagedMoveSuffix)", isDirectory: true)
                    guard fm.fileExists(atPath: oldDirURL.path) else { continue }
                    do {
                        try ensureInsideRoot(newDirURL, root: backupRoot)
                        try fm.moveItem(at: oldDirURL, to: stageDirURL)
                        do {
                            try fm.moveItem(at: stageDirURL, to: newDirURL)
                            let parentRel = dr.parentComponents.joined(separator: "/")
                            if !parentRel.isEmpty { noteTouchedParent("\(parentRel)/\(dr.toComponent)", newDirURL) }
                        } catch {
                            try? fm.moveItem(at: stageDirURL, to: oldDirURL)
                            throw error
                        }
                    } catch {
                        failedDirRenameKeys.insert(dr.canonicalFull)
                        if checkDisconnected(error) { result.disconnected = true; return finishEarly() }
                        let rel = (dr.parentComponents + [dr.toComponent]).joined(separator: "/")
                        result.errors.append("\(rel): Couldn't rename backup folder. \(error.localizedDescription)")
                        if recordDestinationFailure(error) { noteDriveFailingIfTripped(); return finishEarly() }
                    }
                }
            }

            func isHandledByDirRenameOnly(_ m: BackupSyncPlan.MoveItem) -> Bool {
                guard !destCaseSensitive, m.isCaseOnlyRename else { return false }
                let fromName = m.fromDestinationURL.lastPathComponent.precomposedStringWithCanonicalMapping
                let toName = m.toDestinationURL.lastPathComponent.precomposedStringWithCanonicalMapping
                guard fromName == toName else { return false }
                let dirComps = Array(m.toRelativePath.split(separator: "/").map(String.init).dropLast())
                for d in 0..<dirComps.count {
                    let canonicalPrefix = dirComps[0...d].map { $0.precomposedStringWithCanonicalMapping.lowercased() }.joined(separator: "/")
                    if failedDirRenameKeys.contains(canonicalPrefix) { return false }
                }
                return fm.fileExists(atPath: m.toDestinationURL.path)
            }

            var stagedPaths: [Int: URL] = [:]

            // Put every staged file back at its original path (used when the run stops mid-stage).
            // Anything that can't be restored keeps its `.parity-stage` name, which the next plan
            // rename-matches or archives: staged files are never deleted as stale temp files.
            func rollbackStaged(from start: Int) {
                for j in start..<plan.moves.count {
                    if let staged = stagedPaths[j], fm.fileExists(atPath: staged.path) {
                        try? fm.moveItem(at: staged, to: plan.moves[j].fromDestinationURL)
                    }
                }
            }

            for (i, m) in plan.moves.enumerated() {
                if stopped() {
                    rollbackStaged(from: 0)
                    result.interrupted = true; return finishEarly()
                }
                if isHandledByDirRenameOnly(m) { continue }
                let needsStage = m.isCaseOnlyRename || toKeys.contains(key(m.fromRelativePath))
                if needsStage && fm.fileExists(atPath: m.fromDestinationURL.path) {
                    let stageURL = m.fromDestinationURL.deletingLastPathComponent()
                        .appendingPathComponent(".\(m.fromDestinationURL.lastPathComponent).\(UUID().uuidString.prefix(8))\(BackupExclusions.stagedMoveSuffix)")
                    do {
                        try fm.moveItem(at: m.fromDestinationURL, to: stageURL)
                        stagedPaths[i] = stageURL
                    } catch {
                        if checkDisconnected(error) { result.disconnected = true; return finishEarly() }
                        result.errors.append("\(m.fromRelativePath): Couldn't rename the backup copy. \(error.localizedDescription)")
                        if recordDestinationFailure(error) { noteDriveFailingIfTripped(); return finishEarly() }
                    }
                }
            }

            var manifestAdds: [BackupManifestRecord] = []
            var manifestRemoves: [String] = []
            let existingHashes = store?.backupHashes(destinationID: plan.destination.id) ?? [:]
            var movedHashUpdates: [String: BackupHashRecord] = [:]
            func recordMovedHashIfVerified(_ m: BackupSyncPlan.MoveItem) {
                guard let fk = m.frameKey,
                      let prev = existingHashes[fk], prev.matched,
                      let ps = FileStamp.of(m.sourceURL), ps.size == m.size,
                      let bs = FileStamp.of(m.toDestinationURL), bs.size == m.size,
                      FileStamp.same(ps.mtime, prev.primaryMtime) else { return }
                movedHashUpdates[fk] = BackupHashRecord(
                    primary: ps, backup: bs, at: prev.at, matched: true, xxh64: prev.xxh64
                )
            }
            for (i, m) in plan.moves.enumerated() {
                if stopped() {
                    // Roll back any uncompleted staged files to their original paths.
                    rollbackStaged(from: i)
                    result.interrupted = true
                    break
                }
                if isHandledByDirRenameOnly(m) {
                    noteTouchedParent(m.toRelativePath, m.toDestinationURL)
                    result.movedCount += 1
                    addProgressFiles(1)
                    manifestRemoves.append(m.fromRelativePath)
                    manifestAdds.append(BackupManifestRecord(
                        relativePath: m.toRelativePath, size: m.size, mtime: m.sourceMtime,
                        xxh64: existingManifest[m.fromRelativePath]?.xxh64,
                        primaryInode: m.sourceInode, frameKey: m.frameKey
                    ))
                    recordMovedHashIfVerified(m)
                    audit?.append(.init(action: "backup-move", source: m.fromDestinationURL.path,
                                        destination: m.toDestinationURL.path, frameKey: m.frameKey,
                                        note: "dest=\(plan.destination.volumeName)"))
                    emit("Moving renamed files", m.toRelativePath)
                    continue
                }
                let currentSource = stagedPaths[i] ?? m.fromDestinationURL
                guard fm.fileExists(atPath: currentSource.path) else { continue }
                do {
                    try ensureInsideRoot(m.toDestinationURL, root: backupRoot)
                    try fm.createDirectory(at: m.toDestinationURL.deletingLastPathComponent(), withIntermediateDirectories: true)
                    try fm.moveItem(at: currentSource, to: m.toDestinationURL)
                    ioErrors.recordSuccess()
                    noteTouchedParent(m.toRelativePath, m.toDestinationURL)
                    noteTouchedParent(m.fromRelativePath, m.fromDestinationURL)
                    result.movedCount += 1
                    addProgressFiles(1)
                    manifestRemoves.append(m.fromRelativePath)
                    manifestAdds.append(BackupManifestRecord(
                        relativePath: m.toRelativePath, size: m.size, mtime: m.sourceMtime,
                        xxh64: existingManifest[m.fromRelativePath]?.xxh64,
                        primaryInode: m.sourceInode, frameKey: m.frameKey
                    ))
                    recordMovedHashIfVerified(m)
                    audit?.append(.init(action: "backup-move", source: m.fromDestinationURL.path,
                                        destination: m.toDestinationURL.path, frameKey: m.frameKey,
                                        note: "dest=\(plan.destination.volumeName)"))
                    emit("Moving renamed files", m.toRelativePath)
                } catch {
                    if let staged = stagedPaths[i], fm.fileExists(atPath: staged.path) {
                        try? fm.moveItem(at: staged, to: m.fromDestinationURL)
                    }
                    if checkDisconnected(error) { result.disconnected = true; break }
                    result.errors.append("\(m.fromRelativePath): Couldn't move the backup copy to \(m.toRelativePath). \(error.localizedDescription)")
                    if recordDestinationFailure(error) { noteDriveFailingIfTripped(); break }
                }
            }
            if !result.disconnected { syncAwaitingDirectories() }
            store?.removeBackupManifestEntries(destinationID: plan.destination.id, relativePaths: manifestRemoves)
            store?.recordBackupManifest(destinationID: plan.destination.id, manifestAdds)
            if !movedHashUpdates.isEmpty {
                store?.recordBackupHashes(destinationID: plan.destination.id, movedHashUpdates)
            }
            if result.interrupted || result.disconnected || result.driveFailing {
                return finishEarly()
            }
        }

        // MARK: Phase 2 — Three-Path Verified Copies
        // Path A: Same-volume APFS CoW clone (opt-in)
        // Path B: Small-file concurrent cached worker pool (< 2 MiB) with batched F_BARRIERFSYNC
        // Path C: Large-file AlignedSlabPool streaming + pipelined 1.5× uncached verification

        let destinationID = plan.destination.id
        let flushStoreBatches: @Sendable () -> Void = {
            shared.flushLock.lock()
            defer { shared.flushLock.unlock() }
            // Snapshot pending directories and records together under one lock so every record in this
            // batch has its parent directory flushed BEFORE it is written to the index.
            shared.lock.lock()
            let dirs = shared.dirsAwaitingSync; shared.dirsAwaitingSync.removeAll()
            let m = shared.manifestBatch; shared.manifestBatch.removeAll()
            let h = shared.hashBatch; shared.hashBatch.removeAll()
            let f = shared.fileCheckBatch; shared.fileCheckBatch.removeAll()
            shared.lastBatchFlushAt = Date()
            shared.lock.unlock()

            var unconfirmed = false
            for dir in dirs where FileManager.default.fileExists(atPath: dir.path) {
                if !AttributePreserver.fsyncDirectory(dir) { unconfirmed = true }
            }
            if unconfirmed {
                shared.lock.lock(); shared.durabilityUnconfirmed = true; shared.lock.unlock()
            }
            if !m.isEmpty { store?.recordBackupManifest(destinationID: destinationID, m) }
            if !h.isEmpty { store?.recordBackupHashes(destinationID: destinationID, h) }
            if !f.isEmpty { store?.recordBackupFileChecks(destinationID: destinationID, f) }
        }

        let recordCompletedCopy: @Sendable (PipelinedVerifier.CompletedCommit, Bool, Bool, Int) -> Void = { c, wasCloned, countProgress, batchLimit in
            // Record the touched parent BEFORE queuing the manifest record so `flushStoreBatches`
            // always flushes the file's directory before writing its index entry.
            noteTouchedParent(c.item.relativePath, c.item.destinationURL)
            let now = Date()
            shared.lock.lock()
            if c.flushUnconfirmed { shared.durabilityUnconfirmed = true }
            if !c.datesPreserved { shared.datesNotPreserved = true }
            if c.metadataDegraded { shared.metadataDegraded = true }
            if c.resumeModeWasZeroReread { shared.resumedZeroRereadCount += 1 }
            if c.resumeModeWasStride { shared.strideRecoveredCount += 1 }
            if wasCloned { shared.clonedCount += 1 }
            if c.item.isRepair { shared.repairedCount += 1 }
            shared.copiedCount += 1
            shared.bytesCopied &+= c.copiedBytes
            shared.manifestBatch.append(BackupManifestRecord(
                relativePath: c.item.relativePath, size: c.item.sourceSize, mtime: c.item.sourceMtime,
                xxh64: c.hash.hex16, primaryInode: c.item.sourceInode, frameKey: c.item.frameKey
            ))
            if !tuning.skipsVerification, let record = verifiedCopyRecord(for: c.item, expectedSourceStamp: c.sourceStamp, xxh64: c.hash.hex16) {
                if c.item.isCR3, let fk = c.item.frameKey {
                    shared.hashBatch[fk] = record
                } else {
                    shared.fileCheckBatch[c.item.relativePath] = record
                }
            }
            let shouldFlush = shared.manifestBatch.count >= batchLimit
                || now.timeIntervalSince(shared.lastBatchFlushAt) >= 5.0
            shared.lock.unlock()

            if countProgress { addProgressFiles(1) }
            audit?.append(.init(
                action: c.item.isRepair ? "backup-repair" : (wasCloned ? "backup-clone" : "backup-copy"),
                source: c.item.sourceURL.path,
                destination: c.item.destinationURL.path,
                frameKey: c.item.frameKey,
                xxh64: c.hash.hex16,
                note: c.item.isRepair ? "previous copy failed its checksum" : nil,
                bytes: c.copiedBytes
            ))
            if shouldFlush { flushStoreBatches() }
        }

        // Copies are sorted captures-first, newest-first (`CopyItem.isHigherPriority`).
        // Run camera captures ahead of non-capture files, sidecars, caches, and `.cosessiondb`
        // so an interrupted run always protects the newest captures first.
        let orderedCopies = plan.copies.sorted(by: BackupSyncPlan.CopyItem.isHigherPriority)
        let sqliteCopies = orderedCopies.filter(\.isSQLiteSessionDB)
        let largeCaptureCopies = orderedCopies.filter { !$0.isSQLiteSessionDB && $0.isCaptureFile && $0.sourceSize >= tuning.smallFileThresholdBytes }
        let smallCaptureCopies = orderedCopies.filter { !$0.isSQLiteSessionDB && $0.isCaptureFile && $0.sourceSize < tuning.smallFileThresholdBytes }
        let largeOtherCopies = orderedCopies.filter { !$0.isSQLiteSessionDB && !$0.isCaptureFile && $0.sourceSize >= tuning.smallFileThresholdBytes }
        let smallOtherCopies = orderedCopies.filter { !$0.isSQLiteSessionDB && !$0.isCaptureFile && $0.sourceSize < tuning.smallFileThresholdBytes }
        let canSameVolumeClone = plan.policy.allowSameVolumeClone
            && plan.sourceProfile.deviceID != 0
            && plan.sourceProfile.deviceID == plan.volumeProfile.deviceID
            && plan.volumeProfile.supportsClone

        func runSmallCopies(_ smallCopies: [BackupSyncPlan.CopyItem], phaseLabel: String) {
            guard !result.interrupted && !result.disconnected && !result.driveFailing && !smallCopies.isEmpty else { return }
            emit(phaseLabel, nil)
            // Pre-create all needed parent directories once to avoid mkdir contention across workers.
            for dir in Set(smallCopies.map { $0.destinationURL.deletingLastPathComponent() }) {
                try? fm.createDirectory(at: dir, withIntermediateDirectories: true)
            }

            let workerCount = min(tuning.smallFileWorkers, smallCopies.count)
            let batchSize = tuning.smallFileFlushBatch
            // Each staged file is flushed and evicted from the buffer cache by `verifyAndCommit` before its
            // read-back, so verification reads the drive rather than RAM. (A barrier on one file does not
            // push any other file's dirty pages, so there is no safe batch-wide shortcut.)
            let chunks: [[BackupSyncPlan.CopyItem]] = stride(from: 0, to: smallCopies.count, by: batchSize).map {
                Array(smallCopies[$0..<min($0 + batchSize, smallCopies.count)])
            }

            for batch in chunks {
                if stopped() { result.interrupted = true; break }
                let batchThrottled = isCurrentlyThrottled()
                if throttledIO { PosixIOHints.setThreadThrottledIO(batchThrottled) }

                final class StagedSmallBox: @unchecked Sendable {
                    let lock = NSLock()
                    var nextIndex = 0
                    var staged: [(item: BackupSyncPlan.CopyItem, tmpURL: URL, hash: UInt64, sourceMtime: Double?, sourceStamp: FileStamp?, wasCloned: Bool)] = []
                    var disconnected = false
                    var interrupted = false
                    var errors: [String] = []
                    var changed: [String] = []
                }
                let box = StagedSmallBox()
                let batchSnapshot = batch
                let batchWorkers = batchThrottled ? 1 : workerCount
                let effectiveWorkers = min(batchWorkers, batchSnapshot.count)

                // Use concurrentPerform so the calling thread participates directly, preventing
                // libdispatch cooperative-pool starvation when called from Swift Concurrency tasks.
                DispatchQueue.concurrentPerform(iterations: effectiveWorkers) { _ in
                    while true {
                        if let gate, !gate.waitIfPaused() {
                            box.lock.lock(); box.interrupted = true; box.lock.unlock()
                            return
                        }
                        if shouldStop?() == true {
                            box.lock.lock(); box.interrupted = true; box.lock.unlock()
                            return
                        }
                        box.lock.lock()
                        if box.disconnected || box.interrupted || ioErrors.tripped || box.nextIndex >= batchSnapshot.count {
                            box.lock.unlock()
                            return
                        }
                        let item = batchSnapshot[box.nextIndex]
                        box.nextIndex += 1
                        box.lock.unlock()

                        do {
                            if let injected = injectDestinationError?(item.relativePath) { throw injected }
                            try ensureInsideRoot(item.destinationURL, root: backupRoot)
                            switch try copySmallFileToStaging(
                                item: item,
                                allowClone: canSameVolumeClone,
                                policy: plan.policy,
                                gate: gate,
                                shouldStop: shouldStop,
                                limiter: limiter,
                                throttledIO: batchThrottled
                            ) {
                            case .staged(let staged):
                                addProgressBytes(item.sourceSize, phaseLabel, item.relativePath)
                                box.lock.lock()
                                box.staged.append((item, staged.tmpURL, staged.hash, staged.sourceMtime, staged.sourceStamp, staged.wasCloned))
                                box.lock.unlock()
                            case .changed:
                                audit?.append(.init(action: "backup-skip-changed", source: item.sourceURL.path,
                                                    destination: item.destinationURL.path,
                                                    note: "File changed on primary since planning or during copy; skipped for this pass"))
                                box.lock.lock(); box.changed.append(item.relativePath); box.lock.unlock()
                            case .interrupted:
                                box.lock.lock(); box.interrupted = true; box.lock.unlock()
                            }
                        } catch {
                            let disc = checkDisconnected(error)
                            box.lock.lock()
                            if disc { box.disconnected = true }
                            else {
                                box.errors.append(failure(item, error, plan: plan, audit: audit))
                                _ = recordDestinationFailure(error)
                            }
                            box.lock.unlock()
                        }
                    }
                }

                if !box.changed.isEmpty { result.changedDuringCopy.append(contentsOf: box.changed) }

                // Verify, apply metadata, and atomically commit staged files in parallel across the batch workers.
                if box.disconnected || box.interrupted {
                    for entry in box.staged { unlink(entry.tmpURL.path) }
                } else if !box.staged.isEmpty {
                    let stagedSnapshot = box.staged
                    final class CommitBox: @unchecked Sendable {
                        let lock = NSLock()
                        var nextIndex = 0
                        var completed: [(PipelinedVerifier.CompletedCommit, Bool)] = []
                        var disconnected = false
                        var interrupted = false
                        var errors: [String] = []
                    }
                    let cbox = CommitBox()
                    let commitWorkers = min(batchWorkers, stagedSnapshot.count)
                    DispatchQueue.concurrentPerform(iterations: commitWorkers) { _ in
                        while true {
                            cbox.lock.lock()
                            let idx = cbox.nextIndex
                            if cbox.disconnected || cbox.interrupted || idx >= stagedSnapshot.count {
                                cbox.lock.unlock()
                                return
                            }
                            cbox.nextIndex += 1
                            cbox.lock.unlock()

                            let entry = stagedSnapshot[idx]
                            let job = PipelinedVerifier.PendingCommit(
                                item: entry.item,
                                tmpURL: entry.tmpURL,
                                expectedHash: entry.hash,
                                copiedBytes: entry.item.sourceSize,
                                resumeModeWasZeroReread: false,
                                resumeModeWasStride: false,
                                sourceMtime: entry.sourceMtime,
                                sourceStamp: entry.sourceStamp,
                                refuseOverwrite: plan.additiveOnly,
                                bandwidthLimiter: limiter,
                                throttledIO: throttledIO,
                                gate: gate,
                                shouldStop: shouldStop,
                                archiveExisting: { existingURL in
                                    if plan.policy.archiveReplacedFiles {
                                        return try archiveFile(existingURL, entry.item.relativePath)
                                    }
                                    return nil
                                }
                            )
                            switch PipelinedVerifier.verifyAndCommit(
                                job, profile: plan.volumeProfile, tuning: tuning,
                                destinationID: plan.destination.id, store: store
                            ) {
                            case .success(let committed):
                                ioErrors.recordSuccess()
                                addProgressFiles(1)
                                cbox.lock.lock()
                                cbox.completed.append((committed, entry.wasCloned))
                                cbox.lock.unlock()
                            case .failure(let error):
                                if error is XXHash64.HashCancelled {
                                    cbox.lock.lock()
                                    cbox.interrupted = true
                                    cbox.lock.unlock()
                                } else {
                                    let disc = checkDisconnected(error)
                                    cbox.lock.lock()
                                    if disc { cbox.disconnected = true }
                                    else {
                                        cbox.errors.append(failure(entry.item, error, plan: plan, audit: audit))
                                        _ = recordDestinationFailure(error)
                                    }
                                    cbox.lock.unlock()
                                }
                            }
                        }
                    }
                    if cbox.interrupted {
                        for idx in cbox.nextIndex..<stagedSnapshot.count {
                            unlink(stagedSnapshot[idx].tmpURL.path)
                        }
                    }
                    for (committed, wasCloned) in cbox.completed {
                        recordCompletedCopy(committed, wasCloned, false, 20)
                    }
                    if cbox.disconnected { result.disconnected = true }
                    if cbox.interrupted { result.interrupted = true }
                    if !cbox.errors.isEmpty { result.errors.append(contentsOf: cbox.errors) }
                }

                if result.disconnected || box.disconnected { result.disconnected = true; break }
                if result.interrupted || box.interrupted { result.interrupted = true; break }
                if !box.errors.isEmpty { result.errors.append(contentsOf: box.errors) }
                if ioErrors.tripped { noteDriveFailingIfTripped(); break }
            }
            flushStoreBatches()
        }

        func runLargeCopies(_ largeCopies: [BackupSyncPlan.CopyItem], phaseLabel: String) {
            guard !result.interrupted && !result.disconnected && !result.driveFailing && !largeCopies.isEmpty else { return }
            let maxItemSize = largeCopies.map(\.sourceSize).max() ?? 0
            // Keep 4 MiB slabs for medium files (< 32 MiB) for crisp pause granularity; full 8–16 MiB slabs for big media.
            let activeSlabBytes = maxItemSize >= (32 << 20) ? tuning.slabBytes : min(tuning.slabBytes, 4 << 20)
            let slabPool = AlignedSlabPool(slabBytes: activeSlabBytes, slabCount: tuning.ringSlabCount)
            defer { slabPool.close() }

            let verifier = PipelinedVerifier(
                maxInFlight: tuning.pipelineVerification ? 2 : 1,
                profile: plan.volumeProfile,
                tuning: tuning,
                destinationID: plan.destination.id,
                store: store,
                onComplete: { committed in
                    ioErrors.recordSuccess()
                    // Record each large file as it finishes (flushing in small batches of 4 or every 5s)
                    // so a crash or power cut during a long run loses at most a few files of bookkeeping.
                    recordCompletedCopy(committed, false, true, 4)
                }
            )
            var submittedToVerifier = false

            for item in largeCopies {
                if stopped() { result.interrupted = true; break }
                let itemThrottled = isCurrentlyThrottled()
                if throttledIO { PosixIOHints.setThreadThrottledIO(itemThrottled) }
                emit(phaseLabel, item.relativePath)

                let maxAttempts = 1 + plan.policy.maxTransientRetries
                var mutationRetried = false
                var attempt = 0
                while attempt < maxAttempts {
                    attempt += 1
                    do {
                        if let injected = injectDestinationError?(item.relativePath) { throw injected }
                        try ensureInsideRoot(item.destinationURL, root: backupRoot)
                        try fm.createDirectory(at: item.destinationURL.deletingLastPathComponent(), withIntermediateDirectories: true)

                        // Optional Path A: same-volume APFS CoW clone for large files when opted in.
                        var cloneStat = stat()
                        if canSameVolumeClone, lstat(item.sourceURL.path, &cloneStat) == 0,
                           statMatchesPlan(cloneStat, size: item.sourceSize) {
                            let tmpURL = item.destinationURL.deletingLastPathComponent()
                                .appendingPathComponent(".\(item.destinationURL.lastPathComponent).\(UUID().uuidString.prefix(8)).parity-tmp")
                            if PosixIOHints.tryClone(from: item.sourceURL.path, to: tmpURL.path) {
                                let hash: UInt64
                                do {
                                    hash = try XXHash64.hashFile(item.sourceURL, noCache: false, readAhead: true, chunkSize: activeSlabBytes)
                                } catch {
                                    unlink(tmpURL.path)
                                    throw asSourceError(error)
                                }
                                // Clone and hash read the source separately; only commit the clone if the source
                                // didn't change in between. Otherwise discard it and use the streaming path below,
                                // which has its own mutation handling.
                                var afterStat = stat()
                                if lstat(item.sourceURL.path, &afterStat) == 0, sameFileState(cloneStat, afterStat) {
                                    addProgressBytes(item.bytesRemaining, "Cloning files", item.relativePath)
                                    let job = PipelinedVerifier.PendingCommit(
                                        item: item, tmpURL: tmpURL, expectedHash: hash, copiedBytes: item.sourceSize,
                                        resumeModeWasZeroReread: false, resumeModeWasStride: false,
                                        sourceMtime: mtimeSeconds(cloneStat),
                                        sourceStamp: stampOf(cloneStat),
                                        refuseOverwrite: plan.additiveOnly,
                                        bandwidthLimiter: limiter,
                                        throttledIO: throttledIO,
                                        gate: gate,
                                        shouldStop: shouldStop,
                                        archiveExisting: { existingURL in
                                            if plan.policy.archiveReplacedFiles { return try archiveFile(existingURL, item.relativePath) }
                                            return nil
                                        }
                                    )
                                    switch PipelinedVerifier.verifyAndCommit(
                                        job, profile: plan.volumeProfile, tuning: tuning,
                                        destinationID: plan.destination.id, store: store
                                    ) {
                                    case .success(let committed): recordCompletedCopy(committed, true, true, 4)
                                    case .failure(let err):
                                        if err is XXHash64.HashCancelled {
                                            result.interrupted = true
                                        } else {
                                            throw err
                                        }
                                    }
                                    break
                                }
                                unlink(tmpURL.path)
                            }
                        }

                        let stageOutcome = try streamLargeFileToStaging(
                            item: item,
                            destinationID: plan.destination.id,
                            policy: plan.policy,
                            tuning: tuning,
                            slabPool: slabPool,
                            store: store,
                            gate: gate,
                            shouldStop: shouldStop,
                            writeSpeed: writeSpeed,
                            limiter: limiter,
                            throttledIO: throttledIO,
                            onChunkBytes: { delta in
                                addProgressBytes(delta, phaseLabel, item.relativePath)
                            }
                        )
                        switch stageOutcome {
                        case .interrupted(let chunkBytes, let flushUnconfirmed):
                            result.bytesCopied &+= chunkBytes
                            if flushUnconfirmed { result.durabilityUnconfirmed = true }
                            result.interrupted = true
                        case .sourceChangedMidCopy:
                            if !mutationRetried {
                                mutationRetried = true
                                audit?.append(.init(action: "backup-retry-changed", source: item.sourceURL.path,
                                                    destination: item.destinationURL.path,
                                                    note: "File modified on primary during copy; retrying once"))
                                continue
                            }
                            audit?.append(.init(action: "backup-skip-changed", source: item.sourceURL.path,
                                                destination: item.destinationURL.path,
                                                note: "File still changing on primary; skipped for this pass"))
                            result.changedDuringCopy.append(item.relativePath)
                        case .staged(let tmpURL, let expectedHash, let copiedBytes, let resumeMode, let sourceMtime, let sourceStamp):
                            let job = PipelinedVerifier.PendingCommit(
                                item: item,
                                tmpURL: tmpURL,
                                expectedHash: expectedHash,
                                copiedBytes: copiedBytes,
                                resumeModeWasZeroReread: resumeMode == .cleanZeroReread,
                                resumeModeWasStride: resumeMode == .strideRecovered,
                                sourceMtime: sourceMtime,
                                sourceStamp: sourceStamp,
                                refuseOverwrite: plan.additiveOnly,
                                bandwidthLimiter: limiter,
                                throttledIO: throttledIO,
                                gate: gate,
                                shouldStop: shouldStop,
                                archiveExisting: { existingURL in
                                    if plan.policy.archiveReplacedFiles {
                                        return try archiveFile(existingURL, item.relativePath)
                                    }
                                    return nil
                                }
                            )
                            submittedToVerifier = true
                            verifier.submit(job, synchronous: isCurrentlyThrottled() || !tuning.pipelineVerification)
                        }
                        break
                    } catch {
                        if checkDisconnected(error) {
                            result.disconnected = true
                            break
                        }
                        if BackupIOErrors.isTransient(error) && attempt < maxAttempts {
                            let baseDelay = 0.5 * pow(2.0, Double(attempt - 1))
                            let jitter = Double.random(in: 0...0.25)
                            let keepGoing = gate?.sleepInterruptible(baseDelay + jitter) ?? {
                                Thread.sleep(forTimeInterval: baseDelay + jitter)
                                return shouldStop?() != true
                            }()
                            if !keepGoing {
                                result.interrupted = true
                                break
                            }
                            continue
                        }
                        result.errors.append(failure(item, error, plan: plan, audit: audit))
                        if recordDestinationFailure(error) { noteDriveFailingIfTripped() }
                        break
                    }
                }
                if result.interrupted || result.disconnected || result.driveFailing { break }
            }

            // Drain all pipelined verification & commit jobs before moving to the next tier.
            if submittedToVerifier && tuning.pipelineVerification {
                emit(ThroughputEstimator.verifyingPhase, nil)
            }
            let verified = verifier.waitAll()
            for (item, error) in verified.errors {
                if error is XXHash64.HashCancelled {
                    result.interrupted = true
                } else if checkDisconnected(error) {
                    result.disconnected = true
                } else {
                    result.errors.append(failure(item, error, plan: plan, audit: audit))
                    if recordDestinationFailure(error) { noteDriveFailingIfTripped() }
                }
            }
            flushStoreBatches()
        }

        // 2a. Camera captures first (newest first), before sidecars, exports, caches, and `.cosessiondb`.
        runLargeCopies(largeCaptureCopies, phaseLabel: "Copying captures")
        runSmallCopies(smallCaptureCopies, phaseLabel: "Copying captures")

        // 2b. Non-capture session files (exports/docs before sidecars before caches, newest first).
        runLargeCopies(largeOtherCopies, phaseLabel: "Copying files")
        runSmallCopies(smallOtherCopies, phaseLabel: "Copying files")

        // 2c. SQLite `.cosessiondb` copies via live-safe online backup API.
        for item in sqliteCopies {
            if result.interrupted || result.disconnected || result.driveFailing { break }
            if stopped() { result.interrupted = true; break }
            if plan.additiveOnly && fm.fileExists(atPath: item.destinationURL.path) { continue }
            emit("Copying session database", item.relativePath)
            do {
                try ensureInsideRoot(item.destinationURL, root: backupRoot)
                try fm.createDirectory(at: item.destinationURL.deletingLastPathComponent(), withIntermediateDirectories: true)
                let effectiveMtime = max(item.sourceMtime, effectiveWalMtime(for: item.sourceURL))
                let historyKeep = plan.policy.archiveReplacedFiles ? plan.policy.sessionDatabaseHistoryCount : 0
                let historyDir = backupRoot
                    .appendingPathComponent(BackupExclusions.archiveFolderName, isDirectory: true)
                    .appendingPathComponent(BackupExclusions.sessionDatabaseHistoryFolderName, isDirectory: true)
                    .appendingPathComponent((item.relativePath as NSString).deletingLastPathComponent, isDirectory: true)
                let ok = try copySQLiteSessionDB(
                    from: item.sourceURL,
                    to: item.destinationURL,
                    profile: plan.volumeProfile,
                    overrideMtime: effectiveMtime,
                    historyDirectory: historyKeep > 0 ? historyDir : nil,
                    historyKeep: historyKeep,
                    gate: gate,
                    shouldStop: shouldStop
                )
                if !ok.completed {
                    result.interrupted = true
                    break
                }
                if !ok.datesPreserved { result.datesNotPreserved = true }
                if ok.metadataDegraded { result.metadataDegraded = true }
                if ok.flushUnconfirmed { result.durabilityUnconfirmed = true }
                if let archivedDir = ok.archivedHistoryDirectory {
                    shared.lock.lock()
                    shared.touchedParentDirs.insert(archivedDir.standardizedFileURL)
                    shared.dirsAwaitingSync.insert(archivedDir.standardizedFileURL)
                    shared.lock.unlock()
                }
                noteTouchedParent(item.relativePath, item.destinationURL)
                ioErrors.recordSuccess()
                result.copiedCount += 1
                result.bytesCopied &+= item.sourceSize
                addProgressBytes(item.bytesRemaining, "Copying session database", item.relativePath)
                addProgressFiles(1)
                shared.lock.lock()
                shared.manifestBatch.append(BackupManifestRecord(
                    relativePath: item.relativePath, size: item.sourceSize, mtime: effectiveMtime,
                    xxh64: nil, primaryInode: item.sourceInode, frameKey: nil
                ))
                shared.lock.unlock()
                audit?.append(.init(action: "backup-sqlite", source: item.sourceURL.path,
                                    destination: item.destinationURL.path,
                                    note: "dest=\(plan.destination.volumeName)"))
            } catch {
                if checkDisconnected(error) { result.disconnected = true; break }
                result.errors.append(failure(item, error, plan: plan, audit: audit))
                if recordDestinationFailure(error) { noteDriveFailingIfTripped(); break }
            }
        }
        flushStoreBatches()

        if result.interrupted || result.disconnected || result.driveFailing {
            return finishEarly()
        }

        // MARK: Phase 3 — Archive or remove orphaned files

        /// Confirms the master session folder is still mounted on the same volume and readable, so a
        /// disappearing session drive can never make `fileExists` return false and wipe backups.
        func isPrimarySessionAvailable(checkMounts: Bool) -> Bool {
            var st = stat()
            guard stat(plan.primaryRoot.path, &st) == 0,
                  (st.st_mode & S_IFMT) == S_IFDIR else { return false }
            if plan.sourceProfile.deviceID != 0 && st.st_dev != plan.sourceProfile.deviceID {
                return false
            }
            guard let dir = opendir(plan.primaryRoot.path) else { return false }
            closedir(dir)
            if checkMounts {
                guard BackupVolumeCheck.mountedVolume(for: plan.primaryRoot) != nil else { return false }
                if let expectedUUID = plan.sourceProfile.volumeUUID {
                    guard BackupVolumeCheck.volumeUUID(for: plan.primaryRoot) == expectedUUID else { return false }
                }
            }
            return true
        }

        var removedManifestPaths: [String] = []
        if !plan.additiveOnly && !plan.archives.isEmpty {
            if priorCopyFailures || !result.errors.isEmpty || !result.changedDuringCopy.isEmpty
                || !plan.spaceSkippedCopies.isEmpty || !plan.incompatiblePaths.isEmpty {
                result.cleanupPostponed = true
                let reason: String
                if !plan.spaceSkippedCopies.isEmpty {
                    reason = "some files didn't fit on the backup drive"
                } else if !plan.incompatiblePaths.isEmpty {
                    reason = "some files were skipped due to incompatible names"
                } else {
                    reason = "copies did not finish cleanly"
                }
                audit?.append(.init(
                    action: "backup-warning",
                    destination: backupRoot.path,
                    note: "Cleanup postponed: \(plan.archives.count) \(plan.archives.count == 1 ? "file" : "files") kept because \(reason)"
                ))
            } else if !isPrimarySessionAvailable(checkMounts: true) {
                result.cleanupPostponed = true
                audit?.append(.init(
                    action: "backup-warning",
                    destination: backupRoot.path,
                    note: "Cleanup postponed: master session folder is unavailable or unreadable"
                ))
            } else {
                for (idx, item) in plan.archives.enumerated() {
                    if stopped() { result.interrupted = true; break }
                    if !isPrimarySessionAvailable(checkMounts: idx > 0 && idx % 16 == 0) {
                        result.cleanupPostponed = true
                        audit?.append(.init(
                            action: "backup-warning",
                            destination: backupRoot.path,
                            note: "Cleanup stopped: master session folder became unavailable or unreadable"
                        ))
                        break
                    }
                    guard fm.fileExists(atPath: item.destinationURL.path) else {
                        removedManifestPaths.append(item.relativePath)
                        continue
                    }
                    // The plan was made before the copies ran, which can take a while. If the file is back in
                    // the master session (restored from Trash, say), its backup copy isn't an orphan any more:
                    // keep it, and let the next sync plan decide what to do with it.
                    let isExcludedTrash = plan.policy.excludeSessionTrash && BackupExclusions.isSessionTrashPath(item.relativePath)
                    if !isExcludedTrash && fm.fileExists(atPath: plan.primaryRoot.appendingPathComponent(item.relativePath).path) {
                        result.keptReappearedCount += 1
                        audit?.append(.init(action: "backup-warning", destination: item.destinationURL.path,
                                            note: "Kept: back in the session since the sync was planned"))
                        continue
                    }
                    emit(plan.policy.archiveRemovedFiles ? "Archiving removed files" : "Removing files", item.relativePath)
                    do {
                        if plan.policy.archiveRemovedFiles {
                            _ = try archiveFile(item.destinationURL, item.archiveRelativePath)
                            result.archivedCount += 1
                        } else {
                            try fm.removeItem(at: item.destinationURL)
                            result.deletedCount += 1
                            audit?.append(.init(action: "backup-delete", source: nil, destination: item.destinationURL.path,
                                                note: "dest=\(plan.destination.volumeName)"))
                        }
                        noteTouchedParent(item.relativePath, item.destinationURL)
                        ioErrors.recordSuccess()
                        removedManifestPaths.append(item.relativePath)
                        addProgressFiles(1)
                    } catch {
                        if checkDisconnected(error) { result.disconnected = true; break }
                        result.errors.append("\(item.relativePath): Couldn't archive the backup copy. \(error.localizedDescription)")
                        if recordDestinationFailure(error) { noteDriveFailingIfTripped(); break }
                    }
                }
            }
        }
        store?.removeBackupManifestEntries(destinationID: plan.destination.id, relativePaths: removedManifestPaths)

        // MARK: Phase 4 — Flush parent directories, prune empty dirs & finalize directory metadata post-order

        if !result.interrupted && !result.disconnected {
            if !result.cleanupPostponed {
                pruneEmptyDirectories(
                    under: backupRoot,
                    primaryRoot: plan.primaryRoot,
                    includeCaptureOneCaches: plan.policy.includeCaptureOneCaches,
                    excludeSessionTrash: plan.policy.excludeSessionTrash
                )
            }
            shared.lock.lock()
            let dirsToSync = shared.touchedParentDirs
            let relDirs = shared.touchedRelativeDirs
            result.archiveFolderURL = shared.archiveFolderUsed
            shared.lock.unlock()
            for dirURL in dirsToSync where fm.fileExists(atPath: dirURL.path) {
                if !AttributePreserver.fsyncDirectory(dirURL) {
                    shared.lock.lock(); shared.durabilityUnconfirmed = true; shared.lock.unlock()
                }
            }
            AttributePreserver.finalizeDirectoriesPostOrder(
                touchedRelativeDirectories: relDirs,
                primaryRoot: plan.primaryRoot,
                backupRoot: backupRoot,
                profile: plan.volumeProfile
            )
        } else {
            if !result.disconnected { syncAwaitingDirectories() }
            shared.lock.lock()
            result.archiveFolderURL = shared.archiveFolderUsed
            shared.lock.unlock()
        }
        mergeSharedTallies()

        if result.durabilityUnconfirmed {
            audit?.append(.init(action: "backup-warning", destination: backupRoot.path,
                                note: "Destination filesystem didn't confirm writes were flushed to disk"))
        }
        if result.datesNotPreserved {
            audit?.append(.init(action: "backup-warning", destination: backupRoot.path,
                                note: "File dates not kept by destination filesystem"))
        } else if result.metadataDegraded {
            audit?.append(.init(action: "backup-warning", destination: backupRoot.path,
                                note: "Some macOS metadata (xattrs/flags) could not be stored by destination filesystem"))
        }

        emit("Finishing", nil)
        result.finishedAt = Date()
        return result
    }

    /// `audit`, also writing the human-readable log into the destination's `_Parity/Logs` folder when the
    /// plan's policy asks for it.
    public static func logAudit(_ audit: AuditLog?, for plan: BackupSyncPlan) -> AuditLog? {
        guard let audit, plan.policy.writesLogsToBackup, audit.mirrorLogsDirectory == nil else { return audit }
        return audit.mirrored(to: backupLogsDirectory(for: plan.backupRoot))
    }

    /// `<BackupSession>/_Parity/Logs`.
    public static func backupLogsDirectory(for backupRoot: URL) -> URL {
        backupRoot.appendingPathComponent(BackupExclusions.archiveFolderName, isDirectory: true)
            .appendingPathComponent(TransferLog.folderName, isDirectory: true)
    }

    /// Removes same-size overwrites whose backup copy is byte-identical to the session copy, correcting
    /// the backup's dates instead. Repairs (known checksum mismatches), the session database and any
    /// copy that can't be compared or re-dated are left to the normal verified copy.
    static func resolveIdenticalOverwrites(
        _ input: BackupSyncPlan,
        store: IndexStore?,
        audit: AuditLog?,
        shouldStop: () -> Bool,
        progress: (@Sendable (BackupSyncProgress) -> Void)?
    ) -> (plan: BackupSyncPlan, corrected: Int) {
        var plan = input
        plan.identicalOverwritesResolved = true
        let candidates = plan.copies.indices.filter { i in
            let c = plan.copies[i]
            return c.isOverwrite && !c.isRepair && !c.isSQLiteSessionDB && FileStamp.of(c.destinationURL)?.size == c.sourceSize
        }
        guard !candidates.isEmpty else { return (plan, 0) }

        let fm = FileManager.default
        let tolerance = max(plan.policy.mtimeTolerance, plan.volumeProfile.timestampTolerance)
        let totalBytes = candidates.reduce(UInt64(0)) { $0 &+ plan.copies[$1].sourceSize }
        var bytesDone: UInt64 = 0
        var resolved = Set<Int>()
        var manifest: [BackupManifestRecord] = []
        var frameRecords: [String: BackupHashRecord] = [:]
        var fileRecords: [String: BackupHashRecord] = [:]
        for (n, i) in candidates.enumerated() {
            let c = plan.copies[i]
            progress?(BackupSyncProgress(
                destinationID: plan.destination.id, volumeName: plan.destination.volumeName,
                phase: "Checking for unchanged files", filesDone: n, filesTotal: candidates.count,
                bytesDone: bytesDone, bytesTotal: totalBytes, currentFile: c.relativePath))
            bytesDone &+= c.sourceSize
            guard let before = FileStamp.of(c.sourceURL), before.size == c.sourceSize,
                  abs(before.mtime - c.sourceMtime) < 0.001,
                  let destinationBefore = FileStamp.of(c.destinationURL) else { continue }
            guard let cmp = contentsEqualWithHash(c.sourceURL, c.destinationURL, shouldStop: shouldStop) else {
                if shouldStop() { break }
                continue
            }
            // Either copy written to while it was compared (another tool still at work) gets the normal
            // verified copy instead: its bytes may no longer be the ones compared.
            guard cmp.equal, FileStamp.of(c.sourceURL) == before, FileStamp.of(c.destinationURL) == destinationBefore else { continue }

            var dates: [FileAttributeKey: Any] = [.modificationDate: Date(timeIntervalSince1970: c.sourceMtime)]
            if let created = (try? fm.attributesOfItem(atPath: c.sourceURL.path))?[.creationDate] { dates[.creationDate] = created }
            guard (try? fm.setAttributes(dates, ofItemAtPath: c.destinationURL.path)) != nil,
                  let after = FileStamp.of(c.destinationURL), after.size == c.sourceSize,
                  abs(after.mtime - c.sourceMtime) <= tolerance else { continue }

            resolved.insert(i)
            let partial = BackupPlanner.partialURL(for: c.destinationURL)
            if fm.fileExists(atPath: partial.path) { try? fm.removeItem(at: partial) }
            store?.removeBackupPartial(destinationID: plan.destination.id, relativePath: c.relativePath)
            manifest.append(BackupManifestRecord(
                relativePath: c.relativePath, size: c.sourceSize, mtime: c.sourceMtime,
                xxh64: cmp.xxh64, primaryInode: c.sourceInode, frameKey: c.frameKey))
            let record = BackupHashRecord(primary: before, backup: after, at: Date(), matched: true, xxh64: cmp.xxh64)
            if c.isCR3, let fk = c.frameKey { frameRecords[fk] = record } else { fileRecords[c.relativePath] = record }
            audit?.append(.init(action: "backup-date-fix", source: c.sourceURL.path, destination: c.destinationURL.path,
                                frameKey: c.frameKey, xxh64: cmp.xxh64, note: "contents identical, only the dates differed", bytes: nil))
        }
        guard !resolved.isEmpty else { return (plan, 0) }
        store?.recordBackupManifest(destinationID: plan.destination.id, manifest)
        store?.recordBackupHashes(destinationID: plan.destination.id, frameRecords)
        store?.recordBackupFileChecks(destinationID: plan.destination.id, fileRecords)
        plan.copies = plan.copies.enumerated().filter { !resolved.contains($0.offset) }.map(\.element)
        plan.totalBytesToCopy = plan.copies.reduce(UInt64(0)) { $0 &+ $1.bytesRemaining }
        return (plan, resolved.count)
    }

    /// Byte-for-byte comparison of two files of equal size, stopping at the first difference.
    /// Nil if either can't be read or `shouldStop` returned true.
    static func contentsEqual(_ a: URL, _ b: URL, chunkSize: Int = 4 << 20, shouldStop: () -> Bool) -> Bool? {
        contentsEqualWithHash(a, b, chunkSize: chunkSize, shouldStop: shouldStop)?.equal
    }

    /// Byte-for-byte comparison that also computes `XXHash64` in the same streaming pass so
    /// date-corrected backups still record a verified content hash with zero extra I/O.
    static func contentsEqualWithHash(
        _ a: URL,
        _ b: URL,
        chunkSize: Int = 4 << 20,
        shouldStop: () -> Bool
    ) -> (equal: Bool, xxh64: String?)? {
        let fa = open(a.path, O_RDONLY), fb = open(b.path, O_RDONLY)
        defer { if fa >= 0 { close(fa) }; if fb >= 0 { close(fb) } }
        guard fa >= 0, fb >= 0 else { return nil }
        _ = fcntl(fa, F_NOCACHE, 1); _ = fcntl(fb, F_NOCACHE, 1)
        let ba = UnsafeMutableRawPointer.allocate(byteCount: chunkSize, alignment: 16384)
        let bb = UnsafeMutableRawPointer.allocate(byteCount: chunkSize, alignment: 16384)
        defer { ba.deallocate(); bb.deallocate() }
        var hasher = XXHash64()
        var offset: off_t = 0
        while true {
            if shouldStop() { return nil }
            let ra = readFully(fa, ba, chunkSize, offset), rb = readFully(fb, bb, chunkSize, offset)
            guard ra >= 0, rb >= 0 else { return nil }
            if ra != rb || memcmp(ba, bb, ra) != 0 { return (false, nil) }
            if ra == 0 { return (true, hasher.digest().hex16) }
            hasher.update(UnsafeRawBufferPointer(start: ba, count: ra))
            offset += off_t(ra)
        }
    }

    private static func readFully(_ fd: Int32, _ buf: UnsafeMutableRawPointer, _ count: Int, _ offset: off_t) -> Int {
        var got = 0
        while got < count {
            let r = pread(fd, buf + got, count - got, offset + off_t(got))
            if r < 0 { if errno == EINTR { continue }; return -1 }
            if r == 0 { break }
            got += r
        }
        return got
    }

    /// Checksum record for a copy that was just verified and committed, taken from both files' current
    /// stamps (the commit's rename and attribute changes move the backup's ctime). Nil for the session
    /// database (copied through SQLite, so its bytes differ) or if the source changed since it was copied.
    static func verifiedCopyRecord(
        for item: BackupSyncPlan.CopyItem,
        expectedSourceStamp: FileStamp? = nil,
        xxh64: String? = nil,
        at: Date = Date()
    ) -> BackupHashRecord? {
        guard !item.isSQLiteSessionDB,
              let ps = FileStamp.of(item.sourceURL), ps.size == item.sourceSize, abs(ps.mtime - item.sourceMtime) < 0.001,
              let bs = FileStamp.of(item.destinationURL), bs.size == item.sourceSize else { return nil }
        if let expected = expectedSourceStamp,
           !(ps.size == expected.size && FileStamp.same(ps.mtime, expected.mtime) && FileStamp.same(ps.ctime, expected.ctime)) {
            return nil
        }
        return BackupHashRecord(primary: ps, backup: bs, at: at, matched: true, xxh64: xxh64)
    }

    // MARK: Path B — Small-File Cached Staging Copy

    private struct StagedSmallFile {
        var tmpURL: URL
        var hash: UInt64
        /// mtime of the source as of the read (nil for clones, whose metadata comes from the source).
        var sourceMtime: Double?
        var sourceStamp: FileStamp?
        var wasCloned: Bool
    }

    private enum SmallStageOutcome {
        case staged(StagedSmallFile)
        /// The source no longer matches the plan, or kept changing while being read.
        case changed
        case interrupted
    }

    static func mtimeSeconds(_ st: stat) -> Double {
        Double(st.st_mtimespec.tv_sec) + Double(st.st_mtimespec.tv_nsec) / 1_000_000_000
    }

    static func ctimeSeconds(_ st: stat) -> Double {
        Double(st.st_ctimespec.tv_sec) + Double(st.st_ctimespec.tv_nsec) / 1_000_000_000
    }

    static func stampOf(_ st: stat) -> FileStamp {
        FileStamp(size: UInt64(max(0, st.st_size)), mtime: mtimeSeconds(st), ctime: ctimeSeconds(st))
    }

    /// Rejects any destination whose existing parent directory resolves via a symlink outside `root`.
    static func ensureInsideRoot(_ destinationURL: URL, root: URL) throws {
        let resolvedRoot = root.standardizedFileURL.resolvingSymlinksInPath().path
        var dir = destinationURL.deletingLastPathComponent().standardizedFileURL
        let fm = FileManager.default
        while !fm.fileExists(atPath: dir.path) {
            let parent = dir.deletingLastPathComponent()
            if parent.path == dir.path { break }
            dir = parent
        }
        let resolvedDir = dir.resolvingSymlinksInPath().path
        guard resolvedDir == resolvedRoot || resolvedDir.hasPrefix(resolvedRoot + "/") else {
            throw ParityError.preflight("Destination path escapes backup folder via a symbolic link: \(destinationURL.lastPathComponent)")
        }
    }

    /// True when `st` still has the planned size and, if `mtime` is given, the planned modification
    /// time (1 s tolerance, matching the partial-checkpoint checks). A fresh copy only needs the size
    /// to match (it stamps the read-time mtime on the backup); resuming onto old bytes needs both.
    static func statMatchesPlan(_ st: stat, size: UInt64, mtime: Double? = nil) -> Bool {
        guard UInt64(max(0, st.st_size)) == size else { return false }
        if let mtime { return abs(mtimeSeconds(st) - mtime) <= 1.0 }
        return true
    }

    /// True when two stats of the same path show no change in size, mtime or ctime.
    static func sameFileState(_ a: stat, _ b: stat) -> Bool {
        a.st_size == b.st_size
            && a.st_mtimespec.tv_sec == b.st_mtimespec.tv_sec && a.st_mtimespec.tv_nsec == b.st_mtimespec.tv_nsec
            && a.st_ctimespec.tv_sec == b.st_ctimespec.tv_sec && a.st_ctimespec.tv_nsec == b.st_ctimespec.tv_nsec
    }

    /// Re-tags a ParityError raised while reading the primary so it is never classed as a backup disconnect.
    static func asSourceError(_ error: Error) -> Error {
        if let pe = error as? ParityError, case .io(let what, let code) = pe { return ParityError.sourceIO(what, code) }
        return error
    }

    private static func copySmallFileToStaging(
        item: BackupSyncPlan.CopyItem,
        allowClone: Bool,
        policy: BackupSyncPolicy,
        gate: ExecutionGate?,
        shouldStop: (@Sendable () -> Bool)?,
        limiter: IOBandwidthLimiter? = nil,
        throttledIO: Bool = false
    ) throws -> SmallStageOutcome {
        return try PosixIOHints.withThrottledIOPolicy(throttledIO) {
            try copySmallFileToStagingBody(
                item: item, allowClone: allowClone, policy: policy,
                gate: gate, shouldStop: shouldStop, limiter: limiter
            )
        }
    }

    private static func copySmallFileToStagingBody(
        item: BackupSyncPlan.CopyItem,
        allowClone: Bool,
        policy: BackupSyncPolicy,
        gate: ExecutionGate?,
        shouldStop: (@Sendable () -> Bool)?,
        limiter: IOBandwidthLimiter?
    ) throws -> SmallStageOutcome {
        let tmpURL = item.destinationURL.deletingLastPathComponent()
            .appendingPathComponent(".\(item.destinationURL.lastPathComponent).\(UUID().uuidString.prefix(8)).parity-tmp")

        // Optional Path A: same-volume APFS CoW clone for small files.
        if allowClone {
            var before = stat()
            guard lstat(item.sourceURL.path, &before) == 0 else {
                throw ParityError.sourceIO("Stat \(item.sourceURL.lastPathComponent)", errno)
            }
            guard statMatchesPlan(before, size: item.sourceSize) else { return .changed }
            if PosixIOHints.tryClone(from: item.sourceURL.path, to: tmpURL.path) {
                let hash: UInt64
                do { hash = try XXHash64.hashFile(item.sourceURL, noCache: false) } catch {
                    unlink(tmpURL.path)
                    throw asSourceError(error)
                }
                // The clone and the hash are two separate reads of the source: only trust the pair if the
                // source didn't change across both. Otherwise drop the clone and take the read-once path
                // below, which has its own pre/post mutation check.
                var after = stat()
                if lstat(item.sourceURL.path, &after) == 0, sameFileState(before, after) {
                    return .staged(StagedSmallFile(tmpURL: tmpURL, hash: hash, sourceMtime: mtimeSeconds(before), sourceStamp: stampOf(before), wasCloned: true))
                }
                unlink(tmpURL.path)
            }
        }

        let maxAttempts = 1 + policy.maxTransientRetries
        var attempt = 0
        while attempt < maxAttempts {
            attempt += 1
            do {
                // Small files stay cached (no F_NOCACHE) to avoid synchronous unaligned writes.
                let srcFD = open(item.sourceURL.path, O_RDONLY | O_NOFOLLOW)
                guard srcFD >= 0 else { throw ParityError.sourceIO("Open \(item.sourceURL.lastPathComponent)", errno) }
                defer { close(srcFD) }

                var preStat = stat()
                guard fstat(srcFD, &preStat) == 0 else {
                    throw ParityError.sourceIO("Stat \(item.sourceURL.lastPathComponent)", errno)
                }
                // The file must still be the one that was planned: reading `sourceSize` bytes of a file
                // that has since grown would commit a silently truncated copy.
                guard statMatchesPlan(preStat, size: item.sourceSize) else { return .changed }

                let size = Int(item.sourceSize)
                var data = Data(count: size)
                var got = 0
                if size > 0 {
                    try data.withUnsafeMutableBytes { raw in
                        guard let base = raw.baseAddress else { return }
                        while got < size {
                            let r = pread(srcFD, base + got, size - got, off_t(got))
                            if r < 0 {
                                if errno == EINTR { continue }
                                throw ParityError.sourceIO("Read \(item.sourceURL.lastPathComponent)", errno)
                            }
                            if r == 0 { break }
                            got += r
                        }
                    }
                }

                var postStat = stat()
                guard fstat(srcFD, &postStat) == 0 else {
                    throw ParityError.sourceIO("Stat \(item.sourceURL.lastPathComponent)", errno)
                }
                let mutated = postStat.st_size != preStat.st_size
                    || postStat.st_mtimespec.tv_sec != preStat.st_mtimespec.tv_sec
                    || postStat.st_mtimespec.tv_nsec != preStat.st_mtimespec.tv_nsec
                    || postStat.st_ctimespec.tv_sec != preStat.st_ctimespec.tv_sec
                    || postStat.st_ctimespec.tv_nsec != preStat.st_ctimespec.tv_nsec
                    || got != size
                if mutated {
                    if attempt < maxAttempts { continue }
                    return .changed
                }

                let hash = XXHash64.hash(data)
                let outFD = open(tmpURL.path, O_WRONLY | O_CREAT | O_TRUNC | O_NOFOLLOW, 0o600)
                guard outFD >= 0 else { throw ParityError.io("Create temp file for \(item.sourceURL.lastPathComponent)", errno) }

                do {
                    if size > 0 {
                        try data.withUnsafeBytes { raw in
                            guard let base = raw.baseAddress else { return }
                            var written = 0
                            while written < size {
                                let w = pwrite(outFD, base + written, size - written, off_t(written))
                                if w <= 0 {
                                    if w < 0 && errno == EINTR { continue }
                                    throw ParityError.io("Write \(item.sourceURL.lastPathComponent)", w < 0 ? errno : EIO)
                                }
                                written += w
                            }
                        }
                    }
                } catch {
                    close(outFD)
                    unlink(tmpURL.path)
                    throw error
                }
                close(outFD)
                if let limiter, !limiter.consume(item.sourceSize, gate: gate, shouldStop: shouldStop) {
                    unlink(tmpURL.path)
                    return .interrupted
                }
                return .staged(StagedSmallFile(tmpURL: tmpURL, hash: hash, sourceMtime: mtimeSeconds(preStat), sourceStamp: stampOf(preStat), wasCloned: false))
            } catch {
                unlink(tmpURL.path)
                if BackupIOErrors.isTransient(error) && attempt < maxAttempts {
                    let delay = 0.5 * pow(2.0, Double(attempt - 1)) + Double.random(in: 0...0.2)
                    let keepGoing = gate?.sleepInterruptible(delay) ?? {
                        Thread.sleep(forTimeInterval: delay)
                        return shouldStop?() != true
                    }()
                    if !keepGoing { return .interrupted }
                    continue
                }
                throw error
            }
        }
        return .changed
    }

    // MARK: Path C — Large-File AlignedSlabPool Two-Mode Resumable Staging

    private enum ResumeMode {
        case fresh
        case cleanZeroReread
        case strideRecovered
    }

    private enum StageOutcome {
        case staged(tmpURL: URL, expectedHash: UInt64, copiedBytes: UInt64, resumeMode: ResumeMode, sourceMtime: Double, sourceStamp: FileStamp)
        case interrupted(bytesCopied: UInt64, flushUnconfirmed: Bool)
        case sourceChangedMidCopy
    }

    private static let tailBoundarySize = 65_536

    private static func hashTailBoundary(of url: URL, endingAt endOffset: UInt64) -> String? {
        guard endOffset > 0 else { return nil }
        let len = Int(min(UInt64(tailBoundarySize), endOffset))
        let start = endOffset - UInt64(len)
        guard let reader = try? FileReader(url: url, noCache: true),
              let slice = try? reader.read(at: start, count: len),
              slice.count == len else { return nil }
        return XXHash64.hash(slice).hex16
    }

    private static func streamLargeFileToStaging(
        item: BackupSyncPlan.CopyItem,
        destinationID: String,
        policy: BackupSyncPolicy,
        tuning: IoTuningProfile,
        slabPool: AlignedSlabPool,
        store: IndexStore?,
        gate: ExecutionGate?,
        shouldStop: (@Sendable () -> Bool)?,
        writeSpeed: WriteSpeedRecorder?,
        limiter: IOBandwidthLimiter? = nil,
        throttledIO: Bool = false,
        onChunkBytes: (UInt64) -> Void
    ) throws -> StageOutcome {
        let fm = FileManager.default
        let useResumable = item.sourceSize >= policy.resumableThresholdBytes
        let tmpURL: URL = useResumable
            ? BackupPlanner.partialURL(for: item.destinationURL)
            : item.destinationURL.deletingLastPathComponent()
                .appendingPathComponent(".\(item.destinationURL.lastPathComponent).\(UUID().uuidString.prefix(8)).parity-tmp")

        var hasher = XXHash64()
        var resumeOffset: UInt64 = 0
        var resumeMode: ResumeMode = .fresh
        let strideSize = policy.strideBytes

        // Open source file (`O_NOFOLLOW`) with adaptive F_NOCACHE + F_RDAHEAD.
        func openSource() throws -> Int32 {
            let fd = open(item.sourceURL.path, O_RDONLY | O_NOFOLLOW)
            guard fd >= 0 else { throw ParityError.sourceIO("Open \(item.sourceURL.lastPathComponent)", errno) }
            if tuning.largeFileUncached { _ = fcntl(fd, F_NOCACHE, 1) }
            if tuning.useReadAhead { _ = fcntl(fd, F_RDAHEAD, 1) }
            return fd
        }

        func openStaging(existing: Bool) throws -> Int32 {
            let flags: Int32 = existing ? (O_RDWR | O_NOFOLLOW) : (O_WRONLY | O_CREAT | O_TRUNC | O_NOFOLLOW)
            let fd = open(tmpURL.path, flags, 0o600)
            guard fd >= 0 else { throw ParityError.io("Create temp file for \(item.sourceURL.lastPathComponent)", errno) }
            // Set F_NOCACHE on local large writes so multi-GB backups don't evict Capture One from RAM cache;
            // keep SMB/NFS cached so macOS smbfs coalesces writes cleanly.
            if tuning.largeFileUncached { _ = fcntl(fd, F_NOCACHE, 1) }
            return fd
        }

        // Stat the source through the descriptor we will read, BEFORE negotiating any resume: old bytes
        // on disk may only be resumed onto when the source is still the file they were copied from.
        var srcFD = try openSource()
        defer { if srcFD >= 0 { close(srcFD) } }

        var preStat = stat()
        guard fstat(srcFD, &preStat) == 0 else {
            throw ParityError.sourceIO("Stat \(item.sourceURL.lastPathComponent)", errno)
        }
        let readMtime = mtimeSeconds(preStat)
        let readCtime = ctimeSeconds(preStat)
        let readStamp = stampOf(preStat)
        guard statMatchesPlan(preStat, size: item.sourceSize) else {
            // Size changed since planning: copying `sourceSize` bytes would truncate or fail. Retry next pass.
            if useResumable {
                try? fm.removeItem(at: tmpURL)
                store?.removeBackupPartial(destinationID: destinationID, relativePath: item.relativePath)
            }
            return .sourceChangedMidCopy
        }

        // Two-mode crash-safe resume negotiation:
        // Mode 1 (clean_flush == true): validate final 64 KiB boundary + restore serialized XXHash64 state (zero re-read).
        // Mode 2 (unclean crash / power loss): stream-verify 64 MiB strides from offset 0 and truncate to last valid stride.
        // Every mode requires the saved checkpoint's source size/mtime/ctime to match the current source: stride digests
        // only prove the partial still holds what was written, not that it came from today's version of the file.
        if useResumable, fm.fileExists(atPath: tmpURL.path) {
            let diskSize = (try? fm.attributesOfItem(atPath: tmpURL.path)[.size] as? UInt64) ?? 0
            let saved = store?.backupPartials(destinationID: destinationID)[item.relativePath]
            // Checkpoints record the mtime and ctime read from the source descriptor, so compare against this
            // descriptor's stat to catch quick same-size same-mtime rewrites before resuming.
            let savedMatchesSource = saved.map { rec in
                guard rec.sourceSize == item.sourceSize, abs(rec.sourceMtime - readMtime) <= 0.001 else { return false }
                if let savedCtime = rec.sourceCtime {
                    return FileStamp.same(savedCtime, readCtime)
                }
                return true
            } == true
            let strides = savedMatchesSource
                ? (store?.backupStrides(destinationID: destinationID, relativePath: item.relativePath) ?? [])
                : []

            var resumed = false
            // Mode 1: Clean pause zero-reread resume
            if savedMatchesSource, let saved,
               saved.cleanFlush,
               saved.sourceSize == item.sourceSize,
               abs(saved.sourceMtime - item.sourceMtime) <= 1.0,
               saved.bytesWritten > 0, saved.bytesWritten < item.sourceSize,
               diskSize >= saved.bytesWritten,
               let stateBlob = saved.hashState,
               let restoredHasher = XXHash64(serializedState: stateBlob),
               let expectedTail = saved.tailXXH64,
               let actualTail = hashTailBoundary(of: tmpURL, endingAt: saved.bytesWritten),
               actualTail == expectedTail {
                hasher = restoredHasher
                resumeOffset = saved.bytesWritten
                resumeMode = .cleanZeroReread
                resumed = true
            }

            // Mode 2: Unclean crash / power loss stride-by-stride recovery from offset 0
            if !resumed && !strides.isEmpty && diskSize > 0 {
                if let reader = try? FileReader(url: tmpURL, noCache: true, readAhead: tuning.useReadAhead) {
                    var streamHash = XXHash64()
                    var validOffset: UInt64 = 0
                    let bufChunk = slabPool.slabBytes
                    for s in strides {
                        guard s.strideOffset == validOffset,
                              s.strideLength > 0,
                              s.strideOffset <= diskSize,
                              s.strideLength <= diskSize - s.strideOffset,
                              s.strideOffset <= item.sourceSize,
                              s.strideLength <= item.sourceSize - s.strideOffset else { break }
                        var strideHash = XXHash64()
                        var trialMainHash = streamHash
                        var pos: UInt64 = 0
                        var readOK = true
                        while pos < s.strideLength {
                            let n = Int(min(UInt64(bufChunk), s.strideLength - pos))
                            guard let data = try? reader.read(at: s.strideOffset + pos, count: n), data.count == n else {
                                readOK = false
                                break
                            }
                            strideHash.update(data)
                            trialMainHash.update(data)
                            pos &+= UInt64(n)
                        }
                        guard readOK && strideHash.digest().hex16 == s.xxh64 else { break }
                        streamHash = trialMainHash
                        validOffset = s.strideOffset &+ s.strideLength
                    }
                    if validOffset > 0 {
                        hasher = streamHash
                        resumeOffset = validOffset
                        resumeMode = .strideRecovered
                        resumed = true
                    }
                }
            }

            // Mode 3: Legacy unclean checkpoint without strides (full prefix verification)
            if !resumed, savedMatchesSource, let saved,
               saved.sourceSize == item.sourceSize,
               abs(saved.sourceMtime - item.sourceMtime) <= 1.0,
               saved.bytesWritten > 0, saved.bytesWritten < item.sourceSize,
               diskSize == saved.bytesWritten,
               let reader = try? FileReader(url: tmpURL, noCache: true, readAhead: tuning.useReadAhead) {
                var checkHash = XXHash64()
                var ok = true
                do { try reader.stream(chunkSize: slabPool.slabBytes) { checkHash.update($0) } } catch { ok = false }
                if ok && checkHash.digest().hex16 == saved.prefixXXH64 {
                    hasher = checkHash
                    resumeOffset = saved.bytesWritten
                    resumeMode = .strideRecovered
                    resumed = true
                }
            }

            if !resumed {
                try? fm.removeItem(at: tmpURL)
                store?.removeBackupPartial(destinationID: destinationID, relativePath: item.relativePath)
            }
        }

        if useResumable && resumeOffset == 0 {
            // Fresh resumable transfer: drop strides from any earlier attempt and record which version of
            // the source the new strides will describe, so crash recovery can refuse a changed source.
            store?.removeBackupPartial(destinationID: destinationID, relativePath: item.relativePath)
            store?.recordBackupPartial(destinationID: destinationID, BackupPartialRecord(
                relativePath: item.relativePath,
                sourceSize: item.sourceSize,
                sourceMtime: readMtime,
                sourceCtime: readCtime,
                bytesWritten: 0,
                prefixXXH64: "",
                cleanFlush: false,
                hashState: nil,
                tailXXH64: nil
            ))
        }

        var outFD = try openStaging(existing: resumeOffset > 0)
        if resumeOffset > 0 {
            guard ftruncate(outFD, off_t(resumeOffset)) == 0 else {
                let err = errno
                close(outFD); outFD = -1
                throw ParityError.io("Truncate partial file", err)
            }
        } else if tuning.usePreallocate && item.sourceSize > 0 {
            do {
                try PosixIOHints.preallocate(fd: outFD, byteCount: item.sourceSize)
            } catch {
                close(outFD); outFD = -1
                unlink(tmpURL.path)
                throw error
            }
        }

        let chunkSize = slabPool.slabBytes

        var offset = resumeOffset
        var copiedThisPass: UInt64 = 0
        var interrupted = false
        var pauseFlushed = true
        var pauseFlushUnconfirmed = false

        // Hash and stride state describing exactly the bytes written so far. The reader advances its
        // own copy and hands a snapshot over with each chunk; the writer adopts it once that chunk is on
        // the drive, so a pause, stop or error always records state that matches the partial file.
        var readState = LargeReadState(
            hasher: hasher,
            strideIndex: Int(offset / strideSize),
            strideStart: UInt64(Int(offset / strideSize)) * strideSize,
            strideProgress: offset - UInt64(Int(offset / strideSize)) * strideSize,
            strideHasher: XXHash64(),
            strideAligned: (offset % strideSize) == 0
        )

        var tailWindow = Data()
        tailWindow.reserveCapacity(tailBoundarySize)

        var sourceMutatedDuringPause = false
        do {
            while offset < item.sourceSize {
                // No reader is running here, so the idle release may close both descriptors.
                if let gate {
                    let keepGoing = gate.waitIfPaused(idleReleaseDelay: 5.0) {
                        if outFD >= 0 {
                            let flushResult = try? PosixIOHints.flushDescriptor(outFD, strict: false)
                            pauseFlushed = flushResult == .flushed
                            if flushResult == .unsupported { pauseFlushUnconfirmed = true }
                            close(outFD); outFD = -1
                        }
                        if srcFD >= 0 {
                            close(srcFD); srcFD = -1
                        }
                    }
                    if !keepGoing {
                        interrupted = true
                        break
                    }
                    if srcFD < 0 {
                        srcFD = try openSource()
                        var reopenedStat = stat()
                        if fstat(srcFD, &reopenedStat) != 0 || !sameFileState(preStat, reopenedStat) {
                            sourceMutatedDuringPause = true
                            break
                        }
                    }
                    if outFD < 0 { outFD = try openStaging(existing: true) }
                }
                if shouldStop?() == true {
                    interrupted = true
                    break
                }

                // One burst: a reader thread reads and hashes ahead into the slab ring while this thread
                // writes, so the source read and the hashing overlap the destination write. A pause or stop
                // ends the burst at the next chunk boundary; chunks read ahead are dropped and re-read later.
                let burstChunkSize = (throttledIO && (limiter?.isEnabled ?? true))
                    ? min(chunkSize, 1 << 20)
                    : chunkSize
                let burst = LargeReadBurst(
                    fd: srcFD, from: offset, size: item.sourceSize, chunkSize: burstChunkSize,
                    state: readState, strideSize: useResumable ? strideSize : 0,
                    relativePath: item.relativePath, readAhead: tuning.useReadAhead,
                    pool: slabPool, sourceName: item.sourceURL.lastPathComponent,
                    throttledIO: throttledIO, limiter: limiter
                )
                burst.start()
                var writeError: Error?
                var stopWriting = false
                while let chunk = burst.next() {
                    defer { chunk.slab.release() }
                    // After an error, pause or stop, chunks already read ahead are dropped unwritten; the
                    // next burst re-reads them from `offset`, which still matches the partial file.
                    if writeError != nil || stopWriting { continue }
                    let buf = chunk.slab.pointer
                    let got = chunk.count
                    var written = 0
                    let writeStart = WriteSpeedRecorder.now()
                    while written < got {
                        let w = pwrite(outFD, buf + written, got - written, off_t(offset) + off_t(written))
                        if w <= 0 {
                            if w < 0 && errno == EINTR { continue }
                            writeError = ParityError.io("Write \(item.sourceURL.lastPathComponent)", w < 0 ? errno : EIO)
                            break
                        }
                        written += w
                    }
                    if writeError != nil { burst.requestStop(); continue }
                    writeSpeed?.add(bytes: written, since: writeStart)

                    // Stride checkpoints are recorded only once their bytes are written.
                    for stride in chunk.strides {
                        store?.recordBackupStride(destinationID: destinationID, stride)
                    }
                    if got >= tailBoundarySize {
                        tailWindow = Data(bytes: buf + (got - tailBoundarySize), count: tailBoundarySize)
                    } else {
                        tailWindow.append(Data(bytes: buf, count: got))
                        if tailWindow.count > tailBoundarySize {
                            tailWindow.removeFirst(tailWindow.count - tailBoundarySize)
                        }
                    }
                    readState = chunk.stateAfter
                    hasher = readState.hasher
                    offset &+= UInt64(got)
                    copiedThisPass &+= UInt64(got)
                    onChunkBytes(UInt64(got))

                    if let limiter, !limiter.consume(UInt64(got), gate: gate, shouldStop: shouldStop) {
                        interrupted = true
                        stopWriting = true
                        burst.requestStop()
                        continue
                    }

                    if gate?.state ?? .running != .running || shouldStop?() == true {
                        stopWriting = true
                        burst.requestStop()
                    }
                }
                burst.join()
                if let writeError { throw writeError }
                if let readError = burst.readError { throw readError }
                if burst.reachedEOF { break }
                if burst.poolClosed {
                    interrupted = true
                    break
                }
            }

            if outFD >= 0 {
                // A finished file isn't flushed here: `verifyAndCommit` issues the F_BARRIERFSYNC that orders
                // these writes before the read-back and the rename, on the verifier thread, so this thread can
                // start the next file while the drive drains. (Phase 4 still fsyncs touched directories with
                // F_FULLFSYNC.) A paused file is flushed now, because its checkpoint below claims a clean flush.
                if interrupted {
                    let flushResult = try? PosixIOHints.flushDescriptor(outFD, strict: false)
                    pauseFlushed = flushResult == .flushed
                    if flushResult == .unsupported { pauseFlushUnconfirmed = true }
                }
                close(outFD); outFD = -1
            }
        } catch {
            if outFD >= 0 { close(outFD); outFD = -1 }
            if useResumable && offset > 0 && offset < item.sourceSize {
                store?.recordBackupPartial(destinationID: destinationID, BackupPartialRecord(
                    relativePath: item.relativePath,
                    sourceSize: item.sourceSize,
                    sourceMtime: readMtime,
                    sourceCtime: readCtime,
                    bytesWritten: offset,
                    prefixXXH64: hasher.digest().hex16,
                    cleanFlush: false,
                    hashState: nil,
                    tailXXH64: nil
                ))
            } else {
                unlink(tmpURL.path)
                if useResumable { store?.removeBackupPartial(destinationID: destinationID, relativePath: item.relativePath) }
            }
            throw error
        }

        if sourceMutatedDuringPause {
            unlink(tmpURL.path)
            if useResumable { store?.removeBackupPartial(destinationID: destinationID, relativePath: item.relativePath) }
            return .sourceChangedMidCopy
        }

        if interrupted {
            var pauseStat = stat()
            let stillSame = srcFD < 0 || (fstat(srcFD, &pauseStat) == 0 && sameFileState(preStat, pauseStat))
            if stillSame && useResumable && offset > 0 && offset < item.sourceSize {
                let tailDigest: String?
                if tailWindow.count == Int(min(UInt64(tailBoundarySize), offset)) {
                    tailDigest = XXHash64.hash(tailWindow).hex16
                } else {
                    tailDigest = hashTailBoundary(of: tmpURL, endingAt: offset)
                }
                store?.recordBackupPartial(destinationID: destinationID, BackupPartialRecord(
                    relativePath: item.relativePath,
                    sourceSize: item.sourceSize,
                    sourceMtime: readMtime,
                    sourceCtime: readCtime,
                    bytesWritten: offset,
                    prefixXXH64: hasher.digest().hex16,
                    cleanFlush: pauseFlushed,
                    hashState: hasher.serializeState(),
                    tailXXH64: tailDigest
                ))
            } else {
                unlink(tmpURL.path)
                if useResumable { store?.removeBackupPartial(destinationID: destinationID, relativePath: item.relativePath) }
            }
            return .interrupted(bytesCopied: copiedThisPass, flushUnconfirmed: pauseFlushUnconfirmed)
        }

        // Verify source did not mutate (size, mtime, or ctime) while we were reading it.
        var postStat = stat()
        guard srcFD >= 0 && fstat(srcFD, &postStat) == 0 else {
            unlink(tmpURL.path)
            throw ParityError.sourceIO("Stat \(item.sourceURL.lastPathComponent)", errno)
        }
        let mutated = postStat.st_size != preStat.st_size
            || postStat.st_mtimespec.tv_sec != preStat.st_mtimespec.tv_sec
            || postStat.st_mtimespec.tv_nsec != preStat.st_mtimespec.tv_nsec
            || postStat.st_ctimespec.tv_sec != preStat.st_ctimespec.tv_sec
            || postStat.st_ctimespec.tv_nsec != preStat.st_ctimespec.tv_nsec
            || UInt64(postStat.st_size) != item.sourceSize
            || offset != item.sourceSize
        if mutated {
            unlink(tmpURL.path)
            store?.removeBackupPartial(destinationID: destinationID, relativePath: item.relativePath)
            return .sourceChangedMidCopy
        }

        return .staged(
            tmpURL: tmpURL,
            expectedHash: hasher.digest(),
            copiedBytes: copiedThisPass,
            resumeMode: resumeMode,
            sourceMtime: readMtime,
            sourceStamp: readStamp
        )
    }

    // MARK: Live-safe SQLite Online Backup for `.cosessiondb`

    private struct SQLiteBackupOutcome {
        var completed: Bool
        var datesPreserved: Bool
        var metadataDegraded: Bool
        var flushUnconfirmed = false
        var archivedHistoryDirectory: URL? = nil
    }

    private static func copySQLiteSessionDB(
        from sourceURL: URL,
        to destinationURL: URL,
        profile: BackupVolumeProfile,
        overrideMtime: Double,
        historyDirectory: URL? = nil,
        historyKeep: Int = 0,
        gate: ExecutionGate?,
        shouldStop: (@Sendable () -> Bool)?
    ) throws -> SQLiteBackupOutcome {
        let tmpURL = destinationURL.deletingLastPathComponent()
            .appendingPathComponent(".\(destinationURL.lastPathComponent).\(UUID().uuidString.prefix(8)).parity-tmp")
        defer {
            unlink(tmpURL.path)
            unlink(tmpURL.path + "-wal")
            unlink(tmpURL.path + "-shm")
            unlink(tmpURL.path + "-journal")
        }

        var srcDB: OpaquePointer?
        let srcRC = sqlite3_open_v2(sourceURL.path, &srcDB, SQLITE_OPEN_READONLY, nil)
        guard srcRC == SQLITE_OK, let src = srcDB else {
            if let s = srcDB { sqlite3_close(s) }
            throw ParityError.sourceIO("Open Capture One session database", EIO)
        }
        defer { sqlite3_close(src) }
        sqlite3_busy_timeout(src, 5000)

        var dstDB: OpaquePointer?
        let dstRC = sqlite3_open_v2(tmpURL.path, &dstDB, SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE, nil)
        guard dstRC == SQLITE_OK, let dst = dstDB else {
            if let d = dstDB { sqlite3_close(d) }
            throw ParityError.io("Create backup session database", EIO)
        }
        defer { if let d = dstDB { sqlite3_close(d) } }

        guard let backup = sqlite3_backup_init(dst, "main", src, "main") else {
            let msg = sqlite3_errmsg(dst).map { String(cString: $0) } ?? "SQLite backup init failed"
            throw ParityError.unsupported("Backup session database: \(msg)")
        }

        var finished = false
        var busyRetries = 0
        let maxBusyRetries = 400 // ~10 s cap on persistent SQLITE_BUSY / SQLITE_LOCKED
        while true {
            if let gate, !gate.waitIfPaused() {
                sqlite3_backup_finish(backup)
                return SQLiteBackupOutcome(completed: false, datesPreserved: true, metadataDegraded: false)
            }
            if shouldStop?() == true {
                sqlite3_backup_finish(backup)
                return SQLiteBackupOutcome(completed: false, datesPreserved: true, metadataDegraded: false)
            }
            let rc = sqlite3_backup_step(backup, 256)
            if rc == SQLITE_DONE {
                finished = true
                break
            }
            if rc == SQLITE_OK {
                busyRetries = 0
                continue
            }
            if rc == SQLITE_BUSY || rc == SQLITE_LOCKED {
                busyRetries += 1
                if busyRetries > maxBusyRetries {
                    sqlite3_backup_finish(backup)
                    throw ParityError.unsupported("Session database stayed locked for too long (SQLite code \(rc))")
                }
                usleep(25_000)
                continue
            }
            sqlite3_backup_finish(backup)
            throw ParityError.unsupported("Backup session database failed (SQLite code \(rc))")
        }

        let finishRC = sqlite3_backup_finish(backup)
        guard finished && finishRC == SQLITE_OK else {
            throw ParityError.unsupported("Finalize backup session database failed (SQLite code \(finishRC))")
        }

        // Ensure WAL is not left on the temp DB before closing and applying metadata.
        sqlite3_exec(dst, "PRAGMA journal_mode=DELETE;", nil, nil, nil)

        // Never replace the backup with a database SQLite itself reports as damaged: a corrupted primary
        // session must not overwrite the last good copy. (`backup_step` copies pages without checking them.)
        var problems: [String] = []
        var stmt: OpaquePointer?
        if sqlite3_prepare_v2(dst, "PRAGMA quick_check(5);", -1, &stmt, nil) == SQLITE_OK {
            while sqlite3_step(stmt) == SQLITE_ROW {
                if let t = sqlite3_column_text(stmt, 0) { problems.append(String(cString: t)) }
            }
        } else {
            problems.append(sqlite3_errmsg(dst).map { String(cString: $0) } ?? "quick_check could not run")
        }
        sqlite3_finalize(stmt)
        sqlite3_close(dst)
        dstDB = nil
        guard problems == ["ok"] else {
            throw ParityError.verification("Session database failed SQLite integrity check; previous backup kept (\(problems.prefix(2).joined(separator: "; ")))")
        }

        let deferredMeta = AttributePreserver.applyBeforeCommit(
            from: sourceURL,
            to: tmpURL,
            profile: profile,
            overrideMtime: overrideMtime
        )

        // Flush the staged SQLite database before replacing the live backup copy.
        let flushFD = open(tmpURL.path, O_RDONLY | O_NOFOLLOW)
        var flushUnconfirmed = flushFD < 0
        if flushFD >= 0 {
            defer { close(flushFD) }
            flushUnconfirmed = try PosixIOHints.flushDescriptor(flushFD, strict: false) == .unsupported
        }

        // Keep the version being replaced (with any sidecars) in a bounded history so a bad edit or a
        // corruption quick_check can't see still leaves an earlier database to go back to.
        let fm = FileManager.default
        var archivedDB: URL?
        if fm.fileExists(atPath: destinationURL.path) {
            var existingStat = stat()
            if lstat(destinationURL.path, &existingStat) == 0 && (existingStat.st_flags & UInt32(UF_IMMUTABLE | UF_APPEND)) != 0 {
                _ = chflags(destinationURL.path, existingStat.st_flags & ~UInt32(UF_IMMUTABLE | UF_APPEND))
            }
            if let historyDirectory, historyKeep > 0 {
                try fm.createDirectory(at: historyDirectory, withIntermediateDirectories: true)
                let stem = destinationURL.deletingPathExtension().lastPathComponent
                let ext = destinationURL.pathExtension
                let target = uniqueArchiveURL(base: historyDirectory.appendingPathComponent("\(stem) \(archiveTimestamp(Date())).\(ext)"))
                try fm.moveItem(at: destinationURL, to: target)
                archivedDB = target
                for suffix in ["-wal", "-shm", "-journal"] where fm.fileExists(atPath: destinationURL.path + suffix) {
                    try? fm.moveItem(atPath: destinationURL.path + suffix, toPath: target.path + suffix)
                }
                pruneSessionDatabaseHistory(in: historyDirectory, stem: stem, ext: ext, keep: historyKeep)
            }
        }

        guard rename(tmpURL.path, destinationURL.path) == 0 else {
            let err = errno
            if let archivedDB, fm.fileExists(atPath: archivedDB.path), !fm.fileExists(atPath: destinationURL.path) {
                try? fm.moveItem(at: archivedDB, to: destinationURL)
            }
            throw ParityError.io("Commit session database", err)
        }
        let postCommitDegraded = AttributePreserver.applyAfterCommit(to: destinationURL, deferred: deferredMeta)
        // Remove any stale WAL/SHM sidecars on the backup so Capture One never mixes old WAL pages with the fresh DB.
        unlink(destinationURL.path + "-wal")
        unlink(destinationURL.path + "-shm")
        unlink(destinationURL.path + "-journal")
        return SQLiteBackupOutcome(
            completed: true,
            datesPreserved: deferredMeta.datesPreserved,
            metadataDegraded: deferredMeta.metadataDegraded || postCommitDegraded,
            flushUnconfirmed: flushUnconfirmed,
            archivedHistoryDirectory: archivedDB != nil ? historyDirectory : nil
        )
    }

    /// Keeps the newest `keep` history copies of one database (timestamps sort chronologically by name).
    private static func pruneSessionDatabaseHistory(in dir: URL, stem: String, ext: String, keep: Int) {
        let fm = FileManager.default
        let prefix = stem + " "
        let suffix = "." + ext
        guard let names = try? fm.contentsOfDirectory(atPath: dir.path) else { return }
        // Only this database's own copies: "<stem> yyyy-MM-dd_HHmmss[-n].<ext>" (not "<stem> 2 …").
        // Newest first by (timestamp, collision counter) — plain string order would put "-1" before "".
        let versions: [(name: String, stamp: String, n: Int)] = names.compactMap { name in
            guard name.hasPrefix(prefix), name.hasSuffix(suffix), name.count > prefix.count + suffix.count else { return nil }
            let middle = String(name.dropFirst(prefix.count).dropLast(suffix.count))
            guard middle.range(of: #"^\d{4}-\d{2}-\d{2}_\d{6}(-\d+)?$"#, options: .regularExpression) != nil else { return nil }
            let stamp = String(middle.prefix(17))
            let n = middle.count > 17 ? Int(middle.dropFirst(18)) ?? 0 : 0
            return (name, stamp, n)
        }
        .sorted { ($0.stamp, $0.n) > ($1.stamp, $1.n) }
        for old in versions.dropFirst(keep).map(\.name) {
            let path = dir.appendingPathComponent(old).path
            for p in [path, path + "-wal", path + "-shm", path + "-journal"] { unlink(p) }
        }
    }

    private static func effectiveWalMtime(for dbURL: URL) -> Double {
        if let attrs = try? FileManager.default.attributesOfItem(atPath: dbURL.path + "-wal"),
           let d = attrs[.modificationDate] as? Date {
            return d.timeIntervalSince1970
        }
        return 0
    }

    // MARK: Archive Naming & Empty Directory Cleanup

    static func archiveTimestamp(_ date: Date) -> String {
        let fmt = DateFormatter()
        fmt.locale = Locale(identifier: "en_US_POSIX")
        fmt.dateFormat = "yyyy-MM-dd_HHmmss"
        return fmt.string(from: date)
    }

    static func uniqueArchiveURL(base: URL) -> URL {
        let fm = FileManager.default
        if !fm.fileExists(atPath: base.path) { return base }
        let dir = base.deletingLastPathComponent()
        let stem = base.deletingPathExtension().lastPathComponent
        let ext = base.pathExtension
        var n = 1
        while true {
            let name = ext.isEmpty ? "\(stem)-\(n)" : "\(stem)-\(n).\(ext)"
            let candidate = dir.appendingPathComponent(name)
            if !fm.fileExists(atPath: candidate.path) { return candidate }
            n += 1
        }
    }

    /// Removes empty directories under `backupRoot` that no longer exist in `primaryRoot`
    /// (or are excluded from the backup, such as session `Trash` on a client drive),
    /// never touching `_Parity`, third-party backup folders, or `backupRoot` itself.
    private static func pruneEmptyDirectories(
        under backupRoot: URL,
        primaryRoot: URL,
        includeCaptureOneCaches: Bool = false,
        excludeSessionTrash: Bool = false
    ) {
        let fm = FileManager.default
        let rootParts = backupRoot.pathComponents
        let primaryTopLevelNames = Set(((try? fm.contentsOfDirectory(atPath: primaryRoot.path)) ?? []).map { $0.lowercased() })
        guard let e = fm.enumerator(
            at: backupRoot,
            includingPropertiesForKeys: [.isDirectoryKey, .isSymbolicLinkKey],
            options: []
        ) else { return }

        var dirs: [(url: URL, relPath: String, depth: Int)] = []
        for case let rawURL as URL in e {
            let rv = try? rawURL.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey])
            guard rv?.isDirectory == true, rv?.isSymbolicLink != true else { continue }
            let url = rawURL.standardizedFileURL
            let parts = url.pathComponents
            guard parts.starts(with: rootParts), parts.count > rootParts.count else { continue }
            let relParts = Array(parts.dropFirst(rootParts.count))
            if BackupExclusions.shouldSkipDirectory(relativeComponents: relParts, includeCaptureOneCaches: includeCaptureOneCaches)
                || BackupExclusions.isThirdPartyBackupArtifact(relativeComponents: relParts, primaryTopLevelNames: primaryTopLevelNames) {
                e.skipDescendants()
                continue
            }
            dirs.append((url, relParts.joined(separator: "/"), relParts.count))
        }

        // Deepest first so nested empty trees collapse cleanly. Uses atomic `rmdir(2)` instead of
        // recursive `removeItem` so a file created concurrently in the directory can never be deleted.
        for d in dirs.sorted(by: { $0.depth > $1.depth }) {
            let primaryCounterpart = primaryRoot.appendingPathComponent(d.relPath)
            let excludedOnPrimary = excludeSessionTrash && BackupExclusions.isSessionTrashPath(d.relPath)
            guard excludedOnPrimary || !fm.fileExists(atPath: primaryCounterpart.path) else { continue }
            if excludedOnPrimary, let entries = try? fm.contentsOfDirectory(at: d.url, includingPropertiesForKeys: [.isRegularFileKey], options: []) {
                // Remove Finder metadata junk (`.DS_Store`, `._*`) inside an excluded client-drive
                // `Trash` folder so `rmdir` can finish removing the directory cleanly.
                let onlyMetadata = entries.allSatisfy { url in
                    let isReg = (try? url.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true
                    let name = url.lastPathComponent
                    return isReg && (name == ".DS_Store" || name.hasPrefix("._"))
                }
                if onlyMetadata {
                    for junk in entries { unlink(junk.path) }
                }
            }
            _ = rmdir(d.url.path)
        }
    }
}
