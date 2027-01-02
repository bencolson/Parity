import Foundation
import SQLite3

public enum ResolutionAction: String, Codable, Sendable {
    case repaired, recovered, skipped, acknowledged, verified, deletedFromCard
    /// Card was wiped before verification; the operator chose to stop asking for it.
    case waived
}

/// Result of comparing a session file with its backup copy, valid while neither file changes.
///
/// Both modification and status-change (`ctime`) times are recorded. A tool can rewrite a file and put
/// its modification date back, but it can't restore `ctime`: any write, rename or attribute change moves it.
/// Records without ctimes (written before they were tracked) are never treated as current.
public struct BackupHashRecord: Sendable, Hashable {
    public var primaryMtime: Double
    public var backupMtime: Double
    public var primaryCtime: Double?
    public var backupCtime: Double?
    public var at: Date
    public var matched: Bool
    /// Last known-good xxHash64 hex digest when primary and backup matched (or were copied/verified).
    /// Preserved across subsequent mismatches so self-healing knows which side diverged.
    public var xxh64: String?

    public init(primaryMtime: Double, backupMtime: Double, primaryCtime: Double? = nil, backupCtime: Double? = nil,
                at: Date, matched: Bool = true, xxh64: String? = nil) {
        self.primaryMtime = primaryMtime; self.backupMtime = backupMtime
        self.primaryCtime = primaryCtime; self.backupCtime = backupCtime
        self.at = at; self.matched = matched; self.xxh64 = xxh64
    }

    /// Record for a pair whose current state is `primary` and `backup`.
    public init(primary: FileStamp, backup: FileStamp, at: Date, matched: Bool, xxh64: String? = nil) {
        self.init(primaryMtime: primary.mtime, backupMtime: backup.mtime, primaryCtime: primary.ctime,
                  backupCtime: backup.ctime, at: at, matched: matched, xxh64: xxh64)
    }

    /// True while neither file has changed since this comparison was made.
    public func isCurrent(primary: FileStamp, backup: FileStamp) -> Bool {
        guard let primaryCtime, let backupCtime else { return false }
        return FileStamp.same(primaryMtime, primary.mtime) && FileStamp.same(backupMtime, backup.mtime)
            && FileStamp.same(primaryCtime, primary.ctime) && FileStamp.same(backupCtime, backup.ctime)
    }
}

/// Size and timestamps of a file from `lstat(2)`.
public struct FileStamp: Sendable, Hashable {
    public var size: UInt64
    public var mtime: Double
    public var ctime: Double

    public init(size: UInt64, mtime: Double, ctime: Double) {
        self.size = size; self.mtime = mtime; self.ctime = ctime
    }

    /// Stamp of a regular file, or nil if it's missing or not a regular file.
    public static func of(_ url: URL) -> FileStamp? {
        var st = stat()
        guard lstat(url.path, &st) == 0, (st.st_mode & S_IFMT) == S_IFREG else { return nil }
        return FileStamp(
            size: UInt64(st.st_size),
            mtime: Double(st.st_mtimespec.tv_sec) + Double(st.st_mtimespec.tv_nsec) / 1e9,
            ctime: Double(st.st_ctimespec.tv_sec) + Double(st.st_ctimespec.tv_nsec) / 1e9)
    }

    /// Timestamps compared at millisecond precision (URL resource values and `stat` round differently).
    static func same(_ a: Double, _ b: Double) -> Bool { abs(a - b) < 0.001 }
}

/// Last known synced state of a relative path on a backup destination, used for rename/move detection
/// of non-CR3 files and incremental sync state across relaunches.
public struct BackupManifestRecord: Sendable, Hashable {
    public var relativePath: String
    public var size: UInt64
    public var mtime: Double
    public var xxh64: String?
    public var primaryInode: UInt64?
    public var frameKey: String?

    public init(relativePath: String, size: UInt64, mtime: Double, xxh64: String? = nil,
                primaryInode: UInt64? = nil, frameKey: String? = nil) {
        self.relativePath = relativePath; self.size = size; self.mtime = mtime
        self.xxh64 = xxh64; self.primaryInode = primaryInode; self.frameKey = frameKey
    }
}

/// Saved checkpoint of an interrupted large-file transfer (`<dir>/.<name>.parity-part`), allowing
/// instant zero-reread resume after a clean pause (`cleanFlush == true`) or stride-verified recovery
/// after an unexpected crash or power loss (`cleanFlush == false`).
public struct BackupPartialRecord: Sendable, Hashable {
    public var relativePath: String
    public var sourceSize: UInt64
    public var sourceMtime: Double
    /// Source status-change time (`ctime`) when the checkpoint was written, catching same-size
    /// same-mtime edits before resuming. Nil on legacy checkpoints written before this was tracked.
    public var sourceCtime: Double?
    public var bytesWritten: UInt64
    public var prefixXXH64: String
    /// True when the staging descriptor was flushed cleanly before pausing.
    public var cleanFlush: Bool
    /// Serialized `XXHash64` streaming state at `bytesWritten` for instant zero-reread resume.
    public var hashState: Data?
    /// `XXHash64` hex digest of the final 64 KiB boundary ending at `bytesWritten`.
    public var tailXXH64: String?

    public init(relativePath: String, sourceSize: UInt64, sourceMtime: Double,
                sourceCtime: Double? = nil,
                bytesWritten: UInt64, prefixXXH64: String,
                cleanFlush: Bool = false, hashState: Data? = nil, tailXXH64: String? = nil) {
        self.relativePath = relativePath; self.sourceSize = sourceSize; self.sourceMtime = sourceMtime
        self.sourceCtime = sourceCtime
        self.bytesWritten = bytesWritten; self.prefixXXH64 = prefixXXH64
        self.cleanFlush = cleanFlush; self.hashState = hashState; self.tailXXH64 = tailXXH64
    }
}

/// Lightweight per-stride digest recorded during streaming of large files so crash recovery
/// can verify contiguous prefixes up to the last intact stride without mid-file `fsync`.
public struct BackupStrideRecord: Sendable, Hashable {
    public var relativePath: String
    public var strideIndex: Int
    public var strideOffset: UInt64
    public var strideLength: UInt64
    public var xxh64: String

