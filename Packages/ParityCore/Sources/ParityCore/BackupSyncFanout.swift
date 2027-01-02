import Foundation
import os

extension BackupSyncer {
    // MARK: Single-Source-Read Multi-Drive Fan-Out

    /// Executes 2+ backup plans simultaneously, reading large files shared across destinations from
    /// the primary drive **strictly once** into page-aligned slabs and writing concurrently to each
    /// target lane with independent per-lane fault isolation. Remaining per-destination moves, small
    /// files, unshared copies, SQLite DBs, and archives execute concurrently per destination.
    public static func executeFanout(
        plans: [BackupSyncPlan],
        store: IndexStore?,
        audit: AuditLog?,
        allowBulkRemovalFor: Set<String> = [],
        allowBackupOnlyArchiveFor: Set<String> = [],
        allowSubstantialChangesFor: Set<String> = [],
        approvalsByDestination: [String: BackupSyncApproval] = [:],
        gate: ExecutionGate? = nil,
        shouldStop: (@Sendable () -> Bool)? = nil,
        bandwidthLimiter: IOBandwidthLimiter? = nil,
        throttleProgress: Bool = false,
        progress: (@Sendable (BackupSyncProgress) -> Void)? = nil
    ) -> [BackupSyncResult] {
        guard plans.count > 1 else {
            return plans.map { p in
                execute(
                    plan: p, store: store, audit: audit,
                    allowBulkRemoval: allowBulkRemovalFor.contains(p.destination.id),
                    allowBackupOnlyArchive: allowBackupOnlyArchiveFor.contains(p.destination.id),
                    allowSubstantialChanges: allowSubstantialChangesFor.contains(p.destination.id),
                    approval: approvalsByDestination[p.destination.id],
                    gate: gate, shouldStop: shouldStop,
                    bandwidthLimiter: bandwidthLimiter,
                    throttleProgress: throttleProgress, progress: progress
                )
            }
        }

        // Partition runnable vs blocked plans. Held plans with brand-new files still run in
        // additive-only mode so new captures stream across all drives in one source read while
        // held overwrites, moves, archives, and deletions wait for review.
        struct HeldFlags {
            var backupOnly: Bool
            var bulkRemoval: Bool
        }
        var resultsByID: [String: BackupSyncResult] = [:]
        var heldAdditiveByID: [String: HeldFlags] = [:]
        var runnable: [BackupSyncPlan] = []
        for p in plans {
            let approval = approvalsByDestination[p.destination.id]
            if let issue = p.preflightIssue {
                var r = BackupSyncResult(destination: p.destination)
                r.preflightIssue = issue
                resultsByID[p.destination.id] = r
                continue
            }
            var isHeld = false
            var backupOnly = false
            var bulkRemoval = false
            if let approval {
                if !approval.approves(p) {
                    isHeld = true
                    backupOnly = p.requiresBackupOnlyConfirmation && !approval.approvesBackupOnly(p)
                    bulkRemoval = p.requiresBulkRemovalConfirmation && !approval.approvesArchives(p)
                }
            } else {
                if p.requiresBackupOnlyConfirmation && !allowBackupOnlyArchiveFor.contains(p.destination.id) {
                    isHeld = true
                    backupOnly = true
                }
                if p.requiresBulkRemovalConfirmation && !allowBulkRemovalFor.contains(p.destination.id) {
                    isHeld = true
                    bulkRemoval = true
                }
                if p.requiresSubstantialChangeConfirmation && !allowSubstantialChangesFor.contains(p.destination.id) {
                    isHeld = true
                }
            }
            func nonRunResult(for p: BackupSyncPlan) -> BackupSyncResult {
                var r = BackupSyncResult(destination: p.destination)
                if !p.spaceSkippedCopies.isEmpty {
                    r.spaceSkippedCount = p.spaceSkippedCopies.count
                    r.spaceSkippedBytes = p.spaceSkippedCopies.reduce(UInt64(0)) { $0 &+ $1.bytesRemaining }
                }
                if !p.incompatiblePaths.isEmpty {
                    r.incompatibleSkippedCount = p.incompatiblePaths.count
                    r.incompatibleSkippedReasons = p.incompatiblePaths
                }
                if !p.deferredForRegularBackup.isEmpty {
                    r.deferredForRegularBackupCount = p.deferredForRegularBackup.count
                    r.waitingOnRegularBackups = p.waitingOnRegularBackups
                }
                return r
            }
            if isHeld {
                if let additive = p.additiveOnlyPlan() {
                    runnable.append(additive)
                    heldAdditiveByID[p.destination.id] = HeldFlags(backupOnly: backupOnly, bulkRemoval: bulkRemoval)
                } else {
                    var r = nonRunResult(for: p)
                    r.confirmationBlocked = true
                    r.backupOnlyBlocked = backupOnly
                    r.bulkRemovalBlocked = bulkRemoval
                    resultsByID[p.destination.id] = r
                }
            } else if p.hasWork {
                runnable.append(p)
            } else {
                resultsByID[p.destination.id] = nonRunResult(for: p)
            }
        }
        guard runnable.count > 1 else {
            for p in runnable {
                var r = execute(
                    plan: p, store: store, audit: audit,
                    allowBulkRemoval: allowBulkRemovalFor.contains(p.destination.id),
                    allowBackupOnlyArchive: allowBackupOnlyArchiveFor.contains(p.destination.id),
                    allowSubstantialChanges: allowSubstantialChangesFor.contains(p.destination.id),
                    approval: p.additiveOnly ? nil : approvalsByDestination[p.destination.id],
                    gate: gate, shouldStop: shouldStop,
                    bandwidthLimiter: bandwidthLimiter,
                    throttleProgress: throttleProgress, progress: progress
                )
                if let held = heldAdditiveByID[p.destination.id] {
                    r.confirmationBlocked = true
                    r.backupOnlyBlocked = held.backupOnly
                    r.bulkRemovalBlocked = held.bulkRemoval
                }
                resultsByID[p.destination.id] = r
            }
            return plans.compactMap { resultsByID[$0.destination.id] }
        }

        let throttledIO = runnable.contains { $0.policy.backgroundThrottled }
        let sharedLimiter: IOBandwidthLimiter? = bandwidthLimiter ?? (
            throttledIO
                ? IOBandwidthLimiter(bytesPerSecond: IOBandwidthLimiter.recommendedBytesPerSecond(for: runnable[0].sourceProfile, policy: runnable[0].policy))
                : nil
        )

        // Compare same-size overwrites before choosing shared files (see `resolveIdenticalOverwrites`).
        var datesCorrectedByID: [String: Int] = [:]
        for idx in runnable.indices {
            let resolved = resolveIdenticalOverwrites(
                runnable[idx], store: store, audit: logAudit(audit, for: runnable[idx]),
                shouldStop: { (gate.map { !$0.waitIfPaused() } ?? false) || shouldStop?() == true }, progress: progress)
            runnable[idx] = resolved.plan
            datesCorrectedByID[runnable[idx].destination.id] = resolved.corrected
        }

        let datesCorrectedSnapshot = datesCorrectedByID

        // Identify shared large non-SQLite files across 2+ destinations sharing the same primary root
        // (and with no active partial checkpoint so all lanes stream cleanly from offset 0).
        struct FanoutTally {
            var copied: Int = 0
            var repaired: Int = 0
            var bytes: UInt64 = 0
            var shared: Int = 0
            var errors: [String] = []
            var disconnected: Bool = false
            var driveFailing: Bool = false
            var consecutiveIOErrors: Int = 0
            var interrupted: Bool = false
            var datesNotPreserved: Bool = false
            var metadataDegraded: Bool = false
            var durabilityUnconfirmed: Bool = false
            var touchedParentDirs: Set<URL> = []
            var touchedRelativeDirs: Set<String> = []
            var archiveFolderUsed: URL? = nil
        }
        final class FanoutStateBox: @unchecked Sendable {
            let lock = NSLock()
            var handledByFanout: [String: Set<String>] = [:]
            var tallies: [String: FanoutTally] = [:]
            var deadLanes = Set<String>()
        }

        let fm = FileManager.default
        let primaryGroups = Dictionary(grouping: runnable) { $0.primaryRoot.path }
        let fanoutBox = FanoutStateBox()
        // One recorder per drive for the whole run: shared files first, then the drive's own.
        let fanoutSpeeds = Dictionary(runnable.map { ($0.destination.id, writeSpeedRecorder(for: $0, store: store)) }, uniquingKeysWith: { a, _ in a })
            .compactMapValues { $0 }

        for (_, groupPlans) in primaryGroups where groupPlans.count > 1 {
            // Map relativePath -> [(plan, copyItem)]
            var byRelPath: [String: [(plan: BackupSyncPlan, item: BackupSyncPlan.CopyItem)]] = [:]
            for p in groupPlans {
                let tuning = p.tuning
                for c in p.copies where !c.isSQLiteSessionDB
                    && c.sourceSize >= tuning.smallFileThresholdBytes
                    && c.bytesRemaining == c.sourceSize
                    && !Self.pathOverlapsMoves(c.relativePath, moves: p.moves) {
                    byRelPath[c.relativePath, default: []].append((p, c))
                }
            }

            let sharedEntries = byRelPath
                .filter { $0.value.count >= 2 }
                .sorted { a, b in
                    guard let ia = a.value.first?.item, let ib = b.value.first?.item else { return a.key < b.key }
                    return BackupSyncPlan.CopyItem.isHigherPriority(ia, ib)
                }

            guard !sharedEntries.isEmpty else { continue }

            let slabBytes = groupPlans.map { $0.tuning.slabBytes }.min() ?? (4 << 20)
            let maxSharedSize = sharedEntries.compactMap { $0.value.first?.item.sourceSize }.max() ?? 0
            let rawSlab = maxSharedSize >= (32 << 20) ? slabBytes : min(slabBytes, 4 << 20)
            let activeSlab = throttledIO ? min(rawSlab, 1 << 20) : rawSlab
            let slabPool = AlignedSlabPool(slabBytes: activeSlab, slabCount: throttledIO ? 2 : 4)
            defer { slabPool.close() }

            let runStamp = archiveTimestamp(Date())

            // Per-destination live telemetry during the shared fan-out stage so multi-drive UI
            // immediately shows every active volume's progress, speed, and ETA.
            var fanoutEstimators: [String: ThroughputEstimator] = [:]
            if let progress {
                for p in groupPlans {
                    let speed = fanoutSpeeds[p.destination.id]
                    let est = ThroughputEstimator(
                        destinationID: p.destination.id,
                        volumeName: p.destination.volumeName,
                        filesTotal: p.moves.count + p.copies.count + p.archives.count,
                        bytesTotal: p.totalBytesToCopy,
                        slowDrive: { speed?.slowDrive },
                        onSnapshot: progress
                    )
                    if throttleProgress { est.start() }
                    fanoutEstimators[p.destination.id] = est
                }
            }
            defer {
                for est in fanoutEstimators.values { est.stop(emitFinal: false) }
            }
            let estimatorsSnapshot = fanoutEstimators

            // Verify and commit file N on a background thread while file N+1 streams to the drives, as
            // the single-drive path does. Spinning disks keep it in step to avoid seeking between the two.
            let pipelineCommits = groupPlans.allSatisfy {
                $0.tuning.pipelineVerification
            }
            let commitThread = SerialJobThread(name: "com.paritycapture.parity.fanout-verify", maxQueued: 2)
            // Declared after the estimators' defer so it runs first: commits still report into them.
            defer { commitThread.waitAll() }

            for (relPath, targets) in sharedEntries {
                if let gate, !gate.waitIfPaused() {
                    fanoutBox.lock.lock()
                    for t in targets { fanoutBox.tallies[t.plan.destination.id, default: FanoutTally()].interrupted = true }
                    fanoutBox.lock.unlock()
                    break
                }
                if shouldStop?() == true {
                    fanoutBox.lock.lock()
                    for t in targets { fanoutBox.tallies[t.plan.destination.id, default: FanoutTally()].interrupted = true }
                    fanoutBox.lock.unlock()
                    break
                }

                fanoutBox.lock.lock()
                let liveTargets = targets.filter { !fanoutBox.deadLanes.contains($0.plan.destination.id) }
                fanoutBox.lock.unlock()
                guard liveTargets.count >= 2 else { continue }
                // One read feeds every lane, so every lane's plan must agree on the file it expects. If the
                // source changed between plan builds, leave it to the per-destination passes.
                guard Set(liveTargets.map(\.item.sourceSize)).count == 1 else { continue }
                let srcURL = liveTargets[0].item.sourceURL
                let srcSize = liveTargets[0].item.sourceSize
                let srcMtime = liveTargets[0].item.sourceMtime

                // Open source ONCE for all N lanes.
                let srcFD = open(srcURL.path, O_RDONLY | O_NOFOLLOW)
                guard srcFD >= 0 else { continue }
                defer { close(srcFD) }
                if liveTargets[0].plan.sourceProfile.isLocal {
                    _ = fcntl(srcFD, F_NOCACHE, 1)
                    _ = fcntl(srcFD, F_RDAHEAD, 1)
                }
                var preStat = stat()
                guard fstat(srcFD, &preStat) == 0 else { continue }
                // Grown or shrunk since planning: leave it to the per-destination pass, which reports it as
                // changed instead of committing a copy truncated to the planned size.
                guard statMatchesPlan(preStat, size: srcSize) else { continue }
                let readMtime = mtimeSeconds(preStat)
                let readStamp = stampOf(preStat)

                for t in liveTargets {
                    if let est = estimatorsSnapshot[t.plan.destination.id] {
                        est.setPhase("Copying files", file: relPath)
                        if !throttleProgress { est.tick() }
                    }
                }

                // Open staging FD per lane.
                final class LaneState: @unchecked Sendable {
                    let plan: BackupSyncPlan
                    let item: BackupSyncPlan.CopyItem
                    let tuning: IoTuningProfile
                    let tmpURL: URL
                    var fd: Int32 = -1
                    var failedError: Error?
                    var disconnected = false

                    init(plan: BackupSyncPlan, item: BackupSyncPlan.CopyItem, tuning: IoTuningProfile, tmpURL: URL) {
                        self.plan = plan; self.item = item; self.tuning = tuning; self.tmpURL = tmpURL
                    }
                }

                var lanes: [LaneState] = []
                for t in liveTargets {
                    let tuning = t.plan.tuning
                    let tmpURL = t.item.destinationURL.deletingLastPathComponent()
                        .appendingPathComponent(".\(t.item.destinationURL.lastPathComponent).\(UUID().uuidString.prefix(8)).parity-tmp")
                    let lane = LaneState(plan: t.plan, item: t.item, tuning: tuning, tmpURL: tmpURL)
                    do {
                        try ensureInsideRoot(t.item.destinationURL, root: t.plan.backupRoot)
                        try fm.createDirectory(at: t.item.destinationURL.deletingLastPathComponent(), withIntermediateDirectories: true)
                        let fd = open(tmpURL.path, O_WRONLY | O_CREAT | O_TRUNC | O_NOFOLLOW, 0o600)
                        guard fd >= 0 else { throw ParityError.io("Create staging file", errno) }
                        lane.fd = fd
                        if tuning.largeFileUncached { _ = fcntl(fd, F_NOCACHE, 1) }
                        if tuning.usePreallocate && srcSize > 0 { try PosixIOHints.preallocate(fd: fd, byteCount: srcSize) }
                        lanes.append(lane)
                    } catch {
                        if lane.fd >= 0 { close(lane.fd); lane.fd = -1 }
                        unlink(tmpURL.path)
                        lane.failedError = error
                        if BackupIOErrors.isDestinationDisconnected(
                            error,
                            backupRoot: t.plan.backupRoot,
                            expectedDeviceID: t.plan.volumeProfile.deviceID,
                            expectedVolumeUUID: t.plan.destination.volumeUUID ?? t.plan.volumeProfile.volumeUUID
                        ) {
                            lane.disconnected = true
                            fanoutBox.lock.lock(); fanoutBox.deadLanes.insert(t.plan.destination.id); fanoutBox.lock.unlock()
                        }
                        lanes.append(lane)
                    }
                }

                // Single-source-read fan-out loop: a reader thread reads and hashes each slab ONCE, up to the
                // pool's depth ahead, while this thread writes each slab to every healthy lane concurrently.
                var offset: UInt64 = 0
                var interrupted = false
                var readState = LargeReadState(
                    hasher: XXHash64(), strideIndex: 0, strideStart: 0, strideProgress: 0,
                    strideHasher: XXHash64(), strideAligned: true
                )
                let burst = LargeReadBurst(
                    fd: srcFD, from: 0, size: srcSize, chunkSize: slabPool.slabBytes, state: readState,
                    strideSize: 0, relativePath: relPath,
                    readAhead: liveTargets[0].plan.sourceProfile.isLocal,
                    pool: slabPool, sourceName: relPath,
                    throttledIO: throttledIO, limiter: sharedLimiter
                )
                burst.start()
                var stopWriting = false
                while let chunk = burst.next() {
                    defer { chunk.slab.release() }
                    // After a stop, chunks already read are released unwritten; the burst ends shortly.
                    if stopWriting { continue }
                    if let gate, !gate.waitIfPaused() { interrupted = true }
                    else if shouldStop?() == true { interrupted = true }
                    let healthy = lanes.filter { $0.fd >= 0 && $0.failedError == nil }
                    if interrupted || healthy.isEmpty {
                        stopWriting = true
                        burst.requestStop()
                        continue
                    }

                    let slab = chunk.slab
                    let count = chunk.count
                    let fileOffset = off_t(offset)
                    // concurrentPerform includes the calling thread, preventing cooperative-pool starvation.
                    DispatchQueue.concurrentPerform(iterations: healthy.count) { idx in
                        let lane = healthy[idx]
                        var written = 0
                        let writeStart = WriteSpeedRecorder.now()
                        while written < count {
                            let w = pwrite(lane.fd, slab.pointer + written, count - written, fileOffset + off_t(written))
                            if w <= 0 {
                                if w < 0 && errno == EINTR { continue }
                                let err = ParityError.io("Write \(lane.item.relativePath)", w < 0 ? errno : EIO)
                                lane.failedError = err
                                if BackupIOErrors.isDestinationDisconnected(
                                    err,
                                    backupRoot: lane.plan.backupRoot,
                                    expectedDeviceID: lane.plan.volumeProfile.deviceID,
                                    expectedVolumeUUID: lane.plan.destination.volumeUUID ?? lane.plan.volumeProfile.volumeUUID
                                ) {
                                    lane.disconnected = true
                                }
                                break
                            }
                            written += w
                        }
                        fanoutSpeeds[lane.plan.destination.id]?.add(bytes: written, since: writeStart)
                        if written > 0, let est = estimatorsSnapshot[lane.plan.destination.id] {
                            est.addBytes(UInt64(written))
                            if !throttleProgress { est.tick() }
                        }
                    }
                    readState = chunk.stateAfter
                    offset &+= UInt64(count)
                    if let sharedLimiter, !sharedLimiter.consume(UInt64(count), gate: gate, shouldStop: shouldStop) {
                        interrupted = true
                        stopWriting = true
                        burst.requestStop()
                    }
                }
                burst.join()
                let readFailed = burst.readError != nil
                if burst.poolClosed { interrupted = true }

                // Close lane staging descriptors, check source mutation, verify & commit per lane. The commit
                // flushes each staging file itself, so there is no flush here.
                var postStat = stat()
                let sourceMutated = readFailed
                    || fstat(srcFD, &postStat) != 0
                    || postStat.st_size != preStat.st_size
                    || postStat.st_mtimespec.tv_sec != preStat.st_mtimespec.tv_sec
                    || postStat.st_mtimespec.tv_nsec != preStat.st_mtimespec.tv_nsec
                    || postStat.st_ctimespec.tv_sec != preStat.st_ctimespec.tv_sec
                    || postStat.st_ctimespec.tv_nsec != preStat.st_ctimespec.tv_nsec
                    || offset != srcSize

                // A source that changed or failed to read mid-copy is recorded on no lane here: it stays out
                // of `handledByFanout`, so each destination's own pass below retries it and reports it.
                let expectedHash = readState.hasher.digest()
                var commitLanes: [LaneState] = []

                for lane in lanes {
                    if lane.fd >= 0 { close(lane.fd); lane.fd = -1 }
                    if interrupted || sourceMutated || lane.failedError != nil {
                        unlink(lane.tmpURL.path)
                        fanoutBox.lock.lock()
                        let id = lane.plan.destination.id
                        if lane.disconnected {
                            fanoutBox.deadLanes.insert(id)
                            fanoutBox.tallies[id, default: FanoutTally()].disconnected = true
                        } else if interrupted {
                            fanoutBox.tallies[id, default: FanoutTally()].interrupted = true
                        } else if let err = lane.failedError {
                            // Leave transient I/O errors out of `handledByFanout` so the per-destination
                            // `run()` pass retries them with exponential backoff and resumable staging.
                            if !BackupIOErrors.isTransient(err) {
                                var t = fanoutBox.tallies[id, default: FanoutTally()]
                                t.errors.append(
                                    failure(lane.item, err, plan: lane.plan, audit: logAudit(audit, for: lane.plan)))
                                fanoutBox.handledByFanout[id, default: []].insert(relPath)
                                if BackupIOErrors.isIOError(err) {
                                    t.consecutiveIOErrors += 1
                                    if t.consecutiveIOErrors >= ConsecutiveIOErrorTracker.defaultLimit && !t.driveFailing {
                                        t.driveFailing = true
                                        fanoutBox.deadLanes.insert(id)
                                        let msg = "\(lane.plan.destination.volumeName) had \(ConsecutiveIOErrorTracker.defaultLimit) I/O errors in a row — the drive may be failing; backup stopped early."
                                        t.errors.append(msg)
                                        logAudit(audit, for: lane.plan)?.append(.init(action: "backup-warning", destination: lane.plan.backupRoot.path, note: msg))
                                    }
                                }
                                fanoutBox.tallies[id] = t
                            }
                        }
                        fanoutBox.lock.unlock()
                        continue
                    }
                    commitLanes.append(lane)
                }

                let lanesToCommit = commitLanes
                if !lanesToCommit.isEmpty {
                    let commitAll = {
                        DispatchQueue.concurrentPerform(iterations: lanesToCommit.count) { laneIdx in
                            let lane = lanesToCommit[laneIdx]
                            let runArchiveRoot = lane.plan.backupRoot
                                .appendingPathComponent(BackupExclusions.archiveFolderName, isDirectory: true)
                                .appendingPathComponent(runStamp, isDirectory: true)
                            let job = PipelinedVerifier.PendingCommit(
                                item: lane.item,
                                tmpURL: lane.tmpURL,
                                expectedHash: expectedHash,
                                copiedBytes: srcSize,
                                resumeModeWasZeroReread: false,
                                resumeModeWasStride: false,
                                sourceMtime: readMtime,
                                sourceStamp: readStamp,
                                refuseOverwrite: lane.plan.additiveOnly,
                                bandwidthLimiter: sharedLimiter,
                                throttledIO: throttledIO,
                                gate: gate,
                                shouldStop: shouldStop,
                                archiveExisting: { existingURL in
                                    guard lane.plan.policy.archiveReplacedFiles else { return nil }
                                    let target = uniqueArchiveURL(base: runArchiveRoot.appendingPathComponent(relPath))
                                    try FileManager.default.createDirectory(at: target.deletingLastPathComponent(), withIntermediateDirectories: true)
                                    try FileManager.default.moveItem(at: existingURL, to: target)
                                    let archiveSynced = AttributePreserver.fsyncDirectory(target.deletingLastPathComponent())
                                    fanoutBox.lock.lock()
                                    if !archiveSynced {
                                        fanoutBox.tallies[lane.plan.destination.id, default: FanoutTally()].durabilityUnconfirmed = true
                                    }
                                    fanoutBox.tallies[lane.plan.destination.id, default: FanoutTally()].archiveFolderUsed = runArchiveRoot
                                    fanoutBox.lock.unlock()
                                    logAudit(audit, for: lane.plan)?.append(.init(
                                        action: "backup-archive", source: existingURL.path, destination: target.path))
                                    return target
                                }
                            )
                            let outcome = PipelinedVerifier.verifyAndCommit(
                                job, profile: lane.plan.volumeProfile, tuning: lane.tuning,
                                destinationID: lane.plan.destination.id, store: store
                            )
                            // Fan-out files are large, so flushing each one's directory is cheap next
                            // to the copy, and it lands before the copy is recorded as verified below.
                            var dirSynced = true
                            if case .success = outcome {
                                dirSynced = AttributePreserver.fsyncDirectory(lane.item.destinationURL.deletingLastPathComponent())
                            }
                            fanoutBox.lock.lock()
                            let id = lane.plan.destination.id
                            switch outcome {
                            case .success(let committed):
                                var t = fanoutBox.tallies[id, default: FanoutTally()]
                                t.consecutiveIOErrors = 0
                                t.copied += 1
                                if lane.item.isRepair { t.repaired += 1 }
                                t.bytes &+= srcSize
                                t.shared += 1
                                if !committed.datesPreserved { t.datesNotPreserved = true }
                                if committed.metadataDegraded { t.metadataDegraded = true }
                                if committed.flushUnconfirmed || !dirSynced { t.durabilityUnconfirmed = true }
                                t.touchedParentDirs.insert(lane.item.destinationURL.deletingLastPathComponent().standardizedFileURL)
                                var relDir = (relPath as NSString).deletingLastPathComponent
                                while !relDir.isEmpty && relDir != "." && relDir != "/" {
                                    t.touchedRelativeDirs.insert(relDir)
                                    let parent = (relDir as NSString).deletingLastPathComponent
                                    if parent == relDir { break }
                                    relDir = parent
                                }
                                fanoutBox.tallies[id] = t
                                fanoutBox.handledByFanout[id, default: []].insert(relPath)
                                fanoutBox.lock.unlock()
                                if let est = estimatorsSnapshot[id] {
                                    est.addFiles(1)
                                    if !throttleProgress { est.tick() }
                                }

                                store?.recordBackupManifest(destinationID: id, [BackupManifestRecord(
                                    relativePath: relPath, size: srcSize, mtime: srcMtime,
                                    xxh64: expectedHash.hex16, primaryInode: lane.item.sourceInode, frameKey: lane.item.frameKey
                                )])
                                if !lane.tuning.skipsVerification, let record = verifiedCopyRecord(for: lane.item, expectedSourceStamp: readStamp, xxh64: expectedHash.hex16) {
                                    if lane.item.isCR3, let fk = lane.item.frameKey {
                                        store?.recordBackupHashes(destinationID: id, [fk: record])
                                    } else {
                                        store?.recordBackupFileChecks(destinationID: id, [lane.item.relativePath: record])
                                    }
                                }
                                logAudit(audit, for: lane.plan)?.append(.init(
                                    action: lane.item.isRepair ? "backup-repair" : "backup-fanout-copy", source: srcURL.path,
                                    destination: lane.item.destinationURL.path, frameKey: lane.item.frameKey,
                                    xxh64: expectedHash.hex16,
                                    note: lane.item.isRepair ? "previous copy failed its checksum" : "read once for all drives",
                                    bytes: srcSize
                                ))
                            case .failure(let err):
                                var t = fanoutBox.tallies[id, default: FanoutTally()]
                                if err is XXHash64.HashCancelled {
                                    t.interrupted = true
                                } else if BackupIOErrors.isDestinationDisconnected(
                                    err,
                                    backupRoot: lane.plan.backupRoot,
                                    expectedDeviceID: lane.plan.volumeProfile.deviceID,
                                    expectedVolumeUUID: lane.plan.destination.volumeUUID ?? lane.plan.volumeProfile.volumeUUID
                                ) {
                                    t.disconnected = true
                                    fanoutBox.deadLanes.insert(id)
                                } else if !BackupIOErrors.isTransient(err) {
                                    t.errors.append(failure(lane.item, err, plan: lane.plan, audit: logAudit(audit, for: lane.plan)))
                                    fanoutBox.handledByFanout[id, default: []].insert(relPath)
                                    if BackupIOErrors.isIOError(err) {
                                        t.consecutiveIOErrors += 1
                                        if t.consecutiveIOErrors >= ConsecutiveIOErrorTracker.defaultLimit && !t.driveFailing {
                                            t.driveFailing = true
                                            fanoutBox.deadLanes.insert(id)
                                            let msg = "\(lane.plan.destination.volumeName) had \(ConsecutiveIOErrorTracker.defaultLimit) I/O errors in a row — the drive may be failing; backup stopped early."
                                            t.errors.append(msg)
                                            logAudit(audit, for: lane.plan)?.append(.init(action: "backup-warning", destination: lane.plan.backupRoot.path, note: msg))
                                        }
                                    }
                                }
                                fanoutBox.tallies[id] = t
                                fanoutBox.lock.unlock()
                            }
                        }
                    }
                    if pipelineCommits && !(throttledIO && (sharedLimiter?.isEnabled ?? true)) {
                        commitThread.submit(commitAll)
                    } else {
                        commitAll()
                    }
                }
            }
        }

        // Execute remaining per-destination work concurrently across runnable destinations.
        final class RemainderBox: @unchecked Sendable {
            let lock = NSLock()
            var map: [String: BackupSyncResult] = [:]
        }
        let remainderBox = RemainderBox()
        fanoutBox.lock.lock()
        let handledSnapshot = fanoutBox.handledByFanout
        let talliesSnapshot = fanoutBox.tallies
        fanoutBox.lock.unlock()

        let runnableSnapshot = runnable
        DispatchQueue.concurrentPerform(iterations: runnableSnapshot.count) { idx in
            var p = runnableSnapshot[idx]
            let id = p.destination.id
            let tally = talliesSnapshot[id]
            let donePaths = handledSnapshot[id] ?? []

            var res: BackupSyncResult
            if tally?.disconnected == true || tally?.interrupted == true || tally?.driveFailing == true {
                res = BackupSyncResult(destination: p.destination)
            } else {
                if !donePaths.isEmpty {
                    p.copies.removeAll { donePaths.contains($0.relativePath) }
                    p.totalBytesToCopy = p.copies.reduce(UInt64(0)) { $0 &+ $1.bytesRemaining }
                }
                res = p.hasWork
                    ? run(
                        plan: p, store: store, audit: audit,
                        allowBulkRemoval: allowBulkRemovalFor.contains(id),
                        allowBackupOnlyArchive: allowBackupOnlyArchiveFor.contains(id),
                        allowSubstantialChanges: allowSubstantialChangesFor.contains(id),
                        approval: p.additiveOnly ? nil : approvalsByDestination[id],
                        gate: gate, shouldStop: shouldStop, writeSpeed: fanoutSpeeds[id],
                        priorCopyFailures: !(tally?.errors.isEmpty ?? true),
                        bandwidthLimiter: sharedLimiter,
                        throttleProgress: throttleProgress, progress: progress
                    )
                    : {
                        var emptyRes = BackupSyncResult(destination: p.destination)
                        if !p.spaceSkippedCopies.isEmpty {
                            emptyRes.spaceSkippedCount = p.spaceSkippedCopies.count
                            emptyRes.spaceSkippedBytes = p.spaceSkippedCopies.reduce(UInt64(0)) { $0 &+ $1.bytesRemaining }
                        }
                        if !p.incompatiblePaths.isEmpty {
                            emptyRes.incompatibleSkippedCount = p.incompatiblePaths.count
                            emptyRes.incompatibleSkippedReasons = p.incompatiblePaths
                        }
                        if !p.deferredForRegularBackup.isEmpty {
                            emptyRes.deferredForRegularBackupCount = p.deferredForRegularBackup.count
                            emptyRes.waitingOnRegularBackups = p.waitingOnRegularBackups
                        }
                        return emptyRes
                    }()
            }
            if res.deferredForRegularBackupCount == 0 && !p.deferredForRegularBackup.isEmpty {
                res.deferredForRegularBackupCount = p.deferredForRegularBackup.count
                res.waitingOnRegularBackups = p.waitingOnRegularBackups
            }
            res.datesCorrectedCount += datesCorrectedSnapshot[id] ?? 0
            res.writeSpeed = finish(fanoutSpeeds[id], store: store)
            if let tally {
                let alreadyLoggedDurability = res.durabilityUnconfirmed
                res.repairedCount += tally.repaired
                res.copiedCount += tally.copied
                res.bytesCopied &+= tally.bytes
                res.fanoutSharedCount += tally.shared
                if tally.disconnected { res.disconnected = true }
                if tally.driveFailing { res.driveFailing = true }
                if tally.interrupted { res.interrupted = true }
                if tally.datesNotPreserved { res.datesNotPreserved = true }
                if tally.metadataDegraded { res.metadataDegraded = true }
                if tally.durabilityUnconfirmed { res.durabilityUnconfirmed = true }
                if res.archiveFolderURL == nil { res.archiveFolderURL = tally.archiveFolderUsed }
                res.errors.insert(contentsOf: tally.errors, at: 0)
                // Fan-out directories still need F_FULLFSYNC and post-order metadata finalization so
                // renames are durable even when fan-out handled all files and `run()` did not run.
                if !res.interrupted && !res.disconnected && !tally.touchedParentDirs.isEmpty {
                    for dirURL in tally.touchedParentDirs where FileManager.default.fileExists(atPath: dirURL.path) {
                        if !AttributePreserver.fsyncDirectory(dirURL) { res.durabilityUnconfirmed = true }
                    }
                    AttributePreserver.finalizeDirectoriesPostOrder(
                        touchedRelativeDirectories: tally.touchedRelativeDirs,
                        primaryRoot: p.primaryRoot,
                        backupRoot: p.backupRoot,
                        profile: p.volumeProfile
                    )
                }
                if !alreadyLoggedDurability && res.durabilityUnconfirmed {
                    logAudit(audit, for: p)?.append(.init(action: "backup-warning", destination: p.backupRoot.path,
                                                          note: "Destination filesystem didn't confirm writes were flushed to disk"))
                }
            }
            remainderBox.lock.lock()
            remainderBox.map[id] = res
            remainderBox.lock.unlock()
        }

        for (id, var r) in remainderBox.map {
            if let held = heldAdditiveByID[id] {
                r.confirmationBlocked = true
                r.backupOnlyBlocked = held.backupOnly
                r.bulkRemovalBlocked = held.bulkRemoval
            }
            if let originalPlan = runnable.first(where: { $0.destination.id == id }) {
                if r.spaceSkippedCount == 0 && !originalPlan.spaceSkippedCopies.isEmpty {
                    r.spaceSkippedCount = originalPlan.spaceSkippedCopies.count
                    r.spaceSkippedBytes = originalPlan.spaceSkippedCopies.reduce(UInt64(0)) { $0 &+ $1.bytesRemaining }
                }
                if r.incompatibleSkippedCount == 0 && !originalPlan.incompatiblePaths.isEmpty {
                    r.incompatibleSkippedCount = originalPlan.incompatiblePaths.count
                    r.incompatibleSkippedReasons = originalPlan.incompatiblePaths
                }
            }
            resultsByID[id] = r
        }
        return plans.compactMap { resultsByID[$0.destination.id] }
    }

    /// True if `relativePath` equals, is an ancestor of, or is a descendant of any move source or target.
    /// Copies overlapping a planned move must wait for Phase 1 moves inside `run()` (e.g., file↔dir swaps).
    static func pathOverlapsMoves(_ relativePath: String, moves: [BackupSyncPlan.MoveItem]) -> Bool {
        guard !moves.isEmpty else { return false }
        let path = relativePath.lowercased()
        let pathPrefix = path + "/"
        for move in moves {
            for endpoint in [move.fromRelativePath, move.toRelativePath] {
                let candidate = endpoint.lowercased()
                if path == candidate || path.hasPrefix(candidate + "/") || candidate.hasPrefix(pathPrefix) {
                    return true
                }
            }
        }
        return false
    }
}
