import SwiftUI
import PhotosUI
import UniformTypeIdentifiers
import UIKit

// MARK: - Строка категории в стиле Apple Music

struct LibraryCategoryLabel: View {
    let item: LibraryCategory
    var detail: String? = nil

    var body: some View {
        HStack(spacing: 16) {
            Image(systemName: item.icon)
                .font(.system(size: 22))
                .foregroundStyle(CategoryPalette.color(item.colorName))
                .frame(width: 30)
            Text(item.title)
                .font(.title3)
                .lineLimit(1)
                // Тонкий разделитель начинается от текста, а не от иконки.
                .alignmentGuide(.listRowSeparatorLeading) { d in d[.leading] }
            Spacer(minLength: 8)
            if let detail {
                Text(detail)
                    .foregroundStyle(.secondary)
            }
        }
        .padding(.vertical, 12)
        .contentShape(Rectangle())
    }
}

// MARK: - Медиатека

struct LibraryView: View {
    @EnvironmentObject var library: LibraryStore
    @ObservedObject private var favorites = FavoritesStore.shared
    @ObservedObject private var layout = LibraryLayout.shared
    @ObservedObject private var stats = ListeningStatsStore.shared
    @AppStorage("profileName") private var profileName = ""

    @State private var recent: [Album] = []
    @State private var editMode: EditMode = .inactive
    @State private var showNewCategory = false
    @State private var editingCategory: LibraryCategory?
    @State private var deletingCategory: LibraryCategory?
    @State private var showProfile = false
    @State private var showAllAlbums = false
    @State private var openAlbum: Album.ID?
    @Namespace private var zoomNS

    private let columns = [GridItem(.flexible(), spacing: 16), GridItem(.flexible(), spacing: 16)]
    private var editing: Bool { editMode.isEditing }

    var body: some View {
        NavigationStack {
            Group {
                if library.tracks.isEmpty {
                    if library.isScanning {
                        ProgressView("Сканирую музыку…")
                    } else {
                        ContentUnavailableView(
                            "Пока пусто",
                            systemImage: "folder.badge.plus",
                            description: Text("Положите музыку в «Файлы» → «На iPhone» → «Opal» → «Музыка». Подробнее в профиле (кружок вверху справа).")
                        )
                    }
                } else {
                    content
                }
            }
            .navigationTitle("Медиатека")
            .toolbarTitleDisplayMode(.inlineLarge)
            .toolbar { toolbarContent }
            .navigationDestination(isPresented: $showAllAlbums) { AlbumsView() }
            .navigationDestination(item: $openAlbum) { id in
                if let album = library.albums.first(where: { $0.id == id }) {
                    AlbumDetailView(album: album)
                        .zoomDestination(album.id, in: zoomNS)
                }
            }
        }
        .sheet(isPresented: $showNewCategory) {
            CategoryEditorView(existing: nil).presentationDetents([.medium, .large])
        }
        .sheet(item: $editingCategory) {
            CategoryEditorView(existing: $0).presentationDetents([.medium, .large])
        }
        .sheet(isPresented: $showProfile) {
            ProfileView().zoomDestination("profile", in: zoomNS)
        }
        .alert("Удалить категорию «\(deletingCategory?.title ?? "")»?",
               isPresented: Binding(get: { deletingCategory != nil },
                                    set: { if !$0 { deletingCategory = nil } })) {
            Button("Удалить", role: .destructive) {
                if let c = deletingCategory { layout.delete(c.id) }
                deletingCategory = nil
            }
            Button("Отмена", role: .cancel) { deletingCategory = nil }
        } message: {
            Text("Сами песни останутся в медиатеке.")
        }
        .task(id: library.albums.count) { await loadRecent() }
    }

    // MARK: Верхние кнопки

