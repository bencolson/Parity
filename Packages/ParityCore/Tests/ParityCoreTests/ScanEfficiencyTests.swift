import Foundation
import Testing
@testable import ParityCore

/// The shortcuts that make scanning cheaper must not change what it finds.
@Suite struct ScanEfficiencyTests {
    // MARK: Head prefetch

    @Test func prefetchedReadsMatchDirectReads() throws {
        var bytes = Data(count: 10_000)
        for i in bytes.indices { bytes[i] = UInt8(truncatingIfNeeded: i &* 31) }
        let direct = DataSource(bytes)
        for headCount in [0, 1, 100, 4096, 9_999, 10_000, 50_000] {
            let src = try HeadPrefetchedSource(direct, count: headCount)
            #expect(src.size == direct.size)
            // Inside the head, straddling its end, past it, at and beyond end of file, and empty reads.
            for (offset, count) in [(0, 12), (0, 16), (90, 20), (4090, 12), (4096, 100), (9_990, 50),
                                    (9_999, 1), (10_000, 4), (12_000, 4), (5, 0), (0, 10_000), (0, 20_000)] {
                #expect(try src.read(at: UInt64(offset), count: count) == direct.read(at: UInt64(offset), count: count),
                        "head \(headCount), read \(offset)+\(count)")
            }
        }
    }

    @Test func inspectionIsTheSameWhenBoxesSpanThePrefetch() throws {
        // A preview box big enough to push `mdat`'s header past the prefetched head.
        let base = SyntheticCR3.make(.init(payloadSize: 1_500_000))
        let ftypEnd = Int(base.be32(0))
        let padding = SyntheticCR3.box("uuid", Data(count: CR3Inspector.headPrefetch + 10_000))
        let big = base.prefix(ftypEnd) + padding + base.dropFirst(ftypEnd)
        let dir = try TempDir.make()
        defer { try? FileManager.default.removeItem(at: dir) }
        for (name, data) in [("small.CR3", base), ("big.CR3", Data(big)), ("stub.CR3", SyntheticCR3.stub(of: base))] {
            let url = dir.appendingPathComponent(name)
            try data.write(to: url)
            let viaFile = try CR3Inspector.inspect(url: url, noCache: true)
            #expect(viaFile == (try CR3Inspector.inspect(DataSource(data))), "\(name)")
            #expect(viaFile.metadata != nil, "\(name)")
        }
    }

    // MARK: Derived metadata

    @Test func derivedValuesFollowTheirFields() throws {
        var m = CaptureMetadata()
        #expect(m.cameraTime == nil)
        #expect(m.bodyID == "Unknown camera")
        m.dateTimeOriginal = "2026:01:15 10:00:00"
        let whole = try #require(m.cameraTime)
        m.subSecTimeOriginal = "25"
        #expect(m.cameraTime == whole + 0.25)
        m.dateTimeOriginal = nil
        #expect(m.cameraTime == nil)

        m.model = "Canon EOS R5"
        #expect(m.bodyID == "Canon EOS R5")
        m.internalSerial = "ABC"
        #expect(m.bodyID == "Canon EOS R5#ABC")
        m.bodySerial = "000000000000"  // all zeros: not a real serial
        #expect(m.bodyID == "Canon EOS R5#ABC")
        m.bodySerial = "012345678901"
        #expect(m.bodyID == "012345678901")
    }

    @Test func cachedInspectionsWrittenBeforeDerivedValuesDecode() throws {
        // The shape of a file_cache entry: only the parsed fields, no derived ones.
        let json = """
            {"make":"Canon","model":"Canon EOS R5","dateTimeOriginal":"2026:01:15 10:00:00",
             "subSecTimeOriginal":"5","internalSerial":"XYZ","fileNumber":1000001}
            """
        let m = try JSONDecoder().decode(CaptureMetadata.self, from: Data(json.utf8))
        var expected = CaptureMetadata()
        expected.make = "Canon"; expected.model = "Canon EOS R5"
        expected.dateTimeOriginal = "2026:01:15 10:00:00"; expected.subSecTimeOriginal = "5"
        expected.internalSerial = "XYZ"; expected.fileNumber = 1000001
        #expect(m == expected)
        #expect(m.cameraTime == CaptureMetadata.naiveSeconds("2026:01:15 10:00:00", subSec: "5"))
        #expect(m.bodyID == "Canon EOS R5#XYZ")
        // And what's written now has the same shape.
        let written = try JSONSerialization.jsonObject(with: JSONEncoder().encode(m)) as? [String: Any]
        #expect(written?["cameraTime"] == nil && written?["bodyID"] == nil)
    }

    // MARK: Parallel card scan

    @Test func parallelCardScanMatchesSequential() throws {
        var s = try Scenario()
        defer { try? FileManager.default.removeItem(at: s.root) }
        for i in 0..<30 {
            let f = s.frame(hours: Double(i) / 60)
            try s.putOnCard(i == 7 ? SyntheticCR3.stub(of: f.data) : f.data, name: String(format: "IMG_%04d.CR3", i))
        }
        try s.putOnCard(Data("not a raw".utf8), name: "IMG_9999.CR3")
        let one = CardScanner.scan(s.card, width: 1)
        #expect(one.count == 31)
        for width in [2, 4, 64] {
            let many = CardScanner.scan(s.card, width: width)
            #expect(many.map(\.url) == one.map(\.url))
            #expect(many.map(\.inspection) == one.map(\.inspection))
            #expect(many.map(\.size) == one.map(\.size))
        }
    }

    // MARK: Read-back priority

    /// The verifier must run at its submitter's priority: macOS throttles lower-priority disk reads while
    /// the copy is writing, which made read-back over ten times slower on a USB SSD.
    @Test(arguments: [QualityOfService.userInitiated, .utility, .background])
    func verifierAdoptsTheCopyingThreadsPriority(_ qos: QualityOfService) async {
        let seen = await withCheckedContinuation { c in
            let t = Thread { c.resume(returning: PipelinedVerifier.currentQualityOfService) }
            t.qualityOfService = qos
            t.start()
        }
        #expect(seen == qos)
    }
}
