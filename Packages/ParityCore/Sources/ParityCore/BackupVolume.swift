import Darwin
import Foundation
import IOKit
import IOKit.storage

// MARK: - Volume Capability Profiling

/// Filesystem and volume capabilities probed once per sync via `statfs(2)` and `getattrlist(2)`.
public struct BackupVolumeProfile: Sendable, Hashable {
    public var filesystemType: String
    public var isLocal: Bool
    public var blockSize: UInt64
    public var supportsClone: Bool
    public var supportsExtendedAttributes: Bool
    public var isCaseSensitive: Bool
    public var supportsLargeFiles: Bool
    public var supportsPersistentInodes: Bool
    public var timestampTolerance: TimeInterval
    /// Whole-disk BSD identifier (e.g. `"disk4"`) resolved from `statfs`, or `nil` for network/virtual mounts.
    public var wholeDiskID: String?
    /// True when IOKit reports a rotational spinning HDD (`kIOPropertyMediumTypeRotational`).
    public var isRotational: Bool
    /// POSIX `st_dev` of the probed mount (used to check same-volume APFS CoW cloning eligibility).
    public var deviceID: Int32
    /// Volume UUID of the probed mount, if available, so later checks can confirm the same volume is still mounted.
    public var volumeUUID: String? = nil
    /// Benchmarking only (`parity-bench --no-verify`): commit copies without the read-back checksum and
    /// CR3 checks, to measure what verification costs. The app never sets this.
    public var benchmarkSkipsVerification: Bool = false

    /// True for FAT32, ExFAT, SMB, and NTFS targets that reject Windows-reserved characters or names.
    public var requiresWindowsSafeNames: Bool {
        let fs = filesystemType.lowercased()
        return fs == "exfat" || fs == "msdos" || fs == "smbfs" || fs == "ntfs"
    }

    public init(
        filesystemType: String = "apfs",
        isLocal: Bool = true,
        blockSize: UInt64 = 4096,
        supportsClone: Bool = true,
        supportsExtendedAttributes: Bool = true,
        isCaseSensitive: Bool = false,
        supportsLargeFiles: Bool = true,
        supportsPersistentInodes: Bool = true,
        timestampTolerance: TimeInterval? = nil,
        wholeDiskID: String? = nil,
        isRotational: Bool = false,
        deviceID: Int32 = 0,
        volumeUUID: String? = nil
    ) {
        self.filesystemType = filesystemType
        self.isLocal = isLocal
        self.blockSize = max(blockSize, 512)
        self.supportsClone = supportsClone
        self.supportsExtendedAttributes = supportsExtendedAttributes
        self.isCaseSensitive = isCaseSensitive
        self.supportsLargeFiles = supportsLargeFiles
        self.supportsPersistentInodes = supportsPersistentInodes
        self.wholeDiskID = wholeDiskID
        self.isRotational = isRotational
        self.deviceID = deviceID
        self.volumeUUID = volumeUUID
        if let tol = timestampTolerance {
            self.timestampTolerance = tol
        } else {
            let fs = filesystemType.lowercased()
            if fs == "exfat" || fs == "msdos" {
                self.timestampTolerance = 2.0
            } else if !isLocal || fs == "smbfs" || fs == "nfs" || fs.contains("fuse") {
                self.timestampTolerance = 1.0
            } else {
                self.timestampTolerance = 0.01
            }
        }
    }

