import Foundation

/// How Parity interacts with a configured backup destination.
public enum BackupSyncMode: String, Codable, Sendable, Hashable {
    /// Read-only integrity & checksum verification (default for newly added destinations).
    case verifyOnly
    /// Strict one-way sync from the primary session to the backup destination.
    case sync
}

/// A user-configured external backup copy of a Capture One session.
public struct BackupDestination: Codable, Sendable, Hashable, Identifiable {
    public var id: String { "\(primarySessionID)|\(backupURL.path)" }
    public var primarySessionID: String
    public var backupURL: URL
    public var volumeName: String
    /// Volume UUID captured when the backup was configured, used to guard against swapped drives
    /// that happen to share the same volume name.
    public var volumeUUID: String?
    /// Whether Parity only verifies this backup or actively continues syncing changes to it.
    public var syncMode: BackupSyncMode

    public init(primarySessionID: String, backupURL: URL, volumeName: String,
                volumeUUID: String? = nil, syncMode: BackupSyncMode = .verifyOnly) {
        self.primarySessionID = primarySessionID
        self.backupURL = backupURL.standardizedFileURL
        self.volumeName = volumeName
        self.volumeUUID = volumeUUID
        self.syncMode = syncMode
    }

    private enum CodingKeys: String, CodingKey {
        case primarySessionID, backupURL, volumeName, volumeUUID, syncMode
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        primarySessionID = try c.decode(String.self, forKey: .primarySessionID)
        backupURL = try c.decode(URL.self, forKey: .backupURL).standardizedFileURL
        volumeName = try c.decode(String.self, forKey: .volumeName)
        volumeUUID = try c.decodeIfPresent(String.self, forKey: .volumeUUID)
        syncMode = try c.decodeIfPresent(BackupSyncMode.self, forKey: .syncMode) ?? .verifyOnly
    }
}

extension Array where Element == BackupDestination {
    /// Drops later entries that share an `id` (same primary session and backup path), e.g. after a drive
    /// was renamed and the same backup was added again under its new volume name.
    public func uniquedByID() -> [BackupDestination] {
        var seen = Set<String>()
        return filter { seen.insert($0.id).inserted }
    }
}

/// A matching Capture One session (`.cosessiondb`) discovered automatically on a connected external drive,
/// or a suggested destination path inferred from an existing backup pattern on that drive.
public struct BackupSuggestion: Sendable, Hashable, Identifiable {
    public var id: String { "\(primarySession.id)|\(backupSession.id)" }
    public var primarySession: SessionRef
    public var backupSession: SessionRef
    public var volumeName: String
    public var volumeURL: URL
    public var volumeUUID: String?
    /// True when the backup folder doesn't exist yet and was inferred from another session's
    /// backup under the same parent directory on this drive.
    public var isNewFolderSuggestion: Bool

    public init(primarySession: SessionRef, backupSession: SessionRef, volumeName: String,
                volumeURL: URL, volumeUUID: String? = nil, isNewFolderSuggestion: Bool = false) {
        self.primarySession = primarySession
        self.backupSession = backupSession
        self.volumeName = volumeName
        self.volumeURL = volumeURL
        self.volumeUUID = volumeUUID
        self.isNewFolderSuggestion = isNewFolderSuggestion
    }
}

/// Result of a CR3 integrity check between a primary session and a backup destination.
public struct BackupStatus: Sendable, Hashable, Identifiable {
    public var id: String { destination.id }
    public var destination: BackupDestination
    public var isConnected: Bool
    public var primaryCR3Count: Int
    public var matchedCount: Int
    public var missingCount: Int
    public var damagedCount: Int
    public var hashCheckedCount: Int
    public var hashMismatchCount: Int
    public var checkedAt: Date
    /// State of each primary frame (by frame key) on this backup.
    public var frames: [String: BackupFrameState] = [:]
    /// When the most recent checksum match was recorded.
    public var lastHashVerifiedAt: Date?
    /// The checksum run was stopped before every pending frame was compared (results so far are kept).
    public var hashInterrupted = false
    /// Files that couldn't be read for hashing in this run. Not stored: they stay pending and are retried.
    public var hashReadErrorCount = 0
    /// Matched frames whose checksums haven't been compared yet.
    public var hashPendingCount: Int { max(matchedCount - hashCheckedCount, 0) }

