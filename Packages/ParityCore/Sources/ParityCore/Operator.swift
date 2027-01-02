import Foundation

public struct OperationRecord: Sendable, Hashable {
    public var action: ResolutionAction
    public var source: URL
    public var destination: URL?
    public var xxh64: UInt64?

    public init(action: ResolutionAction, source: URL, destination: URL? = nil, xxh64: UInt64? = nil) {
        self.action = action; self.source = source; self.destination = destination; self.xxh64 = xxh64
    }
}

/// Outcome of copying backup-only camera captures back into the master session.
public struct BackupRecoveryResult: Sendable, Hashable {
    public var recovered: [URL] = []
    public var alreadyPresent: [URL] = []
    public var sidecarsCopied: Int = 0
    public var errors: [String] = []

    public init(
        recovered: [URL] = [],
        alreadyPresent: [URL] = [],
        sidecarsCopied: Int = 0,
        errors: [String] = []
    ) {
        self.recovered = recovered
        self.alreadyPresent = alreadyPresent
        self.sidecarsCopied = sidecarsCopied
        self.errors = errors
    }
}

/// Every write Parity makes goes through here. Rules:
/// - Never overwrite a file that isn't a crxp stub.
/// - Copy to a hidden temp file in the destination folder, fsync, verify xxHash64, then atomic rename.
/// - Re-verify the final file against the source hash.
/// - Never write to a card. The only card mutation is the opt-in delete of hash-verified shots.
public final class Operator: Sendable {
    public let store: IndexStore
    public let audit: AuditLog
    private let isSameDrive: @Sendable (URL, URL) -> Bool

    public init(store: IndexStore, audit: AuditLog) {
        self.store = store
        self.audit = audit
        self.isSameDrive = BackupDiscovery.isOnSameDrive
    }

    init(store: IndexStore, audit: AuditLog, isSameDrive: @escaping @Sendable (URL, URL) -> Bool) {
        self.store = store
        self.audit = audit
        self.isSameDrive = isSameDrive
    }

    // MARK: Repair crxp stub in place

    public func repair(_ item: CardItem, cardID: String) throws -> OperationRecord {
        guard item.verdict == .repair, let stub = item.match, let key = item.file.key else {
            throw ParityError.preflight("Not a repair target")
        }
        let src = try CR3Inspector.inspect(url: item.file.url, noCache: true)
        guard src.header == .cr3, src.health == .intact else { throw ParityError.preflight("Card file \(item.file.cameraName) is not an intact CR3") }
        guard src.key == key else { throw ParityError.preflight("Card file changed since scan") }
        let dst = try CR3Inspector.inspect(url: stub.url, noCache: true)
        guard dst.header == .crxpStub else {
            throw ParityError.preflight("\(stub.url.lastPathComponent) is no longer incomplete and was left unchanged")
        }
        guard dst.key == key else { throw ParityError.preflight("\(stub.url.lastPathComponent) metadata does not match the card file") }

        let attrs = try? FileManager.default.attributesOfItem(atPath: stub.url.path)
        let tmp = tempURL(beside: stub.url)
        defer { unlink(tmp.path) }

        let hash = try copyVerified(from: item.file.url, to: tmp, expectedKey: key)
        if let perms = attrs?[.posixPermissions] { try? FileManager.default.setAttributes([.posixPermissions: perms], ofItemAtPath: tmp.path) }
        // Re-verify right before replacing: Capture One may have finished the transfer while we read the card.
        let beforeReplace = try CR3Inspector.inspect(url: stub.url, noCache: true)
        guard beforeReplace.header == .crxpStub, beforeReplace.key == key else {
            throw ParityError.preflight("\(stub.url.lastPathComponent) changed during repair and was left unchanged")
        }
        guard rename(tmp.path, stub.url.path) == 0 else { throw ParityError.io("Replace \(stub.url.lastPathComponent)", errno) }
        // Keep the stub's creation date so Capture One's sort order and Parity's clock calibration hold.
        if let created = attrs?[.creationDate] { try? FileManager.default.setAttributes([.creationDate: created], ofItemAtPath: stub.url.path) }

        let final = try CR3Inspector.inspect(url: stub.url, noCache: true)
        guard final.header == .cr3, final.health == .intact else { throw ParityError.verification("\(stub.url.lastPathComponent) is not intact after replace") }
        guard try XXHash64.hashFile(stub.url) == hash else { throw ParityError.verification("\(stub.url.lastPathComponent) hash mismatch after replace") }

        log("repair", cardID: cardID, src: item.file.url, dst: stub.url, key: key, hash: hash)
        store.setResolution(Resolution(frameKey: key.description, action: .repaired, detail: stub.url.path, at: Date()))
        return OperationRecord(action: .repaired, source: item.file.url, destination: stub.url, xxh64: hash)
    }

