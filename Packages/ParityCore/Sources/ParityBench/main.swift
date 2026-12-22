import Darwin
import Foundation
import ParityCore

private func usageAndExit(_ message: String? = nil) -> Never {
    if let message { fputs("Error: \(message)\n\n", stderr) }
    fputs("""
    Usage:
      parity-bench --source <dir> --dest <scratch-dir> [--dest <scratch-dir-2> ...]
                   [--label <name>] [--incremental] [--keep] [--json] [--no-verify]
      parity-bench gaps <session-folder> [<session-folder> ...]

    Safety:
      --source is opened strictly read-only.
      Every --dest path MUST contain "_ParityBench" so real archives can never be modified.
      By default scratch destinations are removed after completion unless --keep is passed.
      --no-verify skips the read-back checksum and CR3 checks, to measure what verification costs.

    """, stderr)
    exit(message == nil ? 0 : 2)
}

private func formatBytes(_ bytes: UInt64) -> String {
    let gb = Double(bytes) / 1_000_000_000.0
    if gb >= 1.0 { return String(format: "%.2f GB", gb) }
    let mb = Double(bytes) / 1_000_000.0
    if mb >= 1.0 { return String(format: "%.1f MB", mb) }
    return "\(bytes) B"
}

private func formatMiB(_ bytes: UInt64) -> String {
    String(format: "%.1f MiB", Double(bytes) / Double(1 << 20))
}

private func peakRSSBytes() -> UInt64 {
    var ru = rusage()
    guard getrusage(RUSAGE_SELF, &ru) == 0 else { return 0 }
    return UInt64(ru.ru_maxrss) // macOS reports ru_maxrss in bytes
}

private func sysctlString(_ name: String) -> String {
    var size = 0
    guard sysctlbyname(name, nil, &size, nil, 0) == 0, size > 0 else { return "unknown" }
    var buf = [CChar](repeating: 0, count: size)
    guard sysctlbyname(name, &buf, &size, nil, 0) == 0 else { return "unknown" }
    let bytes = buf.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }
    return String(decoding: bytes, as: UTF8.self)
}

struct BenchOptions {
    var sourcePath: String = ""
    var destPaths: [String] = []
    var label: String = ""
    var runIncremental: Bool = false
    var keepScratch: Bool = false
    var jsonOutput: Bool = false
    var skipVerification: Bool = false
}

if CommandLine.arguments.dropFirst().first == "scan" {
    ScanProfile.run(Array(CommandLine.arguments.dropFirst(2)))
}
if CommandLine.arguments.dropFirst().first == "gaps" {
    GapReport.run(Array(CommandLine.arguments.dropFirst(2)))
}

var opts = BenchOptions()
let args = Array(CommandLine.arguments.dropFirst())
var i = 0
while i < args.count {
    switch args[i] {
    case "--source", "-s":
        i += 1
        guard i < args.count else { usageAndExit("Missing value for --source") }
        opts.sourcePath = args[i]
    case "--dest", "-d":
        i += 1
        guard i < args.count else { usageAndExit("Missing value for --dest") }
        opts.destPaths.append(args[i])
    case "--label", "-l":
        i += 1
        guard i < args.count else { usageAndExit("Missing value for --label") }
        opts.label = args[i]
    case "--incremental":
        opts.runIncremental = true
    case "--keep":
        opts.keepScratch = true
    case "--json":
        opts.jsonOutput = true
    case "--no-verify":
        opts.skipVerification = true
    case "--help", "-h":
        usageAndExit()
    default:
        usageAndExit("Unknown argument: \(args[i])")
    }
    i += 1
}

guard !opts.sourcePath.isEmpty else { usageAndExit("--source is required") }
guard !opts.destPaths.isEmpty else { usageAndExit("At least one --dest is required") }

