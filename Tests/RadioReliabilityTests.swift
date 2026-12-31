import Foundation

@main
struct RadioReliabilityTests {
    static func main() throws {
        let url = "https://example.invalid/live.mp3"
        var a = try RadioStation.manual(name: "Same", url: url)
        var b = try RadioStation.manual(name: "Same", url: "http://example.invalid/new")
        precondition(a.id != b.id && a.isManual)
        precondition(RadioRules.unique([a, b, a]).map(\.id) == [a.id, b.id])
        let oldA = a
        a.streamURL = "https://example.invalid/replacement"
        precondition(RadioRules.appended(a, to: [b, oldA]).map(\.streamURL) == [a.streamURL, b.streamURL])
        precondition(RadioRules.appended(a, to: [b], maxCount: 1) == [a])

        for invalid in ["file:///tmp/test", "https://", "ftp://example.invalid", "https://u:p@example.invalid/",
                        "https://example.invalid/?access_token=secret", "https://example.invalid/#abc"] {
            precondition(RadioRules.streamURL(invalid) == nil)
        }
        precondition(RadioRules.streamURL(url) != nil)

        // Old favorite files must decode even without the new optional language/HLS fields.
        let old = """
        {"id":"old","name":"Old station","streamURL":"https://example.invalid/live.mp3","homepage":"","favicon":"",
        "tags":"","country":"","countryCode":"","codec":"MP3","bitrate":128}
        """
        let decoded = try JSONDecoder().decode(RadioStation.self, from: Data(old.utf8))
        precondition(decoded.id == "old" && decoded.language == nil && decoded.hls == nil)

        var filters = RadioFilters()
        filters.format = .hls
        filters.language = "english"
        filters.minBitrate = 128
        filters.countryCode = "GB"
        filters.codec = "AAC"
        b.hls = true
        a.hls = false
        let query = RadioQuery(name: "Same", tag: nil, countryCode: "US", filters: filters)
        precondition(query.matchesFormat(b) && !query.matchesFormat(a) && !query.matchesFormat(decoded))
        precondition(query.items.contains(where: { $0.name == "countrycode" && $0.value == "US" }))
        precondition(query.items.contains(where: { $0.name == "bitrateMin" && $0.value == "128" }))
        precondition(query.cacheKey(offset: 0, limit: 60) != query.cacheKey(offset: 60, limit: 60))
        precondition(RadioRules.nextOffset(rawCount: 60, offset: 60, limit: 60) == 120)
        precondition(RadioRules.nextOffset(rawCount: 59, offset: 60, limit: 60) == nil)

        var budget = RadioRetryBudget()
        precondition(budget.nextDelay() == 1)
        precondition(budget.nextDelay() == 3)
        precondition(budget.nextDelay() == 6)
        precondition(budget.nextDelay() == nil)
        budget.reset()
        precondition(budget.nextDelay() == 1)
        print("Radio reliability tests passed")
    }
}
