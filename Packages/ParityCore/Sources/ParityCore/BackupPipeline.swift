import Darwin
import Foundation

// MARK: - Adaptive I/O Tuning Profile

/// Adaptive I/O parameters derived from `BackupVolumeProfile` (local SSD, spinning HDD, or network share).
public struct IoTuningProfile: Sendable, Hashable {
    public var slabBytes: Int
    public var ringSlabCount: Int
    public var smallFileThresholdBytes: UInt64
    public var largeFileUncached: Bool
    public var useReadAhead: Bool
    public var usePreallocate: Bool
    public var smallFileWorkers: Int
    public var smallFileFlushBatch: Int
    public var pipelineVerification: Bool
    /// Benchmarking only, from `BackupVolumeProfile.benchmarkSkipsVerification`: skip the read-back.
    public var skipsVerification: Bool = false

    public init(
        slabBytes: Int = 8 << 20,
        ringSlabCount: Int = 4,
        smallFileThresholdBytes: UInt64 = 2 << 20,
        largeFileUncached: Bool = true,
        useReadAhead: Bool = true,
        usePreallocate: Bool = true,
        smallFileWorkers: Int = 6,
        smallFileFlushBatch: Int = 64,
        pipelineVerification: Bool = true
    ) {
        self.slabBytes = max(slabBytes, 1 << 20)
        self.ringSlabCount = max(ringSlabCount, 2)
        self.smallFileThresholdBytes = smallFileThresholdBytes
        self.largeFileUncached = largeFileUncached
        self.useReadAhead = useReadAhead
        self.usePreallocate = usePreallocate
        self.smallFileWorkers = max(smallFileWorkers, 1)
        self.smallFileFlushBatch = max(smallFileFlushBatch, 1)
        self.pipelineVerification = pipelineVerification
    }
}

/// User choices that replace parts of the automatic `IoTuningProfile` on every drive. nil keeps the automatic
/// value. These change speed only: every copy is still flushed, read back and checksum-verified.
public struct IoTuningOverrides: Sendable, Hashable {
    /// Files from this size up can resume after an interruption, which the small-file path doesn't do.
    public static let maxSmallFileThresholdBytes: UInt64 = 4 << 20

    public var smallFileThresholdBytes: UInt64?
    public var smallFileWorkers: Int?
    public var smallFileFlushBatch: Int?
    public var slabBytes: Int?
    public var pipelineVerification: Bool?

    public init(smallFileThresholdBytes: UInt64? = nil, smallFileWorkers: Int? = nil, smallFileFlushBatch: Int? = nil,
                slabBytes: Int? = nil, pipelineVerification: Bool? = nil) {
        self.smallFileThresholdBytes = smallFileThresholdBytes
        self.smallFileWorkers = smallFileWorkers
        self.smallFileFlushBatch = smallFileFlushBatch
        self.slabBytes = slabBytes
        self.pipelineVerification = pipelineVerification
    }

    public func applied(to p: IoTuningProfile) -> IoTuningProfile {
        var out = IoTuningProfile(
            slabBytes: min(slabBytes ?? p.slabBytes, 64 << 20),
            ringSlabCount: p.ringSlabCount,
            smallFileThresholdBytes: min(smallFileThresholdBytes ?? p.smallFileThresholdBytes, Self.maxSmallFileThresholdBytes),
            largeFileUncached: p.largeFileUncached,
            useReadAhead: p.useReadAhead,
            usePreallocate: p.usePreallocate,
            smallFileWorkers: min(smallFileWorkers ?? p.smallFileWorkers, 16),
            smallFileFlushBatch: smallFileFlushBatch ?? p.smallFileFlushBatch,
            pipelineVerification: pipelineVerification ?? p.pipelineVerification
        )
        out.skipsVerification = p.skipsVerification
        return out
    }
}

extension BackupSyncPlan {
    /// How this plan's files are copied: tuned for the drive, with the user's overrides on top.
    public var tuning: IoTuningProfile {
        policy.tuning.applied(to: volumeProfile.tuningProfile(sourceWholeDiskID: sourceProfile.wholeDiskID))
    }
}

// MARK: - Page-Aligned Zero-Allocation Slab Pool

/// A reference-counted page-aligned raw memory slab managed by `AlignedSlabPool`.
/// Multiple concurrent consumers (target lanes + inline hasher) can read the same `SlabRef`
/// without copying; releasing the last reference returns the slab to the pool.
public final class SlabRef: @unchecked Sendable {
    public let pointer: UnsafeMutableRawPointer
    public let capacity: Int
    public var validLength: Int = 0
    public var fileOffset: UInt64 = 0

    private let pool: AlignedSlabPool
    private let lock = NSLock()
    private var refCount: Int = 1

    init(pointer: UnsafeMutableRawPointer, capacity: Int, pool: AlignedSlabPool) {
        self.pointer = pointer
        self.capacity = capacity
        self.pool = pool
    }

    public func retain() {
        lock.lock()
        refCount += 1
        lock.unlock()
    }

    public func release() {
        lock.lock()
        refCount -= 1
        let done = (refCount == 0)
        lock.unlock()
        if done {
            validLength = 0
            fileOffset = 0
            pool.recycle(self)
        }
    }

    func resetRefCount(_ count: Int = 1) {
        lock.lock()
        refCount = count
        lock.unlock()
    }
}

