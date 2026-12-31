import Foundation
import SwiftUI
import AVFoundation
import MediaPlayer
import UIKit
import Combine

enum RepeatMode: String, Codable { case off, all, one }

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
            if player.isLive {
                Button("Повторить") { player.resume() }
            }
            Button("OK", role: .cancel) {}
        } message: {
            Text(player.playbackError ?? "")
        }
    }
}

extension View {
    func playbackErrorAlert() -> some View { modifier(PlaybackErrorAlert()) }
}

/// Local playback settings (zero crossfade means no overlap).
enum PlaybackSettings {
    static let crossfadeKey = "crossfadeSeconds"
    static let replayGainKey = "localReplayGain"
    static let eqEnabledKey = "localEQEnabled"
    static let eqLowKey = "localEQLowDB"
    static let eqMidKey = "localEQMidDB"
    static let eqHighKey = "localEQHighDB"
}

private struct SavedLocalPlayback: Codable {
    let version: Int
    let entries: PlaybackEntries<Track>
    let index: Int
    let position: Double
    let shuffle: Bool
    let repeatMode: RepeatMode

    static var file: URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("playback-state-v1.json")
    }

    static func read() -> Self? {
        let file = Self.file
        guard let size = try? file.resourceValues(forKeys: [.fileSizeKey]).fileSize,
              size <= 8_388_608,
              let data = try? Data(contentsOf: file),
              let saved = try? JSONDecoder().decode(Self.self, from: data),
              saved.version == 1, saved.entries.isValid(selected: saved.index),
              saved.position.isFinite, saved.position >= 0 else { return nil }
        return saved
    }
}

/// Serialize writes off the main actor. An older asynchronous save cannot overwrite a newer one.
private actor PlaybackSnapshotWriter {
    static let shared = PlaybackSnapshotWriter()
    private var latest: UInt64 = 0

    func save(_ snapshot: SavedLocalPlayback, generation: UInt64) {
        guard generation > latest else { return }
        latest = generation
        let file = SavedLocalPlayback.file
        guard let data = try? JSONEncoder().encode(snapshot), data.count <= 8_388_608 else { return }
        do {
            try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
            try data.write(to: file, options: .atomic)
        } catch { /* Keep the last successfully saved snapshot. */ }
    }
}

/// Читает название песни, которое радиостанция передаёт в потоке (ICY).
final class LiveMetadataReader: NSObject, AVPlayerItemMetadataOutputPushDelegate, @unchecked Sendable {
    let onTitle: (String) -> Void

    init(onTitle: @escaping (String) -> Void) {
        self.onTitle = onTitle
    }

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
                if !t.isEmpty { await MainActor.run { reader.onTitle(t) } }
            }
        }
    }
}

