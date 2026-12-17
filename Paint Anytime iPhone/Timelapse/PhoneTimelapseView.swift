import SwiftUI

/// The drawing's Timelapse, shown in place of the picture: its strokes played back from
/// the gallery project, which already keeps every stroke in the order it was drawn.
/// Nothing is stored for it. Export opens the export window, where the file is made.
///
/// A tap on the picture plays or pauses, the slider scrubs, the speed menu sets how fast
/// it plays (and how fast the exported file plays). Done returns to the picture.
struct PhoneTimelapseView: View {
    let projectURL: URL
    let export: () -> Void
    let close: () -> Void
    @State private var project: TimelapseVideo.Project?
    @State private var failure: String?
    @Environment(\.displayScale) private var displayScale
    #if DEBUG
    // `TimelapseDebug` switches: a change makes a new player, so it applies at once.
    @AppStorage(TimelapseDebug.halfResolutionKey) private var debugHalfResolution = false
    @AppStorage(TimelapseDebug.skipsPatchesKey) private var debugSkipsPatches = false
    private var playbackID: String { "\(debugHalfResolution)-\(debugSkipsPatches)" }
    #else
    private var playbackID: String { "" }
    #endif

    /// Frames are rendered at the space they fill, at most this many pixels along the longer
    /// side: enough for a 13-inch iPad's picture, and the layer cache stays a few bitmaps.
    private static let maximumPixels: CGFloat = 2048

    var body: some View {
        GeometryReader { proxy in
            Group {
                if let project {
                    PhoneTimelapsePlayback(
                        project: project, projectURL: projectURL,
                        pixels: Self.pixels(of: project, in: proxy.size, scale: displayScale),
                        screenScale: displayScale, export: export)
                    .id(playbackID)
                } else if let failure {
                    ContentUnavailableView {
                        Label("Timelapse", systemImage: "film")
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

    /// The longer side of the picture as it fits `space`, in pixels, at most `maximumPixels`.
    /// The picture is inset 12 pt on each side; its height is taken as the whole space,
    /// which the slider shortens a little, so the frame is never blurrier than the screen.
    /// The whole space's longer side rendered a tall canvas ~1.9× larger than shown.
    private static func pixels(of project: TimelapseVideo.Project, in space: CGSize, scale: CGFloat) -> CGFloat {
        let canvas = project.document.size(fallback: project.canvasSize)
        guard canvas.width > 0, canvas.height > 0, space.width > 24, space.height > 0 else {
            return min(maximumPixels, max(space.width, space.height) * scale)
        }
        let fit = min((space.width - 24) / canvas.width, space.height / canvas.height)
        return min(maximumPixels, max(canvas.width, canvas.height) * fit * scale)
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
    @AppStorage(TimelapseSpeed.storageKey) private var speed: TimelapseSpeed = .normal
    #if DEBUG
    @AppStorage(TimelapseDebug.halfResolutionKey) private var debugHalfResolution = false
    @AppStorage(TimelapseDebug.skipsPatchesKey) private var debugSkipsPatches = false
    #endif
    let projectURL: URL
    let export: () -> Void
    @Environment(\.displayScale) private var displayScale

    /// Enough frames for 0.1× of a long drawing (2 minutes) at 30 frames a second, so
    /// the slowest speed still shows one stroke at a time instead of jumping.
    private static let frameLimit = 3600

    init(project: TimelapseVideo.Project, projectURL: URL, pixels: CGFloat, screenScale: CGFloat,
         export: @escaping () -> Void) {
        _player = StateObject(wrappedValue: TimelapsePlayer(
            document: project.document, fallbackSize: project.canvasSize,
            screenPixels: pixels, screenScale: screenScale,
            speed: TimelapseSpeed(rawValue: UserDefaults.standard.string(forKey: TimelapseSpeed.storageKey) ?? "")
                ?? .normal,
            frameLimit: Self.frameLimit))
        self.projectURL = projectURL
        self.export = export
    }

    var body: some View {
        VStack(spacing: 16) {
            picture
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                #if DEBUG
                // `TimelapseDebug`: the playback timing over the picture.
                .overlay(alignment: .topLeading) {
                    if TimelapseDebug.isEnabled {
                        TimelapseDebugPanel(player: player, fontSize: 11)
                            .padding(.horizontal, 16)
                    }
                }
                #endif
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
            #if DEBUG
            // `TimelapseDebug` measurement switches; the view above restarts the player on a change.
            if TimelapseDebug.isEnabled {
                ToolbarItem(placement: .topBarLeading) {
                    Menu {
                        Toggle(isOn: $debugHalfResolution) { Text(verbatim: "Half resolution") }
                        Toggle(isOn: $debugSkipsPatches) { Text(verbatim: "No Undo patches") }
                        Text(verbatim: "Restarts the timelapse")
                    } label: {
                        Image(systemName: "ant")
                    }
                }
            }
            #endif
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
                Menu {
                    Picker("Speed", selection: $speed) {
                        ForEach(TimelapseSpeed.allCases) { speed in
                            Text(speed.title).tag(speed)
                        }
                    }
                } label: {
                    Text(speed.title)
                        .monospacedDigit()
                        .frame(minWidth: 24, minHeight: 24)
                }
                .disabled(player.frameCount == 0)
                .accessibilityLabel(Text("Speed"))
                .accessibilityValue(Text(speed.title))
            }
            if #available(iOS 26.0, *) {
                ToolbarSpacer(.fixed, placement: .bottomBar)
            }
            ToolbarItem(placement: .bottomBar) {
                // The export window picks the format and speed, then encodes.
                Button(action: export) {
                    Label("Export", systemImage: "square.and.arrow.up")
                }
                .disabled(player.frameCount == 0)
            }
        }
        .onChange(of: speed) { _, speed in player.speed = speed }
        .onAppear {
            player.speed = speed
            player.start()
        }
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
