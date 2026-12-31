import Foundation
import UserNotifications

/// Asks once, on first launch, whether Parity may send alerts. If it's skipped or refused, Settings
/// keeps a button for it.
enum NotificationPermission {
    private static let askedKey = "companion.askedForNotifications"

    /// The first-launch prompt. Does nothing after the first time, or if iOS already has an answer.
    @MainActor
    static func requestOnFirstLaunch(defaults: UserDefaults = .standard) async {
        guard !defaults.bool(forKey: askedKey) else { return }
        defaults.set(true, forKey: askedKey)
        guard await UNUserNotificationCenter.current().notificationSettings().authorizationStatus == .notDetermined else { return }
        await request()
    }

    static func request() async {
        _ = try? await UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound, .badge])
    }
}