    public init(relativePath: String, strideIndex: Int, strideOffset: UInt64, strideLength: UInt64, xxh64: String) {
        self.relativePath = relativePath; self.strideIndex = strideIndex
        self.strideOffset = strideOffset; self.strideLength = strideLength; self.xxh64 = xxh64
    }
}

public struct Resolution: Codable, Sendable, Hashable {
    public var frameKey: String
    public var action: ResolutionAction
    public var detail: String?
    public var at: Date

    public init(frameKey: String, action: ResolutionAction, detail: String? = nil, at: Date = Date()) {
        self.frameKey = frameKey; self.action = action; self.detail = detail; self.at = at
    }
}

/// Persistent local state, stored outside any synced folder
/// (~/Library/Application Support/Parity/parity.sqlite).
///
/// - file_cache: (path, size, mtime) → inspection, so rescans of a multi-day project are near-instant.
/// - card_frames: every frame key seen on a scanned card (drives the "cards seen" timeline).
/// - resolutions: repaired / recovered / skipped / verified decisions per frame.
/// - pending_purges: Capture One preview caches to clear once Capture One quits.
/// - backup_hashes: xxHash64 comparison of each frame's session and backup copies (match or mismatch),
///   with both files' modification times so a later change invalidates the result.
/// - drive_speeds: each backup drive's best sustained write speed per day.
public final class IndexStore: @unchecked Sendable {
    private var db: OpaquePointer?
    private let lock = NSLock()
    private var fileCache: [String: (size: UInt64, mtime: Double, inspection: Inspection, seen: Double)] = [:]
    /// Cache hits whose `seen` stamp is over a day old; written back in one transaction by `flushTouches()`.
    private var pendingTouches: [String] = []
    /// In-memory mirrors of `card_frames` and `resolutions`, so the 20 s refresh never queries SQLite.
    private var seenKeys = Set<String>()
    private var resolutionCache: [String: Set<ResolutionAction>] = [:]
    private var backupHashCache: [String: [String: BackupHashRecord]] = [:]
    private var backupFileCheckCache: [String: [String: BackupHashRecord]] = [:]
    private var backupVerifiedVersionCache: [String: Set<String>] = [:]
    private var clockDismissalCache: [String: [String: Double]] = [:]
    private var cardCheckExemptionCache = Set<String>()
    private var backupManifestCache: [String: [String: BackupManifestRecord]] = [:]
    private var backupPartialCache: [String: [String: BackupPartialRecord]] = [:]
    private var backupStrideCache: [String: [String: [BackupStrideRecord]]] = [:]
    private let now: () -> Date