    // MARK: Recover missing shot into <Session>/Capture/Recovered

    public func recover(_ item: CardItem, cardID: String, into folder: URL? = nil) throws -> OperationRecord {
        guard item.verdict == .missing, let key = item.file.key else { throw ParityError.preflight("Not a missing frame") }
        guard let dir = folder ?? item.plan?.destination else { throw ParityError.preflight("No destination session") }
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)

        let src = try CR3Inspector.inspect(url: item.file.url, noCache: true)
        guard src.health == .intact, src.key == key else { throw ParityError.preflight("Card file \(item.file.cameraName) is not an intact CR3") }

        // Keep the camera filename; never take Capture One's next sequence number.
        let base = item.file.url.deletingPathExtension().lastPathComponent
        let ext = item.file.url.pathExtension
        var dst = dir.appendingPathComponent(item.file.url.lastPathComponent)
        var n = 1
        while FileManager.default.fileExists(atPath: dst.path) {
            if let existing = try? CR3Inspector.inspect(url: dst), existing.key == key, existing.health == .intact {
                let h = try XXHash64.hashFile(dst)
                if h == (try XXHash64.hashFile(item.file.url)) {
                    store.setResolution(Resolution(frameKey: key.description, action: .recovered, detail: dst.path, at: Date()))
                    return OperationRecord(action: .recovered, source: item.file.url, destination: dst, xxh64: h)
                }
            }
            dst = dir.appendingPathComponent("\(base)-\(n).\(ext)")
            n += 1
        }

        let tmp = tempURL(beside: dst)
        defer { unlink(tmp.path) }
        let hash = try copyVerified(from: item.file.url, to: tmp, expectedKey: key)
        if let created = item.file.created { try? FileManager.default.setAttributes([.creationDate: created], ofItemAtPath: tmp.path) }
        try Self.moveExclusive(from: tmp, to: dst, label: "Move into \(dir.lastPathComponent)")
        guard try XXHash64.hashFile(dst) == hash else { throw ParityError.verification("\(dst.lastPathComponent) hash mismatch after copy") }

