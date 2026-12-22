import Darwin
import Foundation
import ParityCore

/// `parity-bench scan`: times the work Parity does while shooting and when a card goes in, against real
/// sessions, read-only. A "card" is simulated by cloning (APFS `clonefile`) the sessions' CR3s into a
/// scratch `DCIM` folder, so it costs no disk space and never touches the sessions.
enum ScanProfile {
    struct Options {
        var roots: [String] = []
        var scratch: String?
        var runs = 5
        var cardFrames = 300
        var json = false
        /// Where to build the simulated card instead of the scratch folder, e.g. on an external drive.
        var cardAt: String?
        var cardWidth = 4
        /// Writes everything the scan produces (files, clocks, timeline, gaps, card verdicts) as text,
        /// to compare two builds for identical results.
        var dump: String?
        /// Loops one stage for profiling with `sample`/Instruments: snapshot, timeline or rescan.
        var hot: String?
    }

    static func usage() -> Never {
        fputs("""
        Usage:
          parity-bench scan --root <session-or-folder> [--root ...] [--scratch <dir>] [--runs N]
                            [--card-frames N] [--card-at <dir containing _ParityBench>]
                            [--card-width N] [--json]

          Sessions are only read. --scratch (default: a temp folder) holds the index database and the
          simulated card, and is removed afterwards. --card-frames 0 skips the card stages.
          --card-at builds the card elsewhere (an external drive stands in for a card reader). It is
          copied once, reused by later runs and left in place: remove it when done.

        """, stderr)
        exit(2)
    }

    static func parse(_ args: [String]) -> Options {
        var o = Options()
        var i = 0
        func value() -> String {
            i += 1
            guard i < args.count else { usage() }
            return args[i]
        }
        while i < args.count {
            switch args[i] {
            case "--root", "-r": o.roots.append(value())
            case "--scratch": o.scratch = value()
            case "--runs": o.runs = max(1, Int(value()) ?? 5)
            case "--card-frames": o.cardFrames = max(0, Int(value()) ?? 300)
            case "--json": o.json = true
            case "--hot": o.hot = value()
            case "--card-at": o.cardAt = value()
            case "--card-width": o.cardWidth = max(1, Int(value()) ?? 4)
            case "--dump": o.dump = value()
            case "--help", "-h": usage()
            default: fputs("Unknown argument: \(args[i])\n", stderr); usage()
            }
            i += 1
        }
        if o.roots.isEmpty { usage() }
        return o
    }

    struct Stage: Encodable {
        var name: String
        var samplesMs: [Double]
        var medianMs: Double { let s = samplesMs.sorted(); return s.isEmpty ? 0 : s[s.count / 2] }
        var minMs: Double { samplesMs.min() ?? 0 }
        var note: String = ""
        enum CodingKeys: String, CodingKey { case name, samplesMs, medianMs, minMs, note }
        func encode(to e: Encoder) throws {
            var c = e.container(keyedBy: CodingKeys.self)
            try c.encode(name, forKey: .name); try c.encode(samplesMs, forKey: .samplesMs)
            try c.encode(medianMs, forKey: .medianMs); try c.encode(minMs, forKey: .minMs)
            try c.encode(note, forKey: .note)
        }
    }

    static func ms(_ d: Duration) -> Double {
        Double(d.components.seconds) * 1000 + Double(d.components.attoseconds) / 1e15
    }

    /// Runs `body` `runs` times and records each duration.
    @discardableResult
    static func time<T>(_ name: String, runs: Int, into stages: inout [Stage], note: String = "",
                        setup: () -> Void = {}, _ body: () -> T) -> T {
        var samples: [Double] = []
        var last: T?
        let clock = ContinuousClock()
        for _ in 0..<runs {
            setup()
            var r: T?
            let d = clock.measure { r = body() }
            samples.append(ms(d))
            last = r
        }
        stages.append(Stage(name: name, samplesMs: samples, note: note))
        return last!
    }

    static func run(_ args: [String]) -> Never {
        let o = parse(args)
        let fm = FileManager.default
        let scratch = URL(fileURLWithPath: o.scratch ?? fm.temporaryDirectory
            .appendingPathComponent("parity-scan-\(UUID().uuidString.prefix(8))").path, isDirectory: true)
        try? fm.createDirectory(at: scratch, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: scratch) }

        let roots = o.roots.map { URL(fileURLWithPath: $0, isDirectory: true).standardizedFileURL }
        var stages: [Stage] = []
        let runs = o.runs

        // 1. Session discovery (what every full scan starts with).
        let sessions = time("locate sessions", runs: runs, into: &stages) { SessionLocator.sessions(under: roots) }
        guard !sessions.isEmpty else { fputs("No Capture One sessions under the roots.\n", stderr); exit(1) }

        // 2. Full scan with no index: every CR3 inspected. The first run warms the page cache.
        let noStore = time("full scan, no index (inspect all)", runs: runs, into: &stages) {
            ProjectScanner.scan(sessions: sessions, store: nil)
        }
        let fileCount = noStore.files.count

