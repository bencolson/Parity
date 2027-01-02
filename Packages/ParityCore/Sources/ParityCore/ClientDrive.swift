import Foundation

/// Whether a backup drive can be nominated as a client drive.
public enum ClientDriveEligibility: Sendable, Equatable {
    /// Eligible, with the qualifying regular Sync backups protecting this session.
    case eligible(regularBackups: [BackupDestination])
    /// Not eligible, with a plain-English explanation for the UI.
    case ineligible(reason: String)

    public var isEligible: Bool {
        if case .eligible = self { return true }
        return false
    }

    public var reason: String? {
        if case .ineligible(let msg) = self { return msg }
        return nil
    }
}

/// Domain rules for nominating, protecting, and verifying client drives (#147).
public enum ClientDrivePolicy {
    /// Returns every regular **Sync** backup for the same session as `destination` that lives on a
    /// different physical drive from both the master session and `destination`.
    /// Verify Only drives and same-disk backups never qualify.
    public static func qualifyingRegularBackups(
        for destination: BackupDestination,
        among destinations: [BackupDestination],
        isSameDrive: (URL, URL) -> Bool = BackupDiscovery.isOnSameDrive
    ) -> [BackupDestination] {
        let primaryURL = URL(fileURLWithPath: destination.primarySessionID, isDirectory: true)
        return destinations.filter { other in
            guard other.id != destination.id,
                  other.primarySessionID == destination.primarySessionID,
                  other.role == .regular,
                  other.syncMode == .sync,
                  !BackupDiscovery.isVolumeRoot(other.backupURL) else {
                return false
            }
            if let aUUID = other.volumeUUID, let bUUID = destination.volumeUUID, aUUID == bUUID {
                return false
            }
            return !isSameDrive(other.backupURL, primaryURL)
                && !isSameDrive(other.backupURL, destination.backupURL)
        }
    }

    /// Checks whether `destination` can be nominated as a client drive given the session's configured backups.
    public static func canNominateAsClient(
        _ destination: BackupDestination,
        among destinations: [BackupDestination],
        isSameDrive: (URL, URL) -> Bool = BackupDiscovery.isOnSameDrive
    ) -> ClientDriveEligibility {
        if BackupDiscovery.isVolumeRoot(destination.backupURL) {
            return .ineligible(reason: "Select a session folder instead of the whole drive before nominating as a Client Drive.")
        }
        let others = destinations.filter {
            $0.id != destination.id && $0.primarySessionID == destination.primarySessionID
        }
        guard !others.isEmpty else {
            return .ineligible(reason: "Add a regular Sync backup on a separate drive first. A client drive keeps no archive.")
        }
        let otherRegulars = others.filter { $0.role == .regular }
        guard !otherRegulars.isEmpty else {
            return .ineligible(reason: "At least one backup for this session must stay a regular backup.")
        }
        let regularSyncs = otherRegulars.filter { $0.syncMode == .sync }
        guard !regularSyncs.isEmpty else {
            return .ineligible(reason: "Switch another regular backup to Sync first. Verify Only drives don't count.")
        }
        let qualifying = qualifyingRegularBackups(for: destination, among: destinations, isSameDrive: isSameDrive)
        guard !qualifying.isEmpty else {
            return .ineligible(reason: "Another regular Sync backup must be on a different physical drive from both the session and this drive.")
        }
        return .eligible(regularBackups: qualifying)
    }

    /// Returns any client drives for the same session that would lose their last qualifying regular Sync
    /// backup if `destination` were removed, switched to Verify Only, or converted to a client drive.
    public static func blockingClientDrives(
        ifRegularBackupLosesRole destination: BackupDestination,
        among destinations: [BackupDestination],
        isSameDrive: (URL, URL) -> Bool = BackupDiscovery.isOnSameDrive
    ) -> [BackupDestination] {
        guard destination.role == .regular else { return [] }
        let remaining = destinations.filter { $0.id != destination.id }
        let clientDrives = remaining.filter {
            $0.primarySessionID == destination.primarySessionID && $0.role == .client
        }
        return clientDrives.filter { client in
            qualifyingRegularBackups(for: client, among: remaining, isSameDrive: isSameDrive).isEmpty
        }
    }