/// Fixed-budget pool of 16 KiB page-aligned raw slabs (`posix_memalign`) eliminating per-chunk
/// heap allocations on the large-file streaming hot path.
public final class AlignedSlabPool: @unchecked Sendable {
    public let slabBytes: Int
    public let slabCount: Int

    private let condition = NSCondition()
    private var freeList: [SlabRef] = []
    private var allPointers: [UnsafeMutableRawPointer] = []
    private var closed = false

    public init(slabBytes: Int, slabCount: Int) {
        self.slabBytes = max(slabBytes, 16_384)
        self.slabCount = max(slabCount, 1)
        let alignment = 16_384 // Apple Silicon page alignment
        for _ in 0..<self.slabCount {
            var ptr: UnsafeMutableRawPointer?
            let rc = posix_memalign(&ptr, alignment, self.slabBytes)
            guard rc == 0, let allocated = ptr else {
                fatalError("posix_memalign failed (\(rc)) for \(self.slabBytes) bytes")
            }
            allPointers.append(allocated)
            freeList.append(SlabRef(pointer: allocated, capacity: self.slabBytes, pool: self))
        }
    }

    deinit {
        for p in allPointers { free(p) }
    }

    /// Acquires a free slab (blocking with zero polling if all slabs are in flight).
    public func acquire(initialRefCount: Int = 1) -> SlabRef? {
        condition.lock()
        defer { condition.unlock() }
        while freeList.isEmpty && !closed {
            condition.wait()
        }
        guard !closed, let slab = freeList.popLast() else { return nil }
        slab.resetRefCount(initialRefCount)
        return slab
    }

    fileprivate func recycle(_ slab: SlabRef) {
        condition.lock()
        if !closed {
            freeList.append(slab)
            condition.signal()
        }
        condition.unlock()
    }

    public func close() {
        condition.lock()
        closed = true
        freeList.removeAll()
        condition.broadcast()
        condition.unlock()
    }
}

// MARK: - 10 Hz EWMA Throughput Telemetry

/// Aggregates raw byte/file progress counters from concurrent I/O workers and emits smooth
/// 10 Hz EWMA throughput (`bytesPerSecond`) + ETA snapshots without overwhelming the main actor.
public final class ThroughputEstimator: @unchecked Sendable {
    public static let verifyingPhase = "Verifying files"

    private let destinationID: String
    private let volumeName: String
    private let filesTotal: Int
    private let bytesTotal: UInt64
    private let alpha: Double = 0.25
    private let slowDrive: @Sendable () -> SlowDrive?
    private let onSnapshot: @Sendable (BackupSyncProgress) -> Void

    private let lock = NSLock()
    private var bytesDone: UInt64 = 0
    private var filesDone: Int = 0
    private var phase: String = "Copying files"
    private var currentFile: String?
    private var lastSampledBytes: UInt64 = 0
    private var lastSampledAt = Date()
    private var ewmaBytesPerSecond: Double?
    /// (time, bytes done) about once a second. While the drive is slow this reaches back 5 minutes, to average
    /// over its bursts; before that only as far as the stretch that marked it slow, so the first estimate
    /// isn't inflated by the fast part of the copy.
    private var history: [(at: Date, bytes: UInt64)] = []
    /// The time left as last worked out. It changes only every `timeLeftInterval`, so it can be read.
    private var timeLeft: (seconds: Double, at: Date, slow: Bool)?
    private var firstBytesAt: Date?
    static let timeLeftInterval: TimeInterval = 10
    /// The first few seconds are too uneven to judge from.
    static let timeLeftDelay: TimeInterval = 3
    private var timer: DispatchSourceTimer?

    public init(
        destinationID: String,
        volumeName: String,
        filesTotal: Int,
        bytesTotal: UInt64,
        slowDrive: @escaping @Sendable () -> SlowDrive? = { nil },
        onSnapshot: @escaping @Sendable (BackupSyncProgress) -> Void
    ) {
        self.destinationID = destinationID
        self.volumeName = volumeName
        self.filesTotal = filesTotal
        self.bytesTotal = bytesTotal
        self.slowDrive = slowDrive
        self.onSnapshot = onSnapshot
    }

    public func start() {
        lock.lock()
        guard timer == nil else { lock.unlock(); return }
        lastSampledAt = Date()
        let q = DispatchQueue(label: "com.paritycapture.parity.telemetry", qos: .utility)
        let t = DispatchSource.makeTimerSource(queue: q)
        t.schedule(deadline: .now() + .milliseconds(100), repeating: .milliseconds(100))
        t.setEventHandler { [weak self] in self?.tick() }
        timer = t
        lock.unlock()
        t.resume()
    }

    public func stop(emitFinal: Bool = true) {
        lock.lock()
        let t = timer
        timer = nil
        lock.unlock()
        t?.cancel()
        if emitFinal { tick() }
    }

    public func addBytes(_ delta: UInt64) {
        lock.lock()
        bytesDone &+= delta
        lock.unlock()
    }

    public func addFiles(_ delta: Int = 1) {
        lock.lock()
        filesDone += delta
        lock.unlock()
    }

    public func setPhase(_ newPhase: String, file: String? = nil) {
        lock.lock()
        phase = newPhase
        currentFile = file
        lock.unlock()
    }

    public func tick() { tick(now: Date()) }

