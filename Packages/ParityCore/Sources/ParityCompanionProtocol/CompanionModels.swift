import Foundation

// What a paired iPhone sees of a Mac running Parity. The Mac builds a snapshot from its own state
// and sends it, encrypted, whenever something changes; the iPhone only ever renders it. Everything
// here is plain data with no macOS dependencies, so both apps share it.

/// How a line of status should read: the same green / orange / red the Mac's menu uses.
public enum CompanionTone: String, Codable, Sendable, CaseIterable {
    case ok, info, warning, problem, neutral
}

/// One line of status text with its tone, e.g. "All 2,964 checksums match".
public struct CompanionStatusLine: Codable, Sendable, Hashable {
    public var text: String
    public var tone: CompanionTone

    public init(_ text: String, tone: CompanionTone) {
        self.text = text
        self.tone = tone
    }
}

/// The full picture of one Mac at one moment.
public struct CompanionSnapshot: Codable, Sendable, Hashable {
    public var macID: UUID
    public var macName: String
    public var appVersion: String
    public var generatedAt: Date
    public var session: Session?
    public var cards: [Card]
    public var backups: [Backup]
    /// Across all connected backups, e.g. "All 2,964 checksums match".
    public var checksumSummary: CompanionStatusLine?
    /// A backup running right now, if any.
    public var sync: SyncProgress?
    public var timeline: [TimelineDay]
    /// Things that need attention: dropped frames, wrong session open, a held backup.
    public var notices: [Notice]
    /// The wrap report as the Mac copies or exports it.
    public var wrapReport: String?

    public init(
        macID: UUID, macName: String, appVersion: String, generatedAt: Date, session: Session?,
        cards: [Card] = [], backups: [Backup] = [], checksumSummary: CompanionStatusLine? = nil,
        sync: SyncProgress? = nil, timeline: [TimelineDay] = [], notices: [Notice] = [], wrapReport: String? = nil
    ) {
        self.macID = macID
        self.macName = macName
        self.appVersion = appVersion
        self.generatedAt = generatedAt
        self.session = session
        self.cards = cards
        self.backups = backups
        self.checksumSummary = checksumSummary
        self.sync = sync
        self.timeline = timeline
        self.notices = notices
        self.wrapReport = wrapReport
    }

    /// The overall state, for a badge or the Mac switcher: the worst tone anywhere in the snapshot.
    public var overallTone: CompanionTone {
        var tones = notices.map(\.tone) + backups.map(\.health.tone) + cards.map(\.state.tone)
        if let summary = checksumSummary { tones.append(summary.tone) }
        if tones.contains(.problem) { return .problem }
        if tones.contains(.warning) { return .warning }
        if sync != nil { return .info }
        return session == nil ? .neutral : .ok
    }

    public struct Session: Codable, Sendable, Hashable {
        public var name: String
        /// Sessions Parity is following (usually 1).
        public var sessionCount: Int
        public var frameCount: Int
        public var cameras: [Camera]
        public var lastCaptureAt: Date?

        public init(name: String, sessionCount: Int = 1, frameCount: Int, cameras: [Camera] = [], lastCaptureAt: Date? = nil) {
            self.name = name
            self.sessionCount = sessionCount
            self.frameCount = frameCount
            self.cameras = cameras
            self.lastCaptureAt = lastCaptureAt
        }
    }

    public struct Camera: Codable, Sendable, Hashable {
        public var name: String
        public var frames: Int

        public init(name: String, frames: Int) {
            self.name = name
            self.frames = frames
        }
    }

    /// A memory card mounted on the Mac.
    public struct Card: Codable, Sendable, Hashable, Identifiable {
        public var id: String
        public var volumeName: String
        /// e.g. "Wed 30 Dec, 13:20–16:05 · EOS R5m2 #4821"
        public var detail: String
        public var framesInSession: Int
        public var state: CardState

        public init(id: String, volumeName: String, detail: String, framesInSession: Int, state: CardState) {
            self.id = id
            self.volumeName = volumeName
            self.detail = detail
            self.framesInSession = framesInSession
            self.state = state
        }
    }

