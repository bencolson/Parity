import Foundation

/// The kinds of alert a Mac can push. Each can be turned off on the iPhone.
public enum CompanionAlertCategory: String, Codable, Sendable, CaseIterable, Identifiable {
    case wrongSession
    case droppedFrames
    case incompleteTransfers
    case lowSpace
    case backupHeld
    case checksumMismatch
    case slowDrive
    case backupFailed
    case backupFinished
    case newDrive

    public var id: String { rawValue }

    public var displayName: String {
        switch self {
        case .wrongSession: "Wrong session open"
        case .droppedFrames: "Dropped frames"
        case .incompleteTransfers: "Incomplete transfers"
        case .lowSpace: "Backup drive low on space"
        case .backupHeld: "Backup held for review"
        case .checksumMismatch: "Checksum mismatch"
        case .slowDrive: "Slow backup drive"
        case .backupFailed: "Backup errors"
        case .backupFinished: "Backup finished"
        case .newDrive: "Newly formatted drive"
        }
    }

    public var detail: String {
        switch self {
        case .wrongSession: "Capture One has a backup copy open instead of the session."
        case .droppedFrames: "Frame numbers are missing from the session."
        case .incompleteTransfers: "Wireless transfers left incomplete RAW files."
        case .lowSpace: "A backup drive is running out of room."
        case .backupHeld: "A backup is waiting for review on the Mac."
        case .checksumMismatch: "A backup copy doesn't match the session."
        case .slowDrive: "A drive has slowed to under half its usual speed."
        case .backupFailed: "A backup finished with errors."
        case .backupFinished: "A backup finished and was verified."
        case .newDrive: "A drive was just formatted and can be used as a backup."
        }
    }

    /// Breaks through Focus as a Time Sensitive notification. Kept for problems that can cost frames.
    public var isTimeSensitive: Bool {
        switch self {
        case .wrongSession, .droppedFrames, .incompleteTransfers, .lowSpace, .checksumMismatch: true
        case .backupHeld, .slowDrive, .backupFailed, .backupFinished, .newDrive: false
        }
    }

    /// Whether a new pairing starts with this alert switched on.
    public var isOnByDefault: Bool { self != .backupFinished }
}

/// One alert as it travels inside an encrypted envelope. Push notifications carry only the envelope;
/// the iPhone's notification extension opens it, so Apple and the relay never see the text.
public struct CompanionAlert: Codable, Sendable, Hashable, Identifiable {
    public var id: UUID
    public var macID: UUID
    public var category: CompanionAlertCategory
    public var title: String
    public var body: String
    public var postedAt: Date

    public init(id: UUID = UUID(), macID: UUID, category: CompanionAlertCategory, title: String, body: String, postedAt: Date = Date()) {
        self.id = id
        self.macID = macID
        self.category = category
        self.title = title
        self.body = body
        self.postedAt = postedAt
    }
}
