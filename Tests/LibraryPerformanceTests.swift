import Foundation

@main
struct LibraryPerformanceTests {
    static func main() {
        var gate = LibraryPerformance.RefreshGate()
        precondition(gate.delay(now: 0) == 0)
        gate.mark(now: 100)
        precondition(gate.delay(now: 100) == 30)
        precondition(gate.delay(now: 115) == 15)
        precondition(gate.delay(now: 130) == 0)
        precondition(gate.delay(now: 50) == 0)
        let date = Date(timeIntervalSince1970: 100)
        precondition(LibraryPerformance.canReuse(previousDate: date, previousSize: 1024, date: date, size: 1024))
        precondition(!LibraryPerformance.canReuse(previousDate: date, previousSize: 1024, date: date, size: 1025))
        precondition(!LibraryPerformance.canReuse(previousDate: date, previousSize: 1024, date: date.addingTimeInterval(1), size: 1024))
        precondition(!LibraryPerformance.canReuse(previousDate: nil, previousSize: 1024, date: nil, size: 1024))
        precondition(!LibraryPerformance.canReuse(previousDate: date, previousSize: nil, date: date, size: nil))
        // Synthetic large library: only 50 changed file fingerprints require metadata work.
        let total = 50_000
        let changed = (0..<total).filter { i in
            !LibraryPerformance.canReuse(previousDate: date, previousSize: i, date: date, size: i % 1000 == 0 ? i + 1 : i)
        }
        precondition(changed.count == 50)

        let entries = (0..<10_000).map {
            LibraryPerformance.CacheEntry(id: String($0), date: Date(timeIntervalSince1970: Double($0)), bytes: 1024)
        }
        let evicted = Set(LibraryPerformance.evictions(entries, maxBytes: 2 * 1024 * 1024, maxCount: 4000))
        precondition(evicted.count == 10_000 - 2048)
        precondition(evicted.contains("0") && !evicted.contains("9999"))
        let countBound = LibraryPerformance.evictions(entries, maxBytes: Int.max, maxCount: 4000)
        precondition(countBound.count == 6000)
        precondition(LibraryPerformance.evictions(entries, maxBytes: 0, maxCount: 0).count == 10_000)
        let oversized = LibraryPerformance.CacheEntry(id: "oversized", date: Date(), bytes: Int.max)
        precondition(LibraryPerformance.evictions([oversized], maxBytes: 1024, maxCount: 100) == ["oversized"])
        print("Library performance: 50,000 fingerprints, 10,000 cache entries; refresh/reuse/budget policies passed")
    }
}