        log("recover", cardID: cardID, src: item.file.url, dst: dst, key: key, hash: hash)
        store.setResolution(Resolution(frameKey: key.description, action: .recovered, detail: dst.path, at: Date()))
        return OperationRecord(action: .recovered, source: item.file.url, destination: dst, xxh64: hash)
    }

    // MARK: Recover backup-only captures back into the master session

    /// Copies intact CR3 captures found only on a backup drive back into the matching relative folder
    /// inside `primaryRoot`, along with any Capture One sidecars (`.cos` / `.comask`).
    /// Never overwrites existing master files and never modifies or removes the backup copy.
    public func recoverBackupOnlyCaptures(
        _ items: [BackupOnlyCapture],
        into primaryRoot: URL
    ) -> BackupRecoveryResult {
        var result = BackupRecoveryResult()
        let fm = FileManager.default
        let resolvedRoot = primaryRoot.standardizedFileURL.resolvingSymlinksInPath()

        for item in items {
            do {
                let src = try CR3Inspector.inspect(url: item.url, noCache: true)
                guard src.health == .intact, let key = src.key, key.description == item.frameKey else {
                    throw ParityError.preflight("Backup file \(item.cameraName) is not an intact matching CR3")
                }

                // Preserve relative folder under primaryRoot (e.g. Capture/Look 1/), rejecting traversal.
                let safeParts = item.relativePath
                    .split(separator: "/")
                    .map(String.init)
                    .filter { !$0.isEmpty && $0 != "." && $0 != ".." }
                let folderParts = safeParts.count > 1 ? Array(safeParts.dropLast()) : ["Capture"]
                let targetDir = folderParts.reduce(resolvedRoot) { $0.appendingPathComponent($1, isDirectory: true) }
                try fm.createDirectory(at: targetDir, withIntermediateDirectories: true)

                let filename = item.url.lastPathComponent
                let base = item.url.deletingPathExtension().lastPathComponent
                let ext = item.url.pathExtension
                var dst = targetDir.appendingPathComponent(filename)
                var n = 1
                var matchedExisting = false
                while fm.fileExists(atPath: dst.path) {
                    if let existing = try? CR3Inspector.inspect(url: dst, noCache: true),
                       existing.health == .intact, existing.key == key,
                       let dstHash = try? XXHash64.hashFile(dst),
                       let srcHash = try? XXHash64.hashFile(item.url),
                       dstHash == srcHash {
                        matchedExisting = true
                        break
                    }
                    dst = targetDir.appendingPathComponent("\(base)-\(n).\(ext)")
                    n += 1
                }

                if matchedExisting {
                    result.alreadyPresent.append(dst)
                    result.sidecarsCopied += copySidecarsIfMissing(forSourceCR3: item.url, recoveredCR3: dst)
                    continue
                }

                let tmp = tempURL(beside: dst)
                defer { unlink(tmp.path) }
                let hash = try copyVerified(from: item.url, to: tmp, expectedKey: key)
                let srcAttrs = try? fm.attributesOfItem(atPath: item.url.path)
                var attrsToSet: [FileAttributeKey: Any] = [:]
                if let created = srcAttrs?[.creationDate] { attrsToSet[.creationDate] = created }
                if let modified = srcAttrs?[.modificationDate] { attrsToSet[.modificationDate] = modified }
                if !attrsToSet.isEmpty { try? fm.setAttributes(attrsToSet, ofItemAtPath: tmp.path) }

                try Self.moveExclusive(from: tmp, to: dst, label: "Move into \(targetDir.lastPathComponent)")
                guard try XXHash64.hashFile(dst) == hash else {
                    throw ParityError.verification("\(dst.lastPathComponent) hash mismatch after copy")
                }

                log("recover-from-backup", cardID: "backup", src: item.url, dst: dst, key: key, hash: hash)
                result.recovered.append(dst)
                result.sidecarsCopied += copySidecarsIfMissing(forSourceCR3: item.url, recoveredCR3: dst)
            } catch {
                result.errors.append("\(item.cameraName): \(error.localizedDescription)")
            }
        }
        return result
    }

    /// Copies matching Capture One sidecars (`.cos` / `.comask`) from `<srcDir>/CaptureOne/Settings*/`
    /// into `<dstDir>/CaptureOne/Settings*/` without overwriting existing files.
    private func copySidecarsIfMissing(forSourceCR3 srcCR3: URL, recoveredCR3 dstCR3: URL) -> Int {
        let fm = FileManager.default
        let srcC1 = srcCR3.deletingLastPathComponent().appendingPathComponent("CaptureOne", isDirectory: true)
        guard let subdirs = try? fm.contentsOfDirectory(
            at: srcC1,
            includingPropertiesForKeys: [.isDirectoryKey],
            options: [.skipsHiddenFiles]
        ) else { return 0 }

        let srcName = srcCR3.lastPathComponent
        let dstName = dstCR3.lastPathComponent
        let sidecarExts = ["cos", "comask"]
        var copied = 0

        for settingsDir in subdirs where settingsDir.lastPathComponent.hasPrefix("Settings") {
            guard (try? settingsDir.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true else { continue }
            for ext in sidecarExts {
                let srcSidecar = settingsDir.appendingPathComponent("\(srcName).\(ext)")
                guard fm.fileExists(atPath: srcSidecar.path) else { continue }
                let dstSettingsDir = dstCR3.deletingLastPathComponent()
                    .appendingPathComponent("CaptureOne", isDirectory: true)
                    .appendingPathComponent(settingsDir.lastPathComponent, isDirectory: true)
                let dstSidecar = dstSettingsDir.appendingPathComponent("\(dstName).\(ext)")
                guard !fm.fileExists(atPath: dstSidecar.path) else { continue }
                do {
                    try fm.createDirectory(at: dstSettingsDir, withIntermediateDirectories: true)
                    let tmp = tempURL(beside: dstSidecar)
                    defer { unlink(tmp.path) }
                    let hash = try copyRawVerified(from: srcSidecar, to: tmp)
                    if let attrs = try? fm.attributesOfItem(atPath: srcSidecar.path) {
                        var copyAttrs: [FileAttributeKey: Any] = [:]
                        if let created = attrs[.creationDate] { copyAttrs[.creationDate] = created }
                        if let modified = attrs[.modificationDate] { copyAttrs[.modificationDate] = modified }
                        if !copyAttrs.isEmpty { try? fm.setAttributes(copyAttrs, ofItemAtPath: tmp.path) }
                    }
                    try Self.moveExclusive(from: tmp, to: dstSidecar, label: "Move sidecar")
                    guard (try? XXHash64.hashFile(dstSidecar)) == hash else {
                        unlink(dstSidecar.path)
                        continue
                    }
                    copied += 1
                } catch {
                    continue
                }
            }
        }
        return copied
    }

    private func copyRawVerified(from src: URL, to tmp: URL) throws -> UInt64 {
        let data = try Data(contentsOf: src)
        let srcHash = XXHash64.hash(data)
        let out = open(tmp.path, O_WRONLY | O_CREAT | O_EXCL, 0o644)
        guard out >= 0 else { throw ParityError.io("Create temp sidecar", errno) }
        do {
            try data.withUnsafeBytes { raw in
                guard let base = raw.baseAddress else { return }
                var written = 0
                while written < raw.count {
                    let w = write(out, base + written, raw.count - written)
                    if w < 0 {
                        if errno == EINTR { continue }
                        throw ParityError.io("Write \(tmp.lastPathComponent)", errno)
                    }
                    written += w
                }
            }
            guard fcntl(out, F_FULLFSYNC) == 0 || fsync(out) == 0 else { throw ParityError.io("Flush sidecar", errno) }
            close(out)
        } catch {
            close(out)
            throw error
        }
        guard try XXHash64.hashFile(tmp) == srcHash else {
            throw ParityError.verification("Sidecar \(src.lastPathComponent) hash mismatch")
        }
        return srcHash
    }

    // MARK: Verification

    /// Full xxHash64 of card file and its session copy.
    public func verify(_ item: CardItem, cardID: String) throws -> Bool {
        guard let match = item.match, let key = item.file.key, match.health == .intact else { return false }
        guard let beforeStamp = FileStamp.of(match.url) else { return false }
        let a = try XXHash64.hashFile(item.file.url)
        let b = try XXHash64.hashFile(match.url)
        guard let afterStamp = FileStamp.of(match.url),
              afterStamp.size == beforeStamp.size,
              FileStamp.same(afterStamp.mtime, beforeStamp.mtime),
              FileStamp.same(afterStamp.ctime, beforeStamp.ctime) else {
            return false
        }
        if a == b {
            var stamped = item
            stamped.match?.stamp = afterStamp
            let resKey = stamped.resolutionKey(for: .verified, cardID: cardID)
            store.setResolution(Resolution(frameKey: resKey, action: .verified, detail: a.hex16, at: Date()))
            log("verify", cardID: cardID, src: item.file.url, dst: match.url, key: key, hash: a)
        } else {
            log("verify-mismatch", cardID: cardID, src: item.file.url, dst: match.url, key: key, hash: nil,
                note: "card \(a.hex16) session \(b.hex16)")
        }
        return a == b
    }

    // MARK: Delete verified shots from the card (opt-in)

    /// Deletes a card frame only after verifying, directly off disk (`F_NOCACHE`), that:
    /// 1. The matched session copy is still intact and byte-identical to the card file.
    /// 2. At least one configured backup drive on a different physical disk from the session is
    ///    currently connected and holds a verified, unchanged copy of the same frame (matching its
    ///    recorded checksum and file stamp). Pass `allowSameDriveBackup: true` only after an
    ///    explicit user override when the only verified backup shares the session's physical disk.
    /// Applies equally to frames in Capture, Selects, and session Trash.
    public func deleteFromCard(
        _ item: CardItem,
        cardID: String,
        backupDestinations: [BackupDestination],
        allowSameDriveBackup: Bool = false
    ) throws -> OperationRecord {
        guard item.verdict == .intact || item.verdict == .trashed, let match = item.match, let key = item.file.key else {
            throw ParityError.preflight("\(item.file.cameraName) is not safely in a session")
        }
        let current = try CR3Inspector.inspect(url: match.url, noCache: true)
        guard current.health == .intact, current.key == key else {
            throw ParityError.preflight("Session copy of \(item.file.cameraName) is not intact; file kept on card")
        }
        // Always read both the card copy and session copy from disk (bypassing the page cache).
        let cardHash = try XXHash64.hashFile(item.file.url, noCache: true)
        let sessionHash = try XXHash64.hashFile(match.url, noCache: true)
        guard cardHash == sessionHash else {
            throw ParityError.verification("\(item.file.cameraName) differs from session copy; file kept on card")
        }

        let verifiedBackup = try requireVerifiedBackup(
            for: item,
            match: match,
            key: key,
            expectedHash: cardHash,
            destinations: backupDestinations,
            allowSameDriveBackup: allowSameDriveBackup
        )

        guard unlink(item.file.url.path) == 0 else { throw ParityError.io("Delete \(item.file.cameraName) from card", errno) }
        let note = verifiedBackup.onSameDrive
            ? "verified-backup=\(verifiedBackup.destination.volumeName); same-drive-override"
            : "verified-backup=\(verifiedBackup.destination.volumeName)"
        log("delete-from-card", cardID: cardID, src: item.file.url, dst: match.url, key: key, hash: cardHash, note: note)
        store.setResolution(Resolution(frameKey: key.description, action: .deletedFromCard, detail: cardID, at: Date()))
        return OperationRecord(action: .deletedFromCard, source: item.file.url, destination: match.url, xxh64: cardHash)
    }

    private func requireVerifiedBackup(
        for item: CardItem,
        match: SessionFile,
        key: FrameKey,
        expectedHash: UInt64,
        destinations: [BackupDestination],
        allowSameDriveBackup: Bool
    ) throws -> (destination: BackupDestination, url: URL, onSameDrive: Bool) {
        let sessionDests = destinations.filter { $0.primarySessionID == match.session.id }
        guard !sessionDests.isEmpty else {
            throw ParityError.preflight("\(item.file.cameraName) has no backup drive configured; file kept on card")
        }
        // Trashed frames are intentionally left off client drives, so clearing a trashed frame
        // strictly requires a verified copy on a regular backup drive.
        let eligibleDests: [BackupDestination]
        if match.bucket == .trash {
            eligibleDests = sessionDests.filter { !$0.isClientDrive }
            guard !eligibleDests.isEmpty else {
                throw ParityError.preflight("\(item.file.cameraName) is in Trash and requires a verified copy on a regular backup (client drives exclude Trash); file kept on card")
            }
        } else {
            eligibleDests = sessionDests
        }

        let fm = FileManager.default
        let keyStr = key.description
        let expectedHex = expectedHash.hex16
        let relPath = match.relativeFolder.isEmpty
            ? match.url.lastPathComponent
            : "\(match.relativeFolder)/\(match.url.lastPathComponent)"

        var sawConnectedDrive = false
        var sawDisconnectedVerified = false
        var sawUnverifiedCopy = false
        var sawMismatch = false
        var sameDriveVerifiedVolumes: [String] = []

        for dest in eligibleDests {
            let record = store.backupHashes(destinationID: dest.id)[keyStr]

            // Confirm the backup drive is mounted right now with the expected identity.
            guard let vol = BackupVolumeCheck.mountedVolume(for: dest.backupURL) else {
                if record?.matched == true { sawDisconnectedVerified = true }
                continue
            }
            if let expectedUUID = dest.volumeUUID {
                let actualUUID = try? vol.resourceValues(forKeys: [.volumeUUIDStringKey]).volumeUUIDString
                if actualUUID != expectedUUID {
                    if record?.matched == true { sawDisconnectedVerified = true }
                    continue
                }
            }
            guard fm.fileExists(atPath: dest.backupURL.path) else {
                if record?.matched == true { sawDisconnectedVerified = true }
                continue
            }
            let onSameDrive = isSameDrive(dest.backupURL, match.session.url)
            if !onSameDrive || allowSameDriveBackup {
                sawConnectedDrive = true
            }

            // Look for the backup copy at its mirrored relative path first, then via the sync manifest
            // (in case the frame was renamed or moved to Trash/Selects on the primary).
            var candidates: [URL] = [dest.backupURL.appendingPathComponent(relPath)]
            let manifest = store.backupManifest(destinationID: dest.id)
            for (mPath, entry) in manifest where entry.frameKey == keyStr {
                let u = dest.backupURL.appendingPathComponent(mPath)
                if !candidates.contains(u) { candidates.append(u) }
            }

            for candidate in candidates where fm.fileExists(atPath: candidate.path) {
                guard let record else {
                    sawUnverifiedCopy = true
                    continue
                }
                guard record.matched else {
                    sawMismatch = true
                    continue
                }
                guard let bStamp = FileStamp.of(candidate), bStamp.size == match.size else {
                    sawMismatch = true
                    continue
                }
                let stampMatches = FileStamp.same(bStamp.mtime, record.backupMtime)
                    && (record.backupCtime.map { FileStamp.same(bStamp.ctime, $0) } ?? false)
                let verified: Bool
                if stampMatches, let storedHex = record.xxh64 {
                    verified = (storedHex == expectedHex)
                } else if let liveHash = try? XXHash64.hashFile(candidate, noCache: true), liveHash == expectedHash {
                    // Only treat a stale-stamp file as verified if the stored record itself matched and
                    // had no conflicting hash; otherwise a silent modification stays unverified/mismatched.
                    verified = (record.xxh64 == nil || record.xxh64 == expectedHex)
                } else {
                    verified = false
                }
                if verified {
                    if !onSameDrive || allowSameDriveBackup {
                        return (dest, candidate, onSameDrive)
                    }
                    if !sameDriveVerifiedVolumes.contains(dest.volumeName) {
                        sameDriveVerifiedVolumes.append(dest.volumeName)
                    }
                    break
                }
                sawMismatch = true
            }
        }

        if !sameDriveVerifiedVolumes.isEmpty {
            let names = sameDriveVerifiedVolumes.joined(separator: ", ")
            throw ParityError.sameDriveBackupOnly(
                "\(item.file.cameraName): the only verified backup is on the same drive as the session (\(names)); file kept on card"
            )
        }
        if !sawConnectedDrive {
            let reason = sawDisconnectedVerified
                ? "backup drive isn't connected"
                : "no backup drive is connected"
            throw ParityError.preflight("\(item.file.cameraName): \(reason); file kept on card")
        }
        if sawMismatch {
            throw ParityError.verification("\(item.file.cameraName): backup copy changed or failed checksum; file kept on card")
        }
        if sawUnverifiedCopy {
            throw ParityError.preflight("\(item.file.cameraName): backup copy hasn't been checksum-verified yet; file kept on card")
        }
        throw ParityError.preflight("\(item.file.cameraName) has no verified backup yet; file kept on card")
    }

    /// Deletes a card file the user explicitly chose not to keep in any session (a skipped missing shot,
    /// or a file from another shoot). Not verifiable against a session copy — callers must confirm with the user.
    public func deleteUnmatchedFromCard(_ item: CardItem, cardID: String) throws -> OperationRecord {
        guard item.verdict == .missing || item.verdict == .ignored || item.verdict == .unreadable else {
            throw ParityError.preflight("\(item.file.cameraName) has a session copy and requires verified deletion")
        }
        let hash = try? XXHash64.hashFile(item.file.url)
        guard unlink(item.file.url.path) == 0 else { throw ParityError.io("Delete \(item.file.cameraName) from card", errno) }
        audit.append(.init(at: Date(), action: "delete-unmatched-from-card", cardID: cardID, source: item.file.url.path,
                           destination: nil, frameKey: item.file.key?.description, xxh64: hash?.hex16,
                           note: "verdict=\(item.verdict.rawValue); user-confirmed"))
        return OperationRecord(action: .deletedFromCard, source: item.file.url, xxh64: hash)
    }

    // MARK: Helpers

    private func tempURL(beside url: URL) -> URL {
        url.deletingLastPathComponent()
            .appendingPathComponent(".\(url.lastPathComponent).\(UUID().uuidString.prefix(8)).parity-tmp")
    }

    /// Exclusive rename that works across APFS/HFS+ (`RENAME_EXCL`) as well as exFAT and SMB/NFS
    /// where `renamex_np(..., RENAME_EXCL)` returns `ENOTSUP`.
    static func moveExclusive(from tmp: URL, to dst: URL, label: String) throws {
        if renamex_np(tmp.path, dst.path, UInt32(RENAME_EXCL)) == 0 { return }
        let err = errno
        guard err == ENOTSUP || err == EOPNOTSUPP || err == EINVAL else {
            throw ParityError.io(label, err)
        }
        // Fallback for filesystems without RENAME_EXCL (e.g. exFAT, FAT32, SMB/NFS):
        // atomically claim the final name with O_CREAT|O_EXCL so we can never overwrite an
        // existing file, then rename the verified temp file over the empty placeholder.
        let fd = open(dst.path, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW, 0o644)
        guard fd >= 0 else {
            throw ParityError.io(label, errno)
        }
        var placeholderStat = stat()
        let hasPlaceholderStat = fstat(fd, &placeholderStat) == 0
        close(fd)
        guard rename(tmp.path, dst.path) == 0 else {
            let renameErr = errno
            // Only remove dst.path if it is still the exact 0-byte placeholder we created,
            // so a file placed there by another process in the meantime can never be deleted.
            var currentStat = stat()
            if hasPlaceholderStat,
               lstat(dst.path, &currentStat) == 0,
               currentStat.st_dev == placeholderStat.st_dev,
               currentStat.st_ino == placeholderStat.st_ino,
               currentStat.st_size == 0 {
                unlink(dst.path)
            }
            throw ParityError.io(label, renameErr)
        }
    }

    /// Streams source → temp while hashing, F_FULLFSYNCs, evicts from cache, re-reads from disk and compares.
    func copyVerified(from src: URL, to tmp: URL, expectedKey: FrameKey) throws -> UInt64 {
        let reader = try FileReader(url: src, noCache: true)
        let out = open(tmp.path, O_WRONLY | O_CREAT | O_EXCL, 0o644)
        guard out >= 0 else { throw ParityError.io("Create temp file", errno) }
        var h = XXHash64()
        var totalWritten: UInt64 = 0
        do {
            try reader.stream { buf in
                h.update(buf)
                var written = 0
                while written < buf.count {
                    let w = write(out, buf.baseAddress! + written, buf.count - written)
                    if w <= 0 {
                        if w < 0 && errno == EINTR { continue }
                        throw ParityError.io("Write \(tmp.lastPathComponent)", w < 0 ? errno : EIO)
                    }
                    written += w
                }
                totalWritten &+= UInt64(written)
            }
            guard fcntl(out, F_FULLFSYNC) == 0 || fsync(out) == 0 else { throw ParityError.io("Flush to disk", errno) }
            close(out)
        } catch {
            close(out)
            throw error
        }
        let evictFD = open(tmp.path, O_RDONLY | O_NOFOLLOW)
        if evictFD >= 0 {
            PosixIOHints.evictFromCache(fd: evictFD, size: totalWritten)
            close(evictFD)
        }
        let srcHash = h.digest()
        let tmpHash = try XXHash64.hashFile(tmp, noCache: true)
        guard srcHash == tmpHash else { throw ParityError.verification("Copy of \(src.lastPathComponent) doesn't match the card") }
        let ins = try CR3Inspector.inspect(url: tmp, noCache: true)
        guard ins.health == .intact, ins.key == expectedKey else { throw ParityError.verification("Copied file isn't an intact CR3") }
        return srcHash
    }

    private func log(_ action: String, cardID: String, src: URL, dst: URL?, key: FrameKey, hash: UInt64?, note: String? = nil) {
        audit.append(.init(at: Date(), action: action, cardID: cardID, source: src.path, destination: dst?.path,
                           frameKey: key.description, xxh64: hash?.hex16, note: note))
    }
}

