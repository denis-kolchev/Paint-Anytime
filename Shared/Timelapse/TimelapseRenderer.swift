import CoreGraphics
import Dispatch

/// Renders timelapse frames off the main actor. Its own layer cache is kept from frame to
/// frame, so playing forward appends only the strokes new to each frame; going back
/// replays the layers that shrank.
actor TimelapseRenderer {
    private let layers = WatchBitmapRenderer.LayerCache()

    #if DEBUG
    /// `TimelapseDebug`: where the last `render` spent its time, and the layer cache's
    /// running counts.
    nonisolated struct Timing: Sendable {
        var documentMS = 0.0
        var layersMS = 0.0
        var frameMS = 0.0
        var replayedStrokes = 0
        var compositeBuilds = 0
        var compressedInkHits = 0
        /// Strokes drawn for this frame, their time, and the slowest one (`StrokeTimings`).
        var strokes = StrokeTimings.Summary()
    }
    private(set) var lastTiming = Timing()

    /// `render` and where it spent its time, in one call: the player reads both without
    /// a second hop to this actor.
    func renderMeasured(_ sequence: TimelapseSequence, frame: Int, size: CGSize,
                        scale: CGFloat) -> (image: CGImage?, timing: Timing) {
        let image = render(sequence, frame: frame, size: size, scale: scale)
        return (image, lastTiming)
    }
    #endif

    func render(_ sequence: TimelapseSequence, frame: Int, size: CGSize, scale: CGFloat) -> CGImage? {
        #if DEBUG
        let measuring = TimelapseDebug.isEnabled
        let started = measuring ? DispatchTime.now().uptimeNanoseconds : 0
        #endif
        let document = sequence.document(atFrame: frame)
        #if DEBUG
        let built = measuring ? DispatchTime.now().uptimeNanoseconds : 0
        #endif
        guard !Task.isCancelled else { return nil }
        #if DEBUG
        if measuring { StrokeTimings.shared.begin() }
        #endif
        let layered = WatchBitmapRenderer.render(document: document, size: size, scale: scale,
                                                 cache: layers, checkerboard: true)
        #if DEBUG
        let strokes = measuring ? StrokeTimings.shared.end() : StrokeTimings.Summary()
        #endif
        guard let image = layered, !Task.isCancelled else { return nil }
        #if DEBUG
        let rendered = measuring ? DispatchTime.now().uptimeNanoseconds : 0
        defer {
            if measuring {
                let ended = DispatchTime.now().uptimeNanoseconds
                lastTiming = Timing(documentMS: Double(built - started) / 1e6,
                                    layersMS: Double(rendered - built) / 1e6,
                                    frameMS: Double(ended - rendered) / 1e6,
                                    replayedStrokes: layers.replayedStrokeCount,
                                    compositeBuilds: layers.compositeBuildCount,
                                    compressedInkHits: layers.compressedInkHits,
                                    strokes: strokes)
            }
        }
        #endif
        // A cached render leaves the frame out; it lies over every layer, as on the canvas.
        guard let frame = document.frame,
              let output = WatchBitmapRenderer.makeDisplayContext(width: image.width, height: image.height)
        else { return image }
        output.draw(image, in: CGRect(x: 0, y: 0, width: image.width, height: image.height))
        WatchBitmapRenderer.drawFrame(frame, in: output, canvas: size, scale: scale, origin: .zero)
        return output.makeImage() ?? image
    }
}