    /// File cache entries not seen in a scan for this long are dropped at launch.
    public static let fileCacheRetention: TimeInterval = 30 * 86_400
    private static let touchInterval: TimeInterval = 86_400
    private static let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)

    public static var defaultDirectory: URL {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        return base.appendingPathComponent("Parity", isDirectory: true)
    }

    public init(directory: URL = IndexStore.defaultDirectory, now: @escaping () -> Date = Date.init) throws {
        self.now = now
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let path = directory.appendingPathComponent("parity.sqlite").path
        guard sqlite3_open(path, &db) == SQLITE_OK else { throw ParityError.io("Open index database", EIO) }
        sqlite3_busy_timeout(db, 5000)
        try exec("""
            PRAGMA journal_mode=WAL;
            CREATE TABLE IF NOT EXISTS file_cache(path TEXT PRIMARY KEY, size INTEGER, mtime REAL, inspection BLOB);
            CREATE TABLE IF NOT EXISTS cards(card_id TEXT PRIMARY KEY, name TEXT, bodies TEXT, first_frame TEXT, last_frame TEXT, last_scanned REAL);
            CREATE TABLE IF NOT EXISTS card_frames(card_id TEXT, frame_key TEXT, PRIMARY KEY(card_id, frame_key));
            CREATE INDEX IF NOT EXISTS card_frames_key ON card_frames(frame_key);
            CREATE TABLE IF NOT EXISTS resolutions(frame_key TEXT, action TEXT, detail TEXT, at REAL, PRIMARY KEY(frame_key, action));
            CREATE TABLE IF NOT EXISTS pending_purges(path TEXT PRIMARY KEY, at REAL);
            CREATE TABLE IF NOT EXISTS backup_hashes(dest_id TEXT, frame_key TEXT, primary_mtime REAL, backup_mtime REAL, at REAL, matched INTEGER, primary_ctime REAL, backup_ctime REAL, xxh64 TEXT, PRIMARY KEY(dest_id, frame_key));
            CREATE TABLE IF NOT EXISTS clock_dismissals(session_id TEXT, body TEXT, offset REAL, at REAL, PRIMARY KEY(session_id, body));
            CREATE TABLE IF NOT EXISTS card_check_exemptions(session_id TEXT PRIMARY KEY, at REAL);
            CREATE TABLE IF NOT EXISTS backup_file_checks(dest_id TEXT, rel_path TEXT, primary_mtime REAL, backup_mtime REAL, primary_ctime REAL, backup_ctime REAL, at REAL, matched INTEGER, xxh64 TEXT, PRIMARY KEY(dest_id, rel_path));
            CREATE TABLE IF NOT EXISTS backup_verified_versions(dest_id TEXT, xxh64 TEXT, at REAL, PRIMARY KEY(dest_id, xxh64));
            CREATE TABLE IF NOT EXISTS backup_manifest(dest_id TEXT, rel_path TEXT, size INTEGER, mtime REAL, xxh64 TEXT, primary_inode INTEGER, frame_key TEXT, PRIMARY KEY(dest_id, rel_path));
            CREATE TABLE IF NOT EXISTS backup_partials(dest_id TEXT, rel_path TEXT, source_size INTEGER, source_mtime REAL, bytes_written INTEGER, prefix_xxh64 TEXT, clean_flush INTEGER DEFAULT 0, hash_state BLOB, tail_xxh64 TEXT, PRIMARY KEY(dest_id, rel_path));
            CREATE TABLE IF NOT EXISTS backup_strides(dest_id TEXT, rel_path TEXT, stride_index INTEGER, stride_offset INTEGER, stride_len INTEGER, stride_xxh64 TEXT, PRIMARY KEY(dest_id, rel_path, stride_index));
            CREATE TABLE IF NOT EXISTS drive_speeds(drive_id TEXT, day INTEGER, speed INTEGER, PRIMARY KEY(drive_id, day));
            """)
        try migrate()
        pruneFileCache()
        loadFileCache()
        loadSeenKeys()
        loadResolutions()
        loadBackupHashes()
        loadBackupFileChecks()
        loadBackupVerifiedVersions()
        loadClockDismissals()
        loadCardCheckExemptions()
        loadBackupManifest()
        loadBackupPartials()
        loadBackupStrides()
    }

    /// Migrates existing databases forward cleanly (adding `file_cache.seen` and `backup_partials` columns).
    private func migrate() throws {
        var hasSeen = false
        query("PRAGMA table_info(file_cache)") { s in
            if let n = sqlite3_column_text(s, 1), String(cString: n) == "seen" { hasSeen = true }
        }
        if !hasSeen {
            try exec("ALTER TABLE file_cache ADD COLUMN seen REAL")
            run("UPDATE file_cache SET seen=?", [.real(now().timeIntervalSince1970)])
        }

        var partialCols = Set<String>()
        query("PRAGMA table_info(backup_partials)") { s in
            if let n = sqlite3_column_text(s, 1) { partialCols.insert(String(cString: n)) }
        }
        if !partialCols.contains("clean_flush") {
            try exec("ALTER TABLE backup_partials ADD COLUMN clean_flush INTEGER DEFAULT 0")
        }
        if !partialCols.contains("hash_state") {
            try exec("ALTER TABLE backup_partials ADD COLUMN hash_state BLOB")
        }
        if !partialCols.contains("tail_xxh64") {
            try exec("ALTER TABLE backup_partials ADD COLUMN tail_xxh64 TEXT")
        }
        if !partialCols.contains("source_ctime") {
            try exec("ALTER TABLE backup_partials ADD COLUMN source_ctime REAL")
        }

        // Status-change times and known-good checksums on checksum records.
        var hashCols = Set<String>()
        query("PRAGMA table_info(backup_hashes)") { s in
            if let n = sqlite3_column_text(s, 1) { hashCols.insert(String(cString: n)) }
        }
        if !hashCols.contains("primary_ctime") {
            try exec("ALTER TABLE backup_hashes ADD COLUMN primary_ctime REAL")
        }
        if !hashCols.contains("backup_ctime") {
            try exec("ALTER TABLE backup_hashes ADD COLUMN backup_ctime REAL")
        }
        if !hashCols.contains("xxh64") {
            try exec("ALTER TABLE backup_hashes ADD COLUMN xxh64 TEXT")
        }

        var fileCheckCols = Set<String>()
        query("PRAGMA table_info(backup_file_checks)") { s in
            if let n = sqlite3_column_text(s, 1) { fileCheckCols.insert(String(cString: n)) }
        }
        if !fileCheckCols.contains("xxh64") {
            try exec("ALTER TABLE backup_file_checks ADD COLUMN xxh64 TEXT")
        }
    }

    private func pruneFileCache() {
        run("DELETE FROM file_cache WHERE seen < ?", [.real(now().timeIntervalSince1970 - Self.fileCacheRetention)])
    }

    deinit { sqlite3_close(db) }

    // MARK: backup drive speeds

    /// Days of backups each drive's usual speed is drawn from.
    private static let speedDays: Int64 = 5

    /// Keeps the best speed (MB/s) of each day, so backups that ran with a full cache don't count against it.
    public func recordWriteSpeed(driveID: String, _ speed: Int) {
        guard speed > 0 else { return }
        lock.lock(); defer { lock.unlock() }
        run("INSERT INTO drive_speeds VALUES(?,?,?) ON CONFLICT(drive_id, day) DO UPDATE SET speed=max(speed, excluded.speed)",
            [.text(driveID), .int(Int64(now().timeIntervalSince1970 / 86_400)), .int(Int64(speed))])
        run("DELETE FROM drive_speeds WHERE drive_id=? AND day NOT IN (SELECT day FROM drive_speeds WHERE drive_id=? ORDER BY day DESC LIMIT ?)",
            [.text(driveID), .text(driveID), .int(Self.speedDays)])
    }

    /// The drive's normal write speed (MB/s): the median of its last days' best, so one slow day doesn't lower
    /// it, while a lasting change such as a slower cable is accepted after a few days.
    public func usualWriteSpeed(driveID: String) -> Int? {
        lock.lock(); defer { lock.unlock() }
        var speeds: [Int] = []
        query("SELECT speed FROM drive_speeds WHERE drive_id=? ORDER BY speed", [.text(driveID)]) { speeds.append(Int(sqlite3_column_int64($0, 0))) }
        return speeds.isEmpty ? nil : speeds[speeds.count / 2]
    }

    // MARK: file cache

    public func cachedInspection(path: String, size: UInt64, mtime: Double) -> Inspection? {
        lock.lock(); defer { lock.unlock() }
        guard let c = fileCache[path], c.size == size, c.mtime == mtime else { return nil }
        let t = now().timeIntervalSince1970
        if t - c.seen > Self.touchInterval {
            fileCache[path]?.seen = t
            pendingTouches.append(path)
        }
        return c.inspection
    }

    /// Persists the `seen` stamps of cache hits collected since the last flush (at most once a day per file).
    public func flushTouches() {
        lock.lock(); defer { lock.unlock() }
        guard !pendingTouches.isEmpty else { return }
        let t = now().timeIntervalSince1970
        let ok = inTransaction {
            for p in pendingTouches {
                if !run("UPDATE file_cache SET seen=? WHERE path=?", [.real(t), .text(p)]) { return false }
            }
            return true
        }
        if ok { pendingTouches.removeAll() }
    }

    public var fileCacheCount: Int {
        lock.lock(); defer { lock.unlock() }
        return fileCache.count
    }

    public func storeInspections(_ items: [(path: String, size: UInt64, mtime: Double, inspection: Inspection)]) {
        guard !items.isEmpty else { return }
        lock.lock(); defer { lock.unlock() }
        let enc = JSONEncoder()
        let t = now().timeIntervalSince1970
        let ok = inTransaction {
            for i in items {
                guard let blob = try? enc.encode(i.inspection) else { continue }
                if !run("INSERT OR REPLACE INTO file_cache(path, size, mtime, inspection, seen) VALUES(?,?,?,?,?)",
                        [.text(i.path), .int(Int64(i.size)), .real(i.mtime), .blob(blob), .real(t)]) { return false }
            }
            return true
        }
        if ok {
            for i in items { fileCache[i.path] = (i.size, i.mtime, i.inspection, t) }
        }
    }

    private func loadFileCache() {
        let dec = JSONDecoder()
        query("SELECT path, size, mtime, inspection, seen FROM file_cache") { s in
            guard let p = sqlite3_column_text(s, 0), let b = sqlite3_column_blob(s, 3) else { return }
            let data = Data(bytes: b, count: Int(sqlite3_column_bytes(s, 3)))
            guard let ins = try? dec.decode(Inspection.self, from: data) else { return }
            fileCache[String(cString: p)] = (UInt64(sqlite3_column_int64(s, 1)), sqlite3_column_double(s, 2), ins, sqlite3_column_double(s, 4))
        }
    }

    private func loadSeenKeys() {
        query("SELECT DISTINCT frame_key FROM card_frames") { s in
            if let p = sqlite3_column_text(s, 0) { seenKeys.insert(String(cString: p)) }
        }
    }

    private func loadResolutions() {
        query("SELECT frame_key, action FROM resolutions") { s in
            guard let k = sqlite3_column_text(s, 0), let a = sqlite3_column_text(s, 1),
                  let action = ResolutionAction(rawValue: String(cString: a)) else { return }
            resolutionCache[String(cString: k), default: []].insert(action)
        }
    }

    // MARK: cards

    public func recordCardScan(cardID: String, name: String, bodies: [String], frameKeys: [String]) {
        lock.lock(); defer { lock.unlock() }
        let sorted = frameKeys.sorted()
        let ok = inTransaction {
            guard run("INSERT OR REPLACE INTO cards VALUES(?,?,?,?,?,?)",
                      [.text(cardID), .text(name), .text(bodies.joined(separator: ",")),
                       .text(sorted.first ?? ""), .text(sorted.last ?? ""), .real(Date().timeIntervalSince1970)]) else { return false }
            for k in frameKeys {
                if !run("INSERT OR IGNORE INTO card_frames VALUES(?,?)", [.text(cardID), .text(k)]) { return false }
            }
            return true
        }
        if ok { seenKeys.formUnion(frameKeys) }
    }

    public func seenFrameKeys() -> Set<String> {
        lock.lock(); defer { lock.unlock() }
        return seenKeys
    }

    // MARK: resolutions

    public func setResolution(_ r: Resolution) {
        lock.lock(); defer { lock.unlock() }
        if run("INSERT OR REPLACE INTO resolutions VALUES(?,?,?,?)",
               [.text(r.frameKey), .text(r.action.rawValue), r.detail.map { .text($0) } ?? .null, .real(r.at.timeIntervalSince1970)]) {
            resolutionCache[r.frameKey, default: []].insert(r.action)
        }
    }

    public func removeResolution(frameKey: String, action: ResolutionAction) {
        lock.lock(); defer { lock.unlock() }
        if run("DELETE FROM resolutions WHERE frame_key=? AND action=?", [.text(frameKey), .text(action.rawValue)]) {
            resolutionCache[frameKey]?.remove(action)
            if resolutionCache[frameKey]?.isEmpty == true { resolutionCache[frameKey] = nil }
        }
    }

    /// Frame keys whose verification was skipped because their card was wiped.
    public func waivedFrameKeys() -> Set<String> {
        lock.lock(); defer { lock.unlock() }
        return Set(resolutionCache.compactMap { $0.value.contains(.waived) ? $0.key : nil })
    }

    public func setResolutions(_ rs: [Resolution]) {
        lock.lock(); defer { lock.unlock() }
        let ok = inTransaction {
            for r in rs {
                if !run("INSERT OR REPLACE INTO resolutions VALUES(?,?,?,?)",
                        [.text(r.frameKey), .text(r.action.rawValue), r.detail.map { .text($0) } ?? .null, .real(r.at.timeIntervalSince1970)]) { return false }
            }
            return true
        }
        if ok {
            for r in rs { resolutionCache[r.frameKey, default: []].insert(r.action) }
        }
    }

    public func removeResolutions(action: ResolutionAction) {
        lock.lock(); defer { lock.unlock() }
        if run("DELETE FROM resolutions WHERE action=?", [.text(action.rawValue)]) {
            for k in Array(resolutionCache.keys) {
                resolutionCache[k]?.remove(action)
                if resolutionCache[k]?.isEmpty == true { resolutionCache[k] = nil }
            }
        }
    }

    public func resolutions() -> [String: Set<ResolutionAction>] {
        lock.lock(); defer { lock.unlock() }
        return resolutionCache
    }

    // MARK: clock notice dismissals

    private func loadClockDismissals() {
        query("SELECT session_id, body, offset FROM clock_dismissals") { s in
            guard let sid = sqlite3_column_text(s, 0), let b = sqlite3_column_text(s, 1) else { return }
            clockDismissalCache[String(cString: sid), default: [:]][String(cString: b)] = sqlite3_column_double(s, 2)
        }
    }

    /// Offsets at which each body's clock notice was dismissed in any of `sessionIDs`, by body.
    public func clockDismissals(sessionIDs: [String]) -> [String: Double] {
        lock.lock(); defer { lock.unlock() }
        var out: [String: Double] = [:]
        for id in sessionIDs { out.merge(clockDismissalCache[id] ?? [:]) { _, new in new } }
        return out
    }

    /// Hides `body`'s clock notice in each of `sessionIDs` while its offset stays near `offset`.
    public func dismissClockNotice(body: String, offset: Double, sessionIDs: [String]) {
        lock.lock(); defer { lock.unlock() }
        let t = now().timeIntervalSince1970
        for id in sessionIDs {
            if run("INSERT OR REPLACE INTO clock_dismissals VALUES(?,?,?,?)", [.text(id), .text(body), .real(offset), .real(t)]) {
                clockDismissalCache[id, default: [:]][body] = offset
            }
        }
    }

    /// Shows every dismissed clock notice in `sessionIDs` again.
    public func restoreClockNotices(sessionIDs: [String]) {
        lock.lock(); defer { lock.unlock() }
        for id in sessionIDs {
            if run("DELETE FROM clock_dismissals WHERE session_id=?", [.text(id)]) {
                clockDismissalCache[id] = nil
            }
        }
    }

    // MARK: card verification per session

    private func loadCardCheckExemptions() {
        query("SELECT session_id FROM card_check_exemptions") { s in
            if let id = sqlite3_column_text(s, 0) { cardCheckExemptionCache.insert(String(cString: id)) }
        }
    }

    /// Sessions whose frames aren't checked against memory cards.
    public func cardCheckExemptSessions() -> Set<String> {
        lock.lock(); defer { lock.unlock() }
        return cardCheckExemptionCache
    }

    public func setCardChecksSkipped(_ skipped: Bool, sessionIDs: [String]) {
        lock.lock(); defer { lock.unlock() }
        let t = now().timeIntervalSince1970
        for id in sessionIDs {
            if skipped {
                if run("INSERT OR REPLACE INTO card_check_exemptions VALUES(?,?)", [.text(id), .real(t)]) {
                    cardCheckExemptionCache.insert(id)
                }
            } else {
                if run("DELETE FROM card_check_exemptions WHERE session_id=?", [.text(id)]) {
                    cardCheckExemptionCache.remove(id)
                }
            }
        }
    }

    // MARK: backup checksums

    private func loadBackupHashes() {
        query("SELECT dest_id, frame_key, primary_mtime, backup_mtime, at, matched, primary_ctime, backup_ctime, xxh64 FROM backup_hashes") { s in
            guard let d = sqlite3_column_text(s, 0), let k = sqlite3_column_text(s, 1) else { return }
            backupHashCache[String(cString: d), default: [:]][String(cString: k)] = Self.hashRecord(s, from: 2)
        }
    }

    private func loadBackupFileChecks() {
        query("SELECT dest_id, rel_path, primary_mtime, backup_mtime, at, matched, primary_ctime, backup_ctime, xxh64 FROM backup_file_checks") { s in
            guard let d = sqlite3_column_text(s, 0), let k = sqlite3_column_text(s, 1) else { return }
            backupFileCheckCache[String(cString: d), default: [:]][String(cString: k)] = Self.hashRecord(s, from: 2)
        }
    }

    /// Reads `primary_mtime, backup_mtime, at, matched, primary_ctime, backup_ctime, xxh64` starting at column `i`.
    private static func hashRecord(_ s: OpaquePointer, from i: Int32) -> BackupHashRecord {
        func optionalDouble(_ c: Int32) -> Double? {
            sqlite3_column_type(s, c) == SQLITE_NULL ? nil : sqlite3_column_double(s, c)
        }
        let xxh64 = sqlite3_column_text(s, i + 6).map { String(cString: $0) }
        return BackupHashRecord(
            primaryMtime: sqlite3_column_double(s, i), backupMtime: sqlite3_column_double(s, i + 1),
            primaryCtime: optionalDouble(i + 4), backupCtime: optionalDouble(i + 5),
            at: Date(timeIntervalSince1970: sqlite3_column_double(s, i + 2)), matched: sqlite3_column_int(s, i + 3) != 0,
            xxh64: xxh64)
    }

    private static func hashRecordValues(_ r: BackupHashRecord) -> [Bind] {
        [.real(r.primaryMtime), .real(r.backupMtime), .real(r.at.timeIntervalSince1970), .int(r.matched ? 1 : 0),
         r.primaryCtime.map { .real($0) } ?? .null, r.backupCtime.map { .real($0) } ?? .null,
         r.xxh64.map { .text($0) } ?? .null]
    }

    /// Stored checksum comparisons of CR3 frames on one backup destination, by frame key.
    public func backupHashes(destinationID: String) -> [String: BackupHashRecord] {
        lock.lock(); defer { lock.unlock() }
        return backupHashCache[destinationID] ?? [:]
    }

    public func recordBackupHashes(destinationID: String, _ records: [String: BackupHashRecord]) {
        guard !records.isEmpty else { return }
        lock.lock(); defer { lock.unlock() }
        let ok = inTransaction {
            for (k, r) in records {
                if !run("INSERT OR REPLACE INTO backup_hashes(dest_id, frame_key, primary_mtime, backup_mtime, at, matched, primary_ctime, backup_ctime, xxh64) VALUES(?,?,?,?,?,?,?,?,?)",
                        [.text(destinationID), .text(k)] + Self.hashRecordValues(r)) { return false }
                if r.matched, let hex = r.xxh64 {
                    if !run("INSERT OR REPLACE INTO backup_verified_versions(dest_id, xxh64, at) VALUES(?,?,?)",
                            [.text(destinationID), .text(hex), .real(r.at.timeIntervalSince1970)]) { return false }
                }
            }
            return true
        }
        if ok {
            for (k, r) in records {
                backupHashCache[destinationID, default: [:]][k] = r
                if r.matched, let hex = r.xxh64 {
                    backupVerifiedVersionCache[destinationID, default: []].insert(hex)
                }
            }
        }
    }

    /// Stored checksum comparisons of every other session file (video, sidecars, exports) on one
    /// backup destination, by relative path.
    public func backupFileChecks(destinationID: String) -> [String: BackupHashRecord] {
        lock.lock(); defer { lock.unlock() }
        return backupFileCheckCache[destinationID] ?? [:]
    }

    public func recordBackupFileChecks(destinationID: String, _ records: [String: BackupHashRecord]) {
        guard !records.isEmpty else { return }
        lock.lock(); defer { lock.unlock() }
        let ok = inTransaction {
            for (k, r) in records {
                if !run("INSERT OR REPLACE INTO backup_file_checks(dest_id, rel_path, primary_mtime, backup_mtime, at, matched, primary_ctime, backup_ctime, xxh64) VALUES(?,?,?,?,?,?,?,?,?)",
                        [.text(destinationID), .text(k)] + Self.hashRecordValues(r)) { return false }
                if r.matched, let hex = r.xxh64 {
                    if !run("INSERT OR REPLACE INTO backup_verified_versions(dest_id, xxh64, at) VALUES(?,?,?)",
                            [.text(destinationID), .text(hex), .real(r.at.timeIntervalSince1970)]) { return false }
                }
            }
            return true
        }
        if ok {
            for (k, r) in records {
                backupFileCheckCache[destinationID, default: [:]][k] = r
                if r.matched, let hex = r.xxh64 {
                    backupVerifiedVersionCache[destinationID, default: []].insert(hex)
                }
            }
        }
    }

    private func loadBackupVerifiedVersions() {
        query("SELECT dest_id, xxh64 FROM backup_verified_versions") { s in
            guard let d = sqlite3_column_text(s, 0), let h = sqlite3_column_text(s, 1) else { return }
            backupVerifiedVersionCache[String(cString: d), default: []].insert(String(cString: h))
        }
    }

    /// True when `destinationID` has recorded a checksum-verified (`matched == true`) copy whose
    /// exact content hash matches `xxh64` — either live in `backup_hashes`/`backup_file_checks`
    /// or previously verified and retained in its `_Parity` archive. Works even when the drive is
    /// currently disconnected.
    public func hasVerifiedHash(destinationID: String, xxh64: String) -> Bool {
        lock.lock(); defer { lock.unlock() }
        if backupVerifiedVersionCache[destinationID]?.contains(xxh64) == true { return true }
        if backupHashCache[destinationID]?.values.contains(where: { $0.matched && $0.xxh64 == xxh64 }) == true {
            return true
        }
        if backupFileCheckCache[destinationID]?.values.contains(where: { $0.matched && $0.xxh64 == xxh64 }) == true {
            return true
        }
        return false
    }

    public func removeBackupHashes(destinationID: String) {
        lock.lock(); defer { lock.unlock() }
        let ok = inTransaction {
            run("DELETE FROM backup_hashes WHERE dest_id=?", [.text(destinationID)])
                && run("DELETE FROM backup_file_checks WHERE dest_id=?", [.text(destinationID)])
                && run("DELETE FROM backup_verified_versions WHERE dest_id=?", [.text(destinationID)])
                && run("DELETE FROM backup_manifest WHERE dest_id=?", [.text(destinationID)])
                && run("DELETE FROM backup_partials WHERE dest_id=?", [.text(destinationID)])
                && run("DELETE FROM backup_strides WHERE dest_id=?", [.text(destinationID)])
        }
        if ok {
            backupHashCache[destinationID] = nil
            backupFileCheckCache[destinationID] = nil
            backupVerifiedVersionCache[destinationID] = nil
            backupManifestCache[destinationID] = nil
            backupPartialCache[destinationID] = nil
            backupStrideCache[destinationID] = nil
        }
    }

    // MARK: backup sync manifest & resumable partials

    private func loadBackupManifest() {
        query("SELECT dest_id, rel_path, size, mtime, xxh64, primary_inode, frame_key FROM backup_manifest") { s in
            guard let d = sqlite3_column_text(s, 0), let p = sqlite3_column_text(s, 1) else { return }
            let destID = String(cString: d)
            let relPath = String(cString: p)
            let size = UInt64(max(0, sqlite3_column_int64(s, 2)))
            let mtime = sqlite3_column_double(s, 3)
            let xxh64 = sqlite3_column_text(s, 4).map { String(cString: $0) }
            let inode: UInt64? = sqlite3_column_type(s, 5) == SQLITE_NULL ? nil : UInt64(bitPattern: sqlite3_column_int64(s, 5))
            let frameKey = sqlite3_column_text(s, 6).map { String(cString: $0) }
            backupManifestCache[destID, default: [:]][relPath] = BackupManifestRecord(
                relativePath: relPath, size: size, mtime: mtime, xxh64: xxh64, primaryInode: inode, frameKey: frameKey)
        }
    }

    public func backupManifest(destinationID: String) -> [String: BackupManifestRecord] {
        lock.lock(); defer { lock.unlock() }
        return backupManifestCache[destinationID] ?? [:]
    }

    public func recordBackupManifest(destinationID: String, _ records: [BackupManifestRecord]) {
        guard !records.isEmpty else { return }
        lock.lock(); defer { lock.unlock() }
        let ok = inTransaction {
            for r in records {
                if !run("INSERT OR REPLACE INTO backup_manifest VALUES(?,?,?,?,?,?,?)", [
                    .text(destinationID),
                    .text(r.relativePath),
                    .int(Int64(r.size)),
                    .real(r.mtime),
                    r.xxh64.map { .text($0) } ?? .null,
                    r.primaryInode.map { .int(Int64(bitPattern: $0)) } ?? .null,
                    r.frameKey.map { .text($0) } ?? .null,
                ]) { return false }
            }
            return true
        }
        if ok {
            for r in records { backupManifestCache[destinationID, default: [:]][r.relativePath] = r }
        }
    }

    public func removeBackupManifestEntries(destinationID: String, relativePaths: [String]) {
        guard !relativePaths.isEmpty else { return }
        lock.lock(); defer { lock.unlock() }
        let ok = inTransaction {
            for p in relativePaths {
                if !run("DELETE FROM backup_manifest WHERE dest_id=? AND rel_path=?", [.text(destinationID), .text(p)]) { return false }
            }
            return true
        }
        if ok {
            for p in relativePaths { backupManifestCache[destinationID]?[p] = nil }
        }
    }

    private func loadBackupPartials() {
        query("SELECT dest_id, rel_path, source_size, source_mtime, bytes_written, prefix_xxh64, clean_flush, hash_state, tail_xxh64, source_ctime FROM backup_partials") { s in
            guard let d = sqlite3_column_text(s, 0), let p = sqlite3_column_text(s, 1),
                  let h = sqlite3_column_text(s, 5) else { return }
            let destID = String(cString: d)
            let relPath = String(cString: p)
            let cleanFlush = sqlite3_column_int(s, 6) != 0
            var hashState: Data?
            if let blob = sqlite3_column_blob(s, 7) {
                let len = Int(sqlite3_column_bytes(s, 7))
                if len > 0 { hashState = Data(bytes: blob, count: len) }
            }
            let tail = sqlite3_column_text(s, 8).map { String(cString: $0) }
            let ctime: Double? = sqlite3_column_type(s, 9) == SQLITE_NULL ? nil : sqlite3_column_double(s, 9)
            backupPartialCache[destID, default: [:]][relPath] = BackupPartialRecord(
                relativePath: relPath,
                sourceSize: UInt64(max(0, sqlite3_column_int64(s, 2))),
                sourceMtime: sqlite3_column_double(s, 3),
                sourceCtime: ctime,
                bytesWritten: UInt64(max(0, sqlite3_column_int64(s, 4))),
                prefixXXH64: String(cString: h),
                cleanFlush: cleanFlush,
                hashState: hashState,
                tailXXH64: tail
            )
        }
    }

    public func backupPartials(destinationID: String) -> [String: BackupPartialRecord] {
        lock.lock(); defer { lock.unlock() }
        return backupPartialCache[destinationID] ?? [:]
    }

    public func recordBackupPartial(destinationID: String, _ record: BackupPartialRecord) {
        lock.lock(); defer { lock.unlock() }
        let ok = run("INSERT OR REPLACE INTO backup_partials(dest_id, rel_path, source_size, source_mtime, bytes_written, prefix_xxh64, clean_flush, hash_state, tail_xxh64, source_ctime) VALUES(?,?,?,?,?,?,?,?,?,?)", [
            .text(destinationID),
            .text(record.relativePath),
            .int(Int64(record.sourceSize)),
            .real(record.sourceMtime),
            .int(Int64(record.bytesWritten)),
            .text(record.prefixXXH64),
            .int(record.cleanFlush ? 1 : 0),
            record.hashState.map { .blob($0) } ?? .null,
            record.tailXXH64.map { .text($0) } ?? .null,
            record.sourceCtime.map { .real($0) } ?? .null,
        ])
        if ok { backupPartialCache[destinationID, default: [:]][record.relativePath] = record }
    }

    public func removeBackupPartial(destinationID: String, relativePath: String) {
        lock.lock(); defer { lock.unlock() }
        let ok = inTransaction {
            run("DELETE FROM backup_partials WHERE dest_id=? AND rel_path=?", [.text(destinationID), .text(relativePath)])
                && run("DELETE FROM backup_strides WHERE dest_id=? AND rel_path=?", [.text(destinationID), .text(relativePath)])
        }
        if ok {
            backupPartialCache[destinationID]?[relativePath] = nil
            backupStrideCache[destinationID]?[relativePath] = nil
        }
    }

    private func loadBackupStrides() {
        query("SELECT dest_id, rel_path, stride_index, stride_offset, stride_len, stride_xxh64 FROM backup_strides ORDER BY stride_index ASC") { s in
            guard let d = sqlite3_column_text(s, 0), let p = sqlite3_column_text(s, 1),
                  let h = sqlite3_column_text(s, 5) else { return }
            let destID = String(cString: d)
            let relPath = String(cString: p)
            let rec = BackupStrideRecord(
                relativePath: relPath,
                strideIndex: Int(sqlite3_column_int64(s, 2)),
                strideOffset: UInt64(max(0, sqlite3_column_int64(s, 3))),
                strideLength: UInt64(max(0, sqlite3_column_int64(s, 4))),
                xxh64: String(cString: h)
            )
            backupStrideCache[destID, default: [:]][relPath, default: []].append(rec)
        }
    }

    public func backupStrides(destinationID: String, relativePath: String) -> [BackupStrideRecord] {
        lock.lock(); defer { lock.unlock() }
        return backupStrideCache[destinationID]?[relativePath] ?? []
    }

    public func recordBackupStride(destinationID: String, _ record: BackupStrideRecord) {
        lock.lock(); defer { lock.unlock() }
        guard run("INSERT OR REPLACE INTO backup_strides VALUES(?,?,?,?,?,?)", [
            .text(destinationID),
            .text(record.relativePath),
            .int(Int64(record.strideIndex)),
            .int(Int64(record.strideOffset)),
            .int(Int64(record.strideLength)),
            .text(record.xxh64),
        ]) else { return }
        var list = backupStrideCache[destinationID, default: [:]][record.relativePath, default: []]
        if let idx = list.firstIndex(where: { $0.strideIndex == record.strideIndex }) {
            list[idx] = record
        } else {
            let insertIdx = list.firstIndex(where: { $0.strideIndex > record.strideIndex }) ?? list.endIndex
            list.insert(record, at: insertIdx)
        }
        backupStrideCache[destinationID, default: [:]][record.relativePath] = list
    }

    public func removeBackupStrides(destinationID: String, relativePath: String) {
        lock.lock(); defer { lock.unlock() }
        if run("DELETE FROM backup_strides WHERE dest_id=? AND rel_path=?", [.text(destinationID), .text(relativePath)]) {
            backupStrideCache[destinationID]?[relativePath] = nil
        }
    }

    // MARK: pending preview purges

    public func addPendingPurges(_ paths: [String]) {
        lock.lock(); defer { lock.unlock() }
        let t = Date().timeIntervalSince1970
        inTransaction {
            for p in paths {
                if !run("INSERT OR REPLACE INTO pending_purges VALUES(?,?)", [.text(p), .real(t)]) { return false }
            }
            return true
        }
    }

    public func pendingPurges() -> [String] {
        lock.lock(); defer { lock.unlock() }
        var out: [String] = []
        query("SELECT path FROM pending_purges") { s in
            if let p = sqlite3_column_text(s, 0) { out.append(String(cString: p)) }
        }
        return out
    }

    public func clearPendingPurges(_ paths: [String]) {
        lock.lock(); defer { lock.unlock() }
        inTransaction {
            for p in paths {
                if !run("DELETE FROM pending_purges WHERE path=?", [.text(p)]) { return false }
            }
            return true
        }
    }

    // MARK: SQLite helpers (callers hold `lock`, except during init)

    private enum Bind { case text(String), int(Int64), real(Double), blob(Data), null }

    private func exec(_ sql: String) throws {
        lock.lock(); defer { lock.unlock() }
        try execLocked(sql)
    }

    private func execLocked(_ sql: String) throws {
        var err: UnsafeMutablePointer<CChar>?
        if sqlite3_exec(db, sql, nil, nil, &err) != SQLITE_OK {
            let msg = err.map { String(cString: $0) } ?? "sqlite error"
            sqlite3_free(err)
            throw ParityError.unsupported("Index database: \(msg)")
        }
    }

    private func prepare(_ sql: String, _ binds: [Bind]) -> OpaquePointer? {
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else { return nil }
        for (i, b) in binds.enumerated() {
            let idx = Int32(i + 1)
            switch b {
            case .text(let s): sqlite3_bind_text(stmt, idx, s, -1, Self.transient)
            case .int(let v): sqlite3_bind_int64(stmt, idx, v)
            case .real(let v): sqlite3_bind_double(stmt, idx, v)
            case .blob(let d): _ = d.withUnsafeBytes { sqlite3_bind_blob(stmt, idx, $0.baseAddress, Int32(d.count), Self.transient) }
            case .null: sqlite3_bind_null(stmt, idx)
            }
        }
        return stmt
    }

    @discardableResult
    private func run(_ sql: String, _ binds: [Bind]) -> Bool {
        guard let stmt = prepare(sql, binds) else { return false }
        let rc = sqlite3_step(stmt)
        sqlite3_finalize(stmt)
        return rc == SQLITE_DONE || rc == SQLITE_ROW
    }

    /// Executes `body` inside a SQLite transaction, rolling back cleanly if any statement or COMMIT fails
    /// so the connection can never be left stuck inside an uncommitted transaction.
    @discardableResult
    private func inTransaction(_ body: () -> Bool) -> Bool {
        guard (try? execLocked("BEGIN")) != nil else { return false }
        if body(), (try? execLocked("COMMIT")) != nil {
            return true
        }
        try? execLocked("ROLLBACK")
        return false
    }

    private func query(_ sql: String, _ binds: [Bind] = [], row: (OpaquePointer) -> Void) {
        guard let stmt = prepare(sql, binds) else { return }
        while sqlite3_step(stmt) == SQLITE_ROW { row(stmt) }
        sqlite3_finalize(stmt)
    }
}

