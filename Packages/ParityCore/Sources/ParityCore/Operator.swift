import Foundation

public struct OperationRecord: Sendable, Hashable {
    public var action: ResolutionAction
    public var source: URL
    public var destination: URL?
    public var xxh64: UInt64?

    public init(action: ResolutionAction, source: URL, destination: URL? = nil, xxh64: UInt64? = nil) {
        self.action = action; self.source = source; self.destination = destination; self.xxh64 = xxh64
    }
}

/// Every write Parity makes goes through here. Rules:
/// - Never overwrite a file that isn't a crxp stub.
/// - Copy to a hidden temp file in the destination folder, fsync, verify xxHash64, then atomic rename.
/// - Re-verify the final file against the source hash.
/// - Never write to a card. The only card mutation is the opt-in delete of hash-verified shots.
public final class Operator: Sendable {
    public let store: IndexStore
    public let audit: AuditLog

    public init(store: IndexStore, audit: AuditLog) {
        self.store = store
        self.audit = audit
    }

    // MARK: Repair crxp stub in place

    public func repair(_ item: CardItem, cardID: String) throws -> OperationRecord {
        guard item.verdict == .repair, let stub = item.match, let key = item.file.key else {
            throw ParityError.preflight("Not a repair target")
        }
        let src = try CR3Inspector.inspect(url: item.file.url, noCache: true)
        guard src.header == .cr3, src.health == .intact else { throw ParityError.preflight("Card file \(item.file.cameraName) is not an intact CR3") }
        guard src.key == key else { throw ParityError.preflight("Card file changed since scan") }
        let dst = try CR3Inspector.inspect(url: stub.url, noCache: true)
        guard dst.header == .crxpStub else {
            throw ParityError.preflight("\(stub.url.lastPathComponent) is no longer incomplete and was left unchanged")
        }
        guard dst.key == key else { throw ParityError.preflight("\(stub.url.lastPathComponent) metadata does not match the card file") }

        let attrs = try? FileManager.default.attributesOfItem(atPath: stub.url.path)
        let tmp = tempURL(beside: stub.url)
        defer { unlink(tmp.path) }

        let hash = try copyVerified(from: item.file.url, to: tmp, expectedKey: key)
        if let perms = attrs?[.posixPermissions] { try? FileManager.default.setAttributes([.posixPermissions: perms], ofItemAtPath: tmp.path) }
        guard rename(tmp.path, stub.url.path) == 0 else { throw ParityError.io("Replace \(stub.url.lastPathComponent)", errno) }
        // Keep the stub's creation date so Capture One's sort order and Parity's clock calibration hold.
        if let created = attrs?[.creationDate] { try? FileManager.default.setAttributes([.creationDate: created], ofItemAtPath: stub.url.path) }

        let final = try CR3Inspector.inspect(url: stub.url, noCache: true)
        guard final.header == .cr3, final.health == .intact else { throw ParityError.verification("\(stub.url.lastPathComponent) is not intact after replace") }
        guard try XXHash64.hashFile(stub.url) == hash else { throw ParityError.verification("\(stub.url.lastPathComponent) hash mismatch after replace") }

        log("repair", cardID: cardID, src: item.file.url, dst: stub.url, key: key, hash: hash)
        store.setResolution(Resolution(frameKey: key.description, action: .repaired, detail: stub.url.path, at: Date()))
        return OperationRecord(action: .repaired, source: item.file.url, destination: stub.url, xxh64: hash)
    }

    // MARK: Recover missing shot into <Session>/Capture/Recovered

    public func recover(_ item: CardItem, cardID: String, into folder: URL? = nil) throws -> OperationRecord {
        guard item.verdict == .missing, let key = item.file.key else { throw ParityError.preflight("Not a missing frame") }
        guard let dir = folder ?? item.plan?.destination else { throw ParityError.preflight("No destination session") }
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)

        let src = try CR3Inspector.inspect(url: item.file.url, noCache: true)
        guard src.health == .intact, src.key == key else { throw ParityError.preflight("Card file \(item.file.cameraName) is not an intact CR3") }

