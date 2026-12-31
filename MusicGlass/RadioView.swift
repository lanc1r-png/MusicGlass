import SwiftUI

// MARK: - Данные для витрины

struct RadioGenre: Identifiable {
    let id: String          // тег в каталоге
    let title: String
    let colors: [Color]
}

struct RadioCountry: Identifiable {
    let id: String          // код страны
    let title: String
    let flag: String
}

enum RadioShowcase {
    static let genres: [RadioGenre] = [
        RadioGenre(id: "pop", title: "Поп", colors: [.pink, .orange]),
        RadioGenre(id: "rock", title: "Рок", colors: [.red, .purple]),
        RadioGenre(id: "rap", title: "Хип-хоп", colors: [.indigo, .blue]),
        RadioGenre(id: "electronic", title: "Электроника", colors: [.cyan, .indigo]),
        RadioGenre(id: "dance", title: "Танцевальная", colors: [.purple, .pink]),
        RadioGenre(id: "jazz", title: "Джаз", colors: [.orange, .brown]),
        RadioGenre(id: "classical", title: "Классика", colors: [.teal, .blue]),
        RadioGenre(id: "chillout", title: "Расслабляющая", colors: [.mint, .teal]),
        RadioGenre(id: "metal", title: "Метал", colors: [.gray, .black]),
        RadioGenre(id: "oldies", title: "Ретро", colors: [.yellow, .orange]),
        RadioGenre(id: "russian", title: "Русская", colors: [.blue, .red])
    ]

    static let countries: [RadioCountry] = [
        RadioCountry(id: "RU", title: "Россия", flag: "🇷🇺"),
        RadioCountry(id: "US", title: "США", flag: "🇺🇸"),
        RadioCountry(id: "GB", title: "Великобритания", flag: "🇬🇧"),
        RadioCountry(id: "DE", title: "Германия", flag: "🇩🇪"),
        RadioCountry(id: "FR", title: "Франция", flag: "🇫🇷"),
        RadioCountry(id: "IT", title: "Италия", flag: "🇮🇹"),
        RadioCountry(id: "JP", title: "Япония", flag: "🇯🇵"),
        RadioCountry(id: "BR", title: "Бразилия", flag: "🇧🇷")
    ]
}

// MARK: - Модель списка станций

@MainActor
final class RadioListModel: ObservableObject {
    @Published private(set) var stations: [RadioStation] = []
    @Published private(set) var isLoading = false
    @Published private(set) var errorText: String?
    @Published private(set) var hasMore = false
    private var task: Task<Void, Never>?
    private var activeQuery: RadioQuery?
    private var nextOffset: Int?
    private var revision = UUID()
    private var failedOffset: Int?

    func load(name: String? = nil, tag: String? = nil, countryCode: String? = nil,
              filters: RadioFilters = RadioFilters(), debounce: Bool = false, force: Bool = false) {
        task?.cancel()
        revision = UUID()
        let query = RadioQuery(name: name, tag: tag, countryCode: countryCode, filters: filters)
        if activeQuery != query || force { stations = []; nextOffset = nil; hasMore = false }
        activeQuery = query
        errorText = nil
        failedOffset = nil
        fetch(query: query, offset: 0, debounce: debounce, loadCached: true, force: force)
    }

    func loadMore() {
        guard !isLoading, let query = activeQuery, let offset = nextOffset else { return }
        fetch(query: query, offset: offset)
    }

    func retry() {
        guard !isLoading, let query = activeQuery else { return }
        fetch(query: query, offset: failedOffset ?? 0)
    }

