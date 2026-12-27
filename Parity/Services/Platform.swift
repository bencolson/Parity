import AppKit
import IOKit.pwr_mgt
import ServiceManagement
import UserNotifications
import Sparkle
import Sentry
import ParityCore

// MARK: - Card mounts

/// Watches for SD / CFexpress mounts and unmounts (any volume with a DCIM folder).
@MainActor
final class VolumeMonitor {
    private var observers: [NSObjectProtocol] = []

    init(onMount: @escaping @MainActor (URL) -> Void, onUnmount: @escaping @MainActor (URL) -> Void) {
        let nc = NSWorkspace.shared.notificationCenter
        observers.append(nc.addObserver(forName: NSWorkspace.didMountNotification, object: nil, queue: .main) { note in
            guard let url = note.userInfo?[NSWorkspace.volumeURLUserInfoKey] as? URL else { return }
            MainActor.assumeIsolated { onMount(url) }
        })
        observers.append(nc.addObserver(forName: NSWorkspace.didUnmountNotification, object: nil, queue: .main) { note in
            guard let url = note.userInfo?[NSWorkspace.volumeURLUserInfoKey] as? URL else { return }
            MainActor.assumeIsolated { onUnmount(url) }
        })
    }
}

enum VolumeEjector {
    /// Ejects a mounted volume via `diskutil eject` (falling back to `diskutil unmount` if the volume
    /// is mounted on a non-ejectable disk). Returns `nil` on success, or a user-facing error string.
    static func eject(_ volumeURL: URL) async -> String? {
        let path = volumeURL.path
        return await Task.detached(priority: .userInitiated) { () -> String? in
            let eject = runDiskutil(["eject", path])
            if eject.status == 0 { return nil }

            // If the volume already disappeared, treat as success.
            if !FileManager.default.fileExists(atPath: path) { return nil }

            // Some multi-partition devices or readers reject `eject` but succeed on `unmount`.
            let unmount = runDiskutil(["unmount", path])
            if unmount.status == 0 || !FileManager.default.fileExists(atPath: path) { return nil }

            let raw = !eject.output.isEmpty ? eject.output : unmount.output
            let firstLine = raw
                .split(whereSeparator: \.isNewline)
                .map { $0.trimmingCharacters(in: .whitespaces) }
                .first { !$0.isEmpty }
            return firstLine ?? "Could not eject \(volumeURL.lastPathComponent)."
        }.value
    }

    private static func runDiskutil(_ args: [String]) -> (status: Int32, output: String) {
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: "/usr/sbin/diskutil")
        proc.arguments = args
        let pipe = Pipe()
        proc.standardOutput = pipe
        proc.standardError = pipe
        do {
            try proc.run()
        } catch {
            return (-1, error.localizedDescription)
        }
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        proc.waitUntilExit()
        let text = String(data: data, encoding: .utf8) ?? ""
        return (proc.terminationStatus, text)
    }
}

// MARK: - Power Assertion Guard

/// Prevents macOS idle system sleep and App Nap while an active backup transfer is running
/// (the display can still sleep). Releases both assertions cleanly on `end()` or `deinit`.
@MainActor
final class PowerAssertionGuard {
    private var processToken: NSObjectProtocol?
    private nonisolated(unsafe) var pmAssertionID: IOPMAssertionID = 0
    private nonisolated(unsafe) var hasPMAssertion = false

    func begin(reason: String) {
        guard processToken == nil else { return }
        processToken = ProcessInfo.processInfo.beginActivity(
            options: [.idleSystemSleepDisabled, .suddenTerminationDisabled, .automaticTerminationDisabled],
            reason: reason
        )
        var id: IOPMAssertionID = 0
        let rc = IOPMAssertionCreateWithName(
            kIOPMAssertPreventUserIdleSystemSleep as CFString,
            IOPMAssertionLevel(kIOPMAssertionLevelOn),
            reason as CFString,
            &id
        )
        if rc == kIOReturnSuccess {
            pmAssertionID = id
            hasPMAssertion = true
        }
    }

