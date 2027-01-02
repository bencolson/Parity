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
    public var modified: Date
    public var category: CardMediaCategory

    public init(url: URL, relativePath: String, ext: String, size: UInt64, modified: Date = .distantPast, category: CardMediaCategory) {
        self.url = url; self.relativePath = relativePath; self.ext = ext
        self.size = size; self.modified = modified; self.category = category
    }

    public var id: String { url.path }
    public var name: String { url.lastPathComponent }

    public func resolutionKey(cardID: String) -> String {
        "media|\(cardID)|\(relativePath)|\(size)|\(Int64(modified.timeIntervalSince1970))"
    }
}

/// Shared capture-format extension sets used consistently by the card scanner, backup-only capture
/// detection, and `_Parity` archive reclamation.
public enum CaptureFormats {
    public static let videoExtensions: Set<String> = [
        "mp4", "mov", "crm", "mxf", "avi", "m4v", "mts", "braw", "r3d", "ari", "mkv",
    ]
    /// Camera RAW formats (including Canon CR3/CR2/CRW, Leica RWL, Nikon NEF/NRW, Sony ARW/SRF/SR2, etc.).
    public static let rawImageExtensions: Set<String> = [
        "cr3", "cr2", "crw", "nef", "nrw", "arw", "srf", "sr2", "raf", "iiq", "dng",
        "orf", "rw2", "pef", "srw", "3fr", "fff", "eip", "rwl",
    ]
    /// Non-RAW camera still formats (JPEG, HEIF/HEIC/HIF, TIFF).
    public static let stillCaptureExtensions: Set<String> = [
        "jpg", "jpeg", "hif", "heif", "heic", "tif", "tiff",
    ]
    /// All non-CR3 image extensions scanned on memory cards (includes PNG alongside RAW and camera stills).
    public static let cardImageExtensions: Set<String> = rawImageExtensions
        .subtracting(["cr3"])
        .union(stillCaptureExtensions)
        .union(["png"])
    /// Non-CR3 camera RAW, video, and still capture formats protected in Capture/Selects.
    public static let nonCR3CaptureExtensions: Set<String> = videoExtensions
        .union(rawImageExtensions.subtracting(["cr3"]))
        .union(stillCaptureExtensions)
    /// Audio formats scanned on memory cards.
    public static let audioExtensions: Set<String> = ["wav", "aac", "mp3", "m4a"]

    public static func isRawOrVideo(extension ext: String) -> Bool {
        let lower = ext.lowercased()
        return rawImageExtensions.contains(lower) || videoExtensions.contains(lower)
    }

    public static func isNonCR3Capture(extension ext: String) -> Bool {
        nonCR3CaptureExtensions.contains(ext.lowercased())
    }
}

public enum CardScanner {
    static let videoExtensions: Set<String> = CaptureFormats.videoExtensions
    static let imageExtensions: Set<String> = CaptureFormats.cardImageExtensions
    static let audioExtensions: Set<String> = CaptureFormats.audioExtensions
    static let skippedCardFolders: Set<String> = ["MISC", "CANONMSC", "AVF_INFO", ".Spotlight-V100", ".Trashes", ".fseventsd"]

    /// Lists CR3 files under DCIM in path order (sequential reads are fastest on SD/CFexpress).
    public static func list(_ card: CardRef) -> [URL] {
        listWithErrors(card).urls
    }