    /// Probes the volume hosting `url` using `statfs(2)` and `getattrlist(2)` (`ATTR_VOL_CAPABILITIES`).
    public static func probe(at url: URL) -> BackupVolumeProfile {
        var sfs = statfs()
        var fsType = "apfs"
        var mntFromName = ""
        var isLocal = true
        var blockSize: UInt64 = 4096

        if statfs(url.path, &sfs) == 0 {
            fsType = withUnsafeBytes(of: sfs.f_fstypename) { raw -> String in
                let ptr = raw.bindMemory(to: CChar.self).baseAddress!
                return String(cString: ptr)
            }
            mntFromName = withUnsafeBytes(of: sfs.f_mntfromname) { raw -> String in
                let ptr = raw.bindMemory(to: CChar.self).baseAddress!
                return String(cString: ptr)
            }
            isLocal = (sfs.f_flags & UInt32(MNT_LOCAL)) != 0
            if sfs.f_bsize > 0 { blockSize = UInt64(sfs.f_bsize) }
        }

        // Probe volume capabilities via `getattrlist(ATTR_VOL_CAPABILITIES)`.
        struct VolCapBuf {
            var length: UInt32 = 0
            var capabilities: vol_capabilities_attr_t = vol_capabilities_attr_t()
        }
        var attrList = attrlist()
        attrList.bitmapcount = UInt16(ATTR_BIT_MAP_COUNT)
        attrList.volattr = attrgroup_t(ATTR_VOL_INFO) | attrgroup_t(ATTR_VOL_CAPABILITIES)

        var capBuf = VolCapBuf()
        var supportsClone = fsType.lowercased() == "apfs"
        var supportsXattr = fsType.lowercased() != "msdos"
        var caseSensitive = (try? url.resourceValues(forKeys: [.volumeSupportsCaseSensitiveNamesKey]).volumeSupportsCaseSensitiveNames) ?? false
        var supportsLarge = fsType.lowercased() != "msdos"
        var persistentInodes = isLocal

        let rc = url.path.withCString { cPath in
            getattrlist(cPath, &attrList, &capBuf, MemoryLayout<VolCapBuf>.size, 0)
        }
        if rc == 0 {
            let fmtCaps = capBuf.capabilities.capabilities.0
            let intCaps = capBuf.capabilities.capabilities.1
            let fmtValid = capBuf.capabilities.valid.0
            let intValid = capBuf.capabilities.valid.1

            if (intValid & UInt32(VOL_CAP_INT_CLONE)) != 0 {
                supportsClone = (intCaps & UInt32(VOL_CAP_INT_CLONE)) != 0
            }
            if (intValid & UInt32(VOL_CAP_INT_EXTENDED_ATTR)) != 0 {
                supportsXattr = (intCaps & UInt32(VOL_CAP_INT_EXTENDED_ATTR)) != 0
            }
            if (fmtValid & UInt32(VOL_CAP_FMT_CASE_SENSITIVE)) != 0 {
                caseSensitive = (fmtCaps & UInt32(VOL_CAP_FMT_CASE_SENSITIVE)) != 0
            }
            if (fmtValid & UInt32(VOL_CAP_FMT_2TB_FILESIZE)) != 0 {
                supportsLarge = (fmtCaps & UInt32(VOL_CAP_FMT_2TB_FILESIZE)) != 0
            }
            if (fmtValid & UInt32(VOL_CAP_FMT_PERSISTENTOBJECTIDS)) != 0 {
                persistentInodes = (fmtCaps & UInt32(VOL_CAP_FMT_PERSISTENTOBJECTIDS)) != 0
            }
        }

        var st = stat()
        let devID: Int32 = (stat(url.path, &st) == 0) ? st.st_dev : 0
        let volUUID = BackupVolumeCheck.volumeUUID(for: url)
        let (wholeDisk, rotational) = isLocal ? probeDiskTopology(mntFromName: mntFromName) : (nil, false)

        return BackupVolumeProfile(
            filesystemType: fsType,
            isLocal: isLocal,
            blockSize: blockSize,
            supportsClone: supportsClone,
            supportsExtendedAttributes: supportsXattr,
            isCaseSensitive: caseSensitive,
            supportsLargeFiles: supportsLarge,
            supportsPersistentInodes: persistentInodes,
            wholeDiskID: wholeDisk,
            isRotational: rotational,
            deviceID: devID,
            volumeUUID: volUUID
        )
    }

