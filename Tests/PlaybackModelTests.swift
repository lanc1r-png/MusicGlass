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
        print("Playback model tests passed")
    }
}