        // 3. Full scan into an empty index (first launch): inspect all + write the cache.
        var storeDir = scratch.appendingPathComponent("store-cold")
        time("full scan, empty index (first launch)", runs: runs, into: &stages, setup: {
            try? fm.removeItem(at: storeDir)
        }) {
            let store = try! IndexStore(directory: storeDir)
            return ProjectScanner.scan(sessions: sessions, store: store).files.count
        }

        // 4. Full scan with a warm index (startup / safety rescans).
        storeDir = scratch.appendingPathComponent("store-warm")
        let store = try! IndexStore(directory: storeDir)
        _ = ProjectScanner.scan(sessions: sessions, store: store)
        let snapshot = time("full scan, warm index (rescan)", runs: runs, into: &stages) {
            ProjectScanner.scan(sessions: sessions, store: store)
        }
        time("open index (launch, \(fileCount) cached)", runs: runs, into: &stages) {
            (try? IndexStore(directory: storeDir)) != nil
        }

        if let hot = o.hot {
            let end = Date().addingTimeInterval(15)
            var n = 0
            while Date() < end {
                switch hot {
                case "timeline": n += TimelineBuilder.build(snapshot, seen: [], proxyGracePeriod: 90).days.count
                case "rescan": n += ProjectScanner.scan(sessions: sessions, store: store).files.count
                default: n += ProjectSnapshot(sessions: snapshot.sessions, files: snapshot.files).files.count
                }
            }
            print("hot loop done \(n)")
            exit(0)
        }

        // 5. Pure in-memory work done on every update.
        time("ProjectSnapshot.init", runs: runs, into: &stages) {
            ProjectSnapshot(sessions: snapshot.sessions, files: snapshot.files)
        }
        time("TimelineBuilder.build", runs: runs, into: &stages) {
            TimelineBuilder.build(snapshot, seen: [], proxyGracePeriod: 90).days.count
        }
        time("GapDetector.detect", runs: runs, into: &stages) {
            GapDetector.detect(snapshot, gracePeriod: 90).count
        }

        // 6. Incremental updates, as FSEvents delivers them while shooting.
        let sample = snapshot.files.filter { $0.health == .intact }.sorted { $0.url.path < $1.url.path }
        if let one = sample.last {
            let change = FileChange(path: one.url.path, isDirectory: false, kind: .structural)
            time("incremental: event on unchanged frame", runs: runs, into: &stages, note: "same size and date, not re-read") {
                ProjectScanner.apply([change], to: snapshot, store: store)
            }
            let xattr = FileChange(path: one.url.path, isDirectory: false, kind: .metadataOnly)
            time("incremental: xattr-only event", runs: runs, into: &stages) {
                ProjectScanner.apply([xattr], to: snapshot, store: store)
            }
            let sidecar = FileChange(path: one.url.deletingLastPathComponent()
                .appendingPathComponent("CaptureOne/Settings153/x.cos").path, isDirectory: false, kind: .contentModified)
            time("incremental: C1 sidecar write", runs: runs, into: &stages) {
                ProjectScanner.apply([sidecar], to: snapshot, store: store)
            }
            let folder = one.url.deletingLastPathComponent()
            let folderCount = snapshot.files.filter { $0.url.deletingLastPathComponent() == folder }.count
            let dirChange = FileChange(path: folder.path, isDirectory: true, kind: .structural)
            time("incremental: capture folder event", runs: runs, into: &stages,
                 note: "\(folderCount) frames re-read") {
                ProjectScanner.apply([dirChange], to: snapshot, store: store)
            }
        }

        var cardDump: [String] = []
        // 7. Card: clone frames into a scratch DCIM and scan + reconcile it.
        var cardFrames = 0
        if o.cardFrames > 0 {
            var card = scratch.appendingPathComponent("CARD", isDirectory: true)
            if let at = o.cardAt {
                guard at.contains("_ParityBench") else {
                    fputs("--card-at must contain \"_ParityBench\": \(at)\n", stderr); exit(2)
                }
                card = URL(fileURLWithPath: at, isDirectory: true)
            }
            let dcim = card.appendingPathComponent("DCIM/100CANON", isDirectory: true)
            try? fm.createDirectory(at: dcim, withIntermediateDirectories: true)
            let picks = sample.prefix(o.cardFrames)
            for (i, f) in picks.enumerated() {
                let dst = dcim.appendingPathComponent(String(format: "IMG_%04d.CR3", i + 1))
                if let a = try? fm.attributesOfItem(atPath: dst.path), (a[.size] as? NSNumber)?.uint64Value == f.size { continue }
                try? fm.removeItem(at: dst)
                if clonefile(f.url.path, dst.path, 0) != 0 {
                    try? fm.copyItem(at: f.url, to: dst)
                }
            }
            cardFrames = picks.count
            if let ref = CardDiscovery.card(at: card) {
                let files = time("card scan (\(cardFrames) CR3, width \(o.cardWidth))", runs: runs, into: &stages) {
                    CardScanner.scan(ref, width: o.cardWidth)
                }
                time("card media scan", runs: runs, into: &stages) { CardScanner.scanMedia(ref).count }
                let report = time("Reconciler.reconcile", runs: runs, into: &stages) {
                    Reconciler.reconcile(card: ref, files: files, project: snapshot)
                }
                cardDump = report.items.map { i in
                    "card \(i.file.relativePath) \(i.verdict) \(i.match?.url.lastPathComponent ?? "-") \(i.realTime.map { "\($0.timeIntervalSince1970)" } ?? "-") \(i.plan.map { "\($0.destination.path)|\($0.neighborFolder ?? "")|\($0.before ?? "")|\($0.after ?? "")" } ?? "-") \(i.note ?? "")"
                } + ["card stubsNotOnCard \(report.stubsNotOnCard.map(\.url.lastPathComponent).sorted())", "card bodies \(report.bodies) span \(String(describing: report.span))"]
            }
        }