    /// Resolves whole-disk BSD name from `statfs.f_mntfromname` and queries rotational/SSD medium type
    /// directly via kernel IOKit (`IOBSDNameMatching`), avoiding DiskArbitration daemon IPC.
    private static func probeDiskTopology(mntFromName: String) -> (wholeDisk: String?, isRotational: Bool) {
        let stripped = mntFromName.hasPrefix("/dev/") ? String(mntFromName.dropFirst(5)) : mntFromName
        guard stripped.hasPrefix("disk") else { return (nil, false) }
        let digits = stripped.dropFirst(4).prefix(while: { $0.isNumber })
        guard !digits.isEmpty else { return (nil, false) }
        let wholeDisk = "disk" + digits

        var isRotational = false
        if let matching = IOBSDNameMatching(kIOMainPortDefault, 0, wholeDisk) {
            let ioService = IOServiceGetMatchingService(kIOMainPortDefault, matching)
            if ioService != 0 {
                defer { IOObjectRelease(ioService) }
                if let prop = IORegistryEntrySearchCFProperty(
                    ioService,
                    kIOServicePlane,
                    kIOPropertyDeviceCharacteristicsKey as CFString,
                    kCFAllocatorDefault,
                    IOOptionBits(kIORegistryIterateRecursively | kIORegistryIterateParents)
                ) as? [String: Any],
                   let medium = prop[kIOPropertyMediumTypeKey] as? String {
                    isRotational = (medium == kIOPropertyMediumTypeRotationalKey)
                }
            }
        }
        return (wholeDisk, isRotational)
    }

    /// Derives adaptive I/O buffer sizes, caching flags, small-file concurrency, and pipelining
    /// policy tailored to this volume's storage topology.
    public func tuningProfile(sourceWholeDiskID: String? = nil) -> IoTuningProfile {
        var tuning = baseTuningProfile(sourceWholeDiskID: sourceWholeDiskID)
        tuning.skipsVerification = benchmarkSkipsVerification
        return tuning
    }

    private func baseTuningProfile(sourceWholeDiskID: String?) -> IoTuningProfile {
        let fs = filesystemType.lowercased()
        let isNetwork = !isLocal || fs == "smbfs" || fs == "nfs" || fs.contains("fuse")
        if isNetwork {
            return IoTuningProfile(
                slabBytes: 4 << 20,
                ringSlabCount: 4,
                smallFileThresholdBytes: 2 << 20,
                largeFileUncached: false, // Keep kernel write-behind coalescing active on SMB/NFS
                useReadAhead: false,
                usePreallocate: false,
                smallFileWorkers: 3,
                smallFileFlushBatch: 64,
                pipelineVerification: true
            )
        }
        if isRotational {
            return IoTuningProfile(
                slabBytes: 16 << 20,
                ringSlabCount: 4,
                smallFileThresholdBytes: 2 << 20,
                largeFileUncached: true,
                useReadAhead: true,
                usePreallocate: true,
                smallFileWorkers: 1, // Strictly 1 active stream per physical spinning HDD
                smallFileFlushBatch: 64,
                pipelineVerification: false // Avoid head thrashing on spinning media
            )
        }
        let distinctDisk = (sourceWholeDiskID == nil || wholeDiskID == nil || sourceWholeDiskID != wholeDiskID)
        return IoTuningProfile(
            slabBytes: 8 << 20,
            ringSlabCount: 4,
            smallFileThresholdBytes: 2 << 20,
            largeFileUncached: true,
            useReadAhead: true,
            usePreallocate: true,
            smallFileWorkers: 6,
            smallFileFlushBatch: 64,
            pipelineVerification: distinctDisk
        )
    }

    /// Rounds `bytes` up to the destination volume's allocation block size.
    public func roundedBlockSize(_ bytes: UInt64) -> UInt64 {
        guard bytes > 0 else { return 0 }
        let rem = bytes % blockSize
        return rem == 0 ? bytes : bytes &+ (blockSize - rem)
    }

    private static let illegalWindowsChars = CharacterSet(charactersIn: "\\:*?\"<>|")
    private static let reservedDOSNames: Set<String> = [
        "CON", "PRN", "AUX", "NUL",
        "COM1", "COM2", "COM3", "COM4", "COM5", "COM6", "COM7", "COM8", "COM9",
        "LPT1", "LPT2", "LPT3", "LPT4", "LPT5", "LPT6", "LPT7", "LPT8", "LPT9",
    ]

