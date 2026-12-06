import Foundation
import simd

/// Draw-and-hold, as the watch canvas drives it: a stroke is drawn, the finger rests
/// (the view then calls `recognizeActiveShape`), the stroke becomes the recognized
/// outline, moving the finger scales and turns that outline about its anchor, and
/// lifting commits it. `ShapeRecognitionChecks` covers the recognizer on its own;
/// the 500 ms timer itself lives in `WatchCanvasView` and is not covered here.
@main
struct ShapeHoldChecks {
    typealias Point = SIMD2<Float>
    typealias Kind = ShapeRecognizer.Kind

    struct Fixture {
        let name: String
        let kind: Kind
        let points: [Point]
    }

    // MARK: - Strokes

    /// Samples as a finger reports them: 60 Hz, pressure varying along the stroke.
    static func samples(_ points: [Point], start: TimeInterval = 10) -> [PointerSample] {
        points.enumerated().map { i, p in
            PointerSample(position: p, pressure: 0.6 + 0.3 * sin(Float(i) * 0.37), timestamp: start + Double(i) / 60)
        }
    }

    static func polyline(_ vertices: [Point]) -> [Point] {
        var points: [Point] = []
        for (a, b) in zip(vertices, vertices.dropFirst()) {
            for i in 0..<20 { points.append(a + (b - a) * (Float(i) / 20)) }
        }
        points.append(vertices.last!)
        return points
    }

    static func loop(_ vertices: [Point]) -> [Point] { polyline(vertices + [vertices[0]]) }

    static func regular(_ n: Int) -> [Point] {
        (0..<n).map { i in
            let t = Float(i) * 2 * .pi / Float(n)
            return Point(60 + 40 * cos(t), 60 + 40 * sin(t))
        }
    }

    /// A circle drawn `turns` times round: below 1 leaves a seam, above 1 overshoots.
    static func ring(_ turns: Float, count: Int = 100) -> [Point] {
        (0...count).map { i in
            let t = Float(i) * 2 * .pi * turns / Float(count)
            let r: Float = 35 + sin(t * 5) * 0.8
            return Point(60 + cos(t) * r, 60 + sin(t) * r)
        }
    }

    static let circle: [Point] = (0...90).map { i in
        let t = Float(i) * 2 * .pi / 90
        let r: Float = 30 + sin(t * 7) * 0.6
        return Point(60 + cos(t) * r, 60 + sin(t) * r)
    }

    static let line: [Point] = (0...60).map { Point(Float($0) + 10, 30 + sin(Float($0)) * 0.7) }

