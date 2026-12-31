import MediaPlayer
import SwiftUI

struct AppleMusicView: View {
    private enum Category: String, CaseIterable, Sendable {
        case songs = "Песни"
        case albums = "Альбомы"
        case artists = "Исполнители"
        case playlists = "Плейлисты"
    }

    @Environment(\.openURL) private var openURL
    @Environment(\.scenePhase) private var scenePhase
    @StateObject private var library = AppleMusicLibrary()
    @State private var category: Category = .songs
    @State private var query = ""
    @State private var filteredSongs: [AppleMusicSong] = []
    @State private var filteredCollections: [AppleMusicCollection] = []
    @State private var completed: SearchKey?
    private struct SearchKey: Hashable {
        let query: String
        let category: Category
        let revision: Int
    }
    private var searchKey: SearchKey { .init(query: query, category: category, revision: library.revision) }

    var body: some View {
        NavigationStack {
            Group {
                switch library.status {
                case .checking, .requesting:
                    ProgressView()
                case .needsPermission:
                    accessMessage("Доступ к Apple Music", icon: "music.note",
                                  detail: "Разрешите Opal читать вашу медиатеку.") {
                        Button("Разрешить доступ") { library.requestAccess() }
                    }
                case .denied:
                    accessMessage("Доступ выключен", icon: "lock",
                                  detail: "Разрешите доступ к медиатеке Opal в Настройках.") {
                        Button("Открыть настройки") {
                            if let url = URL(string: UIApplication.openSettingsURLString) { openURL(url) }
                        }
                    }
                case .restricted:
                    ContentUnavailableView(
                        "Доступ ограничен", systemImage: "lock",
                        description: Text("Проверьте ограничения доступа к медиатеке на этом iPhone.")
                    )
                case .failed:
                    accessMessage("Не удалось открыть медиатеку", icon: "exclamationmark.triangle",
                                  detail: "Попробуйте обновить список.") {
                        Button("Повторить") { library.refresh() }
                    }
                case .ready:
                    libraryList
                        .searchable(text: $query, prompt: "Поиск в медиатеке Apple Music")
                }
            }
            .navigationTitle("Apple Music")
            .playbackErrorAlert()
        }
        .task { library.refresh(force: false) }
        .task(id: searchKey) {
            let key = searchKey
            let terms = AppleMusicSearch.terms(key.query)
            guard !terms.isEmpty else { completed = key; return }
            try? await Task.sleep(nanoseconds: 200_000_000)
            guard !Task.isCancelled else { return }
            let songs = key.category == .songs ? library.songs : []
            let collections = selectedCollections
            let match = await Task.detached(priority: .userInitiated) {
                (songs.filter { AppleMusicSearch.matches(terms, in: [$0.title, $0.artist, $0.album]) },
                 collections.filter { AppleMusicSearch.matches(terms, in: [$0.title, $0.subtitle]) })
            }.value
            guard !Task.isCancelled, key == searchKey else { return }
            filteredSongs = match.0
            filteredCollections = match.1
            completed = key
        }
        .onChange(of: scenePhase) { _, phase in
            if phase == .active { library.refresh(force: false) }
        }
    }

    private func accessMessage<Actions: View>(_ title: String, icon: String, detail: String,
                                               @ViewBuilder actions: () -> Actions) -> some View {
        ContentUnavailableView {
            Label(title, systemImage: icon)
        } description: {
            Text(detail)
        } actions: {
            actions().buttonStyle(.borderedProminent)
        }
    }

    private var libraryList: some View {
        let terms = AppleMusicSearch.terms(query)
        let ready = terms.isEmpty || completed == searchKey
        let songs = category == .songs ? (terms.isEmpty ? library.songs : (ready ? filteredSongs : [])) : []
        let collections = terms.isEmpty ? selectedCollections : (ready ? filteredCollections : [])

        return List {
            Picker("Раздел медиатеки", selection: $category) {
                ForEach(Category.allCases, id: \.self) { category in
                    Text(category.rawValue).tag(category)
                }
            }
            .pickerStyle(.segmented)
            .listRowBackground(Color.clear)
            .listRowSeparator(.hidden)

            if !ready {
                ProgressView("Поиск…")
                    .listRowSeparator(.hidden)
            } else if category == .songs, !songs.isEmpty {
                AppleMusicSongRows(songs: songs)
            } else if !collections.isEmpty {
                ForEach(collections) { collection in
                    NavigationLink {
                        List {
                            if collection.songs.isEmpty {
                                ContentUnavailableView("Нет песен", systemImage: "music.note")
                            } else {
                                AppleMusicSongRows(songs: collection.songs)
                            }
                        }
                        .listStyle(.plain)
                        .navigationTitle(collection.title)
                    } label: {
                        AppleMusicRow(title: collection.title, subtitle: collection.subtitle,
                                      artwork: collection.artwork)
                    }
                }
            } else if !terms.isEmpty {
                ContentUnavailableView.search(text: query)
                    .listRowSeparator(.hidden)
            } else {
                ContentUnavailableView(
                    "Здесь пока пусто", systemImage: "music.note",
                    description: Text("Добавьте музыку в свою медиатеку. Для облачных треков включите синхронизацию медиатеки.")
                )
                .listRowSeparator(.hidden)
            }
        }
        .listStyle(.plain)
        .refreshable { library.refresh() }
    }

    private var selectedCollections: [AppleMusicCollection] {
        switch category {
        case .songs: []
        case .albums: library.albums
        case .artists: library.artists
        case .playlists: library.playlists
        }
    }
}

private struct AppleMusicSongRows: View {
    @Environment(\.playerControl) private var player
    let songs: [AppleMusicSong]

    var body: some View {
        ForEach(songs.indices, id: \.self) { index in
            let song = songs[index]
            Button {
                Haptics.tap()
                player?.playAppleMusic(songs.map(\.item), startAt: index)
            } label: {
                AppleMusicRow(title: song.title, subtitle: song.artist, artwork: song.item.artwork)
                    .foregroundStyle(.primary)
            }
            .buttonStyle(.plain)
        }
    }
}

private final class AppleMusicArtworkCache: @unchecked Sendable {
    static let shared = AppleMusicArtworkCache()
    private let cache: NSCache<MPMediaItemArtwork, UIImage> = {
        let c = NSCache<MPMediaItemArtwork, UIImage>()
        c.countLimit = 200
        c.totalCostLimit = 16 * 1024 * 1024
        return c
    }()
    func image(_ art: MPMediaItemArtwork) -> UIImage? {
        if let hit = cache.object(forKey: art) { return hit }
        guard let value = art.image(at: CGSize(width: 132, height: 132)) else { return nil }
        let cost = Int(value.size.width * value.scale * value.size.height * value.scale * 4)
        cache.setObject(value, forKey: art, cost: cost)
        return value
    }
}

private struct AppleMusicRow: View {
    let title: String
    let subtitle: String
    let artwork: MPMediaItemArtwork?
    @State private var thumbnail: UIImage?

    var body: some View {
        HStack(spacing: 12) {
            ArtworkImage(image: thumbnail, corner: 6)
                .frame(width: 44, height: 44)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 2) {
                Text(title).lineLimit(1)
                if !subtitle.isEmpty {
                    Text(subtitle)
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
            }
            Spacer(minLength: 0)
        }
        .contentShape(Rectangle())
        .task(id: artwork.map { ObjectIdentifier($0) }) {
            thumbnail = nil
            guard let artwork else { return }
            let image = await Task.detached(priority: .utility) { AppleMusicArtworkCache.shared.image(artwork) }.value
            guard !Task.isCancelled else { return }
            thumbnail = image
        }
    }
}
