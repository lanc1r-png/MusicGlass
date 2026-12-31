import Foundation
import SwiftUI
import AVFoundation
import MediaPlayer
import UIKit
import Combine

enum RepeatMode { case off, all, one }

/// Время вынесено отдельно, чтобы списки не перерисовывались дважды в секунду.
final class PlayerClock: ObservableObject {
    @Published var currentTime: Double = 0
    @Published var duration: Double = 0
}

/// Лёгкое состояние «что играет»: на него подписаны строки списков,
/// поэтому они не перерисовываются от каждой мелочи в плеере (обложка, ошибки, эфир).
@MainActor
final class PlaybackStatus: ObservableObject {
    static let shared = PlaybackStatus()
    @Published private(set) var currentID: String?
    @Published private(set) var isPlaying = false

    func update(id: String?, playing: Bool) {
        if currentID != id { currentID = id }
        if isPlaying != playing { isPlaying = playing }
    }
}

/// Ссылка на плеер для кнопок и списков без подписки на его изменения.
extension EnvironmentValues {
    @Entry var playerControl: PlayerStore? = nil
}

/// Окно ошибки воспроизведения. Подписано на плеер только оно само,
/// поэтому большие экраны (радио, онлайн) не перерисовываются от каждой мелочи.
struct PlaybackErrorAlert: ViewModifier {
    @EnvironmentObject var player: PlayerStore

    func body(content: Content) -> some View {
        content.alert("Не удалось воспроизвести",
                      isPresented: Binding(
                        get: { player.playbackError != nil },
                        set: { if !$0 { player.playbackError = nil } }
                      )) {
            Button("OK", role: .cancel) {}
        } message: {
            Text(player.playbackError ?? "")
        }
    }
}

extension View {
    func playbackErrorAlert() -> some View { modifier(PlaybackErrorAlert()) }
}

/// Настройка плавного перехода между треками (0 = выключен, треки идут без паузы).
enum PlaybackSettings {
    static let crossfadeKey = "crossfadeSeconds"
}

/// Читает название песни, которое радиостанция передаёт в потоке (ICY).
final class LiveMetadataReader: NSObject, AVPlayerItemMetadataOutputPushDelegate, @unchecked Sendable {
    var onTitle: ((String) -> Void)?

    func metadataOutput(_ output: AVPlayerItemMetadataOutput,
                        didOutputTimedMetadataGroups groups: [AVTimedMetadataGroup],
                        from track: AVPlayerItemTrack?) {
        guard let item = groups.flatMap({ $0.items })
            .first(where: { $0.identifier == .icyMetadataStreamTitle }) else { return }
        let reader = self
        Task {
            if let s = try? await item.load(.stringValue) {
                let t = s.trimmingCharacters(in: .whitespacesAndNewlines)
                // Колбэк читается и вызывается только на главном потоке.
                if !t.isEmpty { await MainActor.run { reader.onTitle?(t) } }
            }
        }
    }
}

@MainActor
final class PlayerStore: ObservableObject {
    @Published private(set) var queue: [Track] = [] { didSet { syncStatus() } }
    @Published private(set) var currentIndex: Int? { didSet { syncStatus() } }
    @Published private(set) var isPlaying = false { didSet { syncStatus() } }
    @Published private(set) var artwork: UIImage? {
        // Картинка для экрана блокировки создаётся один раз на обложку, а не при каждой паузе.
        didSet { lockScreenArtwork = artwork.map { Self.makeArtwork($0) } }
    }
    private var lockScreenArtwork: MPMediaItemArtwork?
    private var artworkTask: Task<Void, Never>?
    @Published private(set) var shuffleOn = false
    @Published var repeatMode: RepeatMode = .off {
        didSet { cancelPrepared() }
    }
    /// Текст ошибки воспроизведения (недоступный трек или станция, нет сети).
    @Published var playbackError: String?
    /// true, если сейчас играет радиостанция (прямой эфир).
    @Published private(set) var isLive = false
    /// Название песни из эфира радио, если станция его передаёт.
    @Published private(set) var liveTitle: String?

    let clock = PlayerClock()
    private var playbackSource = PlaybackSource.avPlayer
    var usesAppleMusic: Bool { playbackSource == .appleMusic }
    private var appleMusicTrack: Track?
    private var systemPlayer: MPMusicPlayerController?
    private var musicUpdates: AnyCancellable?
    private var musicStartTimeout: Task<Void, Never>?
    private var musicRequestID = UUID()
    private var preparingMusic = false
    @Published private(set) var isStartingAppleMusic = false
    private var remoteTargets: [(MPRemoteCommand, Any)] = []

    // Два плеера: пока играет основной, следующий трек заранее загружается во второй.
    // Так переход идёт без паузы или с плавным затуханием.
    private var player = AVPlayer()
    private var standby = AVPlayer()
    private var prepared: (index: Int, trackID: String)?
    private var fading = false
    private var fadeTask: Task<Void, Never>?

