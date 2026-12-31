import Foundation
import AVFoundation
import UIKit
import ImageIO

// MARK: - Модели

struct Track: Identifiable, Codable, Hashable {
    let id: String
    let folderID: String
    let relativePath: String
    var title: String
    var artist: String
    var album: String
    var duration: Double
    var fileIdentity: String? = nil
    var fileModified: Date? = nil
    var fileSize: Int? = nil
    var albumArtist: String? = nil
    var discNumber: Int? = nil
    var trackNumber: Int? = nil
    var organizationVersion: Int? = nil
}

/// Короткий стабильный хэш строки для имён файлов кэша (FNV-1a).
func stableFileHash(_ s: String) -> String {
    var h: UInt64 = 1469598103934665603
    for b in s.utf8 {
        h ^= UInt64(b)
        h = h &* 1099511628211
    }
    return String(h, radix: 36)
}

struct Album: Identifiable, Hashable {
    let id: String
    let title: String
    let artist: String
    let tracks: [Track]
}

struct Artist: Identifiable, Hashable {
    let id: String
    let name: String
    let tracks: [Track]
}

// MARK: - Сканер файлов

enum LibraryScanner {
    static let extensions: Set<String> = ["mp3", "m4a", "aac", "flac", "wav", "aif", "aiff", "caf"]

    private static let resourceKeys: Set<URLResourceKey> = [
        .isRegularFileKey, .isSymbolicLinkKey, .isDirectoryKey,
        .contentModificationDateKey, .fileSizeKey, .fileResourceIdentifierKey
    ]

    /// nil means the provider could not be enumerated reliably; keep its last known index.
    static func scan(folderID: String, root: URL, existing: [Track]) async -> [Track]? {
        let fm = FileManager.default
        let rootPath = root.standardizedFileURL.resolvingSymlinksInPath().path
        var failed = false
        guard let en = fm.enumerator(at: root,
                                    includingPropertiesForKeys: Array(resourceKeys),
                                    options: [.skipsHiddenFiles],
                                    errorHandler: { _, _ in failed = true; return false }) else { return nil }
        var entries: [(rel: String, file: URL, identity: String?, modified: Date?, size: Int?)] = []
        for case let url as URL in en {
            if Task.isCancelled { return nil }
            guard let values = try? url.resourceValues(forKeys: resourceKeys) else {
                failed = true
                continue
            }
            if (folderID == "local" && url.standardizedFileURL.path == root.standardizedFileURL.appendingPathComponent("Резервные копии тегов").path) || values.isSymbolicLink == true {
                en.skipDescendants()
                continue
            }
            guard values.isRegularFile == true, extensions.contains(url.pathExtension.lowercased()) else { continue }
            let path = url.standardizedFileURL.resolvingSymlinksInPath().path
            guard path.hasPrefix(rootPath + "/") else { continue }
            let rel = String(path.dropFirst(rootPath.count + 1))
            let identity: String?
            if let value = values.fileResourceIdentifier as? Data {
                identity = "data:" + value.base64EncodedString()
            } else if let value = values.fileResourceIdentifier as? NSNumber {
                identity = "number:" + value.stringValue
            } else if let value = values.fileResourceIdentifier as? String {
                identity = "string:" + value
            } else {
                identity = nil
            }
            entries.append((rel, url, identity, values.contentModificationDate, values.fileSize))
        }
        guard !failed else { return nil }

        let oldByPath = Dictionary(existing.map { ($0.relativePath, $0) }, uniquingKeysWith: { first, _ in first })
        let oldByResource = Dictionary(grouping: existing.filter { $0.fileIdentity != nil }, by: { $0.fileIdentity! })
        let resourceCounts = Dictionary(grouping: entries.compactMap { $0.identity }, by: { $0 }).mapValues(\.count)
        let currentPaths = Dictionary(entries.map { ($0.rel, $0.identity) }, uniquingKeysWith: { first, _ in first })
        var used = Set<String>()
        var out: [Track] = []
        var fresh: [(id: String, rel: String, file: URL, identity: String?, modified: Date?, size: Int?, old: Track?)] = []

        for entry in entries {
            var old: Track?
            if let same = oldByPath[entry.rel], !used.contains(same.id),
               same.fileIdentity == nil || entry.identity == nil || same.fileIdentity == entry.identity || same.fileIdentity.flatMap({ resourceCounts[$0] }) == nil {
                old = same
            } else if let identity = entry.identity, resourceCounts[identity] == 1,
                      let candidates = oldByResource[identity], candidates.count == 1,
                      let candidate = candidates.first, (currentPaths[candidate.relativePath] ?? nil) != candidate.fileIdentity,
                      !used.contains(candidate.id) {
                // A unique resource ID at a moved path preserves the favorite/playlist ID.
                old = candidate
            }
            let id = old?.id ?? (folderID + "/" + UUID().uuidString)
            used.insert(id)
            if let old, old.relativePath == entry.rel, old.fileIdentity == entry.identity,
               LibraryPerformance.canReuse(previousDate: old.fileModified, previousSize: old.fileSize,
                                           date: entry.modified, size: entry.size), old.organizationVersion == 1 {
                out.append(old)
            } else {
                fresh.append((id, entry.rel, entry.file, entry.identity, entry.modified, entry.size, old))
            }
        }

        let read = await withTaskGroup(of: Track.self, returning: [Track].self) { group in
            var result: [Track] = []
            var next = 0
            while next < min(6, fresh.count) {
                let f = fresh[next]
                next += 1
                group.addTask { await readTrack(id: f.id, folderID: folderID, rel: f.rel, file: f.file,
                                               identity: f.identity, modified: f.modified, size: f.size, old: f.old) }
            }
            while let t = await group.next() {
                if Task.isCancelled { group.cancelAll(); return [] }
                result.append(t)
                if next < fresh.count {
                    let f = fresh[next]
                    next += 1
                    group.addTask { await readTrack(id: f.id, folderID: folderID, rel: f.rel, file: f.file,
                                                   identity: f.identity, modified: f.modified, size: f.size, old: f.old) }
                }
            }
            return result
        }
        guard !Task.isCancelled else { return nil }
        out.append(contentsOf: read)
        return out
    }