    /// Convenience check for UI guards before removing, switching to Verify Only, or converting a backup drive.
    public static func canModifyRegularBackup(
        _ destination: BackupDestination,
        actionDescription: String,
        among destinations: [BackupDestination],
        isSameDrive: (URL, URL) -> Bool = BackupDiscovery.isOnSameDrive
    ) -> (allowed: Bool, reason: String?) {
        let dependents = blockingClientDrives(
            ifRegularBackupLosesRole: destination,
            among: destinations,
            isSameDrive: isSameDrive
        )
        guard !dependents.isEmpty else { return (true, nil) }
        let names = dependents.map(\.volumeName).joined(separator: ", ")
        let driveWord = dependents.count == 1 ? "client drive" : "client drives"
        return (false, "Can't \(actionDescription) \(destination.volumeName) while \(driveWord) \(names) depends on it as the regular backup. Turn off Client Drive on \(names) or add another regular Sync backup first.")
    }

    /// True when at least one qualifying regular backup has a recorded, checksum-verified copy of the
    /// exact file currently sitting at `clientFileURL` on the client drive.
    /// Does not require the regular backup to be connected — uses its recorded `IndexStore` history.
    public static func regularBackupHasVerifiedCopy(
        ofClientFileAt clientFileURL: URL,
        relativePath: String,
        size: UInt64,
        frameKey: String?,
        clientDestinationID: String,
        regularBackups: [BackupDestination],
        store: IndexStore?
    ) -> Bool {
        guard !regularBackups.isEmpty, let store else { return false }

        // Resolve the exact xxHash64 of the copy currently on the client drive.
        let clientHash: String? = {
            if let liveStamp = FileStamp.of(clientFileURL) {
                // Fast path: reuse the client drive's own verified record if live stamp matches.
                if let fk = frameKey,
                   let rec = store.backupHashes(destinationID: clientDestinationID)[fk],
                   rec.matched, let hex = rec.xxh64,
                   let bc = rec.backupCtime,
                   FileStamp.same(liveStamp.mtime, rec.backupMtime),
                   FileStamp.same(liveStamp.ctime, bc) {
                    return hex
                }
                if let rec = store.backupFileChecks(destinationID: clientDestinationID)[relativePath],
                   rec.matched, let hex = rec.xxh64,
                   let bc = rec.backupCtime,
                   FileStamp.same(liveStamp.mtime, rec.backupMtime),
                   FileStamp.same(liveStamp.ctime, bc) {
                    return hex
                }
            }
            return try? XXHash64.hashFile(clientFileURL, noCache: false).hex16
        }()
        guard let hex = clientHash else { return false }

        for reg in regularBackups {
            if store.hasVerifiedHash(destinationID: reg.id, xxh64: hex) {
                return true
            }
        }
        return false
    }

    /// True when at least one qualifying regular backup has a manifest record for the session DB
    /// at least as new as `clientDBMtime` (SQLite online backups differ in bytes so they aren't hash-compared).
    public static func regularBackupHasSessionDB(
        relativePath: String,
        clientDBMtime: Double,
        tolerance: TimeInterval,
        regularBackups: [BackupDestination],
        store: IndexStore?
    ) -> Bool {
        guard !regularBackups.isEmpty, let store else { return false }
        for reg in regularBackups {
            if let rec = store.backupManifest(destinationID: reg.id)[relativePath],
               rec.mtime + tolerance >= clientDBMtime {
                return true
            }
        }
        return false
    }
}

/// Result of a final wrap handover check for a client drive.
public struct ClientDriveHandoverStatus: Sendable, Hashable {
    public var destinationID: String
    public var volumeName: String
    /// Plain-English list of every unmet condition; empty means ready to hand over.
    public var blockers: [String]
    public var checkedAt: Date
    /// Session + drive fingerprint captured at check time; any later change invalidates this result.
    public var fingerprint: String

    public var isReady: Bool { blockers.isEmpty }

