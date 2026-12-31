#if DEBUG
import Foundation
import ParityCore

// Sample data for Xcode Previews. Previews run with their own preferences suite, a throwaway index
// in the temporary folder and no Keychain or Sparkle (see `AppModel.isRunningForPreviews`), so
// nothing here can reach real settings, sessions or drives.

extension AppModel {
    /// A model with a sample session and, optionally, three backup drives in different states.
    @MainActor static func preview(backups: Bool = true) -> AppModel {
        let model = AppModel()
        let session = previewSession()
        model.project = ProjectScanner.scan(sessions: [session], store: nil)
        model.c1Session = session
        if backups {
            let frames = 1_482
            func status(_ volume: String, matched: Int, checked: Int, connected: Bool = true) -> BackupStatus {
                BackupStatus(
                    destination: BackupDestination(
                        primarySessionID: session.id,
                        backupURL: URL(fileURLWithPath: "/Volumes/\(volume)/\(session.name)"),
                        volumeName: volume,
                        syncMode: volume == "Shuttle" ? .verifyOnly : .sync
                    ),
                    isConnected: connected, primaryCR3Count: frames, matchedCount: matched,
                    missingCount: frames - matched, hashCheckedCount: checked,
                    checkedAt: Date(), lastHashVerifiedAt: Date().addingTimeInterval(-131)
                )
            }
            model.backupStatuses = [
                status("Cart_A", matched: frames, checked: frames),
                status("Cart_B", matched: frames, checked: 1_204),
                status("Shuttle", matched: 1_312, checked: 0, connected: false),
            ]
        }
        return model
    }

    /// An empty Capture One session folder in the temporary directory.
    static func previewSession() -> SessionRef {
        let name = "2027-01-14_Studio_Lookbook"
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("ParityPreviews/Sessions/\(name)", isDirectory: true)
        try? FileManager.default.createDirectory(at: url.appendingPathComponent("Capture"), withIntermediateDirectories: true)
        let db = url.appendingPathComponent("\(name).cosessiondb")
        if !FileManager.default.fileExists(atPath: db.path) { FileManager.default.createFile(atPath: db.path, contents: Data()) }
        return SessionRef(url: url)
    }
}
#endif