    @ToolbarContentBuilder
    private var toolbarContent: some ToolbarContent {
        // В режиме правки капсула из двух кнопок перетекает в одну «Готово».
        ToolbarItemGroup(placement: .topBarTrailing) {
            if editing {
                Button {
                    toggleEditing()
                } label: {
                    Image(systemName: "checkmark")
                }
                .buttonStyle(.glassProminent)
                .tint(.pink)
            } else {
                Button {
                    showNewCategory = true
                } label: {
                    Image(systemName: "text.badge.plus")
                }
                Button {
                    toggleEditing()
                } label: {
                    Image(systemName: "checklist")
                }
            }
        }
        ToolbarSpacer(.fixed, placement: .topBarTrailing)
        ToolbarItem(placement: .topBarTrailing) {
            Button {
                showProfile = true
            } label: {
                AvatarView(name: profileName, size: 36)
                    .zoomSource("profile", in: zoomNS)
            }
            .buttonStyle(.plain)
        }
        .sharedBackgroundVisibility(.hidden)
    }

    private func toggleEditing() {
        Haptics.tap()
        withAnimation(.snappy) {
            editMode = editing ? .inactive : .active
        }
    }

    // MARK: Содержимое

    private var shownItems: [LibraryCategory] {
        editing ? layout.items : layout.items.filter { !$0.hidden }
    }

    private var moveAction: ((IndexSet, Int) -> Void)? {
        guard editing else { return nil }
        return { from, to in layout.move(from: from, to: to) }
    }

    private var content: some View {
        List {
            ForEach(shownItems) { item in
                row(item)
                    .listRowInsets(EdgeInsets(top: 0, leading: 20, bottom: 0, trailing: 20))
            }
            .onMove(perform: moveAction)

            if !editing && !recent.isEmpty {
                recentSection
                    .listRowSeparator(.hidden)
                    .listRowInsets(EdgeInsets(top: 0, leading: 20, bottom: 0, trailing: 20))
            }

            if editing {
                Text("Отметьте, что показывать в медиатеке, и перетащите строки, чтобы поменять порядок.")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                    .listRowSeparator(.hidden)
                    .padding(.top, 8)
            }
        }
        .listStyle(.plain)
        // Края мягко растворяются под шапкой и таб-баром.
        .scrollEdgeEffectStyle(.soft, for: .all)
        // Запас снизу, чтобы последние обложки не уходили под мини-плеер и таб-бар.
        .contentMargins(.bottom, 32, for: .scrollContent)
        .environment(\.editMode, $editMode)
        .animation(.snappy, value: editing)
    }

    @ViewBuilder
    private func row(_ item: LibraryCategory) -> some View {
        if editing {
            HStack(spacing: 14) {
                Button {
                    withAnimation(.snappy) { layout.toggleHidden(item.id) }
                } label: {
                    Image(systemName: item.hidden ? "circle" : "checkmark.circle.fill")
                        .font(.title2)
                        .foregroundStyle(item.hidden ? Color.secondary : Color.pink)
                        .contentTransition(.symbolEffect(.replace))
                }
                .buttonStyle(.plain)
                LibraryCategoryLabel(item: item)
                    .opacity(item.hidden ? 0.5 : 1)
            }
        } else {
            NavigationLink {
                destination(for: item)
            } label: {
                LibraryCategoryLabel(item: item, detail: count(for: item))
            }
            .contextMenu {
                if item.isCustom {
                    Button {
                        editingCategory = item
                    } label: {
                        Label("Изменить", systemImage: "pencil")
                    }
                    Button(role: .destructive) {
                        deletingCategory = item
                    } label: {
                        Label("Удалить категорию", systemImage: "trash")
                    }
                } else {
                    Button {
                        withAnimation(.snappy) { layout.toggleHidden(item.id) }
                    } label: {
                        Label("Скрыть из медиатеки", systemImage: "eye.slash")
                    }
                }
            }
        }
    }