    public init(
        destinationID: String,
        volumeName: String,
        blockers: [String],
        checkedAt: Date = Date(),
        fingerprint: String
    ) {
        self.destinationID = destinationID
        self.volumeName = volumeName
        self.blockers = blockers
        self.checkedAt = checkedAt
        self.fingerprint = fingerprint
    }
}

/// Evaluates whether a client drive is completely clean, checksum-verified, and ready to hand over at wrap.
public enum ClientDriveHandoverEvaluator {
    /// Computes a lightweight fingerprint of the master session and client drive so any later session
    /// edit, new capture, or drive state change clears a previous handover confirmation.
    public static func fingerprint(
        primary: ProjectSnapshot,
        sessionID: String,
        clientStatus: BackupStatus?
    ) -> String {
        var h = XXHash64()
        let sessionFiles = primary.files
            .filter { $0.session.id == sessionID }
            .sorted { $0.url.path < $1.url.path }
        for f in sessionFiles {
            let line = "\(f.url.path)|\(f.size)|\(f.modified.timeIntervalSince1970)|\(f.bucket.rawValue)|\(f.health?.rawValue ?? "")\n"
            h.update(Data(line.utf8))
        }
        // Include non-CR3 regular files on disk under the session so editing an export/sidecar/cache
        // also invalidates a prior handover confirmation.
        let primaryRoot = URL(fileURLWithPath: sessionID, isDirectory: true)
        let otherFiles = BackupVerifier.otherSessionFiles(
            in: primaryRoot, now: Date(), settleWindow: 0,
            includeCaptureOneCaches: true, excludeSessionTrash: false
        ).sorted { $0.0 < $1.0 }
        for (rel, _, stamp) in otherFiles {
            let line = "O|\(rel)|\(stamp.size)|\(stamp.mtime)|\(stamp.ctime)\n"
            h.update(Data(line.utf8))
        }
        // Include `.cosessiondb` (and its WAL mtime) so Capture One edits invalidate a cached pass.
        for (rel, size, effectiveMtime) in sessionDatabases(in: primaryRoot) {
            let line = "DB|\(rel)|\(size)|\(effectiveMtime)\n"
            h.update(Data(line.utf8))
        }
        if let s = clientStatus {
            let sLine = "S|\(s.isConnected)|\(s.matchedCount)|\(s.missingCount)|\(s.damagedCount)|\(s.fileMissingCount)|\(s.fileOutOfDateCount)|\(s.checksumCheckedCount)|\(s.checksumPendingCount)|\(s.checksumMismatchCount)|\(s.hashReadErrorCount)|\(s.hasArchive)|\(s.hasSessionTrash)|\(s.hasTempFiles)|\(s.backupOnlyCount)\n"
            h.update(Data(sLine.utf8))
        }
        return h.digest().hex16
    }