    public enum CardState: Codable, Sendable, Hashable {
        case checking(fraction: Double?)
        case safeToFormat
        /// Something on the card still needs looking at on the Mac, e.g. "3 missing frames to review".
        case needsReview(String)

        public var tone: CompanionTone {
            switch self {
            case .checking: .info
            case .safeToFormat: .ok
            case .needsReview: .warning
            }
        }
    }

    public enum BackupMode: String, Codable, Sendable {
        case sync, verifyOnly
    }

    /// A backup destination for the active session.
    public struct Backup: Codable, Sendable, Hashable, Identifiable {
        public var id: String
        public var volumeName: String
        public var mode: BackupMode
        public var health: BackupHealth
        /// e.g. "1,482 CR3 · checksums match · 2 min ago"
        public var detail: String
        public var freeBytes: Int64?
        public var capacityBytes: Int64?
        public var lastVerifiedAt: Date?
        /// Stored on the same drive as the session, so it won't survive that drive failing.
        public var isOnSessionDrive: Bool
        /// True when nominated as a clean client deliverable drive (no `_Parity` archive, previews included).
        public var isClientDrive: Bool = false
        /// Set when a wrap handover confirmation has been run for this client drive (`true` = ready).
        public var clientHandoverReady: Bool? = nil
        /// Why this backup has stopped or needs attention, and how to sort it out on the Mac.
        public var issue: Issue?

        public init(
            id: String, volumeName: String, mode: BackupMode, health: BackupHealth, detail: String,
            freeBytes: Int64? = nil, capacityBytes: Int64? = nil, lastVerifiedAt: Date? = nil,
            isOnSessionDrive: Bool = false, isClientDrive: Bool = false, clientHandoverReady: Bool? = nil,
            issue: Issue? = nil
        ) {
            self.id = id
            self.volumeName = volumeName
            self.mode = mode
            self.health = health
            self.detail = detail
            self.freeBytes = freeBytes
            self.capacityBytes = capacityBytes
            self.lastVerifiedAt = lastVerifiedAt
            self.isOnSessionDrive = isOnSessionDrive
            self.isClientDrive = isClientDrive
            self.clientHandoverReady = clientHandoverReady
            self.issue = issue
        }

        private enum CodingKeys: String, CodingKey {
            case id, volumeName, mode, health, detail, freeBytes, capacityBytes, lastVerifiedAt
            case isOnSessionDrive, isClientDrive, clientHandoverReady, issue
        }

        public init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            id = try c.decode(String.self, forKey: .id)
            volumeName = try c.decode(String.self, forKey: .volumeName)
            mode = try c.decode(BackupMode.self, forKey: .mode)
            health = try c.decode(BackupHealth.self, forKey: .health)
            detail = try c.decode(String.self, forKey: .detail)
            freeBytes = try c.decodeIfPresent(Int64.self, forKey: .freeBytes)
            capacityBytes = try c.decodeIfPresent(Int64.self, forKey: .capacityBytes)
            lastVerifiedAt = try c.decodeIfPresent(Date.self, forKey: .lastVerifiedAt)
            isOnSessionDrive = try c.decodeIfPresent(Bool.self, forKey: .isOnSessionDrive) ?? false
            isClientDrive = try c.decodeIfPresent(Bool.self, forKey: .isClientDrive) ?? false
            clientHandoverReady = try c.decodeIfPresent(Bool.self, forKey: .clientHandoverReady)
            issue = try c.decodeIfPresent(Issue.self, forKey: .issue)
        }