    func tick(now: Date) {
        let slow = slowDrive()
        lock.lock()
        let dt = now.timeIntervalSince(lastSampledAt)
        let curBytes = bytesDone
        let curFiles = filesDone
        let curPhase = phase
        let curFile = currentFile
        if dt >= 0.05 {
            let delta = curBytes >= lastSampledBytes ? curBytes - lastSampledBytes : 0
            let instantRate = Double(delta) / dt
            if let prev = ewmaBytesPerSecond {
                ewmaBytesPerSecond = alpha * instantRate + (1.0 - alpha) * prev
            } else if delta > 0 {
                ewmaBytesPerSecond = instantRate
            }
            lastSampledBytes = curBytes
            lastSampledAt = now
        }
        if history.last.map({ now.timeIntervalSince($0.at) >= 1 }) ?? true { history.append((now, curBytes)) }
        let reach = slow == nil ? WriteSpeed.slowSeconds : 300
        history.removeAll { now.timeIntervalSince($0.at) > reach }
        var steady: Double?
        if let first = history.first, now.timeIntervalSince(first.at) >= 1 {
            steady = Double(curBytes - min(curBytes, first.bytes)) / now.timeIntervalSince(first.at)
        }
        // A drive with a full cache swings between bursts and near-stalls.
        let rate = slow == nil ? ewmaBytesPerSecond : steady ?? ewmaBytesPerSecond
        let isVerifyingTail = (curPhase == Self.verifyingPhase) || (bytesTotal > 0 && curBytes >= bytesTotal)
        let reportedRate: Double? = isVerifyingTail ? nil : rate

        if firstBytesAt == nil, curBytes > 0 { firstBytesAt = now }
        if isVerifyingTail || bytesTotal <= curBytes {
            timeLeft = nil
        } else if let began = firstBytesAt, now.timeIntervalSince(began) >= Self.timeLeftDelay,
                  timeLeft.map({ now.timeIntervalSince($0.at) >= Self.timeLeftInterval || $0.slow != (slow != nil) }) ?? true {
            timeLeft = steady.flatMap { $0 > 1024 ? (Double(bytesTotal - curBytes) / $0, now, slow != nil) : nil }
        }
        let eta = timeLeft?.seconds
        lock.unlock()

        onSnapshot(BackupSyncProgress(
            destinationID: destinationID,
            volumeName: volumeName,
            phase: curPhase,
            filesDone: curFiles,
            filesTotal: filesTotal,
            bytesDone: curBytes,
            bytesTotal: bytesTotal,
            currentFile: curFile,
            bytesPerSecond: reportedRate,
            estimatedSecondsRemaining: eta,
            slowDrive: isVerifyingTail ? nil : slow
        ))
    }
}

// MARK: - Low-Level POSIX Performance Helpers

enum PosixIOHints {
    /// Advisory preallocation of contiguous (or non-contiguous fallback) blocks on local filesystems before slab 0.
    /// Unsupported filesystems (`ENOTSUP`, `EOPNOTSUPP`, `EINVAL`) return cleanly so regular writes proceed;
    /// space and I/O errors (`ENOSPC`, `EIO`, `ENXIO`, `EDQUOT`, etc.) throw immediately.
    static func preallocate(fd: Int32, byteCount: UInt64) throws {
        guard byteCount > 0 else { return }
        var store = fstore_t(
            fst_flags: UInt32(F_ALLOCATECONTIG | F_ALLOCATEALL),
            fst_posmode: F_PEOFPOSMODE,
            fst_offset: 0,
            fst_length: off_t(byteCount),
            fst_bytesalloc: 0
        )
        if fcntl(fd, F_PREALLOCATE, &store) == 0 { return }
        // On APFS, F_ALLOCATECONTIG returns ENOSPC when contiguous extents are fragmented;
        // always fall back to non-contiguous F_ALLOCATEALL before treating space/I/O errors as fatal.
        store.fst_flags = UInt32(F_ALLOCATEALL)
        if fcntl(fd, F_PREALLOCATE, &store) != 0 {
            let err = errno
            if err == ENOTSUP || err == EOPNOTSUPP || err == EINVAL { return }
            throw ParityError.io("Preallocate space", err)
        }
    }

    /// Issues an asynchronous DMA read-ahead hint for the next slab on local filesystems.
    static func adviseRead(fd: Int32, offset: UInt64, length: Int) {
        guard length > 0 else { return }
        var radv = radvisory(ra_offset: off_t(offset), ra_count: Int32(min(length, Int(Int32.max))))
        _ = fcntl(fd, F_RDADVISE, &radv)
    }

    /// Attempts a same-volume APFS copy-on-write clone into `stagingPath`.
    /// Returns `true` if cloned; `false` if unsupported (`EXDEV`, `ENOTSUP`, `EOPNOTSUPP`) so caller falls back.
    static func tryClone(from srcPath: String, to stagingPath: String) -> Bool {
        unlink(stagingPath)
        if clonefile(srcPath, stagingPath, UInt32(CLONE_NOFOLLOW)) == 0 {
            return true
        }
        return false
    }