    /// Evaluates every wrap handover condition for `destination`:
    /// 1. Connected and matches the current session (nothing missing, out of date, held, or waiting to copy).
    /// 2. Every file on the client drive has passed its checksum, including Capture One previews and caches.
    /// 3. No `_Parity` folder, session `Trash` folder, or unfinished temporary file on the drive.
    /// 4. At least one qualifying regular Sync backup is up to date with the current session.
    public static func evaluate(
        primary: ProjectSnapshot,
        primarySession: SessionRef,
        destination: BackupDestination,
        allDestinations: [BackupDestination],
        clientStatus: BackupStatus,
        regularStatuses: [String: BackupStatus] = [:],
        basePolicy: BackupSyncPolicy = BackupSyncPolicy(),
        store: IndexStore?,
        openCaptureOneSessionURL: URL? = nil,
        isSameDrive: @escaping (URL, URL) -> Bool = BackupDiscovery.isOnSameDrive,
        now: Date = Date()
    ) -> ClientDriveHandoverStatus {
        var blockers: [String] = []
        let fm = FileManager.default
        let fp = fingerprint(primary: primary, sessionID: destination.primarySessionID, clientStatus: clientStatus)

        // 1. Drive connected & matches current session.
        if !clientStatus.isConnected {
            let detail = (clientStatus.unavailableReason ?? .driveNotConnected).shortLabel
            blockers.append("Client drive is not connected (\(detail)).")
        } else {
            if clientStatus.isChecking {
                blockers.append("Client drive check is still in progress.")
            }
            if clientStatus.isWholeDrive {
                blockers.append("Client drive is pointed at the whole volume instead of a session folder.")
            }
            if clientStatus.driveFailing {
                blockers.append("Client drive reported repeated I/O errors and may be failing.")
            }
            if clientStatus.missingCount > 0 {
                blockers.append("\(clientStatus.missingCount.formatted()) camera \(clientStatus.missingCount == 1 ? "frame is" : "frames are") missing from the client drive.")
            }
            if clientStatus.damagedCount > 0 {
                blockers.append("\(clientStatus.damagedCount.formatted()) damaged \(clientStatus.damagedCount == 1 ? "copy" : "copies") on the client drive.")
            }
            if clientStatus.fileMissingCount > 0 {
                blockers.append("\(clientStatus.fileMissingCount.formatted()) other \(clientStatus.fileMissingCount == 1 ? "file is" : "files are") missing from the client drive.")
            }
            if clientStatus.fileOutOfDateCount > 0 {
                blockers.append("\(clientStatus.fileOutOfDateCount.formatted()) other \(clientStatus.fileOutOfDateCount == 1 ? "file is" : "files are") out of date on the client drive.")
            }
            if clientStatus.backupOnlyCount > 0 {
                blockers.append("\(clientStatus.backupOnlyCount.formatted()) backup-only \(clientStatus.backupOnlyCount == 1 ? "capture" : "captures") on the client drive need review.")
            }

            // Plan against the live session with settleWindow = 0 so even recently modified files
            // waiting to copy are caught before handover.
            var wrapPolicy = basePolicy.effectivePolicy(for: destination)
            wrapPolicy.settleWindow = 0
            let plan = BackupPlanner.plan(
                primarySession: primarySession,
                destination: destination,
                store: store,
                policy: wrapPolicy,
                openCaptureOneSessionURL: openCaptureOneSessionURL,
                regularBackups: allDestinations,
                isSameDrive: isSameDrive,
                now: now
            )
            if let issue = plan.preflightIssue {
                blockers.append(issue.message)
            } else {
                if !plan.copies.isEmpty {
                    blockers.append("\(plan.copies.count.formatted()) \(plan.copies.count == 1 ? "file is" : "files are") waiting to copy to the client drive.")
                }
                if !plan.moves.isEmpty {
                    blockers.append("\(plan.moves.count.formatted()) \(plan.moves.count == 1 ? "file needs" : "files need") to be moved or renamed on the client drive.")
                }
                if !plan.archives.isEmpty {
                    blockers.append("\(plan.archives.count.formatted()) extra \(plan.archives.count == 1 ? "file needs" : "files need") to be removed from the client drive.")
                }
                if plan.requiresConfirmation {
                    blockers.append("Client drive has changes held for review.")
                }
                if !plan.deferredForRegularBackup.isEmpty {
                    let waiting = plan.waitingOnRegularBackups.isEmpty ? "the regular backup" : plan.waitingOnRegularBackups.joined(separator: ", ")
                    blockers.append("\(plan.deferredForRegularBackup.count.formatted()) \(plan.deferredForRegularBackup.count == 1 ? "change is" : "changes are") waiting for \(waiting) to catch up.")
                }
                if !plan.spaceSkippedCopies.isEmpty {
                    blockers.append("\(plan.spaceSkippedCopies.count.formatted()) \(plan.spaceSkippedCopies.count == 1 ? "file didn't" : "files didn't") fit on the client drive.")
                }
                if !plan.incompatiblePaths.isEmpty {
                    blockers.append("\(plan.incompatiblePaths.count.formatted()) \(plan.incompatiblePaths.count == 1 ? "file has" : "files have") a name or size incompatible with the client drive.")
                }
                let blockingSkips = plan.skipped.filter {
                    $0.reason == .settling || $0.reason == .proxyStub || $0.reason == .damagedCR3 || $0.reason == .offlinePlaceholder
                }
                if !blockingSkips.isEmpty {
                    blockers.append("\(blockingSkips.count.formatted()) session \(blockingSkips.count == 1 ? "file was" : "files were") skipped (incomplete, damaged, settling, or offline).")
                }
            }

            // 2. Every file on the client drive has passed its checksum, including previews and caches.
            if clientStatus.checksumMismatchCount > 0 {
                blockers.append("\(clientStatus.checksumMismatchCount.formatted()) checksum \(clientStatus.checksumMismatchCount == 1 ? "mismatch" : "mismatches") on the client drive.")
            }
            if clientStatus.hashReadErrorCount > 0 {
                blockers.append("\(clientStatus.hashReadErrorCount.formatted()) \(clientStatus.hashReadErrorCount == 1 ? "file" : "files") couldn't be read during checksum verification.")
            }
            if clientStatus.checksumPendingCount > 0 || clientStatus.hashInterrupted {
                let pending = clientStatus.checksumPendingCount
                if pending > 0 {
                    blockers.append("\(pending.formatted()) \(pending == 1 ? "file hasn't" : "files haven't") passed checksum verification yet (including previews and caches).")
                } else {
                    blockers.append("Checksum verification on the client drive was interrupted before finishing.")
                }
            } else if clientStatus.primaryCR3Count > 0 && clientStatus.hashCheckedCount < clientStatus.primaryCR3Count {
                let remaining = clientStatus.primaryCR3Count - clientStatus.hashCheckedCount
                blockers.append("\(remaining.formatted()) camera \(remaining == 1 ? "frame hasn't" : "frames haven't") been checksum-verified on the client drive.")
            }

            // 3. No `_Parity` folder, session `Trash`, or unfinished temporary file on the drive.
            let archivePath = destination.backupURL.appendingPathComponent(BackupExclusions.archiveFolderName, isDirectory: true).path
            if clientStatus.hasArchive || fm.fileExists(atPath: archivePath) {
                blockers.append("A _Parity archive folder is still on the client drive.")
            }
            let trashPath = destination.backupURL.appendingPathComponent("Trash", isDirectory: true).path
            if clientStatus.hasSessionTrash || fm.fileExists(atPath: trashPath) {
                blockers.append("A session Trash folder is still on the client drive.")
            }
            if clientStatus.hasTempFiles || BackupVerifier.containsTempFiles(under: destination.backupURL) {
                blockers.append("Unfinished temporary files are still on the client drive.")
            }
        }

        // 4. At least one qualifying regular Sync backup is up to date with the current session.
        let qualifyingRegulars = ClientDrivePolicy.qualifyingRegularBackups(
            for: destination,
            among: allDestinations,
            isSameDrive: isSameDrive
        )
        if qualifyingRegulars.isEmpty {
            blockers.append("No qualifying regular Sync backup is configured on a separate drive.")
        } else {
            let upToDateRegular = qualifyingRegulars.first { reg in
                isRegularBackupUpToDate(
                    regular: reg,
                    primary: primary,
                    primaryRoot: primarySession.url,
                    liveStatus: regularStatuses[reg.id],
                    includeCaptureOneCaches: basePolicy.includeCaptureOneCaches,
                    store: store,
                    now: now
                )
            }
            if upToDateRegular == nil {
                let names = qualifyingRegulars.map(\.volumeName).joined(separator: ", ")
                blockers.append("Regular backup \(names) is not up to date with the current session — sync and verify it so the archive stays behind.")
            }
        }

        return ClientDriveHandoverStatus(
            destinationID: destination.id,
            volumeName: destination.volumeName,
            blockers: blockers,
            checkedAt: now,
            fingerprint: fp
        )
    }

