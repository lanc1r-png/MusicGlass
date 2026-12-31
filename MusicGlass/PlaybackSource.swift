import Foundation

enum PlaybackSource {
    case avPlayer, appleMusic

    /// Returns the engine that must relinquish playback on a source change.
    mutating func switchTo(_ next: Self) -> Self? {
        guard self != next else { return nil }
        let previous = self
        self = next
        return previous
    }
}

struct AppleMusicQueue<Item> {
    let items: [Item]
    let startItem: Item

    init?(_ items: [Item], startAt index: Int) {
        guard items.indices.contains(index) else { return nil }
        self.items = items
        self.startItem = items[index]
    }
}

enum AppleMusicSearch {
    static func terms(_ query: String) -> [Substring] {
        query.split(whereSeparator: { $0.isWhitespace })
    }

    static func matches(_ terms: [Substring], in fields: [String]) -> Bool {
        terms.allSatisfy { term in
            fields.contains { $0.localizedStandardContains(String(term)) }
        }
    }
}


/// Queue entries have their own identity, even when the same track occurs multiple times.
struct PlaybackEntries<Item> {
    struct Entry {
        let id: UUID
        let item: Item

        init(_ item: Item) {
            self.id = UUID()
            self.item = item
        }
    }

    private(set) var original: [Entry] = []
    private(set) var ordered: [Entry] = []

    var items: [Item] { ordered.map(\.item) }

    mutating func reset(_ items: [Item], selected: Int, shuffled: Bool) -> Int? {
        original = items.map(Entry.init)
        ordered = original
        guard ordered.indices.contains(selected) else { return nil }
        return shuffled ? setShuffle(true, selected: selected) : selected
    }

    mutating func setShuffle(_ enabled: Bool, selected: Int) -> Int? {
        guard ordered.indices.contains(selected) else { return nil }
        let current = ordered[selected]
        if enabled {
            ordered = [current] + original.filter { $0.id != current.id }.shuffled()
            return 0
        }
        ordered = original
        return ordered.firstIndex { $0.id == current.id }
    }

    mutating func remove(at index: Int) {
        guard ordered.indices.contains(index) else { return }
        let entry = ordered.remove(at: index)
        original.removeAll { $0.id == entry.id }
    }

    mutating func insert(_ items: [Item], after index: Int) {
        guard ordered.indices.contains(index) else { return }
        let current = ordered[index]
        let inserted = items.map(Entry.init)
        ordered.insert(contentsOf: inserted, at: index + 1)
        if let old = original.firstIndex(where: { $0.id == current.id }) {
            original.insert(contentsOf: inserted, at: old + 1)
        }
    }

    mutating func append(_ items: [Item]) {
        let inserted = items.map(Entry.init)
        ordered += inserted
        original += inserted
    }

    /// Move only entries after the current track. Original order remains available while shuffled.
    mutating func moveUpcoming(current: Int, offsets: IndexSet, destination: Int, shuffled: Bool) {
        guard ordered.indices.contains(current) else { return }
        let prefix = Array(ordered.prefix(current + 1))
        var tail = Array(ordered.dropFirst(current + 1))
        guard destination >= 0, destination <= tail.count,
              offsets.allSatisfy({ tail.indices.contains($0) }) else { return }
        let moving = offsets.map { tail[$0] }
        let adjusted = destination - offsets.filter { $0 < destination }.count
        for offset in offsets.reversed() { tail.remove(at: offset) }
        tail.insert(contentsOf: moving, at: adjusted)
        ordered = prefix + tail
        if !shuffled { original = ordered }
    }

    func isValid(selected index: Int) -> Bool {
        guard ordered.indices.contains(index), ordered.count == original.count else { return false }
        let orderIDs = Set(ordered.map(\.id))
        return orderIDs.count == ordered.count && orderIDs == Set(original.map(\.id))
    }
}
extension PlaybackEntries.Entry: Codable where Item: Codable {}
extension PlaybackEntries: Codable where Item: Codable {}

/// A system interruption may auto-resume only a track the user wanted to play.
/// User pause, route loss, source switch and failure all clear the pending intent.
struct PlaybackIntent {
    private(set) var requested = false
    private var resumePending = false

    mutating func play() {
        requested = true
        resumePending = false
    }

    mutating func pause() {
        requested = false
        resumePending = false
    }

    mutating func interruptionBegan() {
        resumePending = resumePending || requested
        requested = false
    }

    mutating func interruptionEnded(allowed: Bool) -> Bool {
        let resume = allowed && resumePending
        resumePending = false
        return resume
    }
}

enum PlaybackPosition {
    static func clamp(_ position: Double, duration: Double) -> Double? {
        guard position.isFinite else { return nil }
        let value = max(0, position)
        return duration.isFinite && duration > 0 ? min(value, duration) : value
    }
}


/// Optional, attenuation-only normalization from ReplayGain tags. Original bytes are never changed.
/// Reject unknown tag structures and never boost or create clipping.
enum LocalReplayGain {
    static func volume(gain: String?, peak: String?) -> Float {
        func number(_ string: String?) -> Double? {
            guard let string else { return nil }
            let trimmed = string.trimmingCharacters(in: .whitespacesAndNewlines)
            let stripped = trimmed.lowercased().hasSuffix("db")
                ? String(trimmed.dropLast(2)).trimmingCharacters(in: .whitespacesAndNewlines)
                : trimmed
            guard let number = Double(stripped), number.isFinite else { return nil }
            return number
        }
        guard let gain = number(gain), (-60...30).contains(gain) else { return 1 }
        var factor = min(1.0, pow(10, gain / 20))
        if let peak = number(peak), peak > 0 { factor = min(factor, 1 / peak) }
        return Float(max(0, factor))
    }

