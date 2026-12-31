import SwiftUI
import UniformTypeIdentifiers

enum PlaylistRule: String, Codable, CaseIterable, Identifiable {
    case favorites, recent, frequent, unheard
    var id: String { rawValue }
    var title: String {
        switch self {
        case .favorites: return "Избранное"
        case .recent: return "Недавно слушали"
        case .frequent: return "Часто слушаете"
        case .unheard: return "Ещё не слушали"
        }
    }

    @MainActor
    func tracks(in library: LibraryStore, stats: ListeningStatsStore, favorites: FavoritesStore) -> [Track] {
        switch self {
        case .favorites: return library.tracks.filter { favorites.ids.contains($0.id) }
        case .recent:
            return stats.entries.sorted { ($0.value.lastPlayed ?? .distantPast) > ($1.value.lastPlayed ?? .distantPast) }
                .compactMap { $0.value.plays > 0 ? library.byID[$0.key] : nil }
        case .frequent:
            return stats.entries.sorted {
                if $0.value.plays != $1.value.plays { return $0.value.plays > $1.value.plays }
                return ($0.value.lastPlayed ?? .distantPast) > ($1.value.lastPlayed ?? .distantPast)
            }.compactMap { $0.value.plays > 0 ? library.byID[$0.key] : nil }
        case .unheard: return library.tracks.filter { (stats.entries[$0.id]?.plays ?? 0) == 0 }
        }
    }
}

@MainActor
final class ListeningStatsStore: ObservableObject {
    static let shared = ListeningStatsStore()
    static let trackingKey = "listeningHistoryEnabled"
    @Published private(set) var entries: [String: ListeningEntry] = [:]
    struct Event: Codable, Identifiable {
        let id: UUID
        let trackID: String
        let date: Date
    }
    private struct Snapshot: Codable {
        let entries: [String: ListeningEntry]
        let events: [Event]
    }
    @Published private(set) var events: [Event] = []
    @Published private(set) var warning: String?
    private var pending: [String: ListeningEntry] = [:]
    private var lastFlush = Date.distantPast
    private var writable = true

    private var url: URL {
        let dir = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir.appendingPathComponent("local-listening-history.json")
    }

    static var enabled: Bool {
        UserDefaults.standard.object(forKey: trackingKey) == nil || UserDefaults.standard.bool(forKey: trackingKey)
    }

    private init() {
        if FileManager.default.fileExists(atPath: url.path) {
            do {
                let snapshot = try JSONDecoder().decode(Snapshot.self, from: Data(contentsOf: url))
                entries = snapshot.entries
                events = Array(snapshot.events.prefix(2000))
            } catch {
                writable = false
                warning = "Не удалось прочитать историю. Исходный файл сохранён."
            }
        }
    }

    func record(id: String, seconds: Double, newPlay: Bool) {
        guard Self.enabled, writable, seconds.isFinite, seconds > 0, seconds <= 3 else { return }
        var entry = pending[id] ?? entries[id] ?? ListeningEntry()
        entry.seconds += seconds
        if newPlay {
            entry.plays += 1
            let date = Date()
            entry.lastPlayed = date
            events.insert(Event(id: UUID(), trackID: id, date: date), at: 0)
            if events.count > 2000 { events.removeLast(events.count - 2000) }
        }
        pending[id] = entry
        if newPlay || Date().timeIntervalSince(lastFlush) >= 15 { flush() }
    }

    func flush() {
        guard writable, !pending.isEmpty else { return }
        for (id, value) in pending { entries[id] = value }
        pending.removeAll(keepingCapacity: true)
        lastFlush = Date()
        save()
    }

    func clear() {
        guard writable else { return }
        pending.removeAll()
        entries.removeAll()
        events.removeAll()
        save()
    }

    private func save() {
        do {
            try JSONEncoder().encode(Snapshot(entries: entries, events: events)).write(to: url, options: .atomic)
            warning = nil
        } catch { warning = "Не удалось сохранить историю." }
    }
}

private struct M3UDocument: FileDocument {
    static var readableContentTypes: [UTType] { [UTType(filenameExtension: "m3u8") ?? .plainText, UTType(filenameExtension: "m3u") ?? .plainText] }
    var text = ""
    init(text: String) { self.text = text }
    init(configuration: ReadConfiguration) throws {
        guard let data = configuration.file.regularFileContents, data.count <= 4_194_304,
              let text = String(data: data, encoding: .utf8) else { throw CocoaError(.fileReadCorruptFile) }
        self.text = text
    }
    func fileWrapper(configuration: WriteConfiguration) throws -> FileWrapper {
        FileWrapper(regularFileWithContents: Data(text.utf8))
    }
}

