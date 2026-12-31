import Foundation

/// What a paired iPhone may do. Chosen on the Mac when the pairing code is shown.
public enum CompanionRole: String, Codable, Sendable, CaseIterable {
    /// Status, wrap report, alerts, and starting, pausing or verifying backups.
    case controller
    /// Status, wrap report and alerts only. For a photographer or producer.
    case viewer

    public var displayName: String {
        switch self {
        case .controller: "Controller"
        case .viewer: "Viewer"
        }
    }

    public func allows(_ command: CompanionCommand) -> Bool {
        switch self {
        case .controller: true
        case .viewer: !command.changesBackups
        }
    }
}

/// Something an iPhone asks its Mac to do.
public enum CompanionCommand: String, Codable, Sendable, CaseIterable {
    /// Start a backup to every Sync destination now, as Back Up Now does on the Mac.
    case syncNow
    case pauseBackups
    case resumeBackups
    /// Compare checksums on every connected backup.
    case verifyChecksums
    /// Send a fresh snapshot.
    case refresh

    public var changesBackups: Bool { self != .refresh }

    public var displayName: String {
        switch self {
        case .syncNow: "Back Up Now"
        case .pauseBackups: "Pause"
        case .resumeBackups: "Resume"
        case .verifyChecksums: "Verify Checksums"
        case .refresh: "Refresh"
        }
    }
}

public struct CompanionCommandRequest: Codable, Sendable, Hashable, Identifiable {
    public var id: UUID
    public var command: CompanionCommand
    public var issuedAt: Date

    public init(id: UUID = UUID(), command: CompanionCommand, issuedAt: Date = Date()) {
        self.id = id
        self.command = command
        self.issuedAt = issuedAt
    }
}

/// The Mac's answer to a command.
public struct CompanionCommandResult: Codable, Sendable, Hashable {
    public enum Status: String, Codable, Sendable {
        case accepted
        /// The backup needs a Safety Hold review (backup-only captures, bulk removals, substantial
        /// changes). That can only be approved on the Mac, never from a phone.
        case heldOnMac
        /// A Viewer can't change backups.
        case notAllowed
        /// Nothing to do, or the Mac can't right now (no Sync destinations connected, say).
        case unavailable
    }

    public var requestID: UUID
    public var status: Status
    public var message: String

    public init(requestID: UUID, status: Status, message: String) {
        self.requestID = requestID
        self.status = status
        self.message = message
    }

    /// The answer to any command that would need a Safety Hold approved.
    public static func heldOnMac(_ request: CompanionCommandRequest, volumes: [String] = []) -> Self {
        let on = volumes.isEmpty ? "" : " (\(volumes.joined(separator: ", ")))"
        return .init(requestID: request.id, status: .heldOnMac, message: "Held on Mac\(on) — review on workstation")
    }

    public static func notAllowed(_ request: CompanionCommandRequest, role: CompanionRole) -> Self {
        .init(requestID: request.id, status: .notAllowed,
              message: "This iPhone is paired as a \(role.displayName), so it can't change backups.")
    }

    /// Applies the role rule before the Mac looks at the command at all.
    public static func check(_ request: CompanionCommandRequest, role: CompanionRole) -> Self? {
        role.allows(request.command) ? nil : notAllowed(request, role: role)
    }
}