    /// True when `regular` has recorded, current checksum-verified copies of every current file in
    /// the master session (including CR3s in Capture, Selects, and Trash, plus other non-DB session files).
    /// Works whether `regular` is currently connected or disconnected.
    public static func isRegularBackupUpToDate(
        regular: BackupDestination,
        primary: ProjectSnapshot,
        primaryRoot: URL,
        liveStatus: BackupStatus?,
        includeCaptureOneCaches: Bool,
        store: IndexStore?,
        now: Date
    ) -> Bool {
        guard let store else { return false }
        if let live = liveStatus, live.isConnected {
            if !live.isComplete || live.checksumPendingCount > 0 || live.hashInterrupted {
                return false
            }
        }

        let storedHashes = store.backupHashes(destinationID: regular.id)
        for f in primary.files where f.session.id == regular.primarySessionID && f.health == .intact {
            guard let k = f.key?.description, let ps = FileStamp.of(f.url) else { return false }
            if let rec = storedHashes[k], rec.matched,
               let pc = rec.primaryCtime,
               FileStamp.same(rec.primaryMtime, ps.mtime),
               FileStamp.same(pc, ps.ctime) {
                continue
            }
            // Moving a CR3 into Trash bumps its ctime on APFS, and `BackupVerifier.check` excludes
            // trashed CR3s from regular verification. Accept a trashed CR3 if `regular` already
            // recorded a verified copy of its exact content hash.
            if f.bucket == .trash,
               let hash = (try? XXHash64.hashFile(f.url, noCache: false))?.hex16,
               store.hasVerifiedHash(destinationID: regular.id, xxh64: hash) {
                continue
            }
            return false
        }

        let storedFiles = store.backupFileChecks(destinationID: regular.id)
        let otherFiles = BackupVerifier.otherSessionFiles(
            in: primaryRoot, now: now, settleWindow: 0,
            includeCaptureOneCaches: includeCaptureOneCaches,
            excludeSessionTrash: false
        )
        for (rel, _, ps) in otherFiles {
            guard let rec = storedFiles[rel], rec.matched,
                  let pc = rec.primaryCtime,
                  FileStamp.same(rec.primaryMtime, ps.mtime),
                  FileStamp.same(pc, ps.ctime) else {
                return false
            }
        }

        let regularManifest = store.backupManifest(destinationID: regular.id)
        let tolerance: TimeInterval = 2.0
        for (rel, _, effectiveMtime) in sessionDatabases(in: primaryRoot) {
            guard let rec = regularManifest[rel], rec.mtime + tolerance >= effectiveMtime else {
                return false
            }
        }
        return true
    }

