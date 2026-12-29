import Foundation

public enum Verdict: String, Sendable, Codable, CaseIterable {
    /// Same frame, intact, in Capture / Selects.
    case intact
    /// Same frame, intact, in the session Trash — deleted on purpose in Capture One. Never re-imported.
    case trashed
    /// The session only has a crxp proxy stub for this frame: rebuild it in place from the card.
    case repair
    /// Never arrived in any session.
    case missing
    /// Same moment + body but different bytes/size, or a damaged non-stub copy. Needs a human.
    case anomaly
    /// Outside the project's shoot days (older shoot on a reused card).
    case ignored
    /// Card file couldn't be read or identified.
    case unreadable
}

public struct RecoveryPlan: Sendable, Hashable {
    public var session: SessionRef
    public var destination: URL
    /// Where the frame sits in the shoot, e.g. "between StudioA/…0002 and StudioA/…0003".
    public var neighborFolder: String?
    public var before: String?
    public var after: String?

    /// Resolves the target directory based on user preference. Never writes into Trash.
    public func targetDirectory(preferNeighborFolder: Bool) -> URL {
        guard preferNeighborFolder, let folder = neighborFolder, !folder.isEmpty else { return destination }
        let first = folder.split(separator: "/").first.map(String.init) ?? ""
        guard first == "Capture" || first == "Selects" else { return destination }
        return session.url.appendingPathComponent(folder, isDirectory: true)
    }

    public func targetRelativeLabel(preferNeighborFolder: Bool) -> String {
        guard preferNeighborFolder, let folder = neighborFolder, !folder.isEmpty else { return "Capture/Recovered" }
        let first = folder.split(separator: "/").first.map(String.init) ?? ""
        guard first == "Capture" || first == "Selects" else { return "Capture/Recovered" }
        return folder
    }
}

public struct CardItem: Sendable, Identifiable, Hashable {
    public var file: CardFile
    public var verdict: Verdict
    public var realTime: Date?
    /// Session file this card file corresponds to (intact copy, trashed copy, stub to repair, or anomaly).
    public var match: SessionFile?
    public var plan: RecoveryPlan?
    public var note: String?
    public var id: String { file.id }

    /// The card copy is intact and its session copy is intact, so a byte-for-byte check is meaningful.
    /// (A damaged card copy whose session copy is fine counts as safe, but can never hash-match.)
    public var isHashVerifiable: Bool {
        (verdict == .intact || verdict == .trashed) && file.inspection?.health == .intact && match?.health == .intact
    }

    /// Stable resolution key for this item, falling back to a card-scoped file key when EXIF metadata is unavailable.
    public func resolutionKey(cardID: String) -> String {
        file.key?.description ?? "unreadable|\(cardID)|\(file.relativePath)|\(file.size)"
    }

    /// Action-scoped resolution key:
    /// - `.verified` binds to the matched session and its file stamp (`mtime` + `ctime`), so rewriting the
    ///   session copy in place or checking against another session requires re-verification.
    /// - `.skipped` binds to the target recovery session (`plan.session.id`), so skipping frames while one
    ///   session is open never suppresses them in another session.
    public func resolutionKey(for action: ResolutionAction, cardID: String) -> String {
        let base = resolutionKey(cardID: cardID)
        switch action {
        case .verified:
            guard let match else { return "verified|unmatched|\(base)" }
            guard let stamp = match.stamp ?? FileStamp.of(match.url) else {
                return "verified|\(match.session.id)|\(base)|nostamp"
            }
            let ms = Int64((stamp.mtime * 1000).rounded())
            let cs = Int64((stamp.ctime * 1000).rounded())
            return "verified|\(match.session.id)|\(base)|\(ms)|\(cs)"
        case .skipped:
            if let sessionID = plan?.session.id {
                return "skipped|\(sessionID)|\(base)"
            }
            return base
        default:
            return base
        }
    }
}

public struct CardReport: Sendable {
    public var card: CardRef
    public var items: [CardItem]
    /// Session stubs from this card's bodies and time span that aren't on this card.
    public var stubsNotOnCard: [SessionFile]
    /// Non-CR3 media files (e.g. MP4, CRM, JPG, HIF, WAV) found anywhere on the card.
    public var otherMedia: [CardMediaFile]
    public var bodies: [String]
    public var span: ClosedRange<Date>?
    /// True if any directory read error occurred while enumerating the card.
    public var scanHadErrors: Bool = false
    /// Number of identified CR3 frames in the project this card was reconciled against.
    public var sessionFrameCount: Int = 0

    public func items(_ v: Verdict) -> [CardItem] { items.filter { $0.verdict == v } }
    public func count(_ v: Verdict) -> Int { items.reduce(0) { $0 + ($1.verdict == v ? 1 : 0) } }
    public var relevant: [CardItem] { items.filter { $0.verdict != .ignored } }
}

public struct FormatGate: Sendable {
    public var blockers: [String]
    public var isSafe: Bool { blockers.isEmpty }
}

