import SwiftUI
import UIKit

// MARK: - Модель станции

enum RadioID {
    static let prefix = "radio:"
    static func isRadio(_ t: Track) -> Bool { t.id.hasPrefix(prefix) }
}

extension RadioStation {
    var playerID: String { RadioID.prefix + id }

    /// Представление станции для существующего плеера.
    var asTrack: Track {
        Track(id: playerID, folderID: "radio", relativePath: "",
              title: name, artist: subtitle, album: "Радио", duration: 0)
    }
}

/// Станции, которые сейчас в очереди (для адреса потока и обложки).
@MainActor
final class RadioCatalog {
    static let shared = RadioCatalog()
    private var items: [String: RadioStation] = [:]
    private var refreshed: [String: Date] = [:]

    func register(_ list: [RadioStation], authoritative: Bool = false) {
        for s in list {
            if authoritative {
                items[s.playerID] = s
                refreshed[s.playerID] = Date()
            } else if items[s.playerID] == nil || refreshed[s.playerID] == nil {
                items[s.playerID] = s
            }
        }
    }

    func info(for track: Track) -> RadioStation? {
        items[track.id]
    }
}

@MainActor
func playRadio(_ list: [RadioStation], at index: Int, player: PlayerStore) {
    guard list.indices.contains(index) else { return }
    RadioCatalog.shared.register(list)
    player.play(list.map { $0.asTrack }, startAt: index)
}

// MARK: - Избранные станции

@MainActor
final class RadioLibrary: ObservableObject {
    static let shared = RadioLibrary()
    @Published private(set) var favorites: [RadioStation] = []
    @Published private(set) var recent: [RadioStation] = []
    @Published private(set) var manual: [RadioStation] = []
    @Published private(set) var storageError: String?
    private var unreadableFiles = Set<String>()

    private func fileURL(_ name: String) -> URL {
        let dir = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        return dir.appendingPathComponent(name)
    }

    private init() {
        favorites = read("radio.json")
        recent = read("radio-recent.json")
        manual = read("radio-manual.json")
        RadioCatalog.shared.register(favorites + recent + manual)
    }

    private func read(_ name: String) -> [RadioStation] {
        let url = fileURL(name)
        guard FileManager.default.fileExists(atPath: url.path) else { return [] }
        do {
            return RadioRules.unique(try JSONDecoder().decode([RadioStation].self, from: Data(contentsOf: url)))
        } catch {
            unreadableFiles.insert(name)
            storageError = "Не удалось прочитать сохранённые станции. Исходный файл сохранён."
            return []
        }
    }

    @discardableResult
    private func write(_ list: [RadioStation], _ name: String) -> Bool {
        guard !unreadableFiles.contains(name) else { return false }
        do {
            let url = fileURL(name)
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try JSONEncoder().encode(list).write(to: url, options: .atomic)
            return true
        } catch {
            storageError = "Не удалось сохранить список станций."
            return false
        }
    }

    func isFavorite(_ id: String) -> Bool {
        favorites.contains { $0.id == id }
    }

    func toggle(_ station: RadioStation) {
        var list = favorites
        if let i = list.firstIndex(where: { $0.id == station.id }) { list.remove(at: i) }
        else { list.insert(station, at: 0) }
        if write(list, "radio.json") { favorites = list; RadioCatalog.shared.register([station]) }
    }

    func record(_ station: RadioStation) {
        let list = RadioRules.appended(station, to: recent)
        if write(list, "radio-recent.json") { recent = list }
    }

    func clearRecent() {
        if write([], "radio-recent.json") { recent = [] }
    }

    func addManual(name: String, url: String) throws {
        let station = try RadioStation.manual(name: name, url: url)
        if manual.contains(where: { $0.streamURL == station.streamURL }) { return }
        let list = [station] + manual
        guard write(list, "radio-manual.json") else { throw RadioError.storage }
        manual = list
        RadioCatalog.shared.register([station])
    }

    func removeManual(_ station: RadioStation) {
        let list = manual.filter { $0.id != station.id }
        if write(list, "radio-manual.json") { manual = list }
        // A favorite is an independent saved reference, never silently delete it.
    }