    /// Validates that `relativePath` and `size` can be stored legally on this target filesystem.
    /// Returns a human-readable incompatibility reason, or `nil` if valid.
    public func validateEntry(relativePath: String, size: UInt64) -> String? {
        // FAT32 4 GiB - 1 byte ceiling
        let fat32Max: UInt64 = (4 << 30) - 1
        if !supportsLargeFiles && size > fat32Max {
            return "\(relativePath) exceeds the 4 GB file size limit on \(filesystemType.uppercased())"
        }

        if requiresWindowsSafeNames {
            for component in relativePath.split(separator: "/").map(String.init) {
                if component.unicodeScalars.contains(where: { $0.value < 0x20 })
                    || component.rangeOfCharacter(from: Self.illegalWindowsChars) != nil {
                    return "\(relativePath) contains characters not allowed on \(filesystemType.uppercased())"
                }
                if component.hasSuffix(" ") || component.hasSuffix(".") {
                    return "\(relativePath) ends with a trailing space or period not allowed on \(filesystemType.uppercased())"
                }
                // Check stem before the first dot as well so multi-extension names like CON.tar.gz are caught.
                let firstStem = String(component.split(separator: ".", maxSplits: 1, omittingEmptySubsequences: false).first ?? "").uppercased()
                let lastStem = (component as NSString).deletingPathExtension.uppercased()
                if Self.reservedDOSNames.contains(firstStem) || Self.reservedDOSNames.contains(lastStem) {
                    return "\(relativePath) uses a reserved name not allowed on \(filesystemType.uppercased())"
                }
            }
        }
        return nil
    }
}

// MARK: - Zero-Polling Cooperative ExecutionGate

/// Thread-safe cooperative pause/resume/cancel gate backed by `NSCondition` (zero polling).
/// Supports optional idle descriptor release when paused longer than `idleReleaseDelay`.
public final class ExecutionGate: @unchecked Sendable {
    public enum State: Sendable, Equatable {
        case running
        case paused
        case cancelled
    }

    private let condition = NSCondition()
    private var _state: State = .running

    public init() {}

    public var state: State {
        condition.lock(); defer { condition.unlock() }
        return _state
    }

    public var isCancelled: Bool { state == .cancelled }
    public var isPaused: Bool { state == .paused }

    public func pause() {
        condition.lock()
        if _state == .running {
            _state = .paused
            condition.broadcast()
        }
        condition.unlock()
    }

    public func resume() {
        condition.lock()
        if _state == .paused {
            _state = .running
            condition.broadcast()
        }
        condition.unlock()
    }

    public func cancel() {
        condition.lock()
        _state = .cancelled
        condition.broadcast()
        condition.unlock()
    }

    /// Blocks with zero polling while paused. If paused longer than `idleReleaseDelay`, invokes
    /// `onIdleRelease` once (outside the lock) so the caller can flush & close open descriptors
    /// allowing external drives to sleep or eject cleanly.
    /// Returns `true` to continue running, or `false` if cancelled.
    @discardableResult
    public func waitIfPaused(
        idleReleaseDelay: TimeInterval = 5.0,
        onIdleRelease: (() -> Void)? = nil
    ) -> Bool {
        condition.lock()
        if _state == .running {
            condition.unlock()
            return true
        }
        if _state == .cancelled {
            condition.unlock()
            return false
        }

        var released = false
        while _state == .paused {
            if !released, let onIdleRelease {
                let deadline = Date().addingTimeInterval(max(idleReleaseDelay, 0))
                let signaled = condition.wait(until: deadline)
                if !signaled && _state == .paused {
                    released = true
                    condition.unlock()
                    onIdleRelease()
                    condition.lock()
                }
            } else {
                condition.wait()
            }
        }
        let keepGoing = (_state == .running)
        condition.unlock()
        return keepGoing
    }

    /// Sleeps until `duration` has elapsed or the gate is cancelled, waking immediately on cancellation.
    /// `deadline` is fixed up front so spurious or pause/resume broadcasts re-wait only the remaining time.
    /// Returns `true` if the full sleep elapsed, `false` if cancelled early.
    public func sleepInterruptible(_ duration: TimeInterval) -> Bool {
        guard duration > 0 else { return !isCancelled }
        let deadline = Date().addingTimeInterval(duration)
        condition.lock()
        defer { condition.unlock() }
        while _state != .cancelled {
            let remaining = deadline.timeIntervalSinceNow
            if remaining <= 0 { return true }
            condition.wait(until: deadline)
        }
        return false
    }
}

// MARK: - Transient Error Classification