struct PlaylistsView: View {
    @EnvironmentObject var library: LibraryStore
    @ObservedObject private var layout = LibraryLayout.shared
    @ObservedObject private var stats = ListeningStatsStore.shared
    @ObservedObject private var favorites = FavoritesStore.shared
    @State private var showEditor = false
    @State private var importing = false
    @State private var exporting = false
    @State private var document: M3UDocument?
    @State private var exportName = "Playlist"
    @State private var notice: String?
    @State private var deleteCategory: LibraryCategory?

    var body: some View {
        List {
            if let warning = layout.warning { Text(warning).font(.footnote).foregroundStyle(.secondary) }
            Section("Умные подборки") {
                ForEach(PlaylistRule.allCases) { rule in
                    NavigationLink {
                        SongsView(title: rule.title, tracks: rule.tracks(in: library, stats: stats, favorites: favorites))
                    } label: {
                        Label(rule.title, systemImage: "sparkles")
                    }
                }
            }
            Section("Мои плейлисты") {
                ForEach(layout.custom) { category in
                    NavigationLink {
                        CustomCategoryView(categoryID: category.id)
                    } label: {
                        LibraryCategoryLabel(item: category, detail: category.smartRule == nil ? String(category.trackIDs.count) : category.smartRule?.title)
                    }
                    .contextMenu {
                        Button {
                            let tracks = category.smartRule?.tracks(in: library, stats: stats, favorites: favorites) ?? category.trackIDs.compactMap { library.byID[$0] }
                            let references = tracks.map { SafeM3U.Reference(sourceID: $0.folderID, path: $0.relativePath) }
                            document = M3UDocument(text: SafeM3U.encode(references))
                            exportName = category.title.replacingOccurrences(of: "/", with: "_")
                            exporting = true
                        } label: { Label("Экспорт M3U", systemImage: "square.and.arrow.up") }
                        Button(role: .destructive) { deleteCategory = category } label: {
                            Label("Удалить плейлист", systemImage: "trash")
                        }
                    }
                }
                Button { showEditor = true } label: { Label("Создать плейлист", systemImage: "plus") }
                Button { importing = true } label: { Label("Импорт M3U", systemImage: "square.and.arrow.down") }
            }
            Text("Импорт сопоставляет только уже индексированные локальные композиции. Сетевые URL не открываются. Экспортируются ссылки относительно источников, а не аудиофайлы.")
                .font(.footnote).foregroundStyle(.secondary)
        }
        .listStyle(.insetGrouped)
        .navigationTitle("Плейлисты")
        .sheet(isPresented: $showEditor) { CategoryEditorView(existing: nil) }
        .fileImporter(isPresented: $importing, allowedContentTypes: M3UDocument.readableContentTypes + [.plainText]) { result in
            switch result {
            case .success(let url): Task { await importPlaylist(url) }
            case .failure(let error): notice = error.localizedDescription
            }
        }
        .fileExporter(isPresented: $exporting, document: document, contentType: UTType(filenameExtension: "m3u8") ?? .plainText,
                      defaultFilename: exportName) { result in
            if case .failure(let error) = result { notice = error.localizedDescription }
        }
        .alert("Плейлисты", isPresented: Binding(get: { notice != nil }, set: { if !$0 { notice = nil } })) {
            Button("OK", role: .cancel) { notice = nil }
        } message: { Text(notice ?? "") }
        .confirmationDialog("Удалить плейлист? Файлы музыки не изменятся.",
                            isPresented: Binding(get: { deleteCategory != nil }, set: { if !$0 { deleteCategory = nil } })) {
            Button("Удалить", role: .destructive) {
                if let category = deleteCategory { layout.delete(category.id) }
                deleteCategory = nil
            }
            Button("Отмена", role: .cancel) { deleteCategory = nil }
        }
    }

