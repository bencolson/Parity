import Foundation
import Testing
@testable import ParityCore

@Suite struct IncrementalTests {
    /// Everything that matters about a snapshot's files, independent of order.
    static func signature(_ s: ProjectSnapshot) -> Set<String> {
        Set(s.files.map { f in
            [f.url.path, f.health.map { "\($0)" } ?? "offline", "\(f.bucket)", f.relativeFolder,
             "\(f.size)", f.key?.description ?? "-"].joined(separator: "|")
        })
    }

    static func change(_ url: URL, _ kind: FileChange.Kind = .structural, dir: Bool = false) -> FileChange {
        FileChange(path: url.path, isDirectory: dir, kind: kind)
    }

    /// Applies `changes` and checks the result matches a full rescan.
    @discardableResult
    static func applyAndCompare(_ changes: [FileChange], to snapshot: ProjectSnapshot, scenario s: Scenario,
                                store: IndexStore, sourceLocation: SourceLocation = #_sourceLocation) -> ProjectSnapshot {
        guard case .updated(let updated) = ProjectScanner.apply(changes, to: snapshot, store: store) else {
            Issue.record("expected an incremental update", sourceLocation: sourceLocation)
            return snapshot
        }
        #expect(signature(updated) == signature(s.scan(store: store)), sourceLocation: sourceLocation)
        return updated
    }

    static func isUnchanged(_ outcome: ProjectScanner.UpdateOutcome) -> Bool {
        if case .unchanged = outcome { return true }
        return false
    }

    static func needsFullScan(_ outcome: ProjectScanner.UpdateOutcome) -> Bool {
        if case .needsFullScan = outcome { return true }
        return false
    }

    @Test func incrementalUpdatesMatchFullScan() throws {
        var s = try Scenario()
        let store = try IndexStore(directory: s.root.appendingPathComponent("support"))
        let a = s.frame(hours: 0)
        let aURL = try s.putInSession(a, name: "A_0001.CR3")
        let b = s.frame(hours: 0.1)
        let bURL = try s.putInSession((SyntheticCR3.stub(of: b.data), b.real), name: "A_0002.CR3")
        var snap = s.scan(store: store)
        #expect(snap.files.count == 2)
        #expect(snap.stubs.count == 1)

        // A new frame lands.
        let cURL = try s.putInSession(s.frame(hours: 0.2), name: "A_0003.CR3")
        snap = Self.applyAndCompare([Self.change(cURL)], to: snap, scenario: s, store: store)
        #expect(snap.files.count == 3)

        // Capture One finishes the wireless transfer: the stub is rewritten in place at the same size.
        try b.data.write(to: bURL)
        snap = Self.applyAndCompare([Self.change(bURL, .contentModified)], to: snap, scenario: s, store: store)
        #expect(snap.stubs.isEmpty)

        // Moved to Trash in Capture One (a rename: FSEvents reports both paths).
        let trashed = s.session.appendingPathComponent("Trash/A_0001.CR3")
        try FileManager.default.moveItem(at: aURL, to: trashed)
        snap = Self.applyAndCompare([Self.change(aURL), Self.change(trashed)], to: snap, scenario: s, store: store)
        #expect(snap.files.first { $0.url.lastPathComponent == "A_0001.CR3" }?.bucket == .trash)

        // Deleted.
        try FileManager.default.removeItem(at: cURL)
        snap = Self.applyAndCompare([Self.change(cURL)], to: snap, scenario: s, store: store)
        #expect(snap.files.count == 2)

        // A new capture folder with frames, then renamed (FSEvents reports only the folder for a rename).
        let look = s.session.appendingPathComponent("Capture/Look02")
        try FileManager.default.createDirectory(at: look, withIntermediateDirectories: true)
        let d1 = try s.putInSession(s.frame(hours: 0.3), folder: "Capture/Look02", name: "L_0001.CR3")
        let d2 = try s.putInSession(s.frame(hours: 0.4), folder: "Capture/Look02", name: "L_0002.CR3")
        snap = Self.applyAndCompare([Self.change(look, dir: true), Self.change(d1), Self.change(d2)], to: snap, scenario: s, store: store)
        let renamed = s.session.appendingPathComponent("Capture/Look03")
        try FileManager.default.moveItem(at: look, to: renamed)
        snap = Self.applyAndCompare([Self.change(look, dir: true), Self.change(renamed, dir: true)], to: snap, scenario: s, store: store)
        #expect(Set(snap.files.filter { $0.url.lastPathComponent.hasPrefix("L_") }.map(\.relativeFolder)) == ["Capture/Look03"])

        // A whole folder deleted.
        try FileManager.default.removeItem(at: renamed)
        snap = Self.applyAndCompare([Self.change(renamed, dir: true)], to: snap, scenario: s, store: store)
        #expect(snap.files.count == 2)
    }

