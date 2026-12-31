import Combine
import MediaPlayer
import SwiftUI

struct AppleMusicSong {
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

struct AppleMusicCollection: Identifiable {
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

    func refresh() {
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

        // These are library queries. Keep cloud and protected items in the results.
        guard let songItems = MPMediaQuery.songs().items,
              let albumItems = MPMediaQuery.albums().collections,
              let artistItems = MPMediaQuery.artists().collections,
              let playlistItems = MPMediaQuery.playlists().collections else {
            status = .failed
            return
        }

        songs = songItems.map(AppleMusicSong.init)
        albums = albumItems.map { collection in
            let item = collection.representativeItem
            return AppleMusicCollection(
                id: item?.albumPersistentID ?? collection.persistentID,
                title: item?.albumTitle ?? "Неизвестный альбом",
                subtitle: item?.albumArtist ?? item?.artist ?? "",
                artwork: item?.artwork,
                songs: collection.items.map(AppleMusicSong.init)
            )
        }
        artists = artistItems.map { collection in
            let item = collection.representativeItem
            return AppleMusicCollection(
                id: item?.artistPersistentID ?? collection.persistentID,
                title: item?.artist ?? "Неизвестный исполнитель",
                subtitle: "",
                artwork: item?.artwork,
                songs: collection.items.map(AppleMusicSong.init)
            )
        }
        playlists = playlistItems.compactMap { collection in
            guard let playlist = collection as? MPMediaPlaylist else { return nil }
            return AppleMusicCollection(
                id: playlist.persistentID,
                title: playlist.name ?? "Плейлист",
                subtitle: "",
                artwork: playlist.representativeItem?.artwork,
                songs: playlist.items.map(AppleMusicSong.init)
            )
        }
        status = .ready
    }

    private func clear(_ next: Status) {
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