/// Append-only JSONL audit trail of every byte Parity writes or deletes.
public final class AuditLog: @unchecked Sendable {
    public struct Entry: Codable, Sendable {
        public var at: Date
        public var action: String
        public var cardID: String?
        public var source: String?
        public var destination: String?
        public var frameKey: String?
        public var xxh64: String?
        public var note: String?
        /// Bytes written, where the operation copied data.
        public var bytes: UInt64?
        /// Finished backup runs only.
        public var writeSpeed: WriteSpeed?

        public init(at: Date = Date(), action: String, cardID: String? = nil, source: String? = nil,
                    destination: String? = nil, frameKey: String? = nil, xxh64: String? = nil, note: String? = nil,
                    bytes: UInt64? = nil, writeSpeed: WriteSpeed? = nil) {
            self.at = at; self.action = action; self.cardID = cardID; self.source = source
            self.destination = destination; self.frameKey = frameKey; self.xxh64 = xxh64; self.note = note
            self.bytes = bytes; self.writeSpeed = writeSpeed
        }
    }

    /// Machine-readable log, one JSON object per line.
    public let url: URL
    /// Daily human-readable logs (`TransferLog`) kept with the app's data.
    public let logsDirectory: URL?
    /// A second copy of the human-readable log, e.g. inside a backup drive's `_Parity` folder.
    public let mirrorLogsDirectory: URL?
    private let lock: NSLock