    func end() {
        if let token = processToken {
            ProcessInfo.processInfo.endActivity(token)
            processToken = nil
        }
        if hasPMAssertion {
            IOPMAssertionRelease(pmAssertionID)
            pmAssertionID = 0
            hasPMAssertion = false
        }
    }

    deinit {
        if hasPMAssertion {
            IOPMAssertionRelease(pmAssertionID)
        }
    }
}

// MARK: - Launch at login (default on)

enum LaunchAtLogin {
    static var isEnabled: Bool { SMAppService.mainApp.status == .enabled }

    static func set(_ on: Bool) {
        do {
            if on { try SMAppService.mainApp.register() } else { try SMAppService.mainApp.unregister() }
        } catch {
            Diagnostics.capture(error, context: "launch-at-login")
        }
    }
}

// MARK: - Notifications

enum Notifier {
    /// A freshly formatted drive offered as a backup; has a "Use as Backup…" button.
    static let freshDriveCategory = "parity.fresh-drive"
    static let useAsBackupAction = "parity.use-as-backup"
    /// `userInfo` key holding the `BackupSuggestion.id` the notification offers.
    static let suggestionIDKey = "suggestionID"

    static func requestAuthorization() {
        let center = UNUserNotificationCenter.current()
        center.setNotificationCategories([
            UNNotificationCategory(
                identifier: freshDriveCategory,
                actions: [UNNotificationAction(identifier: useAsBackupAction, title: "Use as Backup…", options: [.foreground])],
                intentIdentifiers: []
            ),
        ])
        center.requestAuthorization(options: [.alert, .sound]) { _, _ in }
    }

    static func post(_ title: String, _ body: String, id: String = UUID().uuidString,
                     category: String? = nil, userInfo: [String: String] = [:]) {
        let c = UNMutableNotificationContent()
        c.title = title
        c.body = body
        c.sound = .default
        if let category { c.categoryIdentifier = category }
        c.userInfo = userInfo
        UNUserNotificationCenter.current().add(UNNotificationRequest(identifier: id, content: c, trigger: nil))
    }
}

/// Plays distinct macOS system sounds directly through audio output so critical alerts are still heard
/// when Focus / Do Not Disturb suppresses notification banners.
@MainActor
enum SoundAlerts {
    enum Kind {
        /// Wrong session opened in Capture One, backup-only captures, checksum mismatch, critical low space.
        case critical
        /// Slow backup drive or low disk space warning.
        case warning

        var soundName: String {
            switch self {
            case .critical: return "Basso"
            case .warning: return "Sosumi"
            }
        }
    }

    static func play(_ kind: Kind, enabled: Bool) {
        guard enabled else { return }
        if let sound = NSSound(named: NSSound.Name(kind.soundName)) {
            sound.play()
        } else {
            NSSound.beep()
        }
    }
}

// MARK: - Sparkle (GitHub Releases appcast, auto-update on)

@MainActor
final class Updater: NSObject, SPUUpdaterDelegate {
    nonisolated private static let defaultBetaFeedURL = "https://raw.githubusercontent.com/bencolson/Parity/beta-feed/appcast-beta.xml"
    var controller: SPUStandardUpdaterController?

    override init() {
        super.init()
        let key = (Bundle.main.object(forInfoDictionaryKey: "SUPublicEDKey") as? String) ?? ""
        // Without a real EdDSA key Sparkle refuses to start; skip so dev builds run cleanly.
        controller = key.count >= 40
            ? SPUStandardUpdaterController(startingUpdater: true, updaterDelegate: self, userDriverDelegate: nil)
            : nil
    }

    var isAvailable: Bool { controller != nil }
    func checkForUpdates() { controller?.checkForUpdates(nil) }

    var automaticallyChecks: Bool {
        get { controller?.updater.automaticallyChecksForUpdates ?? false }
        set { controller?.updater.automaticallyChecksForUpdates = newValue }
    }
    var automaticallyDownloads: Bool {
        get { controller?.updater.automaticallyDownloadsUpdates ?? false }
        set { controller?.updater.automaticallyDownloadsUpdates = newValue }
    }

