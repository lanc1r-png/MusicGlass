import Foundation

struct RadioStation: Codable, Identifiable, Hashable {
    let id: String
    var name: String
    var streamURL: String
    var homepage: String
    var favicon: String
    var tags: String
    var country: String
    var countryCode: String
    var codec: String
    var bitrate: Int
    var language: String? = nil
    var hls: Bool? = nil
    var isManual: Bool { id.hasPrefix("manual-") }


    /// Главный жанр (первый тег).
    var genre: String {
        let first = tags.split(separator: ",")
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .first { !$0.isEmpty } ?? ""
        guard !first.isEmpty else { return "" }
        return String(first.prefix(1)).uppercased() + String(first.dropFirst())
    }

    var subtitle: String {
        let parts = [genre, country, codec, bitrate > 0 ? "\(bitrate) кбит/с" : ""].filter { !$0.isEmpty }
        return parts.isEmpty ? "Интернет-радио" : parts.joined(separator: " · ")
    }
}



extension RadioStation {
    static func manual(name: String, url: String) throws -> RadioStation {
        guard let address = RadioRules.streamURL(url) else { throw RadioRules.Error.invalidURL }
        let title = name.trimmingCharacters(in: .whitespacesAndNewlines)
        return RadioStation(id: "manual-" + UUID().uuidString.lowercased(),
                            name: title.isEmpty ? "Моя станция" : String(title.prefix(160)),
                            streamURL: address.absoluteString, homepage: "", favicon: "", tags: "",
                            country: "", countryCode: "", codec: "", bitrate: 0)
    }
}

enum RadioRules {
    enum Error: LocalizedError {
        case invalidURL
        var errorDescription: String? { "Введите прямую HTTP(S)-ссылку на эфир без логина, пароля и токена доступа." }
    }

    /// Keep private stream URLs on-device; reject userinfo and obvious secret-bearing query fields.
    static func streamURL(_ input: String) -> URL? {
        let trimmed = input.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed.utf8.count <= 4096,
              trimmed.rangeOfCharacter(from: .controlCharacters) == nil,
              let parts = URLComponents(string: trimmed),
              let scheme = parts.scheme?.lowercased(), ["https", "http"].contains(scheme),
              let host = parts.host, !host.isEmpty, parts.user == nil, parts.password == nil,
              parts.fragment == nil else { return nil }
        let secrets = Set(["token", "access_token", "apikey", "api_key", "key", "password", "pass", "auth", "authorization", "signature", "sig", "secret", "credential"])
        if let query = parts.queryItems, query.contains(where: {
            let field = $0.name.lowercased()
            return secrets.contains(field) || field.hasPrefix("x-amz-")
        }) { return nil }
        return parts.url
    }

    static func unique(_ stations: [RadioStation]) -> [RadioStation] {
        var seen = Set<String>()
        return stations.filter { !$0.id.isEmpty && seen.insert($0.id.lowercased()).inserted }
    }

    static func nextOffset(rawCount: Int, offset: Int, limit: Int) -> Int? {
        guard limit > 0, rawCount >= limit, offset >= 0, offset <= 100_000,
              rawCount <= 10_000 else { return nil }
        return offset + rawCount
    }

    static func appended(_ station: RadioStation, to recent: [RadioStation], maxCount: Int = 40) -> [RadioStation] {
        Array(unique([station] + recent).prefix(max(0, maxCount)))
    }
}

struct RadioFilters: Hashable {
    var countryCode = ""
    var language = ""
    var codec = ""
    var minBitrate = 0
    var format = RadioFormat.any

    var active: Bool { self != RadioFilters() }
}

enum RadioFormat: String, CaseIterable, Identifiable {
    case any, direct, hls
    var id: String { rawValue }
    var title: String {
        switch self {
        case .any: return "Все"
        case .direct: return "Прямой поток"
        case .hls: return "HLS"
        }
    }
}

struct RadioQuery: Hashable {
    var name: String?
    var tag: String?
    var countryCode: String?
    var filters = RadioFilters()

    var items: [URLQueryItem] {
        var result: [URLQueryItem] = []
        func add(_ name: String, _ value: String?) {
            if let value, !value.isEmpty { result.append(URLQueryItem(name: name, value: value)) }
        }
        add("name", name)
        add("tag", tag)
        add("countrycode", countryCode ?? filters.countryCode)
        add("language", filters.language.trimmingCharacters(in: .whitespacesAndNewlines))
        add("codec", filters.codec)
        if filters.minBitrate > 0 { add("bitrateMin", String(filters.minBitrate)) }
        return result
    }

    func matchesFormat(_ station: RadioStation) -> Bool {
        switch filters.format {
        case .any: return true
        case .direct: return station.hls == false
        case .hls: return station.hls == true
        }
    }

    func cacheKey(offset: Int, limit: Int) -> String {
        let encoded = items.map { "\($0.name.utf8.count):\($0.name)\(($0.value ?? "").utf8.count):\($0.value ?? "")" }.joined(separator: "|")
        return "v2|\(encoded)|\(filters.format.rawValue)|\(offset)|\(limit)"
    }
}

struct RadioPage: Codable {
    let stations: [RadioStation]
    let nextOffset: Int?
}

struct RadioRetryBudget {
    private(set) var attempts = 0
    static let delays: [UInt64] = [1, 3, 6]
    mutating func nextDelay() -> UInt64? {
        guard attempts < Self.delays.count else { return nil }
        defer { attempts += 1 }
        return Self.delays[attempts]
    }
    mutating func reset() { attempts = 0 }
}