    @Test func captureOneNoiseIsIgnored() throws {
        var s = try Scenario()
        let store = try IndexStore(directory: s.root.appendingPathComponent("support"))
        let aURL = try s.putInSession(s.frame(hours: 0), name: "A_0001.CR3")
        let snap = s.scan(store: store)

        let cache = try s.putInSession(s.frame(hours: 0.1), folder: "CaptureOne/Cache", name: "X.CR3")
        let output = try s.putInSession(s.frame(hours: 0.2), folder: "Output", name: "Y.CR3")
        let sidecar = s.session.appendingPathComponent("Capture/A_0001.cos")
        try Data("adjustments".utf8).write(to: sidecar)
        let temp = s.session.appendingPathComponent("Capture/.A_0009.CR3.1234abcd.parity-tmp")
        try Data().write(to: temp)
        let changes = [
            Self.change(cache), Self.change(output), Self.change(sidecar), Self.change(temp),
            Self.change(aURL, .metadataOnly),                                     // Spotlight, tags, xattrs
            Self.change(s.session.appendingPathComponent("Capture"), .contentModified, dir: true),
            Self.change(s.session.appendingPathComponent("Shoot.cosessiondb"), .contentModified),
            Self.change(s.session.appendingPathComponent("Shoot.cosessiondb")),   // saved atomically
            Self.change(s.root.appendingPathComponent("notes.txt")),              // in a project root, not a session
        ]
        #expect(Self.isUnchanged(ProjectScanner.apply(changes, to: snap, store: store)))
    }

    /// FSEvents can repeat an old "modified"/"created" flag on a later attribute-only change.
    @Test func staleFlagsOnUnchangedFilesAreIgnoredExceptForStubs() throws {
        var s = try Scenario()
        let intact = try s.putInSession(s.frame(hours: 0), name: "A_0001.CR3")
        let b = s.frame(hours: 0.1)
        let stub = try s.putInSession((SyntheticCR3.stub(of: b.data), b.real), name: "A_0002.CR3")
        let snap = s.scan()

        #expect(Self.isUnchanged(ProjectScanner.apply([Self.change(intact, .contentModified), Self.change(intact)], to: snap, store: nil)))
        // A stub is re-read even when size and date match: the transfer may have completed in place.
        guard case .updated(let updated) = ProjectScanner.apply([Self.change(stub, .contentModified)], to: snap, store: nil) else {
            Issue.record("stub should be re-read"); return
        }
        #expect(Self.signature(updated) == Self.signature(snap))
    }

    @Test func sessionChangesAndLostEventsNeedFullScan() throws {
        var s = try Scenario()
        try s.putInSession(s.frame(hours: 0), name: "A_0001.CR3")
        let snap = s.scan()

        // A new session copied into the project root.
        let second = s.root.appendingPathComponent("Second")
        try FileManager.default.createDirectory(at: second, withIntermediateDirectories: true)
        let db = second.appendingPathComponent("Second.cosessiondb")
        FileManager.default.createFile(atPath: db.path, contents: Data())
        #expect(Self.needsFullScan(ProjectScanner.apply([Self.change(db)], to: snap, store: nil)))
        #expect(Self.needsFullScan(ProjectScanner.apply([Self.change(second, dir: true)], to: snap, store: nil)))

        // Events dropped by FSEvents.
        #expect(Self.needsFullScan(ProjectScanner.apply([FileChange(path: s.session.path, isDirectory: true, kind: .mustRescan)], to: snap, store: nil)))

        // The session folder itself removed or renamed.
        #expect(Self.needsFullScan(ProjectScanner.apply([Self.change(s.session, dir: true)], to: snap, store: nil)))

        // A session's database deleted: it stops being a session.
        try FileManager.default.removeItem(at: s.session.appendingPathComponent("Shoot.cosessiondb"))
        #expect(Self.needsFullScan(ProjectScanner.apply([Self.change(s.session.appendingPathComponent("Shoot.cosessiondb"))], to: snap, store: nil)))
    }