        // Keep the camera filename; never take Capture One's next sequence number.
        let base = item.file.url.deletingPathExtension().lastPathComponent
        let ext = item.file.url.pathExtension
        var dst = dir.appendingPathComponent(item.file.url.lastPathComponent)
        var n = 1
        while FileManager.default.fileExists(atPath: dst.path) {
            if let existing = try? CR3Inspector.inspect(url: dst), existing.key == key, existing.health == .intact {
                let h = try XXHash64.hashFile(dst)
                if h == (try XXHash64.hashFile(item.file.url)) {
                    store.setResolution(Resolution(frameKey: key.description, action: .recovered, detail: dst.path, at: Date()))
                    return OperationRecord(action: .recovered, source: item.file.url, destination: dst, xxh64: h)
                }
            }
            dst = dir.appendingPathComponent("\(base)-\(n).\(ext)")
            n += 1
        }

        let tmp = tempURL(beside: dst)
        defer { unlink(tmp.path) }
        let hash = try copyVerified(from: item.file.url, to: tmp, expectedKey: key)
        if let created = item.file.created { try? FileManager.default.setAttributes([.creationDate: created], ofItemAtPath: tmp.path) }
        guard renamex_np(tmp.path, dst.path, UInt32(RENAME_EXCL)) == 0 else { throw ParityError.io("Move into \(dir.lastPathComponent)", errno) }
        guard try XXHash64.hashFile(dst) == hash else { throw ParityError.verification("\(dst.lastPathComponent) hash mismatch after copy") }

        log("recover", cardID: cardID, src: item.file.url, dst: dst, key: key, hash: hash)
        store.setResolution(Resolution(frameKey: key.description, action: .recovered, detail: dst.path, at: Date()))
        return OperationRecord(action: .recovered, source: item.file.url, destination: dst, xxh64: hash)
    }

    // MARK: Verification

    /// Full xxHash64 of card file and its session copy.
    public func verify(_ item: CardItem, cardID: String) throws -> Bool {
        guard let match = item.match, let key = item.file.key, match.health == .intact else { return false }
        let a = try XXHash64.hashFile(item.file.url)
        let b = try XXHash64.hashFile(match.url)
        if a == b {
            store.setResolution(Resolution(frameKey: key.description, action: .verified, detail: a.hex16, at: Date()))
            log("verify", cardID: cardID, src: item.file.url, dst: match.url, key: key, hash: a)
        } else {
            log("verify-mismatch", cardID: cardID, src: item.file.url, dst: match.url, key: key, hash: nil,
                note: "card \(a.hex16) session \(b.hex16)")
        }
        return a == b
    }

    // MARK: Delete verified shots from the card (opt-in)

    public func deleteFromCard(_ item: CardItem, cardID: String, hashVerify: Bool) throws -> OperationRecord {
        guard item.verdict == .intact || item.verdict == .trashed, let match = item.match, let key = item.file.key else {
            throw ParityError.preflight("\(item.file.cameraName) is not safely in a session")
        }
        let current = try CR3Inspector.inspect(url: match.url, noCache: true)
        guard current.health == .intact, current.key == key else {
            throw ParityError.preflight("Session copy of \(item.file.cameraName) is not intact; file kept on card")
        }
        var hash: UInt64?
        if hashVerify {
            let a = try XXHash64.hashFile(item.file.url)
            let b = try XXHash64.hashFile(match.url)
            guard a == b else { throw ParityError.verification("\(item.file.cameraName) differs from session copy; file kept on card") }
            hash = a
        }
        guard unlink(item.file.url.path) == 0 else { throw ParityError.io("Delete \(item.file.cameraName) from card", errno) }
        log("delete-from-card", cardID: cardID, src: item.file.url, dst: match.url, key: key, hash: hash)
        store.setResolution(Resolution(frameKey: key.description, action: .deletedFromCard, detail: cardID, at: Date()))
        return OperationRecord(action: .deletedFromCard, source: item.file.url, destination: match.url, xxh64: hash)
    }

    /// Deletes a card file the user explicitly chose not to keep in any session (a skipped missing shot,
    /// or a file from another shoot). Not verifiable against a session copy — callers must confirm with the user.
    public func deleteUnmatchedFromCard(_ item: CardItem, cardID: String) throws -> OperationRecord {
        guard item.verdict == .missing || item.verdict == .ignored || item.verdict == .unreadable else {
            throw ParityError.preflight("\(item.file.cameraName) has a session copy and requires verified deletion")
        }
        let hash = try? XXHash64.hashFile(item.file.url)
        guard unlink(item.file.url.path) == 0 else { throw ParityError.io("Delete \(item.file.cameraName) from card", errno) }
        audit.append(.init(at: Date(), action: "delete-unmatched-from-card", cardID: cardID, source: item.file.url.path,
                           destination: nil, frameKey: item.file.key?.description, xxh64: hash?.hex16,
                           note: "verdict=\(item.verdict.rawValue); user-confirmed"))
        return OperationRecord(action: .deletedFromCard, source: item.file.url, xxh64: hash)
    }

    // MARK: Helpers

    private func tempURL(beside url: URL) -> URL {
        url.deletingLastPathComponent()
            .appendingPathComponent(".\(url.lastPathComponent).\(UUID().uuidString.prefix(8)).parity-tmp")
    }

    /// Streams source → temp while hashing, F_FULLFSYNCs, re-reads the temp from disk and compares.
    func copyVerified(from src: URL, to tmp: URL, expectedKey: FrameKey) throws -> UInt64 {
        let reader = try FileReader(url: src, noCache: true)
        let out = open(tmp.path, O_WRONLY | O_CREAT | O_EXCL, 0o644)
        guard out >= 0 else { throw ParityError.io("Create temp file", errno) }
        var h = XXHash64()
        do {
            try reader.stream { buf in
                h.update(buf)
                var written = 0
                while written < buf.count {
                    let w = write(out, buf.baseAddress! + written, buf.count - written)
                    if w < 0 {
                        if errno == EINTR { continue }
                        throw ParityError.io("Write \(tmp.lastPathComponent)", errno)
                    }
                    written += w
                }
            }
            guard fcntl(out, F_FULLFSYNC) == 0 || fsync(out) == 0 else { throw ParityError.io("Flush to disk", errno) }
            close(out)
        } catch {
            close(out)
            throw error
        }
        let srcHash = h.digest()
        let tmpHash = try XXHash64.hashFile(tmp)
        guard srcHash == tmpHash else { throw ParityError.verification("Copy of \(src.lastPathComponent) doesn't match the card") }
        let ins = try CR3Inspector.inspect(url: tmp, noCache: true)
        guard ins.health == .intact, ins.key == expectedKey else { throw ParityError.verification("Copied file isn't an intact CR3") }
        return srcHash
    }

    private func log(_ action: String, cardID: String, src: URL, dst: URL?, key: FrameKey, hash: UInt64?, note: String? = nil) {
        audit.append(.init(at: Date(), action: action, cardID: cardID, source: src.path, destination: dst?.path,
                           frameKey: key.description, xxh64: hash?.hex16, note: note))
    }
}