/// Capture One keeps low-res previews in <folder>/CaptureOne/Cache. A repaired RAW has the same size
/// as its stub, so Capture One may keep showing the stale proxy. Clearing these makes it regenerate.
/// Never touches .cos / .comask (adjustments, ratings, masks).
public enum PreviewCache {
    static let cacheExtensions: Set<String> = ["cop", "cot", "cof"]

    public static func cacheFiles(for raws: [URL]) -> [URL] {
        let byFolder = Dictionary(grouping: raws) { $0.deletingLastPathComponent() }
        var out: [URL] = []
        for (folder, files) in byFolder {
            let cache = folder.appendingPathComponent("CaptureOne/Cache", isDirectory: true)
            guard let e = FileManager.default.enumerator(at: cache, includingPropertiesForKeys: nil) else { continue }
            let names = Set(files.map(\.lastPathComponent))
            let stems = Set(files.map { $0.deletingPathExtension().lastPathComponent })
            for case let url as URL in e where cacheExtensions.contains(url.pathExtension.lowercased()) {
                let stripped = url.deletingPathExtension().lastPathComponent
                if names.contains(stripped) || stems.contains(stripped) { out.append(url) }
            }
        }
        return out
    }

    /// Moves cache files to the Trash. Returns how many were cleared.
    @discardableResult
    public static func purge(for raws: [URL]) -> Int {
        var n = 0
        for url in cacheFiles(for: raws) where (try? FileManager.default.trashItem(at: url, resultingItemURL: nil)) != nil { n += 1 }
        return n
    }
}