    private func fetch(query: RadioQuery, offset: Int, debounce: Bool = false, loadCached: Bool = false, force: Bool = false) {
        task?.cancel()
        let token = UUID()
        revision = token
        isLoading = true
        errorText = nil
        failedOffset = nil
        task = Task {
            defer { if revision == token { isLoading = false; task = nil } }
            if debounce { try? await Task.sleep(nanoseconds: 400_000_000) }
            guard !Task.isCancelled, revision == token else { return }
            if loadCached, let cached = await RadioAPI.cached(query: query, offset: offset) {
                guard !Task.isCancelled, revision == token else { return }
                apply(cached.page, offset: offset, authoritative: false)
                if cached.fresh && !force { return }
            }
            do {
                let page = try await RadioAPI.search(query: query, offset: offset)
                guard !Task.isCancelled, revision == token else { return }
                apply(page, offset: offset, authoritative: true)
            } catch {
                guard !Task.isCancelled, revision == token else { return }
                failedOffset = offset
                errorText = "Каталог временно недоступен. " + (stations.isEmpty ? "Попробуйте ещё раз." : "Показаны уже загруженные станции.")
            }
        }
    }

    private func apply(_ page: RadioPage, offset: Int, authoritative: Bool) {
        stations = RadioRules.unique((offset == 0 ? [] : stations) + page.stations)
        nextOffset = page.nextOffset
        hasMore = nextOffset != nil
        RadioCatalog.shared.register(page.stations, authoritative: authoritative)
        if authoritative { RadioLibrary.shared.refresh(page.stations) }
    }

    func clear() {
        task?.cancel()
        task = nil
        revision = UUID()
        activeQuery = nil
        nextOffset = nil
        failedOffset = nil
        stations = []
        hasMore = false
        isLoading = false
        errorText = nil
    }
}

struct RadioPagingFooter: View {
    @ObservedObject var model: RadioListModel

    var body: some View {
        VStack(spacing: 10) {
            if model.isLoading && !model.stations.isEmpty { ProgressView() }
            if let error = model.errorText, !model.stations.isEmpty {
                Text(error).font(.footnote).foregroundStyle(.secondary).multilineTextAlignment(.center)
                Button("Повторить") { model.retry() }
            } else if model.hasMore && !model.isLoading {
                Button("Загрузить ещё") { model.loadMore() }
                    .buttonStyle(.bordered)
            }
        }
        .frame(maxWidth: .infinity)
    }
}

struct RadioFilterSheet: View {
    @Environment(\.dismiss) private var dismiss
    @Binding var filters: RadioFilters
    var fixedCountry: Bool = false
    @State private var draft = RadioFilters()

    var body: some View {
        NavigationStack {
            Form {
                if !fixedCountry {
                    Picker("Страна", selection: $draft.countryCode) {
                        Text("Все страны").tag("")
                        ForEach(RadioShowcase.countries) { Text($0.title).tag($0.id) }
                    }
                }
                TextField("Язык (например, russian)", text: $draft.language)
                    .autocorrectionDisabled()
                Picker("Кодек", selection: $draft.codec) {
                    Text("Любой").tag("")
                    ForEach(["MP3", "AAC", "AAC+", "FLAC"], id: \.self) { Text($0).tag($0) }
                }
                Picker("Минимальный битрейт", selection: $draft.minBitrate) {
                    Text("Любой").tag(0)
                    ForEach([64, 96, 128, 192, 256, 320], id: \.self) { Text("\($0) кбит/с").tag($0) }
                }
                Picker("Формат", selection: $draft.format) {
                    ForEach(RadioFormat.allCases) { Text($0.title).tag($0) }
                }
                Button("Сбросить фильтры") { draft = RadioFilters() }
            }
            .navigationTitle("Фильтры станций")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Отмена") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Готово") { filters = draft; dismiss() }
                }
            }
            .onAppear { draft = filters }
        }
    }
}

struct ManualRadioSheet: View {
    @Environment(\.dismiss) private var dismiss
    @ObservedObject private var library = RadioLibrary.shared
    @State private var name = ""
    @State private var address = ""
    @State private var error: String?

    var body: some View {
        NavigationStack {
            Form {
                TextField("Название станции", text: $name)
                TextField("HTTP(S)-ссылка на прямой эфир", text: $address)
                    .keyboardType(.URL)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                Text("Ссылка хранится только на устройстве. Не вставляйте ссылки с паролями и токенами.")
                    .font(.footnote).foregroundStyle(.secondary)
                if let error { Text(error).foregroundStyle(.red).font(.footnote) }
            }
            .navigationTitle("Добавить станцию")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Отмена") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Добавить") {
                        do { try library.addManual(name: name, url: address); dismiss() }
                        catch { self.error = "Не удалось добавить станцию. Проверьте прямой адрес и данные." }
                    }.disabled(address.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }
            }
        }
    }
}

