import CoreGraphics
import Darwin
import Foundation
import ImageIO
import UniformTypeIdentifiers

/// Fuzzes sequences of edits through `CanvasController`: strokes (including cancel, shape
/// snapping and interruptions mid-stroke), fills, layer edits, merges, lasso edits, Canvas
/// size, the frame, the paper, Clear, Undo/Redo, history companion steps and save/load.
///
/// A reference model of the history (a stack of document snapshots with a cursor) is
/// checked after every operation and every Undo/Redo step, so a lost, extra or wrong
/// step is found where it happens, not only at the end of a sequence. Stages:
///   1  controller, model, structural invariants, JSON and project round trip;
///   2  plus layer merges (`LayerMerge`) and lasso edits (`WatchLassoBuilder`);
///   3  plus pictures: the long-lived renderer the canvas uses (layer caches, history
///      frames, live stroke) against a fresh render of the same document, and the
///      look of merged layers against the layers before the merge.
/// Failing sequences are shrunk and saved as JSON; `--replay` runs them again.
/// Run through `Tests/fuzz-history.sh`.

// MARK: - Random numbers

struct SplitMix64: RandomNumberGenerator {
    var state: UInt64
    mutating func next() -> UInt64 {
        state &+= 0x9E37_79B9_7F4A_7C15
        var z = state
        z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
        z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
        return z ^ (z >> 31)
    }
    mutating func int(_ range: ClosedRange<Int>) -> Int { Int.random(in: range, using: &self) }
    mutating func float(_ range: ClosedRange<Float>) -> Float { Float.random(in: range, using: &self) }
    mutating func chance(_ probability: Double) -> Bool { Double.random(in: 0..<1, using: &self) < probability }
    mutating func pick<T>(_ values: [T]) -> T { values[int(0...values.count - 1)] }
}

// MARK: - Operations

/// Layers are addressed by index modulo the current count, never by UUID, so a saved
/// sequence replays and shrinks the same way in a new process.
struct StrokeSpec: Codable, Equatable {
    enum Finish: String, Codable {
        /// Lift the finger at the last point.
        case lift
        case cancel
        /// Snap to a shape before the lift: two history steps when a shape is found.
        case shape
        /// Undo while the finger is still down, then lift.
        case undoMidStroke
        /// Select another layer while drawing (cancels the stroke), then lift.
        case selectLayerMidStroke
    }
    var instrument: Int
    var objectEraser: Bool
    var width: Float
    var opacity: Float
    var color: [Float]
    var blend: String
    /// x, y, pressure.
    var points: [[Float]]
    var finish: Finish
    var layer: Int
}

enum LassoAction: Codable, Equatable {
    /// Moves the selection by (dx, dy), turning it by `angle` and scaling it by `scale` around its centre.
    case transform(dx: Float, dy: Float, angle: Float, scale: Float)
    case mirror
    case delete
    case duplicate
    case moveLayer(offset: Int)
}

struct LassoSpec: Codable, Equatable {
    var area: Bool
    var polygon: [[Float]]
    var actions: [LassoAction]
    /// When set, the outline is a rectangle around this stroke of the selected layer
    /// (index modulo the count) instead of `polygon`; random outlines rarely select anything.
    var target: Int? = nil
}

enum LayerProperty: Codable, Equatable {
    case visible(Bool)
    case opacity(Float)
    case locksTransparency(Bool)
    case clips(Bool)
}

enum Op: Codable, Equatable {
    case stroke(StrokeSpec)
    case fill(rects: [[Float]], color: [Float])
    case addLayer
    case deleteLayer(Int)
    case deleteLayers([Int])
    case duplicateLayers([Int])
    case mergeLayers([Int])
    case moveLayer(Int, to: Int)
    case selectLayer(Int)
    case layer(Int, LayerProperty)
    case lasso(LassoSpec)
    case adjustCanvas(width: Float, height: Float, resample: Bool, x: Float, y: Float, turns: Int)
    case frame(width: Float, ratio: Float, color: [Float])
    case backgroundColor([Float])
    case backgroundVisible(Bool)
    case clear
    case undo(Int)
    case redo(Int)
    case companion(Int)
    case saveLoad

    var name: String {
        switch self {
        case .stroke(let spec): "stroke(\(DrawingInstrument(rawValue: spec.instrument).map { "\($0)" } ?? "?"), \(spec.finish.rawValue))"
        case .fill: "fill"
        case .addLayer: "addLayer"
        case .deleteLayer: "deleteLayer"
        case .deleteLayers: "deleteLayers"
        case .duplicateLayers: "duplicateLayers"
        case .mergeLayers: "mergeLayers"
        case .moveLayer: "moveLayer"
        case .selectLayer: "selectLayer"
        case .layer(_, let property): "layer(\(property))"
        case .lasso(let spec): "lasso(\(spec.area ? "area" : "strokes"), \(spec.actions.count) actions)"
        case .adjustCanvas: "adjustCanvas"
        case .frame: "frame"
        case .backgroundColor: "backgroundColor"
        case .backgroundVisible: "backgroundVisible"
        case .clear: "clear"
        case .undo(let count): "undo(\(count))"
        case .redo(let count): "redo(\(count))"
        case .companion: "companion"
        case .saveLoad: "saveLoad"
        }
    }
}

struct RunConfig: Codable {
    var width: Double
    var height: Double
    var scale: Double
    var stage: Int
    var renderTolerance: Int
    var mergeTolerance: Int
    var roundTripEveryStep: Bool
    /// Render a frame with the live stroke halfway through each stroke (nil: yes), as the
    /// canvas does while the finger moves; it primes the renderer's incremental stroke caches.
    var liveFrames: Bool? = nil
}

struct Reproducer: Codable {
    var kind: String
    var message: String
    var opIndex: Int
    var config: RunConfig
    var ops: [Op]
}

// MARK: - Generator

struct Generator {
    var rng: SplitMix64
    let config: RunConfig

    private var size: (w: Float, h: Float) { (Float(config.width), Float(config.height)) }

    mutating func color() -> [Float] {
        rng.chance(0.2) ? [rng.float(0...1), rng.float(0...1), rng.float(0...1), rng.float(0.1...1)]
            : [rng.float(0...1), rng.float(0...1), rng.float(0...1), 1]
    }

    mutating func point(margin: Float = 10) -> SIMD2<Float> {
        SIMD2(rng.float(-margin...size.w + margin), rng.float(-margin...size.h + margin))
    }

    mutating func indices() -> [Int] { (0..<rng.int(1...3)).map { _ in rng.int(0...7) } }

    mutating func sequence(length: Int) -> [Op] {
        var ops: [Op] = []
        while ops.count < length { ops.append(operation()) }
        // Often end by undoing everything and redoing it: the pasted invariants.
        if rng.chance(0.4) { ops.append(.undo(1_000)) }
        if rng.chance(0.3) { ops.append(.redo(1_000)) }
        return ops
    }

