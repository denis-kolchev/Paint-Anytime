import CoreGraphics

/// The order in which a drawing's strokes appear in its timelapse, read from the document
/// alone: nothing is recorded while drawing, so every saved drawing can be played back.
///
/// Within a layer the strokes keep the order of its array, which is the order they were
/// drawn and erased in. Layers are interleaved by the absolute time of each stroke's first
/// point. Strokes without a time (fills, shapes, imported pictures) take the time of the
/// stroke before them in their layer, or of the next one when they lead it.
///
/// Undone strokes, deleted layers and lasso moves are not in the document, so they are not
/// in the timelapse: a moved stroke appears at its final place.
nonisolated struct TimelapseSequence {
    struct Step: Equatable {
        var layer: Int
        var stroke: Int
    }

    /// Every stroke of the visible layers, in the order they appear.
    let steps: [Step]
    let document: CanvasDocument

    /// Enough for a smooth playback of a few seconds on the watch; longer drawings show
    /// several strokes per frame.
    static let maximumFrames = 180

    /// The most frames between the empty paper and the whole drawing.
    let frameLimit: Int

    /// `frameLimit`: the watch plays `maximumFrames`; the iPhone's video asks for more.
    init(document: CanvasDocument, frameLimit: Int = TimelapseSequence.maximumFrames) {
        self.document = document
        self.frameLimit = max(1, frameLimit)
        var timed: [(time: Double, layer: Int, stroke: Int)] = []
        for (layerIndex, layer) in document.layers.enumerated() where layer.isVisible {
            let times = layer.strokes.map { stroke -> Double? in
                guard let time = stroke.points.first?.timestamp, time.isFinite, time > 0 else { return nil }
                return time
            }
            // Leading strokes without a time take the layer's first known time.
            var latest = times.lazy.compactMap { $0 }.first ?? -Double.infinity
            for (strokeIndex, time) in times.enumerated() {
                // Never earlier than the stroke before it, so the layer's order survives sorting.
                if let time { latest = max(latest, time) }
                timed.append((latest, layerIndex, strokeIndex))
            }
        }
        timed.sort { ($0.time, $0.layer, $0.stroke) < ($1.time, $1.layer, $1.stroke) }
        steps = timed.map { Step(layer: $0.layer, stroke: $0.stroke) }
    }

    /// Frame 0 is the empty paper; the last frame is the whole drawing.
    var frameCount: Int { min(steps.count, frameLimit) }

    /// How many steps are shown in `frame`.
    func stepCount(atFrame frame: Int) -> Int {
        let frames = frameCount
        guard frames > 0 else { return 0 }
        let clamped = min(max(frame, 0), frames)
        return Int((Double(clamped) * Double(steps.count) / Double(frames)).rounded(.up))
    }

    /// The document as it stood after the first `count` steps. Hidden layers keep their
    /// strokes: they are not drawn either way.
    func document(afterSteps count: Int) -> CanvasDocument {
        var shown = Array(repeating: 0, count: document.layers.count)
        for step in steps.prefix(max(0, count)) {
            shown[step.layer] = max(shown[step.layer], step.stroke + 1)
        }
        var result = document
        for index in result.layers.indices where result.layers[index].isVisible {
            // Each layer's steps come in array order, so the shown strokes are a prefix:
            // the layer cache then appends only the new ones.
            result.layers[index].strokes = Array(document.layers[index].strokes.prefix(shown[index]))
        }
        return result
    }

    func document(atFrame frame: Int) -> CanvasDocument {
        document(afterSteps: stepCount(atFrame: frame))
    }
}
