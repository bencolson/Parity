import AppKit
import Observation
import ParityCore

/// Tracks whether Capture One is running, and which session it has open.
@MainActor @Observable
final class CaptureOneMonitor {
    private(set) var isRunning = false
    /// True when macOS denied Automation (Apple Events) permission to query Capture One.
    private(set) var automationDenied = false
    @ObservationIgnored var onLaunch: (() -> Void)?
    @ObservationIgnored var onTerminate: (() -> Void)?
    @ObservationIgnored private var observers: [NSObjectProtocol] = []

    init() {
        isRunning = Self.runningApp() != nil
        let nc = NSWorkspace.shared.notificationCenter
        for name in [NSWorkspace.didLaunchApplicationNotification, NSWorkspace.didTerminateApplicationNotification] {
            observers.append(nc.addObserver(forName: name, object: nil, queue: .main) { [weak self] note in
                let app = note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication
                guard Self.isCaptureOne(app) else { return }
                let launched = note.name == NSWorkspace.didLaunchApplicationNotification
                let terminated = note.name == NSWorkspace.didTerminateApplicationNotification
                MainActor.assumeIsolated {
                    guard let self else { return }
                    self.isRunning = Self.runningApp() != nil
                    if launched && self.isRunning { self.onLaunch?() }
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

    /// Resolves Capture One's currently open session via AppleScript (asks for Automation permission once).
    /// Runs off the main thread so a busy or modal Capture One instance never blocks Parity's UI.
    func currentSession() async -> SessionRef? {
        guard let id = Self.runningApp()?.bundleIdentifier else { return nil }
        let outcome = await Task.detached(priority: .utility) { () -> (session: SessionRef?, denied: Bool) in
            // In Capture One 16+, `path of current document` returns the session's parent folder
            // (e.g. /Users/.../Pictures/) while `name` is "<Session>.cosessiondb" and `captures` is
            // "<Session>/Capture/". Query all three and resolve whichever points to a `.cosessiondb`.
            let source = """
            tell application id "\(id)"
                if (count of documents) is 0 then return ""
                set d to current document
                set n to ""
                try
                    set n to name of d as text
                end try
                set p to missing value
                try
                    set p to path of d
                end try
                set c to missing value
                try
                    set c to captures of d
                end try
            end tell
            set pStr to ""
            if p is not missing value then
                try
                    set pStr to POSIX path of (p as alias)
                on error
                    try
                        set pStr to p as text
                    end try
                end try
            end if
            set cStr to ""
            if c is not missing value then
                try
                    set cStr to POSIX path of (c as alias)
                on error
                    try
                        set cStr to c as text
                    end try
                end try
            end if
            return n & linefeed & pStr & linefeed & cStr
            """
            var error: NSDictionary?
            guard let result = NSAppleScript(source: source)?.executeAndReturnError(&error).stringValue else {
                let code = (error?[NSAppleScript.errorNumber] as? Int) ?? 0
                return (nil, code == -1743)
            }
            let lines = result.components(separatedBy: .newlines)
            let name = lines.indices.contains(0) ? lines[0].trimmingCharacters(in: .whitespaces) : ""
            let parentPath = lines.indices.contains(1) ? lines[1].trimmingCharacters(in: .whitespaces) : ""
            let capturesPath = lines.indices.contains(2) ? lines[2].trimmingCharacters(in: .whitespaces) : ""

            var candidates: [URL] = []
            if parentPath.hasPrefix("/") {
                let parent = URL(fileURLWithPath: parentPath)
                if parent.pathExtension.lowercased() == "cosessiondb" {
                    candidates.append(parent)
                } else {
                    if !name.isEmpty {
                        let stem = (name as NSString).deletingPathExtension
                        if !stem.isEmpty {
                            let sessionDir = parent.appendingPathComponent(stem, isDirectory: true)
                            candidates.append(sessionDir.appendingPathComponent(name))
                            candidates.append(sessionDir)
                        }
                        candidates.append(parent.appendingPathComponent(name))
                    }
                }
            }
            if capturesPath.hasPrefix("/") {
                candidates.append(URL(fileURLWithPath: capturesPath, isDirectory: true))
            }
            if parentPath.hasPrefix("/") {
                let parent = URL(fileURLWithPath: parentPath)
                if parent.pathExtension.lowercased() != "cosessiondb" {
                    candidates.append(parent)
                }
            }

            let fm = FileManager.default
            for url in candidates where fm.fileExists(atPath: url.path) {
                if let session = SessionLocator.session(containing: url) {
                    return (session, false)
                }
            }
            return (nil, false)
        }.value

        automationDenied = outcome.denied
        return outcome.session
    }
}
