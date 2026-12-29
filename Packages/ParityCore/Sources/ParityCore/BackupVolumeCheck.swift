import Foundation

// MARK: - Volume & Mount Helpers

public enum BackupVolumeCheck {
    /// Returns the mounted volume URL containing `url` without triggering any network auto-mount.
    /// For `/Volumes/<Name>/...`, requires an actual mount under `/Volumes/<Name>` (never falls back to `/`).
    public static func mountedVolume(for url: URL) -> URL? {
        let stdPath = url.standardizedFileURL.path
        let mounts = (FileManager.default.mountedVolumeURLs(
            includingResourceValuesForKeys: [.volumeUUIDStringKey, .volumeNameKey],
            options: []
        ) ?? []).map { $0.standardizedFileURL }

        if stdPath.hasPrefix("/Volumes/") {
            let parts = stdPath.split(separator: "/", omittingEmptySubsequences: true)
            guard parts.count >= 2 else { return nil }
            let expectedMount = "/Volumes/\(parts[1])"
            return mounts.first { $0.path == expectedMount || $0.resolvingSymlinksInPath().path == expectedMount }
        }

        // Local filesystem path (e.g. ~/Pictures or /var/folders in tests): match longest mounted prefix.
        let resolved = url.standardizedFileURL.resolvingSymlinksInPath().path
        return mounts
            .filter { m in
                let mp = m.resolvingSymlinksInPath().path
                if mp == "/" { return true }
                return resolved == mp || resolved.hasPrefix(mp + "/")
            }
            .max { $0.path.count < $1.path.count }
    }

    static func volumeUUID(for url: URL) -> String? {
        guard let vol = mountedVolume(for: url) else { return nil }
        return try? vol.resourceValues(forKeys: [.volumeUUIDStringKey]).volumeUUIDString
    }

    static func isCaseSensitive(volumeAt url: URL) -> Bool {
        (try? url.resourceValues(forKeys: [.volumeSupportsCaseSensitiveNamesKey]).volumeSupportsCaseSensitiveNames) ?? false
    }

    static func availableCapacity(at url: URL) -> UInt64? {
        let rv = try? url.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey, .volumeAvailableCapacityKey])
        return availableCapacity(important: rv?.volumeAvailableCapacityForImportantUsage, plain: rv?.volumeAvailableCapacity)
    }

    /// `important` adds what macOS could reclaim to the plain free space, so it should never be the smaller one.
    /// It sometimes reads 0 on a drive with plenty free, which would refuse a backup that fits.
    static func availableCapacity(important: Int64?, plain: Int?) -> UInt64? {
        [important, plain.map(Int64.init)].compactMap { $0 }.filter { $0 >= 0 }.max().map(UInt64.init)
    }
}
