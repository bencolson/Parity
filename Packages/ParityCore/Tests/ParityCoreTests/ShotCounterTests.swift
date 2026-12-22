import Foundation
import Testing
@testable import ParityCore

@Suite struct ShotCounterTests {
    static let start = 1_790_000_000.0
    static let dateFormat: DateFormatter = {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX"); f.timeZone = TimeZone(identifier: "UTC"); f.dateFormat = "yyyy:MM:dd HH:mm:ss"
        return f
    }()
    /// 10:00 on a fixed day, so a test's frames never straddle midnight.
    static func time(_ seconds: Double) -> Double { (start / 86_400).rounded(.down) * 86_400 + 36_000 + seconds }
    static func string(_ t: Double) -> String { dateFormat.string(from: Date(timeIntervalSince1970: t.rounded(.down))) }

    /// Canon's ImageUniqueID for a shot, masked with a body's key.
    static func imageID(shot: UInt32, time t: Double, key: [UInt8]) -> Data {
        let v = UInt64(shot & 0x1FFFF) | UInt64(t) << 17
        var plain = (0..<6).map { UInt8(truncatingIfNeeded: v >> UInt64($0 * 8)) }
        plain += [UInt8](repeating: 0, count: 10)
        return Data(zip(plain, key).map { $0 ^ $1 })
    }
    static func key(_ seed: UInt64) -> [UInt8] {
        var r = seed
        return (0..<16).map { _ in r = r &* 6364136223846793005 &+ 1442695040888963407; return UInt8(truncatingIfNeeded: r >> 40) }
    }

    static func file(_ name: String, _ m: CaptureMetadata) -> SessionFile {
        let s = SessionRef(url: URL(fileURLWithPath: "/tmp/Shoot"))
        let ins = Inspection(header: .cr3, size: 1, metadata: m, structureOK: true, zeroSamples: 0, samples: 0)
        return SessionFile(url: URL(fileURLWithPath: "/tmp/Shoot/Capture/\(name)"), session: s, bucket: .capture, relativeFolder: "Capture",
                           size: 1, created: nil, modified: Date(timeIntervalSince1970: 0), inspection: ins)
    }
    static func canon(shot: UInt32, at seconds: Double, key: [UInt8], serial: String = "1") -> SessionFile {
        var m = CaptureMetadata()
        m.model = "Canon EOS R5"; m.bodySerial = serial; m.dateTimeOriginal = string(time(seconds)); m.subSecTimeOriginal = "00"
        m.shotCounter = .canonImageID(imageID(shot: shot, time: time(seconds), key: key), cameraTime: m.cameraTime)
        return file("\(serial)-\(shot)-\(Int(seconds)).CR3", m)
    }
    static func plain(_ value: UInt32, at seconds: Double) -> SessionFile {
        var m = CaptureMetadata()
        m.model = "NIKON Z 9"; m.bodySerial = "2001234"; m.dateTimeOriginal = string(time(seconds))
        m.shotCounter = ShotCounter(encoding: .plain, value: value)
        return file("\(value).NEF", m)
    }
    static func gaps(_ files: [SessionFile], other: [SessionFile] = []) -> [FrameGap] {
        GapDetector.detect(ProjectSnapshot(sessions: [], files: files, otherImages: other)).sorted { $0.startTime < $1.startTime }
    }

    // MARK: Canon's masked counter

    @Test(arguments: 1...12) func findsEveryDropWhateverTheBodysKey(seed: Int) {
        let key = Self.key(UInt64(seed)), first = UInt32(5_000 + seed * 9_973)
        // One frame, three frames, and one right where eight bits of the counter change together.
        let dropped: Set<UInt32> = [first + 40, first + 100, first + 101, first + 102, (first / 256 + 1) * 256 + 128]
        let files = (0..<400).map { first + UInt32($0) }.filter { !dropped.contains($0) }
            .map { Self.canon(shot: $0, at: Double($0 - first) * 5, key: key) }
        let found = Self.gaps(files.shuffled())
        #expect(found.reduce(0) { $0 + $1.missingCount } == dropped.count)
        #expect(found.allSatisfy { g in dropped.contains { g.afterName.contains("-\($0 - 1)-") } })
        #expect(Self.gaps(files + dropped.map { Self.canon(shot: $0, at: Double($0 - first) * 5, key: key) }).isEmpty)
    }

