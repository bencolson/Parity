import CoreServices
import Foundation

/// Watches folders with FSEvents (per-file events) and reports changes in batches.
///
/// FSEvents is reliable on local disks. On network and some cloud volumes it can miss changes, so callers
/// should check `FileWatcher.isReliable(for:)` and keep polling those folders.
public final class FileWatcher: @unchecked Sendable {
    /// Owned by the FSEvents stream (retained/released through its context), so callbacks already queued
    /// when the stream stops can never reach a freed object.
    private final class Callback {
        let handler: @Sendable ([FileChange]) -> Void
        init(_ handler: @escaping @Sendable ([FileChange]) -> Void) { self.handler = handler }
    }

    private let queue = DispatchQueue(label: "day.parity.fsevents", qos: .utility)
    private let handler: @Sendable ([FileChange]) -> Void
    private let lock = NSLock()
    private var stream: FSEventStreamRef?
    private var watched: [String] = []

    /// - handler: called on a background queue with each batch of changes.
    public init(handler: @escaping @Sendable ([FileChange]) -> Void) {
        self.handler = handler
    }

    deinit { stop() }

    /// The folders currently watched.
    public var paths: [String] {
        lock.lock(); defer { lock.unlock() }
        return watched
    }

    /// Starts (or restarts) watching `paths`. Folders nested inside another watched folder are dropped,
    /// and nothing is restarted when the set is unchanged.
    public func watch(_ paths: [String], latency: TimeInterval = 1.0) {
        let wanted = Self.topLevel(paths)
        lock.lock(); defer { lock.unlock() }
        guard wanted != watched else { return }
        stopLocked()
        watched = wanted
        guard !wanted.isEmpty else { return }

        let box = Unmanaged.passRetained(Callback(handler)).toOpaque()
        var context = FSEventStreamContext(
            version: 0, info: box,
            retain: nil,
            release: { info in if let info { Unmanaged<Callback>.fromOpaque(info).release() } },
            copyDescription: nil)
        let flags = FSEventStreamCreateFlags(
            kFSEventStreamCreateFlagUseCFTypes | kFSEventStreamCreateFlagFileEvents |
            kFSEventStreamCreateFlagWatchRoot | kFSEventStreamCreateFlagNoDefer)
        guard let s = FSEventStreamCreate(nil, Self.callback, &context, wanted as CFArray,
                                          FSEventStreamEventId(kFSEventStreamEventIdSinceNow), latency, flags) else {
            Unmanaged<Callback>.fromOpaque(box).release()
            watched = []
            return
        }
        FSEventStreamSetDispatchQueue(s, queue)
        guard FSEventStreamStart(s) else {
            FSEventStreamInvalidate(s)
            FSEventStreamRelease(s)
            watched = []
            return
        }
        stream = s
    }

    public func stop() {
        lock.lock(); defer { lock.unlock() }
        stopLocked()
        watched = []
    }

    private func stopLocked() {
        guard let s = stream else { return }
        FSEventStreamStop(s)
        FSEventStreamInvalidate(s)
        FSEventStreamRelease(s)
        stream = nil
    }

    private static let callback: FSEventStreamCallback = { _, info, count, eventPaths, eventFlags, _ in
        guard let info else { return }
        let box = Unmanaged<Callback>.fromOpaque(info).takeUnretainedValue()
        guard let paths = Unmanaged<CFArray>.fromOpaque(eventPaths).takeUnretainedValue() as? [String] else { return }
        var changes: [FileChange] = []
        changes.reserveCapacity(count)
        for i in 0..<min(count, paths.count) {
            changes.append(FileWatcher.change(path: paths[i], flags: eventFlags[i]))
        }
        box.handler(changes)
    }

    static func change(path: String, flags raw: FSEventStreamEventFlags) -> FileChange {
        let f = Int(raw)
        let rescan = kFSEventStreamEventFlagMustScanSubDirs | kFSEventStreamEventFlagUserDropped |
            kFSEventStreamEventFlagKernelDropped | kFSEventStreamEventFlagRootChanged |
            kFSEventStreamEventFlagMount | kFSEventStreamEventFlagUnmount
        let structural = kFSEventStreamEventFlagItemCreated | kFSEventStreamEventFlagItemRemoved |
            kFSEventStreamEventFlagItemRenamed | kFSEventStreamEventFlagItemCloned
        let kind: FileChange.Kind
        if f & rescan != 0 { kind = .mustRescan }
        else if f & structural != 0 { kind = .structural }
        else if f & kFSEventStreamEventFlagItemModified != 0 { kind = .contentModified }
        else { kind = .metadataOnly }
        return FileChange(path: path, isDirectory: f & kFSEventStreamEventFlagItemIsDir != 0, kind: kind)
    }

    /// Removes paths inside another path of the list (FSEvents already reports their changes).
    static func topLevel(_ paths: [String]) -> [String] {
        let unique = Set(paths.map { ProjectScanner.normalize($0) }).sorted()
        return unique.filter { p in !unique.contains { other in other != p && p.hasPrefix(other + "/") } }
    }

    /// FSEvents is dependable on local APFS/HFS+/ExFAT/FAT volumes. On SMB/AFP/NFS shares and FUSE or
    /// File Provider-backed cloud drives it can miss changes made elsewhere, so those must be polled.
    public static func isReliable(for url: URL) -> Bool {
        var fs = statfs()
        guard statfs(url.path, &fs) == 0 else { return false }
        let type = withUnsafeBytes(of: fs.f_fstypename) { raw in
            String(decoding: raw.prefix { $0 != 0 }, as: UTF8.self)
        }
        let isLocal = fs.f_flags & UInt32(MNT_LOCAL) != 0
        return isLocal && ["apfs", "hfs", "exfat", "msdos"].contains(type)
    }
}
