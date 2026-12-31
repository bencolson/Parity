import Foundation
import Observation
import ParityCore

/// User preferences, persisted in UserDefaults.
@MainActor @Observable
final class AppSettings {
    private let d = AppSettings.store

    /// Where preferences live. Debug builds can use a separate suite (`PARITY_DEFAULTS_SUITE`) so a
    /// test run never touches real settings; launch arguments still override it as usual.
    // UserDefaults is thread-safe; Swift just can't see that.
    nonisolated(unsafe) static let store: UserDefaults = {
        #if DEBUG
        if let suite = ProcessInfo.processInfo.environment["PARITY_DEFAULTS_SUITE"], let isolated = UserDefaults(suiteName: suite) {
            return isolated
        }
        if AppModel.isRunningForPreviews, let previews = UserDefaults(suiteName: "com.paritycapture.Parity.previews") {
            return previews
        }
        #endif
        return .standard
    }()

    var projectRoots: [URL] {
        didSet { d.set(projectRoots.map(\.path), forKey: "projectRoots") }
    }
    /// Automatically include the session currently open in Capture One.
    var followCaptureOne: Bool { didSet { d.set(followCaptureOne, forKey: "followCaptureOne") } }
    /// Seconds to wait before flagging an unreplaced proxy stub as an incomplete transfer.
    var proxyGracePeriod: Double { didSet { d.set(proxyGracePeriod, forKey: "proxyGracePeriod") } }
    /// Warn about jumps in a camera's shot counter (frames that never transferred).
    var detectDroppedFrames: Bool { didSet { d.set(detectDroppedFrames, forKey: "detectDroppedFrames") } }
    /// Scan the entire card for non-CR3 media (MP4, CRM, JPG, HIF, WAV, etc.) and block Safe to Format until reviewed.
    var flagNonCR3Media: Bool { didSet { d.set(flagNonCR3Media, forKey: "flagNonCR3Media") } }
    /// Recover missing frames into the neighboring Capture subfolder instead of Capture/Recovered.
    var recoverToNeighborFolder: Bool { didSet { d.set(recoverToNeighborFolder, forKey: "recoverToNeighborFolder") } }
    /// Full-file xxHash64 of every intact frame against its card copy (slower; valid CR3s are trusted otherwise).
    var hashVerifyAll: Bool { didSet { d.set(hashVerifyAll, forKey: "hashVerifyAll") } }
    /// Compare backup checksums automatically whenever shooting is idle.
    var hashVerifyBackups: Bool { didSet { d.set(hashVerifyBackups, forKey: "hashVerifyBackups") } }
    /// Automatically continue syncing opted-in backup destinations when shooting pauses or drives connect.
    var autoSyncBackups: Bool { didSet { d.set(autoSyncBackups, forKey: "autoSyncBackups") } }
    /// Seconds without session activity before automatic backups and idle checksums start.
    var autoBackupIdleDelay: Double { didSet { d.set(autoBackupIdleDelay, forKey: "autoBackupIdleDelay") } }
    /// Move removed files to `<Backup>/_Parity/<timestamp>/` instead of deleting them.
    var archiveRemovedBackupFiles: Bool { didSet { d.set(archiveRemovedBackupFiles, forKey: "archiveRemovedBackupFiles") } }
    /// Move previous versions of overwritten files to `_Parity` before replacing them.
    var archiveReplacedBackupFiles: Bool { didSet { d.set(archiveReplacedBackupFiles, forKey: "archiveReplacedBackupFiles") } }
    /// Include Capture One preview caches (`CaptureOne/Cache` — `.cop`, `.cot`, `.cof`) in backups.
    var includeCaptureOneCaches: Bool { didSet { d.set(includeCaptureOneCaches, forKey: "includeCaptureOneCaches") } }
    /// Sync multiple connected backup drives at the same time instead of one after another.
    var syncBackupsSimultaneously: Bool { didSet { d.set(syncBackupsSimultaneously, forKey: "syncBackupsSimultaneously") } }
    var keepTransferLogsOnBackups: Bool { didSet { d.set(keepTransferLogsOnBackups, forKey: "keepTransferLogsOnBackups") } }
    /// Suggest creating matching session folders under the same parent directory on known backup drives.
    var suggestPatternBackups: Bool { didSet { d.set(suggestPatternBackups, forKey: "suggestPatternBackups") } }
    /// Offer a drive that was just formatted (and is at least `freshDriveMinimumGB`) as a backup.
    var offerFreshDrives: Bool { didSet { d.set(offerFreshDrives, forKey: "offerFreshDrives") } }
    var freshDriveMinimumGB: Int { didSet { d.set(freshDriveMinimumGB, forKey: "freshDriveMinimumGB") } }
    /// The smallest freshly formatted drive offered, in bytes. Drives sold as "1 TB" format to a little
    /// less, so the nominal size is relaxed by 10%.
    var freshDriveMinimumBytes: Int64 { Int64(freshDriveMinimumGB) * 900_000_000 }
    /// Offer to delete verified frames from the card.
    var allowCardDeletion: Bool { didSet { d.set(allowCardDeletion, forKey: "allowCardDeletion") } }
    /// xxHash64 card vs session before every card deletion.
    var hashBeforeDelete: Bool { didSet { d.set(hashBeforeDelete, forKey: "hashBeforeDelete") } }
    /// Clear Capture One's cached previews for repaired files so they regenerate.
    var regeneratePreviews: Bool { didSet { d.set(regeneratePreviews, forKey: "regeneratePreviews") } }
    var sendDiagnostics: Bool { didSet { d.set(sendDiagnostics, forKey: "sendDiagnostics") } }
    var notify: Bool { didSet { d.set(notify, forKey: "notify") } }
    /// Play a distinct system alert sound for critical issues even when Focus hides banners.
    var playAlertSounds: Bool { didSet { d.set(playAlertSounds, forKey: "playAlertSounds") } }
    /// Opt in to Sparkle pre-release beta updates via the separate beta appcast feed.
    var receiveBetaUpdates: Bool { didSet { d.set(receiveBetaUpdates, forKey: "receiveBetaUpdates") } }
    /// Advertise this Mac on the local network for paired Parity Squawk iOS/iPadOS devices.
    var squawkEnabled: Bool { didSet { d.set(squawkEnabled, forKey: "squawkEnabled") } }