    nonisolated func feedURLString(for updater: SPUUpdater) -> String? {
        guard UserDefaults.standard.bool(forKey: "receiveBetaUpdates") else { return nil }
        if let url = Bundle.main.object(forInfoDictionaryKey: "SUBetaFeedURL") as? String, !url.isEmpty {
            return url
        }
        return Self.defaultBetaFeedURL
    }

    nonisolated func allowedChannels(for updater: SPUUpdater) -> Set<String> {
        UserDefaults.standard.bool(forKey: "receiveBetaUpdates") ? ["beta"] : []
    }
}

// MARK: - Sentry diagnostics

enum Diagnostics {
    static var dsn: String? {
        let v = (Bundle.main.object(forInfoDictionaryKey: "SentryDSN") as? String) ?? ""
        return v.hasPrefix("https://") ? v : nil
    }

    static func start(enabled: Bool) {
        guard enabled, let dsn else { return }
        let info = Bundle.main.infoDictionary ?? [:]
        let version = info["CFBundleShortVersionString"] as? String ?? "0"
        let build = info["CFBundleVersion"] as? String ?? "0"
        SentrySDK.start { o in
            o.dsn = dsn
            o.releaseName = "parity@\(version)+\(build)"
            #if DEBUG
            o.environment = "debug"
            #else
            o.environment = "production"
            #endif
            o.sendDefaultPii = false
            // Never swizzle FileIO or inject `sentry-trace` / `baggage` headers into outgoing HTTP
            // requests (such as Sparkle updates). Keep default release-health session tracking enabled.
            o.enableFileIOTracing = false
            o.enableNetworkTracking = false
            o.enableNetworkBreadcrumbs = false
            o.tracePropagationTargets = []
            o.tracesSampleRate = nil
            o.enableAppHangTracking = true
            // Paths contain client and shoot names: scrub them before anything leaves the Mac.
            o.beforeSend = { event in
                guard UserDefaults.standard.bool(forKey: "sendDiagnostics") else { return nil }
                redact(event)
                return event
            }
            o.beforeBreadcrumb = { crumb in
                guard UserDefaults.standard.bool(forKey: "sendDiagnostics") else { return nil }
                if let m = crumb.message { crumb.message = scrub(m) }
                if let d = crumb.data { crumb.data = d.mapValues(scrubStrings) }
                return crumb
            }
        }
    }

    static func stop() {
        // `beforeSend` drops queued events once `sendDiagnostics` is false; close off-main so
        // SentrySDK.close()'s flush timeout never stalls the UI.
        DispatchQueue.global(qos: .utility).async { SentrySDK.close() }
    }

    /// Removes anything that could name a client, shoot or file. Sentry copies an error's text and
    /// userInfo into the exception, its mechanism and a "user info" context. That text can hold bare
    /// file names, which `scrub` can't recognise, so errors keep only their domain and code.
    static func redact(_ event: Event) {
        event.user = nil
        event.serverName = nil
        event.context?["user info"] = nil
        if let extra = event.extra { event.extra = extra.mapValues(scrubStrings) }
        event.breadcrumbs?.forEach { crumb in
            if let m = crumb.message { crumb.message = scrub(m) }
            if let d = crumb.data { crumb.data = d.mapValues(scrubStrings) }
        }
        event.exceptions?.forEach { e in
            // `meta.error` is Sentry's own copy of just the domain and code, which it groups reports by.
            if let error = e.mechanism?.meta?.error {
                e.value = "Code: \(error.code)"
                e.mechanism?.desc = nil
                e.mechanism?.data = nil
            } else {
                e.value = e.value.map(scrub)
                e.mechanism?.desc = e.mechanism?.desc.map(scrub)
                // Crashes put the system's crash messages in here, next to addresses and durations.
                e.mechanism?.data = e.mechanism?.data?.mapValues(scrubStrings)
            }
        }
        if let m = event.message { event.message = SentryMessage(formatted: scrub(m.formatted)) }
    }

