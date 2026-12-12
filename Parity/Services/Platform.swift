import AppKit
import ServiceManagement
import UserNotifications
import Sparkle
import Sentry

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
        for name in [NSWorkspace.didUnmountNotification, NSWorkspace.willUnmountNotification] {
            observers.append(nc.addObserver(forName: name, object: nil, queue: .main) { note in
                guard let url = note.userInfo?[NSWorkspace.volumeURLUserInfoKey] as? URL else { return }
                MainActor.assumeIsolated { onUnmount(url) }
            })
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
    static func requestAuthorization() {
        UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound]) { _, _ in }
    }

    static func post(_ title: String, _ body: String, id: String = UUID().uuidString) {
        let c = UNMutableNotificationContent()
        c.title = title
        c.body = body
        c.sound = .default
        UNUserNotificationCenter.current().add(UNNotificationRequest(identifier: id, content: c, trigger: nil))
    }
}

// MARK: - Sparkle (GitHub Releases appcast, auto-update on)

@MainActor
final class Updater {
    let controller: SPUStandardUpdaterController?

    init() {
        let key = (Bundle.main.object(forInfoDictionaryKey: "SUPublicEDKey") as? String) ?? ""
        // Without a real EdDSA key Sparkle refuses to start; skip so dev builds run cleanly.
        controller = key.count >= 40 ? SPUStandardUpdaterController(startingUpdater: true, updaterDelegate: nil, userDriverDelegate: nil) : nil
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
            o.tracesSampleRate = 0.2
            o.enableAppHangTracking = true
            // Paths contain client and shoot names: scrub them before anything leaves the Mac.
            o.beforeSend = { event in
                event.user = nil
                event.serverName = nil
                event.exceptions?.forEach { e in e.value = e.value.map(scrub) }
                if let m = event.message { event.message = SentryMessage(formatted: scrub(m.formatted)) }
                return event
            }
            o.beforeBreadcrumb = { crumb in
                if let m = crumb.message { crumb.message = scrub(m) }
                return crumb
            }
        }
    }

    static func stop() { SentrySDK.close() }

    static func capture(_ error: Error, context: String) {
        guard SentrySDK.isEnabled else { return }
        SentrySDK.capture(error: error) { scope in scope.setTag(value: context, key: "operation") }
    }

    static func breadcrumb(_ message: String, category: String = "parity") {
        guard SentrySDK.isEnabled else { return }
        let b = Breadcrumb(level: .info, category: category)
        b.message = scrub(message)
        SentrySDK.addBreadcrumb(b)
    }

    static func scrub(_ s: String) -> String {
        s.replacingOccurrences(of: #"(/Users|/Volumes|/private)/[^\s"':,]+"#, with: "<path>", options: .regularExpression)
    }
}
