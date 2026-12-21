import Foundation
import ParityCore

/// `parity-bench gaps <session-folder>…`: lists what dropped-frame detection finds in real sessions.
/// Read-only, and doesn't touch Parity's index.
enum GapReport {
    static func run(_ paths: [String]) -> Never {
        guard !paths.isEmpty else {
            fputs("Usage: parity-bench gaps <session-folder> [<session-folder> ...]\n", stderr)
            exit(2)
        }
        let sessions = SessionLocator.sessions(under: paths.map { URL(fileURLWithPath: $0) })
        guard !sessions.isEmpty else {
            fputs("No Capture One session found.\n", stderr)
            exit(1)
        }
        for session in sessions {
            let project = ProjectScanner.scan(sessions: [session], store: nil)
            let images = project.files + project.otherImages
            let counted = images.filter { $0.metadata?.shotCounter != nil }.count
            let gaps = GapDetector.detect(project)
            let missing = gaps.reduce(0) { $0 + $1.missingCount }
            print("\(session.name): \(images.count) camera files, \(counted) with a shot counter, \(missing) missing in \(gaps.count) gaps")
            for g in gaps.reversed() {
                print("  \(g.label)  \(g.missingCount) between \(g.afterName) and \(g.beforeName)")
            }
        }
        exit(0)
    }
}