enum BackupIOErrors {
    /// True for transient network/filesystem errors (SMB/NFS) worth retrying with backoff.
    static func isTransient(_ error: Error) -> Bool {
        let code: Int32?
        if let pe = error as? ParityError, case .io(_, let c) = pe {
            code = c
        } else if let pe = error as? ParityError, case .sourceIO(_, let c) = pe {
            code = c
        } else {
            let ns = error as NSError
            code = (ns.domain == NSPOSIXErrorDomain) ? Int32(ns.code) : nil
        }
        guard let c = code else { return false }
        return c == ETIMEDOUT || c == EAGAIN || c == ECONNRESET || c == ENETRESET || c == EPIPE || c == EBUSY
    }

    /// Extracts the POSIX error code from a destination-side error (returns `nil` for `sourceIO`).
    private static func destinationPOSIXCode(_ error: Error) -> Int32? {
        if let pe = error as? ParityError {
            switch pe {
            case .sourceIO: return nil
            case .io(_, let c): return c
            default: return nil
            }
        }
        let ns = error as NSError
        return (ns.domain == NSPOSIXErrorDomain) ? Int32(ns.code) : nil
    }

    /// True for a destination-side `EIO` error (which may be a localized bad sector on a mounted
    /// drive, or a failing/disconnected drive — callers must probe volume liveness before deciding).
    static func isIOError(_ error: Error) -> Bool {
        destinationPOSIXCode(error) == EIO
    }

    /// True when an error unambiguously means the *backup* volume went away (`ENXIO`/`ENODEV`).
    /// `EIO` is intentionally excluded because a single bad sector on a healthy mounted drive also
    /// returns `EIO`; use `isDestinationDisconnected(_:backupRoot:expectedDeviceID:expectedVolumeUUID:)`
    /// to probe whether the volume is still mounted and responding.
    static func isVolumeDisconnect(_ error: Error) -> Bool {
        guard let c = destinationPOSIXCode(error) else { return false }
        return c == ENXIO || c == ENODEV
    }

    /// Checks whether `backupRoot` is still mounted on the expected volume and responds to a live
    /// `stat(2)` + `opendir(3)`.
    static func isBackupVolumeResponding(
        at backupRoot: URL,
        expectedDeviceID: Int32,
        expectedVolumeUUID: String?
    ) -> Bool {
        var st = stat()
        guard stat(backupRoot.path, &st) == 0, (st.st_mode & S_IFMT) == S_IFDIR else { return false }
        if expectedDeviceID != 0 && st.st_dev != expectedDeviceID { return false }
        guard let vol = BackupVolumeCheck.mountedVolume(for: backupRoot) else { return false }
        if let expectedUUID = expectedVolumeUUID {
            let actualUUID = try? vol.resourceValues(forKeys: [.volumeUUIDStringKey]).volumeUUIDString
            if actualUUID != expectedUUID { return false }
        }
        guard let dir = opendir(backupRoot.path) else { return false }
        closedir(dir)
        return true
    }

    /// True when `error` means the backup volume is gone: always true for `ENXIO`/`ENODEV`, and true
    /// for `EIO` (or other destination errors) only if the backup volume is no longer mounted,
    /// changed identity, or stopped responding. Source-side read errors never count as disconnects.
    static func isDestinationDisconnected(
        _ error: Error,
        backupRoot: URL,
        expectedDeviceID: Int32,
        expectedVolumeUUID: String?
    ) -> Bool {
        if let pe = error as? ParityError, case .sourceIO = pe { return false }
        if isVolumeDisconnect(error) { return true }
        return !isBackupVolumeResponding(
            at: backupRoot,
            expectedDeviceID: expectedDeviceID,
            expectedVolumeUUID: expectedVolumeUUID
        )
    }
}

/// Thread-safe consecutive destination `EIO` counter shared across sync, fan-out, and verification.
/// One localized bad sector fails a single file; several in a row trip the failing-drive guard.
final class ConsecutiveIOErrorTracker: @unchecked Sendable {
    static let defaultLimit = 5
    private let lock = NSLock()
    let limit: Int
    private var consecutive = 0
    private(set) var tripped = false

    init(limit: Int = ConsecutiveIOErrorTracker.defaultLimit) {
        self.limit = max(limit, 1)
    }