    /// One stroke per shape kind, plus hand-drawn variants (seam, overshoot, wobble).
    static func fixtures() -> [Fixture] {
        let ellipse = (0...100).map { i -> Point in
            let t = Float(i) * 2 * .pi / 100
            let x = cos(t) * 40, y = sin(t) * 20
            return Point(60 + x * 0.8 - y * 0.6, 60 + x * 0.6 + y * 0.8)
        }
        let star = (0..<10).map { i -> Point in
            let t = Float(i) * .pi / 5
            let r: Float = i.isMultiple(of: 2) ? 40 : 20
            return Point(60 + r * cos(t), 60 + r * sin(t))
        }
        let heart = (0...100).map { i -> Point in
            let t = Float(i) * 2 * .pi / 100
            return Point(60 + 40 * pow(sin(t), 3), 60 - 2.5 * (13 * cos(t) - 5 * cos(2 * t) - 2 * cos(3 * t) - cos(4 * t)))
        }
        // Uneven, deep bumps between cusps on an oval, as a cloud is drawn by hand.
        let cusps = [0, 0.9, 2.0, 3.1, 4.1, 5.2].map { (t: Float) in Point(60 + 40 * cos(t), 60 + 25 * sin(t)) }
        var cloud: [Point] = []
        for (a, c) in zip(cusps, cusps.dropFirst() + [cusps[0]]) {
            let middle = (a + c) / 2, radius = simd_distance(a, c) / 2
            let along = (a - middle) / radius, outward = Point(c.y - a.y, a.x - c.x) / (2 * radius)
            cloud += (0..<20).map { i -> Point in
                let phi = Float(i) * .pi / 20
                return middle + (along * cos(phi) + outward * sin(phi)) * radius
            }
        }
        cloud.append(cloud[0])
        let shaft = (0...60).map { i -> Point in
            let t = Float(i) * .pi / 2 / 60
            return Point(20 + 60 * sin(t), 20 + 60 * (1 - cos(t)))
        }
        let curvedArrow = shaft + polyline([Point(80, 80), Point(65, 60), Point(80, 80), Point(95, 60)]).dropFirst()
        let hexagon = (0..<6).map { i -> Point in
            let t = Float(i) * .pi / 3 + 0.2
            let r: Float = 40 + [0, 3, -2, 2, -3, 1][i]
            return Point(60 + r * cos(t), 60 + r * sin(t))
        }
        let wobblyHexagon = loop(hexagon).enumerated().map { i, p in
            p + Point(sin(Float(i) * 0.9), cos(Float(i) * 1.3)) * 0.6
        }
        // Uneven corners skip the regular template and reach corner fitting.
        let pentagon = (0..<5).map { i -> Point in
            let t = Float(i) * 2 * .pi / 5 + 0.3
            let r: Float = 40 + [0, 3, -2, 2, -3][i]
            return Point(60 + r * cos(t), 60 + r * sin(t))
        }
        let wobblyPentagon = loop(pentagon).enumerated().map { i, p in
            p + Point(sin(Float(i) * 0.9), cos(Float(i) * 1.3)) * 0.6
        }
        return [
            Fixture(name: "line", kind: .line, points: line),
            Fixture(name: "arc", kind: .arc, points: Array(circle.prefix(50))),
            Fixture(name: "circle", kind: .circle, points: circle),
            Fixture(name: "circle with a seam", kind: .circle, points: ring(0.9)),
            Fixture(name: "circle with an overshoot", kind: .circle, points: ring(1.12)),
            Fixture(name: "ellipse", kind: .ellipse, points: ellipse),
            Fixture(name: "rectangle", kind: .rectangle,
                    points: polyline([Point(20, 20), Point(80, 20), Point(80, 60), Point(20, 60), Point(20, 20)])),
            Fixture(name: "rectangle with an overshoot", kind: .rectangle,
                    points: polyline([Point(20, 20), Point(80, 20), Point(80, 60), Point(20, 60), Point(20, 20), Point(40, 22)])),
            Fixture(name: "square", kind: .square,
                    points: polyline([Point(50, 10), Point(90, 50), Point(50, 90), Point(10, 50), Point(50, 10)])),
            Fixture(name: "triangle", kind: .triangle,
                    points: polyline([Point(20, 75), Point(50, 15), Point(80, 75), Point(20, 75)])),
            Fixture(name: "quadrilateral", kind: .quadrilateral,
                    points: polyline([Point(10, 20), Point(90, 30), Point(70, 80), Point(30, 70), Point(10, 20)])),
            Fixture(name: "pentagon", kind: .pentagon, points: loop(regular(5))),
            Fixture(name: "wobbly pentagon", kind: .pentagon, points: wobblyPentagon),
            Fixture(name: "hexagon", kind: .hexagon, points: loop(regular(6))),
            Fixture(name: "wobbly hexagon", kind: .hexagon, points: wobblyHexagon),
            Fixture(name: "octagon", kind: .regularPolygon, points: loop(regular(8))),
            Fixture(name: "arrow", kind: .arrow,
                    points: polyline([Point(10, 50), Point(90, 50), Point(70, 35), Point(90, 50), Point(70, 65)])),
            Fixture(name: "curved arrow", kind: .curvedArrow, points: Array(curvedArrow)),
            Fixture(name: "block arrow", kind: .blockArrow,
                    points: loop([Point(10, 40), Point(70, 40), Point(70, 20), Point(110, 55), Point(70, 90), Point(70, 70), Point(10, 70)])),
            Fixture(name: "speech bubble", kind: .speechBubble,
                    points: loop([Point(10, 10), Point(110, 10), Point(110, 70), Point(70, 70), Point(35, 95), Point(40, 70), Point(10, 70)])),
            Fixture(name: "star", kind: .star, points: loop(star)),
            Fixture(name: "heart", kind: .heart, points: heart),
            Fixture(name: "cloud", kind: .cloud, points: cloud)
        ]
    }

