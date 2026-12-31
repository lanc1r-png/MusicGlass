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
