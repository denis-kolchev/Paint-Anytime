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
    /// canvas is rendered at that resolution, not at its own size.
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