    @ViewBuilder
    private func destination(for item: LibraryCategory) -> some View {
        switch item.id {
        case "favorites": FavoritesView()
        case "artists": ArtistsView()
        case "albums": AlbumsView()
        case "songs": SongsView(title: "Песни", tracks: library.tracks, indexed: true)
        case "playlists": PlaylistsView()
        case "history": ListeningHistoryView()
        default: CustomCategoryView(categoryID: item.id)
        }
    }

    private func count(for item: LibraryCategory) -> String {
        switch item.id {
        case "favorites": return "\(favorites.ids.intersection(library.trackIDs).count)"
        case "artists": return "\(library.artists.count)"
        case "albums": return "\(library.albums.count)"
        case "songs": return "\(library.tracks.count)"
        case "playlists": return "\(layout.custom.count)"
        case "history": return "\(PlaylistRule.recent.tracks(in: library, stats: stats, favorites: favorites).count)"
        default:
            if let rule = item.smartRule { return "\(rule.tracks(in: library, stats: stats, favorites: favorites).count)" }
            return "\(item.trackIDs.filter { library.trackIDs.contains($0) }.count)"
        }
    }

    // MARK: Недавно добавленные

    private var recentSection: some View {
        VStack(alignment: .leading, spacing: 14) {
            Button {
                showAllAlbums = true
            } label: {
                HStack(spacing: 6) {
                    Text("Недавно добавленные")
                        .font(.title2.weight(.bold))
                        .foregroundStyle(Color.primary)
                    Image(systemName: "chevron.right")
                        .font(.headline.weight(.bold))
                        .foregroundStyle(.secondary)
                }
            }
            .buttonStyle(.plain)

            // Стеклянные кнопки play рисуются одним проходом.
            GlassEffectContainer {
                LazyVGrid(columns: columns, alignment: .leading, spacing: 24) {
                    ForEach(recent) { album in
                        RecentAlbumCard(album: album, zoomNS: zoomNS) {
                            openAlbum = album.id
                        }
                    }
                }
            }
        }
        .padding(.top, 28)
        .padding(.bottom, 20)
    }

    private func loadRecent() async {
        let items: [(Album, URL)] = library.albums.compactMap { album in
            guard let t = album.tracks.first, let url = library.url(for: t) else { return nil }
            return (album, url)
        }
        let sorted: [Album] = await Task.detached(priority: .utility) {
            items
                .map { (album, url) -> (Album, Date) in
                    let d = (try? url.resourceValues(forKeys: [.creationDateKey]).creationDate) ?? Date.distantPast
                    return (album, d)
                }
                .sorted { $0.1 > $1.1 }
                .prefix(12)
                .map { $0.0 }
        }.value
        recent = sorted
    }
}

// MARK: - Карточка «Недавно добавленные»

struct CardPressStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .scaleEffect(configuration.isPressed ? 0.96 : 1)
            .animation(.spring(response: 0.25, dampingFraction: 0.7), value: configuration.isPressed)
    }
}

struct RecentAlbumCard: View {
    @Environment(\.playerControl) private var player
    @EnvironmentObject var library: LibraryStore
    @ObservedObject private var status = PlaybackStatus.shared
    let album: Album
    var zoomNS: Namespace.ID? = nil
    let open: () -> Void