    func recordSuccess() {
        lock.lock()
        consecutive = 0
        lock.unlock()
    }

    /// Records a non-disconnect error. Returns `true` if consecutive destination `EIO` errors have
    /// reached `limit` (indicating the drive may be failing and the run should stop early).
    @discardableResult
    func recordFailure(_ error: Error) -> Bool {
        guard BackupIOErrors.isIOError(error) else { return false }
        lock.lock()
        consecutive += 1
        let nowTripped = consecutive >= limit
        if nowTripped { tripped = true }
        lock.unlock()
        return nowTripped
    }
}

// MARK: - Atomic Metadata Preservation & Post-Order Directory Finalization

enum AttributePreserver {
    struct DeferredAttributes {
        var metadataDegraded: Bool
        var datesPreserved: Bool
        var deferredLockFlags: UInt32
        var deferredReadOnlyMode: mode_t?
    }

    /// Applies regular-file POSIX stats, extended attributes (`copyfile`), creation/modification times,
    /// and non-locking BSD flags to `staging` **before** atomic `rename(2)`.
    /// Locking flags (`UF_IMMUTABLE`) and read-only permission masks are deferred until after `rename(2)`.
    static func applyBeforeCommit(
        from src: URL,
        to staging: URL,
        profile: BackupVolumeProfile,
        overrideMtime: Double? = nil
    ) -> DeferredAttributes {
        var degraded = false
        let fm = FileManager.default

        var srcStat = stat()
        let hasStat = lstat(src.path, &srcStat) == 0

        // 1. Copy extended attributes and POSIX metadata via Apple's copyfile(3) without touching data.
        var flags = copyfile_flags_t(COPYFILE_STAT | COPYFILE_NOFOLLOW_SRC | COPYFILE_NOFOLLOW_DST)
        if profile.supportsExtendedAttributes {
            flags |= copyfile_flags_t(COPYFILE_XATTR)
        }
        if copyfile(src.path, staging.path, nil, flags) != 0 {
            degraded = true
            // Retry stat-only without xattrs if xattrs were rejected.
            if profile.supportsExtendedAttributes {
                _ = copyfile(src.path, staging.path, nil, copyfile_flags_t(COPYFILE_STAT | COPYFILE_NOFOLLOW_SRC | COPYFILE_NOFOLLOW_DST))
            }
        }

        // 2. Defer read-only permissions & locking flags until after commit so we never lock ourselves out.
        //    Clear UF_IMMUTABLE / UF_APPEND *before* chmod, since copyfile(COPYFILE_STAT) may have copied them.
        var deferredReadOnlyMode: mode_t?
        var deferredLockFlags: UInt32 = 0
        if hasStat {
            let srcFlags = srcStat.st_flags
            let lockMask = UInt32(UF_IMMUTABLE | UF_APPEND)
            if (srcFlags & lockMask) != 0 {
                deferredLockFlags = srcFlags & lockMask
                _ = chflags(staging.path, srcFlags & ~lockMask)
            }
            let mode = srcStat.st_mode & 0o7777
            if (mode & 0o200) == 0 {
                deferredReadOnlyMode = mode
                _ = chmod(staging.path, mode | 0o200)
            }
            // Preserve non-locking BSD flags (UF_HIDDEN, UF_OPAQUE).
            let safeFlags = srcFlags & UInt32(UF_HIDDEN | UF_OPAQUE)
            if safeFlags != 0 && chflags(staging.path, safeFlags) != 0 {
                degraded = true
            }
        }

        // 3. Explicitly set creation and modification timestamps.
        let srcAttrs = try? fm.attributesOfItem(atPath: src.path)
        let targetMtime = overrideMtime.map { Date(timeIntervalSince1970: $0) } ?? (srcAttrs?[.modificationDate] as? Date)
        var dateUpdates: [FileAttributeKey: Any] = [:]
        if let m = targetMtime { dateUpdates[.modificationDate] = m }
        if let c = srcAttrs?[.creationDate] { dateUpdates[.creationDate] = c }
        if !dateUpdates.isEmpty {
            do {
                try fm.setAttributes(dateUpdates, ofItemAtPath: staging.path)
            } catch {
                degraded = true
            }
        }

        // 4. Verify modification date stuck within target filesystem precision.
        var datesPreserved = true
        if let expected = targetMtime?.timeIntervalSince1970,
           let actual = (try? fm.attributesOfItem(atPath: staging.path)[.modificationDate] as? Date)?.timeIntervalSince1970 {
            if abs(actual - expected) > profile.timestampTolerance {
                datesPreserved = false
                degraded = true
            }
        }

        return DeferredAttributes(
            metadataDegraded: degraded,
            datesPreserved: datesPreserved,
            deferredLockFlags: deferredLockFlags,
            deferredReadOnlyMode: deferredReadOnlyMode
        )
    }

