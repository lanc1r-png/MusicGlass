import Combine
import MediaPlayer
import SwiftUI

struct AppleMusicSong: @unchecked Sendable {
    let item: MPMediaItem
    let title: String
    let artist: String
    let album: String

    init(_ item: MPMediaItem) {
        self.item = item
        title = item.title ?? "Без названия"
        artist = item.artist ?? "Неизвестный исполнитель"
        album = item.albumTitle ?? ""
    }

    var playerTrack: Track {
        Track(id: "apple-music:\(item.persistentID)", folderID: "", relativePath: "",
              title: title, artist: artist, album: album, duration: item.playbackDuration)
    }
}

struct AppleMusicCollection: Identifiable, @unchecked Sendable {
    let id: MPMediaEntityPersistentID
    let title: String
    let subtitle: String
    let artwork: MPMediaItemArtwork?
    let songs: [AppleMusicSong]
}

@MainActor
final class AppleMusicLibrary: ObservableObject {
    enum Status {
        case checking, needsPermission, requesting, denied, restricted, ready, failed
    }

    @Published private(set) var status: Status = .checking
    @Published private(set) var songs: [AppleMusicSong] = []
    @Published private(set) var albums: [AppleMusicCollection] = []
    @Published private(set) var artists: [AppleMusicCollection] = []
    @Published private(set) var playlists: [AppleMusicCollection] = []

    @Published private(set) var revision = 0
    private var gate = LibraryPerformance.RefreshGate()
    private var querying = false
    private var pendingRefresh = false
    private var generation = 0
    private var observedLibrary: MPMediaLibrary?
    private var libraryChanges: AnyCancellable?

    deinit {
        observedLibrary?.endGeneratingLibraryChangeNotifications()
    }

    func requestAccess() {
        guard MPMediaLibrary.authorizationStatus() == .notDetermined else {
            refresh()
            return
        }
        guard status != .requesting else { return }
        status = .requesting
        MPMediaLibrary.requestAuthorization { [weak self] _ in
            Task { @MainActor in
                self?.status = .checking
                self?.refresh()
            }
        }
    }

    func refresh(force: Bool = true) {
        switch MPMediaLibrary.authorizationStatus() {
        case .notDetermined:
            if status != .requesting { clear(.needsPermission) }
            return
        case .denied:
            clear(.denied)
            return
        case .restricted:
            clear(.restricted)
            return
        case .authorized:
            break
        @unknown default:
            clear(.failed)
            return
        }

        if observedLibrary == nil {
            let library = MPMediaLibrary.default()
            observedLibrary = library
            libraryChanges = NotificationCenter.default.publisher(for: .MPMediaLibraryDidChange, object: library)
                .debounce(for: .milliseconds(300), scheduler: DispatchQueue.main)
                .sink { [weak self] _ in
                    MainActor.assumeIsolated { self?.refresh() }
                }
            library.beginGeneratingLibraryChangeNotifications()
        }

        guard force || status != .ready || gate.delay(now: ProcessInfo.processInfo.systemUptime) == 0 else { return }
        guard !querying else { if force { pendingRefresh = true }; return }
        querying = true
        gate.mark(now: ProcessInfo.processInfo.systemUptime)
        let token = generation
        Task {
            let result = await Task.detached(priority: .utility) { Self.queryLibrary() }.value
            self.querying = false
            if token == self.generation, MPMediaLibrary.authorizationStatus() == .authorized {
                if let result {
                    self.songs = result.songs
                    self.albums = result.albums
                    self.artists = result.artists
                    self.playlists = result.playlists
                    self.revision &+= 1
                    self.status = .ready
                } else if self.status != .ready {
                    self.status = .failed
                }
            }
            if self.pendingRefresh {
                self.pendingRefresh = false
                self.refresh()
            }
        }
    }

    private struct Snapshot: Sendable {
        let songs: [AppleMusicSong]
        let albums: [AppleMusicCollection]
        let artists: [AppleMusicCollection]
        let playlists: [AppleMusicCollection]
    }

    // One background query at a time. Return read-only media item references used by the system player.
    nonisolated private static func queryLibrary() -> Snapshot? {
        guard let songItems = MPMediaQuery.songs().items,
              let albumItems = MPMediaQuery.albums().collections,
              let artistItems = MPMediaQuery.artists().collections,
              let playlistItems = MPMediaQuery.playlists().collections else { return nil }

        let songs = songItems.map(AppleMusicSong.init)
        let albums = albumItems.map { collection in
            let item = collection.representativeItem
            return AppleMusicCollection(
                id: item?.albumPersistentID ?? collection.persistentID,
                title: item?.albumTitle ?? "Неизвестный альбом",
                subtitle: item?.albumArtist ?? item?.artist ?? "",
                artwork: item?.artwork,
                songs: collection.items.map(AppleMusicSong.init)
            )
        }
        let artists = artistItems.map { collection in
            let item = collection.representativeItem
            return AppleMusicCollection(
                id: item?.artistPersistentID ?? collection.persistentID,
                title: item?.artist ?? "Неизвестный исполнитель",
                subtitle: "",
                artwork: item?.artwork,
                songs: collection.items.map(AppleMusicSong.init)
            )
        }
        let playlists: [AppleMusicCollection] = playlistItems.compactMap { collection in
            guard let playlist = collection as? MPMediaPlaylist else { return nil }
            return AppleMusicCollection(
                id: playlist.persistentID,
                title: playlist.name ?? "Плейлист",
                subtitle: "",
                artwork: playlist.representativeItem?.artwork,
                songs: playlist.items.map(AppleMusicSong.init)
            )
        }
        return Snapshot(songs: songs, albums: albums, artists: artists, playlists: playlists)
    }

    private func clear(_ next: Status) {
        generation &+= 1
        pendingRefresh = false
        revision &+= 1
        libraryChanges = nil
        observedLibrary?.endGeneratingLibraryChangeNotifications()
        observedLibrary = nil
        songs = []
        albums = []
        artists = []
        playlists = []
        status = next
    }
}
