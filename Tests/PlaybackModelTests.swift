import Foundation

@main
struct PlaybackModelTests {
    static func main() {
        var source = PlaybackSource.avPlayer
        precondition(source.switchTo(.avPlayer) == nil, "Local and radio use the same engine")
        precondition(source.switchTo(.appleMusic) == .avPlayer, "Apple Music must release AV playback")
        precondition(source.switchTo(.appleMusic) == nil, "Reselecting music keeps the system route")
        precondition(source.switchTo(.avPlayer) == .appleMusic, "Local or radio must release the Music player")

        let songs = ["downloaded", "cloud", "downloaded"]
        let queue = AppleMusicQueue(songs, startAt: 1)
        precondition(queue?.items == songs && queue?.startItem == "cloud",
                     "Queue preserves the selected position, ordering, and standalone cloud items")
        precondition(AppleMusicQueue(songs, startAt: -1) == nil)
        precondition(AppleMusicQueue(songs, startAt: songs.count) == nil)
        precondition(AppleMusicQueue([String](), startAt: 0) == nil)

        precondition(AppleMusicSearch.matches(AppleMusicSearch.terms("  BEYONCE\nhalo "), in: ["Halo", "Beyoncé"]))
        precondition(!AppleMusicSearch.matches(AppleMusicSearch.terms("Halo remix"), in: ["Halo", "Beyoncé"]))
        precondition(AppleMusicSearch.matches(AppleMusicSearch.terms(" "), in: ["Альбом"]))
        precondition(AppleMusicSearch.matches(AppleMusicSearch.terms("песни"), in: ["Мои песни"]))
        var local = PlaybackEntries<String>()
        precondition(local.reset(["A", "B", "A", "C"], selected: 2, shuffled: false) == 2)
        let selected = local.ordered[2].id
        precondition(local.setShuffle(true, selected: 2) == 0)
        precondition(local.ordered[0].id == selected && local.items.filter { $0 == "A" }.count == 2)
        precondition(local.setShuffle(false, selected: 0) == 2)
        local.remove(at: 0)
        precondition(local.items == ["B", "A", "C"])
        precondition(local.ordered[1].id == selected)
        local.insert(["A", "D"], after: 1)
        precondition(local.items == ["B", "A", "A", "D", "C"])
        local.moveUpcoming(current: 1, offsets: IndexSet(integer: 2), destination: 0, shuffled: false)
        precondition(local.items == ["B", "A", "C", "A", "D"])
        local.append(["A"])
        precondition(local.items == ["B", "A", "C", "A", "D", "A"])
        let encoded = try! JSONEncoder().encode(local)
        let restored = try! JSONDecoder().decode(PlaybackEntries<String>.self, from: encoded)
        precondition(restored.isValid(selected: 1) && restored.items == local.items)
        precondition(restored.ordered[1].id == selected)
        precondition(!restored.isValid(selected: 100))

        var intent = PlaybackIntent()
        intent.interruptionBegan()
        precondition(!intent.interruptionEnded(allowed: true), "A paused player must stay paused")
        intent.play()
        intent.interruptionBegan()
        precondition(!intent.requested && intent.interruptionEnded(allowed: true))
        intent.play()
        intent.interruptionBegan()
        intent.pause()
        precondition(!intent.interruptionEnded(allowed: true), "User pause overrides automatic resume")
        intent.play()
        intent.interruptionBegan()
        precondition(!intent.interruptionEnded(allowed: false))
        precondition(PlaybackPosition.clamp(.nan, duration: 10) == nil)
        precondition(PlaybackPosition.clamp(-2, duration: 10) == 0)
        precondition(PlaybackPosition.clamp(20, duration: 10) == 10)
        precondition(PlaybackPosition.clamp(20, duration: 0) == 20)

        precondition(abs(LocalReplayGain.volume(gain: "-6.00 dB", peak: nil) - 0.501187) < 0.001)
        precondition(LocalReplayGain.volume(gain: "+6 dB", peak: nil) == 1, "Never boost")
        precondition(LocalReplayGain.volume(gain: "0 dB", peak: "2.0") == 0.5)
        precondition(LocalReplayGain.volume(gain: "NaN", peak: nil) == 1)
        let payload = Data([3]) + Data("REPLAYGAIN_TRACK_GAIN".utf8) + Data([0]) + Data("-6 dB".utf8)
        let frame = Data("TXXX".utf8) + Data([0, 0, 0, UInt8(payload.count), 0, 0]) + payload
        let tagged = Data("ID3".utf8) + Data([3, 0, 0, 0, 0, 0, UInt8(frame.count)]) + frame
        precondition(abs(LocalReplayGain.volume(from: tagged) - 0.501187) < 0.001)
        precondition(LocalReplayGain.volume(from: Data(tagged.dropLast())) == 1)
        let flatEQ = LocalThreeBandEQ(sampleRate: 48_000, lowDB: 0, midDB: 0, highDB: 0)!
        var flatState = LocalThreeBandEQ.FilterState()
        precondition(flatEQ.sample(0.7, state: &flatState) == 0.7)
        precondition(flatEQ.sample(-0.2, state: &flatState) == -0.2)
        precondition(LocalThreeBandEQ(sampleRate: .nan, lowDB: 0, midDB: 0, highDB: 0) == nil)
        let bassEQ = LocalThreeBandEQ(sampleRate: 48_000, lowDB: 6, midDB: 0, highDB: -6)!
        func rms(_ frequency: Double) -> Double {
            var state = LocalThreeBandEQ.FilterState()
            var square = 0.0
            let sampleCount = 24_000
            for i in 0..<sampleCount {
                let input = Float(0.8 * sin(2 * Double.pi * frequency * Double(i) / 48_000))
                let output = bassEQ.sample(input, state: &state)
                precondition(output.isFinite && abs(output) <= 1)
                if i >= sampleCount / 2 { square += Double(output * output) }
            }
            return sqrt(square / Double(sampleCount / 2))
        }
        precondition(rms(60) > rms(10_000) * 1.8, "Actual frequency-dependent shaping, not a master volume")
        var separateChannel = LocalThreeBandEQ.FilterState()
        precondition(bassEQ.sample(0, state: &separateChannel) == 0)
        print("Playback model tests passed: source, queue, interruptions, position, ReplayGain, local PCM EQ")
    }
}