    private var isCurrent: Bool {
        guard let id = status.currentID else { return false }
        return album.tracks.contains { $0.id == id }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            // Внутри строки списка обычные кнопки «перехватывают» нажатия друг у друга,
            // поэтому обложка и подпись открываются касанием, а play — отдельная кнопка без рамки.
            ZStack(alignment: .bottomTrailing) {
                ArtworkView(track: album.tracks.first, corner: 14, maxPixels: 500)
                    .zoomSource(album.id, in: zoomNS)
                    .overlay {
                        RoundedRectangle(cornerRadius: 14, style: .continuous)
                            .strokeBorder(Color.primary.opacity(0.08), lineWidth: 0.5)
                    }
                    .shadow(color: .black.opacity(0.22), radius: 12, y: 6)
                    .contentShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
                    .onTapGesture(perform: open)

                Button {
                    Haptics.tap()
                    if isCurrent {
                        player?.togglePlayPause()
                    } else {
                        if player?.shuffleOn == true { player?.toggleShuffle() }
                        player?.play(album.tracks, startAt: 0)
                    }
                } label: {
                    Image(systemName: isCurrent && status.isPlaying ? "pause.fill" : "play.fill")
                        .font(.system(size: 14, weight: .bold))
                        .foregroundStyle(.white)
                        .contentTransition(.symbolEffect(.replace))
                        .frame(width: 36, height: 36)
                        .glassEffect(.regular.tint(.black.opacity(0.25)), in: .circle)
                        .contentShape(Circle())
                }
                .buttonStyle(.borderless)
                .padding(10)
            }

            VStack(alignment: .leading, spacing: 2) {
                Text(album.title)
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(isCurrent ? Color.pink : Color.primary)
                    .lineLimit(1)
                Text(album.artist)
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .contentShape(Rectangle())
            .onTapGesture(perform: open)
        }
        .contextMenu {
            AlbumMenuItems(tracks: album.tracks)
        } preview: {
            AlbumPreview(album: album)
                .environmentObject(library)
        }
    }
}

// MARK: - Своя категория

struct CustomCategoryView: View {
    @EnvironmentObject var library: LibraryStore
    @ObservedObject private var stats = ListeningStatsStore.shared
    @Environment(\.playerControl) private var player
    @ObservedObject private var layout = LibraryLayout.shared
    let categoryID: String
    @State private var showEditor = false
    @ObservedObject private var favorites = FavoritesStore.shared

    private var category: LibraryCategory? { layout.category(categoryID) }

    private var tracks: [Track] {
        guard let c = category else { return [] }
        if let rule = c.smartRule { return rule.tracks(in: library, stats: stats, favorites: favorites) }
        return c.trackIDs.compactMap { library.byID[$0] }
    }

    var body: some View {
        let list = tracks
        Group {
            if list.isEmpty {
                ContentUnavailableView(
                    category?.title ?? "Категория",
                    systemImage: category?.icon ?? "music.note",
                    description: Text(category?.smartRule == nil ? "Добавляйте песни через «⋯» → «Добавить в категорию» или долгим нажатием на альбом." : "Подборка заполнится автоматически, когда появятся подходящие песни.")
                )
            } else {
                List {
                    PlayShuffleButtons(tracks: list)
                    ForEach(Array(list.enumerated()), id: \.element.id) { index, track in
                        TrackRow(track: track)
                            .contentShape(Rectangle())
                            .onTapGesture {
                                Haptics.tap()
                                player?.play(list, startAt: index)
                            }
                    }
                    .onDelete(perform: category?.smartRule == nil ? { offsets in
                        layout.remove(offsets.map { list[$0].id }, from: categoryID)
                    } : nil)
                    .onMove(perform: category?.smartRule == nil ? { from, to in
                        layout.moveTracks(categoryID, visibleIDs: list.map(\.id), from: from, to: to)
                    } : nil)
                }
                .listStyle(.plain)
                .scrollEdgeEffectStyle(.soft, for: .all)
                .contentMargins(.bottom, 24, for: .scrollContent)
            }
        }
        .navigationTitle(category?.title ?? "")
        .navigationBarTitleDisplayMode(.large)
        .toolbar {
            ToolbarItemGroup(placement: .topBarTrailing) {
                if category?.smartRule == nil { EditButton() }
                Button {
                    showEditor = true
                } label: {
                    Image(systemName: "pencil")
                }
            }
        }
        .sheet(isPresented: $showEditor) {
            if let c = category { CategoryEditorView(existing: c) }
        }
    }
}

// MARK: - Создание и изменение категории

struct CategoryEditorView: View {
    @Environment(\.dismiss) private var dismiss
    let existing: LibraryCategory?
    @State private var title: String
    @State private var icon: String
    @State private var colorName: String
    @State private var rule: PlaylistRule?