    /// With few frames, or a stretch where the key isn't settled, Parity may miss a drop but never invents one.
    @Test func completeRunsNeverLookLikeDrops() {
        var rng = SystemRandomNumberGenerator()
        for seed in 1...300 {
            let first = UInt32.random(in: 1..<131_000, using: &rng), n = Int.random(in: 2...70, using: &rng)
            let files = (0..<n).map { Self.canon(shot: first + UInt32($0), at: Double($0) * 3, key: Self.key(UInt64(seed))) }
            #expect(Self.gaps(files).isEmpty, "first \(first), \(n) frames")
        }
    }

    @Test func twoBodiesAreCountedSeparately() {
        let a = (0..<80).map { Self.canon(shot: 1_000 + UInt32($0), at: Double($0) * 4, key: Self.key(1), serial: "A") }
        let b = (0..<80).filter { $0 != 33 }.map { Self.canon(shot: 1_050 + UInt32($0), at: Double($0) * 4 + 1, key: Self.key(2), serial: "B") }
        let found = Self.gaps(a + b)
        #expect(found.map(\.body) == ["B"])
        #expect(found.first?.missingCount == 1)
    }

    /// Cameras sometimes reuse the last number or two after losing power.
    @Test func repeatedNumbersAreNotDrops() {
        let shots: [UInt32] = Array(700..<760) + Array(759..<800) + Array(797..<860)
        let files = shots.enumerated().map { Self.canon(shot: $1, at: Double($0) * 7, key: Self.key(3)) }
        #expect(Self.gaps(files).isEmpty)
    }

    /// If the clock doesn't decode, this isn't the layout Parity knows, so its "counter" means nothing.
    @Test func unknownLayoutIsIgnored() {
        let files = (0..<100).filter { $0 % 9 != 0 }.map { Self.canon(shot: UInt32($0) + 500, at: Double($0) * 5, key: Self.key(4)) }
        #expect(!Self.gaps(files).isEmpty)
        let scrambled = files.enumerated().map { i, f in
            var m = f.metadata!
            m.shotCounter!.check = UInt32(i * 7919)
            return Self.file(f.url.lastPathComponent, m)
        }
        #expect(Self.gaps(scrambled).isEmpty)
    }

    @Test func diagnosisCountsMaskedFrames() throws {
        let key = Self.key(5)
        let project = ProjectSnapshot(sessions: [], files: (0..<100).filter { !(50...53).contains($0) }
            .map { Self.canon(shot: 2_000 + UInt32($0), at: Double($0) * 5, key: key) })
        let onCard = Self.canon(shot: 2_051, at: 255, key: key)
        let card = CardFile(url: onCard.url, relativePath: "DCIM/IMG_0051.CR3", size: 1, created: nil, inspection: onCard.inspection)
        let item = CardItem(file: card, verdict: .missing)
        #expect(FrameDiagnostics.diagnose(item, project: project).findings.first?.contains("4 frames in a row are missing") == true)
    }

    // MARK: Plain counters

    @Test func plainCounterFindsDrops() {
        let found = Self.gaps([], other: (0..<60).filter { $0 != 20 && $0 != 21 }.map { Self.plain(190_000 + UInt32($0), at: Double($0) * 3) })
        #expect(found.map(\.missingCount) == [2])
        #expect(found.first?.label == "NIKON Z 9 #1234")
    }

    /// A model that counts something other than one per shot must not flag every frame.
    @Test func counterThatStepsByTwoIsIgnored() {
        #expect(Self.gaps([], other: (0..<60).map { Self.plain(100 + UInt32($0) * 2, at: Double($0) * 3) }).isEmpty)
    }