    mutating func operation() -> Op {
        let roll = rng.int(0...99)
        let rasterOps = config.stage >= 2
        switch roll {
        case 0..<30: return .stroke(stroke())
        case 30..<34: return .fill(rects: (0..<rng.int(1...4)).map { _ in
            let p = point(margin: 0)
            return [p.x, p.y, rng.float(1...size.w / 2), rng.float(1...4)]
        }, color: color())
        case 34..<38: return .addLayer
        case 38..<40: return .deleteLayer(rng.int(0...7))
        case 40..<41: return .deleteLayers(indices())
        case 41..<43: return .duplicateLayers(indices())
        case 43..<47 where rasterOps: return .mergeLayers(indices() + [rng.int(0...7)])
        case 47..<49: return .moveLayer(rng.int(0...7), to: rng.int(0...7))
        case 49..<52: return .selectLayer(rng.int(0...7))
        case 52..<58:
            let property: LayerProperty
            switch rng.int(0...3) {
            case 0: property = .visible(rng.chance(0.7))
            case 1:
                let random = rng.float(0...1)
                property = .opacity(rng.pick([0, 0.25, 0.5, 1, random]))
            case 2: property = .locksTransparency(rng.chance(0.5))
            default: property = .clips(rng.chance(0.7))
            }
            return .layer(rng.int(0...7), property)
        case 58..<66 where rasterOps: return .lasso(lasso())
        case 66..<69:
            return .adjustCanvas(width: Float(rng.int(16...128)), height: Float(rng.int(16...128)),
                                 resample: rng.chance(0.5), x: Float(rng.int(-20...20)), y: Float(rng.int(-20...20)),
                                 turns: rng.chance(0.6) ? 0 : rng.int(-1...5))
        case 69..<72: return .frame(width: rng.chance(0.2) ? 0 : rng.float(1...20), ratio: rng.float(0...0.5), color: color())
        case 72..<74: return .backgroundColor(color())
        case 74..<76: return .backgroundVisible(rng.chance(0.5))
        case 76..<77: return .clear
        case 77..<89: return .undo(rng.chance(0.8) ? rng.int(1...3) : rng.int(4...40))
        case 89..<95: return .redo(rng.chance(0.8) ? rng.int(1...3) : rng.int(4...40))
        case 95..<97: return .companion(rng.int(0...3))
        case 97..<100: return .saveLoad
        default: return .stroke(stroke())
        }
    }

    mutating func stroke() -> StrokeSpec {
        let instruments = DrawingInstrument.allCases.filter { $0 != .fill }
        let instrument = rng.chance(0.3) ? DrawingInstrument.monoline : rng.pick(instruments)
        let finish: StrokeSpec.Finish
        switch rng.int(0...19) {
        case 0...1: finish = .cancel
        case 2...4: finish = .shape
        case 5: finish = .undoMidStroke
        case 6: finish = .selectLayerMidStroke
        default: finish = .lift
        }
        var points: [[Float]] = []
        if finish == .shape || rng.chance(0.1) {
            // A closed outline the recognizer can snap: a circle or a rectangle.
            let center = point(margin: -10)
            let radius = rng.float(6...max(7, min(size.w, size.h) / 2))
            let rectangle = rng.chance(0.5)
            let count = rng.int(16...40)
            for index in 0...count {
                let t = Float(index) / Float(count) * 2 * .pi
                var p = SIMD2(cos(t), sin(t))
                if rectangle { p = p / max(abs(p.x), abs(p.y)) }
                p = center + p * radius + SIMD2(rng.float(-1...1), rng.float(-1...1))
                points.append([p.x, p.y, rng.float(0.3...1)])
            }
        } else {
            var p = point()
            for _ in 0..<rng.int(1...24) {
                points.append([p.x, p.y, rng.float(0.1...1)])
                p += SIMD2(rng.float(-14...14), rng.float(-14...14))
            }
        }
        return StrokeSpec(instrument: instrument.rawValue, objectEraser: instrument == .eraser && rng.chance(0.5),
                          width: rng.chance(0.8) ? rng.float(1...12) : rng.float(12...40),
                          opacity: rng.chance(0.7) ? 1 : rng.float(0.1...1), color: color(),
                          blend: rng.chance(0.6) ? ColorBlendingMode.hybrid.rawValue : rng.pick(ColorBlendingMode.allCases).rawValue,
                          points: points, finish: finish, layer: rng.int(0...7))
    }

    mutating func lasso() -> LassoSpec {
        var polygon: [[Float]] = []
        if rng.chance(0.5) {
            let a = point(), b = point()
            polygon = [[a.x, a.y], [b.x, a.y], [b.x, b.y], [a.x, b.y]]
        } else {
            let center = point(margin: 0)
            let count = rng.int(3...8)
            for index in 0..<count {
                let t = Float(index) / Float(count) * 2 * .pi
                let r = rng.float(4...max(5, size.w / 2))
                polygon.append([center.x + cos(t) * r, center.y + sin(t) * r])
            }
        }
        var actions: [LassoAction] = []
        for _ in 0..<rng.int(1...3) {
            switch rng.int(0...9) {
            case 0...4:
                actions.append(.transform(dx: rng.float(-20...20), dy: rng.float(-20...20),
                                          angle: rng.chance(0.5) ? 0 : rng.float(-3.2...3.2),
                                          scale: rng.chance(0.6) ? 1 : rng.float(0.3...2.5)))
            case 5: actions.append(.mirror)
            case 6: actions.append(.duplicate)
            case 7: actions.append(.moveLayer(offset: rng.chance(0.5) ? 1 : -1))
            default: actions.append(.delete)
            }
        }
        return LassoSpec(area: rng.chance(0.5), polygon: polygon, actions: actions,
                         target: rng.chance(0.6) ? rng.int(0...15) : nil)
    }
}

// MARK: - Model and checks

final class FakeCompanion: CanvasHistoryCompanion {
    var value = 0
    var historyState: AnyHashable { AnyHashable(value) }
    func restoreHistoryState(_ state: AnyHashable) { value = (state.base as? Int) ?? -1 }
}

/// One history state. A nil document is a step the model cannot predict (the freehand
/// stroke before a shape snapped): it is taken from the controller when reached.
struct HistoryState: Equatable {
    var document: CanvasDocument?
    var companion: Int
}

struct Finding: Error {
    let kind: String
    let message: String
    let opIndex: Int
    var images: [(name: String, image: CGImage)] = []
}

private let sharedDefaultsSuite = "PaintAnytimeHistoryFuzz"
private let sharedDefaults: UserDefaults = {
    let defaults = UserDefaults(suiteName: sharedDefaultsSuite)!
    defaults.removePersistentDomain(forName: sharedDefaultsSuite)
    return defaults
}()

