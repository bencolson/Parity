import Foundation

/// Why a card frame isn't in the session: where it lives, what Capture One received around it, and the
/// likely explanation.
public struct FrameDiagnosis: Sendable, Hashable {
    public struct SessionFrame: Sendable, Hashable {
        public var url: URL
        /// "Session name/Capture/…/file.CR3".
        public var location: String
        public var fileNumber: UInt32?
        public var realTime: Date?
        public var size: UInt64
        public var inTrash: Bool
    }

    public var cardFile: URL
    /// Path on the card, e.g. "DCIM/100EOSR5/IMG_0042.CR3".
    public var cardPath: String
    public var size: UInt64
    public var bodyLabel: String
    public var fileNumber: UInt32?
    public var realTime: Date?
    /// The camera's own timestamp, when Parity corrected for its clock.
    public var cameraClock: String?
    public var clockOffset: TimeInterval
    /// Nearest frames from the same body in the session (Trash included), by capture time.
    public var before: SessionFrame?
    public var after: SessionFrame?
    /// Session files that share this file name but are a different photo.
    public var sameName: [SessionFrame]
    /// Plain-language explanations, most likely first.
    public var findings: [String]
    /// Where Recover would put it, relative to the session.
    public var recoverTo: String?
}

public enum FrameDiagnostics {
    /// Minutes between a frame and its nearest session neighbour beyond which the stretch probably
    /// wasn't tethered or imported at all.
    static let untetheredGap: TimeInterval = 10 * 60

    public static func diagnose(_ item: CardItem, project: ProjectSnapshot, preferNeighborFolder: Bool = false) -> FrameDiagnosis {
        let f = item.file
        let meta = f.metadata
        let body = meta?.bodyID
        let number = meta?.fileNumber
        let offset = body.map { project.clock.offset(for: $0) } ?? 0

        func frame(_ s: SessionFile) -> FrameDiagnosis.SessionFrame {
            let rel = s.relativeFolder.isEmpty ? s.url.lastPathComponent : "\(s.relativeFolder)/\(s.url.lastPathComponent)"
            let real = s.metadata.flatMap { m in m.cameraTime.map { project.clock.realTime(cameraTime: $0, body: m.bodyID) } }
            return .init(url: s.url, location: "\(s.session.name)/\(rel)", fileNumber: s.metadata?.fileNumber,
                         realTime: real, size: s.size, inTrash: s.bucket == .trash)
        }

        // Neighbours from the same body, Trash included: a trashed frame still arrived.
        var before: SessionFile?, after: SessionFile?
        if let body, let t = meta?.cameraTime {
            for s in project.files {
                guard let m = s.metadata, m.bodyID == body, let st = m.cameraTime, st != t else { continue }
                if st < t {
                    if before?.metadata?.cameraTime.map({ st > $0 }) ?? true { before = s }
                } else if after?.metadata?.cameraTime.map({ st < $0 }) ?? true {
                    after = s
                }
            }
        }

        let name = f.url.lastPathComponent.lowercased()
        let sameName = project.files
            .filter { $0.url.lastPathComponent.lowercased() == name && $0.key != f.key }
            .map(frame)

        let b = before.map(frame), a = after.map(frame)
        var findings: [String] = []
        let label = meta?.bodyLabel ?? "this camera"

        if let b, let a {
            var absent: Int64 = 1
            if let meta, let bm = before?.metadata, let am = after?.metadata {
                let sequence = ShotSequence(
                    project.files.compactMap(\.metadata)
                        + project.otherImages.compactMap(\.metadata)
                        + [meta]
                )
                if let toFrame = sequence.distance(from: bm, to: meta), toFrame > 0,
                   let toAfter = sequence.distance(from: meta, to: am), toAfter > 0 {
                    absent = toFrame + toAfter - 1
                }
            }
            if absent > 1 {
                findings.append("Capture One has no frames from \(label) between \(b.location.lastPathComponentOnly) and \(a.location.lastPathComponentOnly): "
                    + "\(absent) frames in a row are missing, which points to a dropped transfer rather than a deletion.")
            } else {
                findings.append("The frames either side of it reached Capture One, but this one isn't in the session or its Trash. "
                    + "That usually means it was deleted in Capture One and the Trash was emptied, or its transfer failed without leaving a proxy.")
            }
        } else if b != nil, a == nil {
            findings.append("It was shot after the last frame Capture One received from \(label). The transfer or tether may have stopped.")
        } else if b == nil, a != nil {
            findings.append("It was shot before the first frame Capture One received from \(label). It may predate tethering.")
        } else if b == nil, a == nil {
            findings.append("The session has no other frames from \(label).")
        }

        if let rt = item.realTime {
            let gaps = [b?.realTime.map { rt.timeIntervalSince($0) }, a?.realTime.map { $0.timeIntervalSince(rt) }].compactMap { $0 }
            if let nearest = gaps.min(), nearest > untetheredGap {
                findings.append("The nearest session frame from \(label) is \(Int(nearest / 60)) minutes away, so this stretch may not have been tethered or imported.")
            }
        }

        if !sameName.isEmpty {
            let where_ = sameName.map(\.location).joined(separator: ", ")
            findings.append("The session has a different photo with the same file name (\(where_)). "
                + "Its capture time or size doesn't match, so the camera's file numbering was probably reset or reused.")
        }

        let cameraClock: String? = offset != 0 ? meta?.dateTimeOriginal : nil
        return FrameDiagnosis(
            cardFile: f.url, cardPath: f.relativePath, size: f.size, bodyLabel: meta?.bodyLabel ?? "Unknown camera",
            fileNumber: number, realTime: item.realTime, cameraClock: cameraClock, clockOffset: offset,
            before: b, after: a, sameName: sameName, findings: findings,
            recoverTo: item.plan.map { "\($0.session.name)/\($0.targetRelativeLabel(preferNeighborFolder: preferNeighborFolder))" })
    }
}

private extension String {
    var lastPathComponentOnly: String { (self as NSString).lastPathComponent }
}
