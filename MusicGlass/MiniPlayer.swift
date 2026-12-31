import SwiftUI
import AVKit

// MARK: - Мини-плеер

struct MiniPlayer: View {
    @ObservedObject var player: PlayerStore
    @Binding var showNowPlaying: Bool
    var zoomNS: Namespace.ID? = nil
    @Environment(\.tabViewBottomAccessoryPlacement) private var placement
    @State private var dragX: CGFloat = 0
    @State private var horizontalSwipe = false
    @State private var swipeOwner: String?
    @GestureState private var swipeActive = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var tint: Color?
    @Environment(\.colorScheme) private var scheme
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency

    /// Насколько ярок оттенок обложки; при «Уменьшить прозрачность» приглушаем ради читаемости.
    private var tintStrength: (start: Double, end: Double) {
        if reduceTransparency { return (0.16, 0.05) }
        return scheme == .dark ? (0.55, 0.2) : (0.4, 0.12)
    }

    private var swipeKey: String? {
        guard let track = player.currentTrack else { return nil }
        return "\(player.usesAppleMusic)|\(player.currentIndex ?? -1)|\(track.id)"
    }

    var body: some View {
        HStack(spacing: 12) {
            // Обложка и название уезжают за пальцем при свайпе.
            HStack(spacing: 12) {
                ArtworkImage(image: player.artwork, corner: 8)
                    .frame(width: 34, height: 34)

                // Развёрнутый: название и исполнитель; свёрнутый рядом с таб-баром: только название.
                VStack(alignment: .leading, spacing: 0) {
                    Text(player.displayTitle)
                        .font(.subheadline.weight(.semibold))
                        .lineLimit(1)
                    if placement != .inline {
                        Text(player.displaySubtitle)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }
                }

                Spacer(minLength: 0)
            }
            .offset(x: reduceMotion ? 0 : dragX)
            .opacity(reduceMotion ? 1 : 1 - min(abs(dragX) / 160, 0.6))
            .frame(minHeight: 44)
            .contentShape(Rectangle())
            .onTapGesture {
                if player.currentTrack != nil { showNowPlaying = true }
            }
            .gesture(
                DragGesture(minimumDistance: 12)
                    .updating($swipeActive) { _, state, _ in state = true }
                    .onChanged { v in
                        guard player.currentTrack != nil else { return }
                        if !horizontalSwipe && abs(v.translation.width) > abs(v.translation.height) {
                            horizontalSwipe = true
                            swipeOwner = swipeKey
                        }
                        if horizontalSwipe && swipeOwner == swipeKey { dragX = v.translation.width }
                    }
                    .onEnded { v in
                        let accepted = horizontalSwipe && swipeOwner != nil && swipeOwner == swipeKey && abs(v.translation.width) > abs(v.translation.height)
                        horizontalSwipe = false
                        if accepted { finishSwipe(v.translation.width, velocity: v.predictedEndTranslation.width) }
                        else { resetSwipe() }
                    }
            )
            .accessibilityElement(children: .ignore)
            .accessibilityLabel("\(player.displayTitle), \(player.displaySubtitle)")
            .accessibilityHint("Открыть экран воспроизведения")
            .accessibilityAddTraits(.isButton)
            .accessibilityAction {
                if player.currentTrack != nil { showNowPlaying = true }
            }

            Button {
                player.togglePlayPause()
            } label: {
                Image(systemName: (player.isPlaying || player.isStartingAppleMusic) ? "pause.fill" : "play.fill")
                    .font(.title3)
                    .contentTransition(reduceMotion ? .identity : .symbolEffect(.replace))
                    .frame(width: 44, height: 44)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel((player.isPlaying || player.isStartingAppleMusic) ? "Пауза" : "Воспроизвести")

            if placement != .inline {
                Button {
                    player.next()
                } label: {
                    Image(systemName: "forward.fill")
                        .font(.title3)
                        .frame(width: 44, height: 44)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Следующий трек")
            }
        }
        .padding(.horizontal, placement == .inline ? 6 : 14)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        // Лёгкий оттенок обложки под стеклом.
        .background {
            if let tint {
                LinearGradient(colors: [tint.opacity(tintStrength.start),
                                        tint.opacity(tintStrength.end)],
                               startPoint: .leading, endPoint: .trailing)
                    .clipShape(Capsule())
                    .transition(.opacity)
            }
        }
        .contentShape(Rectangle())
        .clipped()
        .zoomSource("nowPlaying", in: zoomNS)
        .task(id: "\(player.currentTrack?.id ?? "")|\(player.artwork != nil)") {
            guard let art = player.artwork else {
                withAnimation(reduceMotion ? nil : .easeOut(duration: 0.4)) { tint = nil }
                return
            }
            let colors = await PaletteCache.shared.colors(for: player.currentTrack?.id, image: art)
            if Task.isCancelled { return }
            withAnimation(reduceMotion ? nil : .easeInOut(duration: 0.6)) {
                tint = colors.first.map { Color(uiColor: $0) }
            }
        }
        .onChange(of: swipeActive) { _, active in
            if !active && horizontalSwipe {
                Task { @MainActor in
                    if !swipeActive && horizontalSwipe { resetSwipe() }
                }
            }
        }
        .onDisappear { resetSwipe() }
    }

    private func resetSwipe() {
        horizontalSwipe = false
        swipeOwner = nil
        withAnimation(reduceMotion ? nil : .spring(response: 0.35, dampingFraction: 0.8)) { dragX = 0 }
    }

    /// Влево — следующий трек, вправо — предыдущий. Не оставляем отложенную команду.
    private func finishSwipe(_ width: CGFloat, velocity: CGFloat) {
        let forward = width < -60 || velocity < -220
        let back = width > 60 || velocity > 220
        guard forward || back, player.currentTrack != nil else {
            resetSwipe()
            return
        }
        Haptics.tap()
        let out: CGFloat = forward ? -220 : 220
        if forward { player.next() } else { player.skipBack() }
        dragX = reduceMotion ? 0 : -out * 0.6
        resetSwipe()
    }
}

// MARK: - AirPlay

struct AirPlayButton: UIViewRepresentable {
    func makeUIView(context: Context) -> AVRoutePickerView {
        let v = AVRoutePickerView()
        v.tintColor = .label
        v.activeTintColor = .systemPink
        return v
    }

    func updateUIView(_ uiView: AVRoutePickerView, context: Context) {}
}