    /// How backups added from now on are used: empty asks each time, otherwise a `BackupSyncMode` raw value.
    var newBackupMode: String { didSet { d.set(newBackupMode, forKey: "newBackupMode") } }
    var defaultNewBackupMode: BackupSyncMode? { BackupSyncMode(rawValue: newBackupMode) }

    // Advanced sync tuning. 0 means automatic: chosen for each drive.
    var smallFileLimitKB: Int { didSet { d.set(smallFileLimitKB, forKey: "smallFileLimitKB") } }
    var smallFileWorkers: Int { didSet { d.set(smallFileWorkers, forKey: "smallFileWorkers") } }
    var smallFileBatch: Int { didSet { d.set(smallFileBatch, forKey: "smallFileBatch") } }
    var largeFileBlockMB: Int { didSet { d.set(largeFileBlockMB, forKey: "largeFileBlockMB") } }
    /// 0 automatic, 1 verify while the next file copies, 2 verify before the next file starts.
    var largeFileVerifyOrder: Int { didSet { d.set(largeFileVerifyOrder, forKey: "largeFileVerifyOrder") } }

    var syncTuning: IoTuningOverrides {
        func chosen(_ v: Int) -> Int? { v > 0 ? v : nil }
        return IoTuningOverrides(
            smallFileThresholdBytes: chosen(smallFileLimitKB).map { UInt64($0) << 10 },
            smallFileWorkers: chosen(smallFileWorkers),
            smallFileFlushBatch: chosen(smallFileBatch),
            slabBytes: chosen(largeFileBlockMB).map { $0 << 20 },
            pipelineVerification: chosen(largeFileVerifyOrder).map { $0 == 1 }
        )
    }

    func resetSyncTuning() {
        smallFileLimitKB = 0
        smallFileWorkers = 0
        smallFileBatch = 0
        largeFileBlockMB = 0
        largeFileVerifyOrder = 0
    }

    /// External backup session destinations configured by the user.
    var backupDestinations: [BackupDestination] {
        didSet {
            if let data = try? JSONEncoder().encode(backupDestinations) {
                d.set(data, forKey: "backupDestinations")
            }
        }
    }

    /// Auto-discovered backup suggestions the user dismissed.
    var dismissedBackupSuggestions: Set<String> {
        didSet { d.set(Array(dismissedBackupSuggestions).sorted(), forKey: "dismissedBackupSuggestions") }
    }