public enum Reconciler {
    /// How far outside the shoot window a frame from a body with no frames in the session may fall and
    /// still count as this shoot. Without session frames that body's clock can't be calibrated, so allow
    /// for a camera left on the wrong timezone or day.
    public static let uncalibratedBodyTolerance: TimeInterval = 36 * 3600

    /// A card frame belongs to this shoot when its body has frames in the session (its clock is
    /// calibrated, so the shoot window applies directly) or, for a body the session has never seen,
    /// when its time broadly lines up with the shoot.
    static func isInShoot(_ real: Date, body: String, project: ProjectSnapshot) -> Bool {
        project.bodies.contains(body)
            ? project.window.contains(real)
            : project.window.contains(real, tolerance: uncalibratedBodyTolerance)
    }

    public static func reconcile(card: CardRef, files: [CardFile], project: ProjectSnapshot,
                                 otherMedia: [CardMediaFile] = [], scanHadErrors: Bool = false) -> CardReport {
        var items: [CardItem] = []
        items.reserveCapacity(files.count)

        for f in files {
            guard let ins = f.inspection, let key = ins.key, let meta = ins.metadata, let t = meta.cameraTime else {
                items.append(CardItem(file: f, verdict: .unreadable, note: f.error ?? "No capture metadata"))
                continue
            }
            let real = project.clock.realTime(cameraTime: t, body: meta.bodyID)
            var item = CardItem(file: f, verdict: .missing, realTime: real)
            let candidates = project.byKey[key] ?? []
            let inShoot = isInShoot(real, body: meta.bodyID, project: project)

            if ins.health != .intact {
                // Card copy itself is damaged; never use it as a repair source. If the session already
                // holds an intact copy the frame is safe, so don't make the user review it.
                if let hit = candidates.first(where: { $0.health == .intact }) {
                    item.verdict = hit.bucket == .trash ? .trashed : .intact
                    item.match = hit
                    item.note = "\(Self.cardHealthNote(ins.health)); session copy is intact"
                } else {
                    item.verdict = candidates.isEmpty && !inShoot ? .ignored : .unreadable
                    item.note = Self.cardHealthNote(ins.health)
                }
            } else if let hit = candidates.first(where: { $0.health == .intact && $0.bucket != .trash }) {
                item.verdict = .intact; item.match = hit
            } else if let stub = candidates.first(where: { $0.health == .proxyStub && $0.bucket != .trash }) {
                item.verdict = .repair; item.match = stub
            } else if let hit = candidates.first(where: { $0.health == .intact && $0.bucket == .trash }) {
                item.verdict = .trashed; item.match = hit
            } else if let stub = candidates.first(where: { $0.health == .proxyStub }) {
                item.verdict = .repair; item.match = stub
            } else if let bad = candidates.first(where: { $0.health == .corrupt || $0.health == .truncated }) {
                item.verdict = .anomaly; item.match = bad
                item.note = bad.health == .truncated ? "Session copy is truncated" : "Session copy is corrupted"
            } else if let other = project.byMoment[key.moment]?.first(where: { Self.couldBeSameExposure(meta, $0.metadata) }) {
                item.verdict = .anomaly; item.match = other
                let s1 = ByteCountFormatter.string(fromByteCount: Int64(other.size), countStyle: .file)
                let s2 = ByteCountFormatter.string(fromByteCount: Int64(f.size), countStyle: .file)
                item.note = "Size mismatch with session copy (\(s1) vs. \(s2))"
            } else if !inShoot {
                item.verdict = .ignored
            } else {
                item.verdict = .missing
                item.plan = plan(for: meta, cameraTime: t, project: project)
            }
            items.append(item)
        }

        // Session stubs within this card's per-body span that the card doesn't hold.
        let onCard = Set(files.compactMap { $0.key })
        var spans: [String: ClosedRange<Double>] = [:]
        for i in items where i.verdict != .ignored && i.verdict != .unreadable {
            guard let m = i.file.metadata, let t = m.cameraTime else { continue }
            let s = spans[m.bodyID]
            spans[m.bodyID] = s.map { min($0.lowerBound, t)...max($0.upperBound, t) } ?? t...t
        }
        let stubsNotOnCard = project.stubs.filter { s in
            guard let k = s.key, let m = s.metadata, let t = m.cameraTime, let span = spans[m.bodyID] else { return false }
            return span.contains(t) && !onCard.contains(k)
        }
        let realTimes = items.filter { $0.verdict != .ignored }.compactMap(\.realTime)
        return CardReport(card: card, items: items, stubsNotOnCard: stubsNotOnCard,
                          otherMedia: otherMedia,
                          bodies: spans.keys.sorted(),
                          span: realTimes.min().flatMap { lo in realTimes.max().map { lo...$0 } },
                          scanHadErrors: scanHadErrors,
                          sessionFrameCount: project.identifiedCount)
    }