    init(existing: LibraryCategory?) {
        self.existing = existing
        _title = State(initialValue: existing?.title ?? "")
        _icon = State(initialValue: existing?.icon ?? "heart.fill")
        _colorName = State(initialValue: existing?.colorName ?? "pink")
        _rule = State(initialValue: existing?.smartRule)
    }

    private var color: Color { CategoryPalette.color(colorName) }
    private var trimmed: String { title.trimmingCharacters(in: .whitespacesAndNewlines) }

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    VStack(spacing: 14) {
                        Image(systemName: icon)
                            .font(.system(size: 38, weight: .semibold))
                            .foregroundStyle(.white)
                            .frame(width: 92, height: 92)
                            .background(
                                LinearGradient(colors: [color, color.opacity(0.65)],
                                               startPoint: .topLeading, endPoint: .bottomTrailing),
                                in: RoundedRectangle(cornerRadius: 24, style: .continuous)
                            )
                            .shadow(color: color.opacity(0.4), radius: 14, y: 6)
                            .contentTransition(.symbolEffect(.replace))
                        TextField("Например, «Любимые»", text: $title)
                            .font(.title3.weight(.semibold))
                            .multilineTextAlignment(.center)
                            .padding(.vertical, 10)
                            .background(Color(.tertiarySystemFill), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                    }
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 8)
                }

                if existing == nil {
                    Section("Тип плейлиста") {
                        Picker("Подборка", selection: $rule) {
                            Text("Ручная").tag(Optional<PlaylistRule>.none)
                            ForEach(PlaylistRule.allCases) { value in Text(value.title).tag(Optional(value)) }
                        }
                    }
                }

                Section("Цвет") {
                    LazyVGrid(columns: Array(repeating: GridItem(.flexible()), count: 5), spacing: 14) {
                        ForEach(CategoryPalette.colorNames, id: \.self) { name in
                            Circle()
                                .fill(CategoryPalette.color(name))
                                .frame(width: 34, height: 34)
                                .overlay {
                                    if name == colorName {
                                        Circle().strokeBorder(Color.primary.opacity(0.6), lineWidth: 3)
                                            .frame(width: 44, height: 44)
                                    }
                                }
                                .frame(width: 44, height: 44)
                                .contentShape(Circle())
                                .onTapGesture {
                                    withAnimation(.snappy) { colorName = name }
                                }
                        }
                    }
                    .padding(.vertical, 6)
                }

                Section("Значок") {
                    LazyVGrid(columns: Array(repeating: GridItem(.flexible()), count: 6), spacing: 12) {
                        ForEach(CategoryPalette.icons, id: \.self) { name in
                            Image(systemName: name)
                                .font(.system(size: 20))
                                .foregroundStyle(name == icon ? color : Color.primary)
                                .frame(width: 44, height: 44)
                                .background(Circle().fill(name == icon ? color.opacity(0.18) : Color(.tertiarySystemFill)))
                                .contentShape(Circle())
                                .onTapGesture {
                                    withAnimation(.snappy) { icon = name }
                                }
                        }
                    }
                    .padding(.vertical, 6)
                }
            }
            .navigationTitle(existing == nil ? "Новая категория" : "Категория")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Отмена") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Готово") {
                        if let existing {
                            LibraryLayout.shared.update(existing.id, title: trimmed, icon: icon, colorName: colorName)
                        } else {
                            LibraryLayout.shared.create(title: trimmed, icon: icon, colorName: colorName, rule: rule)
                        }
                        dismiss()
                    }
                    .disabled(trimmed.isEmpty)
                }
            }
        }
    }
}

// MARK: - Аватар и профиль

/// Фото профиля: хранится в папке приложения (квадрат 600×600).
@MainActor
final class AvatarStore: ObservableObject {
    static let shared = AvatarStore()
    @Published private(set) var image: UIImage?