    static func capture(_ error: Error, context: String) {
        guard SentrySDK.isEnabled else { return }
        SentrySDK.capture(error: error) { scope in
            scope.setTag(value: context, key: "operation")
            // `redact` drops the message, so keep the system error number, which names nothing.
            switch error as? ParityError {
            case .io(_, let code), .sourceIO(_, let code): scope.setTag(value: String(code), key: "errno")
            default: break
            }
        }
    }

    /// Reports only an error's domain and code, plus the underlying error's. File errors carry the
    /// path in their description and userInfo, and folder names are client and shoot names.
    static func captureCode(of error: Error, context: String) {
        guard SentrySDK.isEnabled else { return }
        let full = error as NSError
        SentrySDK.capture(error: NSError(domain: full.domain, code: full.code)) { scope in
            scope.setTag(value: context, key: "operation")
            if let cause = full.userInfo[NSUnderlyingErrorKey] as? NSError {
                scope.setTag(value: "\(cause.domain) \(cause.code)", key: "underlying_error")
            }
        }
    }

    /// Open modals, counted because one can open over another (quitting while an alert is up).
    @MainActor private static var openModals = 0

    /// Shows an alert or file panel. A modal holds the main thread until it's answered, which Sentry
    /// would report as an app hang, so hang tracking is paused until the last one closes.
    @MainActor @discardableResult static func runModal(_ alert: NSAlert) -> NSApplication.ModalResponse {
        pausingHangTracking { alert.runModal() }
    }

    @MainActor @discardableResult static func runModal(_ panel: NSSavePanel) -> NSApplication.ModalResponse {
        pausingHangTracking { panel.runModal() }
    }

    @MainActor private static func pausingHangTracking<T>(_ body: () -> T) -> T {
        if openModals == 0 { SentrySDK.pauseAppHangTracking() }
        openModals += 1
        defer {
            openModals -= 1
            if openModals == 0 { SentrySDK.resumeAppHangTracking() }
        }
        return body()
    }

    static func breadcrumb(_ message: String, category: String = "parity") {
        guard SentrySDK.isEnabled else { return }
        let b = Breadcrumb(level: .info, category: category)
        b.message = scrub(message)
        SentrySDK.addBreadcrumb(b)
    }

    /// Known camera, media, sidecar, and Capture One extensions whose bare filenames may name a client
    /// or shoot (including spaces before the extension). Any line containing one is replaced whole.
    private static let sensitiveExtensionPattern =
        #"(?i)\.(?:cr3|cr2|nef|arw|raf|iiq|dng|orf|rw2|pef|srw|jpe?g|png|heic|hif|tiff?|psd|mov|mp4|m4v|mxf|crm|r3d|braw|wav|cos|comask|cosessiondb|xmp|cop|cot|cof|mhl)(?![A-Za-z0-9_])"#

    /// Cuts from the start of a path to the end of the line, and redacts any line naming a known
    /// camera, media, sidecar, or session file (since bare filenames may contain spaces and client names).
    static func scrub(_ s: String) -> String {
        let pathScrubbed = s.replacingOccurrences(
            of: #"(/Users|/Volumes|/private|/tmp|/var|~)/.*"#,
            with: "<path>",
            options: .regularExpression
        )
        return pathScrubbed
            .split(separator: "\n", omittingEmptySubsequences: false)
            .map { line -> String in
                let text = String(line)
                if text.range(of: sensitiveExtensionPattern, options: .regularExpression) != nil {
                    return "<redacted>"
                }
                return text
            }
            .joined(separator: "\n")
    }

    /// `scrub` for every string inside a value, however deeply nested.
    private static func scrubStrings(_ value: Any) -> Any {
        switch value {
        case let s as String: scrub(s)
        case let a as [Any]: a.map(scrubStrings)
        case let d as [String: Any]: d.mapValues(scrubStrings)
        default: value
        }
    }
}