    public var isComplete: Bool {
        isConnected && missingCount == 0 && damagedCount == 0 && hashMismatchCount == 0 && hashReadErrorCount == 0
    }

    public var isHashVerified: Bool {
        isComplete && primaryCR3Count > 0 && hashCheckedCount == primaryCR3Count
    }
}

/// How one session frame stands on a backup. Ordered from best to worst, so a frame on several
/// backups shows its weakest copy.
public enum BackupFrameState: Int, Sendable, Hashable, Comparable {
    /// Backup copy is intact and its xxHash64 matched the session copy.
    case checksumVerified
    /// Backup copy is present and structurally intact; checksum not compared yet.
    case copied
    /// Backup copy is missing, damaged, or its checksum didn't match.
    case problem

    public static func < (a: Self, b: Self) -> Bool { a.rawValue < b.rawValue }
}

public enum BackupDiscovery {
    static let skippedDirectories: Set<String> = [
        "CaptureOne", "Output", "Cache", "DCIM", "Backups.backupdb", "_Parity",
        ".Trashes", ".Spotlight-V100", ".fseventsd", ".DocumentRevisions-V100",
        "#snapshot", "@Recently-Snapshot", ".snapshot", "~snapshot", ".zfs",
        "@eaDir", "#recycle", "@Recycle", ".@__thumb",
        "System", "Library", "Applications", "node_modules", ".git",
    ]

    /// Connected non-root volumes excluding camera cards (volumes with a DCIM folder) and Time Machine mounts.
    public static func externalVolumes() -> [URL] {
        let keys: [URLResourceKey] = [.volumeIsInternalKey, .volumeNameKey, .volumeIsBrowsableKey]
        let urls = FileManager.default.mountedVolumeURLs(includingResourceValuesForKeys: keys, options: [.skipHiddenVolumes]) ?? []
        return urls.filter { url in
            guard url.path != "/" else { return false }
            let name = url.lastPathComponent
            if name.hasPrefix(".") || name.lowercased().contains("time machine") { return false }
            // Skip camera cards (DCIM volumes are sources, not backup drives).
            var isDir: ObjCBool = false
            if FileManager.default.fileExists(atPath: url.appendingPathComponent("DCIM").path, isDirectory: &isDir), isDir.boolValue {
                return false
            }
            // Skip Time Machine backup volumes.
            if FileManager.default.fileExists(atPath: url.appendingPathComponent("Backups.backupdb").path) {
                return false
            }
            return true
        }
    }