        /// Fraction of the drive in use, when its size is known.
        public var usedFraction: Double? {
            guard let free = freeBytes, let capacity = capacityBytes, capacity > 0 else { return nil }
            return min(1, max(0, Double(capacity - free) / Double(capacity)))
        }
    }

    /// The explanation behind a held or failing backup. Some decisions (a Safety Hold above all) can
    /// only be made on the Mac, so `stepsOnMac` says exactly where to go there.
    public struct Issue: Codable, Sendable, Hashable {
        /// e.g. "Held for review"
        public var title: String
        /// What happened and why Parity stopped, in a sentence or two.
        public var explanation: String
        /// What's at stake if it's left, e.g. "Shuttle isn't being backed up until this is reviewed."
        public var consequence: String?
        /// Numbered steps to resolve it in Parity on the Mac.
        public var stepsOnMac: [String]
        /// Specific files involved, if there are only a few worth naming.
        public var examples: [String]

        public init(title: String, explanation: String, consequence: String? = nil, stepsOnMac: [String], examples: [String] = []) {
            self.title = title
            self.explanation = explanation
            self.consequence = consequence
            self.stepsOnMac = stepsOnMac
            self.examples = examples
        }
    }

    public enum BackupHealth: String, Codable, Sendable, Hashable {
        /// Every frame copied and verified.
        case verified
        /// Copying or checking right now.
        case working
        /// Frames not copied yet, or checksums still to compare.
        case behind
        /// Held for review on the Mac (Safety Hold).
        case held
        /// Damaged copies, checksum mismatches, errors or a full drive.
        case problem
        case notConnected

        public var tone: CompanionTone {
            switch self {
            case .verified: .ok
            case .working: .info
            case .behind, .held: .warning
            case .problem: .problem
            case .notConnected: .neutral
            }
        }
    }

    public struct SyncProgress: Codable, Sendable, Hashable {
        public var volumeName: String
        /// e.g. "Copying files", "Comparing checksums"
        public var phase: String
        public var fraction: Double
        public var filesDone: Int
        public var filesTotal: Int
        public var bytesPerSecond: Double?
        public var secondsRemaining: Double?
        public var isPaused: Bool

        public init(
            volumeName: String, phase: String, fraction: Double, filesDone: Int, filesTotal: Int,
            bytesPerSecond: Double? = nil, secondsRemaining: Double? = nil, isPaused: Bool = false
        ) {
            self.volumeName = volumeName
            self.phase = phase
            self.fraction = fraction
            self.filesDone = filesDone
            self.filesTotal = filesTotal
            self.bytesPerSecond = bytesPerSecond
            self.secondsRemaining = secondsRemaining
            self.isPaused = isPaused
        }
    }

    /// One shooting day, reduced to counts so the iPhone can draw the same bars as the Mac's timeline.
    public struct TimelineDay: Codable, Sendable, Hashable, Identifiable {
        public var id: String { label }
        /// e.g. "Wed 30 Dec"
        public var label: String
        public var frames: Int
        public var firstCapture: Date?
        public var lastCapture: Date?
        public var cameras: [TimelineCamera]
        public var status: CompanionStatusLine

        public init(label: String, frames: Int, firstCapture: Date? = nil, lastCapture: Date? = nil,
                    cameras: [TimelineCamera], status: CompanionStatusLine) {
            self.label = label
            self.frames = frames
            self.firstCapture = firstCapture
            self.lastCapture = lastCapture
            self.cameras = cameras
            self.status = status
        }
    }

    public struct TimelineCamera: Codable, Sendable, Hashable, Identifiable {
        public var id: String { name }
        public var name: String
        /// Session frames by state.
        public var verified: Int
        public var unchecked: Int
        public var incomplete: Int
        /// Backup frames by state.
        public var checksumOK: Int
        public var copied: Int
        public var notCopied: Int

        public init(name: String, verified: Int, unchecked: Int, incomplete: Int, checksumOK: Int, copied: Int, notCopied: Int) {
            self.name = name
            self.verified = verified
            self.unchecked = unchecked
            self.incomplete = incomplete
            self.checksumOK = checksumOK
            self.copied = copied
            self.notCopied = notCopied
        }

        public var sessionTotal: Int { verified + unchecked + incomplete }
        public var backupTotal: Int { checksumOK + copied + notCopied }
    }

    public struct Notice: Codable, Sendable, Hashable, Identifiable {
        public var id: String
        public var tone: CompanionTone
        public var text: String

        public init(id: String, tone: CompanionTone, text: String) {
            self.id = id
            self.tone = tone
            self.text = text
        }
    }
}