        if let dumpPath = o.dump {
            var lines: [String] = []
            for f in snapshot.files.sorted(by: { $0.url.path < $1.url.path }) {
                lines.append("file \(f.url.path) \(f.health.map { "\($0)" } ?? "offline") \(f.bucket) \(f.relativeFolder) \(f.size) \(f.key?.description ?? "-") \(f.metadata?.cameraTime.map { "\($0)" } ?? "-") \(f.metadata?.bodyID ?? "-") \(snapshot.realTime(f).map { "\($0.timeIntervalSince1970)" } ?? "-")")
            }
            for (b, list) in snapshot.byBody.sorted(by: { $0.key < $1.key }) {
                lines.append("byBody \(b) \(list.map(\.url.lastPathComponent))")
            }
            for (b, c) in snapshot.clock.bodies.sorted(by: { $0.key < $1.key }) {
                lines.append("clock \(b) \(c.label) \(c.offset) \(c.samples) \(c.spread)")
            }
            lines.append("window \(snapshot.window.intervals) days \(snapshot.window.days)")
            lines.append("stubs \(snapshot.stubs.map(\.url.lastPathComponent).sorted()) bodies \(snapshot.bodies.sorted())")
            let seen = Set(snapshot.files.prefix(snapshot.files.count / 3).compactMap { $0.key?.description })
            let waived = Set(snapshot.files.suffix(50).compactMap { $0.key?.description })
            let built = TimelineBuilder.build(snapshot, seen: seen, waived: waived, proxyGracePeriod: 90)
            for d in built.days {
                lines.append("day \(d.day) \(d.start) \(d.end) frames \(d.frames) proxies \(d.proxies) unseen \(d.unseen) waived \(d.waived)")
                for l in d.lanes {
                    lines.append("  lane \(l.id) \(l.label) \(l.frames) \(l.proxies) \(l.unseen) \(l.waived)")
                    for s in l.segments {
                        lines.append("    seg \(s.start.timeIntervalSince1970) \(s.end.timeIntervalSince1970) \(s.coverage) \(s.frames) \(s.files.map(\.lastPathComponent))")
                    }
                }
            }
            for r in built.requests {
                lines.append("request \(r.id) \(r.label) \(r.start.timeIntervalSince1970) \(r.end.timeIntervalSince1970) \(r.frames) \(r.proxies) \(r.uncheckedKeys)")
            }
            for g in GapDetector.detect(snapshot, gracePeriod: 90) {
                lines.append("gap \(g.id) \(g.afterName) \(g.beforeName) \(g.missingCount)")
            }
            lines += cardDump
            try? lines.joined(separator: "\n").write(toFile: dumpPath, atomically: true, encoding: .utf8)
        }

        let rss = { () -> UInt64 in var ru = rusage(); getrusage(RUSAGE_SELF, &ru); return UInt64(ru.ru_maxrss) }()
        let bytes = snapshot.files.reduce(UInt64(0)) { $0 + $1.size }
        if o.json {
            struct Out: Encodable { var sessions: Int; var files: Int; var bytes: UInt64; var cardFrames: Int; var peakRSS: UInt64; var stages: [Stage] }
            let enc = JSONEncoder(); enc.outputFormatting = [.prettyPrinted, .sortedKeys]
            let data = try! enc.encode(Out(sessions: sessions.count, files: fileCount, bytes: bytes, cardFrames: cardFrames,
                                           peakRSS: rss, stages: stages))
            print(String(decoding: data, as: UTF8.self))
        } else {
            print("Sessions: \(sessions.count) | CR3s: \(fileCount) | \(String(format: "%.1f GB", Double(bytes) / 1e9)) | runs: \(runs)")
            let w = stages.map(\.name.count).max() ?? 20
            for s in stages {
                let pad = s.name.padding(toLength: w, withPad: " ", startingAt: 0)
                print(String(format: "  %@  median %9.2f ms   min %9.2f ms  %@", pad, s.medianMs, s.minMs, s.note))
            }
            print(String(format: "Peak RSS: %.1f MiB", Double(rss) / 1_048_576))
        }
        exit(0)
    }
}