    private static func readTrack(id: String, folderID: String, rel: String, file: URL,
                                  identity: String?, modified: Date?, size: Int?, old: Track?) async -> Track {
        let asset = AVURLAsset(url: file)
        let metadata = try? await asset.load(.commonMetadata)
        var seconds = old?.duration ?? 0
        if let d = try? await asset.load(.duration) {
            let s = CMTimeGetSeconds(d)
            if s.isFinite { seconds = s }
        }
        // Keep the last metadata for files temporarily unavailable (iCloud/provider).
        let title: String
        let artist: String
        let album: String
        var albumArtist = old?.albumArtist
        var discNumber = old?.discNumber
        var trackNumber = old?.trackNumber
        if let items = metadata {
            title = await text(.commonIdentifierTitle, in: items) ?? file.deletingPathExtension().lastPathComponent
            artist = await text(.commonIdentifierArtist, in: items) ?? "Неизвестный артист"
            album = await text(.commonIdentifierAlbumName, in: items) ?? "Неизвестный альбом"
            // Some formats expose album artist and sequence only in format-specific metadata.
            let detailed = items + ((try? await asset.load(.metadata)) ?? [])
            albumArtist = await taggedText(["tpe2", "aart", "albumartist", "album artist", "band"], in: detailed)
            discNumber = MusicOrganization.positiveNumber(await taggedText(["tpos", "disk", "discnumber", "disc number", "partofaset"], in: detailed))
            trackNumber = MusicOrganization.positiveNumber(await taggedText(["trck", "trkn", "tracknumber", "track number"], in: detailed))
        } else {
            title = old?.title ?? file.deletingPathExtension().lastPathComponent
            artist = old?.artist ?? "Неизвестный артист"
            album = old?.album ?? "Неизвестный альбом"
        }
        return Track(id: id, folderID: folderID, relativePath: rel,
                     title: title, artist: artist, album: album, duration: seconds,
                     fileIdentity: identity, fileModified: metadata == nil ? nil : modified, fileSize: size,
                     albumArtist: albumArtist, discNumber: discNumber, trackNumber: trackNumber,
                     organizationVersion: metadata == nil ? nil : 1)
    }