    /// Scans connected external drives (or provided volume roots) for `.cosessiondb` sessions whose
    /// session name matches an active primary session.
    public static func discover(for sessions: [SessionRef], under volumes: [URL]? = nil, maxDepth: Int = 4) -> [BackupSuggestion] {
        guard !sessions.isEmpty else { return [] }
        let wantedByName: [String: [SessionRef]] = Dictionary(grouping: sessions) { $0.name.lowercased() }
        let roots = volumes ?? externalVolumes()
        let fm = FileManager.default
        var found: [String: BackupSuggestion] = [:]

        func visit(_ dir: URL, volumeURL: URL, volumeName: String, volumeUUID: String?, depth: Int) {
            guard let items = try? fm.contentsOfDirectory(
                at: dir,
                includingPropertiesForKeys: [.isDirectoryKey],
                options: [.skipsHiddenFiles, .skipsPackageDescendants]
            ) else { return }

            if let db = items.first(where: { $0.pathExtension.lowercased() == "cosessiondb" }) {
                let candidate = SessionRef(url: dir)
                let dbStem = db.deletingPathExtension().lastPathComponent.lowercased()
                let matches = (wantedByName[candidate.name.lowercased()] ?? []) + (dbStem != candidate.name.lowercased() ? (wantedByName[dbStem] ?? []) : [])
                for primary in matches where primary.url.standardizedFileURL != candidate.url.standardizedFileURL {
                    let suggestion = BackupSuggestion(
                        primarySession: primary,
                        backupSession: candidate,
                        volumeName: volumeName,
                        volumeURL: volumeURL,
                        volumeUUID: volumeUUID,
                        isNewFolderSuggestion: false
                    )
                    found[suggestion.id] = suggestion
                }
                return
            }

            guard depth < maxDepth else { return }
            for item in items where (try? item.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true {
                let name = item.lastPathComponent
                if skippedDirectories.contains(name) || name.hasSuffix(".app") || name.hasSuffix(".photoslibrary") || name.hasSuffix(".fcpbundle") {
                    continue
                }
                visit(item, volumeURL: volumeURL, volumeName: volumeName, volumeUUID: volumeUUID, depth: depth + 1)
            }
        }

        for vol in roots {
            let rv = try? vol.resourceValues(forKeys: [.volumeNameKey, .volumeUUIDStringKey])
            let volName = rv?.volumeName ?? vol.lastPathComponent
            let volUUID = rv?.volumeUUIDString
            visit(vol.standardizedFileURL, volumeURL: vol.standardizedFileURL, volumeName: volName, volumeUUID: volUUID, depth: 0)
        }
        return found.values.sorted { ($0.volumeName, $0.backupSession.url.path) < ($1.volumeName, $1.backupSession.url.path) }
    }

    /// Infers one-click backup suggestions for active sessions that don't yet have a backup on a
    /// connected drive where another session from the same primary parent folder is already backed up.
    public static func suggestFromPattern(
        for sessions: [SessionRef],
        existing: [BackupDestination],
        volumes: [URL]? = nil
    ) -> [BackupSuggestion] {
        guard !sessions.isEmpty, !existing.isEmpty else { return [] }
        let fm = FileManager.default
        let mounted = (volumes ?? externalVolumes()).map { $0.standardizedFileURL.resolvingSymlinksInPath() }
        // Map primary parent folder → [(backupParentURL, volumeName, volumeUUID)]
        var rulesByPrimaryParent: [String: [(parent: URL, volumeURL: URL, volumeName: String, volumeUUID: String?)]] = [:]
        var seenRuleKeys = Set<String>()
        for dest in existing {
            let primaryParent = URL(fileURLWithPath: dest.primarySessionID).deletingLastPathComponent().standardizedFileURL.resolvingSymlinksInPath().path
            let backupParent = dest.backupURL.deletingLastPathComponent().standardizedFileURL
            // Only suggest when the backup's parent directory is on a currently mounted volume (never auto-mount).
            guard let vol = mounted.first(where: { backupParent.path == $0.path || backupParent.path.hasPrefix($0.path + "/") }) else {
                continue
            }
            // Verify volume UUID matches if recorded.
            let rv = try? vol.resourceValues(forKeys: [.volumeNameKey, .volumeUUIDStringKey])
            if let expectedUUID = dest.volumeUUID, let actualUUID = rv?.volumeUUIDString, expectedUUID != actualUUID {
                continue
            }
            var isDir: ObjCBool = false
            guard fm.fileExists(atPath: backupParent.path, isDirectory: &isDir), isDir.boolValue else { continue }
            let ruleKey = "\(primaryParent)|\(backupParent.path)"
            guard seenRuleKeys.insert(ruleKey).inserted else { continue }
            rulesByPrimaryParent[primaryParent, default: []].append((
                backupParent, vol, rv?.volumeName ?? dest.volumeName, rv?.volumeUUIDString ?? dest.volumeUUID
            ))
        }

        let configuredKeys = Set(existing.map(\.id))
        var out: [BackupSuggestion] = []
        for session in sessions {
            let primaryParent = session.url.deletingLastPathComponent().standardizedFileURL.resolvingSymlinksInPath().path
            guard let rules = rulesByPrimaryParent[primaryParent] else { continue }
            for rule in rules {
                let candidateURL = rule.parent.appendingPathComponent(session.name, isDirectory: true).standardizedFileURL
                guard candidateURL != session.url.standardizedFileURL else { continue }
                let id = "\(session.id)|\(candidateURL.path)"
                guard !configuredKeys.contains(id) else { continue }
                let exists = fm.fileExists(atPath: candidateURL.path)
                out.append(BackupSuggestion(
                    primarySession: session,
                    backupSession: SessionRef(url: candidateURL),
                    volumeName: rule.volumeName,
                    volumeURL: rule.volumeURL,
                    volumeUUID: rule.volumeUUID,
                    isNewFolderSuggestion: !exists
                ))
            }
        }
        return out.sorted { ($0.volumeName, $0.backupSession.url.path) < ($1.volumeName, $1.backupSession.url.path) }
    }
}

public enum BackupVerifier {
    /// Performs a CR3-only integrity check of `destination` against `primary`.
    /// - `verifyHash`: when true, streams xxHash64 of matched CR3 pairs (primary vs backup) that don't
    ///   already have a stored match for their current modification times. Results are kept in `store`,
    ///   so later checks report them without rehashing.
    /// - `shouldStop`: polled between files; when it returns true hashing stops, keeping what was compared.
    public static func check(
        primary: ProjectSnapshot,
        destination: BackupDestination,
        store: IndexStore?,
        verifyHash: Bool = false,
        shouldStop: (@Sendable () -> Bool)? = nil,
        progress: (@Sendable (Int, Int) -> Void)? = nil
    ) -> BackupStatus {
        let now = Date()
        // Collect unique intact CR3s belonging to this primary session (Capture/Selects, excluding Trash).
        var primaryByKey: [FrameKey: SessionFile] = [:]
        for f in primary.files where f.session.id == destination.primarySessionID && f.health == .intact && f.bucket != .trash {
            guard let k = f.key else { continue }
            if primaryByKey[k] == nil { primaryByKey[k] = f }
        }

        guard FileManager.default.fileExists(atPath: destination.backupURL.path) else {
            return BackupStatus(
                destination: destination,
                isConnected: false,
                primaryCR3Count: primaryByKey.count,
                matchedCount: 0,
                missingCount: primaryByKey.count,
                damagedCount: 0,
                hashCheckedCount: 0,
                hashMismatchCount: 0,
                checkedAt: now,
                frames: Dictionary(uniqueKeysWithValues: primaryByKey.keys.map { ($0.description, .problem) })
            )
        }

        let backupSession = SessionRef(url: destination.backupURL)
        let backupSnapshot = ProjectScanner.scan(sessions: [backupSession], store: store)

        var matchedPairs: [(key: String, primary: SessionFile, backup: SessionFile)] = []
        var frames: [String: BackupFrameState] = [:]
        var missing = 0
        var damaged = 0

        for (key, primaryFile) in primaryByKey {
            let candidates = backupSnapshot.byKey[key] ?? []
            if let intact = candidates.first(where: { $0.health == .intact && $0.bucket != .trash }) {
                matchedPairs.append((key.description, primaryFile, intact))
                frames[key.description] = .copied
            } else if candidates.contains(where: { $0.health == .proxyStub || $0.health == .corrupt || $0.health == .truncated }) {
                damaged += 1
                frames[key.description] = .problem
            } else {
                missing += 1
                frames[key.description] = .problem
            }
        }

        let stored = store?.backupHashes(destinationID: destination.id) ?? [:]
        func isCurrent(_ p: (key: String, primary: SessionFile, backup: SessionFile)) -> Bool {
            guard let r = stored[p.key] else { return false }
            return r.primaryMtime == p.primary.modified.timeIntervalSince1970 && r.backupMtime == p.backup.modified.timeIntervalSince1970
        }

        var hashChecked = 0
        var hashMismatches = 0
        var lastVerified: Date?
        var pending: [(key: String, primary: SessionFile, backup: SessionFile)] = []
        for p in matchedPairs {
            guard isCurrent(p), let r = stored[p.key] else { pending.append(p); continue }
            hashChecked += 1
            if r.matched {
                frames[p.key] = .checksumVerified
                lastVerified = max(lastVerified ?? r.at, r.at)
            } else {
                hashMismatches += 1
                frames[p.key] = .problem
            }
        }

        var interrupted = false
        var readErrors = 0
        if verifyHash, !pending.isEmpty {
            var records: [String: BackupHashRecord] = [:]
            // Save in batches so an interrupted run keeps its progress.
            func flush() {
                store?.recordBackupHashes(destinationID: destination.id, records)
                if records.values.contains(where: \.matched) { lastVerified = now }
                records.removeAll()
            }
            let total = pending.count
            for (i, p) in pending.enumerated() {
                if shouldStop?() == true { interrupted = true; break }
                // A read error isn't a verdict on the bytes: report it, but leave the frame pending
                // (not counted or stored as checked) so it's retried.
                guard let h1 = try? XXHash64.hashFile(p.primary.url),
                      let h2 = try? XXHash64.hashFile(p.backup.url) else {
                    readErrors += 1
                    frames[p.key] = .problem
                    if i % 10 == 0 || i == total - 1 { progress?(i + 1, total) }
                    continue
                }
                let matched = h1 == h2
                hashChecked += 1
                if matched {
                    frames[p.key] = .checksumVerified
                } else {
                    hashMismatches += 1
                    frames[p.key] = .problem
                }
                records[p.key] = BackupHashRecord(primaryMtime: p.primary.modified.timeIntervalSince1970,
                                                  backupMtime: p.backup.modified.timeIntervalSince1970,
                                                  at: now, matched: matched)
                if records.count >= 25 { flush() }
                if i % 10 == 0 || i == total - 1 { progress?(i + 1, total) }
            }
            flush()
        }

        return BackupStatus(
            destination: destination,
            isConnected: true,
            primaryCR3Count: primaryByKey.count,
            matchedCount: matchedPairs.count,
            missingCount: missing,
            damagedCount: damaged,
            hashCheckedCount: hashChecked,
            hashMismatchCount: hashMismatches,
            checkedAt: now,
            frames: frames,
            lastHashVerifiedAt: lastVerified,
            hashInterrupted: interrupted,
            hashReadErrorCount: readErrors
        )
    }