    /// Drops `fd`'s pages from the unified buffer cache so the next read comes from the device.
    /// `F_NOCACHE` alone does not do this: reads of pages that are already resident (every file we
    /// just wrote through the cache) are still served from RAM. `msync(MS_INVALIDATE)` on a shared
    /// mapping evicts them (the same technique `vmtouch -e` uses on macOS). Call only after the
    /// file's dirty pages have been pushed with `flushDescriptor`.
    @discardableResult
    static func evictFromCache(fd: Int32, size: UInt64) -> Bool {
        guard size > 0, size <= UInt64(Int.max) else { return true }
        let len = Int(size)
        guard let map = mmap(nil, len, PROT_READ, MAP_SHARED, fd, 0), map != MAP_FAILED else { return false }
        defer { munmap(map, len) }
        return msync(map, len, MS_INVALIDATE) == 0
    }

    enum FlushOutcome: Sendable {
        /// The filesystem accepted a flush.
        case flushed
        /// The filesystem doesn't support any flush we can ask for, so durability is unconfirmed.
        case unsupported
    }

    /// Flushes a file's data to the device. Throws on a real failure; returns `.unsupported`, rather
    /// than pretending to succeed, when the filesystem can't be asked (some network and third-party
    /// filesystems answer ENOTSUP or EINVAL to every flush).
    @discardableResult
    static func flushDescriptor(_ fd: Int32, strict: Bool) throws -> FlushOutcome {
        if strict && fcntl(fd, F_FULLFSYNC) == 0 { return .flushed }
        if fcntl(fd, F_BARRIERFSYNC) == 0 { return .flushed }
        if fsync(fd) == 0 { return .flushed }
        let err = errno
        if err == ENOTSUP || err == EINVAL { return .unsupported }
        throw ParityError.io("Flush file", err)
    }

    /// Explicitly sets or clears Darwin throttled disk I/O policy (`IOPOL_THROTTLE` vs `IOPOL_DEFAULT`)
    /// on the calling thread, allowing an in-flight background pass to restore full I/O priority
    /// immediately when shooting pauses.
    static func setThreadThrottledIO(_ enabled: Bool) {
        _ = setiopolicy_np(IOPOL_TYPE_DISK, IOPOL_SCOPE_THREAD, enabled ? IOPOL_THROTTLE : IOPOL_DEFAULT)
    }

    /// Runs `body` with thread-scoped Darwin throttled disk I/O policy (`IOPOL_THROTTLE`) so macOS
    /// schedules background backup reads/writes strictly behind interactive tethering I/O.
    static func withThrottledIOPolicy<T>(_ enabled: Bool, _ body: () throws -> T) rethrows -> T {
        guard enabled else { return try body() }
        let previous = getiopolicy_np(IOPOL_TYPE_DISK, IOPOL_SCOPE_THREAD)
        _ = setiopolicy_np(IOPOL_TYPE_DISK, IOPOL_SCOPE_THREAD, IOPOL_THROTTLE)
        defer {
            if previous >= 0 {
                _ = setiopolicy_np(IOPOL_TYPE_DISK, IOPOL_SCOPE_THREAD, previous)
            }
        }
        return try body()
    }
}

/// Thread-safe byte-rate pacer shared across file reads, writes, and checksum read-back during a
/// throttled background backup pass so total disk I/O stays within its configured budget (~20%).
/// Can be disabled dynamically when shooting pauses so an in-flight pass returns to normal speed.
public final class IOBandwidthLimiter: @unchecked Sendable {
    public let bytesPerSecond: UInt64
    private let lock = NSLock()
    private var enabled: Bool
    private var nextAllowedNs: UInt64 = 0
    private var pacedBytes: UInt64 = 0

    public init(bytesPerSecond: UInt64, enabled: Bool = true) {
        self.bytesPerSecond = max(1, bytesPerSecond)
        self.enabled = enabled
    }

    public var isEnabled: Bool {
        lock.lock()
        defer { lock.unlock() }
        return enabled
    }

    /// Enables or disables pacing dynamically (e.g. lifting the throttle when shooting pauses).
    public func setEnabled(_ flag: Bool) {
        lock.lock()
        enabled = flag
        if !flag { nextAllowedNs = 0 }
        lock.unlock()
    }

    /// Total bytes accounted through this limiter while enabled (copy I/O + checksum read-back).
    public var totalPacedBytes: UInt64 {
        lock.lock()
        defer { lock.unlock() }
        return pacedBytes
    }

    /// Recommended ~20% disk I/O budget for a background backup pass given the source volume profile.
    public static func recommendedBytesPerSecond(for sourceProfile: BackupVolumeProfile, policy: BackupSyncPolicy) -> UInt64 {
        if let override = policy.backgroundBandwidthBytesPerSecond, override > 0 {
            return override
        }
        if !sourceProfile.isLocal || sourceProfile.isRotational {
            return 20 << 20 // 20 MiB/s (~20% of HDD or gigabit/SMB share)
        }
        return 80 << 20 // 80 MiB/s (gentle ~20% ceiling for local SSDs alongside tethering)
    }

