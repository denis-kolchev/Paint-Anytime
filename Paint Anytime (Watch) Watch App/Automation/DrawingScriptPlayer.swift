import Combine
import SwiftUI

@MainActor
final class DrawingScriptPlayer: ObservableObject {
    @Published private(set) var session = DrawingSessionController(canvas: CanvasController(persistsPreferences: false))
    @Published private(set) var isPlaying = false
    @Published private(set) var completed = 0
    @Published private(set) var message: String?
    @Published private(set) var sessionID = UUID()
    @Published private(set) var outcome = "idle"
    private(set) var acceptedCommands = 0
    private var expandedPoints = 0
    private var acceptedDuration = 0.0

    func renewConnection() { sessionID = UUID() }

    func undoFromConnection() {
        session.canvas.undo()
        outcome = "completed"
        message = nil
    }

    func reset() {
        guard !isPlaying, !session.isSavingDrawing else { return }
        session = DrawingSessionController(canvas: CanvasController(persistsPreferences: false))
        sessionID = UUID()
        acceptedCommands = 0
        expandedPoints = 0
        acceptedDuration = 0
        completed = 0
        outcome = "idle"
        message = nil
    }
    private var task: Task<Void, Never>?

    func play(_ script: DrawingScript) {
        do { try execute(script, replacing: true) }
        catch { message = error.localizedDescription }
    }

    func execute(_ script: DrawingScript, replacing: Bool) throws {
        guard !isPlaying, !session.isSavingDrawing else {
            throw DrawingScript.Invalid.message("The canvas is busy.")
        }
        try script.validate(initialLayers: replacing ? 1 : session.canvas.document.layers.count)
        guard replacing || acceptedCommands + script.commands.count <= 1000 else {
            throw DrawingScript.Invalid.message("Live session command budget reached. Save and start a new session on the watch.")
        }
        if !replacing, let size = session.canvas.document.canvasSize,
           (Int(size.width) != script.width || Int(size.height) != script.height) {
            throw DrawingScript.Invalid.message("Batch canvas dimensions do not match the live canvas.")
        }
        let size = CGSize(width: script.width, height: script.height)
        // Prepare all geometry before any mutation; cap expanded work across the entire batch.
        var prepared: [Int: [DrawingPathSampler.Point]] = [:]
        var total = 0
        for (index, command) in script.commands.enumerated() where command.op == "draw_path" || command.op == "draw_stroke" {
            let points = try DrawingPathSampler.sample(command, width: Float(script.width), height: Float(script.height))
            total += points.count
            guard total <= 40000 else { throw DrawingScript.Invalid.message("Batch exceeds the expanded geometry budget.") }
            prepared[index] = points
        }
        let duration = script.commands.filter { $0.op == "draw_path" || $0.op == "draw_stroke" }
            .reduce(0.0) { $0 + ($1.duration ?? 1) }
        guard replacing || (expandedPoints + total <= 100000 && acceptedDuration + duration <= 600) else {
            throw DrawingScript.Invalid.message("Live session geometry or duration budget reached. Save and start a new canvas.")
        }
        for command in script.commands where command.op == "set_brush" {
            guard let name = command.brush, let instrument = Self.brushes[name],
                  AppReleaseFeatures.current.allows(instrument),
                  let width = command.width, width <= instrument.maximumWidth else {
                throw DrawingScript.Invalid.message("This brush or width is unavailable in this app version.")
            }
        }
        if replacing {
            reset()
        }
        if session.canvas.document.canvasSize == nil {
            var document = CanvasDocument()
            document.canvasSize = size
            session.canvas.load(document)
        }
        acceptedCommands += script.commands.count
        expandedPoints += total
        acceptedDuration += duration
        completed = 0
        message = nil
        isPlaying = true
        outcome = "running"
        let geometry = prepared
        task = Task { [weak self] in
            guard let self else { return }
            defer { self.isPlaying = false; self.task = nil }
            do {
                for (index, command) in script.commands.enumerated() {
                    try Task.checkCancellation()
                    switch command.op {
                    case "set_brush":
                        guard let name = command.brush, let instrument = Self.brushes[name],
                              let color = command.color, let width = command.width else { continue }
                        var style = PencilStyle.initial(for: instrument)
                        style.color = SIMD4(color[0], color[1], color[2], 1)
                        style.width = width
                        style.opacity = command.opacity ?? 1
                        session.canvas.pencilStyle = style
                    case "add_layer": session.canvas.addLayer()
                    case "select_layer":
                        if let index = command.layer { session.canvas.selectLayer(session.canvas.document.layers[index].id) }
                    case "draw_stroke", "draw_path":
                        if let points = geometry[index] { try await draw(points, duration: command.duration ?? 1) }
                    default: break // Rejected by validation before touching the canvas.
                    }
                    completed += 1
                    await Task.yield()
                }
                outcome = "completed"
            } catch is CancellationError {
                outcome = "cancelled"
                session.canvas.cancelStroke()
            } catch {
                outcome = "failed"
                session.canvas.cancelStroke()
                message = error.localizedDescription
            }
        }
    }

    func stop() { task?.cancel() }

    private func draw(_ points: [DrawingPathSampler.Point], duration: Double) async throws {
        guard let first = points.first, let last = points.last else { return }
        let origin = ProcessInfo.processInfo.systemUptime
        let clock = ContinuousClock()
        let began = clock.now
        let frames = max(1, Int(ceil(duration * 30)))
        var next = 1
        func sample(_ point: DrawingPathSampler.Point, time: Double) -> PointerSample {
            PointerSample(position: point.position, pressure: point.pressure, timestamp: origin + time)
        }
        session.canvas.beginStroke(at: sample(first, time: 0))
        var frame = 1
        while frame <= frames {
            let scheduled = duration * Double(frame) / Double(frames)
            // Absolute deadlines; skip missed presentation frames, never geometric vertices.
            try await clock.sleep(until: began.advanced(by: .seconds(scheduled)))
            try Task.checkCancellation()
            let elapsed = began.duration(to: clock.now).components
            let seconds = Double(elapsed.seconds) + Double(elapsed.attoseconds) / 1e18
            let time = min(duration, max(scheduled, seconds))
            let distance = last.distance * Float(time / duration)
            // Preserve every geometric vertex, but batch their updates into a single wakeup.
            while next < points.count && points[next].distance <= distance {
                let pointTime = last.distance > 0 ? duration * Double(points[next].distance / last.distance) : time
                session.canvas.continueStroke(at: sample(points[next], time: pointTime))
                next += 1
                if next % 128 == 0 { await Task.yield(); try Task.checkCancellation() }
            }
            if time >= duration { session.canvas.endStroke(at: sample(last, time: duration)) }
            else if next < points.count {
                let a = points[next - 1], b = points[next]
                let span = b.distance - a.distance
                let t = span > 0 ? (distance - a.distance) / span : 1
                let interpolated = DrawingPathSampler.Point(position: a.position + (b.position - a.position) * t,
                    pressure: a.pressure + (b.pressure - a.pressure) * t)
                session.canvas.continueStroke(at: sample(interpolated, time: time))
            }
            frame = max(frame + 1, Int(floor(time / duration * Double(frames))) + 1)
        }
    }

    private static let brushes: [String: DrawingInstrument] = [
        "monoline": .monoline, "pen": .pen, "fountainPen": .fountainPen,
        "marker": .marker, "pencil": .pencil, "crayon": .crayon,
        "reed": .reed, "watercolor": .watercolor, "eraser": .eraser
    ]
}
