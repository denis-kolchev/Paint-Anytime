import Combine
import SwiftUI

/// Renders timelapse frames off the main actor. Its own layer cache is kept from frame to
/// frame, so playing forward appends only the strokes new to each frame; going back
/// replays the layers that shrank.
actor TimelapseRenderer {
    private let layers = WatchBitmapRenderer.LayerCache()

    func render(_ sequence: TimelapseSequence, frame: Int, size: CGSize, scale: CGFloat) -> CGImage? {
        let document = sequence.document(atFrame: frame)
        guard !Task.isCancelled,
              let image = WatchBitmapRenderer.render(document: document, size: size, scale: scale,
                                                     cache: layers, checkerboard: true),
              !Task.isCancelled else { return nil }
        // A cached render leaves the frame out; it lies over every layer, as on the canvas.
        guard let frame = document.frame,
              let output = WatchBitmapRenderer.makeDisplayContext(width: image.width, height: image.height)
        else { return image }
        output.draw(image, in: CGRect(x: 0, y: 0, width: image.width, height: image.height))
        WatchBitmapRenderer.drawFrame(frame, in: output, canvas: size, scale: scale, origin: .zero)
        return output.makeImage() ?? image
    }
}

/// Plays a snapshot of the drawing back stroke by stroke; the Crown scrubs through it.
final class TimelapsePlayer: ObservableObject {
    /// The frame last shown; nil until the first one renders.
    @Published private(set) var image: CGImage?
    /// The frame the playback or the Crown asked for. The image follows it.
    @Published private(set) var position = 0
    @Published private(set) var isPlaying = false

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

    /// `screenPixels`: the longer side of the screen in pixels. A large canvas is rendered
    /// at screen resolution, not at its own size.
    init(document: CanvasDocument, fallbackSize: CGSize, screenPixels: CGFloat, screenScale: CGFloat) {
        sequence = TimelapseSequence(document: document)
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

    /// Stops the playback and shows `frame`. Crown turns faster than frames render
    /// collapse into the latest one.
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

    /// About 15 frames a second; a short drawing still takes two seconds.
    private var frameInterval: Duration {
        .seconds(max(1.0 / 15, 2.0 / Double(max(1, frameCount))))
    }

    private func run(from first: Int) async {
        var next = first
        while next <= frameCount {
            let started = ContinuousClock.now
            position = next
            guard let rendered = await renderer.render(sequence, frame: next, size: canvasSize, scale: scale),
                  !Task.isCancelled else { return }
            show(rendered, frame: next)
            next += 1
            guard next <= frameCount else { break }
            try? await Task.sleep(until: started + frameInterval, clock: .continuous)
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