    private static func taggedText(_ names: Set<String>, in items: [AVMetadataItem]) async -> String? {
        for item in items {
            let key = (item.key as? String)?.lowercased() ?? ""
            let identifier = item.identifier?.rawValue.lowercased() ?? ""
            let suffix = identifier.split(separator: "/").last.map(String.init) ?? ""
            guard names.contains(key) || names.contains(suffix) else { continue }
            if let value = try? await item.load(.stringValue) {
                let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
                if !trimmed.isEmpty { return trimmed }
            }
            if let number = try? await item.load(.numberValue) { return number.stringValue }
            // iTunes disk/trkn atom uses 2 reserved bytes followed by a big-endian index.
            if ["disk", "trkn"].contains(suffix) || ["disk", "trkn"].contains(key),
               let data = try? await item.load(.dataValue), data.count >= 4 {
                return String(Int(data[data.startIndex + 2]) * 256 + Int(data[data.startIndex + 3]))
            }
        }
        return nil
    }

    private static func text(_ id: AVMetadataIdentifier, in items: [AVMetadataItem]) async -> String? {
        guard let item = AVMetadataItem.metadataItems(from: items, filteredByIdentifier: id).first,
              let value = try? await item.load(.stringValue) else { return nil }
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }
}

// MARK: - Обложки

final class ArtworkLoader: @unchecked Sendable {
    static let shared = ArtworkLoader()

    /// Кэш в памяти с лимитом (~80 МБ), стоимость — объём картинки в байтах.
    private let cache: NSCache<NSString, UIImage> = {
        let c = NSCache<NSString, UIImage>()
        c.totalCostLimit = 80 * 1024 * 1024
        c.countLimit = 400
        return c
    }()
    private let lock = NSLock()
    /// Номер правки обложки для каждого трека: после записи тегов меняется только он.
    private var revisions: [String: Int] = [:]
    /// Запросы, которые уже идут: одна и та же обложка не декодируется дважды.
    private var inFlight: [String: Task<UIImage?, Never>] = [:]

    /// Готовые уменьшенные обложки на диске: после перезапуска не нужно снова читать их из файлов.
    private let diskDir: URL = {
        let d = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Artwork", isDirectory: true)
        try? FileManager.default.createDirectory(at: d, withIntermediateDirectories: true)
        return d
    }()

    /// Несколько размеров сводятся к трём, чтобы одна обложка не хранилась в семи вариантах.
    static func bucket(_ maxSize: CGFloat) -> Int {
        if maxSize <= 200 { return 200 }
        if maxSize <= 600 { return 600 }
        return 1000
    }

    private func memoryKey(_ track: Track, _ bucket: Int) -> String {
        let rev = lock.withLock { revisions[track.id] ?? 0 }
        return "\(track.id)|\(bucket)|\(rev)|\(track.fileModified?.timeIntervalSince1970.bitPattern ?? 0)|\(track.fileSize ?? -1)"
    }

    /// Мгновенная проверка памяти без обращения к диску (чтобы обложка не мигала заглушкой).
    func cached(for track: Track, maxSize: CGFloat) -> UIImage? {
        cache.object(forKey: memoryKey(track, Self.bucket(maxSize)) as NSString)
    }

    /// Обложка трека изменилась (записаны теги).
    func invalidate(trackID: String) {
        lock.withLock { revisions[trackID, default: 0] += 1 }
    }

