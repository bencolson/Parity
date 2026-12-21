import Foundation

public struct CardRef: Hashable, Sendable, Identifiable {
    /// Volume UUID when available (stable across remounts as EOS_DIGITAL, EOS_DIGITAL 1, …).
    public var id: String
    public var volumeURL: URL
    public var name: String
    public var capacity: Int64?
    public var isRemovable: Bool

    public var dcim: URL { volumeURL.appendingPathComponent("DCIM", isDirectory: true) }
}

public struct CardFile: Sendable, Identifiable, Hashable {
    public var url: URL
    public var relativePath: String
    public var size: UInt64
    public var created: Date?
    public var inspection: Inspection?
    public var error: String?

    public var id: String { url.path }
    public var key: FrameKey? { inspection?.key }
    public var metadata: CaptureMetadata? { inspection?.metadata }
    public var cameraName: String { url.lastPathComponent }
}

public enum CardDiscovery {
    static let keys: [URLResourceKey] = [.volumeUUIDStringKey, .volumeNameKey, .volumeIsRemovableKey,
                                         .volumeIsEjectableKey, .volumeTotalCapacityKey, .volumeIsInternalKey,
                                         .volumeCreationDateKey]

    /// Every mounted volume with a DCIM folder. Never assumes /Volumes/EOS_DIGITAL.
    public static func mountedCards() -> [CardRef] {
        let urls = FileManager.default.mountedVolumeURLs(includingResourceValuesForKeys: keys, options: [.skipHiddenVolumes]) ?? []
        return urls.compactMap(card(at:))
    }

    public static func card(at volumeURL: URL) -> CardRef? {
        guard volumeURL.path != "/" else { return nil }
        var isDir: ObjCBool = false
        guard FileManager.default.fileExists(atPath: volumeURL.appendingPathComponent("DCIM").path, isDirectory: &isDir), isDir.boolValue else { return nil }
        let rv = try? volumeURL.resourceValues(forKeys: Set(keys))
        let name = rv?.volumeName ?? volumeURL.lastPathComponent
        let fallback = "\(name)|\(rv?.volumeTotalCapacity ?? 0)|\(rv?.volumeCreationDate?.timeIntervalSince1970 ?? 0)"
        return CardRef(id: rv?.volumeUUIDString ?? fallback, volumeURL: volumeURL, name: name,
                       capacity: rv?.volumeTotalCapacity.map(Int64.init),
                       isRemovable: rv?.volumeIsRemovable == true || rv?.volumeIsEjectable == true)
    }
}

public enum CardMediaCategory: String, Sendable, Codable, CaseIterable {
    case video
    case image
    case audio
}

/// Non-CR3 media file found anywhere on a memory card (e.g. MP4, CRM, JPG, HIF, WAV).
public struct CardMediaFile: Sendable, Identifiable, Hashable {
    public var url: URL
    public var relativePath: String
    public var ext: String
    public var size: UInt64
    public var category: CardMediaCategory

    public var id: String { url.path }
    public var name: String { url.lastPathComponent }

    public func resolutionKey(cardID: String) -> String {
        "media|\(cardID)|\(relativePath)|\(size)"
    }
}

public enum CardScanner {
    static let videoExtensions: Set<String> = ["mp4", "mov", "crm", "mxf", "avi", "m4v", "mts"]
    static let imageExtensions: Set<String> = ["jpg", "jpeg", "hif", "heif", "heic", "cr2", "crw", "dng", "tif", "tiff", "png"]
    static let audioExtensions: Set<String> = ["wav", "aac", "mp3", "m4a"]
    static let skippedCardFolders: Set<String> = ["MISC", "CANONMSC", "AVF_INFO", ".Spotlight-V100", ".Trashes", ".fseventsd"]