    // MARK: - Geometry

    static func distance(_ p: Point, to path: [Point]) -> Float {
        guard path.count > 1 else { return path.first.map { simd_distance(p, $0) } ?? .infinity }
        return zip(path, path.dropFirst()).map { a, b -> Float in
            let e = b - a, t = min(1, max(0, simd_dot(p - a, e) / max(0.000001, simd_length_squared(e))))
            return simd_distance(p, a + e * t)
        }.min()!
    }

    static func diagonal(_ points: [Point]) -> Float {
        let low = points.reduce(points[0]) { simd_min($0, $1) }
        let high = points.reduce(points[0]) { simd_max($0, $1) }
        return simd_distance(low, high)
    }

    static func matches(_ samples: [PointerSample], _ points: [Point], tolerance: Float) -> Bool {
        samples.count == points.count && zip(samples, points).allSatisfy { simd_distance($0.position, $1) <= tolerance }
    }

    /// `points` scaled by `scale` and turned by `angle` about `anchor`, as an adjusted shape.
    static func transformed(_ points: [Point], about anchor: Point, scale: Float, angle: Float) -> [Point] {
        let c = cos(angle), s = sin(angle)
        return points.map { p in
            let d = (p - anchor) * scale
            return anchor + Point(d.x * c - d.y * s, d.x * s + d.y * c)
        }
    }

    static let openKinds: Set<Kind> = [.line, .arc, .arrow, .curvedArrow]

    // MARK: - Hold on the pencil