    /// An in-camera HDR merge is a JPEG numbered after its bracket.
    @Test func cameraJPEGsFillTheirPlaceInTheCount() throws {
        let key = Self.key(6)
        let all = (0..<80).map { Self.canon(shot: 3_000 + UInt32($0), at: Double($0) * 5, key: key) }
        let raws = all.enumerated().filter { $0.offset % 4 != 3 }.map(\.element)
        let merged = all.enumerated().filter { $0.offset % 4 == 3 }.map(\.element)
        #expect(!Self.gaps(raws).isEmpty)
        #expect(Self.gaps(raws, other: merged).isEmpty)
    }

    // MARK: Reading files

    @Test(arguments: [true, false]) func readsNikon(little: Bool) throws {
        let note = Data("Nikon\0".utf8) + Data([2, 0x10, 0, 0]) + CameraFile.tiff(little: little, [(0x00A7, .long(185_301))])
        let m = try #require(try ShotCounterReader.metadata(DataSource(CameraFile.raw(little: little, make: "NIKON CORPORATION", model: "NIKON Z 9", serial: "2001234", note: note))))
        #expect(m.shotCounter == ShotCounter(encoding: .plain, value: 185_301))
        #expect(m.bodyID == "2001234")
        #expect(m.cameraTime == CaptureMetadata.naiveSeconds("2026:08:05 16:33:51", subSec: "40"))
    }

    @Test func readsSony() throws {
        var block = [UInt8](repeating: 0, count: 944)
        block.replaceSubrange(58..<62, with: [0x3A, 0x1C, 0x02, 0])
        let hidden = Data(block.map { $0 < 249 ? UInt8(Int($0) * Int($0) * Int($0) % 249) : $0 })
        // Sony's offsets count from the start of the file, so the note has to know where it will land.
        let file = CameraFile.raw(make: "SONY", model: "ILCE-7RM4A", serial: nil) { at in
            CameraFile.directory(little: true, base: at, [(0x9050, .bytes(hidden))])
        }
        #expect(try ShotCounterReader.metadata(DataSource(file))?.shotCounter?.value == 0x021C3A)
    }

    @Test func readsFujifilmAndDropsTheFlagBit() throws {
        let note = Data("FUJIFILM".utf8) + SyntheticCR3.le32(12) + CameraFile.directory(little: true, base: 12, [(0x1438, .short(0x8000 | 727))])
        let exif = CameraFile.raw(make: "FUJIFILM", model: "X-E5", serial: "5C001234", note: note)
        var raf = Data("FUJIFILMCCD-RAW ".utf8) + Data(count: 68) + SyntheticCR3.be32(148) + Data(count: 60)
        raf += Data([0xFF, 0xD8, 0xFF, 0xE1, 0, 0]) + Data("Exif\0\0".utf8) + exif
        #expect(try ShotCounterReader.metadata(DataSource(raf))?.shotCounter?.value == 727)
    }

    @Test func readsPhaseOne() throws {
        let serial = Data("AB001234\0\0\0\0\0\0\0\0".utf8)
        var block = Data("IIII".utf8) + Data(count: 4) + SyntheticCR3.le32(28)
        block += serial
        let directory: [UInt32] = [2, 0, 0x0102, 1, 16, 12, 0x0113, 4, 4, 14_190]
        for v in directory { block += SyntheticCR3.le32(v) }
        let file = CameraFile.raw(make: "Phase One", model: "IQ4 150MP", serial: nil, afterHeader: block)
        let m = try #require(try ShotCounterReader.metadata(DataSource(file)))
        #expect(m.shotCounter?.value == 14_190)
        #expect(m.bodyID == "AB001234")
    }

    @Test func readsCanonFromCR3AndJPEGAlike() throws {
        let t = Self.time(0), id = Self.imageID(shot: 4_321, time: t, key: Self.key(7))
        let cr3 = SyntheticCR3.make(.init(dateTimeOriginal: Self.string(t), fileNumber: nil, imageID: id, payloadSize: 1 << 10))
        let fromCR3 = try #require(try CR3Inspector.inspect(DataSource(cr3)).metadata?.shotCounter)
        let exif = CameraFile.raw(make: "Canon", model: "Canon EOS R5", serial: "1", date: Self.string(t)) { at in
            CameraFile.directory(little: true, base: at, [(0x0028, .bytes(id))])
        }
        let jpeg = Data([0xFF, 0xD8, 0xFF, 0xE1, 0, 0]) + Data("Exif\0\0".utf8) + exif
        #expect(fromCR3.encoding == .canonImageID)
        #expect(try ShotCounterReader.metadata(DataSource(jpeg))?.shotCounter == fromCR3)
    }