// MARK: - Карточка и сетка станций

struct StationCard: View {
    @ObservedObject private var status = PlaybackStatus.shared
    @ObservedObject private var lib = RadioLibrary.shared
    let station: RadioStation

    var body: some View {
        let isCurrent = status.currentID == station.playerID
        VStack(alignment: .leading, spacing: 6) {
            ZStack(alignment: .bottomLeading) {
                StationCover(station: station)
                    .shadow(color: .black.opacity(0.18), radius: 8, y: 4)
                if isCurrent {
                    Image(systemName: "waveform")
                        .font(.system(size: 14, weight: .semibold))
                        .symbolEffect(.variableColor.iterative, isActive: status.isPlaying)
                        .foregroundStyle(.white)
                        .frame(width: 30, height: 30)
                        // Стекло только для кнопок и навигации, здесь обычный тёмный кружок.
                        .background(Circle().fill(Color.black.opacity(0.45)))
                        .padding(8)
                }
            }
            Text(station.name)
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(isCurrent ? Color.pink : Color.primary)
                .lineLimit(1)
            Text(station.subtitle)
                .font(.caption)
                .foregroundStyle(.secondary)
                .lineLimit(1)
        }
        .contentShape(Rectangle())
        .contextMenu {
            Button {
                lib.toggle(station)
            } label: {
                Label(lib.isFavorite(station.id) ? "Убрать из «Моих станций»" : "В «Мои станции»",
                      systemImage: lib.isFavorite(station.id) ? "heart.slash" : "heart")
            }
            if let url = RadioRules.streamURL(station.homepage) {
                Link(destination: url) {
                    Label("Сайт станции", systemImage: "safari")
                }
            }
            if station.isManual {
                Button(role: .destructive) { lib.removeManual(station) } label: {
                    Label("Удалить из добавленных", systemImage: "trash")
                }
            }
        }
    }
}

struct StationGrid: View {
    @Environment(\.playerControl) private var player
    let stations: [RadioStation]
    private let columns = [GridItem(.flexible(), spacing: 16), GridItem(.flexible(), spacing: 16)]

    var body: some View {
        LazyVGrid(columns: columns, spacing: 22) {
            ForEach(Array(stations.enumerated()), id: \.element.id) { index, s in
                StationCard(station: s)
                    .onTapGesture {
                        if let player { playRadio(stations, at: index, player: player) }
                    }
            }
        }
    }
}

// MARK: - Вкладка «Радио»

struct RadioView: View {
    @Environment(\.playerControl) private var player
    @ObservedObject private var lib = RadioLibrary.shared
    @StateObject private var popular = RadioListModel()
    @StateObject private var found = RadioListModel()
    @State private var query = ""
    @State private var filters = RadioFilters()
    @State private var showFilters = false
    @State private var showManual = false
    @State private var clearRecent = false

