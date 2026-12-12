import AppKit
import Observation

/// Tracks whether Capture One is running, and which session it has open.
@MainActor @Observable
final class CaptureOneMonitor {
    private(set) var isRunning = false
    @ObservationIgnored var onTerminate: (() -> Void)?
    @ObservationIgnored private var observers: [NSObjectProtocol] = []

    init() {
        isRunning = Self.runningApp() != nil
        let nc = NSWorkspace.shared.notificationCenter
        for name in [NSWorkspace.didLaunchApplicationNotification, NSWorkspace.didTerminateApplicationNotification] {
            observers.append(nc.addObserver(forName: name, object: nil, queue: .main) { [weak self] note in
                let app = note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication
                guard Self.isCaptureOne(app) else { return }
                let terminated = note.name == NSWorkspace.didTerminateApplicationNotification
                MainActor.assumeIsolated {
                    guard let self else { return }
                    self.isRunning = Self.runningApp() != nil
                    if terminated && !self.isRunning { self.onTerminate?() }
                }
            })
        }
    }

    nonisolated static func isCaptureOne(_ app: NSRunningApplication?) -> Bool {
        guard let app else { return false }
        let id = app.bundleIdentifier?.lowercased() ?? ""
        return id.contains("captureone") || (app.localizedName ?? "").hasPrefix("Capture One")
    }

    static func runningApp() -> NSRunningApplication? {
        NSWorkspace.shared.runningApplications.first { isCaptureOne($0) }
    }

    /// Path of Capture One's current document via AppleScript (asks for Automation permission once).
    /// Runs off the main thread so a busy or modal Capture One instance never blocks Parity's UI.
    func currentDocumentURL() async -> URL? {
        guard let id = Self.runningApp()?.bundleIdentifier else { return nil }
        return await Task.detached(priority: .utility) { () -> URL? in
            let source = """
            tell application id "\(id)"
                if (count of documents) is 0 then return ""
                set p to path of current document
            end tell
            try
                return POSIX path of (p as alias)
            on error
                return p as text
            end try
            """
            var error: NSDictionary?
            guard let result = NSAppleScript(source: source)?.executeAndReturnError(&error).stringValue,
                  result.hasPrefix("/") else { return nil }
            return URL(fileURLWithPath: result)
        }.value
    }
}