    @Test func privatePrefixedEventPathsMatchSessions() throws {
        var s = try Scenario()
        let snap = s.scan()
        let url = try s.putInSession(s.frame(hours: 0), name: "A_0001.CR3")
        let session = try #require(snap.sessions.first)
        #expect(ProjectScanner.normalize("/private" + session.url.path + "/Capture/A_0001.CR3") == session.url.path + "/Capture/A_0001.CR3"
            || !session.url.path.hasPrefix("/var/"))
        let fseventsPath = session.url.path.hasPrefix("/var/") ? "/private" + url.resolvingSymlinksInPath().path : url.path
        guard case .updated(let updated) = ProjectScanner.apply([FileChange(path: fseventsPath, isDirectory: false, kind: .structural)], to: snap, store: nil) else {
            Issue.record("expected an update"); return
        }
        #expect(updated.files.map { $0.url.lastPathComponent } == ["A_0001.CR3"])
        #expect(Self.signature(updated) == Self.signature(s.scan()))
    }

    @Test func graceDeadlineIsTheNextFileToSettle() throws {
        var s = try Scenario()
        let now = Date()
        let old = try s.putInSession(s.frame(hours: 0), name: "A_0001.CR3")
        let recent = try s.putInSession(s.frame(hours: 0.1), name: "A_0002.CR3")
        let newest = try s.putInSession(s.frame(hours: 0.2), name: "A_0003.CR3")
        try FileManager.default.setAttributes([.modificationDate: now.addingTimeInterval(-600)], ofItemAtPath: old.path)
        try FileManager.default.setAttributes([.modificationDate: now.addingTimeInterval(-60)], ofItemAtPath: recent.path)
        try FileManager.default.setAttributes([.modificationDate: now.addingTimeInterval(-10)], ofItemAtPath: newest.path)
        let snap = s.scan()

        let deadline = try #require(snap.nextGraceDeadline(after: now, gracePeriod: 90))
        #expect(abs(deadline.timeIntervalSince(now.addingTimeInterval(30))) < 1.5)
        #expect(snap.nextGraceDeadline(after: now.addingTimeInterval(200), gracePeriod: 90) == nil)
    }

    @Test func watchedFoldersAreDeduplicated() {
        #expect(FileWatcher.topLevel(["/a/b", "/a", "/a/b/c", "/d/", "/ab"]) == ["/a", "/ab", "/d"])
        #expect(FileWatcher.isReliable(for: FileManager.default.temporaryDirectory))
    }

    /// End to end with real FSEvents: a frame written to disk reaches the snapshot without a rescan.
    /// Batches are consumed once, as the app does; events from just before the stream started (the
    /// fixture creating its folders) may legitimately ask for one full scan first.
    @Test func realFSEventsDriveIncrementalUpdates() async throws {
        var s = try Scenario()
        final class Inbox: @unchecked Sendable {
            private let lock = NSLock()
            private var changes: [FileChange] = []
            func add(_ batch: [FileChange]) { lock.withLock { changes += batch } }
            func take() -> [FileChange] { lock.withLock { defer { changes = [] }; return changes } }
        }
        let inbox = Inbox()
        let watcher = FileWatcher { batch in inbox.add(batch) }
        watcher.watch([s.root.path], latency: 0.2)
        defer { watcher.stop() }

        var snap = s.scan()
        func drain() -> Bool {
            let batch = inbox.take()
            guard !batch.isEmpty else { return false }
            switch ProjectScanner.apply(batch, to: snap, store: nil) {
            case .updated(let updated): snap = updated; return true
            case .needsFullScan: snap = s.scan()
            case .unchanged: break
            }
            return false
        }
        try await Task.sleep(for: .milliseconds(600))
        _ = drain()

        let url = try s.putInSession(s.frame(hours: 0), name: "A_0001.CR3")
        var updatedIncrementally = false
        for _ in 0..<100 where !updatedIncrementally {
            try await Task.sleep(for: .milliseconds(100))
            updatedIncrementally = drain()
        }
        #expect(updatedIncrementally, "no FSEvents update for \(url.lastPathComponent)")
        #expect(snap.files.map { $0.url.lastPathComponent } == ["A_0001.CR3"])
        #expect(Self.signature(snap) == Self.signature(s.scan()))
    }
}