    func refresh(_ stations: [RadioStation]) {
        let updates = Dictionary(uniqueKeysWithValues: RadioRules.unique(stations).map { ($0.id, $0) })
        let fav = favorites.map { updates[$0.id] ?? $0 }
        let hist = recent.map { updates[$0.id] ?? $0 }
        if fav != favorites, write(fav, "radio.json") { favorites = fav }
        if hist != recent, write(hist, "radio-recent.json") { recent = hist }
    }
}

// MARK: - Загрузка логотипов

/// Быстрый загрузчик логотипов: короткие таймауты, чтобы «мёртвые» сайты не тормозили сетку.
enum LogoLoader {
    private static let session: URLSession = {
        let c = URLSessionConfiguration.default
        c.timeoutIntervalForRequest = 5
        c.timeoutIntervalForResource = 8
        c.requestCachePolicy = .returnCacheDataElseLoad
        c.httpMaximumConnectionsPerHost = 6
        return URLSession(configuration: c)
    }()

    static func image(from urlString: String) async -> UIImage? {
        guard let url = URL(string: urlString),
              let scheme = url.scheme?.lowercased(),
              scheme == "http" || scheme == "https" else { return nil }
        guard let (data, resp) = try? await session.data(from: url) else { return nil }
        if let http = resp as? HTTPURLResponse, http.statusCode != 200 { return nil }
        guard data.count < 3_000_000 else { return nil }
        return ArtworkLoader.thumbnail(data, maxPixels: 512)
    }
}

/// Готовые обложки на диске (папка кэша), чтобы при повторном открытии они появлялись мгновенно.
enum DiskCovers {
    private static let dir: URL = {
        let d = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("RadioCovers", isDirectory: true)
        try? FileManager.default.createDirectory(at: d, withIntermediateDirectories: true)
        return d
    }()

    private static func file(_ id: String, _ side: Int, _ tag: String) -> URL {
        dir.appendingPathComponent("\(stableFileHash(id))_\(side)_\(tag).jpg")
    }

    static func load(id: String, side: Int) -> UIImage? {
        // Обложка с настоящим логотипом хранится бессрочно.
        if let img = UIImage(contentsOfFile: file(id, side, "L").path) { return img }
        // Обложку с инициалами через 3 дня пробуем сделать заново: вдруг логотип найдётся.
        let f = file(id, side, "I")
        if let attrs = try? FileManager.default.attributesOfItem(atPath: f.path),
           let date = attrs[.modificationDate] as? Date,
           Date().timeIntervalSince(date) < 3 * 86400,
           let img = UIImage(contentsOfFile: f.path) {
            return img
        }
        return nil
    }

    static func save(_ image: UIImage, id: String, side: Int, hasLogo: Bool) {
        guard let data = image.jpegData(compressionQuality: 0.86) else { return }
        CacheDiskBudget.write(data, to: file(id, side, hasLogo ? "L" : "I"), maxBytes: CacheDiskBudget.radioCoverBytes)
    }
}

// MARK: - Обложка станции

enum StationArt {
    private static let cache: NSCache<NSString, UIImage> = {
        let c = NSCache<NSString, UIImage>(); c.countLimit = 200; c.totalCostLimit = 24 * 1024 * 1024; return c
    }()
    private static let logos: NSCache<NSString, UIImage> = {
        let c = NSCache<NSString, UIImage>(); c.countLimit = 100; c.totalCostLimit = 12 * 1024 * 1024; return c
    }()
    private static func cost(_ image: UIImage) -> Int {
        Int(image.size.width * image.scale * image.size.height * image.scale * 4)
    }

    static func cover(for station: RadioStation, side: CGFloat) async -> UIImage {
        let key = "\(station.id)|\(Int(side))|\(stableFileHash(station.favicon + station.homepage + station.name))" as NSString
        let diskID = key as String
        if let hit = cache.object(forKey: key) { return hit }
        if let disk = DiskCovers.load(id: diskID, side: Int(side)) {
            cache.setObject(disk, forKey: key, cost: cost(disk))
            return disk
        }
        let logo = await logo(for: station)
        let img = compose(logo: logo, name: station.name, side: side)
        // Если карточку уже пролистали и загрузка оборвалась, результат не запоминаем.
        if Task.isCancelled { return img }
        cache.setObject(img, forKey: key, cost: cost(img))
        DiskCovers.save(img, id: diskID, side: Int(side), hasLogo: logo != nil)
        return img
    }

