import SwiftUI
import WatchKit

/// More → Timelapse: the current drawing played back stroke by stroke. It only reads a
/// snapshot of the document taken when the page opens; the drawing and its history stay
/// as they are. A tap plays or pauses, the Crown scrubs. The iPhone button sends the
/// snapshot to the iPhone app, which turns it into a video.
struct WatchTimelapseView: View {
    @AppStorage(AppLanguage.storageKey) private var languageCode = AppLanguage.defaultCode
    @StateObject private var player: TimelapsePlayer
    @ObservedObject private var sender = WatchTimelapseSender.shared
    @State private var showingSentNotice = false
    @FocusState private var crownFocused: Bool
    @Environment(\.displayScale) private var displayScale

    init(document: CanvasDocument, viewportSize: CGSize) {
        let screenScale = WKInterfaceDevice.current().screenScale
        _player = StateObject(wrappedValue: TimelapsePlayer(
            document: document, fallbackSize: viewportSize,
            screenPixels: max(viewportSize.width, viewportSize.height) * screenScale,
            screenScale: screenScale))
    }

    var body: some View {
        VStack(spacing: 6) {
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
            ProgressView(value: player.progress)
                .tint(.white)
                .accessibilityHidden(true)
        }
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
                Spacer()
                sendButton
            }
        }
        .alert(L10n.text("Sending to iPhone…"), isPresented: $showingSentNotice) {
            Button(L10n.text("OK")) {}
        } message: {
            Text(L10n.text("Open Paint Anytime on your iPhone to share the video or save it to Photos."))
        }
        .alert(L10n.text("Could not send"), isPresented: showingFailure) {
            Button(L10n.text("OK")) { sender.clearFailure() }
        } message: {
            Text(failureMessage)
        }
        .onAppear {
            sender.pageOpened()
            player.start()
            crownFocused = true
        }
        .onDisappear { player.stop() }
    }

    /// Queues the drawing for the iPhone; its symbol follows the transfer.
    private var sendButton: some View {
        Button {
            sender.send(player.sequence.document, canvasSize: player.canvasSize)
            if sender.phase.isBusy { showingSentNotice = true }
        } label: {
            switch sender.phase {
            case .preparing, .sending:
                ProgressView()
            case .delivered:
                Image(systemName: "checkmark")
            case .idle, .failed:
                Image(systemName: "iphone.and.arrow.forward")
            }
        }
        .disabled(player.frameCount == 0 || sender.phase.isBusy || sender.phase == .delivered)
        .accessibilityLabel(L10n.text(sender.phase == .delivered ? "Sent to iPhone" : "Send Video to iPhone"))
    }

    private var showingFailure: Binding<Bool> {
        Binding(get: { if case .failed = sender.phase { true } else { false } },
                set: { if !$0 { sender.clearFailure() } })
    }

    private var failureMessage: String {
        if case .failed(let message) = sender.phase { return message }
        return ""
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

    private var playbackSymbol: String {
        if player.isPlaying { return "pause.fill" }
        return player.isAtEnd && player.image != nil ? "arrow.counterclockwise" : "play.fill"
    }
}