    /// Damaged or cut-off files must read as "no counter", never crash or invent one.
    @Test func survivesTruncatedAndCorruptFiles() throws {
        let note = Data("Nikon\0".utf8) + Data([2, 0x10, 0, 0]) + CameraFile.tiff(little: true, [(0x00A7, .long(77))])
        let whole = CameraFile.raw(make: "NIKON CORPORATION", model: "NIKON Z 9", serial: "1", note: note)
        for n in 0..<whole.count {
            let c = try ShotCounterReader.metadata(DataSource(whole.prefix(n)))?.shotCounter
            #expect(c == nil || c?.value == 77)
        }
        var rng = SystemRandomNumberGenerator()
        for _ in 0..<2_000 {
            var d = whole
            for _ in 0..<4 { d[Int.random(in: 0..<d.count, using: &rng)] = UInt8.random(in: 0...255, using: &rng) }
            _ = try ShotCounterReader.metadata(DataSource(d))
        }
    }

    // MARK: Session scan

    @Test func otherMakesAreScannedForGapsOnly() throws {
        let root = try TempDir.make()
        defer { try? FileManager.default.removeItem(at: root) }
        let capture = root.appendingPathComponent("Shoot/Capture")
        try FileManager.default.createDirectory(at: capture, withIntermediateDirectories: true)
        FileManager.default.createFile(atPath: root.appendingPathComponent("Shoot/Shoot.cosessiondb").path, contents: Data())
        func put(_ n: UInt32) throws -> URL {
            let note = Data("Nikon\0".utf8) + Data([2, 0x10, 0, 0]) + CameraFile.tiff(little: true, [(0x00A7, .long(n))])
            let url = capture.appendingPathComponent("DSC_\(n).NEF")
            try CameraFile.raw(make: "NIKON CORPORATION", model: "NIKON Z 9", serial: "1", date: "2026:08:05 16:33:\(n % 60)", note: note).write(to: url)
            try FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSinceNow: -3600)], ofItemAtPath: url.path)
            return url
        }
        for n in UInt32(10)..<20 where n != 15 { _ = try put(n) }
        let sessions = SessionLocator.sessions(under: [root])
        let before = ProjectScanner.scan(sessions: sessions, store: nil)
        #expect(before.files.isEmpty && before.otherImages.count == 9)
        #expect(before.identifiedCount == 0 && before.bodies.isEmpty && before.clock.bodies.isEmpty)
        #expect(GapDetector.detect(before).map(\.missingCount) == [1])

        // The late frame arrives: an incremental update must agree with a full scan, and the gap closes.
        let late = try put(15)
        guard case .updated(let after) = ProjectScanner.apply([FileChange(path: late.path, isDirectory: false, kind: .structural)], to: before, store: nil) else {
            Issue.record("expected an update"); return
        }
        #expect(after.consistencySignature == ProjectScanner.scan(sessions: sessions, store: nil).consistencySignature)
        #expect(GapDetector.detect(after).isEmpty)
    }

    /// Files indexed by an earlier version have no counter and must be read once more, then cached.
    @Test func olderIndexEntriesAreReadAgain() throws {
        let root = try TempDir.make()
        defer { try? FileManager.default.removeItem(at: root) }
        let capture = root.appendingPathComponent("Shoot/Capture")
        try FileManager.default.createDirectory(at: capture, withIntermediateDirectories: true)
        FileManager.default.createFile(atPath: root.appendingPathComponent("Shoot/Shoot.cosessiondb").path, contents: Data())
        let t = Self.time(0), url = capture.appendingPathComponent("A.CR3")
        try SyntheticCR3.make(.init(dateTimeOriginal: Self.string(t), fileNumber: nil, imageID: Self.imageID(shot: 9, time: t, key: Self.key(8)), payloadSize: 1 << 10)).write(to: url)
        let store = try IndexStore(directory: root.appendingPathComponent("Index"))
        let sessions = SessionLocator.sessions(under: [root])
        let f = try #require(ProjectScanner.scan(sessions: sessions, store: store).files.first)
        var old = try #require(f.inspection)
        old.revision = nil; old.metadata?.shotCounter = nil
        store.storeInspections([(f.url.path, f.size, f.modified.timeIntervalSince1970, old)])
        #expect(ProjectScanner.scan(sessions: sessions, store: store).files.first?.metadata?.shotCounter != nil)
        #expect(store.cachedInspection(path: f.url.path, size: f.size, mtime: f.modified.timeIntervalSince1970)?.revision == Inspection.currentRevision)
    }
}

