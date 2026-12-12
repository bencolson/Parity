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

public enum CardScanner {
    /// Lists CR3 files under DCIM in path order (sequential reads are fastest on SD/CFexpress).
    public static func list(_ card: CardRef) -> [URL] {
        guard let e = FileManager.default.enumerator(at: card.dcim, includingPropertiesForKeys: [.isRegularFileKey],
                                                     options: [.skipsHiddenFiles]) else { return [] }
        var out: [URL] = []
        for case let url as URL in e where Noise.isRaw(url) { out.append(url) }
        return out.sorted { $0.path < $1.path }
    }

    /// Reads header, Canon metadata and payload samples for every CR3 on the card. Read-only.
    public static func scan(_ card: CardRef, progress: (@Sendable (Int, Int) -> Void)? = nil,
                            isCancelled: (@Sendable () -> Bool)? = nil) -> [CardFile] {
        let urls = list(card)
        var out: [CardFile] = []
        out.reserveCapacity(urls.count)
        for (i, url) in urls.enumerated() {
            if isCancelled?() == true { break }
            let rv = try? url.resourceValues(forKeys: [.fileSizeKey, .creationDateKey])
            var f = CardFile(url: url, relativePath: url.path.replacingOccurrences(of: card.volumeURL.path + "/", with: ""),
                             size: UInt64(rv?.fileSize ?? 0), created: rv?.creationDate)
            do {
                f.inspection = try CR3Inspector.inspect(url: url, noCache: true)
            } catch {
                f.error = error.localizedDescription
            }
            out.append(f)
            if i % 25 == 0 || i == urls.count - 1 { progress?(i + 1, urls.count) }
        }
        return out
    }
}