    /// Draw → hold → jitter → scale → turn → clamp → back → lift, for one stroke and brush.
    static func checkHold(_ fixture: Fixture, instrument: DrawingInstrument) {
        let label = "\(fixture.name), \(instrument)"
        var style = PencilStyle.initial(for: instrument)
        style.color = SIMD4(0.8, 0.2, 0.3, 1)
        style.opacity = 0.7
        let input = samples(fixture.points)
        let tool = PencilTool()
        tool.begin(at: input[0], style: style)
        input.dropFirst().forEach { tool.update(with: $0) }
        let drawn = tool.activeStroke!
        precondition(tool.shapeState == .drawing && tool.recognizedShapeKind == nil, "\(label): snapped before the hold")

        // What the hold should produce; pencil and crayon get a coarser outline.
        let chordTolerance: Float = [.pencil, .crayon].contains(instrument) ? 0.1 : 0.02
        guard let expected = ShapeRecognizer.recognize(drawn.points, chordTolerance: chordTolerance) else {
            fatalError("\(label): nothing recognized")
        }
        precondition(expected.kind == fixture.kind, "\(label): expected \(fixture.kind), got \(expected.kind)")

        // The finger rests: the view asks for a shape.
        precondition(tool.recognizeShape(), "\(label): the hold did not snap")
        precondition(tool.shapeState == .snapped && tool.recognizedShapeKind == fixture.kind, "\(label): wrong state after the hold")
        let snapped = tool.activeStroke!
        precondition(snapped.id == drawn.id && snapped.style == style, "\(label): the snap must keep the gesture and its style")
        precondition(snapped.inputStream == nil && snapped.geometryRevision != drawn.geometryRevision,
                     "\(label): the snap must invalidate the live render stream")
        let outline = expected.points
        precondition(matches(snapped.points, outline, tolerance: 0), "\(label): the stroke is not the recognized outline")

        // Even pen: one pressure, time spread over the original gesture.
        let first = drawn.points[0], last = drawn.points[drawn.points.count - 1]
        precondition(snapped.points.allSatisfy { $0.pressure == first.pressure }, "\(label): uneven pressure")
        precondition(zip(snapped.points, snapped.points.dropFirst()).allSatisfy { $0.timestamp <= $1.timestamp },
                     "\(label): time runs backwards")
        precondition(abs(snapped.points[0].timestamp - first.timestamp) < 1e-9
                     && abs(snapped.points[snapped.points.count - 1].timestamp - last.timestamp) < 1e-6,
                     "\(label): the snapped stroke must keep the gesture's duration")

        // The shape lies where it was drawn.
        let drawnPath = drawn.points.map(\.position)
        let closes = !openKinds.contains(fixture.kind)
        let outlinePath = closes ? outline + [outline[0]] : outline
        let size = diagonal(drawnPath)
        let away = outline.map { distance($0, to: drawnPath) }.max()!
        let missed = drawnPath.map { distance($0, to: outlinePath) }.max()!
        precondition(away < size * 0.2 && missed < size * 0.2,
                     "\(label): the outline strays from the drawing (\(away), \(missed) of \(size))")

        // A second hold while snapped changes nothing.
        precondition(!tool.recognizeShape() && tool.activeStroke == snapped, "\(label): a second hold snapped again")

        // Hold jitter below the 2 pt tolerance leaves the shape alone.
        let hold = last.position
        var time = last.timestamp + 0.6
        func move(to position: Point) {
            time += 1.0 / 60
            tool.update(with: PointerSample(position: position, pressure: 1, timestamp: time))
        }
        move(to: hold + Point(1.2, -1.2))
        precondition(tool.shapeState == .snapped && tool.activeStroke == snapped, "\(label): hold jitter moved the shape")

        // Moving away scales the outline about its anchor.
        let anchor = expected.anchor, reach = hold - anchor
        precondition(simd_length(reach) > 4, "\(label): the hold is too close to the anchor to adjust")
        let tolerance = max(0.001, size * 0.0001)
        func expectAdjusted(scale: Float, angle: Float, _ step: String) {
            let points = tool.activeStroke!.points
            precondition(tool.shapeState == .adjusting, "\(label): not adjusting after \(step)")
            precondition(matches(points, transformed(outline, about: anchor, scale: scale, angle: angle), tolerance: tolerance),
                         "\(label): wrong outline after \(step)")
            precondition(zip(points, snapped.points).allSatisfy { $0.timestamp == $1.timestamp && $0.pressure == $1.pressure },
                         "\(label): adjusting must keep pressure and timing")
            precondition(tool.activeStroke!.id == drawn.id && tool.activeStroke!.style == style, "\(label): adjusting lost the gesture")
        }
        move(to: anchor + reach * 1.5)
        expectAdjusted(scale: 1.5, angle: 0, "scaling")
        // Each move starts from the snapped outline: turning now does not keep the scale.
        move(to: anchor + Point(-reach.y, reach.x))
        expectAdjusted(scale: 1, angle: .pi / 2, "turning")
        move(to: anchor + reach * 10)
        expectAdjusted(scale: 4, angle: 0, "scaling past the maximum")
        move(to: anchor + reach * 0.05)
        expectAdjusted(scale: 0.25, angle: 0, "scaling past the minimum")
        // Once adjusting, small moves count: returning to the hold restores the outline.
        move(to: hold)
        expectAdjusted(scale: 1, angle: 0, "returning to the hold")

        // Lifting commits the adjusted outline and resets the pencil.
        time += 1.0 / 60
        let finished = tool.end(at: PointerSample(position: anchor + reach * 2, pressure: 1, timestamp: time))!
        precondition(finished.id == drawn.id && finished.style == style, "\(label): lift lost the gesture")
        precondition(matches(finished.points, transformed(outline, about: anchor, scale: 2, angle: 0), tolerance: tolerance),
                     "\(label): lift did not commit the adjusted outline")
        precondition(tool.activeStroke == nil && tool.shapeState == .drawing && tool.recognizedShapeKind == nil,
                     "\(label): the pencil was not reset after lift")

        // The next stroke on the same pencil draws freehand again.
        let next = samples(line, start: time + 1)
        tool.begin(at: next[0], style: style)
        next.dropFirst().forEach { tool.update(with: $0) }
        precondition(tool.shapeState == .drawing && tool.activeStroke!.points.count == next.count
                     && tool.activeStroke!.inputStream != nil, "\(label): the next stroke is not freehand")
        tool.cancel()
    }