    public init(directory: URL = IndexStore.defaultDirectory, writesTransferLog: Bool = true) {
        url = directory.appendingPathComponent("audit.jsonl")
        logsDirectory = writesTransferLog ? directory.appendingPathComponent(TransferLog.folderName, isDirectory: true) : nil
        mirrorLogsDirectory = nil
        lock = NSLock()
    }

    private init(url: URL, logsDirectory: URL?, mirror: URL?, lock: NSLock) {
        self.url = url; self.logsDirectory = logsDirectory; self.mirrorLogsDirectory = mirror; self.lock = lock
    }

    /// The same log, also writing its human-readable lines under `directory` (nil: no mirror).
    public func mirrored(to directory: URL?) -> AuditLog {
        AuditLog(url: url, logsDirectory: logsDirectory, mirror: directory, lock: lock)
    }

    public func append(_ e: Entry) {
        lock.lock()
        let enc = JSONEncoder()
        enc.dateEncodingStrategy = .iso8601
        enc.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        if var line = try? enc.encode(e) {
            line.append(0x0A)
            if !FileManager.default.fileExists(atPath: url.path) {
                FileManager.default.createFile(atPath: url.path, contents: nil)
            }
            if let h = try? FileHandle(forWritingTo: url) {
                _ = try? h.seekToEnd()
                try? h.write(contentsOf: line)
                try? h.synchronize()
                try? h.close()
            }
        }
        lock.unlock()
        if let logsDirectory { TransferLog.write(e, to: logsDirectory) }
        if let mirrorLogsDirectory { TransferLog.write(e, to: mirrorLogsDirectory) }
    }
}