    /// Suggests Capture/Recovered in the session whose neighbouring frames (same body) surround this one.
    static func plan(for meta: CaptureMetadata, cameraTime t: Double, project: ProjectSnapshot) -> RecoveryPlan? {
        let list = project.byBody[meta.bodyID] ?? []
        var before: SessionFile?, after: SessionFile?
        if !list.isEmpty {
            var lo = 0, hi = list.count
            while lo < hi {
                let mid = (lo + hi) / 2
                if (list[mid].metadata?.cameraTime ?? 0) < t { lo = mid + 1 } else { hi = mid }
            }
            before = lo > 0 ? list[lo - 1] : nil
            after = lo < list.count ? list[lo] : nil
        }
        let anchor = before ?? after
        guard let session = anchor?.session ?? project.sessions.first else { return nil }
        let folder = before?.relativeFolder ?? after?.relativeFolder
        return RecoveryPlan(session: session, destination: session.recoveredFolder, neighborFolder: folder,
                            before: before?.url.lastPathComponent, after: after?.url.lastPathComponent)
    }

    private static func cardHealthNote(_ health: FileHealth) -> String {
        switch health {
        case .intact: return "Intact"
        case .proxyStub: return "Card file is incomplete"
        case .corrupt: return "Card file is corrupted"
        case .truncated: return "Card file is truncated"
        case .notCR3: return "Unrecognized file format"
        }
    }

    /// Whether a session file sharing the same `FrameKey.moment` could plausibly be the same exposure
    /// as the card frame (indicating a genuine size-mismatch anomaly) rather than an adjacent burst shot.
    static func couldBeSameExposure(_ card: CaptureMetadata, _ session: CaptureMetadata?) -> Bool {
        guard let session else { return false }
        if let a = card.fileNumber, let b = session.fileNumber, a != b {
            return false
        }
        if let a = card.shotCounter, let b = session.shotCounter, a.encoding == b.encoding, a.value != b.value {
            return false
        }
        let cardHasSubSec = !(card.subSecTimeOriginal?.trimmingCharacters(in: .whitespaces).isEmpty ?? true)
        let sessionHasSubSec = !(session.subSecTimeOriginal?.trimmingCharacters(in: .whitespaces).isEmpty ?? true)
        if !cardHasSubSec || !sessionHasSubSec {
            // Without sub-second precision, multiple burst shots share the same second.
            // Only treat a size difference as the same exposure when a counter confirms identity.
            let sameFileNumber = card.fileNumber != nil && card.fileNumber == session.fileNumber
            let sameShotCounter = card.shotCounter != nil && card.shotCounter == session.shotCounter
            return sameFileNumber || sameShotCounter
        }
        return true
    }

    /// "Safe to Format" gate for one card.
    public static func gate(_ r: CardReport, resolutions: [String: Set<ResolutionAction>],
                            requireHashVerification: Bool, flagNonCR3Media: Bool = true) -> FormatGate {
        var blockers: [String] = []
        func resolved(_ i: CardItem, _ a: ResolutionAction) -> Bool {
            resolutions[i.resolutionKey(for: a, cardID: r.card.id)]?.contains(a) == true
        }
        if r.scanHadErrors {
            blockers.append("Parts of the card could not be read")
        }
        let ignored = r.count(.ignored)
        let inSession = r.count(.intact) + r.count(.trashed)
        if r.sessionFrameCount == 0 && ignored > 0 {
            blockers.append("No frames in the active session to compare this card against")
        } else if ignored > 0 && inSession == 0 && r.count(.repair) == 0 && r.count(.missing) == 0 {
            let unackedIgnored = r.items(.ignored).filter { !resolved($0, .acknowledged) }.count
            if unackedIgnored > 0 {
                blockers.append("\(unackedIgnored) \(unackedIgnored == 1 ? "frame" : "frames") on this card did not match the active session")
            }
        }
        let repair = r.count(.repair)
        if repair > 0 { blockers.append("\(repair) incomplete \(repair == 1 ? "file" : "files") to repair") }
        let missing = r.items(.missing).filter { !resolved($0, .skipped) }.count
        if missing > 0 { blockers.append("\(missing) missing \(missing == 1 ? "frame" : "frames") to review") }
        let anomalies = r.items.filter { ($0.verdict == .anomaly || $0.verdict == .unreadable) && !resolved($0, .acknowledged) }.count
        if anomalies > 0 { blockers.append("\(anomalies) \(anomalies == 1 ? "anomaly" : "anomalies") to review") }
        if flagNonCR3Media {
            let unackedMedia = r.otherMedia.filter { resolutions[$0.resolutionKey(cardID: r.card.id)]?.contains(.acknowledged) != true }.count
            if unackedMedia > 0 {
                blockers.append("\(unackedMedia) non-CR3 media \(unackedMedia == 1 ? "file" : "files") on card to review")
            }
        }
        if !r.stubsNotOnCard.isEmpty {
            let n = r.stubsNotOnCard.count
            blockers.append("\(n) incomplete \(n == 1 ? "file" : "files") from this time range not on this card")
        }
        if requireHashVerification {
            let unverified = r.items.filter { $0.isHashVerifiable && !resolved($0, .verified) }.count
            if unverified > 0 { blockers.append("\(unverified) \(unverified == 1 ? "frame" : "frames") not yet verified") }
        }
        return FormatGate(blockers: blockers)
    }
}