    /// Ищем логотип: из каталога, затем по сайту станции.
    static func logo(for station: RadioStation) async -> UIImage? {
        let key = "\(station.id)|\(stableFileHash(station.favicon + station.homepage))" as NSString
        if let hit = logos.object(forKey: key) { return hit }
        for u in logoCandidates(for: station) {
            if Task.isCancelled { return nil }
            if let img = await LogoLoader.image(from: u),
               min(img.size.width, img.size.height) >= 32 {
                logos.setObject(img, forKey: key, cost: cost(img))
                return img
            }
        }
        return nil
    }

    private static func logoCandidates(for s: RadioStation) -> [String] {
        var out: [String] = []
        if !s.favicon.isEmpty { out.append(s.favicon) }
        let page = s.homepage.trimmingCharacters(in: .whitespacesAndNewlines)
        if !page.isEmpty {
            let full = page.contains("://") ? page : "http://" + page
            if let host = URL(string: full)?.host, !host.isEmpty {
                out.append("https://t1.gstatic.com/faviconV2?client=SOCIAL&type=FAVICON&url=https://\(host)&size=128")
                out.append("https://\(host)/apple-touch-icon.png")
            }
        }
        return out
    }

    /// Градиент из цветов логотипа, по центру логотип на белой плитке (или инициалы).
    static func compose(logo: UIImage?, name: String, side: CGFloat) -> UIImage {
        let (c1, c2) = gradientColors(logo: logo, name: name)
        let size = CGSize(width: side, height: side)
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        return UIGraphicsImageRenderer(size: size, format: format).image { ctx in
            let cg = ctx.cgContext
            let space = CGColorSpaceCreateDeviceRGB()
            if let grad = CGGradient(colorsSpace: space,
                                     colors: [c1.cgColor, c2.cgColor] as CFArray,
                                     locations: [0, 1]) {
                cg.drawLinearGradient(grad, start: .zero,
                                      end: CGPoint(x: side, y: side), options: [])
            }
            let tile = side * 0.56
            let tileRect = CGRect(x: (side - tile) / 2, y: (side - tile) / 2,
                                  width: tile, height: tile)
            if let logo {
                cg.saveGState()
                cg.setShadow(offset: CGSize(width: 0, height: side * 0.02),
                             blur: side * 0.05,
                             color: UIColor.black.withAlphaComponent(0.3).cgColor)
                UIColor.white.withAlphaComponent(0.96).setFill()
                UIBezierPath(roundedRect: tileRect, cornerRadius: tile * 0.22).fill()
                cg.restoreGState()

                let inner = tileRect.insetBy(dx: tile * 0.12, dy: tile * 0.12)
                let ratio = logo.size.width / max(logo.size.height, 1)
                var w = inner.width
                var h = w / max(ratio, 0.01)
                if h > inner.height {
                    h = inner.height
                    w = h * ratio
                }
                logo.draw(in: CGRect(x: inner.midX - w / 2, y: inner.midY - h / 2,
                                     width: w, height: h))
            } else {
                let attrs: [NSAttributedString.Key: Any] = [
                    .font: UIFont.systemFont(ofSize: side * 0.3, weight: .bold),
                    .foregroundColor: UIColor.white
                ]
                let s = NSAttributedString(string: initials(name), attributes: attrs)
                let ts = s.size()
                s.draw(at: CGPoint(x: (side - ts.width) / 2, y: (side - ts.height) / 2))
            }
        }
    }

    private static func gradientColors(logo: UIImage?, name: String) -> (UIColor, UIColor) {
        var base: [UIColor] = []
        if let logo { base = ArtPalette.colors(from: logo, count: 2) }
        let hue = CGFloat(stableHash(name) % 360) / 360
        let c1 = base.first ?? UIColor(hue: hue, saturation: 0.62, brightness: 0.78, alpha: 1)
        let c2 = base.count > 1 ? base[1] : shifted(c1)
        return (c1, c2)
    }

    private static func shifted(_ c: UIColor) -> UIColor {
        var h: CGFloat = 0
        var s: CGFloat = 0
        var b: CGFloat = 0
        var a: CGFloat = 0
        c.getHue(&h, saturation: &s, brightness: &b, alpha: &a)
        return UIColor(hue: (h + 0.08).truncatingRemainder(dividingBy: 1),
                       saturation: min(1, s + 0.05),
                       brightness: max(0.3, b - 0.25),
                       alpha: 1)
    }

