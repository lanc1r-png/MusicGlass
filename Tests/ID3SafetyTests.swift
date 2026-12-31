import Foundation

@main
struct ID3SafetyTests {
    private static let audio = Data([0xFF, 0xFB, 0x90, 0x64, 1, 2, 3, 4, 5, 6])
    private static let unknown = Data([0x58,0x58,0x58,0x58,0,0,0,2,0,0,0xAB,0xCD])
    private static func header(_ version: UInt8, _ body: Data, flags: UInt8 = 0) -> Data {
        precondition(body.count < 128)
        return Data([0x49,0x44,0x33,version,0,flags,0,0,0,UInt8(body.count)]) + body + audio
    }
    private static func reject(_ body: Data) {
        do {
            _ = try ID3Writer.rewrittenData(.init(title: "Test"), original: body)
            fatalError("Unsupported or damaged data was accepted")
        } catch { }
    }
    static func main() throws {
        let v3 = header(3, unknown)
        let v4 = header(4, unknown)
        for (index, initial) in [v3, v4].enumerated() {
            let rewritten = try ID3Writer.rewrittenData(.init(title: "Новый тег", year: "2026"), original: initial)
            precondition(rewritten[3] == UInt8(index + 3))
            precondition(rewritten.suffix(audio.count).elementsEqual(audio))
            precondition(rewritten.range(of: unknown) != nil)
            let repeated = try ID3Writer.rewrittenData(.init(title: "Again"), original: rewritten)
            precondition(repeated.range(of: unknown) != nil)
            precondition(repeated.suffix(audio.count).elementsEqual(audio))
        }
        let created = try ID3Writer.rewrittenData(.init(title: "Test"), original: audio)
        precondition(created.suffix(audio.count).elementsEqual(audio))
        let same = try ID3Writer.rewrittenData(.init(), original: audio)
        precondition(same == audio)
        reject(header(2, unknown))
        reject(header(3, unknown, flags: 0x80))
        reject(header(4, unknown, flags: 0x10))
        var flagged = unknown
        flagged[9] = 4
        reject(header(3, flagged))
        var oversized = unknown
        oversized[7] = 127
        reject(header(3, oversized))
        reject(Data([0x49,0x44,0x33]))
        reject(Data([1,2,3,4,5]))
        var malformed = v4
        malformed[9] = 0xFF
        reject(malformed)
        print("ID3 safety checks passed")
    }
}