    private weak var library: LibraryStore?
    private var originalQueue: [Track] = []
    private var timeObserver: Any?
    private weak var timeObserverOwner: AVPlayer?
    private var endObserver: NSObjectProtocol?
    private var statusObserver: AnyCancellable?
    /// Следит, играет ли плеер на самом деле (наушники отключили, сеть пропала).
    private var controlObserver: AnyCancellable?
    private var failObserver: NSObjectProtocol?
    private var stallObserver: NSObjectProtocol?
    private var stallTask: Task<Void, Never>?
    private var retriedTrackID: String?
    /// Точный старт следующего трека за долю секунды до конца текущего.
    private var boundaryObserver: Any?
    private weak var boundaryOwner: AVPlayer?
    private var sessionActive = false
    private let metadataReader = LiveMetadataReader()
    private var metadataOutput: AVPlayerItemMetadataOutput?

    var currentTrack: Track? {
        if usesAppleMusic { return appleMusicTrack }
        guard let i = currentIndex, queue.indices.contains(i) else { return nil }
        return queue[i]
    }

    private var crossfade: Double {
        max(0, UserDefaults.standard.double(forKey: PlaybackSettings.crossfadeKey))
    }

    /// Что показывать в заголовке (для радио это песня или название станции).
    var displayTitle: String {
        guard let t = currentTrack else { return "Не играет" }
        if isLive, let lt = liveTitle { return parsedLive(lt).title }
        return t.title
    }

    var displaySubtitle: String {
        guard let t = currentTrack else { return " " }
        if isLive {
            if let lt = liveTitle {
                if let artist = parsedLive(lt).artist { return artist }
                return t.title
            }
            return t.artist
        }
        return t.artist
    }

    private func parsedLive(_ s: String) -> (title: String, artist: String?) {
        if let r = s.range(of: " - ") {
            let a = String(s[..<r.lowerBound]).trimmingCharacters(in: .whitespacesAndNewlines)
            let t = String(s[r.upperBound...]).trimmingCharacters(in: .whitespacesAndNewlines)
            if !a.isEmpty && !t.isEmpty { return (t, a) }
        }
        return (s, nil)
    }

    init() {
        configureAudioSession()
        setupRemoteCommands()
        observeInterruptions()
        observeRouteChanges()
        observeMediaReset()
        installTimeObserver()
    }

    func attach(_ library: LibraryStore) {
        self.library = library
    }

    private func syncStatus() {
        PlaybackStatus.shared.update(id: currentTrack?.id, playing: isPlaying)
    }

    // MARK: Управление

    func play(_ tracks: [Track], startAt index: Int) {
        guard tracks.indices.contains(index) else { return }
        selectPlaybackSource(.avPlayer)
        originalQueue = tracks
        if shuffleOn {
            var rest = tracks
            let first = rest.remove(at: index)
            queue = [first] + rest.shuffled()
            currentIndex = 0
        } else {
            queue = tracks
            currentIndex = index
        }
        loadCurrent(autoplay: true)
    }

    func playShuffled(_ tracks: [Track]) {
        guard !tracks.isEmpty else { return }
        shuffleOn = true
        play(tracks, startAt: Int.random(in: 0..<tracks.count))
    }

    func toggleShuffle() {
        guard !usesAppleMusic else { return }
        shuffleOn.toggle()
        cancelPrepared()
        guard let current = currentTrack else { return }
        let base = originalQueue.isEmpty ? queue : originalQueue
        if shuffleOn {
            var rest = base
            rest.removeAll { $0.id == current.id }
            queue = [current] + rest.shuffled()
            currentIndex = 0
        } else {
            queue = base
            currentIndex = queue.firstIndex(where: { $0.id == current.id }) ?? 0
        }
    }

    func cycleRepeat() {
        guard !usesAppleMusic else { return }
        switch repeatMode {
        case .off: repeatMode = .all
        case .all: repeatMode = .one
        case .one: repeatMode = .off
        }
    }

    func resume() {
        guard currentTrack != nil else { return }
        if usesAppleMusic {
            guard !isStartingAppleMusic, let systemPlayer else { return }
            playbackError = nil
            waitForAppleMusicStart()
            systemPlayer.play()
            syncAppleMusic()
            return
        }
        // Прямой эфир после паузы переподключаем: старый буфер устарел.
        if isLive || player.currentItem == nil || player.currentItem?.status == .failed {
            loadCurrent(autoplay: true)
            return
        }
        activateSession()
        player.volume = 1
        player.play()
        isPlaying = true
        updateNowPlaying()
    }

    func pause() {
        if usesAppleMusic {
            cancelAppleMusicStart()
            systemPlayer?.pause()
            isPlaying = false
            return
        }
        stopFade()
        player.pause()
        isPlaying = false
        updateNowPlaying()
    }

    func togglePlayPause() {
        if isPlaying || isStartingAppleMusic { pause() } else { resume() }
    }

