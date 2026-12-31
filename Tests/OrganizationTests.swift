import Foundation

@main
struct OrganizationTests {
    static func main() {
        let a = MusicOrganization.albumKey(title: "Album", albumArtist: "Various Artists", artist: "A", folderID: "local", relativePath: "Музыка/Album/CD 1/01.mp3")
        let b = MusicOrganization.albumKey(title: "ALBUM", albumArtist: nil, artist: "B", folderID: "local", relativePath: "Музыка/Album/Disc 2/02.mp3")
        precondition(a == b, "Compilation discs should group together")
        let c = MusicOrganization.albumKey(title: "Album", albumArtist: nil, artist: "B", folderID: "local", relativePath: "Музыка/Other/01.mp3")
        precondition(a != c, "Separate releases should not merge")
        let d = MusicOrganization.albumKey(title: "Album", albumArtist: nil, artist: "A", folderID: "local", relativePath: "Музыка/01.mp3")
        let e = MusicOrganization.albumKey(title: "Album", albumArtist: nil, artist: "B", folderID: "local", relativePath: "Музыка/02.mp3")
        precondition(d != e)
        precondition(MusicOrganization.trackOrder(disc: nil, track: 5, relativePath: "Album/CD 2/z.mp3").0 == 2)
        precondition(MusicOrganization.positiveNumber("03/12") == 3)
        precondition(MusicOrganization.positiveNumber("0") == nil)
        precondition(MusicOrganization.lyricMatches(title: "Test", artist: "Artist", duration: 100, candidateTitle: "TEST", candidateArtist: "artist", candidateDuration: 103))
        precondition(!MusicOrganization.lyricMatches(title: "Test", artist: "Artist", duration: 100, candidateTitle: "TEST live", candidateArtist: "artist", candidateDuration: 103))
        precondition(!MusicOrganization.lyricMatches(title: "Test", artist: "Artist", duration: 100, candidateTitle: "TEST", candidateArtist: "artist", candidateDuration: 140))
        let lines = LocalLRC.parse("\u{FEFF}[offset:-500]\n[00:03.00][00:01.00]Original test line\n[00:99.00]invalid\n[ar:Test Artist]")
        precondition(lines == [TimedLyric(time: 0.5, text: "Original test line"), TimedLyric(time: 2.5, text: "Original test line")])
        let paths = SafeM3U.parse("#EXTM3U\n#OPAL-SOURCE:local\nMusic/a.mp3\nhttps://example.invalid/x.mp3\n../bad.mp3\nMusic/b.mp3\n")
        precondition(paths == [.init(sourceID: "local", path: "Music/a.mp3"), .init(sourceID: nil, path: "Music/b.mp3")])
        precondition(SafeM3U.parse(SafeM3U.encode(paths)) == paths)
        var session = ListeningSession()
        precondition(session.sample(trackID: "1", uptime: 0, duration: 100) == nil)
        var count = 0
        for n in 1...30 {
            if session.sample(trackID: "1", uptime: Double(n), duration: 100)?.newPlay == true { count += 1 }
        }
        precondition(count == 1)
        precondition(session.sample(trackID: "1", uptime: 60, duration: 100) == nil)
        session.pause()
        precondition(session.sample(trackID: "1", uptime: 70, duration: 100) == nil)
        precondition(session.sample(trackID: "2", uptime: 71, duration: 100) == nil)
        print("Album grouping, lyrics, safe M3U and real playback sampling passed")
    }
}