/// Capture One keeps low-res previews in <folder>/CaptureOne/Cache. A repaired RAW has the same size
/// as its stub, so Capture One may keep showing the stale proxy. Clearing these makes it regenerate.
/// Never touches .cos / .comask (adjustments, ratings, masks).
public enum PreviewCache {
    static let cacheExtensions: Set<String> = ["cop", "cot", "cof"]

    public static func cacheFiles(for raws: [URL]) -> [URL] {
        let byFolder = Dictionary(grouping: raws) { $0.deletingLastPathComponent() }
        var out: [URL] = []
        for (folder, files) in byFolder {
            let cache = folder.appendingPathComponent("CaptureOne/Cache", isDirectory: true)
            guard let e = FileManager.default.enumerator(at: cache, includingPropertiesForKeys: nil) else { continue }
            let names = Set(files.map(\.lastPathComponent))
            let stems = Set(files.map { $0.deletingPathExtension().lastPathComponent })
            for case let url as URL in e where cacheExtensions.contains(url.pathExtension.lowercased()) {
                let stripped = url.deletingPathExtension().lastPathComponent
                if names.contains(stripped) || stems.contains(stripped) { out.append(url) }
            }
        }
        return out
    }

    /// Moves cache files to the Trash. Returns how many were cleared.
    @discardableResult
    public static func purge(for raws: [URL]) -> Int {
        var n = 0
        for url in cacheFiles(for: raws) where (try? FileManager.default.trashItem(at: url, resultingItemURL: nil)) != nil { n += 1 }
        return n
    }
}