    private var trimmed: String {
        query.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    var body: some View {
        NavigationStack {
            ScrollView {
                if trimmed.isEmpty {
                    home
                } else {
                    searchResults
                }
            }
            .navigationTitle("Радио")
            .navigationBarTitleDisplayMode(.large)
            .searchable(text: $query, prompt: "Станции")
            .onChange(of: query) { _, new in
                let t = new.trimmingCharacters(in: .whitespacesAndNewlines)
                if t.isEmpty {
                    found.clear()
                } else {
                    found.load(name: t, filters: filters, debounce: true)
                }
            }
            .task {
                if popular.stations.isEmpty { popular.load(filters: filters) }
            }
            .onChange(of: filters) { _, value in
                popular.load(filters: value)
                if !trimmed.isEmpty { found.load(name: trimmed, filters: value) }
            }
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button { showFilters = true } label: {
                        Image(systemName: filters.active ? "line.3.horizontal.decrease.circle.fill" : "line.3.horizontal.decrease.circle")
                    }.accessibilityLabel("Фильтры станций")
                }
                ToolbarItem(placement: .topBarTrailing) {
                    Button { showManual = true } label: { Image(systemName: "plus") }
                        .accessibilityLabel("Добавить станцию")
                }
            }
            .sheet(isPresented: $showFilters) { RadioFilterSheet(filters: $filters) }
            .sheet(isPresented: $showManual) { ManualRadioSheet() }
            .confirmationDialog("Очистить историю радио?", isPresented: $clearRecent) {
                Button("Очистить", role: .destructive) { lib.clearRecent() }
            }
        }
        .playbackErrorAlert()
    }

    // Главная витрина

    private var home: some View {
        VStack(alignment: .leading, spacing: 28) {
            if !lib.favorites.isEmpty {
                section("Мои станции") { favoritesShelf }
            }
            if !lib.manual.isEmpty { section("Добавленные вручную") { shelf(lib.manual) } }
            if !lib.recent.isEmpty {
                section("Недавно слушали") {
                    shelf(lib.recent)
                    Button("Очистить историю") { clearRecent = true }.font(.footnote)
                }
            }
            if let error = lib.storageError {
                Label(error, systemImage: "exclamationmark.triangle")
                    .font(.footnote).foregroundStyle(.secondary)
            }
            section("Жанры") { genreRow }
            section("Страны") { countryRow }
            section("Популярные") { popularContent }

            Text("Каталог станций: radio-browser.info. Станции могут быть временно недоступны.")
                .font(.footnote)
                .foregroundStyle(.secondary)
        }
        .padding(.horizontal, 20)
        .padding(.bottom, 24)
    }

    @ViewBuilder
    private func section<Content: View>(_ title: String,
                                        @ViewBuilder content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(title)
                .font(.title2.weight(.bold))
            content()
        }
    }

    private var favoritesShelf: some View { shelf(lib.favorites) }

    private func shelf(_ stations: [RadioStation]) -> some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(alignment: .top, spacing: 16) {
                ForEach(Array(stations.enumerated()), id: \.element.id) { index, s in
                    StationCard(station: s)
                        .frame(width: 150)
                        .onTapGesture {
                            if let player { playRadio(stations, at: index, player: player) }
                        }
                }
            }
        }
    }

    private var genreRow: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 12) {
                ForEach(RadioShowcase.genres) { g in
                    NavigationLink {
                        RadioListView(title: g.title, tag: g.id, countryCode: nil)
                    } label: {
                        Text(g.title)
                            .font(.headline)
                            .foregroundStyle(.white)
                            .padding(14)
                            .frame(width: 150, height: 84, alignment: .bottomLeading)
                            .background(
                                LinearGradient(colors: g.colors,
                                               startPoint: .topLeading,
                                               endPoint: .bottomTrailing),
                                in: RoundedRectangle(cornerRadius: 16, style: .continuous)
                            )
                    }
                    .buttonStyle(.plain)
                }
            }
        }
    }

    private var countryRow: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            GlassEffectContainer(spacing: 10) {
            HStack(spacing: 10) {
                ForEach(RadioShowcase.countries) { c in
                    NavigationLink {
                        RadioListView(title: c.title, tag: nil, countryCode: c.id)
                    } label: {
                        Text("\(c.flag) \(c.title)")
                            .font(.subheadline.weight(.medium))
                            .padding(.horizontal, 14)
                            .padding(.vertical, 10)
                            .glassEffect(.regular.interactive(), in: .capsule)
                    }
                    .buttonStyle(.plain)
                }
            }
            }
        }
    }

    @ViewBuilder
    private var popularContent: some View {
        if popular.isLoading && popular.stations.isEmpty {
            ProgressView().frame(maxWidth: .infinity).padding(.vertical, 20)
        } else if let e = popular.errorText, popular.stations.isEmpty {
            errorBlock(e) { popular.retry() }
        } else {
            StationGrid(stations: popular.stations)
            if popular.stations.isEmpty && !popular.hasMore { Text("Станции не найдены").foregroundStyle(.secondary) }
            RadioPagingFooter(model: popular)
        }
    }

    // Результаты поиска

    @ViewBuilder
    private var searchResults: some View {
        VStack {
            if found.isLoading && found.stations.isEmpty {
                ProgressView().padding(.top, 40)
            } else if let e = found.errorText, found.stations.isEmpty {
                errorBlock(e) { found.retry() }
            } else if found.stations.isEmpty {
                ContentUnavailableView.search(text: query)
            } else {
                StationGrid(stations: found.stations)
            }
            RadioPagingFooter(model: found)
        }
        .padding(.horizontal, 20)
        .padding(.top, 8)
        .padding(.bottom, 24)
    }

    private func errorBlock(_ text: String, retry: @escaping () -> Void) -> some View {
        VStack(spacing: 10) {
            Label(text, systemImage: "wifi.slash")
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
            Button("Повторить", action: retry)
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 20)
    }
}