let fm = FileManager.default
let sourceURL = URL(fileURLWithPath: opts.sourcePath, isDirectory: true).standardizedFileURL
var isDir: ObjCBool = false
guard fm.fileExists(atPath: sourceURL.path, isDirectory: &isDir), isDir.boolValue else {
    usageAndExit("Source directory does not exist: \(sourceURL.path)")
}

var destURLs: [URL] = []
for raw in opts.destPaths {
    let url = URL(fileURLWithPath: raw, isDirectory: true).standardizedFileURL
    guard url.path.contains("_ParityBench") else {
        usageAndExit("Refusing destination outside _ParityBench safety folder: \(url.path)")
    }
    guard url.path != sourceURL.path && !url.path.hasPrefix(sourceURL.path + "/") else {
        usageAndExit("Destination cannot be inside source: \(url.path)")
    }
    destURLs.append(url)
}

let runLabel = opts.label.isEmpty ? sourceURL.lastPathComponent : opts.label
let tempStoreDir = fm.temporaryDirectory.appendingPathComponent("parity-bench-store-\(UUID().uuidString.prefix(8))", isDirectory: true)
defer {
    try? fm.removeItem(at: tempStoreDir)
    if !opts.keepScratch {
        for d in destURLs {
            try? fm.removeItem(at: d)
        }
    }
}