    private func importPlaylist(_ url: URL) async {
        let text = await Task.detached(priority: .utility) { () -> String? in
            let scoped = url.startAccessingSecurityScopedResource()
            defer { if scoped { url.stopAccessingSecurityScopedResource() } }
            guard let info = try? url.resourceValues(forKeys: [.fileSizeKey]), let size = info.fileSize,
                  size <= 4_194_304, let data = try? Data(contentsOf: url), data.count <= 4_194_304 else { return nil }
            return String(data: data, encoding: .utf8) ?? String(data: data, encoding: .utf16)
        }.value
        guard let text else { notice = "Не удалось открыть список M3U (до 4 МБ)."; return }
        let references = SafeM3U.parse(text)
        let tracks = library.tracks
        let paths = Dictionary(grouping: tracks, by: \.relativePath)
        let scopedPaths = Dictionary(grouping: tracks, by: { $0.folderID + "\u{1f}" + $0.relativePath })
        // Absolute paths are compared only to the index. No arbitrary URL is opened.
        let names = Set(references.map { ($0.path as NSString).lastPathComponent })
        let absolute = Dictionary(grouping: tracks.compactMap { track -> (String, Track)? in
            guard names.contains((track.relativePath as NSString).lastPathComponent),
                  let indexed = library.url(for: track) else { return nil }
            return (indexed.standardizedFileURL.path, track)
        }, by: { $0.0 })
        let directory = url.deletingLastPathComponent()
        let knownSources = Set(tracks.map(\.folderID))
        var ids: [String] = []
        var seen = Set<String>()
        for ref in references {
            var match: Track?
            if let source = ref.sourceID, knownSources.contains(source) {
                guard let exact = scopedPaths[source + "\u{1f}" + ref.path], exact.count == 1 else { continue }
                match = exact[0]
            }
            if match == nil {
                let key = ref.path.hasPrefix("/") ? URL(fileURLWithPath: ref.path).standardizedFileURL.path
                    : directory.appendingPathComponent(ref.path).standardizedFileURL.path
                if let exact = absolute[key], exact.count == 1 { match = exact[0].1 }
            }
            if match == nil, !ref.path.hasPrefix("/"), let exact = paths[ref.path], exact.count == 1 { match = exact[0] }
            if let match, seen.insert(match.id).inserted { ids.append(match.id) }
        }
        guard !ids.isEmpty else { notice = "Не найдено однозначных совпадений в медиатеке. Сначала добавьте папки с музыкой."; return }
        layout.create(title: url.deletingPathExtension().lastPathComponent, icon: "music.note", colorName: "pink", trackIDs: ids)
        notice = layout.warning ?? "Добавлено: \(ids.count). Не сопоставлено или повторяется: \(references.count - ids.count)."
    }
}

struct ListeningHistoryView: View {
    @EnvironmentObject var library: LibraryStore
    @ObservedObject private var stats = ListeningStatsStore.shared
    @ObservedObject private var favorites = FavoritesStore.shared
    @Environment(\.playerControl) private var player
    @AppStorage(ListeningStatsStore.trackingKey) private var tracking = true
    @State private var confirmClear = false
    private var recent: [Track] { PlaylistRule.recent.tracks(in: library, stats: stats, favorites: favorites) }

    var body: some View {
        List {
            Section("Статистика · локальная музыка") {
                LabeledContent("Прослушивания", value: String(stats.entries.values.reduce(0) { $0 + $1.plays }))
                LabeledContent("Минут прослушано", value: String(Int(stats.entries.values.reduce(0.0) { $0 + $1.seconds } / 60)))
                NavigationLink("Часто слушаете") {
                    SongsView(title: "Часто слушаете", tracks: PlaylistRule.frequent.tracks(in: library, stats: stats, favorites: favorites))
                }
            }
            Section("История") {
                if recent.isEmpty { Text("Пока нет прослушиваний").foregroundStyle(.secondary) }
                ForEach(stats.events.prefix(100)) { event in
                    if let track = library.byID[event.trackID] {
                        VStack(alignment: .leading) {
                            TrackRow(track: track)
                                .contentShape(Rectangle())
                                .onTapGesture { player?.play([track], startAt: 0) }
                            Text(event.date.formatted(date: .abbreviated, time: .shortened)).font(.caption).foregroundStyle(.secondary)
                        }
                    }
                }
                if !recent.isEmpty {
                    NavigationLink("Все прослушанные песни") { SongsView(title: "Недавно слушали", tracks: recent) }
                }
            }
            Section("Приватность") {
                Toggle("Сохранять историю", isOn: $tracking)
                Button("Очистить историю", role: .destructive) { confirmClear = true }
                Text("Хранится только на устройстве. Apple Music и радио не отслеживаются. Прослушивание засчитывается только после фактического звучания.")
                    .font(.footnote).foregroundStyle(.secondary)
                if let warning = stats.warning { Text(warning).foregroundStyle(.secondary) }
            }
        }
        .navigationTitle("Недавно слушали")
        .onAppear { stats.flush() }
        .onChange(of: tracking) { _, _ in stats.flush() }
        .confirmationDialog("Удалить историю и статистику?", isPresented: $confirmClear) {
            Button("Удалить", role: .destructive) { stats.clear() }
            Button("Отмена", role: .cancel) {}
        }
    }
}