    private static func stableHash(_ s: String) -> Int {
        var h = 5381
        for u in s.unicodeScalars {
            h = (h &* 33 &+ Int(u.value)) & 0x7fffffff
        }
        return h
    }

    private static func initials(_ name: String) -> String {
        let words = name.split(whereSeparator: { !$0.isLetter && !$0.isNumber })
        let letters = words.prefix(2).compactMap { $0.first }
        let s = String(letters).uppercased()
        return s.isEmpty ? "♪" : s
    }
}

struct StationCover: View {
    let station: RadioStation
    var corner: CGFloat = 14
    var side: CGFloat = 400
    @State private var image: UIImage?

    var body: some View {
        ArtworkImage(image: image, corner: corner)
            .task(id: "\(station.id)|\(station.favicon)|\(station.homepage)|\(station.name)|\(side)") {
                image = nil
                let value = await StationArt.cover(for: station, side: side)
                guard !Task.isCancelled else { return }
                image = value
            }
    }
}

// MARK: - Кэш списков станций

private struct RadioCacheEntry: Codable {
    let date: Date
    let page: RadioPage
}

/// Cache the raw pagination cursor, not the filtered station count.
enum RadioCache {
    private static let lock = NSLock()
    private static var memory: [String: RadioCacheEntry] = [:]
    static let freshFor: TimeInterval = 600
    private static let keepFor: TimeInterval = 7 * 86400

    private static let dir: URL = {
        let d = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("RadioLists", isDirectory: true)
        try? FileManager.default.createDirectory(at: d, withIntermediateDirectories: true)
        return d
    }()

    private static func file(for key: String) -> URL {
        dir.appendingPathComponent(stableFileHash(key) + ".json")
    }

    static func get(_ key: String) -> (page: RadioPage, fresh: Bool)? {
        lock.lock()
        var entry = memory[key]
        lock.unlock()
        if entry == nil, let data = try? Data(contentsOf: file(for: key)),
           let saved = try? JSONDecoder().decode(RadioCacheEntry.self, from: data) {
            entry = saved
            lock.lock()
            if memory.count >= 100, let oldest = memory.min(by: { $0.value.date < $1.value.date })?.key { memory.removeValue(forKey: oldest) }
            memory[key] = saved
            lock.unlock()
        }
        guard let e = entry else { return nil }
        let age = Date().timeIntervalSince(e.date)
        guard age >= 0, age < keepFor else { return nil }
        return (e.page, age < freshFor)
    }

    static func put(_ key: String, _ page: RadioPage) {
        let e = RadioCacheEntry(date: Date(), page: page)
        lock.lock()
        if memory.count >= 100, let oldest = memory.min(by: { $0.value.date < $1.value.date })?.key {
            memory.removeValue(forKey: oldest)
        }
        memory[key] = e
        lock.unlock()
        if let data = try? JSONEncoder().encode(e) {
            CacheDiskBudget.write(data, to: file(for: key), maxBytes: CacheDiskBudget.radioListBytes)
        }
    }
}

// MARK: - API каталога Radio Browser

enum RadioError: LocalizedError {
    case network, decoding, storage

    var errorDescription: String? {
        switch self {
        case .network: return "Не удалось связаться с каталогом станций. Проверьте интернет."
        case .decoding: return "Не удалось разобрать ответ каталога станций."
        case .storage: return "Не удалось сохранить станцию."
        }
    }
}

private struct RadioLossy<T: Decodable>: Decodable {
    let value: T?
    init(from decoder: Decoder) throws { value = try? T(from: decoder) }
}

private struct StationDTO: Decodable {
    let stationuuid: String
    let name: String?
    let url_resolved: String?
    let url: String?
    let homepage: String?
    let favicon: String?
    let tags: String?
    let country: String?
    let countrycode: String?
    let codec: String?
    let bitrate: Int?
    let lastcheckok: Int?
    let language: String?
    let hls: Int?