    /// Weakest state of each frame across the given (connected) backups.
    public static func combinedFrames(_ statuses: [BackupStatus]) -> [String: BackupFrameState] {
        var out: [String: BackupFrameState] = [:]
        for s in statuses where s.isConnected {
            for (k, v) in s.frames { out[k] = max(out[k] ?? v, v) }
        }
        return out
    }
}

public enum WrapNotes {
    public static func format(
        project: ProjectSnapshot,
        days: [DayTimeline],
        gaps: [FrameGap],
        resolutions: [String: Set<ResolutionAction>],
        backups: [BackupStatus],
        proxyGracePeriod: TimeInterval = 90
    ) -> String {
        var lines: [String] = []
        let sessionNames = project.sessions.map(\.name).joined(separator: ", ")
        let dateFmt = DateFormatter()
        dateFmt.setLocalizedDateFormatFromTemplate("EEE d MMM yyyy")
        let dayRange: String = {
            let sorted = days.map(\.day).sorted()
            guard let first = sorted.first, let last = sorted.last else { return "" }
            return first == last ? dateFmt.string(from: first) : "\(dateFmt.string(from: first)) – \(dateFmt.string(from: last))"
        }()

        lines.append("Parity Wrap Notes — \(sessionNames.isEmpty ? "Session" : sessionNames)\(dayRange.isEmpty ? "" : " (\(dayRange))")")

        // Frame counts
        let totalFrames = days.reduce(0) { $0 + $1.frames }
        let waivedFrames = days.reduce(0) { $0 + $1.waived }
        let verifiedFrames = totalFrames - days.reduce(0) { $0 + $1.unseen + $1.proxies } - waivedFrames
        let uncheckedFrames = days.reduce(0) { $0 + $1.unseen }
        let settledProxies = project.stubs.filter { project.scannedAt.timeIntervalSince($0.modified) > proxyGracePeriod }.count
        let trashedCount = project.files.filter { $0.bucket == .trash && $0.health == .intact }.count

        var frameLine = "Frames: \(totalFrames.formatted()) total · \(verifiedFrames.formatted()) verified on cards"
        if uncheckedFrames > 0 { frameLine += " · \(uncheckedFrames.formatted()) unchecked" }
        if waivedFrames > 0 { frameLine += " · \(waivedFrames.formatted()) not verified (card wiped)" }
        if trashedCount > 0 { frameLine += " · \(trashedCount.formatted()) in Trash" }
        lines.append(frameLine)

        // Per-body breakdown
        var perBody: [String: Int] = [:]
        for d in days {
            for lane in d.lanes { perBody[lane.label, default: 0] += lane.frames }
        }
        if !perBody.isEmpty {
            let bodySummary = perBody.keys.sorted().map { "\($0) (\(perBody[$0, default: 0].formatted()))" }.joined(separator: ", ")
            lines.append("Cameras: \(bodySummary)")
        }

        // Issues
        var issues: [String] = []
        if settledProxies > 0 {
            issues.append("\(settledProxies.formatted()) incomplete \(settledProxies == 1 ? "file" : "files") remaining")
        }
        let gapMissing = gaps.reduce(0) { $0 + $1.missingCount }
        if gapMissing > 0 {
            issues.append("\(gapMissing.formatted()) dropped \(gapMissing == 1 ? "frame" : "frames") across \(gaps.count.formatted()) \(gaps.count == 1 ? "gap" : "gaps")")
        }
        if !project.damaged.isEmpty {
            issues.append("\(project.damaged.count.formatted()) damaged \(project.damaged.count == 1 ? "file" : "files")")
        }
        if !project.offline.isEmpty {
            issues.append("\(project.offline.count.formatted()) online-only \(project.offline.count == 1 ? "file" : "files")")
        }
        lines.append("Issues: \(issues.isEmpty ? "None" : issues.joined(separator: ", "))")

        // Actions taken in this project
        let projectKeys = Set(project.files.compactMap { $0.key?.description })
        let repaired = projectKeys.filter { resolutions[$0]?.contains(.repaired) == true }.count
        let recovered = projectKeys.filter { resolutions[$0]?.contains(.recovered) == true }.count
        if repaired > 0 || recovered > 0 {
            var actions: [String] = []
            if repaired > 0 { actions.append("\(repaired.formatted()) \(repaired == 1 ? "proxy" : "proxies") repaired") }
            if recovered > 0 { actions.append("\(recovered.formatted()) missing \(recovered == 1 ? "frame" : "frames") recovered") }
            lines.append("Actions: \(actions.joined(separator: ", "))")
        }

        // External backup drives (CR3)
        if !backups.isEmpty {
            lines.append("Backups (CR3):")
            for b in backups {
                if !b.isConnected {
                    lines.append("  • \(b.destination.volumeName): not connected")
                } else if b.isHashVerified {
                    lines.append("  • \(b.destination.volumeName): \(b.matchedCount.formatted())/\(b.primaryCR3Count.formatted()) intact (xxHash64 verified)")
                } else if b.isComplete {
                    lines.append("  • \(b.destination.volumeName): \(b.matchedCount.formatted())/\(b.primaryCR3Count.formatted()) intact")
                } else {
                    var details: [String] = []
                    if b.missingCount > 0 { details.append("\(b.missingCount.formatted()) missing") }
                    if b.damagedCount > 0 { details.append("\(b.damagedCount.formatted()) damaged") }
                    if b.hashMismatchCount > 0 { details.append("\(b.hashMismatchCount.formatted()) checksum mismatch") }
                    lines.append("  • \(b.destination.volumeName): \(b.matchedCount.formatted())/\(b.primaryCR3Count.formatted()) intact (\(details.joined(separator: ", ")))")
                }
            }
        }

        return lines.joined(separator: "\n")
    }
}