    /// Consumes `bytes` from the pacing budget and sleeps interruptibly until the budget allows.
    /// Returns `false` if cancelled via `gate` or `shouldStop` while waiting.
    @discardableResult
    public func consume(_ bytes: UInt64, gate: ExecutionGate? = nil, shouldStop: (() -> Bool)? = nil) -> Bool {
        guard bytes > 0 else { return true }
        let targetNs: UInt64
        lock.lock()
        guard enabled else {
            lock.unlock()
            return true
        }
        pacedBytes &+= bytes
        let nowNs = DispatchTime.now().uptimeNanoseconds
        let durationNs = UInt64((Double(bytes) * 1_000_000_000.0) / Double(bytesPerSecond))
        let base = max(nowNs, nextAllowedNs)
        targetNs = base &+ durationNs
        nextAllowedNs = targetNs
        lock.unlock()

        while true {
            if let gate, gate.isCancelled { return false }
            if shouldStop?() == true { return false }
            if !isEnabled { return true }
            let cur = DispatchTime.now().uptimeNanoseconds
            if cur >= targetNs { return true }
            let remSec = min(0.025, Double(targetNs - cur) / 1_000_000_000.0)
            if let gate {
                if !gate.sleepInterruptible(remSec) { return false }
            } else {
                Thread.sleep(forTimeInterval: remSec)
            }
        }
    }
}

// MARK: - Pipelined 1.5x Read-Back Verifier

/// Bounded background verifier that runs uncached read-back checksum verification, metadata application,
/// atomic `rename(2)`, and deferred locking flags for file `N` concurrently while the main writer
/// streams file `N+1` from the primary drive.
final class PipelinedVerifier: @unchecked Sendable {
    struct PendingCommit: @unchecked Sendable {
        var item: BackupSyncPlan.CopyItem
        var tmpURL: URL
        var expectedHash: UInt64
        var copiedBytes: UInt64
        var resumeModeWasZeroReread: Bool
        var resumeModeWasStride: Bool
        /// Source modification time captured from the descriptor the bytes were read through.
        /// Stamped onto the backup instead of re-reading the source at commit time, so an edit that
        /// lands after the read leaves the backup visibly older (and recopied next pass) rather than
        /// carrying the new mtime over stale content.
        var sourceMtime: Double?
        /// Exact source stamp (size, mtime, ctime) captured from the descriptor the bytes were read through.
        var sourceStamp: FileStamp? = nil
        /// When true (additive-only passes while other changes are held), never overwrite a file
        /// that unexpectedly exists at `destinationURL` by commit time.
        var refuseOverwrite: Bool = false
        /// Optional bandwidth limiter shared with copy streaming so checksum read-back counts toward
        /// the same ~20% background I/O limit.
        var bandwidthLimiter: IOBandwidthLimiter? = nil
        /// Apply thread-scoped `IOPOL_THROTTLE` during verification reads and metadata commits.
        var throttledIO: Bool = false
        var gate: ExecutionGate? = nil
        var shouldStop: (@Sendable () -> Bool)? = nil
        /// Archives the existing file at `destinationURL` before replacing it, returning the archive URL if moved.
        var archiveExisting: @Sendable (URL) throws -> URL?
    }

    struct CompletedCommit: Sendable {
        var item: BackupSyncPlan.CopyItem
        var hash: UInt64
        var copiedBytes: UInt64
        var backupMtime: Double
        var sourceStamp: FileStamp?
        var datesPreserved: Bool
        var metadataDegraded: Bool
        /// The destination filesystem couldn't be asked to flush the staged file.
        var flushUnconfirmed: Bool = false
        var resumeModeWasZeroReread: Bool
        var resumeModeWasStride: Bool
    }

    private let maxInFlight: Int
    private let profile: BackupVolumeProfile
    private let tuning: IoTuningProfile
    private let destinationID: String
    private let store: IndexStore?
    private let onComplete: (@Sendable (CompletedCommit) -> Void)?
    private let condition = NSCondition()
    private var pendingJobs: [PendingCommit] = []
    private var workerStarted = false
    private var finishing = false
    private var workerDone = false
    private var completed: [CompletedCommit] = []
    private var errors: [(BackupSyncPlan.CopyItem, Error)] = []

    init(
        maxInFlight: Int = 2,
        profile: BackupVolumeProfile,
        tuning: IoTuningProfile,
        destinationID: String,
        store: IndexStore?,
        onComplete: (@Sendable (CompletedCommit) -> Void)? = nil
    ) {
        self.maxInFlight = max(maxInFlight, 1)
        self.profile = profile
        self.tuning = tuning
        self.destinationID = destinationID
        self.store = store
        self.onComplete = onComplete
    }

    /// Submits a flushed staging file for verification and atomic commit. Blocks with bounded backpressure
    /// if `maxInFlight` verification jobs are already queued. Runs on a dedicated OS `Thread` when async so
    /// verification can never starve or deadlock Swift Concurrency's cooperative thread pool.
    func submit(_ job: PendingCommit, synchronous: Bool) {
        if synchronous {
            let outcome = Self.verifyAndCommit(job, profile: profile, tuning: tuning, destinationID: destinationID, store: store)
            record(job.item, outcome)
            return
        }
        condition.lock()
        if !workerStarted {
            workerStarted = true
            let thread = Thread { [self] in
                runWorkerLoop()
            }
            thread.name = "com.paritycapture.parity.verify"
            // Same priority as the copying thread that feeds it. macOS throttles disk I/O by priority, so a
            // lower one here starved read-back whenever this sync's own writes were in flight (45 MB/s
            // against 519 MB/s on a USB SSD), which then stalled the copy behind it.
            thread.qualityOfService = Self.currentQualityOfService
            thread.start()
        }
        while pendingJobs.count >= maxInFlight {
            condition.wait()
        }
        pendingJobs.append(job)
        condition.signal()
        condition.unlock()
    }