    private var fileURL: URL {
        let dir = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir.appendingPathComponent("avatar.jpg")
    }

    private init() {
        image = UIImage(contentsOfFile: fileURL.path)
    }

    func set(_ data: Data) {
        guard let source = UIImage(data: data) else { return }
        let side: CGFloat = 600
        let scale = max(side / source.size.width, side / source.size.height)
        let w = source.size.width * scale
        let h = source.size.height * scale
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        let square = UIGraphicsImageRenderer(size: CGSize(width: side, height: side), format: format).image { _ in
            source.draw(in: CGRect(x: (side - w) / 2, y: (side - h) / 2, width: w, height: h))
        }
        if let jpg = square.jpegData(compressionQuality: 0.88) {
            try? jpg.write(to: fileURL, options: .atomic)
        }
        image = square
        Haptics.tap()
    }

    func remove() {
        try? FileManager.default.removeItem(at: fileURL)
        image = nil
    }
}

struct AvatarView: View {
    @ObservedObject private var avatar = AvatarStore.shared
    let name: String
    var size: CGFloat = 36

    private var initials: String {
        let words = name.split(whereSeparator: { $0 == " " })
        return String(words.prefix(2).compactMap { $0.first }).uppercased()
    }

    var body: some View {
        ZStack {
            if let img = avatar.image {
                Image(uiImage: img)
                    .resizable()
                    .scaledToFill()
            } else {
                Circle()
                    .fill(LinearGradient(colors: [Color(red: 0.62, green: 0.68, blue: 0.93),
                                                  Color(red: 0.42, green: 0.45, blue: 0.78)],
                                         startPoint: .top, endPoint: .bottom))
                if initials.isEmpty {
                    Image(systemName: "person.fill")
                        .font(.system(size: size * 0.45, weight: .semibold))
                        .foregroundStyle(.white)
                } else {
                    Text(initials)
                        .font(.system(size: size * 0.4, weight: .bold, design: .rounded))
                        .foregroundStyle(.white)
                }
            }
        }
        .frame(width: size, height: size)
        .clipShape(Circle())
        .overlay(Circle().strokeBorder(Color.white.opacity(0.35), lineWidth: 1))
    }
}

struct ProfileView: View {
    @EnvironmentObject var library: LibraryStore
    @ObservedObject private var favorites = FavoritesStore.shared
    @ObservedObject private var layout = LibraryLayout.shared
    @ObservedObject private var avatar = AvatarStore.shared
    @AppStorage("profileName") private var name = ""
    @Environment(\.playerControl) private var playbackSettingsPlayer
    @Environment(\.dismiss) private var dismiss
    @State private var pickerItem: PhotosPickerItem?
    @State private var loadingPhoto = false
    @State private var folderPicker = false
    @State private var reconnectingFolder: ExternalMusicFolder?
    @State private var folderMessage: String?
    @AppStorage(PlaybackSettings.crossfadeKey) private var crossfade: Double = 0
    @AppStorage(PlaybackSettings.replayGainKey) private var replayGain = false
    @AppStorage(PlaybackSettings.eqEnabledKey) private var eqEnabled = false
    @AppStorage(PlaybackSettings.eqLowKey) private var eqLow = 0.0
    @AppStorage(PlaybackSettings.eqMidKey) private var eqMid = 0.0
    @AppStorage(PlaybackSettings.eqHighKey) private var eqHigh = 0.0