    public static func listWithErrors(_ card: CardRef) -> (urls: [URL], hadErrors: Bool) {
        var hadErrors = false
        guard let e = FileManager.default.enumerator(
            at: card.dcim,
            includingPropertiesForKeys: [.isRegularFileKey],
            options: [.skipsHiddenFiles],
            errorHandler: { _, _ in hadErrors = true; return true }
        ) else {
            return ([], FileManager.default.fileExists(atPath: card.dcim.path))
        }
        var out: [URL] = []
        for case let url as URL in e where Noise.isRaw(url) {
            if (try? url.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true {
                out.append(url)
            }
        }
        return (out.sorted { $0.path < $1.path }, hadErrors)
    }

    /// Scans the entire card volume (including DCIM, CRM, PRIVATE, etc.) for non-CR3 media files
    /// (and any CR3 files stored outside DCIM/) that Parity does not back up into Capture One sessions.
    public static func scanMedia(_ card: CardRef) -> [CardMediaFile] {
        scanMediaWithErrors(card).media
    }

    public static func scanMediaWithErrors(_ card: CardRef) -> (media: [CardMediaFile], hadErrors: Bool) {
        let keys: [URLResourceKey] = [.isRegularFileKey, .isDirectoryKey, .fileSizeKey, .contentModificationDateKey]
        var hadErrors = false
        guard let e = FileManager.default.enumerator(
            at: card.volumeURL,
            includingPropertiesForKeys: keys,
            options: [.skipsHiddenFiles],
            errorHandler: { _, _ in hadErrors = true; return true }
        ) else {
            return ([], true)
        }
        let resolvedRoot = card.volumeURL.standardizedFileURL.resolvingSymlinksInPath().path
        let rootPrefix = resolvedRoot.hasSuffix("/") ? resolvedRoot : resolvedRoot + "/"
        let resolvedDCIM = card.dcim.standardizedFileURL.resolvingSymlinksInPath().path
        let dcimPrefix = resolvedDCIM.hasSuffix("/") ? resolvedDCIM : resolvedDCIM + "/"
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
            let resolvedPath = url.standardizedFileURL.resolvingSymlinksInPath().path
            let category: CardMediaCategory
            if videoExtensions.contains(lower) {
                category = .video
            } else if imageExtensions.contains(lower) || (lower == "cr3" && !resolvedPath.hasPrefix(dcimPrefix)) {
                category = .image
            } else if audioExtensions.contains(lower) {
                category = .audio
            } else {
                continue
            }
            let rel = resolvedPath.hasPrefix(rootPrefix) ? String(resolvedPath.dropFirst(rootPrefix.count)) : name
            out.append(CardMediaFile(
                url: url,
                relativePath: rel,
                ext: lower.uppercased(),
                size: UInt64(rv.fileSize ?? 0),
                modified: rv.contentModificationDate ?? .distantPast,
                category: category
            ))
        }
        return (out.sorted { $0.relativePath < $1.relativePath }, hadErrors)
    }

    /// Reads header, Canon metadata and payload samples for every CR3 on the card. Read-only.
    ///
    /// `width` files are inspected at once. Each inspection is a few small scattered reads, so the
    /// reader's latency rather than its bandwidth sets the pace, and keeping requests in flight hides it
    /// (400 frames from a USB SSD: 1.25 s one at a time, 0.46 s four at a time).
    public static func scan(_ card: CardRef, width: Int = 4, progress: (@Sendable (Int, Int) -> Void)? = nil,
                            isCancelled: (@Sendable () -> Bool)? = nil) -> [CardFile] {
        scanWithErrors(card, width: width, progress: progress, isCancelled: isCancelled).files
    }

    public static func scanWithErrors(_ card: CardRef, width: Int = 4, progress: (@Sendable (Int, Int) -> Void)? = nil,
                                      isCancelled: (@Sendable () -> Bool)? = nil) -> (files: [CardFile], hadErrors: Bool) {
        let listed = listWithErrors(card)
        let urls = listed.urls
        let resolvedRoot = card.volumeURL.standardizedFileURL.resolvingSymlinksInPath().path
        let rootPrefix = resolvedRoot.hasSuffix("/") ? resolvedRoot : resolvedRoot + "/"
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
                let resolvedPath = url.standardizedFileURL.resolvingSymlinksInPath().path
                let rel = resolvedPath.hasPrefix(rootPrefix) ? String(resolvedPath.dropFirst(rootPrefix.count)) : url.lastPathComponent
                var f = CardFile(url: url, relativePath: rel,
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
        return (state.results.compactMap { $0 }, listed.hadErrors)
    }
}