    var model: RadioStation? {
        guard UUID(uuidString: stationuuid) != nil, lastcheckok != 0,
              let stream = RadioRules.streamURL(url_resolved ?? "") ?? RadioRules.streamURL(url ?? "") else { return nil }
        let c = (codec ?? "").uppercased()
        if c.contains("OGG") || c.contains("VORBIS") || c.contains("OPUS") { return nil }
        let n = (name ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        guard !n.isEmpty else { return nil }
        return RadioStation(id: stationuuid.lowercased(), name: n, streamURL: stream.absoluteString,
                            homepage: homepage ?? "", favicon: favicon ?? "",
                            tags: tags ?? "", country: country ?? "",
                            countryCode: countrycode ?? "", codec: codec ?? "",
                            bitrate: bitrate ?? 0, language: language, hls: hls.map { $0 == 1 })
    }
}

enum RadioAPI {
    private static let servers = [
        "https://de1.api.radio-browser.info", "https://de2.api.radio-browser.info",
        "https://nl1.api.radio-browser.info", "https://at1.api.radio-browser.info"
    ]
    private static let session: URLSession = {
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = 5
        config.timeoutIntervalForResource = 8
        config.httpMaximumConnectionsPerHost = 2
        config.requestCachePolicy = .reloadIgnoringLocalCacheData
        return URLSession(configuration: config)
    }()
    static let pageSize = 60

    static func cached(query: RadioQuery, offset: Int = 0) async -> (page: RadioPage, fresh: Bool)? {
        let key = query.cacheKey(offset: offset, limit: pageSize)
        return await Task.detached(priority: .utility) { RadioCache.get(key) }.value
    }

    static func search(query: RadioQuery, offset: Int = 0) async throws -> RadioPage {
        let items = [
            URLQueryItem(name: "limit", value: String(pageSize)),
            URLQueryItem(name: "offset", value: String(offset)),
            URLQueryItem(name: "hidebroken", value: "true"),
            URLQueryItem(name: "order", value: "votes"),
            URLQueryItem(name: "reverse", value: "true")
        ] + query.items
        let result = try await request(path: "/json/stations/search", items: items)
        try Task.checkCancellation()
        // Count raw rows even if malformed or locally filtered; never skip usable rows.
        let page = RadioPage(stations: RadioRules.unique(result.compactMap { $0.value?.model }.filter(query.matchesFormat)),
                             nextOffset: RadioRules.nextOffset(rawCount: result.count, offset: offset, limit: pageSize))
        RadioCache.put(query.cacheKey(offset: offset, limit: pageSize), page)
        return page
    }

    /// Only catalog UUIDs leave the device; manual URLs are never sent to the catalog.
    static func refresh(id: String) async throws -> RadioStation? {
        guard UUID(uuidString: id) != nil else { return nil }
        let data = try await request(path: "/json/stations/byuuid/" + id.lowercased(), items: [])
        try Task.checkCancellation()
        return data.compactMap { $0.value?.model }.first { $0.id == id.lowercased() }
    }

    private typealias Response = [RadioLossy<StationDTO>]

    /// A fast empty result must not mask stations returned by another mirror.
    /// One failure never discards a successful response; cancellation ends outstanding requests.
    private static func request(path: String, items: [URLQueryItem]) async throws -> Response {
        try await withThrowingTaskGroup(of: Response.self) { group in
            for server in servers {
                group.addTask { try await fetchOne(server: server, path: path, items: items) }
            }
            var empty: Response?
            var lastError: Error = RadioError.network
            while !group.isEmpty {
                try Task.checkCancellation()
                do {
                    guard let result = try await group.next() else { break }
                    if result.contains(where: { $0.value?.model != nil }) {
                        group.cancelAll()
                        return result
                    }
                    if empty == nil || result.count > (empty?.count ?? 0) { empty = result }
                } catch {
                    try Task.checkCancellation()
                    lastError = error
                }
            }
            if let empty { return empty }
            throw lastError
        }
    }

    private static func fetchOne(server: String, path: String, items: [URLQueryItem]) async throws -> Response {
        guard var comps = URLComponents(string: server + path) else { throw RadioError.network }
        if !items.isEmpty { comps.queryItems = items }
        guard let url = comps.url else { throw RadioError.network }
        var req = URLRequest(url: url)
        req.timeoutInterval = 5
        req.setValue("Opal/1.0", forHTTPHeaderField: "User-Agent")
        let (data, resp) = try await session.data(for: req)
        guard (resp as? HTTPURLResponse)?.statusCode == 200 else { throw RadioError.network }
        guard data.count <= 4_000_000 else { throw RadioError.decoding }
        do { return try JSONDecoder().decode(Response.self, from: data) }
        catch { throw RadioError.decoding }
    }
}