    /// Lists CR3 files under DCIM in path order (sequential reads are fastest on SD/CFexpress).
    public static func list(_ card: CardRef) -> [URL] {
        guard let e = FileManager.default.enumerator(at: card.dcim, includingPropertiesForKeys: [.isRegularFileKey],
                                                     options: [.skipsHiddenFiles]) else { return [] }
        var out: [URL] = []
        for case let url as URL in e where Noise.isRaw(url) { out.append(url) }
        return out.sorted { $0.path < $1.path }
    }

    /// Scans the entire card volume (including DCIM, CRM, PRIVATE, etc.) for non-CR3 media files
    /// that Parity does not back up into Capture One sessions.
    public static func scanMedia(_ card: CardRef) -> [CardMediaFile] {
        let keys: [URLResourceKey] = [.isRegularFileKey, .isDirectoryKey, .fileSizeKey]
        guard let e = FileManager.default.enumerator(at: card.volumeURL, includingPropertiesForKeys: keys,
                                                     options: [.skipsHiddenFiles]) else { return [] }
        let rootPrefix = card.volumeURL.path.hasSuffix("/") ? card.volumeURL.path : card.volumeURL.path + "/"
        var out: [CardMediaFile] = []
        for case let url as URL in e {
            let name = url.lastPathComponent
            if skippedCardFolders.contains(name) {
                e.skipDescendants()
                continue
            }
            guard !Noise.isNoise(name),
                  let rv = try? url.resourceValues(forKeys: Set(keys)),
                  rv.isRegularFile == true else { continue }
            let lower = url.pathExtension.lowercased()
            let category: CardMediaCategory
            if videoExtensions.contains(lower) {
                category = .video
            } else if imageExtensions.contains(lower) {
                category = .image
            } else if audioExtensions.contains(lower) {
                category = .audio
            } else {
                continue
            }
            let rel = url.path.hasPrefix(rootPrefix) ? String(url.path.dropFirst(rootPrefix.count)) : name
            out.append(CardMediaFile(
                url: url,
                relativePath: rel,
                ext: lower.uppercased(),
                size: UInt64(rv.fileSize ?? 0),
                category: category
            ))
        }
        return out.sorted { $0.relativePath < $1.relativePath }
    }

    /// Reads header, Canon metadata and payload samples for every CR3 on the card. Read-only.
    ///
    /// `width` files are inspected at once. Each inspection is a few small scattered reads, so the
    /// reader's latency rather than its bandwidth sets the pace, and keeping requests in flight hides it
    /// (400 frames from a USB SSD: 1.25 s one at a time, 0.46 s four at a time).
    public static func scan(_ card: CardRef, width: Int = 4, progress: (@Sendable (Int, Int) -> Void)? = nil,
                            isCancelled: (@Sendable () -> Bool)? = nil) -> [CardFile] {
        let urls = list(card)
        final class State: @unchecked Sendable {
            let lock = NSLock()
            var next = 0, done = 0
            var results: [CardFile?]
            init(_ n: Int) { results = Array(repeating: nil, count: n) }
        }
        let state = State(urls.count)
        DispatchQueue.concurrentPerform(iterations: min(max(1, width), max(1, urls.count))) { _ in
            while true {
                state.lock.lock()
                let i = state.next
                state.next += 1
                state.lock.unlock()
                guard i < urls.count, isCancelled?() != true else { return }
                let url = urls[i]
                let rv = try? url.resourceValues(forKeys: [.fileSizeKey, .creationDateKey])
                var f = CardFile(url: url, relativePath: url.path.replacingOccurrences(of: card.volumeURL.path + "/", with: ""),
                                 size: UInt64(rv?.fileSize ?? 0), created: rv?.creationDate)
                do {
                    f.inspection = try CR3Inspector.inspect(url: url, noCache: true)
                } catch {
                    f.error = error.localizedDescription
                }
                state.lock.lock()
                state.results[i] = f
                state.done += 1
                let d = state.done
                // Reported under the lock so counts arrive in order.
                if d % 25 == 1 || d == urls.count { progress?(d, urls.count) }
                state.lock.unlock()
            }
        }
        // A cancelled scan returns the files it finished, in card order.
        return state.results.compactMap { $0 }
    }
}