do {
    for d in destURLs {
        try fm.createDirectory(at: d, withIntermediateDirectories: true)
    }

    let store = try IndexStore(directory: tempStoreDir)
    let session = SessionRef(url: sourceURL)
    let policy = BackupSyncPolicy(settleWindow: 0)

    let sourceProfile = BackupVolumeProfile.probe(at: sourceURL)
    let dests: [BackupDestination] = destURLs.enumerated().map { idx, url in
        let volName = (try? url.resourceValues(forKeys: [.volumeNameKey]).volumeName) ?? "Dest\(idx + 1)"
        return BackupDestination(primarySessionID: session.id, backupURL: url, volumeName: volName, syncMode: .sync)
    }

    let planStart = Date()
    let plans = dests.map { dest in
        var plan = BackupPlanner.plan(primarySession: session, destination: dest, store: store, policy: policy)
        plan.volumeProfile.benchmarkSkipsVerification = opts.skipVerification
        return plan
    }
    let planSeconds = Date().timeIntervalSince(planStart)

    for (idx, p) in plans.enumerated() {
        let tuning = p.tuning
        let smallCount = p.copies.filter { !$0.isSQLiteSessionDB && $0.sourceSize < tuning.smallFileThresholdBytes }.count
        let largeCount = p.copies.filter { !$0.isSQLiteSessionDB && $0.sourceSize >= tuning.smallFileThresholdBytes }.count
        let sqliteCount = p.copies.filter(\.isSQLiteSessionDB).count
        print("""
        === Parity Bench: \(runLabel) [dest \(idx + 1)/\(plans.count)] ===
        Host:     \(sysctlString("hw.model")) (\(ProcessInfo.processInfo.activeProcessorCount) cores) | macOS \(ProcessInfo.processInfo.operatingSystemVersionString)
        Source:   \(sourceURL.path)
                  fs=\(sourceProfile.filesystemType) disk=\(sourceProfile.wholeDiskID ?? "none") rotational=\(sourceProfile.isRotational) local=\(sourceProfile.isLocal)
        Dest:     \(p.backupRoot.path) (\(p.destination.volumeName))
                  fs=\(p.volumeProfile.filesystemType) disk=\(p.volumeProfile.wholeDiskID ?? "none") rotational=\(p.volumeProfile.isRotational) local=\(p.volumeProfile.isLocal)
        Tuning:   slab=\(tuning.slabBytes >> 20) MiB | smallWorkers=\(tuning.smallFileWorkers) | uncached=\(tuning.largeFileUncached) | prealloc=\(tuning.usePreallocate) | pipelineVerify=\(tuning.pipelineVerification) | verify=\(!tuning.skipsVerification)
        Planned:  \(p.copies.count) files (large=\(largeCount), small=\(smallCount), sqlite=\(sqliteCount)) | \(formatBytes(p.totalBytesToCopy)) | plan=\(String(format: "%.2fs", planSeconds))
        """)
        if let issue = p.preflightIssue {
            fputs("Blocked by preflight: \(issue)\n", stderr)
            exit(1)
        }
    }

    final class ProgressPrinter: @unchecked Sendable {
        let lock = NSLock()
        var lastPrint = Date.distantPast
        var peakEWMA: Double = 0
    }
    let printer = ProgressPrinter()

    let execStart = Date()
    let results: [BackupSyncResult]
    if plans.count > 1 {
        results = BackupSyncer.executeFanout(
            plans: plans,
            store: store,
            audit: nil,
            allowBulkRemovalFor: Set(plans.map { $0.destination.id }),
            throttleProgress: true,
            progress: { prog in
                printer.lock.lock()
                let now = Date()
                if let bps = prog.bytesPerSecond, bps > printer.peakEWMA { printer.peakEWMA = bps }
                let shouldPrint = now.timeIntervalSince(printer.lastPrint) >= 3.0
                if shouldPrint { printer.lastPrint = now }
                printer.lock.unlock()
                if shouldPrint {
                    let pct = prog.bytesTotal > 0 ? (Double(prog.bytesDone) / Double(prog.bytesTotal) * 100.0) : 0
                    let rate = prog.bytesPerSecond.map { String(format: "%.0f MB/s", $0 / 1_000_000.0) } ?? "--"
                    let eta = prog.estimatedSecondsRemaining.map { String(format: "%.0fs", $0) } ?? "--"
                    print(String(format: "  [%5.1f%%] %@ | %d/%d files | %@ / %@ | %@ | ETA %@",
                                 pct, prog.phase, prog.filesDone, prog.filesTotal,
                                 formatBytes(prog.bytesDone), formatBytes(prog.bytesTotal), rate, eta))
                    fflush(stdout)
                }
            }
        )
    } else {
        let single = BackupSyncer.execute(
            plan: plans[0],
            store: store,
            audit: nil,
            allowBulkRemoval: true,
            throttleProgress: true,
            progress: { prog in
                printer.lock.lock()
                let now = Date()
                if let bps = prog.bytesPerSecond, bps > printer.peakEWMA { printer.peakEWMA = bps }
                let shouldPrint = now.timeIntervalSince(printer.lastPrint) >= 3.0
                if shouldPrint { printer.lastPrint = now }
                printer.lock.unlock()
                if shouldPrint {
                    let pct = prog.bytesTotal > 0 ? (Double(prog.bytesDone) / Double(prog.bytesTotal) * 100.0) : 0
                    let rate = prog.bytesPerSecond.map { String(format: "%.0f MB/s", $0 / 1_000_000.0) } ?? "--"
                    let eta = prog.estimatedSecondsRemaining.map { String(format: "%.0fs", $0) } ?? "--"
                    print(String(format: "  [%5.1f%%] %@ | %d/%d files | %@ / %@ | %@ | ETA %@",
                                 pct, prog.phase, prog.filesDone, prog.filesTotal,
                                 formatBytes(prog.bytesDone), formatBytes(prog.bytesTotal), rate, eta))
                    fflush(stdout)
                }
            }
        )
        results = [single]
    }
    let execSeconds = Date().timeIntervalSince(execStart)
    let rss = peakRSSBytes()

    var incrementalPlanSeconds: Double?
    var incrementalCopies: Int?
    if opts.runIncremental {
        let incStart = Date()
        let incPlans = dests.map { dest in
            BackupPlanner.plan(primarySession: session, destination: dest, store: store, policy: policy)
        }
        incrementalPlanSeconds = Date().timeIntervalSince(incStart)
        incrementalCopies = incPlans.reduce(0) { $0 + $1.copies.count }
    }

    print("\n--- Results: \(runLabel) ---")
    for r in results {
        let copyMBs = execSeconds > 0 ? (Double(r.bytesCopied) / 1_000_000.0) / execSeconds : 0
        // 1x write, plus 1x uncached F_NOCACHE read-back when verifying
        let mediaIOEstMBs = copyMBs * (opts.skipVerification ? 1.0 : 2.0)
        let mediaIOLabel = opts.skipVerification ? "est. media W" : "est. media R+W"
        let filesPerSec = execSeconds > 0 ? Double(r.copiedCount) / execSeconds : 0
        print("""
        Dest:               \(r.destination.volumeName) (\(r.succeeded ? "OK" : "FAILED"))
        Wall Time:          \(String(format: "%.2fs", execSeconds)) (plan: \(String(format: "%.2fs", planSeconds)))
        Copied:             \(r.copiedCount) files | \(formatBytes(r.bytesCopied)) | fanoutShared=\(r.fanoutSharedCount) | cloned=\(r.clonedCount)
        Drive:              \(r.writeSpeed?.summary ?? "too little written to measure")
        \(opts.skipVerification ? "Unverified Rate:" : "Verified Rate:  ")    \(String(format: "%.1f MB/s", copyMBs)) (\(mediaIOLabel): \(String(format: "%.1f MB/s", mediaIOEstMBs)) | peak EWMA: \(String(format: "%.1f MB/s", printer.peakEWMA / 1_000_000.0)))
        File Rate:          \(String(format: "%.1f files/s", filesPerSec))
        Peak RSS:           \(formatMiB(rss))
        Metadata:           datesPreserved=\(!r.datesNotPreserved) | metadataDegraded=\(r.metadataDegraded) | errors=\(r.errors.count)
        """)
        if !r.errors.isEmpty {
            for e in r.errors.prefix(10) { print("  ERROR: \(e)") }
        }
    }
    if let incSec = incrementalPlanSeconds, let incCopies = incrementalCopies {
        print("Incremental Rescan: \(String(format: "%.2fs", incSec)) | pendingCopies=\(incCopies)")
    }
    if opts.jsonOutput {
        let summary: [String: Any] = [
            "label": runLabel,
            "host": sysctlString("hw.model"),
            "planSeconds": planSeconds,
            "execSeconds": execSeconds,
            "verified": !opts.skipVerification,
            "peakRSSBytes": rss,
            "incrementalPlanSeconds": incrementalPlanSeconds as Any,
            "incrementalCopies": incrementalCopies as Any,
            "results": results.map { r -> [String: Any] in
                let copyMBps = execSeconds > 0 ? (Double(r.bytesCopied) / 1_000_000.0) / execSeconds : 0
                var entry: [String: Any] = [
                    "volume": r.destination.volumeName,
                    "succeeded": r.succeeded,
                    "copiedCount": r.copiedCount,
                    "bytesCopied": r.bytesCopied,
                    "fanoutSharedCount": r.fanoutSharedCount,
                    "copyMBps": copyMBps,
                    "peakEWMAMBps": printer.peakEWMA / 1_000_000.0,
                    "datesNotPreserved": r.datesNotPreserved,
                    "metadataDegraded": r.metadataDegraded,
                    "errorCount": r.errors.count,
                ]
                // Kept for comparisons with older runs, and only when the copies really were verified.
                if !opts.skipVerification { entry["verifiedMBps"] = copyMBps }
                return entry
            },
        ]
        if let data = try? JSONSerialization.data(withJSONObject: summary, options: [.prettyPrinted, .sortedKeys]),
           let str = String(data: data, encoding: .utf8) {
            print("\nJSON:\n\(str)")
        }
    }
} catch {
    fputs("Benchmark failed: \(error.localizedDescription)\n", stderr)
    exit(1)
}