    static var currentQualityOfService: QualityOfService {
        switch qos_class_self() {
        case QOS_CLASS_USER_INTERACTIVE: return .userInteractive
        case QOS_CLASS_USER_INITIATED: return .userInitiated
        case QOS_CLASS_UTILITY: return .utility
        case QOS_CLASS_BACKGROUND: return .background
        default: return .default
        }
    }

    private func runWorkerLoop() {
        while true {
            condition.lock()
            while pendingJobs.isEmpty && !finishing {
                condition.wait()
            }
            if pendingJobs.isEmpty && finishing {
                workerDone = true
                condition.broadcast()
                condition.unlock()
                return
            }
            let job = pendingJobs.removeFirst()
            condition.signal()
            condition.unlock()

            let outcome = Self.verifyAndCommit(job, profile: profile, tuning: tuning, destinationID: destinationID, store: store)
            record(job.item, outcome)
        }
    }

    func waitAll() -> (completed: [CompletedCommit], errors: [(BackupSyncPlan.CopyItem, Error)]) {
        condition.lock()
        finishing = true
        condition.broadcast()
        while workerStarted && !workerDone {
            condition.wait()
        }
        let result = (completed, errors)
        condition.unlock()
        return result
    }

    private func record(_ item: BackupSyncPlan.CopyItem, _ outcome: Result<CompletedCommit, Error>) {
        var committed: CompletedCommit?
        condition.lock()
        switch outcome {
        case .success(let c):
            completed.append(c)
            committed = c
        case .failure(let e):
            errors.append((item, e))
        }
        condition.unlock()
        if let c = committed {
            onComplete?(c)
        }
    }

    static func verifyAndCommit(
        _ job: PendingCommit,
        profile: BackupVolumeProfile,
        tuning: IoTuningProfile,
        destinationID: String,
        store: IndexStore?
    ) -> Result<CompletedCommit, Error> {
        let fm = FileManager.default
        let item = job.item
        let tmpURL = job.tmpURL
        do {
            // 1. Push the staging file's dirty pages to the device (the only flush a staged file gets; it
            //    orders the data before the rename even when the benchmark skips verification), evict them
            //    from the buffer cache, then read it back uncached BEFORE rename so the hash reflects what
            //    the drive actually stored.
            let syncFD = open(tmpURL.path, O_RDONLY | O_NOFOLLOW)
            guard syncFD >= 0 else { throw ParityError.io("Open staged \(item.relativePath)", errno) }
            let flushOutcome: PosixIOHints.FlushOutcome
            do {
                flushOutcome = try PosixIOHints.flushDescriptor(syncFD, strict: false)
            } catch {
                close(syncFD)
                throw error
            }
            // Backstop: the staged file must be exactly the planned size. A short read hashed into
            // `expectedHash` would otherwise verify against itself and commit a truncated copy.
            var stagedStat = stat()
            guard fstat(syncFD, &stagedStat) == 0, UInt64(max(0, stagedStat.st_size)) == item.sourceSize else {
                close(syncFD)
                unlink(tmpURL.path)
                store?.removeBackupPartial(destinationID: destinationID, relativePath: item.relativePath)
                throw ParityError.verification("Staged copy of \(item.relativePath) is not the planned size")
            }
            if !tuning.skipsVerification {
                PosixIOHints.evictFromCache(fd: syncFD, size: item.sourceSize)
            }
            close(syncFD)

            if !tuning.skipsVerification {
                let currentlyThrottled = job.throttledIO && (job.bandwidthLimiter?.isEnabled ?? true)
                let verifyChunkSize = currentlyThrottled ? min(tuning.slabBytes, 1 << 20) : tuning.slabBytes
                let stopCheck: (() -> Bool)? = (job.gate != nil || job.shouldStop != nil) ? {
                    (job.gate?.isCancelled == true) || (job.shouldStop?() == true)
                } : nil
                let actualHash = try PosixIOHints.withThrottledIOPolicy(currentlyThrottled) {
                    try XXHash64.hashFile(
                        tmpURL,
                        noCache: true,
                        readAhead: tuning.useReadAhead,
                        chunkSize: verifyChunkSize,
                        shouldStop: stopCheck,
                        onChunk: job.bandwidthLimiter.map { limiter in
                            { count in
                                limiter.consume(UInt64(count), gate: job.gate, shouldStop: job.shouldStop)
                            }
                        }
                    )
                }
                guard actualHash == job.expectedHash else {
                    unlink(tmpURL.path)
                    store?.removeBackupPartial(destinationID: destinationID, relativePath: item.relativePath)
                    throw ParityError.verification("Checksum mismatch copying \(item.relativePath)")
                }

                if item.isCR3 {
                    let ins = try CR3Inspector.inspect(url: tmpURL, noCache: true)
                    guard ins.health == .intact else {
                        unlink(tmpURL.path)
                        store?.removeBackupPartial(destinationID: destinationID, relativePath: item.relativePath)
                        throw ParityError.verification("Copied CR3 \(item.relativePath) failed integrity check")
                    }
                }
            }

            // 2. Apply xattrs, timestamps, and non-locking permissions BEFORE atomic rename.
            let deferredMeta = AttributePreserver.applyBeforeCommit(
                from: item.sourceURL,
                to: tmpURL,
                profile: profile,
                overrideMtime: job.sourceMtime
            )

            // 3. Archive previous copy before replacing if any file exists at destinationURL
            //    (including a file created after planning when `isOverwrite` was false).
            var archivedOriginalURL: URL?
            if fm.fileExists(atPath: item.destinationURL.path) {
                if job.refuseOverwrite {
                    unlink(tmpURL.path)
                    throw ParityError.verification("Skipped \(item.relativePath): a file already exists on the backup while overwrites are held for review")
                }
                var existingStat = stat()
                if lstat(item.destinationURL.path, &existingStat) == 0 && (existingStat.st_flags & UInt32(UF_IMMUTABLE | UF_APPEND)) != 0 {
                    _ = chflags(item.destinationURL.path, existingStat.st_flags & ~UInt32(UF_IMMUTABLE | UF_APPEND))
                }
                archivedOriginalURL = try job.archiveExisting(item.destinationURL)
            }

            // 4. Atomic commit via rename(2). If rename fails after archiving the prior copy, restore it.
            guard rename(tmpURL.path, item.destinationURL.path) == 0 else {
                let err = errno
                unlink(tmpURL.path)
                if let archived = archivedOriginalURL, fm.fileExists(atPath: archived.path), !fm.fileExists(atPath: item.destinationURL.path) {
                    try? fm.moveItem(at: archived, to: item.destinationURL)
                }
                throw ParityError.io("Commit \(item.relativePath)", err)
            }
            store?.removeBackupPartial(destinationID: destinationID, relativePath: item.relativePath)

            // 5. Apply deferred locking attributes strictly AFTER commit.
            let postCommitDegraded = AttributePreserver.applyAfterCommit(to: item.destinationURL, deferred: deferredMeta)

            let finalMtime = (try? fm.attributesOfItem(atPath: item.destinationURL.path)[.modificationDate] as? Date)?.timeIntervalSince1970 ?? item.sourceMtime
            return .success(CompletedCommit(
                item: item,
                hash: job.expectedHash,
                copiedBytes: job.copiedBytes,
                backupMtime: finalMtime,
                sourceStamp: job.sourceStamp,
                datesPreserved: deferredMeta.datesPreserved,
                metadataDegraded: deferredMeta.metadataDegraded || postCommitDegraded,
                flushUnconfirmed: flushOutcome == .unsupported,
                resumeModeWasZeroReread: job.resumeModeWasZeroReread,
                resumeModeWasStride: job.resumeModeWasStride
            ))
        } catch {
            // A uniquely named scratch file is never reused, so don't leave it behind. A resumable
            // `.parity-part` stays: the next run truncates or resumes it under the same name.
            if tmpURL.lastPathComponent.hasSuffix(".parity-tmp") { unlink(tmpURL.path) }
            return .failure(error)
        }
    }
}

