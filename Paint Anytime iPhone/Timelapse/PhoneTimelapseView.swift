import SwiftUI

/// The drawing's Timelapse, shown in place of the picture: its strokes played back from
/// the gallery project, which already keeps every stroke in the order it was drawn.
/// Nothing is stored for it. Share encodes an MP4 only when the share sheet asks.
///
/// A tap on the picture plays or pauses, the slider scrubs. Done returns to the picture.
struct PhoneTimelapseView: View {
    let projectURL: URL
    let share: (PhoneShareRequest) -> Void
    let close: () -> Void
    @State private var project: TimelapseVideo.Project?
    @State private var failure: String?
    @Environment(\.displayScale) private var displayScale

    /// Frames are rendered at the space they fill, at most this many pixels along the longer
    /// side: enough for a 13-inch iPad's picture, and the layer cache stays a few bitmaps.
    private static let maximumPixels: CGFloat = 2048

    var body: some View {
        GeometryReader { proxy in
            Group {
                if let project {
                    PhoneTimelapsePlayback(
                        project: project, projectURL: projectURL,
                        pixels: min(Self.maximumPixels, max(proxy.size.width, proxy.size.height) * displayScale),
                        screenScale: displayScale, share: share)
                } else if let failure {
                    ContentUnavailableView {
                        Label("Timelapse", systemImage: "timelapse")
                    } description: {
                        Text(failure)
                    }
                } else {
                    ProgressView()
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                Button("Done", action: close)
            }
        }
        .task(id: projectURL) { await load() }
    }

    /// Parses the project off the main actor: a large drawing's document is megabytes of JSON.
    private func load() async {
        let url = projectURL
        do {
            let loaded = try await Task.detached(priority: .userInitiated) {
                try TimelapseVideo.load(projectAt: url)
            }.value
            guard !Task.isCancelled else { return }
            project = loaded
        } catch {
            guard !Task.isCancelled else { return }
            failure = error.localizedDescription
        }
    }
}

/// Plays a loaded project; the player lives as long as this view.
private struct PhoneTimelapsePlayback: View {
    @StateObject private var player: TimelapsePlayer
    let projectURL: URL
    let share: (PhoneShareRequest) -> Void
    @Environment(\.displayScale) private var displayScale

    init(project: TimelapseVideo.Project, projectURL: URL, pixels: CGFloat, screenScale: CGFloat,
         share: @escaping (PhoneShareRequest) -> Void) {
        _player = StateObject(wrappedValue: TimelapsePlayer(
            document: project.document, fallbackSize: project.canvasSize,
            screenPixels: pixels, screenScale: screenScale))
        self.projectURL = projectURL
        self.share = share
    }

    var body: some View {
        VStack(spacing: 16) {
            picture
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .contentShape(Rectangle())
                .onTapGesture { player.togglePlayback() }
                .accessibilityElement()
                .accessibilityLabel(Text("Timelapse"))
                .accessibilityValue(Text(player.progress, format: .percent.precision(.fractionLength(0))))
                .accessibilityAddTraits(.startsMediaSession)
                .accessibilityAction { player.togglePlayback() }
            Slider(value: Binding(
                get: { Double(player.position) },
                set: { player.scrub(to: Int($0.rounded())) }
            ), in: 0...Double(max(1, player.frameCount)), step: 1)
            .disabled(player.frameCount == 0)
            .accessibilityLabel(Text("Timelapse"))
            .accessibilityValue(Text(player.progress, format: .percent.precision(.fractionLength(0))))
            .padding(.horizontal, 20)
        }
        .padding(.vertical, 12)
        .toolbar {
            ToolbarItem(placement: .bottomBar) {
                Button(action: player.togglePlayback) {
                    if player.isPlaying {
                        Label("Pause", systemImage: "pause.fill")
                    } else {
                        Label("Play", systemImage: playSymbol)
                    }
                }
                .disabled(player.frameCount == 0)
            }
            if #available(iOS 26.0, *) {
                ToolbarSpacer(.flexible, placement: .bottomBar)
            }
            ToolbarItem(placement: .bottomBar) {
                Button {
                    // Encoded from the project only once the share sheet asks for the file.
                    share(.exported(DrawingTimelapseExport(projectURL: projectURL), title: L10n.text("Timelapse")))
                } label: {
                    Label("Share", systemImage: "square.and.arrow.up")
                }
                .disabled(player.frameCount == 0)
            }
        }
        .onAppear { player.start() }
        .onDisappear { player.stop() }
    }

    @ViewBuilder private var picture: some View {
        if let image = player.image {
            Image(decorative: image, scale: displayScale)
                .resizable()
                .interpolation(.high)
                .aspectRatio(player.canvasSize, contentMode: .fit)
                .padding(.horizontal, 12)
        } else {
            ProgressView()
        }
    }

    /// At the end, Play starts again from the empty paper.
    private var playSymbol: String {
        player.isAtEnd && player.image != nil ? "arrow.counterclockwise" : "play.fill"
    }
}