    /// Zoomed in, the view passes a smaller tolerance so the same finger jitter adjusts.
    static func checkZoomedTolerance() {
        let input = samples(circle)
        let tool = PencilTool()
        tool.begin(at: input[0], style: .initial(for: .monoline))
        input.dropFirst().forEach { tool.update(with: $0) }
        precondition(tool.recognizeShape(adjustmentTolerance: 0.5))
        let snapped = tool.activeStroke!
        tool.update(with: PointerSample(position: input.last!.position + Point(0.3, 0.2), pressure: 1, timestamp: 20))
        precondition(tool.shapeState == .snapped && tool.activeStroke == snapped, "Jitter under 0.5 pt adjusted")
        tool.update(with: PointerSample(position: input.last!.position + Point(0.8, 0.6), pressure: 1, timestamp: 21))
        precondition(tool.shapeState == .adjusting && tool.activeStroke != snapped, "A 1 pt move at 0.5 pt tolerance did not adjust")
    }

    /// Holds that must not snap leave the freehand stroke exactly as drawn and drawing goes on.
    static func checkHoldsWithoutSnap() {
        func expectNoSnap(_ points: [Point], _ instrument: DrawingInstrument, _ label: String) {
            let input = samples(points)
            let tool = PencilTool()
            tool.begin(at: input[0], style: .initial(for: instrument))
            input.dropFirst().forEach { tool.update(with: $0) }
            let drawn = tool.activeStroke!
            precondition(!tool.recognizeShape(), "\(label): snapped")
            precondition(tool.shapeState == .drawing && tool.recognizedShapeKind == nil && tool.activeStroke == drawn,
                         "\(label): a failed hold changed the stroke")
            let more = PointerSample(position: points.last! + Point(5, 5), pressure: 0.5, timestamp: 99)
            tool.update(with: more)
            precondition(tool.activeStroke!.points.count == drawn.points.count + 1 && tool.activeStroke!.points.last == more
                         && tool.activeStroke!.inputStream == drawn.inputStream, "\(label): drawing did not go on after the hold")
        }
        expectNoSnap(polyline([Point(10, 10), Point(80, 80), Point(10, 80), Point(80, 10), Point(10, 10)]), .monoline, "crossed loop")
        expectNoSnap(polyline([Point(10, 10), Point(80, 10), Point(10, 10), Point(80, 10)]), .monoline, "back and forth")
        expectNoSnap([Point(10, 10), Point(10.5, 10), Point(10.2, 10.4)], .monoline, "dot")
        expectNoSnap(circle, .eraser, "eraser circle")
        expectNoSnap(circle, .blur, "blur circle")

        let tool = PencilTool()
        precondition(!tool.recognizeShape(), "Hold without a stroke snapped")
        tool.begin(at: samples(line)[0], style: .initial(for: .monoline))
        tool.cancel()
        precondition(!tool.recognizeShape(), "Hold after cancel snapped")
    }

    /// The finger rests too early, then keeps drawing and rests again.
    static func checkEarlyHold() {
        let input = samples(line)
        let tool = PencilTool()
        tool.begin(at: input[0], style: .initial(for: .monoline))
        input[1..<5].forEach { tool.update(with: $0) }
        precondition(!tool.recognizeShape(), "A 4 pt stroke snapped")
        input[5...].forEach { tool.update(with: $0) }
        precondition(tool.activeStroke!.points.count == input.count, "Drawing after an early hold lost samples")
        precondition(tool.recognizeShape() && tool.recognizedShapeKind == .line, "The second hold did not snap the line")
    }