    init() {
        Self.migrateLegacyPreferencesIfNeeded(into: d)
        d.register(defaults: [
            "followCaptureOne": true,
            "proxyGracePeriod": 90.0,
            "detectDroppedFrames": true,
            "flagNonCR3Media": true,
            "recoverToNeighborFolder": false,
            "hashVerifyAll": false,
            "hashVerifyBackups": true,
            "autoSyncBackups": true,
            "autoBackupIdleDelay": BackupIdleDelay.defaultSeconds,
            "archiveRemovedBackupFiles": true,
            "archiveReplacedBackupFiles": true,
            "includeCaptureOneCaches": false,
            "syncBackupsSimultaneously": false,
            "keepTransferLogsOnBackups": true,
            "suggestPatternBackups": true,
            "offerFreshDrives": true,
            "freshDriveMinimumGB": 1000,
            "allowCardDeletion": false,
            "hashBeforeDelete": true,
            "regeneratePreviews": true,
            "sendDiagnostics": true,
            "notify": true,
            "playAlertSounds": true,
            "receiveBetaUpdates": false,
            "squawkEnabled": true,
        ])
        projectRoots = (d.stringArray(forKey: "projectRoots") ?? []).map { URL(fileURLWithPath: $0, isDirectory: true) }
        followCaptureOne = d.bool(forKey: "followCaptureOne")
        proxyGracePeriod = d.double(forKey: "proxyGracePeriod")
        detectDroppedFrames = d.bool(forKey: "detectDroppedFrames")
        flagNonCR3Media = d.bool(forKey: "flagNonCR3Media")
        recoverToNeighborFolder = d.bool(forKey: "recoverToNeighborFolder")
        hashVerifyAll = d.bool(forKey: "hashVerifyAll")
        hashVerifyBackups = d.bool(forKey: "hashVerifyBackups")
        autoSyncBackups = d.bool(forKey: "autoSyncBackups")
        autoBackupIdleDelay = BackupIdleDelay.clamped(d.double(forKey: "autoBackupIdleDelay"))
        archiveRemovedBackupFiles = d.bool(forKey: "archiveRemovedBackupFiles")
        archiveReplacedBackupFiles = d.bool(forKey: "archiveReplacedBackupFiles")
        includeCaptureOneCaches = d.bool(forKey: "includeCaptureOneCaches")
        syncBackupsSimultaneously = d.bool(forKey: "syncBackupsSimultaneously")
        keepTransferLogsOnBackups = d.bool(forKey: "keepTransferLogsOnBackups")
        suggestPatternBackups = d.bool(forKey: "suggestPatternBackups")
        offerFreshDrives = d.bool(forKey: "offerFreshDrives")
        freshDriveMinimumGB = d.integer(forKey: "freshDriveMinimumGB")
        allowCardDeletion = d.bool(forKey: "allowCardDeletion")
        hashBeforeDelete = d.bool(forKey: "hashBeforeDelete")
        regeneratePreviews = d.bool(forKey: "regeneratePreviews")
        sendDiagnostics = d.bool(forKey: "sendDiagnostics")
        notify = d.bool(forKey: "notify")
        playAlertSounds = d.bool(forKey: "playAlertSounds")
        receiveBetaUpdates = d.bool(forKey: "receiveBetaUpdates")
        squawkEnabled = d.bool(forKey: "squawkEnabled")
        newBackupMode = d.string(forKey: "newBackupMode") ?? ""
        smallFileLimitKB = d.integer(forKey: "smallFileLimitKB")
        smallFileWorkers = d.integer(forKey: "smallFileWorkers")
        smallFileBatch = d.integer(forKey: "smallFileBatch")
        largeFileBlockMB = d.integer(forKey: "largeFileBlockMB")
        largeFileVerifyOrder = d.integer(forKey: "largeFileVerifyOrder")
        if let data = d.data(forKey: "backupDestinations"),
           let decoded = try? JSONDecoder().decode([BackupDestination].self, from: data) {
            backupDestinations = decoded.uniquedByID()
        } else {
            backupDestinations = []
        }
        dismissedBackupSuggestions = Set(d.stringArray(forKey: "dismissedBackupSuggestions") ?? [])
    }

    /// One-time defaults applied on first launch (e.g. launch at login = on).
    func consumeFirstLaunch() -> Bool {
        guard !d.bool(forKey: "didFirstLaunch") else { return false }
        d.set(true, forKey: "didFirstLaunch")
        return true
    }

    /// Migrates preferences and configured backup destinations once from the legacy
    /// `com.bencolson.Parity` bundle identifier into `com.paritycapture.Parity`.
    private static func migrateLegacyPreferencesIfNeeded(into target: UserDefaults) {
        let markerKey = "didMigrateFromLegacyBundleID"
        guard !target.bool(forKey: markerKey) else { return }
        #if DEBUG
        // An isolated test run starts from defaults, not a copy of the real legacy settings.
        if ProcessInfo.processInfo.environment["PARITY_DEFAULTS_SUITE"] != nil || AppModel.isRunningForPreviews { return }
        #endif
        defer { target.set(true, forKey: markerKey) }
        guard Bundle.main.bundleIdentifier != "com.bencolson.Parity",
              let legacy = UserDefaults(suiteName: "com.bencolson.Parity") else { return }
        let keys = [
            "projectRoots", "followCaptureOne", "proxyGracePeriod", "detectDroppedFrames",
            "flagNonCR3Media", "recoverToNeighborFolder", "hashVerifyAll", "hashVerifyBackups",
            "autoSyncBackups", "autoBackupIdleDelay", "archiveRemovedBackupFiles",
            "archiveReplacedBackupFiles", "includeCaptureOneCaches", "syncBackupsSimultaneously",
            "keepTransferLogsOnBackups", "suggestPatternBackups", "offerFreshDrives",
            "freshDriveMinimumGB", "allowCardDeletion", "hashBeforeDelete", "regeneratePreviews",
            "sendDiagnostics", "notify", "playAlertSounds", "receiveBetaUpdates", "squawkEnabled",
            "newBackupMode", "smallFileLimitKB", "smallFileWorkers", "smallFileBatch",
            "largeFileBlockMB", "largeFileVerifyOrder", "backupDestinations",
            "dismissedBackupSuggestions", "didFirstLaunch",
        ]
        for key in keys where target.object(forKey: key) == nil {
            if let value = legacy.object(forKey: key) {
                target.set(value, forKey: key)
            }
        }
    }
}