    func next() {
        if usesAppleMusic {
            guard !preparingMusic else { return }
            systemPlayer?.skipToNextItem()
            syncAppleMusic()
            return
        }
        guard let i = currentIndex else { return }
        if i + 1 < queue.count {
            currentIndex = i + 1
            loadCurrent(autoplay: true)
        } else if (repeatMode == .all || isLive), !queue.isEmpty {
            currentIndex = 0
            loadCurrent(autoplay: true)
        } else {
            seek(to: 0)
            pause()
        }
    }

    func previous() {
        guard currentTrack != nil else { return }
        if isLive || clock.currentTime <= 3 {
            skipBack()
        } else {
            seek(to: 0)
        }
    }

    /// Всегда на предыдущий трек (для свайпа по мини-плееру).
    func skipBack() {
        if usesAppleMusic {
            guard !preparingMusic else { return }
            systemPlayer?.skipToPreviousItem()
            syncAppleMusic()
            return
        }
        guard let i = currentIndex else { return }
        if i > 0 {
            currentIndex = i - 1
            loadCurrent(autoplay: true)
        } else if (repeatMode == .all || isLive), queue.count > 1 {
            currentIndex = queue.count - 1
            loadCurrent(autoplay: true)
        } else {
            seek(to: 0)
        }
    }

    func seek(to seconds: Double) {
        guard seconds.isFinite, !isLive else { return }
        if usesAppleMusic {
            guard let systemPlayer, !preparingMusic, clock.duration > 0 else { return }
            let position = min(max(0, seconds), clock.duration)
            systemPlayer.currentPlaybackTime = position
            clock.currentTime = position
            return
        }
        stopFade()
        let t = max(0, seconds)
        player.seek(to: CMTime(seconds: t, preferredTimescale: 600),
                    toleranceBefore: .zero, toleranceAfter: .zero)
        clock.currentTime = t
        updateNowPlaying()
    }

    // MARK: Apple Music

    func playAppleMusic(_ items: [MPMediaItem], startAt index: Int) {
        guard let request = AppleMusicQueue(items, startAt: index) else { return }
        guard MPMediaLibrary.authorizationStatus() == .authorized else {
            playbackError = "Разрешите Opal доступ к Apple Music в Настройках."
            return
        }

        selectPlaybackSource(.appleMusic)
        guard let systemPlayer else { return }

        waitForAppleMusicStart()
        let requestID = musicRequestID
        preparingMusic = true
        isPlaying = false
        playbackError = nil
        systemPlayer.pause()

        showAppleMusicItem(request.startItem)
        clock.currentTime = 0

        let descriptor = MPMusicPlayerMediaItemQueueDescriptor(
            itemCollection: MPMediaItemCollection(items: request.items)
        )
        descriptor.startItem = request.startItem
        systemPlayer.setQueue(with: descriptor)
        systemPlayer.prepareToPlay { [weak self] error in
            let failed = error != nil
            Task { @MainActor in
                guard let self, self.usesAppleMusic, self.musicRequestID == requestID else { return }
                self.preparingMusic = false
                if failed {
                    self.failAppleMusicStart()
                } else {
                    self.systemPlayer?.play()
                    self.syncAppleMusic()
                }
            }
        }
    }