    // MARK: - Hold through the canvas: commit and Undo/Redo

    @MainActor static func checkHistory() {
        // Drawing and the shape correction are two Undo steps.
        let canvas = CanvasController(persistsPreferences: false)
        canvas.selectInstrument(.monoline)
        let input = samples(circle)
        canvas.beginStroke(at: input[0])
        input.dropFirst().forEach { canvas.continueStroke(at: $0) }
        let freehand = canvas.activeStroke!.points
        precondition(canvas.recognizeActiveShape() && canvas.isShapeSnapped && canvas.recognizedShapeKind == .circle,
                     "The canvas did not snap the circle")
        let outline = canvas.activeStroke!.points
        precondition(!canvas.recognizeActiveShape(), "The canvas snapped twice")
        canvas.endStroke(at: input[input.count - 1])
        precondition(!canvas.isShapeSnapped && canvas.activeStroke == nil, "Lift left the canvas snapped")
        precondition(canvas.document.strokes.map(\.points) == [outline], "Lift did not commit the circle")
        precondition(canvas.undoCount == 2, "Expected separate steps for drawing and snapping")
        canvas.undo()
        precondition(canvas.document.strokes.map(\.points) == [freehand], "Undo did not restore the freehand stroke")
        canvas.undo()
        precondition(canvas.document.strokes.isEmpty && !canvas.canUndo, "Second Undo did not clear the stroke")
        canvas.redo()
        precondition(canvas.document.strokes.map(\.points) == [freehand], "Redo did not restore the freehand stroke")
        canvas.redo()
        precondition(canvas.document.strokes.map(\.points) == [outline] && !canvas.canRedo, "Redo did not restore the circle")

        // A hold that does not snap commits one freehand step.
        let scribble = CanvasController(persistsPreferences: false)
        scribble.selectInstrument(.monoline)
        let crossed = samples(polyline([Point(10, 10), Point(80, 80), Point(10, 80), Point(80, 10), Point(10, 10)]))
        scribble.beginStroke(at: crossed[0])
        crossed.dropFirst().forEach { scribble.continueStroke(at: $0) }
        precondition(!scribble.recognizeActiveShape() && !scribble.isShapeSnapped, "The canvas snapped a scribble")
        scribble.endStroke(at: crossed[crossed.count - 1])
        precondition(scribble.document.strokes.count == 1 && scribble.undoCount == 1, "A scribble must be one step")

        // Cancelling after a snap commits nothing.
        let cancelled = CanvasController(persistsPreferences: false)
        cancelled.selectInstrument(.monoline)
        cancelled.beginStroke(at: input[0])
        input.dropFirst().forEach { cancelled.continueStroke(at: $0) }
        precondition(cancelled.recognizeActiveShape())
        cancelled.cancelStroke()
        precondition(cancelled.document.strokes.isEmpty && !cancelled.canUndo && !cancelled.isShapeSnapped,
                     "Cancel after a snap left history or a stroke")
        // The next stroke after the cancel is a freehand stroke with a single step.
        let next = samples(line)
        cancelled.beginStroke(at: next[0])
        next.dropFirst().forEach { cancelled.continueStroke(at: $0) }
        cancelled.endStroke(at: next[next.count - 1])
        precondition(cancelled.document.strokes.count == 1 && cancelled.undoCount == 1, "A stale snap leaked into the next stroke")
    }

    @MainActor static func main() {
        let all = fixtures()
        precondition(Set(all.map(\.kind)).count == 18, "Every shape kind needs a fixture")
        for fixture in all {
            for instrument in [DrawingInstrument.monoline, .pencil, .marker] {
                checkHold(fixture, instrument: instrument)
            }
        }
        checkZoomedTolerance()
        checkHoldsWithoutSnap()
        checkEarlyHold()
        checkHistory()
        print("PASS: draw-and-hold for \(all.count) strokes × 3 brushes, jitter, adjustment, lift, failed holds and Undo/Redo")
    }
}