    /// Enumerates `.cosessiondb` files in `primaryRoot` along with their WAL-adjusted mtime.
    private static func sessionDatabases(in primaryRoot: URL) -> [(relativePath: String, size: UInt64, effectiveMtime: Double)] {
        let fm = FileManager.default
        let root = primaryRoot.standardizedFileURL
        let rootParts = root.pathComponents
        guard let e = fm.enumerator(
            at: root,
            includingPropertiesForKeys: [.isRegularFileKey, .isDirectoryKey, .isSymbolicLinkKey, .fileSizeKey, .contentModificationDateKey],
            options: []
        ) else { return [] }
        var out: [(String, UInt64, Double)] = []
        for case let raw as URL in e {
            let rv = try? raw.resourceValues(forKeys: [.isRegularFileKey, .isDirectoryKey, .isSymbolicLinkKey, .fileSizeKey, .contentModificationDateKey])
            let url = raw.standardizedFileURL
            let parts = url.pathComponents
            guard parts.starts(with: rootParts), parts.count > rootParts.count else { continue }
            let relParts = Array(parts.dropFirst(rootParts.count))
            if rv?.isSymbolicLink == true {
                if rv?.isDirectory == true { e.skipDescendants() }
                continue
            }
            if rv?.isDirectory == true {
                if BackupExclusions.shouldSkipDirectory(relativeComponents: relParts, includeCaptureOneCaches: false) {
                    e.skipDescendants()
                }
                continue
            }
            guard rv?.isRegularFile == true, url.pathExtension.lowercased() == "cosessiondb" else { continue }
            let size = UInt64(max(0, rv?.fileSize ?? 0))
            var mtime = rv?.contentModificationDate?.timeIntervalSince1970 ?? 0
            if let walAttrs = try? fm.attributesOfItem(atPath: url.path + "-wal"),
               let walDate = walAttrs[.modificationDate] as? Date {
                mtime = max(mtime, walDate.timeIntervalSince1970)
            }
            out.append((relParts.joined(separator: "/"), size, mtime))
        }
        return out.sorted { $0.0 < $1.0 }
    }
}
