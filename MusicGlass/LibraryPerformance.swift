import Foundation

/// Pure policies used by foreground coalescing, metadata reuse and expendable caches.
enum LibraryPerformance {
    struct RefreshGate {
        var minimumInterval: TimeInterval = 30
        private var last: TimeInterval?
        func delay(now: TimeInterval) -> TimeInterval {
            guard let last, now >= last else { return 0 }
            return max(0, minimumInterval - (now - last))
        }
        mutating func mark(now: TimeInterval) { last = now }
    }

    static func canReuse(previousDate: Date?, previousSize: Int?, date: Date?, size: Int?) -> Bool {
        guard let date, let size, size >= 0 else { return false }
        return previousDate == date && previousSize == size
    }

    struct CacheEntry: Equatable {
        let id: String
        let date: Date
        let bytes: Int
    }

    /// Keep newest entries up to both byte and count budgets; deterministic ties.
    static func evictions(_ items: [CacheEntry], maxBytes: Int, maxCount: Int) -> [String] {
        let ordered = items.sorted {
            $0.date == $1.date ? $0.id < $1.id : $0.date > $1.date
        }
        var remaining = max(0, maxBytes)
        var count = max(0, maxCount)
        return ordered.compactMap {
            guard $0.bytes >= 0, $0.bytes <= remaining, count > 0 else { return $0.id }
            remaining -= $0.bytes
            count -= 1
            return nil
        }
    }
}

/// All callers must supply app-owned Caches subdirectories, never library/source paths.
enum CacheDiskBudget {
    static let artworkBytes = 120 * 1024 * 1024
    static let radioCoverBytes = 35 * 1024 * 1024
    static let radioListBytes = 12 * 1024 * 1024
    private static let lock = NSLock()
    private static var counts: [URL: Int] = [:]
    private static let maxFile = 4 * 1024 * 1024

    static func write(_ data: Data, to file: URL, maxBytes: Int) {
        guard data.count <= min(maxFile, maxBytes) else { return }
        lock.lock()
        defer { lock.unlock() }
        let dir = file.deletingLastPathComponent()
        guard safe(dir) else { return }
        do {
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            try data.write(to: file, options: .atomic)
            let count = counts[dir, default: 0] + 1
            counts[dir] = count
            // Amortize disk listings; at most 7 additional files of <=4 MiB before next trim.
            if count == 1 || count >= 8 {
                trimLocked(dir, maxBytes: maxBytes, ageLimit: nil)
                counts[dir] = count >= 8 ? 0 : count
            }
        } catch { /* Rebuildable cache, not collection data. */ }
    }

    static func prune(_ dir: URL, maxBytes: Int, ageLimit: Date?) {
        lock.lock()
        defer { lock.unlock() }
        guard safe(dir) else { return }
        trimLocked(dir, maxBytes: maxBytes, ageLimit: ageLimit)
    }

    private static func safe(_ dir: URL) -> Bool {
        guard let caches = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first else { return false }
        let base = caches.standardizedFileURL.resolvingSymlinksInPath()
        let resolved = dir.standardizedFileURL.resolvingSymlinksInPath()
        return resolved.deletingLastPathComponent().path == base.path &&
            ["Artwork", "RadioCovers", "RadioLists", "Lyrics"].contains(resolved.lastPathComponent)
    }

    private static func trimLocked(_ dir: URL, maxBytes: Int, ageLimit: Date?) {
        let fm = FileManager.default
        let keys: Set<URLResourceKey> = [.isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey, .contentModificationDateKey]
        guard let files = try? fm.contentsOfDirectory(at: dir, includingPropertiesForKeys: Array(keys), options: [.skipsHiddenFiles]) else { return }
        let entries: [LibraryPerformance.CacheEntry] = files.compactMap { file in
            guard let v = try? file.resourceValues(forKeys: keys), v.isRegularFile == true, v.isSymbolicLink != true,
                  let bytes = v.fileSize else { return nil }
            let date = v.contentModificationDate ?? .distantPast
            if let ageLimit, date < ageLimit {
                try? fm.removeItem(at: file)
                return nil
            }
            return .init(id: file.lastPathComponent, date: date, bytes: bytes)
        }
        for id in LibraryPerformance.evictions(entries, maxBytes: maxBytes, maxCount: 4000) {
            try? fm.removeItem(at: dir.appendingPathComponent(id))
        }
    }
}