    /// Удаляет из кэша файлы, которые не обновлялись больше 60 дней (обложки, логотипы радио, тексты, списки станций).
    /// Нужные снова появятся при первом показе.
    func pruneDiskCache(olderThanDays days: Double = 60) {
        let caches = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
        let limit = Date().addingTimeInterval(-days * 86400)
        for (name, budget) in [("Artwork", CacheDiskBudget.artworkBytes), ("RadioCovers", CacheDiskBudget.radioCoverBytes),
                               ("Lyrics", 12 * 1024 * 1024), ("RadioLists", CacheDiskBudget.radioListBytes)] {
            CacheDiskBudget.prune(caches.appendingPathComponent(name, isDirectory: true),
                                  maxBytes: budget, ageLimit: limit)
        }
    }

    func image(for track: Track, url: URL, maxSize: CGFloat) async -> UIImage? {
        let bucket = Self.bucket(maxSize)
        let mKey = memoryKey(track, bucket)
        if let hit = cache.object(forKey: mKey as NSString) { return hit }

        let (task, isNew) = lock.withLock { () -> (Task<UIImage?, Never>, Bool) in
            if let running = inFlight[mKey] { return (running, false) }
            let t = Task<UIImage?, Never>.detached(priority: .userInitiated) { [self] in
                await self.load(track: track, url: url, bucket: bucket, memoryKey: mKey)
            }
            inFlight[mKey] = t
            return (t, true)
        }
        let result = await task.value
        if isNew { lock.withLock { inFlight[mKey] = nil } }
        return result
    }

    /// Decode only the display thumbnail; never decode an enormous embedded image at full resolution.
    static func thumbnail(_ data: Data, maxPixels: Int) -> UIImage? {
        guard maxPixels > 0, let source = CGImageSourceCreateWithData(data as CFData, [kCGImageSourceShouldCache: false] as CFDictionary),
              let image = CGImageSourceCreateThumbnailAtIndex(source, 0, [
                kCGImageSourceCreateThumbnailFromImageAlways: true,
                kCGImageSourceCreateThumbnailWithTransform: true,
                kCGImageSourceThumbnailMaxPixelSize: maxPixels,
                kCGImageSourceShouldCacheImmediately: true
              ] as CFDictionary) else { return nil }
        return UIImage(cgImage: image)
    }

    private func load(track: Track, url: URL, bucket: Int, memoryKey: String) async -> UIImage? {
        // Дата изменения файла входит в ключ на диске: после правки тегов обложка обновится сама.
        let modified = (try? url.resourceValues(forKeys: [.contentModificationDateKey]))?
            .contentModificationDate?.timeIntervalSince1970 ?? 0
        let length = (try? url.resourceValues(forKeys: [.fileSizeKey]))?.fileSize ?? -1
        let name = stableFileHash("\(track.id)|\(bucket)|\(modified.bitPattern)|\(length)")
        let diskEligible = modified != 0 && length >= 0
        let file = diskDir.appendingPathComponent(name + ".jpg")
        let noArt = diskDir.appendingPathComponent(name + ".none")
        if diskEligible, let data = try? Data(contentsOf: file), let ready = Self.thumbnail(data, maxPixels: bucket) {
            store(ready, memoryKey)
            return ready
        }
        if diskEligible, FileManager.default.fileExists(atPath: noArt.path) { return nil }

        let asset = AVURLAsset(url: url)
        // Если теги прочитать не удалось (временный сбой), метку «обложки нет» не ставим.
        guard let items = try? await asset.load(.commonMetadata) else { return nil }
        guard let item = AVMetadataItem.metadataItems(from: items, filteredByIdentifier: .commonIdentifierArtwork).first else {
            if diskEligible { CacheDiskBudget.write(Data(), to: noArt, maxBytes: CacheDiskBudget.artworkBytes) }
            return nil
        }
        guard let data = try? await item.load(.dataValue), let thumb = Self.thumbnail(data, maxPixels: bucket) else { return nil }
        // A provider can change while decoding. Never publish old bytes under a new revision.
        guard memoryKey == self.memoryKey(track, bucket) else { return nil }
        store(thumb, memoryKey)
        if diskEligible, let jpg = thumb.jpegData(compressionQuality: 0.85) {
            CacheDiskBudget.write(jpg, to: file, maxBytes: CacheDiskBudget.artworkBytes)
        }
        return thumb
    }