    static func read(from url: URL) -> Float {
        guard ["mp3", "flac"].contains(url.pathExtension.lowercased()),
              let handle = try? FileHandle(forReadingFrom: url) else { return 1 }
        defer { try? handle.close() }
        guard let data = try? handle.read(upToCount: 1_048_576) else { return 1 }
        return volume(from: data)
    }

    static func volume(from data: Data) -> Float {
        let bytes = [UInt8](data.prefix(1_048_576))
        var tags: [String: String] = [:]
        func save(_ name: String, _ value: String) {
            let key = name.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            guard key == "replaygain_track_gain" || key == "replaygain_track_peak" else { return }
            if tags[key] == nil { tags[key] = value }
        }
        func be(_ offset: Int, _ count: Int) -> Int? {
            guard offset >= 0, count >= 0, offset <= bytes.count - count else { return nil }
            return bytes[offset..<offset+count].reduce(0) { ($0 << 8) | Int($1) }
        }
        func le(_ offset: Int) -> Int? {
            guard offset >= 0, offset <= bytes.count - 4 else { return nil }
            return (0..<4).reduce(0) { $0 | (Int(bytes[offset+$1]) << ($1 * 8)) }
        }
        func syncsafe(_ offset: Int) -> Int? {
            guard offset >= 0, offset <= bytes.count - 4,
                  bytes[offset..<offset+4].allSatisfy({ $0 < 128 }) else { return nil }
            return bytes[offset..<offset+4].reduce(0) { ($0 << 7) | Int($1) }
        }

        if bytes.starts(with: Array("ID3".utf8)) {
            guard bytes.count >= 10, [3, 4].contains(bytes[3]), bytes[5] == 0,
                  let size = syncsafe(6), size <= bytes.count - 10 else { return 1 }
            var p = 10
            let end = 10 + size
            while p <= end - 10 {
                if bytes[p] == 0 { break }
                let frameSize = bytes[3] == 4 ? syncsafe(p+4) : be(p+4, 4)
                guard let length = frameSize, length > 0, length <= end - p - 10 else { return 1 }
                if bytes[p..<p+4].elementsEqual("TXXX".utf8), bytes[p+8] == 0, bytes[p+9] == 0, length >= 3 {
                    let encoding = bytes[p+10]
                    if encoding == 0 || encoding == 3,
                       let text = String(bytes: bytes[p+11..<p+10+length], encoding: encoding == 0 ? .isoLatin1 : .utf8) {
                        let parts = text.split(separator: "\0", maxSplits: 1, omittingEmptySubsequences: false)
                        if parts.count == 2 { save(String(parts[0]), String(parts[1]).trimmingCharacters(in: CharacterSet(charactersIn: "\0"))) }
                    }
                }
                p += 10 + length
            }
        } else if bytes.starts(with: Array("fLaC".utf8)) {
            var p = 4
            while p <= bytes.count - 4 {
                let header = bytes[p]
                guard let size = be(p+1, 3), size <= bytes.count - p - 4 else { return 1 }
                let end = p + 4 + size
                if header & 0x7f == 4 {
                    var q = p+4
                    guard let vendor = le(q), vendor <= end - q - 8 else { return 1 }
                    q += 4 + vendor
                    guard let count = le(q), count <= 4096 else { return 1 }
                    q += 4
                    for _ in 0..<count {
                        guard let length = le(q), length <= end - q - 4 else { return 1 }
                        q += 4
                        if let comment = String(bytes: bytes[q..<q+length], encoding: .utf8),
                           let eq = comment.firstIndex(of: "=") {
                            save(String(comment[..<eq]), String(comment[comment.index(after: eq)...]))
                        }
                        q += length
                    }
                    break
                }
                if header & 0x80 != 0 { break }
                p = end
            }
        }
        return volume(gain: tags["replaygain_track_gain"], peak: tags["replaygain_track_peak"])
    }
}


/// Three-band, constant-frame-count local EQ. The crossover states are independent per channel.
/// The conservative headroom normalizes the worst-case sum of filter coefficients, so a
/// bounded input signal cannot clip when a relative band is boosted.
struct LocalThreeBandEQ {
    struct FilterState {
        var low: Float = 0
        var midLow: Float = 0
    }

    let lowAlpha: Float
    let midAlpha: Float
    let direct: Float
    let midComponent: Float
    let lowComponent: Float

    init?(sampleRate: Double, lowDB: Double, midDB: Double, highDB: Double) {
        guard sampleRate.isFinite, sampleRate >= 16_000,
              lowDB.isFinite, midDB.isFinite, highDB.isFinite else { return nil }
        func gain(_ db: Double) -> Double { pow(10, min(6, max(-6, db)) / 20) }
        let low = gain(lowDB), mid = gain(midDB), high = gain(highDB)
        let a = high, b = mid - high, c = low - mid
        let headroom = max(1, abs(a) + abs(b) + abs(c))
        lowAlpha = Float(1 - exp(-2 * Double.pi * 250 / sampleRate))
        midAlpha = Float(1 - exp(-2 * Double.pi * 4000 / sampleRate))
        direct = Float(a / headroom)
        midComponent = Float(b / headroom)
        lowComponent = Float(c / headroom)
    }

    @inline(__always)
    func sample(_ input: Float, state: inout FilterState) -> Float {
        guard input.isFinite else { state = FilterState(); return 0 }
        state.low += lowAlpha * (input - state.low)
        state.midLow += midAlpha * (input - state.midLow)
        let output = direct * input + midComponent * state.midLow + lowComponent * state.low
        return min(1, max(-1, output))
    }
}