// MARK: - Overlapped Large-File Read

/// Running hash and stride-checkpoint state for one large-file stream, advanced chunk by chunk.
struct LargeReadState: Sendable {
    var hasher: XXHash64
    var strideIndex: Int
    var strideStart: UInt64
    var strideProgress: UInt64
    var strideHasher: XXHash64
    var strideAligned: Bool

    /// Hashes `count` bytes at `buf` and appends a checkpoint for every whole stride they complete.
    /// `strideSize == 0` turns checkpoints off (non-resumable copies).
    mutating func consume(
        _ buf: UnsafeRawPointer, _ count: Int, strideSize: UInt64, relativePath: String,
        into strides: inout [BackupStrideRecord]
    ) {
        hasher.update(UnsafeRawBufferPointer(start: buf, count: count))
        guard strideSize > 0 else { return }
        var pos = 0
        while pos < count {
            let take = min(count - pos, Int(strideSize - strideProgress))
            if strideAligned {
                strideHasher.update(UnsafeRawBufferPointer(start: buf + pos, count: take))
            }
            strideProgress &+= UInt64(take)
            pos += take
            if strideProgress == strideSize {
                if strideAligned {
                    strides.append(BackupStrideRecord(
                        relativePath: relativePath,
                        strideIndex: strideIndex,
                        strideOffset: strideStart,
                        strideLength: strideSize,
                        xxh64: strideHasher.digest().hex16
                    ))
                }
                strideIndex += 1
                strideStart &+= strideSize
                strideProgress = 0
                strideHasher = XXHash64()
                strideAligned = true
            }
        }
    }
}

/// Reads a large source file ahead of the writer on its own thread, hashing each chunk into a slab
/// from the shared ring. The writer takes chunks in order with `next()` and adopts each chunk's state
/// only after writing it. `requestStop()` ends the burst after the chunk being read; chunks still queued
/// are handed over for the writer to release unwritten, so the partial file always matches the last
/// state the writer adopted.
final class LargeReadBurst: @unchecked Sendable {
    struct Chunk {
        let slab: SlabRef
        let count: Int
        /// Hash and stride state after this chunk's bytes.
        let stateAfter: LargeReadState
        /// Strides this chunk completed; record them only after the chunk is written.
        let strides: [BackupStrideRecord]
    }

    private let fd: Int32
    private let startOffset: UInt64
    private let size: UInt64
    private let chunkSize: Int
    private let startState: LargeReadState
    private let strideSize: UInt64
    private let relativePath: String
    private let readAhead: Bool
    private let pool: AlignedSlabPool
    private let sourceName: String
    private let throttledIO: Bool
    private let limiter: IOBandwidthLimiter?

    private let condition = NSCondition()
    private var queue: [Chunk] = []
    private var finished = false
    private var stopRequested = false
    private let done = DispatchSemaphore(value: 0)