    private func store(_ img: UIImage, _ key: String) {
        let cost = Int(img.size.width * img.scale * img.size.height * img.scale * 4)
        cache.setObject(img, forKey: key as NSString, cost: cost)
    }
}

struct ExternalMusicFolder: Identifiable, Codable, Hashable {
    let id: String
    let name: String
    var bookmark: Data
}

enum ExternalFolderError: LocalizedError {
    case unavailable, duplicate, configuration
    var errorDescription: String? {
        switch self {
        case .unavailable: return "Папка недоступна. Выберите папку в приложении «Файлы»."
        case .duplicate: return "Эта папка уже входит в медиатеку."
        case .configuration: return "Не удалось прочитать сохранённые внешние папки. Настройки не изменены."
        }
    }
}

// MARK: - Хранилище библиотеки

@MainActor
final class LibraryStore: ObservableObject {
    @Published private(set) var tracks: [Track] = [] {
        didSet {
            byID = Dictionary(tracks.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
            trackIDs = Set(byID.keys)
            trackRevision &+= 1
            scheduleRebuild()
        }
    }
    @Published private(set) var trackRevision = 0
    @Published private(set) var albums: [Album] = []
    @Published private(set) var artists: [Artist] = []
    /// Показывается только при первом сканировании или когда пользователь сам нажал «Обновить».
    @Published private(set) var isScanning = false
    /// Номер правки обложки по трекам: после записи тегов обновляется только обложка этого трека.
    @Published private(set) var artworkRevisions: [String: Int] = [:]

    func artworkRevision(for trackID: String) -> Int { artworkRevisions[trackID] ?? 0 }

    /// Быстрый доступ к трекам по id (для избранного и своих категорий).
    private(set) var trackIDs: Set<String> = []
    private(set) var byID: [String: Track] = [:]

    static let localID = "local"
    private let root = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
    private var scanning = false
    private var indexLoaded = false
    private var indexWritable = true
    private var refreshGate = LibraryPerformance.RefreshGate()
    private var activationTask: Task<Void, Never>?
    private var groupTask: Task<Void, Never>?
    private let indexWriter = DispatchQueue(label: "opal.library.index", qos: .utility)
    private var scanAgain = false
    private var sourcesGeneration = 0
    @Published private(set) var scanWarning: String?
    @Published private(set) var externalFolders: [ExternalMusicFolder] = []
    private var activeRoots: [String: URL] = [:]
    private var foldersFile: URL { supportDir.appendingPathComponent("music-folders.json") }
    private var folderConfigurationReadable = true
    private var groupGeneration = 0

    /// Папка «Музыка» в «Файлах».
    var musicFolderURL: URL {
        FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Музыка", isDirectory: true)
    }

    private var supportDir: URL {
        let u = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        try? FileManager.default.createDirectory(at: u, withIntermediateDirectories: true)
        return u
    }
    private var tracksFile: URL { supportDir.appendingPathComponent("tracks.json") }

    init() {
        if FileManager.default.fileExists(atPath: foldersFile.path) {
            do {
                let saved = try JSONDecoder().decode([ExternalMusicFolder].self, from: Data(contentsOf: foldersFile))
                guard Set(saved.map(\.id)).count == saved.count,
                      !saved.contains(where: { $0.id == Self.localID }) else { throw ExternalFolderError.configuration }
                externalFolders = saved
                restoreExternalRoots()
            } catch {
                folderConfigurationReadable = false
                scanWarning = "Не удалось прочитать сохранённые внешние папки. Настройки не изменены."
            }
        }
        // Сохранённая медиатека читается не на главном потоке, затем идёт сканирование.
        isScanning = true
        let file = tracksFile
        Task {
            let loaded = await Task.detached(priority: .userInitiated) { () -> (tracks: [Track], readable: Bool) in
                guard FileManager.default.fileExists(atPath: file.path) else { return ([], true) }
                guard let data = try? Data(contentsOf: file),
                      let t = try? JSONDecoder().decode([Track].self, from: data),
                      Set(t.map(\.id)).count == t.count else { return ([], false) }
                return (t, true)
            }.value
            self.indexWritable = loaded.readable
            self.indexLoaded = true
            let saved = loaded.tracks
            if !loaded.readable { self.scanWarning = "Сохранённый индекс не прочитан; исходный файл индекса не перезаписывается." }
            if self.tracks.isEmpty, !saved.isEmpty {
                let allowed = Set(self.externalFolders.map(\.id)).union([Self.localID])
                self.tracks = saved.filter { allowed.contains($0.folderID) }
            }
            await self.rescan()
        }
    }

    func url(for track: Track) -> URL? {
        // Always prefer the current index path after a rename. Reject paths outside the authorized source.
        let current = byID[track.id] ?? track
        let source = current.folderID == Self.localID ? root : activeRoots[current.folderID]
        guard let source, !current.relativePath.isEmpty else { return nil }
        let base = source.standardizedFileURL.resolvingSymlinksInPath()
        let file = source.appendingPathComponent(current.relativePath)
        let resolved = file.standardizedFileURL.resolvingSymlinksInPath()
        guard resolved.path.hasPrefix(base.path + "/"),
              FileManager.default.fileExists(atPath: file.path) else { return nil }
        return file
    }

    /// The external folder is indexed and played in-place, but never modified.
    func writableURL(for track: Track) -> URL? {
        guard track.folderID == Self.localID else { return nil }
        return url(for: track)
    }

    func externalFolderAvailable(_ folder: ExternalMusicFolder) -> Bool {
        activeRoots[folder.id] != nil
    }

    func addExternalFolder(_ url: URL, replacing: ExternalMusicFolder? = nil) async throws {
        guard url.startAccessingSecurityScopedResource() else { throw ExternalFolderError.unavailable }
        var retained = false
        defer { if !retained { url.stopAccessingSecurityScopedResource() } }
        let path = url.standardizedFileURL.resolvingSymlinksInPath().path
        let local = root.standardizedFileURL.resolvingSymlinksInPath().path
        func overlaps(_ a: String, _ b: String) -> Bool {
            a == b || a.hasPrefix(b + "/") || b.hasPrefix(a + "/")
        }
        guard !overlaps(path, local), !activeRoots.contains(where: {
            $0.key != replacing?.id && overlaps(path, $0.value.standardizedFileURL.resolvingSymlinksInPath().path)
        }) else { throw ExternalFolderError.duplicate }
        let values = try url.resourceValues(forKeys: [.isDirectoryKey])
        guard values.isDirectory == true else { throw ExternalFolderError.unavailable }
        let bookmark = try url.bookmarkData(options: .minimalBookmark, includingResourceValuesForKeys: nil, relativeTo: nil)
        let folder = ExternalMusicFolder(id: replacing?.id ?? UUID().uuidString, name: url.lastPathComponent, bookmark: bookmark)
        var updated = externalFolders
        if let replacing {
            guard let index = updated.firstIndex(where: { $0.id == replacing.id }) else { throw ExternalFolderError.unavailable }
            updated[index] = folder
        } else {
            updated.append(folder)
        }
        try saveFolders(updated)
        externalFolders = updated
        activeRoots.removeValue(forKey: folder.id)?.stopAccessingSecurityScopedResource()
        activeRoots[folder.id] = url
        retained = true
        sourcesGeneration += 1
        await rescan(userInitiated: true)
    }

    func removeExternalFolder(_ folder: ExternalMusicFolder) async throws {
        let updated = externalFolders.filter { $0.id != folder.id }
        try saveFolders(updated)
        externalFolders = updated
        activeRoots.removeValue(forKey: folder.id)?.stopAccessingSecurityScopedResource()
        sourcesGeneration += 1
        tracks.removeAll { $0.folderID == folder.id }
        saveTracks()
        await rescan(userInitiated: true)
    }

    private func restoreExternalRoots() {
        for folder in externalFolders where activeRoots[folder.id] == nil {
            var stale = false
            guard let url = try? URL(resolvingBookmarkData: folder.bookmark, options: .withoutUI,
                                     relativeTo: nil, bookmarkDataIsStale: &stale),
                  url.startAccessingSecurityScopedResource() else { continue }
            activeRoots[folder.id] = url
            if stale, let newBookmark = try? url.bookmarkData(options: .minimalBookmark,
                                                             includingResourceValuesForKeys: nil, relativeTo: nil),
               let index = externalFolders.firstIndex(where: { $0.id == folder.id }) {
                var updated = externalFolders
                updated[index].bookmark = newBookmark
                if (try? saveFolders(updated)) != nil { externalFolders = updated }
            }
        }
    }

    private func saveFolders(_ folders: [ExternalMusicFolder]) throws {
        guard folderConfigurationReadable else { throw ExternalFolderError.configuration }
        try JSONEncoder().encode(folders).write(to: foldersFile, options: .atomic)
    }

    /// Применяет новые данные к треку после записи тегов в файл.
    func applyMetadata(trackID: String, title: String, artist: String, album: String) {
        sourcesGeneration += 1
        if scanning { scanAgain = true }
        guard let i = tracks.firstIndex(where: { $0.id == trackID }) else { return }
        var t = tracks[i]
        if !title.isEmpty { t.title = title }
        if !artist.isEmpty { t.artist = artist }
        if !album.isEmpty { t.album = album }
        // Re-read tags next time (including external edits) and discard stale scan results.
        t.fileModified = nil
        t.fileIdentity = nil
        tracks[i] = t
        ArtworkLoader.shared.invalidate(trackID: trackID)
        artworkRevisions[trackID, default: 0] += 1
        saveTracks()
    }

    // Сканирование

    /// A fast app switch does not rescan all providers. A trailing refresh catches imported files.
    func refreshOnActivation() {
        activationTask?.cancel()
        activationTask = Task { [weak self] in
            guard let self, self.indexLoaded else { return }
            let delay = self.refreshGate.delay(now: ProcessInfo.processInfo.systemUptime)
            if delay > 0 { try? await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000)) }
            guard !Task.isCancelled else { return }
            await self.rescan()
        }
    }

    func suspendActivationRefresh() {
        activationTask?.cancel()
        activationTask = nil
    }

    /// Пересканирует папки. Если ничего не изменилось, экраны не перерисовываются.
    func rescan(userInitiated: Bool = false) async {
        guard indexLoaded else { return }
        guard !scanning else { if userInitiated { scanAgain = true }; return }
        refreshGate.mark(now: ProcessInfo.processInfo.systemUptime)
        scanning = true
        let showProgress = userInitiated || tracks.isEmpty
        if showProgress { isScanning = true }
        defer {
            scanning = false
            if isScanning { isScanning = false }
            if scanAgain {
                scanAgain = false
                Task { await self.rescan() }
            }
        }

        restoreExternalRoots()
        let generation = sourcesGeneration
        let previous = Dictionary(grouping: tracks, by: \.folderID)
        let roots = [(Self.localID, root)] + externalFolders.compactMap { folder in
            activeRoots[folder.id].map { (folder.id, $0) }
        }
        // Each source is independent: a disconnected provider never erases its last good index.
        var found: [Track] = []
        var failures = externalFolders.filter { activeRoots[$0.id] == nil }.map(\.name)
        for (id, folderURL) in roots {
            let old = previous[id] ?? []
            let oldByID = Dictionary(old.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
            if let scanned = await Task.detached(priority: .utility, operation: {
                await LibraryScanner.scan(folderID: id, root: folderURL, existing: old)
            }).value {
                for track in scanned {
                    if let prior = oldByID[track.id],
                       prior.fileModified != track.fileModified || prior.fileSize != track.fileSize {
                        ArtworkLoader.shared.invalidate(trackID: track.id)
                        artworkRevisions[track.id, default: 0] += 1
                    }
                }
                found.append(contentsOf: scanned)
            } else {
                found.append(contentsOf: old)
                failures.append(id == Self.localID ? "Opal" : folderURL.lastPathComponent)
            }
        }
        for folder in externalFolders where activeRoots[folder.id] == nil {
            found.append(contentsOf: previous[folder.id] ?? [])
        }
        guard generation == sourcesGeneration else { scanAgain = true; return }
        if folderConfigurationReadable && indexWritable {
            scanWarning = failures.isEmpty ? nil : "Не удалось обновить: " + failures.joined(separator: ", ")
        }
        // Сортировка не на главном потоке.
        let all = await Task.detached(priority: .userInitiated) {
            found.sorted {
                let order = $0.title.localizedStandardCompare($1.title)
                return order == .orderedSame ? $0.id < $1.id : order == .orderedAscending
            }
        }.value
        guard generation == sourcesGeneration else { scanAgain = true; return }
        if all != tracks {
            tracks = all
            saveTracks()
        }
    }

    // Служебное

    /// Альбомы и исполнители пересобираются не на главном потоке.
    /// Если медиатека успела измениться ещё раз, устаревший результат отбрасывается.
    private func scheduleRebuild() {
        groupGeneration += 1
        let gen = groupGeneration
        let snapshot = tracks
        groupTask?.cancel()
        groupTask = Task {
            try? await Task.sleep(nanoseconds: 80_000_000)
            guard !Task.isCancelled else { return }
            let g = await Task.detached(priority: .userInitiated) {
                LibraryStore.computeGroups(snapshot)
            }.value
            guard !Task.isCancelled, gen == self.groupGeneration else { return }
            self.albums = g.albums
            self.artists = g.artists
        }
    }

    private struct Groups: Sendable {
        let byID: [String: Track]
        let albums: [Album]
        let artists: [Artist]
    }

    nonisolated private static func computeGroups(_ tracks: [Track]) -> Groups {
        let byID = Dictionary(tracks.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
        var buckets: [String: [Track]] = [:]
        for t in tracks {
            let key = MusicOrganization.albumKey(title: t.album, albumArtist: t.albumArtist, artist: t.artist,
                                                 folderID: t.folderID, relativePath: t.relativePath)
            buckets[key, default: []].append(t)
        }
        let albums = buckets.map { key, group -> Album in
            let sorted = group.sorted {
                let a = MusicOrganization.trackOrder(disc: $0.discNumber, track: $0.trackNumber, relativePath: $0.relativePath)
                let b = MusicOrganization.trackOrder(disc: $1.discNumber, track: $1.trackNumber, relativePath: $1.relativePath)
                if a.0 != b.0 { return a.0 < b.0 }
                if a.1 != b.1 { return a.1 < b.1 }
                return a.2.localizedStandardCompare(b.2) == .orderedAscending
            }
            let names = Set(sorted.map { $0.artist })
            let albumArtists = Set(sorted.compactMap(\.albumArtist))
            let artist = albumArtists.count == 1 ? albumArtists.first! : (names.count == 1 ? sorted[0].artist : "Разные исполнители")
            return Album(id: key, title: sorted[0].album, artist: artist, tracks: sorted)
        }.sorted { $0.title.localizedStandardCompare($1.title) == .orderedAscending }

        let artists = Dictionary(grouping: tracks, by: { $0.artist }).map { name, group -> Artist in
            // Ключ сортировки собирается один раз на трек, а не на каждое сравнение.
            let sorted = group.map { ($0.album + "\u{1}" + $0.title, $0) }
                .sorted { $0.0.localizedStandardCompare($1.0) == .orderedAscending }
                .map { $0.1 }
            return Artist(id: name, name: name, tracks: sorted)
        }.sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }

        return Groups(byID: byID, albums: albums, artists: artists)
    }

    private func saveTracks() {
        guard folderConfigurationReadable, indexWritable else { return }
        let snapshot = tracks
        let file = tracksFile
        indexWriter.async {
            if let data = try? JSONEncoder().encode(snapshot) { try? data.write(to: file, options: .atomic) }
        }
    }
}
