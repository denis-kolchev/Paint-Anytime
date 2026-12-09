import Combine
import SwiftUI

/// Plays a snapshot of the drawing back stroke by stroke, straight from its document:
/// nothing is stored for the timelapse. The watch scrubs with the Crown, the iPhone with
/// a slider.
///
/// Main actor stated here: the iPhone target, unlike the watch's, has no default isolation,
/// and the published frames drive the UI.
@MainActor
final class TimelapsePlayer: ObservableObject {
    /// The frame last shown; nil until the first one renders.
    @Published private(set) var image: CGImage?
    /// The frame the playback or the Crown asked for. The image follows it.
    @Published private(set) var position = 0
    @Published private(set) var isPlaying = false
    /// Takes effect from the next frame, also while playing.
    @Published var speed: TimelapseSpeed

    let sequence: TimelapseSequence
    let canvasSize: CGSize
    private let scale: CGFloat
    private let renderer = TimelapseRenderer()
    private var playback: Task<Void, Never>?
    private var scrubbing: Task<Void, Never>?
    private var requestedFrame: Int?
    /// The frame `image` shows.
    private var shownFrame = 0

    var frameCount: Int { sequence.frameCount }
    var isAtEnd: Bool { shownFrame >= frameCount }
    var progress: Double { frameCount == 0 ? 1 : Double(position) / Double(frameCount) }

    /// `screenPixels`: the longer side of the space the picture fills, in pixels. A large
    /// canvas is rendered at that resolution, not at its own size. `frameLimit`: the watch
    /// keeps the default; the iPhone asks for more, so slow speeds stay smooth.
    init(document: CanvasDocument, fallbackSize: CGSize, screenPixels: CGFloat, screenScale: CGFloat,
         speed: TimelapseSpeed = .normal, frameLimit: Int = TimelapseSequence.maximumFrames) {
        sequence = TimelapseSequence(document: document, frameLimit: frameLimit)
        self.speed = speed
        canvasSize = document.size(fallback: fallbackSize)
        scale = min(screenScale, screenPixels / max(1, max(canvasSize.width, canvasSize.height)))
    }

    /// Starts playing on first appearance; a drawing with nothing to play shows its paper.
    func start() {
        guard image == nil, playback == nil, scrubbing == nil else { return }
        if frameCount > 0 { play() } else { scrub(to: 0) }
    }

    func togglePlayback() {
        isPlaying ? pause() : play()
    }

    /// From the frame on screen; at the end, again from the empty paper.
    func play() {
        guard frameCount > 0, canvasSize.width > 0, canvasSize.height > 0, scale > 0 else { return }
        scrubbing?.cancel()
        scrubbing = nil
        requestedFrame = nil
        playback?.cancel()
        let first = image == nil || isAtEnd ? 0 : shownFrame + 1
        isPlaying = true
        playback = Task { [weak self] in await self?.run(from: first) }
    }

    func pause() {
        playback?.cancel()
        playback = nil
        isPlaying = false
    }

    /// Stops the playback and shows `frame`. Crown turns or slider drags faster than
    /// frames render collapse into the latest one.
    func scrub(to frame: Int) {
        let target = min(max(frame, 0), frameCount)
        // The Crown's binding may write back the frame the playback just set.
        guard !(isPlaying && target == position) else { return }
        pause()
        position = target
        requestedFrame = target
        guard scrubbing == nil else { return }
        scrubbing = Task { [weak self] in await self?.renderRequestedFrames() }
    }

    func stop() {
        pause()
        scrubbing?.cancel()
        scrubbing = nil
        requestedFrame = nil
    }

    /// Frames never come faster than this; a fast speed skips frames instead.
    private static let shortestInterval = 1.0 / 30

    /// Seconds per frame for the strokes to take `speed`'s time, the same as in the
    /// iPhone's exported file.
    private var exactInterval: Double {
        speed.drawingSeconds(steps: sequence.steps.count) / Double(max(1, frameCount))
    }

    /// How many frames each shown frame advances, and how long it stays.
    private var pacing: (stride: Int, interval: Duration) {
        let exact = exactInterval
        let stride = max(1, Int((Self.shortestInterval / exact).rounded(.up)))
        return (stride, .seconds(exact * Double(stride)))
    }

    private func run(from first: Int) async {
        var next = first
        while next <= frameCount {
            let started = ContinuousClock.now
            position = next
            guard let rendered = await renderer.render(sequence, frame: next, size: canvasSize, scale: scale),
                  !Task.isCancelled else { return }
            show(rendered, frame: next)
            guard next < frameCount else { break }
            // Read every frame, so a speed change applies at once; the last frame is never skipped.
            let pacing = pacing
            next = min(frameCount, next + pacing.stride)
            try? await Task.sleep(until: started + pacing.interval, clock: .continuous)
            guard !Task.isCancelled else { return }
        }
        playback = nil
        isPlaying = false
    }

    private func renderRequestedFrames() async {
        while let target = requestedFrame, !Task.isCancelled {
            requestedFrame = nil
            guard let rendered = await renderer.render(sequence, frame: target, size: canvasSize, scale: scale),
                  !Task.isCancelled else { break }
            show(rendered, frame: target)
        }
        if !Task.isCancelled { scrubbing = nil }
    }

    private func show(_ rendered: CGImage, frame: Int) {
        image = rendered
        shownFrame = frame
    }
}