    private var filesAppURL: URL? {
        let path = library.musicFolderURL.path
        guard let encoded = path.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) else { return nil }
        return URL(string: "shareddocuments://" + encoded)
    }

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    VStack(spacing: 10) {
                        PhotosPicker(selection: $pickerItem, matching: .images) {
                            AvatarView(name: name, size: 110)
                                .overlay {
                                    if loadingPhoto {
                                        Circle().fill(.black.opacity(0.35))
                                        ProgressView().tint(.white)
                                    }
                                }
                                .overlay(alignment: .bottomTrailing) {
                                    Image(systemName: "camera.fill")
                                        .font(.system(size: 15, weight: .semibold))
                                        .foregroundStyle(.white)
                                        .frame(width: 34, height: 34)
                                        .background(Circle().fill(Color.pink))
                                        .overlay(Circle().strokeBorder(Color(.systemBackground), lineWidth: 3))
                                }
                        }
                        .buttonStyle(.plain)

                        Text(name.isEmpty ? "Ваше имя" : name)
                            .font(.title2.weight(.bold))
                            .foregroundStyle(name.isEmpty ? .secondary : .primary)
                    }
                    .frame(maxWidth: .infinity)
                    .listRowBackground(Color.clear)
                }
                Section("Имя") {
                    TextField("Как вас зовут", text: $name)
                        .textInputAutocapitalization(.words)
                }
                Section("Фото") {
                    let hasPhoto = avatar.image != nil
                    PhotosPicker(selection: $pickerItem, matching: .images) {
                        Label(hasPhoto ? "Изменить фото" : "Выбрать фото",
                              systemImage: "photo.on.rectangle")
                    }
                    if avatar.image != nil {
                        Button(role: .destructive) {
                            withAnimation { avatar.remove() }
                        } label: {
                            Label("Удалить фото", systemImage: "trash")
                        }
                    }
                }
                Section {
                    if let url = filesAppURL {
                        Link(destination: url) {
                            Label("Открыть папку «Музыка»", systemImage: "folder")
                        }
                    }
                    Label("Родная папка Opal · всегда включена", systemImage: "checkmark.circle")
                        .foregroundStyle(.secondary)
                    ForEach(library.externalFolders) { folder in
                        HStack {
                            Label(folder.name, systemImage: library.externalFolderAvailable(folder) ? "folder" : "exclamationmark.triangle")
                            Spacer()
                            Button {
                                reconnectingFolder = folder
                                folderPicker = true
                            } label: {
                                Image(systemName: "arrow.clockwise.circle")
                            }
                            .buttonStyle(.borderless)
                            .accessibilityLabel("Подключить папку снова")
                            Button(role: .destructive) {
                                Task {
                                    do { try await library.removeExternalFolder(folder) }
                                    catch { folderMessage = error.localizedDescription }
                                }
                            } label: {
                                Image(systemName: "minus.circle")
                            }
                            .buttonStyle(.borderless)
                            .accessibilityLabel("Отключить папку \(folder.name)")
                        }
                    }
                    Button {
                        reconnectingFolder = nil
                        folderPicker = true
                    } label: {
                        Label("Добавить внешнюю папку", systemImage: "folder.badge.plus")
                    }
                    if let warning = library.scanWarning {
                        Text(warning).font(.footnote).foregroundStyle(.secondary)
                    }
                    Button {
                        Task { await library.rescan(userInitiated: true) }
                    } label: {
                        if library.isScanning {
                            HStack(spacing: 8) {
                                ProgressView()
                                Text("Сканирую…")
                            }
                        } else {
                            Label("Обновить медиатеку", systemImage: "arrow.clockwise")
                        }
                    }
                    .disabled(library.isScanning)
                } header: {
                    Text("Музыка")
                } footer: {
                    Text("Родная папка всегда входит в медиатеку. Можно добавить папки из «Файлов» и iCloud Drive. Внешние файлы читаются на месте и не изменяются; отключение папки не удаляет файлы. Перед редактированием MP3 оригинал сохраняется в папке «Резервные копии тегов».")
                }

                Section {
                    Toggle(isOn: Binding(get: { crossfade > 0 },
                                         set: { crossfade = $0 ? 6 : 0 })) {
                        Label("Плавный переход", systemImage: "wave.3.right")
                    }
                    if crossfade > 0 {
                        VStack(alignment: .leading, spacing: 6) {
                            HStack {
                                Text("Длительность")
                                Spacer()
                                Text("\(Int(crossfade)) с")
                                    .foregroundStyle(.secondary)
                                    .monospacedDigit()
                            }
                            Slider(value: $crossfade, in: 1...12, step: 1)
                        }
                    }
                    Toggle(isOn: $replayGain) {
                        Label("ReplayGain", systemImage: "waveform.path")
                    }
                    Text("Для локальных MP3 и FLAC с поддерживаемыми тегами. Приглушает громкие песни без усиления и изменения файлов; применяется со следующего трека.")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                    Toggle(isOn: $eqEnabled) {
                        Label("Эквалайзер", systemImage: "slider.horizontal.3")
                    }
                    if eqEnabled {
                        VStack(alignment: .leading, spacing: 12) {
                            eqSlider("Низкие", value: $eqLow)
                            eqSlider("Средние", value: $eqMid)
                            eqSlider("Высокие", value: $eqHigh)
                            Button("Сбросить эквалайзер") {
                                eqLow = 0
                                eqMid = 0
                                eqHigh = 0
                            }
                        }
                        Text("Три полосы, ±6 дБ, авто-запас громкости. Обрабатывает поддерживаемый локальный PCM при воспроизведении; не меняет файлы. Настройки для следующего загруженного трека, не для Apple Music и радио.")
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                    }
                } header: {
                    Text("Воспроизведение")
                } footer: {
                    Text(crossfade > 0
                         ? "Конец трека плавно затихает, а следующий так же плавно нарастает."
                         : "Следующий трек предварительно загружается и начинается после окончания текущего. Перекрытия нет; точная бесшовность зависит от формата и готовности декодера.")
                }

                Section("Медиатека") {
                    LabeledContent("Песни", value: "\(library.tracks.count)")
                    LabeledContent("Альбомы", value: "\(library.albums.count)")
                    LabeledContent("Исполнители", value: "\(library.artists.count)")
                    LabeledContent("В избранном", value: "\(favorites.ids.intersection(library.trackIDs).count)")
                    LabeledContent("Свои категории", value: "\(layout.custom.count)")
                }
            }
            .fileImporter(isPresented: $folderPicker, allowedContentTypes: [.folder]) { result in
                let replacing = reconnectingFolder
                reconnectingFolder = nil
                switch result {
                case .success(let url):
                    Task {
                        do { try await library.addExternalFolder(url, replacing: replacing) }
                        catch { folderMessage = error.localizedDescription }
                    }
                case .failure(let error):
                    folderMessage = error.localizedDescription
                }
            }
            .alert("Папка музыки", isPresented: Binding(get: { folderMessage != nil }, set: {
                if !$0 { folderMessage = nil }
            })) {
                Button("OK", role: .cancel) { folderMessage = nil }
            } message: {
                Text(folderMessage ?? "")
            }
            .navigationTitle("Профиль")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Готово") { dismiss() }
                }
            }
            .onChange(of: "\(crossfade)|\(replayGain)|\(eqEnabled)|\(eqLow)|\(eqMid)|\(eqHigh)") { _, _ in
                playbackSettingsPlayer?.invalidatePreparedAudioSettings()
            }
            .onChange(of: pickerItem) { _, item in
                guard let item else { return }
                loadingPhoto = true
                Task {
                    if let data = try? await item.loadTransferable(type: Data.self) {
                        withAnimation { avatar.set(data) }
                    }
                    loadingPhoto = false
                    pickerItem = nil
                }
            }
        }
    }

    private func eqSlider(_ title: String, value: Binding<Double>) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack {
                Text(title)
                Spacer()
                Text(String(format: "%+.0f дБ", value.wrappedValue))
                    .foregroundStyle(.secondary)
                    .monospacedDigit()
            }
            Slider(value: value, in: -6...6, step: 1)
                .accessibilityLabel(title)
                .accessibilityValue(String(format: "%+.0f дБ", value.wrappedValue))
        }
    }

}