    /// Applies locking attributes (`UF_IMMUTABLE` and read-only permission masks) strictly **after**
    /// verification and atomic `rename(2)` have committed the file at `finalURL`.
    /// Returns `true` if any post-commit metadata call failed (metadata degraded).
    @discardableResult
    static func applyAfterCommit(to finalURL: URL, deferred: DeferredAttributes) -> Bool {
        var degraded = false
        if let roMode = deferred.deferredReadOnlyMode {
            if chmod(finalURL.path, roMode) != 0 {
                degraded = true
            }
        }
        if deferred.deferredLockFlags != 0 {
            var st = stat()
            let existing = (lstat(finalURL.path, &st) == 0) ? st.st_flags : 0
            if chflags(finalURL.path, existing | deferred.deferredLockFlags) != 0 {
                degraded = true
            }
        }
        return degraded
    }

    /// Flushes directory metadata (and volume write cache via `F_FULLFSYNC` when supported) so atomic
    /// renames and file extents inside `dirURL` are durable on non-volatile storage.
    /// Makes a directory's entries (a rename or move into it) durable. Returns false if neither
    /// F_FULLFSYNC nor fsync(2) succeeded, so the caller can say durability is unconfirmed.
    @discardableResult
    static func fsyncDirectory(_ dirURL: URL) -> Bool {
        let fd = open(dirURL.path, O_RDONLY)
        guard fd >= 0 else { return false }
        defer { close(fd) }
        // F_FULLFSYNC returns 0 on success; fall back to fsync(2) on filesystems where F_FULLFSYNC is unsupported.
        if fcntl(fd, F_FULLFSYNC) == 0 { return true }
        return fsync(fd) == 0
    }

    /// Restores directory timestamps, xattrs, and permissions in post-order (deepest first) so creating
    /// child files never overwrites parent directory modification dates.
    static func finalizeDirectoriesPostOrder(
        touchedRelativeDirectories: Set<String>,
        primaryRoot: URL,
        backupRoot: URL,
        profile: BackupVolumeProfile
    ) {
        let fm = FileManager.default
        // Sort deepest first (most path components first).
        let sorted = touchedRelativeDirectories.sorted { a, b in
            let ca = a.split(separator: "/").count
            let cb = b.split(separator: "/").count
            return ca != cb ? ca > cb : a > b
        }
        for rel in sorted where !rel.isEmpty {
            let srcDir = primaryRoot.appendingPathComponent(rel, isDirectory: true)
            let dstDir = backupRoot.appendingPathComponent(rel, isDirectory: true)
            var isDir: ObjCBool = false
            guard fm.fileExists(atPath: srcDir.path, isDirectory: &isDir), isDir.boolValue,
                  fm.fileExists(atPath: dstDir.path, isDirectory: &isDir), isDir.boolValue else { continue }

            // Copy directory xattrs (e.g. Finder color tags on shoot folders) if supported.
            if profile.supportsExtendedAttributes {
                _ = copyfile(srcDir.path, dstDir.path, nil, copyfile_flags_t(COPYFILE_XATTR | COPYFILE_NOFOLLOW_SRC | COPYFILE_NOFOLLOW_DST))
            }
            if let attrs = try? fm.attributesOfItem(atPath: srcDir.path) {
                var updates: [FileAttributeKey: Any] = [:]
                if let c = attrs[.creationDate] { updates[.creationDate] = c }
                if let m = attrs[.modificationDate] { updates[.modificationDate] = m }
                if !updates.isEmpty { try? fm.setAttributes(updates, ofItemAtPath: dstDir.path) }
            }
        }
    }
}