@MainActor
final class PlayerStore: ObservableObject {
    @Published private(set) var queue: [Track] = [] { didSet { syncStatus() } }
    @Published private(set) var currentIndex: Int? { didSet { syncStatus() } }
    @Published private(set) var isPlaying = false { didSet { syncStatus() } }
    /// Real decoder output, distinct from a request waiting for buffering.
    @Published private(set) var isActuallyPlaying = false { didSet { if isLive { syncStatus() } } }
    @Published private(set) var artwork: UIImage? {
        // Картинка для экрана блокировки создаётся один раз на обложку, а не при каждой паузе.
        didSet { lockScreenArtwork = artwork.map { Self.makeArtwork($0) } }
    }
    private var lockScreenArtwork: MPMediaItemArtwork?
    private var artworkTask: Task<Void, Never>?
    @Published private(set) var shuffleOn = false
    @Published var repeatMode: RepeatMode = .off {
        didSet { cancelPrepared(); persistQueue() }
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
    private var musicExpectedID: MPMediaEntityPersistentID?
    private var preparingMusic = false
    @Published private(set) var isStartingAppleMusic = false
    private var remoteTargets: [(MPRemoteCommand, Any)] = []

    // Два плеера: пока играет основной, следующий трек заранее загружается во второй.
    // Так переход идёт без паузы или с плавным затуханием.
    private var player = AVPlayer()
    private var standby = AVPlayer()
    private var prepared: (index: Int, trackID: String)?
    private var standbyStatusObserver: AnyCancellable?
    private var standbyPrerolled = false
    private var fading = false
    private var fadeTask: Task<Void, Never>?

    private weak var library: LibraryStore?
    private var entries = PlaybackEntries<Track>()
    private var listening = ListeningSession()
    private var intent = PlaybackIntent()
    private var pendingSeek: UUID?
    private var loadedItemURL: URL?
    private var lastSavedPosition: Double = 0
    private var snapshotGeneration: UInt64 = 0
    private var snapshotRestored = false
    private var restoringSnapshot = false
    private var gain: Float = 1
    private var standbyGain: Float = 1
    private var gainTask: Task<Void, Never>?
    private var standbyGainTask: Task<Void, Never>?
    private var timeObserver: Any?
    private weak var timeObserverOwner: AVPlayer?
    private var endObserver: NSObjectProtocol?
    private var statusObserver: AnyCancellable?
    /// Следит, играет ли плеер на самом деле (наушники отключили, сеть пропала).
    private var controlObserver: AnyCancellable?
    private var failObserver: NSObjectProtocol?
    private var stallObserver: NSObjectProtocol?
    private var stallTask: Task<Void, Never>?
    private var radioRetryBudget = RadioRetryBudget()
    private var radioRetryTask: Task<Void, Never>?
    private var radioRetryGeneration = UUID()
    private var recordedRadioID: String?
    private var sessionActive = false
    private var metadataReader: LiveMetadataReader?
    private var metadataOutput: AVPlayerItemMetadataOutput?

    var currentTrack: Track? {
        if usesAppleMusic { return appleMusicTrack }
        guard let i = currentIndex, queue.indices.contains(i) else { return nil }
        return queue[i]
    }

    private var crossfade: Double {
        let value = UserDefaults.standard.double(forKey: PlaybackSettings.crossfadeKey)
        return value.isFinite ? min(max(0, value), 12) : 0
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
    }

    func attach(_ library: LibraryStore) {
        self.library = library
        guard !snapshotRestored else { return }
        snapshotRestored = true
        restoreQueue()
    }

    private func restoreQueue() {
        guard currentTrack == nil, !usesAppleMusic, let saved = SavedLocalPlayback.read() else { return }
        restoringSnapshot = true
        entries = saved.entries
        queue = entries.items
        currentIndex = saved.index
        shuffleOn = saved.shuffle
        repeatMode = saved.repeatMode
        loadCurrent(autoplay: false, position: saved.position, reportMissing: false)
        restoringSnapshot = false
        lastSavedPosition = clock.currentTime
    }

    /// Persist local/radio queue separately from the system-managed Apple Music queue.
    func persistQueue(force: Bool = false) {
        guard !restoringSnapshot, (force || !usesAppleMusic),
              let index = currentIndex, entries.isValid(selected: index) else { return }
        let position = isLive ? 0 : (PlaybackPosition.clamp(clock.currentTime, duration: clock.duration) ?? 0)
        let saved = SavedLocalPlayback(version: 1, entries: entries, index: index,
                                       position: position, shuffle: shuffleOn, repeatMode: repeatMode)
        lastSavedPosition = position
        snapshotGeneration &+= 1
        let generation = snapshotGeneration
        Task { await PlaybackSnapshotWriter.shared.save(saved, generation: generation) }
    }

    private func syncStatus() {
        PlaybackStatus.shared.update(id: currentTrack?.id, playing: isLive ? isActuallyPlaying : isPlaying)
    }

    // MARK: Управление

    func play(_ tracks: [Track], startAt index: Int) {
        guard tracks.indices.contains(index) else { return }
        selectPlaybackSource(.avPlayer)
        stopCurrentItem()
        currentIndex = entries.reset(tracks, selected: index, shuffled: shuffleOn)
        queue = entries.items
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
        guard let index = currentIndex else { return }
        let newIndex = entries.setShuffle(shuffleOn, selected: index)
        queue = entries.items
        currentIndex = newIndex
        persistQueue()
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
            waitForAppleMusicStart(expectedID: systemPlayer.nowPlayingItem?.persistentID)
            systemPlayer.play()
            syncAppleMusic()
            return
        }
        // Прямой эфир после паузы переподключаем: старый буфер устарел.
        if isLive || player.currentItem == nil || player.currentItem?.status == .failed {
            let position = isLive ? 0 : clock.currentTime
            loadCurrent(autoplay: true, position: position)
            return
        }
        playbackError = nil
        intent.play()
        startCurrentPlayback()
        persistQueue()
    }

