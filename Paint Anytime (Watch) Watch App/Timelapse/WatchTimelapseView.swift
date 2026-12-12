import SwiftUI
import WatchKit

/// More → Timelapse: the current drawing played back stroke by stroke. It only reads a
/// snapshot of the document taken when the page opens; the drawing and its history stay
/// as they are. A tap plays or pauses, the Crown scrubs, the bottom button cycles the
/// speed, which is remembered. Nothing is stored or sent for it:
/// a saved drawing reaches the iPhone gallery with its project, whose Timelapse plays the
/// same strokes and shares them as a video.
struct WatchTimelapseView: View {
    @AppStorage(AppLanguage.storageKey) private var languageCode = AppLanguage.defaultCode
    @AppStorage(TimelapseSpeed.storageKey) private var speed: TimelapseSpeed = .normal
    @StateObject private var player: TimelapsePlayer
    @FocusState private var crownFocused: Bool
    @Environment(\.displayScale) private var displayScale
    #if DEBUG
    @ObservedObject private var renderDebug = RenderDebugSettings.shared
    #endif

    init(document: CanvasDocument, viewportSize: CGSize) {
        let screenScale = WKInterfaceDevice.current().screenScale
        _player = StateObject(wrappedValue: TimelapsePlayer(
            document: document, fallbackSize: viewportSize,
            screenPixels: max(viewportSize.width, viewportSize.height) * screenScale,
            screenScale: screenScale,
            speed: TimelapseSpeed(rawValue: UserDefaults.standard.string(forKey: TimelapseSpeed.storageKey) ?? "")
                ?? .normal))
    }

    var body: some View {
        ZStack {
            // The canvas is the size of the watch screen, so the playback fills the whole
            // display; the toolbar buttons and the progress bar float over it where they were.
            picture
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .contentShape(Rectangle())
                .onTapGesture { player.togglePlayback() }
                .focusable(player.frameCount > 0)
                .focused($crownFocused)
                .digitalCrownRotation(detent: Binding(
                    get: { Double(player.position) },
                    set: { player.scrub(to: Int($0.rounded())) }
                ), from: 0, through: Double(max(1, player.frameCount)), by: 1, sensitivity: .medium,
                   isContinuous: false, isHapticFeedbackEnabled: true)
                .accessibilityElement()
                .accessibilityLabel(L10n.text("Timelapse"))
                .accessibilityValue(L10n.percent(player.progress))
                .accessibilityAddTraits(.startsMediaSession)
                .accessibilityAction { player.togglePlayback() }
                .ignoresSafeArea()
            VStack(spacing: 0) {
                #if DEBUG
                // `TimelapseDebug`: the playback timing over the picture; ⋯ → Render debug →
                // Debug info on screen hides it.
                if TimelapseDebug.isEnabled, renderDebug.showsDebugInfo {
                    TimelapseDebugPanel(player: player)
                }
                #endif
                Spacer(minLength: 0)
                progressBar
            }
            .allowsHitTesting(false)
        }
        .background(Color.black.ignoresSafeArea())
        .toolbarBackground(.hidden, for: .navigationBar)
        .navigationTitle(L10n.text("Timelapse"))
        .toolbarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                Button(action: player.togglePlayback) {
                    Image(systemName: playbackSymbol)
                }
                .disabled(player.frameCount == 0)
                .accessibilityLabel(L10n.text(player.isPlaying ? "Pause" : "Play"))
            }
            ToolbarItemGroup(placement: .bottomBar) {
                Button {
                    speed = speed.next
                    player.speed = speed
                } label: {
                    Text(speed.title)
                        .font(.footnote.weight(.semibold))
                        .monospacedDigit()
                        .lineLimit(1)
                        .minimumScaleFactor(0.7)
                }
                .disabled(player.frameCount == 0)
                .accessibilityLabel(L10n.text("Speed"))
                .accessibilityValue(speed.title)
                Spacer(minLength: 0)
            }
        }
        .onAppear {
            player.start()
            crownFocused = true
        }
        .onDisappear { player.stop() }
    }

    @ViewBuilder private var picture: some View {
        if let image = player.image {
            Image(decorative: image, scale: displayScale)
                .resizable()
                .interpolation(.high)
                .aspectRatio(player.canvasSize, contentMode: .fit)
        } else {
            ProgressView()
        }
    }

    /// A slim bar inset from the rounded screen edges, readable over light and dark paint.
    private var progressBar: some View {
        Capsule()
            .fill(Color.black.opacity(0.35))
            .overlay(alignment: .leading) {
                GeometryReader { proxy in
                    Capsule()
                        .fill(Color.white)
                        .frame(width: proxy.size.width * min(max(player.progress, 0), 1))
                }
            }
            .frame(height: 4)
            .shadow(color: .black.opacity(0.4), radius: 1)
            .padding(.horizontal, 22)
            .padding(.bottom, 4)
            .accessibilityHidden(true)
    }

    private var playbackSymbol: String {
        if player.isPlaying { return "pause.fill" }
        return player.isAtEnd && player.image != nil ? "arrow.counterclockwise" : "play.fill"
    }
}
