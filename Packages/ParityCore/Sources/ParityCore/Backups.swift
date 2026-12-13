import Foundation

/// A user-configured external backup copy of a Capture One session.
public struct BackupDestination: Codable, Sendable, Hashable, Identifiable {
    public var id: String { "\(primarySessionID)|\(backupURL.path)" }
    public var primarySessionID: String
    public var backupURL: URL
    public var volumeName: String

    public init(primarySessionID: String, backupURL: URL, volumeName: String) {
        self.primarySessionID = primarySessionID
        self.backupURL = backupURL.standardizedFileURL
        self.volumeName = volumeName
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

/// A matching Capture One session (`.cosessiondb`) discovered automatically on a connected external drive.
public struct BackupSuggestion: Sendable, Hashable, Identifiable {
    public var id: String { "\(primarySession.id)|\(backupSession.id)" }
    public var primarySession: SessionRef
    public var backupSession: SessionRef
    public var volumeName: String
    public var volumeURL: URL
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

    public var isComplete: Bool {
        isConnected && missingCount == 0 && damagedCount == 0 && hashMismatchCount == 0
    }

    public var isHashVerified: Bool {
        isComplete && primaryCR3Count > 0 && hashCheckedCount == primaryCR3Count
    }
}

public enum BackupDiscovery {
    static let skippedDirectories: Set<String> = [
        "CaptureOne", "Output", "Cache", "DCIM", "Backups.backupdb",
        ".Trashes", ".Spotlight-V100", ".fseventsd", ".DocumentRevisions-V100",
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

        func visit(_ dir: URL, volumeURL: URL, volumeName: String, depth: Int) {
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
                        volumeURL: volumeURL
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
                visit(item, volumeURL: volumeURL, volumeName: volumeName, depth: depth + 1)
            }
        }

        for vol in roots {
            let rv = try? vol.resourceValues(forKeys: [.volumeNameKey])
            let volName = rv?.volumeName ?? vol.lastPathComponent
            visit(vol.standardizedFileURL, volumeURL: vol.standardizedFileURL, volumeName: volName, depth: 0)
        }
        return found.values.sorted { ($0.volumeName, $0.backupSession.url.path) < ($1.volumeName, $1.backupSession.url.path) }
    }
}

public enum BackupVerifier {
    /// Performs a CR3-only integrity check of `destination` against `primary`.
    /// - `verifyHash`: when true, streams xxHash64 of every matched CR3 pair (primary vs backup).
    public static func check(
        primary: ProjectSnapshot,
        destination: BackupDestination,
        store: IndexStore?,
        verifyHash: Bool = false,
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
                checkedAt: now
            )
        }

        let backupSession = SessionRef(url: destination.backupURL)
        let backupSnapshot = ProjectScanner.scan(sessions: [backupSession], store: store)

        var matchedPairs: [(SessionFile, SessionFile)] = []
        var missing = 0
        var damaged = 0

        for (key, primaryFile) in primaryByKey {
            let candidates = backupSnapshot.byKey[key] ?? []
            if let intact = candidates.first(where: { $0.health == .intact && $0.bucket != .trash }) {
                matchedPairs.append((primaryFile, intact))
            } else if candidates.contains(where: { $0.health == .proxyStub || $0.health == .corrupt || $0.health == .truncated }) {
                damaged += 1
            } else {
                missing += 1
            }
        }

        var hashChecked = 0
        var hashMismatches = 0
        if verifyHash {
            let total = matchedPairs.count
            for (i, pair) in matchedPairs.enumerated() {
                if let h1 = try? XXHash64.hashFile(pair.0.url),
                   let h2 = try? XXHash64.hashFile(pair.1.url) {
                    hashChecked += 1
                    if h1 != h2 { hashMismatches += 1 }
                } else {
                    hashMismatches += 1
                }
                if i % 10 == 0 || i == total - 1 { progress?(i + 1, total) }
            }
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
            checkedAt: now
        )
    }
}

/// Generates concise, copy-ready wrap notes summarizing session integrity, cards, and external backups.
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