private let tinyPNG: Data = {
    let context = CGContext(data: nil, width: 1, height: 1, bitsPerComponent: 8, bytesPerRow: 4,
                            space: CGColorSpace(name: CGColorSpace.sRGB)!,
                            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
    return pngData(context.makeImage()!) ?? Data()
}()

func pngData(_ image: CGImage) -> Data? {
    let data = NSMutableData()
    guard let destination = CGImageDestinationCreateWithData(data, UTType.png.identifier as CFString, 1, nil) else { return nil }
    CGImageDestinationAddImage(destination, image, nil)
    return CGImageDestinationFinalize(destination) ? data as Data : nil
}

/// RGBA8, premultiplied, sRGB: both renders are compared in one layout.
private func rgba(_ image: CGImage) -> [UInt8]? {
    let width = image.width, height = image.height
    var bytes = [UInt8](repeating: 0, count: width * height * 4)
    let drawn = bytes.withUnsafeMutableBytes { buffer -> Bool in
        guard let space = CGColorSpace(name: CGColorSpace.sRGB),
              let context = CGContext(data: buffer.baseAddress, width: width, height: height, bitsPerComponent: 8,
                                      bytesPerRow: width * 4, space: space,
                                      bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return false }
        context.setBlendMode(.copy)
        context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
        return true
    }
    return drawn ? bytes : nil
}

/// Nil when the images match within `tolerance` per channel; otherwise a description.
private func imageDifference(_ a: CGImage, _ b: CGImage, tolerance: Int) -> String? {
    guard a.width == b.width, a.height == b.height else {
        return "size \(a.width)×\(a.height) vs \(b.width)×\(b.height)"
    }
    guard let x = rgba(a), let y = rgba(b) else { return "could not read pixels" }
    var differing = 0, largest = 0, first: Int?
    for index in x.indices {
        let delta = abs(Int(x[index]) - Int(y[index]))
        if delta > tolerance {
            differing += 1
            if first == nil { first = index }
        }
        largest = max(largest, delta)
    }
    guard differing > 0, let first else { return nil }
    let pixel = first / 4
    return "\(differing) channel values differ by more than \(tolerance) (max \(largest)), first at x \(pixel % a.width), y \(pixel / a.width)"
}

private func finite(_ v: SIMD2<Float>) -> Bool { v.x.isFinite && v.y.isFinite }
private func finite(_ v: SIMD4<Float>) -> Bool { v.x.isFinite && v.y.isFinite && v.z.isFinite && v.w.isFinite }
private func finite(_ r: CGRect) -> Bool {
    r.origin.x.isFinite && r.origin.y.isFinite && r.size.width.isFinite && r.size.height.isFinite
}

private func nonFiniteField(_ stroke: Stroke) -> String? {
    if stroke.points.contains(where: { !finite($0.position) || !$0.pressure.isFinite || !$0.timestamp.isFinite }) { return "points" }
    let t = stroke.transform
    if ![t.a, t.b, t.c, t.d, t.tx, t.ty].allSatisfy(\.isFinite) { return "transform" }
    if let rects = stroke.fillRects, !rects.allSatisfy(finite) { return "fillRects" }
    if let raster = stroke.raster, !finite(raster.bounds) { return "raster.bounds" }
    if !stroke.excludedAreas.allSatisfy({ $0.allSatisfy(finite) }) { return "excludedAreas" }
    if !stroke.style.width.isFinite || !stroke.style.opacity.isFinite || !finite(stroke.style.color) { return "style" }
    for eraser in stroke.erasures { if let field = nonFiniteField(eraser) { return "erasures.\(field)" } }
    return nil
}

/// Where two documents differ, for messages.
func difference(_ a: CanvasDocument, _ b: CanvasDocument) -> String {
    var notes: [String] = []
    if a.id != b.id { notes.append("document id") }
    if a.canvasSize != b.canvasSize { notes.append("canvasSize \(String(describing: a.canvasSize)) vs \(String(describing: b.canvasSize))") }
    if a.resolution != b.resolution { notes.append("resolution") }
    if a.backgroundColor != b.backgroundColor { notes.append("backgroundColor") }
    if a.backgroundIsVisible != b.backgroundIsVisible { notes.append("backgroundIsVisible") }
    if a.frame != b.frame { notes.append("frame \(String(describing: a.frame)) vs \(String(describing: b.frame))") }
    if a.metadata != b.metadata { notes.append("metadata") }
    if a.layers.count != b.layers.count { notes.append("layer count \(a.layers.count) vs \(b.layers.count)") }
    for (index, (x, y)) in zip(a.layers, b.layers).enumerated() where x != y {
        var fields: [String] = []
        if x.id != y.id { fields.append("id") }
        if x.name != y.name { fields.append("name") }
        if x.isVisible != y.isVisible { fields.append("isVisible") }
        if x.opacity != y.opacity { fields.append("opacity \(x.opacity) vs \(y.opacity)") }
        if x.locksTransparency != y.locksTransparency { fields.append("locksTransparency") }
        if x.clipsToLayerBelow != y.clipsToLayerBelow { fields.append("clipsToLayerBelow \(x.clipsToLayerBelow) vs \(y.clipsToLayerBelow)") }
        if x.strokes.count != y.strokes.count {
            fields.append("stroke count \(x.strokes.count) vs \(y.strokes.count)")
        } else if let match = zip(x.strokes, y.strokes).enumerated().first(where: { $0.element.0 != $0.element.1 }) {
            let position = match.offset
            let (s, t) = match.element
            var parts: [String] = []
            if s.id != t.id { parts.append("id") }
            if s.points != t.points { parts.append("points") }
            if s.style != t.style { parts.append("style") }
            if s.locksTransparency != t.locksTransparency { parts.append("locksTransparency") }
            if s.transform != t.transform { parts.append("transform") }
            if s.raster != t.raster { parts.append("raster") }
            if s.excludedAreas != t.excludedAreas { parts.append("excludedAreas") }
            if s.erasures != t.erasures { parts.append("erasures") }
            if s.fillRects != t.fillRects { parts.append("fillRects") }
            fields.append("stroke \(position) (\(parts.joined(separator: ", ")))")
        }
        notes.append("layer \(index): \(fields.joined(separator: ", "))")
        if notes.count >= 6 { break }
    }
    return notes.isEmpty ? "no field differs" : notes.joined(separator: "; ")
}

private func summary(_ document: CanvasDocument) -> String {
    "\(document.layers.count) layers, \(document.strokes.count) strokes"
}

private let stableEncoder: JSONEncoder = {
    let encoder = JSONEncoder()
    encoder.outputFormatting = [.sortedKeys]
    return encoder
}()

// MARK: - Execution

/// Runs one sequence on a fresh controller, renderer and lasso builder.
@MainActor
final class Execution {
    let config: RunConfig
    /// Whether a finding of this kind ends the sequence; otherwise it is counted and the
    /// run continues (resynchronizing the model when the finding left it behind).
    let stops: (String) -> Bool
    /// Prints the layers after every operation (`--trace` with `--replay`).
    var traces = false
    let controller = CanvasController(defaults: sharedDefaults, persistsPreferences: false)
    let companion = FakeCompanion()
    let renderer = WatchArtworkRenderer()
    let builder = WatchLassoBuilder()
    private(set) var counts: [String: Int] = [:]
    /// Coverage: how often each kind of work actually happened.
    private(set) var events: [String: Int] = [:]
    private func note(_ event: String) { events[event, default: 0] += 1 }
    private var past: [HistoryState] = []
    private var current = HistoryState(document: nil, companion: 0)
    private var future: [HistoryState] = []
    private var opIndex = 0
    private var renderedRevision: UInt64?

    init(config: RunConfig, stops: @escaping (String) -> Bool) {
        self.config = config
        self.stops = stops
        controller.historyCompanion = companion
        var document = CanvasDocument()
        document.canvasSize = CGSize(width: config.width, height: config.height)
        controller.load(document)
        current = HistoryState(document: controller.document, companion: 0)
    }

    var canvasSize: CGSize { controller.document.size(fallback: CGSize(width: config.width, height: config.height)) }
    var scale: CGFloat { CGFloat(config.scale) }

    func run(_ ops: [Op]) async -> Finding? {
        do {
            try await checkpoint()
            for (index, op) in ops.enumerated() {
                opIndex = index
                if traces { print("#\(index) \(op.name)") }
                try await perform(op)
                if traces { trace() }
            }
        } catch let finding as Finding {
            return finding
        } catch {
            return Finding(kind: "harness-error", message: "\(error)", opIndex: opIndex)
        }
        return nil
    }

    private func trace() {
        let document = controller.document
        print("   selected \(controller.selectedLayerIndex), undo \(controller.undoCount), frame \(document.frame.map { "\($0.width)" } ?? "none")")
        for (index, layer) in document.layers.enumerated().reversed() {
            let strokes = layer.strokes.map { stroke -> String in
                var text = "\(stroke.style.instrument)/\(stroke.style.blendingMode.rawValue)"
                if stroke.raster != nil { text += "+raster" }
                if stroke.transform != .identity { text += "+transform" }
                return text
            }
            print("   [\(index)] \(layer.name) visible \(layer.isVisible) opacity \(layer.opacity) clips \(layer.clipsToLayerBelow)"
                  + " lock \(layer.locksTransparency): \(strokes.joined(separator: ", "))")
        }
    }

    // MARK: Reporting

    private func report(_ kind: String, _ message: String, images: [(String, CGImage)] = []) throws {
        counts[kind, default: 0] += 1
        guard stops(kind) else { return }
        throw Finding(kind: kind, message: message, opIndex: opIndex,
                      images: images.map { (name: $0.0, image: $0.1) })
    }

    /// After a counted desync: restart history from the controller's document.
    private func resynchronize() {
        controller.load(controller.document)
        past = []
        future = []
        current = HistoryState(document: controller.document, companion: companion.value)
    }

    private func snapshot() -> HistoryState {
        HistoryState(document: controller.document, companion: companion.value)
    }

    // MARK: Operations

    private func layerID(_ index: Int) -> UUID {
        let layers = controller.document.layers
        return layers[((index % layers.count) + layers.count) % layers.count].id
    }

    private func perform(_ op: Op) async throws {
        switch op {
        case .stroke(let spec):
            try await stroke(spec)
        case .fill(let rects, let color):
            var style = PencilStyle.initial(for: .fill)
            style.color = SIMD4(color)
            var fill = Stroke(points: [], style: style)
            fill.fillRects = rects.map { SIMD4($0) }
            try await edit { $0.commitFill(fill) }
        case .addLayer:
            try await edit { $0.addLayer() }
        case .deleteLayer(let index):
            let id = layerID(index)
            try await edit { $0.deleteLayer(id) }
        case .deleteLayers(let indices):
            let ids = Set(indices.map(layerID))
            try await edit { $0.deleteLayers(ids) }
        case .duplicateLayers(let indices):
            let ids = Set(indices.map(layerID))
            try await edit { $0.duplicateLayers(ids) }
        case .mergeLayers(let indices):
            try await merge(Set(indices.map(layerID)))
        case .moveLayer(let from, let to):
            let id = layerID(from), target = layerID(to)
            try await edit { $0.moveLayer(id, to: target) }
        case .selectLayer(let index):
            let id = layerID(index)
            try await edit { $0.selectLayer(id) }
        case .layer(let index, let property):
            let id = layerID(index)
            try await edit { controller in
                controller.updateLayer(id) { layer in
                    switch property {
                    case .visible(let value): layer.isVisible = value
                    case .opacity(let value): layer.opacity = value
                    case .locksTransparency(let value): layer.locksTransparency = value
                    case .clips(let value): layer.clipsToLayerBelow = value
                    }
                }
            }
        case .lasso(let spec):
            try await lasso(spec)
        case .adjustCanvas(let width, let height, let resample, let x, let y, let turns):
            let old = canvasSize
            try await edit {
                $0.adjustCanvas(from: old, to: CGSize(width: CGFloat(width), height: CGFloat(height)), resample: resample,
                                origin: CGPoint(x: CGFloat(x), y: CGFloat(y)), quarterTurns: turns)
            }
        case .frame(let width, let ratio, let color):
            try await edit { $0.setFrame(CanvasFrame(width: width, color: SIMD4(color), cornerRatio: ratio)) }
        case .backgroundColor(let color):
            try await edit { $0.setBackgroundColor(SIMD4(color)) }
        case .backgroundVisible(let visible):
            try await edit { $0.setBackgroundVisible(visible) }
        case .clear:
            try await edit { $0.clear() }
        case .undo(let count):
            for _ in 0..<count { guard try await undoStep() else { break } }
        case .redo(let count):
            for _ in 0..<count { guard try await redoStep() else { break } }
        case .companion(let value):
            let fake = self.companion
            try await edit { controller in
                let previous = fake.historyState
                fake.value = value
                controller.recordCompanionChange(from: previous)
            }
        case .saveLoad:
            try await saveAndLoad()
        }
    }

    /// Runs one user action and checks its history: a change adds one step (two for a
    /// snapped shape), no change adds none, and any new step clears Redo.
    private func edit(snapped: (() -> Bool)? = nil, _ body: (CanvasController) async throws -> Void) async throws {
        let before = snapshot()
        let stepsBefore = controller.undoCount
        try await body(controller)
        try recordEdit(before: before, stepsBefore: stepsBefore, snapped: snapped?() ?? false)
        try await checkpoint()
    }

    private func recordEdit(before: HistoryState, stepsBefore: Int, snapped: Bool) throws {
        let after = snapshot()
        let changed = after != before
        let expected = changed ? (snapped ? 2 : 1) : 0
        // The controller trims its oldest steps beyond `historyLimit`.
        let trimmed = max(0, stepsBefore + expected - controller.historyLimit)
        let added = controller.undoCount - stepsBefore + trimmed
        if added != expected {
            let kind = !changed ? "empty-undo-step" : added < expected ? "edit-without-undo" : "extra-undo-step"
            try report(kind, "\(expected) step(s) expected, \(added) recorded; document \(summary(controller.document))"
                       + (changed && before.document != nil ? "; changed: \(difference(before.document!, controller.document))" : ""))
            if !changed && added > 0 && trimmed == 0 {
                // An empty step: mirror it so later checks stay meaningful.
                past.append(contentsOf: Array(repeating: before, count: added))
                future = []
                current = after
                return
            }
            resynchronize()
            return
        }
        if trimmed > 0 { past.removeFirst(min(trimmed, past.count)) }
        if changed {
            past.append(before)
            if snapped { past.append(HistoryState(document: nil, companion: before.companion)) }
            future = []
            if controller.canRedo { try report("redo-not-cleared", "Redo is still available after an edit") ; resynchronize(); return }
        }
        current = after
    }

    private func expectCurrent(_ kind: String) throws {
        if current.document == nil { current.document = controller.document }
        var problems: [String] = []
        if let expected = current.document, expected != controller.document {
            problems.append(difference(expected, controller.document))
        }
        if companion.value != current.companion { problems.append("companion \(companion.value) vs \(current.companion)") }
        guard !problems.isEmpty else { return }
        try report(kind, "expected vs actual: " + problems.joined(separator: "; "))
        resynchronize()
    }

    @discardableResult
    private func undoStep() async throws -> Bool {
        guard controller.canUndo == !past.isEmpty else {
            try report("can-undo-mismatch", "canUndo \(controller.canUndo), model has \(past.count) step(s)")
            resynchronize()
            return false
        }
        guard !past.isEmpty else { return false }
        controller.undo()
        note("undo step")
        future.append(current)
        current = past.removeLast()
        try expectCurrent("undo-mismatch")
        try await checkpoint()
        return true
    }

    @discardableResult
    private func redoStep() async throws -> Bool {
        guard controller.canRedo == !future.isEmpty else {
            try report("can-redo-mismatch", "canRedo \(controller.canRedo), model has \(future.count) step(s)")
            resynchronize()
            return false
        }
        guard !future.isEmpty else { return false }
        let stepsBefore = controller.undoCount
        controller.redo()
        note("redo step")
        past.append(current)
        current = future.removeLast()
        if controller.undoCount != stepsBefore + 1 {
            try report("redo-step-count", "Undo depth \(stepsBefore) → \(controller.undoCount) after Redo")
        }
        try expectCurrent("redo-mismatch")
        try await checkpoint()
        return true
    }

    private func stroke(_ spec: StrokeSpec) async throws {
        guard let instrument = DrawingInstrument(rawValue: spec.instrument), spec.color.count == 4 else { return }
        var style = PencilStyle.initial(for: instrument)
        style.width = spec.width
        style.opacity = spec.opacity
        style.color = SIMD4(spec.color)
        style.blendingMode = ColorBlendingMode(rawValue: spec.blend) ?? .hybrid
        style.eraserMode = spec.objectEraser ? .objects : .pixels
        controller.tools.pencilStyle = style
        let samples = spec.points.enumerated().compactMap { entry -> PointerSample? in
            let point = entry.element
            guard point.count == 3 else { return nil }
            return PointerSample(position: SIMD2(point[0], point[1]), pressure: point[2], timestamp: Double(entry.offset) / 60)
        }
        guard let first = samples.first, let last = samples.last else { return }
        var before = snapshot()
        var stepsBefore = controller.undoCount
        controller.beginStroke(at: first)
        let middle = Array(samples.dropFirst().dropLast())
        for (index, sample) in middle.enumerated() {
            controller.continueStroke(at: sample)
            if index == middle.count / 2 { try await checkLiveRender() }
        }
        switch spec.finish {
        case .lift:
            break
        case .cancel:
            controller.cancelStroke()
        case .shape:
            controller.recognizeActiveShape()
        case .undoMidStroke:
            // The stroke so far is not an edit; Undo goes to the step before it. Without
            // a step to undo, the controller leaves the stroke running.
            if !past.isEmpty {
                try await undoStep()
                before = snapshot()
                stepsBefore = controller.undoCount
            }
        case .selectLayerMidStroke:
            controller.selectLayer(layerID(spec.layer))
        }
        let snapped = controller.activeStroke != nil && controller.isShapeSnapped
        if snapped { note("shape snapped") }
        controller.endStroke(at: last)
        try recordEdit(before: before, stepsBefore: stepsBefore, snapped: snapped)
        try await checkpoint()
    }

    private func merge(_ ids: Set<UUID>) async throws {
        guard let plan = LayerMerge.plan(ids, in: controller.document) else {
            // The app offers Merge only for two or more layers; nothing to do.
            return
        }
        let size = canvasSize, renderScale = self.scale
        var merged = plan.base
        if let baked = plan.baked {
            let result = await Task.detached { LayerMerge.bake(baked, size: size, scale: renderScale) }.value
            guard let result else {
                try report("merge-bake-failed", "LayerMerge.bake returned nil for \(summary(baked))")
                return
            }
            if case .stroke(let stroke) = result { merged.strokes.append(stroke) }
        }
        var lookBefore: CGImage?
        if config.stage >= 3 { lookBefore = await coldRender(controller.document) }
        let layers = controller.document.layers
        let mergedIndices = layers.indices.filter { plan.ids.contains(layers[$0].id) }
        let skipsVisibleLayer = mergedIndices.first.map { first in
            (first...mergedIndices.last!).contains { !plan.ids.contains(layers[$0].id) && layers[$0].isVisible && !layers[$0].strokes.isEmpty }
        } ?? false
        try await edit { $0.mergeLayers(plan.ids, into: merged) }
        note(plan.baked == nil ? "merge kept strokes" : "merge baked")
        if let lookBefore, let lookAfter = await coldRender(controller.document),
           let problem = imageDifference(lookBefore, lookAfter, tolerance: config.mergeTolerance) {
            // The merged layer takes the topmost one's place: a visible layer between merged
            // ones that is not merged itself ends up below them (as in Photoshop).
            let kind = skipsVisibleLayer ? "merge-look-across-unmerged" : "merge-look"
            try report(kind, "merged layers look different: \(problem)",
                       images: [("before", lookBefore), ("after", lookAfter)])
        }
    }

    private func lasso(_ spec: LassoSpec) async throws {
        var polygon = spec.polygon.compactMap { $0.count == 2 ? CGPoint(x: CGFloat($0[0]), y: CGFloat($0[1])) : nil }
        if let target = spec.target, let rect = outline(ofStroke: target) {
            polygon = [CGPoint(x: rect.minX, y: rect.minY), CGPoint(x: rect.maxX, y: rect.minY),
                       CGPoint(x: rect.maxX, y: rect.maxY), CGPoint(x: rect.minX, y: rect.maxY)]
        }
        guard polygon.count >= 3 else { return }
        let prepared: WatchLassoSelection?
        do {
            prepared = try await builder.prepare(document: controller.document, layerID: controller.selectedLayer.id,
                                                 polygon: polygon, mode: spec.area ? .area : .strokes,
                                                 size: canvasSize, scale: scale)
        } catch {
            try report("lasso-failed", "WatchLassoBuilder.prepare threw \(error)")
            return
        }
        guard var selection = prepared else { note("lasso empty"); return }
        note(spec.area ? "lasso area selection" : "lasso stroke selection")
        // Each action repeats what `WatchLassoController` sends the canvas for it.
        for action in spec.actions {
            guard selection.document == controller.document,
                  let index = selection.document.layers.firstIndex(where: { $0.id == selection.layerID }) else { return }
            switch action {
            case .transform(let dx, let dy, let angle, let scale):
                let bounds = selection.bounds
                let center = CGPoint(x: bounds.midX, y: bounds.midY)
                let change = CGAffineTransform(translationX: -center.x, y: -center.y)
                    .concatenating(CGAffineTransform(scaleX: CGFloat(scale), y: CGFloat(scale)))
                    .concatenating(CGAffineTransform(rotationAngle: CGFloat(angle)))
                    .concatenating(CGAffineTransform(translationX: center.x + CGFloat(dx), y: center.y + CGFloat(dy)))
                guard !change.isIdentity else { continue }
                selection.strokes = selection.strokes.map { source in
                    guard selection.selectedIDs.contains(source.id) else { return source }
                    var stroke = source
                    stroke.transform = StrokeTransform(source.transform.affine.concatenating(change))
                    return stroke
                }
                selection.document.layers[index].strokes = selection.strokes
                let width = bounds.width * CGFloat(scale), height = bounds.height * CGFloat(scale)
                selection.bounds = CGRect(x: center.x + CGFloat(dx) - width / 2, y: center.y + CGFloat(dy) - height / 2,
                                          width: width, height: height)
                selection.rotation += CGFloat(angle)
                let strokes = selection.strokes, layer = selection.layerID
                try await edit { $0.replaceLayerStrokes(strokes, in: layer) }
                selection.document = controller.document
            case .mirror:
                let bounds = selection.bounds
                let orientation = WatchLassoGeometry.rotation(selection.rotation, around: bounds)
                let reflection = CGAffineTransform(a: -1, b: 0, c: 0, d: 1, tx: 2 * bounds.midX, ty: 0)
                let mirroring = orientation.inverted().concatenating(reflection).concatenating(orientation)
                selection.strokes = selection.strokes.map { source in
                    guard selection.selectedIDs.contains(source.id) else { return source }
                    var stroke = source
                    stroke.transform = StrokeTransform(source.transform.affine.concatenating(mirroring))
                    return stroke
                }
                selection.document.layers[index].strokes = selection.strokes
                let strokes = selection.strokes, layer = selection.layerID
                try await edit { $0.replaceLayerStrokes(strokes, in: layer) }
                selection.document = controller.document
            case .duplicate:
                let copies = selection.strokes.filter { selection.selectedIDs.contains($0.id) }.map { source in
                    var copy = Stroke(points: source.points, style: source.style)
                    copy.locksTransparency = source.locksTransparency
                    copy.transform = StrokeTransform(source.transform.affine.concatenating(CGAffineTransform(translationX: 8, y: 8)))
                    copy.raster = source.raster
                    copy.excludedAreas = source.excludedAreas
                    copy.erasures = source.erasures
                    copy.fillRects = source.fillRects
                    return copy
                }
                let strokes = selection.strokes + copies, layer = selection.layerID
                try await edit { $0.replaceLayerStrokes(strokes, in: layer) }
                selection = WatchLassoSelection(document: controller.document, layerID: layer, strokes: strokes,
                                                selectedIDs: Set(copies.map(\.id)), bounds: selection.bounds.offsetBy(dx: 8, dy: 8),
                                                rotation: selection.rotation)
            case .moveLayer(let offset):
                guard selection.layerID == controller.selectedLayer.id,
                      controller.document.layers.indices.contains(controller.selectedLayerIndex + offset) else { continue }
                let target = controller.document.layers[controller.selectedLayerIndex + offset].id
                let strokes = selection.strokes, selected = selection.selectedIDs, source = selection.layerID
                try await edit { $0.moveSelection(strokes: strokes, selectedIDs: selected, from: source, to: target) }
                selection = WatchLassoSelection(document: controller.document, layerID: target,
                                                strokes: controller.selectedLayer.strokes, selectedIDs: selected,
                                                bounds: selection.bounds, rotation: selection.rotation)
            case .delete:
                let remaining = selection.strokes.filter { !selection.selectedIDs.contains($0.id) }
                let layer = selection.layerID
                try await edit { $0.replaceLayerStrokes(remaining, in: layer) }
                return
            }
        }
    }

    /// A rectangle around a stroke of the selected layer, with room for its width.
    private func outline(ofStroke index: Int) -> CGRect? {
        let strokes = controller.selectedLayer.strokes.filter { $0.style.instrument != .eraser }
        guard !strokes.isEmpty else { return nil }
        let stroke = strokes[((index % strokes.count) + strokes.count) % strokes.count]
        var rect = CGRect.null
        for point in stroke.points {
            rect = rect.union(CGRect(x: CGFloat(point.position.x), y: CGFloat(point.position.y), width: 0, height: 0))
        }
        for fill in stroke.fillRects ?? [] {
            rect = rect.union(CGRect(x: CGFloat(fill.x), y: CGFloat(fill.y), width: CGFloat(fill.z), height: CGFloat(fill.w)))
        }
        if let raster = stroke.raster { rect = rect.union(raster.bounds) }
        guard !rect.isNull else { return nil }
        let margin = CGFloat(stroke.style.width) + 4
        return rect.insetBy(dx: -margin, dy: -margin).applying(stroke.transform.affine)
    }

    /// Saves through the project envelope, reads it back and opens it, as the gallery does.
    private func saveAndLoad() async throws {
        let saved = controller.documentForSaving()
        let data: Data
        do { data = try JSONEncoder().encode(saved) } catch {
            try report("encode-failed", "\(error)")
            return
        }
        let project = PaintProject(document: data, preview: tinyPNG, restoresCanvasSize: false)
        let reopened: CanvasDocument
        do {
            let file = try JSONEncoder().encode(project)
            let read = try PaintProject.decode(file)
            reopened = try JSONDecoder().decode(CanvasDocument.self, from: read.document)
        } catch {
            try report("project-read-failed", "\(error)")
            return
        }
        var expected = saved, actual = reopened
        expected.metadata = nil
        actual.metadata = nil
        if expected != actual { try report("project-roundtrip-mismatch", difference(expected, actual)) }
        controller.load(reopened)
        note("save and load")
        past = []
        future = []
        current = snapshot()
        if controller.canUndo || controller.canRedo { try report("history-after-load", "Undo/Redo still available after opening") }
        if controller.selectedLayerID != controller.document.layers.last?.id {
            try report("selection-after-load", "opening must select the top layer")
        }
        try await checkpoint()
    }

    // MARK: Checks after every step

    private func checkpoint() async throws {
        try checkInvariants()
        if config.roundTripEveryStep { try checkRoundTrip() }
        if config.stage >= 3 { try await checkRender() }
    }

    private func checkInvariants() throws {
        let document = controller.document
        if document.layers.isEmpty { try report("no-layers", "the document has no layers"); return }
        if Set(document.layers.map(\.id)).count != document.layers.count {
            try report("duplicate-layer-id", "two layers share an ID")
        }
        let strokeIDs = document.layers.flatMap { $0.strokes.map(\.id) }
        if Set(strokeIDs).count != strokeIDs.count {
            try report("duplicate-stroke-id", "two strokes share an ID (caches and the lasso key work by stroke)")
        }
        if let selected = controller.selectedLayerID, !document.layers.contains(where: { $0.id == selected }) {
            try report("stale-selected-layer",
                       "selectedLayerID is not in the document; drawing falls back to layer 0 of \(document.layers.count)")
        } else if controller.selectedLayerID == nil {
            try report("stale-selected-layer", "no selected layer")
        }
        if let frame = document.frame, !(frame.width > 0 && frame.width <= CanvasFrame.maximumWidth) {
            try report("bad-frame", "frame width \(frame.width)")
        }
        if let size = document.canvasSize,
           !(size.width.isFinite && size.height.isFinite && size.width > 0 && size.height > 0 && size.width <= 2048 && size.height <= 2048) {
            try report("bad-canvas-size", "canvasSize \(size)")
        }
        for (layerIndex, layer) in document.layers.enumerated() {
            if !layer.opacity.isFinite { try report("non-finite", "layer \(layerIndex) opacity") }
            for (strokeIndex, stroke) in layer.strokes.enumerated() {
                if let field = nonFiniteField(stroke) {
                    try report("non-finite", "layer \(layerIndex) stroke \(strokeIndex): \(field)")
                }
            }
        }
        if controller.activeStroke != nil { try report("active-stroke-left", "a stroke is still active after the operation") }
        if controller.undoCount != past.count {
            try report("undo-count-mismatch", "controller \(controller.undoCount) steps, model \(past.count)")
            resynchronize()
        }
        if controller.canRedo != !future.isEmpty {
            try report("can-redo-mismatch", "canRedo \(controller.canRedo), model has \(future.count) step(s)")
            resynchronize()
        }
    }

    private func checkRoundTrip() throws {
        let saved = controller.documentForSaving()
        let data: Data
        do { data = try stableEncoder.encode(saved) } catch {
            try report("encode-failed", "\(error)")
            return
        }
        let decoded: CanvasDocument
        do { decoded = try JSONDecoder().decode(CanvasDocument.self, from: data) } catch {
            try report("decode-failed", "\(error)")
            return
        }
        var expected = saved, actual = decoded
        expected.metadata = nil
        actual.metadata = nil
        if expected != actual {
            try report("roundtrip-mismatch", difference(expected, actual))
            return
        }
        if let again = try? stableEncoder.encode(decoded), again != data {
            try report("roundtrip-unstable", "re-encoding a decoded document changes its bytes (\(data.count) → \(again.count))")
        }
    }

    private func cacheKey() -> WatchBitmapRenderer.CacheKey {
        .init(documentID: ObjectIdentifier(controller), documentRevision: controller.documentRevision,
              size: canvasSize, scale: scale)
    }

    private func coldRender(_ document: CanvasDocument, activeStroke: Stroke? = nil, selectedLayerID: UUID? = nil) async -> CGImage? {
        let size = canvasSize, renderScale = self.scale
        return await Task.detached {
            WatchBitmapRenderer.render(document: document, size: size, scale: renderScale,
                                       activeStroke: activeStroke, selectedLayerID: selectedLayerID)
        }.value
    }

    /// The canvas's long-lived renderer (layer caches, history frames) against a fresh render.
    private func checkRender() async throws {
        guard renderedRevision != controller.documentRevision else { return }
        renderedRevision = controller.documentRevision
        let document = controller.document
        let warm = await renderer.layeredFrame(document: document, activeStroke: nil,
                                               selectedLayerID: controller.selectedLayer.id, key: cacheKey())?.background
        let cold = await coldRender(document)
        guard let warm, let cold else {
            try report("render-failed", "warm \(warm != nil), fresh \(cold != nil) for \(summary(document))")
            return
        }
        note("render compared")
        if let problem = imageDifference(warm, cold, tolerance: config.renderTolerance) {
            try report("render-mismatch", "cached render differs from a fresh one: \(problem)",
                       images: [("cached", warm), ("fresh", cold)])
        }
    }

    /// A frame with the live stroke, as the canvas draws while the finger moves.
    private func checkLiveRender() async throws {
        guard config.stage >= 3, config.liveFrames ?? true, let active = controller.activeStroke else { return }
        let document = controller.document, selected = controller.selectedLayer.id
        let warm = await renderer.layeredFrame(document: document, activeStroke: active,
                                               selectedLayerID: selected, key: cacheKey())?.background
        let cold = await coldRender(document, activeStroke: active, selectedLayerID: selected)
        guard let warm, let cold else {
            try report("render-failed", "live frame: warm \(warm != nil), fresh \(cold != nil)")
            return
        }
        if let problem = imageDifference(warm, cold, tolerance: config.renderTolerance) {
            try report("live-render-mismatch", "cached live frame differs from a fresh one: \(problem)",
                       images: [("cached", warm), ("fresh", cold)])
        }
        // The next committed frame must render again even if the revision did not change.
        renderedRevision = nil
    }
}

// MARK: - Options

struct FuzzOptions {
    var iterations: Int?
    var seconds = 120.0
    var seed = UInt64.random(in: 1...UInt64.max)
    var length = 40
    var stage = 3
    var scale = 1.0
    var renderTolerance = 2
    var mergeTolerance = 8
    var roundTripEveryStep = true
    var liveFrames = true
    var traces = false
    var shrinkRuns = 400
    var ignored: Set<String> = []
    var replay: [String] = []
    var findingsDirectory = ".agents/artifacts/fuzz/history/findings"
    var currentFile = ".agents/artifacts/fuzz/history/current.json"

    static func parse(_ arguments: [String]) -> Self {
        var options = Self()
        var index = 0
        func value() -> String {
            index += 1
            guard index < arguments.count else { fail("missing value for \(arguments[index - 1])") }
            return arguments[index]
        }
        while index < arguments.count {
            switch arguments[index] {
            case "--iterations": options.iterations = Int(value())
            case "--seconds": options.seconds = Double(value()) ?? options.seconds
            case "--seed": options.seed = UInt64(value()) ?? options.seed
            case "--length": options.length = max(1, Int(value()) ?? options.length)
            case "--stage": options.stage = min(3, max(1, Int(value()) ?? options.stage))
            case "--scale": options.scale = max(0.5, Double(value()) ?? options.scale)
            case "--render-tolerance": options.renderTolerance = max(0, Int(value()) ?? options.renderTolerance)
            case "--merge-tolerance": options.mergeTolerance = max(0, Int(value()) ?? options.mergeTolerance)
            case "--roundtrip-on-load": options.roundTripEveryStep = false
            case "--no-live-frames": options.liveFrames = false
            case "--trace": options.traces = true
            case "--shrink-runs": options.shrinkRuns = max(0, Int(value()) ?? options.shrinkRuns)
            case "--ignore": options.ignored.formUnion(value().split(separator: ",").map(String.init))
            case "--findings": options.findingsDirectory = value()
            case "--current-file": options.currentFile = value()
            case "--replay":
                while index + 1 < arguments.count, !arguments[index + 1].hasPrefix("--") { options.replay.append(value()) }
            default: fail("unknown option \(arguments[index])")
            }
            index += 1
        }
        return options
    }
}

func fail(_ message: String) -> Never {
    FileHandle.standardError.write(Data("history-fuzz: \(message)\n".utf8))
    exit(2)
}

private func uptime() -> Double { ProcessInfo.processInfo.systemUptime }

// MARK: - Driver

@main
struct HistoryFuzz {
    @MainActor static func main() async {
        let options = FuzzOptions.parse(Array(CommandLine.arguments.dropFirst()))
        let fileManager = FileManager.default
        try? fileManager.createDirectory(atPath: options.findingsDirectory, withIntermediateDirectories: true)

        if !options.replay.isEmpty {
            var failed = false
            for path in options.replay {
                guard let data = fileManager.contents(atPath: path),
                      let reproducer = try? JSONDecoder().decode(Reproducer.self, from: data) else { fail("cannot read \(path)") }
                var config = reproducer.config
                if !options.liveFrames { config.liveFrames = false }
                let execution = Execution(config: config) { !options.ignored.contains($0) }
                execution.traces = options.traces
                if let finding = await execution.run(reproducer.ops) {
                    failed = true
                    print("\(path): \(finding.kind) at op \(finding.opIndex) (\(opName(reproducer.ops, finding.opIndex))): \(finding.message)")
                } else {
                    print("\(path): ok")
                }
            }
            exit(failed ? 1 : 0)
        }

        print("history-fuzz: seed \(options.seed), stage \(options.stage), length ≤ \(options.length)")
        var rng = SplitMix64(state: options.seed)
        var found: Set<String> = []
        var counts: [String: Int] = [:]
        var events: [String: Int] = [:]
        var sequences = 0, operations = 0
        let started = uptime()
        var lastReport = started
        while true {
            if let iterations = options.iterations { if sequences >= iterations { break } }
            else if uptime() - started >= options.seconds { break }
            let config = RunConfig(width: Double(rng.int(32...96)), height: Double(rng.int(32...96)), scale: options.scale,
                                   stage: options.stage, renderTolerance: options.renderTolerance,
                                   mergeTolerance: options.mergeTolerance, roundTripEveryStep: options.roundTripEveryStep,
                                   liveFrames: options.liveFrames)
            var generator = Generator(rng: SplitMix64(state: rng.next()), config: config)
            let ops = generator.sequence(length: rng.int(1...options.length))
            writeCurrent(ops, config: config, to: options.currentFile)
            let known = found
            let execution = Execution(config: config) { !options.ignored.contains($0) && !known.contains($0) }
            let finding = await execution.run(ops)
            sequences += 1
            operations += finding.map { $0.opIndex + 1 } ?? ops.count
            for (kind, count) in execution.counts { counts[kind, default: 0] += count }
            for (event, count) in execution.events { events[event, default: 0] += count }
            if let finding, !found.contains(finding.kind) {
                found.insert(finding.kind)
                let (shrunk, last) = await shrink(ops, config: config, finding: finding, options: options)
                save(Reproducer(kind: last.kind, message: last.message, opIndex: last.opIndex, config: config, ops: shrunk),
                     images: last.images, options: options)
                print("FOUND \(last.kind) (\(ops.count) → \(shrunk.count) ops): \(last.message)")
            }
            if uptime() - lastReport >= 5 {
                lastReport = uptime()
                let rate = Double(operations) / max(0.001, lastReport - started)
                print("… \(sequences) sequences, \(operations) ops (\(Int(rate))/s), kinds: \(describe(counts))")
            }
        }
        try? fileManager.removeItem(atPath: options.currentFile)
        let elapsed = uptime() - started
        print("history-fuzz: \(sequences) sequences, \(operations) ops in \(Int(elapsed)) s; seed \(options.seed)")
        print("occurrences: \(counts.isEmpty ? "none" : describe(counts))")
        print("coverage: \(describe(events))")
        if !found.isEmpty { print("new findings in \(options.findingsDirectory): \(found.sorted().joined(separator: ", "))") }
        exit(found.isEmpty ? 0 : 1)
    }

    static func describe(_ counts: [String: Int]) -> String {
        counts.isEmpty ? "none" : counts.sorted { $0.key < $1.key }.map { "\($0.key) ×\($0.value)" }.joined(separator: ", ")
    }

    static func opName(_ ops: [Op], _ index: Int) -> String { ops.indices.contains(index) ? ops[index].name : "-" }

    /// Before each run, so a trap leaves the sequence that caused it behind.
    static func writeCurrent(_ ops: [Op], config: RunConfig, to path: String) {
        let reproducer = Reproducer(kind: "crash", message: "the process died running this sequence", opIndex: -1,
                                    config: config, ops: ops)
        if let data = try? stableEncoder.encode(reproducer) { FileManager.default.createFile(atPath: path, contents: data) }
    }

    /// Removes chunks of operations while the same kind of finding still occurs, then
    /// drops everything after the failing operation.
    @MainActor
    static func shrink(_ ops: [Op], config: RunConfig, finding: Finding, options: FuzzOptions) async -> ([Op], Finding) {
        var current = Array(ops.prefix(finding.opIndex + 1))
        var last = finding
        var chunk = max(1, current.count / 2)
        var runs = 0
        while runs < options.shrinkRuns {
            var index = 0
            var reduced = false
            while index < current.count && runs < options.shrinkRuns {
                var candidate = current
                candidate.removeSubrange(index..<min(index + chunk, candidate.count))
                runs += 1
                writeCurrent(candidate, config: config, to: options.currentFile)
                let execution = Execution(config: config) { $0 == finding.kind }
                if let result = await execution.run(candidate), result.kind == finding.kind {
                    current = Array(candidate.prefix(result.opIndex + 1))
                    last = result
                    reduced = true
                } else {
                    index += chunk
                }
            }
            if !reduced {
                if chunk == 1 { break }
                chunk = max(1, chunk / 2)
            }
        }
        return (current, last)
    }

    static func save(_ reproducer: Reproducer, images: [(name: String, image: CGImage)], options: FuzzOptions) {
        let base = (options.findingsDirectory as NSString).appendingPathComponent(reproducer.kind)
        // Keep the shorter reproducer when the kind was saved before.
        if let data = FileManager.default.contents(atPath: base + ".json"),
           let previous = try? JSONDecoder().decode(Reproducer.self, from: data),
           previous.ops.count <= reproducer.ops.count { return }
        var output = reproducer
        output.message += " [op \(reproducer.opIndex): \(opName(reproducer.ops, reproducer.opIndex))]"
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        if let data = try? encoder.encode(output) { FileManager.default.createFile(atPath: base + ".json", contents: data) }
        for (name, image) in images {
            if let png = pngData(image) { FileManager.default.createFile(atPath: "\(base)-\(name).png", contents: png) }
        }
    }
}
