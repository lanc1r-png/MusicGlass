import Foundation

enum MusicOrganization {
    static func normalized(_ raw: String) -> String {
        raw.folding(options: [.caseInsensitive, .diacriticInsensitive, .widthInsensitive], locale: Locale(identifier: "en_US_POSIX"))
            .split(whereSeparator: { !$0.isLetter && !$0.isNumber }).joined(separator: " ")
    }

    static func positiveNumber(_ raw: String?) -> Int? {
        guard let raw else { return nil }
        let first = raw.split(separator: "/").first.map(String.init) ?? raw
        guard let n = Int(first.trimmingCharacters(in: .whitespacesAndNewlines)), (1...9999).contains(n) else { return nil }
        return n
    }

    static func discDirectory(_ relativePath: String) -> (directory: String, disc: Int?) {
        let directory = (relativePath as NSString).deletingLastPathComponent
        let last = (directory as NSString).lastPathComponent
        let name = normalized(last).replacingOccurrences(of: " ", with: "")
        for prefix in ["disc", "disk", "cd", "диск"] where name.hasPrefix(prefix) {
            if let number = positiveNumber(String(name.dropFirst(prefix.count))) {
                return ((directory as NSString).deletingLastPathComponent, number)
            }
        }
        return (directory, nil)
    }

    static func albumKey(title: String, albumArtist: String?, artist: String, folderID: String, relativePath: String) -> String {
        let dir = discDirectory(relativePath).directory
        let album = normalized(title)
        let explicit = albumArtist.map(normalized) ?? ""
        // Keep different folders/releases distinct. Without an album artist, a shared
        // directory identifies a compilation; loose files must not combine by title alone.
        let loose = dir.isEmpty || (folderID == "local" && normalized(dir) == normalized("Музыка"))
        let artistKey = loose ? (explicit.isEmpty ? normalized(artist) : explicit) : ""
        return [folderID, dir.lowercased(), album, artistKey].map { "\($0.utf8.count):\($0)" }.joined()
    }

    static func trackOrder(disc: Int?, track: Int?, relativePath: String) -> (Int, Int, String) {
        (disc ?? discDirectory(relativePath).disc ?? 1, track ?? Int.max, relativePath)
    }

    static func lyricMatches(title: String, artist: String, duration: Double,
                             candidateTitle: String?, candidateArtist: String?, candidateDuration: Double?) -> Bool {
        guard let candidateTitle, let candidateArtist,
              !normalized(artist).isEmpty,
              normalized(title) == normalized(candidateTitle),
              normalized(artist) == normalized(candidateArtist) else { return false }
        if duration > 0 {
            guard duration.isFinite, let candidateDuration, candidateDuration.isFinite,
                  abs(duration - candidateDuration) <= 5 else { return false }
        }
        return true
    }
}

struct TimedLyric: Equatable {
    let time: Double
    let text: String
}

enum LocalLRC {
    static func parse(_ text: String) -> [TimedLyric] {
        let clean = text.trimmingCharacters(in: CharacterSet(charactersIn: "\u{FEFF}"))
        let rows = clean.components(separatedBy: .newlines)
        var offset = 0.0
        for line in rows {
            let line = line.trimmingCharacters(in: .whitespaces)
            if line.lowercased().hasPrefix("[offset:"), line.hasSuffix("]"),
               let value = Double(line.dropFirst(8).dropLast()), value.isFinite {
                offset = min(max(value / 1000, -3600), 3600)
            }
        }
        var entries: [(Double, Int, String)] = []
        for raw in rows {
            var rest = Substring(raw.trimmingCharacters(in: .whitespaces))
            var times: [Double] = []
            while rest.hasPrefix("["), let close = rest.firstIndex(of: "]") {
                let tag = rest[rest.index(after: rest.startIndex)..<close]
                let parts = tag.split(separator: ":")
                if parts.count == 2, let minutes = Double(parts[0]), let seconds = Double(parts[1]),
                   minutes.isFinite, seconds.isFinite, minutes >= 0, minutes <= 1440, seconds >= 0, seconds < 60 {
                    times.append(max(0, minutes * 60 + seconds + offset))
                }
                rest = rest[rest.index(after: close)...]
            }
            for time in times { entries.append((time, entries.count, rest.trimmingCharacters(in: .whitespaces))) }
        }
        return entries.sorted { $0.0 == $1.0 ? $0.1 < $1.1 : $0.0 < $1.0 }
            .map { TimedLyric(time: $0.0, text: $0.2) }
    }
}

enum SafeM3U {
    struct Reference: Equatable {
        let sourceID: String?
        let path: String
    }
    static let sourceMarker = "#OPAL-SOURCE:"
    static func safePath(_ path: String) -> Bool {
        !path.isEmpty && !path.contains("\\") && !path.contains("\0") &&
            !path.contains("://") && !path.hasPrefix("file:") &&
            !path.split(separator: "/", omittingEmptySubsequences: false).contains("..")
    }
    static func parse(_ text: String) -> [Reference] {
        var sourceID: String?
        var references: [Reference] = []
        for raw in text.components(separatedBy: .newlines).prefix(100_000) {
            let line = raw.trimmingCharacters(in: .whitespaces).trimmingCharacters(in: CharacterSet(charactersIn: "\u{FEFF}"))
            if line.hasPrefix(sourceMarker) {
                sourceID = String(line.dropFirst(sourceMarker.count))
            } else if !line.hasPrefix("#"), !line.isEmpty {
                if safePath(line) { references.append(Reference(sourceID: sourceID, path: line)) }
                sourceID = nil
            }
        }
        return references
    }
    static func encode(_ references: [Reference]) -> String {
        let lines = references.filter { safePath($0.path) && !$0.path.contains("\n") && !$0.path.contains("\r") && !$0.path.hasPrefix("#") }.flatMap { item -> [String] in
            var lines: [String] = []
            if let sourceID = item.sourceID, !sourceID.contains("\n"), !sourceID.contains("\r") {
                lines.append(sourceMarker + sourceID)
            }
            lines.append(item.path)
            return lines
        }
        return (["#EXTM3U"] + lines).joined(separator: "\n") + "\n"
    }
}

struct ListeningEntry: Codable, Equatable {
    var plays: Int = 0
    var seconds: Double = 0
    var lastPlayed: Date? = nil
}

/// Counts audible intervals, not scrubbing, buffering, or time elapsed while suspended.
struct ListeningSession {
    private(set) var trackID: String?
    private var lastTime: Double?
    private var elapsed: Double = 0
    private var counted = false

    mutating func begin() { trackID = nil; lastTime = nil; elapsed = 0; counted = false }
    mutating func pause() { lastTime = nil }
    mutating func sample(trackID: String, uptime: Double, duration: Double) -> (seconds: Double, newPlay: Bool)? {
        guard uptime.isFinite else { return nil }
        if self.trackID != trackID { begin(); self.trackID = trackID }
        defer { lastTime = uptime }
        guard let lastTime else { return nil }
        let delta = uptime - lastTime
        guard delta > 0, delta <= 3 else { return nil }
        elapsed += delta
        let threshold = duration.isFinite && duration > 0 ? min(10, max(1, duration * 0.5)) : 10
        let qualifies = !counted && elapsed >= threshold
        if qualifies { counted = true }
        return (delta, qualifies)
    }
}
