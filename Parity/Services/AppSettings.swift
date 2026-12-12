import Foundation
import Observation

/// User preferences, persisted in UserDefaults.
@MainActor @Observable
final class AppSettings {
    private let d = UserDefaults.standard

    var projectRoots: [URL] {
        didSet { d.set(projectRoots.map(\.path), forKey: "projectRoots") }
    }
    /// Automatically include the session currently open in Capture One.
    var followCaptureOne: Bool { didSet { d.set(followCaptureOne, forKey: "followCaptureOne") } }
    /// Full-file xxHash64 of every intact shot against its card copy (slower; valid CR3s are trusted otherwise).
    var hashVerifyAll: Bool { didSet { d.set(hashVerifyAll, forKey: "hashVerifyAll") } }
    /// Offer to delete verified shots from the card.
    var allowCardDeletion: Bool { didSet { d.set(allowCardDeletion, forKey: "allowCardDeletion") } }
    /// xxHash64 card vs session before every card deletion.
    var hashBeforeDelete: Bool { didSet { d.set(hashBeforeDelete, forKey: "hashBeforeDelete") } }
    /// Clear Capture One's cached previews for rebuilt files so they regenerate.
    var regeneratePreviews: Bool { didSet { d.set(regeneratePreviews, forKey: "regeneratePreviews") } }
    var sendDiagnostics: Bool { didSet { d.set(sendDiagnostics, forKey: "sendDiagnostics") } }
    var notify: Bool { didSet { d.set(notify, forKey: "notify") } }

    init() {
        d.register(defaults: [
            "followCaptureOne": true,
            "hashVerifyAll": false,
            "allowCardDeletion": false,
            "hashBeforeDelete": true,
            "regeneratePreviews": true,
            "sendDiagnostics": true,
            "notify": true,
        ])
        projectRoots = (d.stringArray(forKey: "projectRoots") ?? []).map { URL(fileURLWithPath: $0, isDirectory: true) }
        followCaptureOne = d.bool(forKey: "followCaptureOne")
        hashVerifyAll = d.bool(forKey: "hashVerifyAll")
        allowCardDeletion = d.bool(forKey: "allowCardDeletion")
        hashBeforeDelete = d.bool(forKey: "hashBeforeDelete")
        regeneratePreviews = d.bool(forKey: "regeneratePreviews")
        sendDiagnostics = d.bool(forKey: "sendDiagnostics")
        notify = d.bool(forKey: "notify")
    }

    /// One-time defaults applied on first launch (e.g. launch at login = on).
    func consumeFirstLaunch() -> Bool {
        guard !d.bool(forKey: "didFirstLaunch") else { return false }
        d.set(true, forKey: "didFirstLaunch")
        return true
    }
}