// MARK: - Станции жанра или страны

struct RadioListView: View {
    let title: String
    let tag: String?
    let countryCode: String?
    @StateObject private var model = RadioListModel()
    @State private var filters = RadioFilters()
    @State private var showFilters = false

    var body: some View {
        ScrollView {
            Group {
                if model.isLoading && model.stations.isEmpty {
                    ProgressView().padding(.top, 40)
                } else if let e = model.errorText, model.stations.isEmpty {
                    VStack(spacing: 10) {
                        Label(e, systemImage: "wifi.slash")
                            .foregroundStyle(.secondary)
                            .multilineTextAlignment(.center)
                        Button("Повторить") {
                            model.retry()
                        }
                    }
                    .padding(.top, 40)
                } else if model.stations.isEmpty {
                    ContentUnavailableView("Станции не найдены", systemImage: "dot.radiowaves.left.and.right")
                } else {
                    StationGrid(stations: model.stations)
                }
            }
            .padding(.horizontal, 20)
            .padding(.bottom, 24)
            RadioPagingFooter(model: model).padding(.bottom, 20)
        }
        .navigationTitle(title)
        .navigationBarTitleDisplayMode(.large)
        .task {
            if model.stations.isEmpty {
                model.load(tag: tag, countryCode: countryCode, filters: filters)
            }
        }
        .onChange(of: filters) { _, value in model.load(tag: tag, countryCode: countryCode, filters: value) }
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                Button { showFilters = true } label: {
                    Image(systemName: filters.active ? "line.3.horizontal.decrease.circle.fill" : "line.3.horizontal.decrease.circle")
                }.accessibilityLabel("Фильтры станций")
            }
        }
        .sheet(isPresented: $showFilters) { RadioFilterSheet(filters: $filters, fixedCountry: countryCode != nil) }
    }
}

// MARK: - Элементы экрана «Сейчас играет»

/// Вместо полосы перемотки для прямого эфира.
struct LiveRow: View {
    @EnvironmentObject var player: PlayerStore

    var body: some View {
        HStack(spacing: 8) {
            Image(systemName: "dot.radiowaves.left.and.right")
                .symbolEffect(.variableColor.iterative, isActive: player.isActuallyPlaying)
            Text(player.isActuallyPlaying ? "В прямом эфире" : player.isPlaying ? "Подключение…" : "Эфир остановлен")
                .font(.footnote.weight(.semibold))
            Spacer()
            if !player.isPlaying {
                Button("Повторить") { player.resume() }.buttonStyle(.borderless)
            }
        }
        .foregroundStyle(Color.primary.opacity(0.7))
        .frame(height: 44, alignment: .center)
    }
}

/// Сердечко «в мои станции» на экране плеера.
struct RadioFavoriteButton: View {
    @ObservedObject private var lib = RadioLibrary.shared
    let track: Track

    var body: some View {
        let station = RadioCatalog.shared.info(for: track)
        let isFav = station.map { lib.isFavorite($0.id) } ?? false
        GlassHeartButton(isOn: isFav) {
            if let station { lib.toggle(station) }
        }
    }
}
