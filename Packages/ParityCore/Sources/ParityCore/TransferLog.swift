import Foundation

/// Human-readable daily log of everything Parity writes: one plain-text line per operation in
/// `<root>/yyyy-MM-dd/Parity yyyy-MM-dd.log`. It is rendered from the same `AuditLog.Entry` values as
/// the machine-readable `audit.jsonl`, so the two never disagree.
public enum TransferLog {
    /// Folder holding the daily log folders, both in Application Support and inside `_Parity` on backups.
    public static let folderName = "Logs"

    /// Per-root locks so a stalled SMB/NAS mirror never blocks local log writes.
    private static let locksTableLock = NSLock()
    private nonisolated(unsafe) static var rootLocks: [String: NSLock] = [:]

    private static func lock(for root: URL) -> NSLock {
        let key = root.standardizedFileURL.path
        locksTableLock.lock(); defer { locksTableLock.unlock() }
        if let existing = rootLocks[key] { return existing }
        let created = NSLock()
        rootLocks[key] = created
        return created
    }

    private static let formatterLock = NSLock()
    private static let dayFormatter: DateFormatter = {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.dateFormat = "yyyy-MM-dd"
        return f
    }()

    /// `yyyy-MM-dd` in the Mac's time zone.
    public static func dayName(_ date: Date) -> String {
        formatterLock.lock(); defer { formatterLock.unlock() }
        dayFormatter.timeZone = .current
        return dayFormatter.string(from: date)
    }

    public static func fileURL(in root: URL, for date: Date) -> URL {
        let day = dayName(date)
        return root.appendingPathComponent(day, isDirectory: true).appendingPathComponent("Parity \(day).log")
    }