    private func waitForAppleMusicStart() {
        cancelAppleMusicStart()
        let requestID = musicRequestID
        isStartingAppleMusic = true
        musicStartTimeout = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(25))
            guard let self, !Task.isCancelled, self.usesAppleMusic,
                  self.musicRequestID == requestID, !self.isPlaying else { return }
            self.failAppleMusicStart()
        }
    }

    func syncAppleMusic() {
        guard let systemPlayer, usesAppleMusic, !preparingMusic else { return }
        if MPMediaLibrary.authorizationStatus() != .authorized {
            selectPlaybackSource(.avPlayer)
            return
        }

        if let item = systemPlayer.nowPlayingItem {
            showAppleMusicItem(item)
        }

        let position = systemPlayer.currentPlaybackTime
        if position.isFinite, position >= 0 {
            let elapsed = clock.duration > 0 ? min(position, clock.duration) : position
            if clock.currentTime != elapsed { clock.currentTime = elapsed }
        }
        let playing = systemPlayer.playbackState == .playing
        if isPlaying != playing { isPlaying = playing }
        if playing && isStartingAppleMusic { cancelAppleMusicStart() }
    }

    private func showAppleMusicItem(_ item: MPMediaItem) {
        let track = AppleMusicSong(item).playerTrack
        if appleMusicTrack != track {
            appleMusicTrack = track
            // Publish even if the artwork is unavailable.
            artwork = item.artwork?.image(at: CGSize(width: 900, height: 900))
            syncStatus()
        }
        let duration = track.duration.isFinite ? max(0, track.duration) : 0
        if clock.duration != duration { clock.duration = duration }
    }

    private func cancelAppleMusicStart() {
        musicRequestID = UUID()
        preparingMusic = false
        musicStartTimeout?.cancel()
        musicStartTimeout = nil
        if isStartingAppleMusic { isStartingAppleMusic = false }
    }

    private func failAppleMusicStart() {
        cancelAppleMusicStart()
        systemPlayer?.pause()
        isPlaying = false
        playbackError = "Не удалось запустить Apple Music. Проверьте подключение и доступность песни, затем попробуйте снова."
    }

    private func selectPlaybackSource(_ source: PlaybackSource) {
        guard let previous = playbackSource.switchTo(source) else { return }
        switch previous {
        case .avPlayer:
            stopFade()
            cancelPrepared()
            stallTask?.cancel()
            artworkTask?.cancel()
            player.pause()
            player.replaceCurrentItem(with: nil)
            standby.pause()
            standby.replaceCurrentItem(with: nil)
            metadataOutput = nil
            metadataReader.onTitle = nil
            if sessionActive {
                try? AVAudioSession.sharedInstance().setActive(false)
                sessionActive = false
            }
            removeRemoteTargets()
            MPNowPlayingInfoCenter.default().nowPlayingInfo = nil

            let music = MPMusicPlayerController.systemMusicPlayer
            systemPlayer = music
            let notifications = NotificationCenter.default.publisher(for: .MPMusicPlayerControllerNowPlayingItemDidChange)
                .merge(with: NotificationCenter.default.publisher(for: .MPMusicPlayerControllerPlaybackStateDidChange))
                .map { _ in () }
            let timer = Timer.publish(every: 0.5, on: .main, in: .common)
                .autoconnect()
                .map { _ in () }
            musicUpdates = notifications.merge(with: timer)
                .receive(on: DispatchQueue.main)
                .sink { [weak self] _ in
                    MainActor.assumeIsolated { self?.syncAppleMusic() }
                }
            music.beginGeneratingPlaybackNotifications()
        case .appleMusic:
            cancelAppleMusicStart()
            musicUpdates = nil
            systemPlayer?.endGeneratingPlaybackNotifications()
            systemPlayer?.stop()
            systemPlayer = nil
            appleMusicTrack = nil
            setupRemoteCommands()
        }
        queue = []
        originalQueue = []
        currentIndex = nil
        isPlaying = false
        isLive = false
        liveTitle = nil
        artwork = nil
        clock.currentTime = 0
        clock.duration = 0
        playbackError = nil
    }

    // MARK: Очередь

    /// Треки после текущего.
    var upcoming: [Track] {
        guard let i = currentIndex, i + 1 < queue.count else { return [] }
        return Array(queue[(i + 1)...])
    }

    /// Включает трек из очереди по его месту в общем списке.
    func jump(to index: Int) {
        guard !usesAppleMusic, queue.indices.contains(index) else { return }
        currentIndex = index
        loadCurrent(autoplay: true)
    }

    /// Перестановка внутри «Далее» (индексы считаются от первого трека после текущего).
    func moveUpcoming(from source: IndexSet, to destination: Int) {
        guard !usesAppleMusic else { return }
        let base = (currentIndex ?? -1) + 1
        guard base <= queue.count else { return }
        var up = Array(queue[base...])
        up.move(fromOffsets: source, toOffset: destination)
        queue = Array(queue[..<base]) + up
        if !shuffleOn { originalQueue = queue }
        cancelPrepared()
    }

    func removeUpcoming(at offset: Int) {
        guard !usesAppleMusic else { return }
        let index = (currentIndex ?? -1) + 1 + offset
        guard queue.indices.contains(index), index != currentIndex else { return }
        let removed = queue.remove(at: index)
        originalQueue.removeAll { $0.id == removed.id }
        cancelPrepared()
    }

    /// Ставит треки сразу после текущего.
    func playNext(_ tracks: [Track]) {
        guard !tracks.isEmpty else { return }
        guard !usesAppleMusic, let i = currentIndex, !queue.isEmpty else {
            play(tracks, startAt: 0)
            return
        }
        queue.insert(contentsOf: tracks, at: i + 1)
        if let oi = originalQueue.firstIndex(where: { $0.id == queue[i].id }) {
            originalQueue.insert(contentsOf: tracks, at: oi + 1)
        } else {
            originalQueue.append(contentsOf: tracks)
        }
        cancelPrepared()
        Haptics.tap()
    }

    /// Добавляет треки в конец очереди.
    func addToQueue(_ tracks: [Track]) {
        guard !tracks.isEmpty else { return }
        guard !usesAppleMusic, currentIndex != nil, !queue.isEmpty else {
            play(tracks, startAt: 0)
            return
        }
        queue.append(contentsOf: tracks)
        originalQueue.append(contentsOf: tracks)
        cancelPrepared()
        Haptics.tap()
    }

    // MARK: Источник трека

    private func source(for track: Track) -> (url: URL, localURL: URL?)? {
        if RadioID.isRadio(track) {
            guard let s = RadioCatalog.shared.info(for: track), let u = URL(string: s.streamURL) else { return nil }
            return (u, nil)
        }
        guard let u = library?.url(for: track) else { return nil }
        return (u, u)
    }

    private func failMessage(for track: Track) -> String {
        if RadioID.isRadio(track) { return "Станция недоступна. Выберите другую." }
        return "Не удалось открыть файл."
    }

    // MARK: Загрузка трека

    private func loadCurrent(autoplay: Bool) {
        guard !usesAppleMusic else { return }
        stopFade()
        cancelPrepared()
        stallTask?.cancel()
        if retriedTrackID != currentTrack?.id { retriedTrackID = nil }
        guard let track = currentTrack else {
            pause()
            return
        }
        let isRadio = RadioID.isRadio(track)
        guard let src = source(for: track) else {
            pause()
            if isRadio { playbackError = "Не удалось открыть станцию." }
            return
        }

        playbackError = nil
        isLive = isRadio
        liveTitle = nil
        MPRemoteCommandCenter.shared().changePlaybackPositionCommand.isEnabled = !isRadio

        let item = AVPlayerItem(url: src.url)
        if isRadio {
            let out = AVPlayerItemMetadataOutput(identifiers: nil)
            metadataReader.onTitle = { [weak self, weak item] title in
                Task { @MainActor in
                    guard let self, self.isCurrentAVItem(item) else { return }
                    self.setLiveTitle(title)
                }
            }
            out.setDelegate(metadataReader, queue: .main)
            item.add(out)
            metadataOutput = out
        } else {
            metadataOutput = nil
        }

        player.volume = 1
        player.replaceCurrentItem(with: item)
        observe(item, track: track)

        clock.currentTime = 0
        clock.duration = track.duration
        artwork = nil
        if autoplay {
            activateSession()
            player.play()
            isPlaying = true
        }
        updateNowPlaying()
        loadArtwork(for: track, localURL: src.localURL)
    }

    private func observe(_ item: AVPlayerItem, track: Track) {
        let message = failMessage(for: track)
        statusObserver = item.publisher(for: \.status)
            .receive(on: DispatchQueue.main)
            .sink { [weak self, weak item] status in
                guard status == .failed else { return }
                Task { @MainActor in
                    guard let self, self.isCurrentAVItem(item) else { return }
                    self.handleFailure(message: message)
                }
            }

        if let o = endObserver { NotificationCenter.default.removeObserver(o) }
        endObserver = NotificationCenter.default.addObserver(
            forName: AVPlayerItem.didPlayToEndTimeNotification, object: item, queue: .main
        ) { [weak self, weak item] _ in
            Task { @MainActor in
                guard let self, self.isCurrentAVItem(item) else { return }
                self.trackEnded()
            }
        }

        // Обрыв посередине трека или эфира (сеть пропала).
        if let o = failObserver { NotificationCenter.default.removeObserver(o) }
        failObserver = NotificationCenter.default.addObserver(
            forName: AVPlayerItem.failedToPlayToEndTimeNotification, object: item, queue: .main
        ) { [weak self, weak item] _ in
            Task { @MainActor in
                guard let self, self.isCurrentAVItem(item) else { return }
                self.recoverOrFail(message: message)
            }
        }

        // Плеер «застрял» в ожидании данных.
        if let o = stallObserver { NotificationCenter.default.removeObserver(o) }
        stallObserver = NotificationCenter.default.addObserver(
            forName: AVPlayerItem.playbackStalledNotification, object: item, queue: .main
        ) { [weak self, weak item] _ in
            Task { @MainActor in
                guard let self, self.isCurrentAVItem(item) else { return }
                self.watchStall(message: message)
            }
        }
    }

    private func isCurrentAVItem(_ item: AVPlayerItem?) -> Bool {
        guard let item else { return false }
        return !usesAppleMusic && player.currentItem === item
    }

    /// Один раз пробуем переподключиться с того же места, иначе сообщаем об ошибке.
    private func recoverOrFail(message: String) {
        guard let t = currentTrack else { return }
        if retriedTrackID == t.id || RadioID.isRadio(t) == false && library?.url(for: t) != nil {
            // Локальный файл переподключать бессмысленно.
            handleFailure(message: message)
            return
        }
        retriedTrackID = t.id
        let position = clock.currentTime
        loadCurrent(autoplay: true)
        retriedTrackID = t.id
        if !isLive, position > 1 { seek(to: position) }
    }

    /// Если данные не пришли за 15 секунд, переподключаемся или сообщаем об ошибке.
    private func watchStall(message: String) {
        stallTask?.cancel()
        let id = currentTrack?.id
        stallTask = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: 15_000_000_000)
            guard let self, !Task.isCancelled, self.currentTrack?.id == id,
                  self.isPlaying, self.player.timeControlStatus != .playing else { return }
            self.recoverOrFail(message: message)
        }
    }

    private func loadArtwork(for track: Track, localURL: URL?) {
        let isRadio = RadioID.isRadio(track)
        // При быстром листании прошлая загрузка отменяется.
        artworkTask?.cancel()
        artworkTask = Task {
            let img: UIImage?
            if let localURL {
                img = await ArtworkLoader.shared.image(for: track, url: localURL, maxSize: 900)
            } else if isRadio {
                if let station = RadioCatalog.shared.info(for: track) {
                    img = await StationArt.cover(for: station, side: 900)
                } else {
                    img = nil
                }
            } else {
                img = nil
            }
            if !Task.isCancelled, !self.usesAppleMusic, self.currentTrack?.id == track.id {
                self.artwork = img
                self.updateNowPlaying()
            }
        }
    }

    // MARK: Бесшовный переход и плавное затухание

    private func upcomingIndex() -> Int? {
        guard let i = currentIndex, repeatMode != .one, !isLive else { return nil }
        if i + 1 < queue.count { return i + 1 }
        if repeatMode == .all, queue.count > 1 { return 0 }
        return nil
    }

    /// Заранее загружает следующий трек во второй плеер.
    private func prepareNext() {
        guard prepared == nil, !fading, let ni = upcomingIndex() else { return }
        let t = queue[ni]
        guard !RadioID.isRadio(t), let src = source(for: t) else { return }
        standby.replaceCurrentItem(with: AVPlayerItem(url: src.url))
        standby.volume = 0
        standby.pause()
        prepared = (ni, t.id)
        installBoundary()
    }

    /// Без затухания следующий трек стартует за 60 мс до конца текущего,
    /// а не после события «трек закончился» — так не слышно паузы.
    private func installBoundary() {
        removeBoundary()
        let d = clock.duration
        guard crossfade == 0, d > 2 else { return }
        let time = CMTime(seconds: d - 0.06, preferredTimescale: 600)
        boundaryObserver = player.addBoundaryTimeObserver(forTimes: [NSValue(time: time)], queue: .main) { [weak self] in
            MainActor.assumeIsolated {
                guard let self, self.isPlaying, !self.fading else { return }
                _ = self.transitionToPrepared(fade: 0)
            }
        }
        boundaryOwner = player
    }

    private func removeBoundary() {
        if let b = boundaryObserver { boundaryOwner?.removeTimeObserver(b) }
        boundaryObserver = nil
        boundaryOwner = nil
    }

    private func cancelPrepared() {
        removeBoundary()
        guard prepared != nil else { return }
        prepared = nil
        if !fading {
            standby.pause()
            standby.replaceCurrentItem(with: nil)
        }
    }

    /// Переключается на заранее загруженный трек; при fade > 0 с плавным затуханием.
    private func transitionToPrepared(fade: Double) -> Bool {
        guard let p = prepared, queue.indices.contains(p.index), queue[p.index].id == p.trackID,
              standby.currentItem != nil else {
            cancelPrepared()
            return false
        }
        let track = queue[p.index]
        removeBoundary()
        stallTask?.cancel()
        retriedTrackID = nil
        let old = player
        player = standby
        standby = old
        prepared = nil
        installTimeObserver()

        currentIndex = p.index
        isLive = false
        liveTitle = nil
        playbackError = nil
        metadataOutput = nil
        MPRemoteCommandCenter.shared().changePlaybackPositionCommand.isEnabled = true
        if let item = player.currentItem { observe(item, track: track) }

        clock.currentTime = 0
        clock.duration = track.duration
        player.volume = fade > 0 ? 0 : 1
        activateSession()
        player.play()
        isPlaying = true
        artwork = nil
        updateNowPlaying()
        loadArtwork(for: track, localURL: library?.url(for: track))

        if fade > 0 {
            fading = true
            let incoming = player
            fadeTask = Task { @MainActor [weak self] in
                let steps = max(10, Int(fade * 20))
                for s in 1...steps {
                    try? await Task.sleep(nanoseconds: UInt64(fade / Double(steps) * 1_000_000_000))
                    if Task.isCancelled { return }
                    let k = Double(s) / Double(steps)
                    // Равномощная кривая: громкость не «проваливается» в середине.
                    incoming.volume = Float(sin(k * .pi / 2))
                    old.volume = Float(cos(k * .pi / 2))
                }
                self?.stopFade()
            }
        } else {
            // Старый трек дозвучивает последние миллисекунды и выключается.
            Task { @MainActor [weak self] in
                try? await Task.sleep(nanoseconds: 200_000_000)
                guard let self, self.standby === old, self.prepared == nil, !self.fading else { return }
                old.pause()
                old.replaceCurrentItem(with: nil)
            }
        }
        return true
    }

    /// Мгновенно завершает затухание: старый трек выключается, новый звучит в полную силу.
    private func stopFade() {
        fadeTask?.cancel()
        fadeTask = nil
        guard fading else { return }
        fading = false
        standby.pause()
        standby.replaceCurrentItem(with: nil)
        standby.volume = 1
        player.volume = 1
    }

    private func installTimeObserver() {
        if let o = timeObserver { timeObserverOwner?.removeTimeObserver(o) }
        timeObserver = player.addPeriodicTimeObserver(
            forInterval: CMTime(seconds: 0.5, preferredTimescale: 600),
            queue: .main
        ) { [weak self] time in
            // Колбэк уже приходит на главный поток, лишний переход не нужен.
            let seconds = time.seconds
            MainActor.assumeIsolated { self?.tick(seconds) }
        }
        timeObserverOwner = player

        // Если система остановила звук сама (отключили наушники, прервал звонок,
        // пропала сеть надолго), приложение и экран блокировки тоже показывают паузу.
        controlObserver = player.publisher(for: \.timeControlStatus)
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in
                MainActor.assumeIsolated {
                    guard let self, !self.usesAppleMusic else { return }
                    // Значение берём свежее: событие приходит с задержкой, и к этому моменту
                    // плеер мог уже запуститься (например, при переходе на следующий трек).
                    let status = self.player.timeControlStatus
                    if status == .playing {
                        // Звук реально пошёл (после загрузки или буферизации):
                        // передаём экрану блокировки точное время, и полоса начинает двигаться.
                        let t = self.player.currentTime().seconds
                        if t.isFinite { self.clock.currentTime = t }
                        self.updateNowPlaying()
                        return
                    }
                    if status == .waitingToPlayAtSpecifiedRate {
                        // Пока буферизуется, полоса на экране блокировки стоит, а не убегает вперёд.
                        self.updateNowPlaying()
                        return
                    }
                    guard status == .paused, self.isPlaying, !self.fading else { return }
                    // Конец трека обрабатывается отдельно (следующий трек / повтор).
                    if let item = self.player.currentItem,
                       item.duration.seconds.isFinite,
                       item.currentTime().seconds >= item.duration.seconds - 0.5 { return }
                    self.isPlaying = false
                    self.updateNowPlaying()
                }
            }
    }

    // MARK: Внутреннее

    private func setLiveTitle(_ title: String) {
        liveTitle = title
        updateNowPlaying()
    }

    private func handleFailure(message: String) {
        stopFade()
        player.pause()
        isPlaying = false
        playbackError = message
        updateNowPlaying()
    }

    private func trackEnded() {
        if isLive {
            handleFailure(message: "Станция прервала трансляцию. Попробуйте ещё раз или выберите другую.")
            return
        }
        if repeatMode == .one {
            seek(to: 0)
            resume()
            return
        }
        // Следующий трек уже загружен: включаем его без паузы.
        if transitionToPrepared(fade: 0) { return }
        next()
    }

    private func tick(_ seconds: Double) {
        guard !usesAppleMusic, seconds.isFinite else { return }
        clock.currentTime = seconds
        guard !isLive else { return }
        if let d = player.currentItem?.duration.seconds, d.isFinite, d > 0, abs(d - clock.duration) > 1 {
            clock.duration = d
            // Уточнённая длина сразу уходит на экран блокировки.
            updateNowPlaying()
        }
        guard isPlaying, !fading else { return }
        // Раз в 15 секунд сверяем время на экране блокировки с реальным.
        if Int(seconds * 2) % 30 == 0 { updateNowPlaying() }
        let d = clock.duration
        guard d > 0 else { return }
        let remaining = d - seconds
        let fade = crossfade
        if remaining < fade + 12 { prepareNext() }
        if fade > 0, d > fade * 2 + 5, remaining <= fade, remaining > 0.5 {
            _ = transitionToPrepared(fade: remaining)
        }
    }

    /// При запуске только выбирается режим «музыка»; сессия включается при первом воспроизведении,
    /// чтобы открытие приложения не глушило чужой звук.
    private func configureAudioSession() {
        try? AVAudioSession.sharedInstance().setCategory(.playback, mode: .default)
    }

    private func activateSession() {
        guard !sessionActive else { return }
        sessionActive = (try? AVAudioSession.sharedInstance().setActive(true)) != nil
    }

    /// Наушники или AirPods отключили: ставим паузу, как Apple Music.
    private func observeRouteChanges() {
        NotificationCenter.default.addObserver(
            forName: AVAudioSession.routeChangeNotification, object: nil, queue: .main
        ) { [weak self] note in
            guard let raw = note.userInfo?[AVAudioSessionRouteChangeReasonKey] as? UInt,
                  AVAudioSession.RouteChangeReason(rawValue: raw) == .oldDeviceUnavailable else { return }
            Task { @MainActor in
                guard let self, !self.usesAppleMusic, self.isPlaying else { return }
                self.pause()
            }
        }
    }

    /// Редкий сбой аудиосистемы iOS: пересоздаём плееры и сессию, трек остаётся на паузе.
    private func observeMediaReset() {
        NotificationCenter.default.addObserver(
            forName: AVAudioSession.mediaServicesWereResetNotification, object: nil, queue: .main
        ) { [weak self] _ in
            Task { @MainActor in
                guard let self else { return }
                self.stopFade()
                self.removeBoundary()
                self.prepared = nil
                self.player = AVPlayer()
                self.standby = AVPlayer()
                self.sessionActive = false
                self.configureAudioSession()
                self.installTimeObserver()
                guard !self.usesAppleMusic else { return }
                self.isPlaying = false
                if self.currentTrack != nil { self.loadCurrent(autoplay: false) }
            }
        }
    }

    private func observeInterruptions() {
        NotificationCenter.default.addObserver(
            forName: AVAudioSession.interruptionNotification, object: nil, queue: .main
        ) { [weak self] note in
            guard let raw = note.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt,
                  let type = AVAudioSession.InterruptionType(rawValue: raw) else { return }
            let optRaw = note.userInfo?[AVAudioSessionInterruptionOptionKey] as? UInt ?? 0
            Task { @MainActor in
                guard let self, !self.usesAppleMusic else { return }
                if type == .began {
                    self.stopFade()
                    self.player.pause()
                    self.isPlaying = false
                    self.sessionActive = false
                    self.updateNowPlaying()
                } else if AVAudioSession.InterruptionOptions(rawValue: optRaw).contains(.shouldResume) {
                    self.resume()
                }
            }
        }
    }

    private func setupRemoteCommands() {
        let c = MPRemoteCommandCenter.shared()
        addRemoteTarget(c.playCommand) { [weak self] _ in
            Task { @MainActor in
                guard let self, !self.usesAppleMusic else { return }
                self.resume()
            }
            return .success
        }
        addRemoteTarget(c.pauseCommand) { [weak self] _ in
            Task { @MainActor in
                guard let self, !self.usesAppleMusic else { return }
                self.pause()
            }
            return .success
        }
        addRemoteTarget(c.togglePlayPauseCommand) { [weak self] _ in
            Task { @MainActor in
                guard let self, !self.usesAppleMusic else { return }
                self.togglePlayPause()
            }
            return .success
        }
        addRemoteTarget(c.nextTrackCommand) { [weak self] _ in
            Task { @MainActor in
                guard let self, !self.usesAppleMusic else { return }
                self.next()
            }
            return .success
        }
        addRemoteTarget(c.previousTrackCommand) { [weak self] _ in
            Task { @MainActor in
                guard let self, !self.usesAppleMusic else { return }
                self.previous()
            }
            return .success
        }
        addRemoteTarget(c.changePlaybackPositionCommand) { [weak self] event in
            guard let e = event as? MPChangePlaybackPositionCommandEvent else { return .commandFailed }
            let t = e.positionTime
            Task { @MainActor in
                guard let self, !self.usesAppleMusic else { return }
                self.seek(to: t)
            }
            return .success
        }
    }

    private func addRemoteTarget(_ command: MPRemoteCommand,
                                 handler: @escaping (MPRemoteCommandEvent) -> MPRemoteCommandHandlerStatus) {
        remoteTargets.append((command, command.addTarget(handler: handler)))
    }

    private func removeRemoteTargets() {
        for (command, target) in remoteTargets { command.removeTarget(target) }
        remoteTargets.removeAll()
    }

    nonisolated private static func makeArtwork(_ image: UIImage) -> MPMediaItemArtwork {
        MPMediaItemArtwork(boundsSize: image.size) { _ in image }
    }

    private func updateNowPlaying() {
        guard !usesAppleMusic else { return }
        guard let t = currentTrack else {
            MPNowPlayingInfoCenter.default().nowPlayingInfo = nil
            return
        }
        // Скорость 1 только когда звук реально идёт: экран блокировки сам двигает полосу от этой точки.
        let rate = isPlaying && player.timeControlStatus == .playing ? 1.0 : 0.0
        var info: [String: Any]
        if isLive {
            info = [
                MPMediaItemPropertyTitle: displayTitle,
                MPMediaItemPropertyArtist: displaySubtitle,
                MPMediaItemPropertyAlbumTitle: t.title,
                MPNowPlayingInfoPropertyIsLiveStream: true,
                MPNowPlayingInfoPropertyPlaybackRate: rate,
                MPNowPlayingInfoPropertyDefaultPlaybackRate: 1.0
            ]
        } else {
            info = [
                MPMediaItemPropertyTitle: t.title,
                MPMediaItemPropertyArtist: t.artist,
                MPMediaItemPropertyAlbumTitle: t.album,
                MPNowPlayingInfoPropertyElapsedPlaybackTime: clock.currentTime,
                MPNowPlayingInfoPropertyPlaybackRate: rate,
                MPNowPlayingInfoPropertyDefaultPlaybackRate: 1.0
            ]
            // Длину передаём только когда она известна, иначе экран показывает «0:00 из 0:00».
            if clock.duration > 0 {
                info[MPMediaItemPropertyPlaybackDuration] = clock.duration
            }
        }
        if let art = lockScreenArtwork {
            info[MPMediaItemPropertyArtwork] = art
        }
        MPNowPlayingInfoCenter.default().nowPlayingInfo = info
    }
}