/// Builds just enough of a TIFF-based camera file: IFD0, an Exif directory and a maker note.
enum CameraFile {
    enum Value { case short(UInt16), long(UInt32), text(String), bytes(Data) }

    /// One directory whose out-of-line values follow it; `base` is where it will sit.
    static func directory(little: Bool, base: Int, _ entries: [(UInt16, Value)]) -> Data {
        func b16(_ v: UInt16) -> Data { little ? SyntheticCR3.le16(v) : Data(SyntheticCR3.le16(v).reversed()) }
        func b32(_ v: UInt32) -> Data { little ? SyntheticCR3.le32(v) : SyntheticCR3.be32(v) }
        var out = b16(UInt16(entries.count)), extra = Data()
        let extraAt = base + 2 + entries.count * 12 + 4
        for (tag, value) in entries.sorted(by: { $0.0 < $1.0 }) {
            out += b16(tag)
            let type: UInt16, count: Int, data: Data
            switch value {
            case .short(let v): (type, count, data) = (3, 1, b16(v))
            case .long(let v): (type, count, data) = (4, 1, b32(v))
            case .text(let s): (type, count, data) = (2, s.utf8.count + 1, Data(s.utf8) + [0])
            case .bytes(let d): (type, count, data) = (7, d.count, d)
            }
            out += b16(type) + b32(UInt32(count))
            if data.count <= 4 { out += data + Data(count: 4 - data.count) }
            else { out += b32(UInt32(extraAt + extra.count)); extra += data }
        }
        return out + b32(0) + extra
    }

    static func tiff(little: Bool, _ entries: [(UInt16, Value)], afterHeader: Data = Data()) -> Data {
        let at = 8 + afterHeader.count
        let head = little ? Data("II".utf8) + SyntheticCR3.le16(42) + SyntheticCR3.le32(UInt32(at))
                          : Data("MM".utf8) + Data([0, 42]) + SyntheticCR3.be32(UInt32(at))
        return head + afterHeader + directory(little: little, base: at, entries)
    }

    static func raw(little: Bool = true, make: String, model: String, serial: String?, date: String = "2026:08:05 16:33:51",
                    afterHeader: Data = Data(), note: Data) -> Data {
        raw(little: little, make: make, model: model, serial: serial, date: date, afterHeader: afterHeader) { _ in note }
    }

    static func raw(little: Bool = true, make: String, model: String, serial: String?, date: String = "2026:08:05 16:33:51",
                    afterHeader: Data = Data(), note: (Int) -> Data = { _ in Data(count: 8) }) -> Data {
        func ifd0(_ exif: Int) -> Data { tiff(little: little, [(0x010F, .text(make)), (0x0110, .text(model)), (0x8769, .long(UInt32(exif)))], afterHeader: afterHeader) }
        let head = ifd0(ifd0(0).count)
        var entries: [(UInt16, Value)] = [(0x9003, .text(date)), (0x9291, .text("40"))]
        if let serial { entries.append((0xA431, .text(serial))) }
        // The note is the last out-of-line value, so it starts after everything else.
        let without = directory(little: little, base: head.count, entries).count + 12
        func body(_ d: Data) -> Data { directory(little: little, base: head.count, entries + [(0x927C, .bytes(d))]) }
        let length = note(0).count, probe = body(Data(repeating: 0xEE, count: length))
        let inside = probe.range(of: Data(repeating: 0xEE, count: length))?.lowerBound ?? without
        return head + body(note(head.count + inside))
    }
}
