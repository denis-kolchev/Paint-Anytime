import SwiftUI
import WatchKit

/// More → Timelapse: the current drawing played back stroke by stroke, over the whole
/// screen. It only reads a snapshot of the document taken when the page opens; the drawing
/// and its history stay as they are. The playback loops; one glass panel at the bottom holds
/// play/pause, the progress and the speed, which is remembered. A tap on the picture hides
/// or shows the controls and the clock; the Crown and a drag along the progress bar scrub. Nothing is stored or sent for it:
/// a saved drawing reaches the iPhone gallery with its project, whose Timelapse plays the
/// same strokes and shares them as a video.
struct WatchTimelapseView: View {
    @AppStorage(AppLanguage.storageKey) private var languageCode = AppLanguage.defaultCode
    @AppStorage(TimelapseSpeed.storageKey) private var speed: TimelapseSpeed = .normal
    @StateObject private var player: TimelapsePlayer
    @FocusState private var crownFocused: Bool
    /// The gallery's clean viewing: only the picture, without the controls and the clock.
    @State private var isCleanViewing = false
    /// Non-nil while a finger scrubs the progress bar: whether the playback ran when it
    /// touched down, so lifting the finger resumes it.
    @State private var barScrubResumesPlayback: Bool?
    /// Set when the screen dimmed or the app left the front while the playback ran: waking
    /// resumes it from the frame it stopped on, so nothing plays unseen.
    @State private var resumesOnWake = false
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.isLuminanceReduced) private var isLuminanceReduced
    @Environment(\.displayScale) private var displayScale
    @Environment(\.layoutDirection) private var layoutDirection
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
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
                ?? .normal,
            loops: true))
    }

    var body: some View {
        GeometryReader { geometry in
            ZStack {
                // The canvas is the size of the watch screen, so the playback fills it.
                picture
                    .frame(width: geometry.size.width, height: geometry.size.height)
                    .contentShape(Rectangle())
                    .onTapGesture(perform: toggleCleanViewing)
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
                    // VoiceOver keeps play/pause on the picture: hidden controls are out of its reach.
                    .accessibilityAction { player.togglePlayback() }
                controls(in: geometry.size)
                    .opacity(isCleanViewing || !isAwake ? 0 : 1)
                    .allowsHitTesting(!isCleanViewing)
                    .accessibilityHidden(isCleanViewing)
                if !isAwake && player.frameCount > 0 {
                    dimmedPauseBadge
                }
            }
            .animation(reduceMotion ? nil : .easeInOut(duration: 0.25), value: isCleanViewing)
        }
        .ignoresSafeArea()
        #if DEBUG
        // `TimelapseDebug`: the playback timing over the picture; ⋯ → Render debug →
        // Debug info on screen hides it.
        .overlay(alignment: .top) {
            if TimelapseDebug.isEnabled, renderDebug.showsDebugInfo, !isCleanViewing {
                TimelapseDebugPanel(player: player)
                    .allowsHitTesting(false)
            }
        }
        #endif
        .background(Color.black.ignoresSafeArea())
        .navigationTitle(L10n.text("Timelapse"))
        .toolbarTitleDisplayMode(.inline)
        .toolbarBackground(.hidden, for: .navigationBar)
        .toolbar(isCleanViewing ? .hidden : .automatic, for: .navigationBar)
        // Opened from a sheet, outside the app root's clock host, so it brings its own,
        // like the reference viewer.
        .requestsHiddenClock(isCleanViewing)
        .modifier(ClockVisibilityHost())
        .onAppear {
            player.start()
            crownFocused = true
        }
        .onDisappear {
            resumesOnWake = false
            player.stop()
        }
        .onChange(of: isAwake) { _, awake in
            awake ? resumeAfterWake() : pauseForSleep()
        }
    }

    // MARK: - Dimmed screen

    /// Neither dimmed (Always On) nor out of the front. The watch cannot keep its screen
    /// lit, so the playback pauses while nobody sees it, instead of running on at the
    /// dimmed screen's rate.
    private var isAwake: Bool { scenePhase == .active && !isLuminanceReduced }

    private func pauseForSleep() {
        // A finger on the bar when the screen dimmed: its drag never ends, so its resume
        // moves to the wake.
        let wasScrubbing = barScrubResumesPlayback == true
        barScrubResumesPlayback = nil
        guard player.isPlaying || wasScrubbing else { return }
        resumesOnWake = true
        player.pause()
    }

    private func resumeAfterWake() {
        guard resumesOnWake else { return }
        resumesOnWake = false
        player.play(from: player.position)
    }

    /// The paused state on the dimmed screen, in place of the controls: muted, small and
    /// centred, over the frame the playback stopped on.
    private var dimmedPauseBadge: some View {
        Image(systemName: "pause.fill")
            .font(.system(size: 18, weight: .semibold))
            .foregroundStyle(.white.opacity(0.7))
            .frame(width: 44, height: 44)
            .background(Circle().fill(.black.opacity(0.45)))
            .accessibilityHidden(true)
            .allowsHitTesting(false)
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

    // MARK: - Controls

    /// How far the panel sits above the morph buttons' row, and how much further it stays
    /// from the side edges: lifted clear of the rounded bottom corners, narrowed so the
    /// lift stays small.
    private static let controlsLift: CGFloat = 8
    private static let controlsExtraInset: CGFloat = 10

    /// Play/pause, the progress and the speed on one glass capsule near the bottom, just
    /// above where the canvas and gallery morph buttons sit.
    private func controls(in size: CGSize) -> some View {
        let layout = MorphPanelGeometry(size: size, layoutDirection: layoutDirection)
        let diameter = layout.diameter
        let inset = 30 - diameter / 2 + Self.controlsExtraInset
        return HStack(spacing: 0) {
            Button(action: player.togglePlayback) {
                Image(systemName: player.isPlaying ? "pause.fill" : "play.fill")
                    .font(.system(size: 15, weight: .semibold))
                    .frame(width: diameter, height: diameter)
                    .contentShape(Rectangle())
            }
            .disabled(player.frameCount == 0)
            .accessibilityLabel(L10n.text(player.isPlaying ? "Pause" : "Play"))

            progressBar
                .padding(.horizontal, 4)

            Button {
                speed = speed.next
                player.speed = speed
            } label: {
                Text(speed.title)
                    .font(.footnote.weight(.semibold))
                    .monospacedDigit()
                    .lineLimit(1)
                    .minimumScaleFactor(0.7)
                    .frame(width: diameter + 4, height: diameter)
                    .contentShape(Rectangle())
            }
            .disabled(player.frameCount == 0)
            .accessibilityLabel(L10n.text("Speed"))
            .accessibilityValue(speed.title)
        }
        .buttonStyle(CanvasMorphButtonStyle())
        .frame(width: max(0, size.width - inset * 2), height: diameter)
        .modifier(CanvasMorphGlass(isInteractive: false))
        .position(x: size.width / 2, y: layout.bottom - diameter / 2 - Self.controlsLift)
    }

    /// Slim, in the glass's own foreground. Like the Photos player's: a touch jumps to its
    /// point, a drag scrubs, and the bar thickens under the finger; lifting it resumes the
    /// playback if it was running. The whole panel height catches the touch. Touches on it
    /// stay in the panel and keep the controls.
    private var progressBar: some View {
        GeometryReader { proxy in
            Capsule()
                .fill(.tertiary)
                .overlay(alignment: .leading) {
                    Capsule()
                        .fill(.primary)
                        .frame(width: proxy.size.width * min(max(player.progress, 0), 1))
                }
                .frame(height: isBarScrubbing ? 8 : 4)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .contentShape(Rectangle())
                .gesture(
                    DragGesture(minimumDistance: 0)
                        .onChanged { value in scrubBar(atX: value.location.x, width: proxy.size.width) }
                        .onEnded { _ in endBarScrub() }
                )
        }
        .animation(reduceMotion ? nil : .easeOut(duration: 0.15), value: isBarScrubbing)
        .accessibilityHidden(true)
    }

    private var isBarScrubbing: Bool { barScrubResumesPlayback != nil }

    private func scrubBar(atX x: CGFloat, width: CGFloat) {
        guard player.frameCount > 0, width > 0 else { return }
        let touchesDown = barScrubResumesPlayback == nil
        if touchesDown {
            barScrubResumesPlayback = player.isPlaying
            // Paused first: `scrub(to:)` ignores the frame the playback is on.
            player.pause()
        }
        // The fill grows from the leading edge; the touch comes in physical coordinates.
        let leadingX = layoutDirection == .rightToLeft ? width - x : x
        let fraction = min(max(leadingX / width, 0), 1)
        let frame = Int((fraction * Double(player.frameCount)).rounded())
        // Each frame change renders; a still finger asks for nothing.
        if touchesDown || frame != player.position {
            player.scrub(to: frame)
        }
    }

    private func endBarScrub() {
        let resumes = barScrubResumesPlayback == true
        barScrubResumesPlayback = nil
        if resumes { player.play(from: player.position) }
    }

    private func toggleCleanViewing() {
        isCleanViewing.toggle()
    }
}