    func pause() {
        listening.pause()
        ListeningStatsStore.shared.flush()
        if usesAppleMusic {
            cancelAppleMusicStart()
            systemPlayer?.pause()
            isPlaying = false
            isActuallyPlaying = false
            return
        }
        intent.pause()
        cancelRadioRetry()
        cancelStallTimer()
        stopFade()
        player.pause()
        isPlaying = false
        isActuallyPlaying = false
        updateNowPlaying()
        persistQueue()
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

    /// A UI drag owns this specific item (not merely the displayed title).
    var seekInteractionID: String? {
        guard !isLive, let track = currentTrack else { return nil }
        if usesAppleMusic {
            guard !preparingMusic, let systemPlayer, let item = systemPlayer.nowPlayingItem else { return nil }
            return "apple|\(musicRequestID)|\(item.persistentID)|\(systemPlayer.indexOfNowPlayingItem)|\(track.id)"
        }
        guard let item = player.currentItem, item.status != .failed else { return nil }
        return "local|\(ObjectIdentifier(item))|\(currentIndex ?? -1)|\(track.id)"
    }

    func seek(to seconds: Double) {
        listening.pause()
        guard seconds.isFinite, !isLive else { return }
        if usesAppleMusic {
            guard let systemPlayer, !preparingMusic, clock.duration > 0 else { return }
            let position = min(max(0, seconds), clock.duration)
            systemPlayer.currentPlaybackTime = position
            clock.currentTime = position
            return
        }
        guard let t = PlaybackPosition.clamp(seconds, duration: clock.duration),
              player.currentItem != nil else { return }
        stopFade()
        seekCurrent(to: t)
        persistQueue()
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

        waitForAppleMusicStart(expectedID: request.startItem.persistentID)
        let requestID = musicRequestID
        preparingMusic = true
        isPlaying = false
        isActuallyPlaying = false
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
                    // A late system queue preparation must not start a different song.
                    if let expected = self.musicExpectedID, let actual = self.systemPlayer?.nowPlayingItem?.persistentID,
                       actual != expected {
                        self.failAppleMusicStart()
                        return
                    }
                    self.systemPlayer?.play()
                    self.syncAppleMusic()
                }
            }
        }
    }

    private func waitForAppleMusicStart(expectedID: MPMediaEntityPersistentID?) {
        cancelAppleMusicStart()
        musicExpectedID = expectedID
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

        let item = systemPlayer.nowPlayingItem
        if let expected = musicExpectedID {
            guard let item else { return }
            if item.persistentID != expected {
                if systemPlayer.playbackState == .playing { failAppleMusicStart() }
                return
            }
        }
        if let item {
            showAppleMusicItem(item)
        } else if !isStartingAppleMusic && systemPlayer.playbackState != .playing {
            appleMusicTrack = nil
            artwork = nil
            clock.duration = 0
            clock.currentTime = 0
            syncStatus()
        }

        let position = systemPlayer.currentPlaybackTime
        if position.isFinite, position >= 0 {
            let elapsed = clock.duration > 0 ? min(position, clock.duration) : position
            if clock.currentTime != elapsed { clock.currentTime = elapsed }
        }
        let playing = systemPlayer.playbackState == .playing
        if isPlaying != playing { isPlaying = playing }
        if isActuallyPlaying != playing { isActuallyPlaying = playing }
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
        musicExpectedID = nil
        preparingMusic = false
        musicStartTimeout?.cancel()
        musicStartTimeout = nil
        if isStartingAppleMusic { isStartingAppleMusic = false }
    }

    private func failAppleMusicStart() {
        cancelAppleMusicStart()
        systemPlayer?.stop()
        isPlaying = false
        isActuallyPlaying = false
        playbackError = "Не удалось запустить Apple Music. Проверьте подключение и доступность песни, затем попробуйте снова."
    }

    private func selectPlaybackSource(_ source: PlaybackSource) {
        guard let previous = playbackSource.switchTo(source) else { return }
        switch previous {
        case .avPlayer:
            persistQueue(force: true)
            stopCurrentItem()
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
        entries = PlaybackEntries<Track>()
        currentIndex = nil
        isPlaying = false
        isActuallyPlaying = false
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
        guard let index = currentIndex else { return }
        entries.moveUpcoming(current: index, offsets: source, destination: destination, shuffled: shuffleOn)
        queue = entries.items
        cancelPrepared()
        persistQueue()
    }

    func removeUpcoming(at offset: Int) {
        guard !usesAppleMusic else { return }
        let index = (currentIndex ?? -1) + 1 + offset
        guard queue.indices.contains(index), index != currentIndex else { return }
        entries.remove(at: index)
        queue = entries.items
        cancelPrepared()
        persistQueue()
    }

    /// Ставит треки сразу после текущего.
    func playNext(_ tracks: [Track]) {
        guard !tracks.isEmpty else { return }
        guard !usesAppleMusic, let i = currentIndex, !queue.isEmpty else {
            play(tracks, startAt: 0)
            return
        }
        entries.insert(tracks, after: i)
        queue = entries.items
        cancelPrepared()
        persistQueue()
        Haptics.tap()
    }

    /// Добавляет треки в конец очереди.
    func addToQueue(_ tracks: [Track]) {
        guard !tracks.isEmpty else { return }
        guard !usesAppleMusic, currentIndex != nil, !queue.isEmpty else {
            play(tracks, startAt: 0)
            return
        }
        entries.append(tracks)
        queue = entries.items
        cancelPrepared()
        persistQueue()
        Haptics.tap()
    }

    // MARK: Источник трека

    private func source(for track: Track) -> (url: URL, localURL: URL?)? {
        if RadioID.isRadio(track) {
            _ = RadioLibrary.shared  // register saved stations before resolving a restored queue
            guard let s = RadioCatalog.shared.info(for: track), let u = RadioRules.streamURL(s.streamURL) else { return nil }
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

    /// Release every engine item before displaying or loading another track.
    private func stopCurrentItem() {
        listening.pause()
        ListeningStatsStore.shared.flush()
        intent.pause()
        pendingSeek = nil
        cancelRadioRetry()
        cancelStallTimer()
        artworkTask?.cancel()
        gainTask?.cancel()
        stopFade()
        cancelPrepared()
        clearItemObservers()
        player.pause()
        player.currentItem?.cancelPendingSeeks()
        player.replaceCurrentItem(with: nil)
        metadataReader = nil
        metadataOutput = nil
        loadedItemURL = nil
        gain = 1
        player.volume = 1
        isPlaying = false
        isActuallyPlaying = false
    }

    private func loadCurrent(autoplay: Bool, position: Double = 0, retrying: Bool = false,
                             reportMissing: Bool = true) {
        guard !usesAppleMusic else { return }
        stopCurrentItem()
        if !retrying { radioRetryBudget.reset(); recordedRadioID = nil; listening.begin() }
        artwork = nil
        liveTitle = nil
        playbackError = nil
        isLive = false
        clock.currentTime = 0
        clock.duration = 0
        guard let track = currentTrack else {
            updateNowPlaying()
            return
        }
        let isRadio = RadioID.isRadio(track)
        isLive = isRadio
        clock.duration = track.duration.isFinite ? max(0, track.duration) : 0
        let restoredPosition = isRadio ? 0 : (PlaybackPosition.clamp(position, duration: clock.duration) ?? 0)
        clock.currentTime = restoredPosition
        MPRemoteCommandCenter.shared().changePlaybackPositionCommand.isEnabled = !isRadio
        guard let src = source(for: track) else {
            if isRadio && autoplay {
                intent.play()
                isPlaying = true
                recoverOrFail(message: failMessage(for: track))
            } else if reportMissing {
                playbackError = failMessage(for: track)
            }
            updateNowPlaying()
            persistQueue()
            return
        }

        let item = AVPlayerItem(url: src.url)
        if src.localURL != nil { LocalAudioEqualizer.install(on: item) }
        if isRadio {
            let out = AVPlayerItemMetadataOutput(identifiers: nil)
            let reader = LiveMetadataReader { [weak self, weak item] title in
                Task { @MainActor in
                    guard let self, self.isCurrentAVItem(item) else { return }
                    self.setLiveTitle(title)
                }
            }
            out.setDelegate(reader, queue: .main)
            item.add(out)
            metadataReader = reader
            metadataOutput = out
        }

        loadedItemURL = src.url
        player.replaceCurrentItem(with: item)
        observe(item, track: track)
        installTimeObserver()
        if let localURL = src.localURL { loadGain(for: item, url: localURL) }
        if autoplay { intent.play(); isPlaying = true }
        if restoredPosition > 0 {
            seekCurrent(to: restoredPosition)
        } else if autoplay {
            startCurrentPlayback()
        }
        updateNowPlaying()
        loadArtwork(for: track, localURL: src.localURL)
        persistQueue()
    }

    private func clearItemObservers() {
        if let o = endObserver { NotificationCenter.default.removeObserver(o) }
        if let o = failObserver { NotificationCenter.default.removeObserver(o) }
        if let o = stallObserver { NotificationCenter.default.removeObserver(o) }
        endObserver = nil
        failObserver = nil
        stallObserver = nil
        statusObserver = nil
        controlObserver = nil
        if let token = timeObserver { timeObserverOwner?.removeTimeObserver(token) }
        timeObserver = nil
        timeObserverOwner = nil
    }

    private func startCurrentPlayback() {
        guard intent.requested, !usesAppleMusic, player.currentItem != nil else { return }
        isPlaying = true
        guard pendingSeek == nil else { watchStall(message: "Не удалось восстановить позицию трека."); return }
        guard activateSession() else {
            handleFailure(message: "Аудиосистема сейчас недоступна. Попробуйте ещё раз.")
            return
        }
        player.volume = gain
        player.play()
        watchStall(message: currentTrack.map { failMessage(for: $0) } ?? "Не удалось воспроизвести.")
        updateNowPlaying()
    }

    private func seekCurrent(to position: Double) {
        guard let item = player.currentItem else { return }
        let request = UUID()
        pendingSeek = request
        item.cancelPendingSeeks()
        clock.currentTime = position
        updateNowPlaying()
        player.seek(to: CMTime(seconds: position, preferredTimescale: 600),
                    toleranceBefore: .zero, toleranceAfter: .zero) { [weak self, weak item] finished in
            Task { @MainActor in
                guard let self, self.isCurrentAVItem(item), self.pendingSeek == request else { return }
                self.pendingSeek = nil
                let current = self.player.currentTime().seconds
                if current.isFinite { self.clock.currentTime = max(0, current) }
                if !finished {
                    if self.intent.requested { self.handleFailure(message: "Не удалось восстановить позицию трека.") }
                } else if self.intent.requested && self.player.timeControlStatus != .playing {
                    self.startCurrentPlayback()
                }
                if self.player.timeControlStatus == .playing { self.cancelStallTimer() }
                self.updateNowPlaying()
                self.persistQueue()
            }
        }
        if intent.requested { watchStall(message: "Не удалось восстановить позицию трека.") }
    }

    private func observe(_ item: AVPlayerItem, track: Track) {
        let message = failMessage(for: track)
        statusObserver = item.publisher(for: \.status)
            .receive(on: DispatchQueue.main)
            .sink { [weak self, weak item] status in
                guard status == .failed else { return }
                Task { @MainActor in
                    guard let self, self.isCurrentAVItem(item) else { return }
                    self.recoverOrFail(message: message)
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

    /// Retry a radio stream at most three times for one playback request.
    /// The catalog lookup refreshes a stale URL by public UUID only, never by private URL.
    private func recoverOrFail(message: String) {
        guard intent.requested, let track = currentTrack else { return }
        guard RadioID.isRadio(track) else { handleFailure(message: message); return }
        guard radioRetryTask == nil else { return }
        guard let delay = radioRetryBudget.nextDelay() else {
            handleFailure(message: "Эфир недоступен после нескольких попыток. Нажмите «Повторить» или выберите другую станцию.")
            return
        }
        let generation = UUID()
        radioRetryGeneration = generation
        let trackID = track.id
        cancelStallTimer()
        liveTitle = nil
        isActuallyPlaying = false
        radioRetryTask = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: delay * 1_000_000_000)
            guard let self, self.radioRequestIsCurrent(generation, trackID: trackID) else { return }
            let uuid = String(trackID.dropFirst(RadioID.prefix.count))
            // A broken/offline catalog must not prevent reuse of the last known stream.
            if let updated = try? await RadioAPI.refresh(id: uuid) {
                guard self.radioRequestIsCurrent(generation, trackID: trackID) else { return }
                RadioCatalog.shared.register([updated], authoritative: true)
                RadioLibrary.shared.refresh([updated])
            }
            guard self.radioRequestIsCurrent(generation, trackID: trackID) else { return }
            self.radioRetryTask = nil
            self.loadCurrent(autoplay: true, retrying: true)
        }
        player.pause()
        updateNowPlaying()
    }

    private func radioRequestIsCurrent(_ generation: UUID, trackID: String) -> Bool {
        !Task.isCancelled && !usesAppleMusic && intent.requested &&
        radioRetryGeneration == generation && currentTrack?.id == trackID
    }

    private func cancelRadioRetry() {
        radioRetryGeneration = UUID()
        radioRetryTask?.cancel()
        radioRetryTask = nil
    }

    /// Если данные не пришли за 15 секунд, переподключаемся или сообщаем об ошибке.
    private func cancelStallTimer() {
        stallTask?.cancel()
        stallTask = nil
    }

    private func watchStall(message: String) {
        guard stallTask == nil, radioRetryTask == nil else { return }
        let item = player.currentItem
        stallTask = Task { @MainActor [weak self, weak item] in
            try? await Task.sleep(nanoseconds: 15_000_000_000)
            guard let self, !Task.isCancelled, self.isCurrentAVItem(item),
                  self.intent.requested else { return }
            self.stallTask = nil
            guard self.player.timeControlStatus != .playing || self.pendingSeek != nil else { return }
            self.recoverOrFail(message: message)
        }
    }

    /// Local files only; streaming and the system Music player never use these gains.
    private func loadGain(for item: AVPlayerItem, url: URL) {
        gainTask?.cancel()
        guard UserDefaults.standard.bool(forKey: PlaybackSettings.replayGainKey) else { return }
        gainTask = Task { @MainActor [weak self, weak item] in
            let value = await Task.detached(priority: .utility) { LocalReplayGain.read(from: url) }.value
            guard let self, !Task.isCancelled, self.isCurrentAVItem(item) else { return }
            self.gain = value
            if !self.fading { self.player.volume = value }
        }
    }

    private func loadStandbyGain(for item: AVPlayerItem, url: URL) {
        standbyGainTask?.cancel()
        guard UserDefaults.standard.bool(forKey: PlaybackSettings.replayGainKey) else { return }
        standbyGainTask = Task { @MainActor [weak self, weak item] in
            let value = await Task.detached(priority: .utility) { LocalReplayGain.read(from: url) }.value
            guard let self, let item, !Task.isCancelled, self.standby.currentItem === item,
                  self.prepared != nil else { return }
            self.standbyGain = value
        }
    }

    private func loadArtwork(for track: Track, localURL: URL?) {
        let isRadio = RadioID.isRadio(track)
        let item = player.currentItem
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
            if !Task.isCancelled, self.isCurrentAVItem(item) && self.currentTrack?.id == track.id {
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

    /// Preload only; a non-crossfade transition never starts before the actual end notification.
    private func prepareNext() {
        guard prepared == nil, !fading, let ni = upcomingIndex() else { return }
        let t = queue[ni]
        guard !RadioID.isRadio(t), let src = source(for: t) else { return }
        let item = AVPlayerItem(url: src.url)
        if src.localURL != nil { LocalAudioEqualizer.install(on: item) }
        standby.replaceCurrentItem(with: item)
        standby.volume = 0
        standby.pause()
        standbyGain = 1
        standbyPrerolled = false
        prepared = (ni, t.id)
        let owner = standby
        standbyStatusObserver = item.publisher(for: \.status)
            .receive(on: DispatchQueue.main)
            .sink { [weak self, weak owner, weak item] status in
                guard status == .readyToPlay else { return }
                MainActor.assumeIsolated {
                    guard let self, let owner, let item, self.standby === owner,
                          owner.currentItem === item, self.prepared != nil else { return }
                    owner.preroll(atRate: 1) { [weak self, weak owner, weak item] complete in
                        Task { @MainActor in
                            guard let self, let owner, let item, self.standby === owner,
                                  owner.currentItem === item, self.prepared != nil else { return }
                            self.standbyPrerolled = complete
                        }
                    }
                }
            }
        if let localURL = src.localURL { loadStandbyGain(for: item, url: localURL) }
    }

    func invalidatePreparedAudioSettings() {
        cancelPrepared()
    }

    private func cancelPrepared() {
        standbyGainTask?.cancel()
        standbyGainTask = nil
        standbyStatusObserver = nil
        standby.cancelPendingPrerolls()
        standbyPrerolled = false
        prepared = nil
        guard !fading else { return }
        standby.pause()
        standby.replaceCurrentItem(with: nil)
        standbyGain = 1
    }

    /// Переключается на заранее загруженный трек; при fade > 0 с плавным затуханием.
    private func transitionToPrepared(fade: Double) -> Bool {
        guard intent.requested, pendingSeek == nil, let p = prepared,
              queue.indices.contains(p.index), queue[p.index].id == p.trackID,
              p.index == upcomingIndex() else { cancelPrepared(); return false }
        // If still loading, keep the current track rather than crossfading into silence.
        guard let nextItem = standby.currentItem, nextItem.status == .readyToPlay,
              fade == 0 || standbyPrerolled || nextItem.isPlaybackLikelyToKeepUp else { return false }
        listening.begin()
        ListeningStatsStore.shared.flush()
        standbyStatusObserver = nil
        standby.cancelPendingPrerolls()
        standbyPrerolled = false
        let track = queue[p.index]
        cancelStallTimer()
        gainTask?.cancel()
        standbyGainTask?.cancel()
        clearItemObservers()
        radioRetryBudget.reset(); recordedRadioID = nil
        let old = player
        let oldGain = gain
        player = standby
        standby = old
        gain = standbyGain
        standbyGain = oldGain
        prepared = nil

        currentIndex = p.index
        isLive = false
        liveTitle = nil
        playbackError = nil
        metadataOutput = nil
        metadataReader = nil
        loadedItemURL = library?.url(for: track)
        MPRemoteCommandCenter.shared().changePlaybackPositionCommand.isEnabled = true
        observe(nextItem, track: track)
        installTimeObserver()
        if let localURL = loadedItemURL { loadGain(for: nextItem, url: localURL) }

        clock.currentTime = 0
        clock.duration = track.duration.isFinite ? max(0, track.duration) : 0
        isActuallyPlaying = false
        player.volume = fade > 0 ? 0 : gain
        guard activateSession() else {
            old.pause()
            old.replaceCurrentItem(with: nil)
            handleFailure(message: "Аудиосистема сейчас недоступна.")
            return true
        }
        player.play()
        isPlaying = true
        watchStall(message: failMessage(for: track))
        artwork = nil
        updateNowPlaying()
        loadArtwork(for: track, localURL: library?.url(for: track))
        persistQueue()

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
                    guard let self, self.player === incoming, self.standby === old else { return }
                    incoming.volume = self.gain * Float(sin(k * .pi / 2))
                    old.volume = oldGain * Float(cos(k * .pi / 2))
                }
                self?.stopFade()
            }
        } else {
            // The previous item has already ended. Do not overlap or trim its final samples.
            old.pause()
            old.replaceCurrentItem(with: nil)
            standbyGain = 1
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
        standbyGain = 1
        player.volume = gain
    }

    private func installTimeObserver() {
        if let o = timeObserver { timeObserverOwner?.removeTimeObserver(o) }
        guard let item = player.currentItem else { return }
        let owner = player
        timeObserver = owner.addPeriodicTimeObserver(
            forInterval: CMTime(seconds: 0.5, preferredTimescale: 600),
            queue: .main
        ) { [weak self, weak owner, weak item] time in
            let seconds = time.seconds
            MainActor.assumeIsolated {
                guard let self, self.player === owner, self.isCurrentAVItem(item) else { return }
                self.tick(seconds)
            }
        }
        timeObserverOwner = owner

        controlObserver = owner.publisher(for: \.timeControlStatus)
            .receive(on: DispatchQueue.main)
            .sink { [weak self, weak owner, weak item] _ in
                MainActor.assumeIsolated {
                    guard let self, self.player === owner, self.isCurrentAVItem(item) else { return }
                    let status = self.player.timeControlStatus
                    let actuallyPlaying = status == .playing && self.intent.requested && self.radioRetryTask == nil
                    if self.isActuallyPlaying != actuallyPlaying { self.isActuallyPlaying = actuallyPlaying }
                    if status == .playing {
                        guard self.intent.requested, self.radioRetryTask == nil else {
                            self.player.pause()
                            return
                        }
                        self.isPlaying = true
                        if actuallyPlaying, self.isLive, let track = self.currentTrack,
                           self.recordedRadioID != track.id,
                           let station = RadioCatalog.shared.info(for: track) {
                            self.recordedRadioID = track.id
                            RadioLibrary.shared.record(station)
                        }
                        if self.pendingSeek == nil { self.cancelStallTimer() }
                        let t = self.player.currentTime().seconds
                        if self.pendingSeek == nil, t.isFinite { self.clock.currentTime = max(0, t) }
                    } else if status == .waitingToPlayAtSpecifiedRate && self.intent.requested {
                        self.watchStall(message: self.currentTrack.map { self.failMessage(for: $0) } ?? "Нет данных для воспроизведения.")
                    } else if status == .paused && self.intent.requested && !self.fading {
                        // Do not clear the user's request before an interruption/end notification is handled.
                        if let currentItem = self.player.currentItem, currentItem.duration.seconds.isFinite,
                           currentItem.currentTime().seconds >= currentItem.duration.seconds - 0.1 { return }
                        self.watchStall(message: "Воспроизведение остановилось. Попробуйте ещё раз.")
                    }
                    self.updateNowPlaying()
                }
            }
    }

    // MARK: Внутреннее

    private func setLiveTitle(_ title: String) {
        guard isLive, radioRetryTask == nil else { return }
        liveTitle = String(title.prefix(512))
        updateNowPlaying()
    }

    private func handleFailure(message: String) {
        intent.pause()
        pendingSeek = nil
        cancelRadioRetry()
        cancelStallTimer()
        stopFade()
        cancelPrepared()
        player.currentItem?.cancelPendingSeeks()
        player.pause()
        isPlaying = false
        isActuallyPlaying = false
        playbackError = message
        updateNowPlaying()
        persistQueue()
    }

    private func trackEnded() {
        guard intent.requested, pendingSeek == nil else { return }
        if isLive {
            recoverOrFail(message: "Станция прервала трансляцию. Попробуйте ещё раз или выберите другую.")
            return
        }
        if repeatMode == .one {
            listening.begin()
            ListeningStatsStore.shared.flush()
            seek(to: 0)
            resume()
            return
        }
        // Следующий трек уже загружен: включаем его без паузы.
        if transitionToPrepared(fade: 0) { return }
        next()
    }

    private func tick(_ seconds: Double) {
        guard !usesAppleMusic, pendingSeek == nil, seconds.isFinite else { listening.pause(); return }
        if ListeningStatsStore.enabled, !isLive, let track = currentTrack,
           intent.requested, player.timeControlStatus == .playing, !RadioID.isRadio(track) {
            if let sample = listening.sample(trackID: track.id, uptime: ProcessInfo.processInfo.systemUptime,
                                             duration: clock.duration) {
                ListeningStatsStore.shared.record(id: track.id, seconds: sample.seconds, newPlay: sample.newPlay)
            }
        } else {
            if !ListeningStatsStore.enabled { listening.begin() } else { listening.pause() }
        }
        clock.currentTime = max(0, seconds)
        guard !isLive else { return }
        if abs(clock.currentTime - lastSavedPosition) >= 10 { persistQueue() }
        if let d = player.currentItem?.duration.seconds, d.isFinite, d > 0, abs(d - clock.duration) > 1 {
            clock.duration = d
            // Уточнённая длина сразу уходит на экран блокировки.
            updateNowPlaying()
        }
        guard intent.requested, player.timeControlStatus == .playing, !fading else { return }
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

    private func activateSession() -> Bool {
        guard !sessionActive else { return true }
        sessionActive = (try? AVAudioSession.sharedInstance().setActive(true)) != nil
        return sessionActive
    }

    /// Наушники или AirPods отключили: ставим паузу, как Apple Music.
    private func observeRouteChanges() {
        NotificationCenter.default.addObserver(
            forName: AVAudioSession.routeChangeNotification, object: nil, queue: .main
        ) { [weak self] note in
            guard let raw = note.userInfo?[AVAudioSessionRouteChangeReasonKey] as? UInt,
                  AVAudioSession.RouteChangeReason(rawValue: raw) == .oldDeviceUnavailable else { return }
            Task { @MainActor in
                guard let self, !self.usesAppleMusic else { return }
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
                let position = self.clock.currentTime
                self.stopCurrentItem()
                self.player = AVPlayer()
                self.standby = AVPlayer()
                self.sessionActive = false
                self.configureAudioSession()
                guard !self.usesAppleMusic else { self.syncAppleMusic(); return }
                if self.currentTrack != nil { self.loadCurrent(autoplay: false, position: position) }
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
                    self.listening.pause()
                    ListeningStatsStore.shared.flush()
                    self.intent.interruptionBegan()
                    self.cancelRadioRetry()
                    self.cancelStallTimer()
                    self.stopFade()
                    self.player.pause()
                    self.isPlaying = false
                    self.isActuallyPlaying = false
                    self.sessionActive = false
                    self.updateNowPlaying()
                    self.persistQueue()
                } else if self.intent.interruptionEnded(allowed:
                    AVAudioSession.InterruptionOptions(rawValue: optRaw).contains(.shouldResume)) {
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