    /// Appends `entry` to the day's log under `root`. Best effort: a missing drive or permission
    /// error drops the line rather than holding up the operation it describes.
    public static func write(_ entry: AuditLog.Entry, to root: URL) {
        let url = fileURL(in: root, for: entry.at)
        let text = line(for: entry) + "\n"
        let rootLock = lock(for: root)
        rootLock.lock(); defer { rootLock.unlock() }
        let fm = FileManager.default
        if !fm.fileExists(atPath: url.path) {
            // Only create folders below an existing parent of `root` (the backup session for a
            // `_Parity/Logs` mirror). A disconnected drive must not be recreated under /Volumes.
            let anchor = root.deletingLastPathComponent().deletingLastPathComponent()
            guard fm.fileExists(atPath: anchor.path) else { return }
            guard (try? fm.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)) != nil else { return }
            let header = "Parity log for \(longDay(entry.at)). Times are local (\(TimeZone.current.identifier)).\n\n"
            guard fm.createFile(atPath: url.path, contents: Data(header.utf8)) else { return }
        }
        guard let h = try? FileHandle(forWritingTo: url) else { return }
        defer { try? h.close() }
        _ = try? h.seekToEnd()
        try? h.write(contentsOf: Data(text.utf8))
    }

    /// Removes daily folders under `root` older than `days` days. Only for logs Parity keeps for itself:
    /// logs written to backup drives are never pruned.
    public static func prune(root: URL, keepingDays days: Int, now: Date = Date()) {
        guard let cutoff = Calendar.current.date(byAdding: .day, value: -days, to: now) else { return }
        let oldest = dayName(cutoff)
        let items = (try? FileManager.default.contentsOfDirectory(at: root, includingPropertiesForKeys: nil)) ?? []
        for dir in items where dir.lastPathComponent.count == 10 && dir.lastPathComponent < oldest
            && dir.lastPathComponent.range(of: #"^\d{4}-\d{2}-\d{2}$"#, options: .regularExpression) != nil {
            try? FileManager.default.removeItem(at: dir)
        }
    }

    // MARK: Rendering

    /// One line, e.g. `14:32:07  Copied  Capture/A_0001.CR3  ~/Pictures/Shoot → /Volumes/SSD-A/Shoot  (27.4 MB · xxHash64 9f3a…)`.
    public static func line(for e: AuditLog.Entry) -> String {
        var parts = [time(e.at), verb(e.action)]
        if let subject = subject(e) { parts.append(subject) }
        var details: [String] = []
        if let b = e.bytes { details.append(ByteCountFormatter.string(fromByteCount: Int64(clamping: b), countStyle: .file)) }
        if let h = e.xxh64 { details.append("xxHash64 \(h)") }
        if let c = e.cardID, c != "backup" { details.append("card \(c)") }
        if let n = cleanNote(e.note), !n.isEmpty { details.append(n) }
        var line = parts.joined(separator: "  ")
        if !details.isEmpty { line += "  (" + details.joined(separator: " · ") + ")" }
        if e.action.hasSuffix("run-start") || e.action.hasSuffix("run-end") {
            line = (e.action.hasSuffix("run-start") ? "\n" : "") + line
        }
        return line
    }

    static func verb(_ action: String) -> String {
        switch action {
        case "backup-copy", "backup-fanout-copy": return "Copied"
        case "backup-clone": return "Cloned"
        case "backup-repair": return "Replaced damaged copy"
        case "backup-move": return "Moved"
        case "backup-archive": return "Archived"
        case "backup-delete": return "Deleted"
        case "backup-sqlite": return "Saved session database"
        case "backup-date-fix": return "Dates corrected"
        case "backup-skip-changed": return "Skipped, changed during copy"
        case "backup-retry-changed": return "Retrying, changed during copy"
        case "backup-temp-cleanup": return "Removed unfinished temp file"
        case "backup-error": return "ERROR"
        case "backup-warning": return "Warning"
        case "backup-run-start": return "── Backup started"
        case "backup-run-end": return "── Backup finished"
        case "backup-held": return "Backup held for confirmation"
        case "backup-approved": return "Trial Sync approved"
        case "checksum-run": return "Checksum check"
        case "fresh-drive": return "Newly formatted drive"
        case "checksum-mismatch": return "CHECKSUM MISMATCH"
        case "repair": return "Repaired from card"
        case "recover": return "Recovered from card"
        case "recover-from-backup": return "Recovered from backup"
        case "verify": return "Verified against card"
        case "verify-mismatch": return "MISMATCH against card"
        case "delete-from-card": return "Deleted from card"
        case "delete-unmatched-from-card": return "Deleted unmatched file from card"
        case "preview-cache-clear": return "Cleared Capture One previews"
        case "skipVerification": return "Skipped card verification"
        case "reset": return "Reset Parity"
        case "skipCardChecks": return "Turned off card verification for session"
        case "restoreCardChecks": return "Turned on card verification for session"
        case "restoreSkippedVerification": return "Reset skipped cards"
        default: return action
        }
    }

    /// "rel/path  srcRoot → dstRoot" when both paths end in the same relative path, otherwise the paths.
    static func subject(_ e: AuditLog.Entry) -> String? {
        switch (e.source.map(abbreviate), e.destination.map(abbreviate)) {
        case let (s?, d?):
            let sc = s.split(separator: "/", omittingEmptySubsequences: false)
            let dc = d.split(separator: "/", omittingEmptySubsequences: false)
            var n = 0
            while n < min(sc.count, dc.count) - 1, sc[sc.count - 1 - n] == dc[dc.count - 1 - n] { n += 1 }
            guard n > 0 else { return "\(s) → \(d)" }
            let rel = sc.suffix(n).joined(separator: "/")
            return "\(rel)  \(sc.dropLast(n).joined(separator: "/")) → \(dc.dropLast(n).joined(separator: "/"))"
        case let (s?, nil): return s
        case let (nil, d?): return d
        default: return nil
        }
    }

    static func abbreviate(_ path: String) -> String {
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        return path.hasPrefix(home + "/") ? "~" + path.dropFirst(home.count) : path
    }

    /// Turns the machine tag `dest=<volume>` into plain words.
    static func cleanNote(_ note: String?) -> String? {
        note?.replacingOccurrences(of: "dest=", with: "on ")
    }

    private static let timeFormatter: DateFormatter = {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.dateFormat = "HH:mm:ss"
        return f
    }()

    private static let longDayFormatter: DateFormatter = {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_GB")
        f.dateFormat = "EEEE d MMMM yyyy"
        return f
    }()

    private static func time(_ d: Date) -> String {
        formatterLock.lock(); defer { formatterLock.unlock() }
        timeFormatter.timeZone = .current
        return timeFormatter.string(from: d)
    }

    private static func longDay(_ d: Date) -> String {
        formatterLock.lock(); defer { formatterLock.unlock() }
        longDayFormatter.timeZone = .current
        return longDayFormatter.string(from: d)
    }
}