    private(set) var readError: Error?
    private(set) var reachedEOF = false
    private(set) var poolClosed = false

    init(fd: Int32, from offset: UInt64, size: UInt64, chunkSize: Int, state: LargeReadState,
         strideSize: UInt64, relativePath: String, readAhead: Bool, pool: AlignedSlabPool,
         sourceName: String, throttledIO: Bool = false, limiter: IOBandwidthLimiter? = nil) {
        self.fd = fd
        self.startOffset = offset
        self.size = size
        self.chunkSize = chunkSize
        self.startState = state
        self.strideSize = strideSize
        self.relativePath = relativePath
        self.readAhead = readAhead
        self.pool = pool
        self.sourceName = sourceName
        self.throttledIO = throttledIO
        self.limiter = limiter
    }

    /// Runs the reader on a dedicated thread, never Swift Concurrency's cooperative pool.
    func start() {
        let activeThrottle = throttledIO && (limiter?.isEnabled ?? true)
        let thread = Thread { [self] in
            PosixIOHints.withThrottledIOPolicy(activeThrottle) {
                run()
            }
            done.signal()
        }
        thread.qualityOfService = activeThrottle ? .background : .userInitiated
        thread.start()
    }

    func requestStop() {
        condition.lock()
        stopRequested = true
        condition.broadcast()
        condition.unlock()
    }

    /// The next chunk in file order, or nil once the reader has finished and the queue is empty.
    func next() -> Chunk? {
        condition.lock()
        defer { condition.unlock() }
        while queue.isEmpty && !finished { condition.wait() }
        return queue.isEmpty ? nil : queue.removeFirst()
    }

    /// Waits for the reader thread to exit. Call after `next()` has returned nil.
    func join() { done.wait() }

    private var isStopRequested: Bool {
        condition.lock(); defer { condition.unlock() }
        return stopRequested
    }

    private func finish(_ update: (LargeReadBurst) -> Void) {
        condition.lock()
        update(self)
        finished = true
        condition.broadcast()
        condition.unlock()
    }

    private func run() {
        var state = startState
        var offset = startOffset
        while offset < size {
            if isStopRequested { break }
            guard let slab = pool.acquire(initialRefCount: 1) else {
                finish { $0.poolClosed = true }
                return
            }
            if isStopRequested { slab.release(); break }

            let toRead = Int(min(UInt64(chunkSize), size - offset))
            if readAhead && offset + UInt64(toRead) < size {
                PosixIOHints.adviseRead(fd: fd, offset: offset + UInt64(toRead), length: chunkSize)
            }
            var got = 0
            var failure: Int32 = 0
            while got < toRead {
                let r = pread(fd, slab.pointer + got, toRead - got, off_t(offset) + off_t(got))
                if r < 0 {
                    if errno == EINTR { continue }
                    failure = errno
                    break
                }
                if r == 0 { break }
                got += r
            }
            if failure != 0 {
                slab.release()
                let error = ParityError.sourceIO("Read \(sourceName)", failure)
                finish { $0.readError = error }
                return
            }
            if got == 0 {
                slab.release()
                finish { $0.reachedEOF = true }
                return
            }

            var strides: [BackupStrideRecord] = []
            state.consume(slab.pointer, got, strideSize: strideSize, relativePath: relativePath, into: &strides)

            condition.lock()
            queue.append(Chunk(slab: slab, count: got, stateAfter: state, strides: strides))
            condition.broadcast()
            condition.unlock()
            offset &+= UInt64(got)
        }
        finish { _ in }
    }
}

/// Runs jobs one at a time, in submission order, on a dedicated thread at the submitter's priority.
/// `submit` blocks while `maxQueued` jobs are already waiting, so the producer stays at most that many
/// jobs (plus the one running) ahead.
final class SerialJobThread: @unchecked Sendable {
    private let name: String
    private let maxQueued: Int
    private let condition = NSCondition()
    private var jobs: [() -> Void] = []
    private var started = false
    private var finishing = false
    private var done = false

    init(name: String, maxQueued: Int) {
        self.name = name
        self.maxQueued = max(maxQueued, 1)
    }

    func submit(_ job: @escaping () -> Void) {
        condition.lock()
        // After `waitAll()` the worker has exited (or is about to), so run late jobs here rather than
        // queueing them where nothing would ever pick them up.
        if finishing {
            condition.unlock()
            job()
            return
        }
        if !started {
            started = true
            let thread = Thread { [self] in runLoop() }
            thread.name = name
            thread.qualityOfService = PipelinedVerifier.currentQualityOfService
            thread.start()
        }
        while jobs.count >= maxQueued { condition.wait() }
        jobs.append(job)
        condition.broadcast()
        condition.unlock()
    }

    /// Waits until every submitted job has run. Jobs submitted afterwards run on the caller's thread.
    func waitAll() {
        condition.lock()
        finishing = true
        condition.broadcast()
        while started && !done { condition.wait() }
        condition.unlock()
    }

    private func runLoop() {
        while true {
            condition.lock()
            while jobs.isEmpty && !finishing { condition.wait() }
            if jobs.isEmpty {
                done = true
                condition.broadcast()
                condition.unlock()
                return
            }
            let job = jobs.removeFirst()
            condition.broadcast()
            condition.unlock()
            job()
        }
    }
}
