import Foundation
import CoreGraphics
import simd

nonisolated struct PointerSample: Codable, Equatable {
    var position: SIMD2<Float>
    var pressure: Float
    var timestamp: TimeInterval
}

nonisolated enum DrawingInstrument: Int, CaseIterable, Codable {
    // Preserve the raw values of the original monoline and fountain pen.
    case monoline = 0, fountainPen = 1, pen, marker, pencil, crayon, reed, watercolor, eraser, fill, blur

    @MainActor static var displayOrder: [Self] {
        let order: [Self] = [.monoline, .pen, .marker, .pencil, .crayon, .fountainPen, .reed, .watercolor, .blur, .eraser, .fill]
        return order.filter { AppReleaseFeatures.current.allows($0) }
    }

    @MainActor var title: String {
        switch self {
        case .monoline: L10n.text("Monoline")
        case .pen: L10n.text("Pen")
        case .marker: L10n.text("Marker")
        case .pencil: L10n.text("Pencil")
        case .crayon: L10n.text("Crayon")
        case .fountainPen: L10n.text("Fountain pen")
        case .reed: L10n.text("Reed pen")
        case .watercolor: L10n.text("Watercolor")
        case .blur: L10n.text("Blur")
        case .fill: L10n.text("Fill")
        case .eraser: L10n.text("Eraser")
        }
    }

    var defaultWidth: Float {
        switch self {
        case .monoline, .pen, .fill: 4
        case .fountainPen: 6
        case .pencil: 3
        case .marker, .eraser: 12
        case .crayon, .reed: 8
        case .watercolor, .blur: 16
        }
    }

    var maximumWidth: Float { 80 }

}

nonisolated enum EraserMode: Int, Codable, CaseIterable {
    case pixels, objects
    @MainActor var title: String { self == .pixels ? L10n.text("Pixel eraser") : L10n.text("Object eraser") }
}

nonisolated enum ColorBlendingMode: String, Codable, CaseIterable {
    case hybrid, multiply, normal
    case screen, overlay, softLight, hardLight, darken, lighten
    case colorDodge, colorBurn, add, difference, exclusion

    @MainActor var title: String { L10n.text(referenceName) }

    @MainActor var referenceLabel: String {
        let localized = title
        guard localized != referenceName else { return localized }
        // Isolate English inside right-to-left Arabic/Hebrew text.
        return localized + " · \u{2068}" + referenceName + "\u{2069}"
    }

    /// Explain the visible effect first; editor terminology remains a subtitle.
    @MainActor var effectTitle: String {
        switch self {
        case .hybrid: L10n.text("Color buildup")
        case .multiply: L10n.text("Deepen shadows")
        case .normal: L10n.text("Paint over")
        case .screen: L10n.text("Soft brightening")
        case .overlay: L10n.text("Boost contrast")
        case .softLight: L10n.text("Gentle tinting")
        case .hardLight: L10n.text("Dramatic lighting")
        case .darken: L10n.text("Keep darker tones")
        case .lighten: L10n.text("Keep lighter tones")
        case .colorDodge: L10n.text("Intense glow")
        case .colorBurn: L10n.text("Rich shadows")
        case .add: L10n.text("Add light")
        case .difference: L10n.text("Color inversion")
        case .exclusion: L10n.text("Soft inversion")
        }
    }

    var referenceName: String {
        switch self {
        case .hybrid: "Hybrid"
        case .multiply: "Multiply"
        case .normal: "Normal"
        case .screen: "Screen"
        case .overlay: "Overlay"
        case .softLight: "Soft Light"
        case .hardLight: "Hard Light"
        case .darken: "Darken"
        case .lighten: "Lighten"
        case .colorDodge: "Color Dodge"
        case .colorBurn: "Color Burn"
        case .add: "Add"
        case .difference: "Difference"
        case .exclusion: "Exclusion"
        }
    }

    func multiplyWeight(for instrument: DrawingInstrument) -> Float {
        switch self {
        case .hybrid: instrument == .watercolor ? 0.85 : 0.8
        case .multiply: 1
        default: 0
        }
    }

    /// Display the reference swatch as ink on the app's white canvas backing.
    /// Preserve the original three charts; other modes start with empty ink,
    /// just like WatchBitmapRenderer. White is composited only for display.
    func referenceSwatch(yellowPasses: Int, bluePasses: Int) -> SIMD3<Float> {
        var ink: SIMD4<Float> = usesMultiplyFastPath ? SIMD4(1, 1, 1, 1) : .zero
        for _ in 0..<yellowPasses {
            ink = composite(base: ink, source: SIMD4(1, 0.78, 0.04, 0.8), instrument: .watercolor)
        }
        for _ in 0..<bluePasses {
            ink = composite(base: ink, source: SIMD4(0.04, 0.48, 0.9, 0.8), instrument: .watercolor)
        }
        return SIMD3(ink.x, ink.y, ink.z) + SIMD3(repeating: 1 - ink.w)
    }

    var usesMultiplyFastPath: Bool {
        self == .normal || self == .multiply || self == .hybrid
    }

    /// Separable blend functions, using straight RGB components in [0, 1].
    /// https://www.w3.org/TR/compositing-1/#blending
    /// Add uses clamped channel addition (Linear Dodge).
    func blend(base d: Float, source s: Float, instrument: DrawingInstrument) -> Float {
        switch self {
        case .normal: return s
        case .multiply: return d * s
        case .hybrid:
            let k = multiplyWeight(for: instrument)
            return s * (1 - k + k * d)
        case .screen: return d + s - d * s
        case .overlay: return d <= 0.5 ? 2 * d * s : 1 - 2 * (1 - d) * (1 - s)
        case .hardLight: return s <= 0.5 ? 2 * d * s : 1 - 2 * (1 - d) * (1 - s)
        case .softLight:
            if s <= 0.5 { return d - (1 - 2 * s) * d * (1 - d) }
            let curve = d <= 0.25 ? ((16 * d - 12) * d + 4) * d : sqrt(d)
            return d + (2 * s - 1) * (curve - d)
        case .darken: return min(d, s)
        case .lighten: return max(d, s)
        case .colorDodge:
            if d == 0 { return 0 }
            return s == 1 ? 1 : min(1, d / (1 - s))
        case .colorBurn:
            if d == 1 { return 1 }
            return s == 0 ? 0 : 1 - min(1, (1 - d) / s)
        case .add: return min(1, d + s)
        case .difference: return abs(d - s)
        case .exclusion: return d + s - 2 * d * s
        }
    }

    /// Source-over with blending, preserving premultiplied alpha on clear canvas.
    /// Shared by stroke rendering and the reference charts in the help screen.
    func composite(base: SIMD4<Float>, source: SIMD4<Float>, instrument: DrawingInstrument) -> SIMD4<Float> {
        let a = source.w
        let ad = base.w
        var result = SIMD4<Float>(repeating: 0)
        for channel in 0..<3 {
            let d = ad > 0 ? min(1, max(0, base[channel] / ad)) : 0
            let mixed = blend(base: d, source: source[channel], instrument: instrument)
            result[channel] = (1 - a) * base[channel] + a * ((1 - ad) * source[channel] + ad * mixed)
        }
        result.w = a + ad * (1 - a)
        return result
    }

}

nonisolated struct PencilStyle: Codable, Equatable {
    var instrument: DrawingInstrument = .monoline
    var color = SIMD4<Float>(0, 0, 0, 1)
    var width: Float = 4
    var opacity: Float = 1
    var blurStrength: Float = 0.5
    var blurRadius: Float = 4
    var effectiveBlurStrength: Float { blurStrength.isFinite ? min(1, max(0, blurStrength)) : 0.5 }
    var effectiveBlurRadius: Float { blurRadius.isFinite ? min(30, max(1, blurRadius)) : 4 }
    var smoothFill = false
    var fillSensitivity: Float = 16.0 / 255.0

    var effectiveFillSensitivity: Float {
        fillSensitivity.isFinite ? min(1, max(0, fillSensitivity)) : 16.0 / 255.0
    }

    var effectiveOpacity: Float {
        opacity.isFinite ? min(1, max(0, opacity)) : 1
    }
    var eraserMode: EraserMode = .pixels
    var blendingMode: ColorBlendingMode = .hybrid
    // Degrees in canvas coordinates; the default preserves the previous nib angle.
    var reedAngle: Float = -45

    init() {}

    private enum CodingKeys: String, CodingKey {
        case blurStrength, blurRadius, instrument, color, width, opacity, eraserMode, reedAngle, blendingMode, fillSensitivity, smoothFill
    }

    init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        instrument = try values.decodeIfPresent(DrawingInstrument.self, forKey: .instrument) ?? .monoline
        color = try values.decodeIfPresent(SIMD4<Float>.self, forKey: .color) ?? SIMD4(0, 0, 0, 1)
        width = try values.decodeIfPresent(Float.self, forKey: .width) ?? instrument.defaultWidth
        let decodedOpacity = try values.decodeIfPresent(Float.self, forKey: .opacity) ?? 1
        opacity = decodedOpacity.isFinite ? min(1, max(0, decodedOpacity)) : 1
        blurStrength = try values.decodeIfPresent(Float.self, forKey: .blurStrength) ?? 0.5
        blurRadius = try values.decodeIfPresent(Float.self, forKey: .blurRadius) ?? 4
        blurStrength = effectiveBlurStrength
        blurRadius = effectiveBlurRadius
        smoothFill = try values.decodeIfPresent(Bool.self, forKey: .smoothFill) ?? false
        fillSensitivity = try values.decodeIfPresent(Float.self, forKey: .fillSensitivity) ?? 16.0 / 255.0
        fillSensitivity = effectiveFillSensitivity
        eraserMode = try values.decodeIfPresent(EraserMode.self, forKey: .eraserMode) ?? .pixels
        blendingMode = (try values.decodeIfPresent(String.self, forKey: .blendingMode))
            .flatMap(ColorBlendingMode.init(rawValue:)) ?? .hybrid
        let angle = try values.decodeIfPresent(Float.self, forKey: .reedAngle) ?? -45
        reedAngle = angle.isFinite ? min(90, max(-90, angle)) : -45
    }

    static func initial(for instrument: DrawingInstrument) -> Self {
        var style = Self()
        style.instrument = instrument
        style.width = instrument.defaultWidth
        if instrument == .marker { style.color = SIMD4(1, 0.8, 0.1, 1) }
        return style
    }
}

/// Keep the authored brush geometry intact when a selection is stretched.
nonisolated struct StrokeTransform: Codable, Equatable {
    var a: CGFloat = 1
    var b: CGFloat = 0
    var c: CGFloat = 0
    var d: CGFloat = 1
    var tx: CGFloat = 0
    var ty: CGFloat = 0

    static let identity = StrokeTransform()
    var affine: CGAffineTransform { CGAffineTransform(a: a, b: b, c: c, d: d, tx: tx, ty: ty) }

    init() {}
    init(_ value: CGAffineTransform) {
        a = value.a; b = value.b; c = value.c; d = value.d; tx = value.tx; ty = value.ty
    }
}

/// Area selections carry transparent pixels; the paper is never part of a cut.
nonisolated struct StrokeRaster: Codable, Equatable {
    var png: Data
    var bounds: CGRect
}

nonisolated struct Stroke: Codable, Equatable, Identifiable {
    let id: UUID
    // A copied stroke can still be edited; invalidate geometry without comparing points.
    private(set) var geometryRevision: UUID = UUID()
    private(set) var inputStream: UUID?
    var points: [PointerSample] {
        didSet { geometryRevision = UUID(); inputStream = nil }
    }

    mutating func beginInputStream() { inputStream = UUID() }

    mutating func appendInputSample(_ sample: PointerSample) {
        let stream = inputStream
        points.append(sample)
        inputStream = stream
    }

    func extends(_ previous: Stroke) -> Bool {
        guard id == previous.id, style == previous.style, points.count >= previous.points.count,
              transform == previous.transform, raster == previous.raster,
              excludedAreas == previous.excludedAreas, erasures == previous.erasures else { return false }
        if let inputStream, inputStream == previous.inputStream {
            return previous.points.last == (previous.points.isEmpty ? nil : points[previous.points.count - 1])
        }
        return points.starts(with: previous.points)
    }
    let style: PencilStyle
    var locksTransparency = false
    var transform = StrokeTransform.identity {
        didSet { geometryRevision = UUID(); inputStream = nil }
    }
    var raster: StrokeRaster? {
        didSet { geometryRevision = UUID(); inputStream = nil }
    }
    /// Cutouts live in the original stroke's coordinates and follow its transform.
    var excludedAreas: [[SIMD2<Float>]] = [] {
        didSet { geometryRevision = UUID(); inputStream = nil }
    }
    /// Pixel erasers in this object's local coordinates, carried with its transform.
    var erasures: [Stroke] = [] {
        didSet { geometryRevision = UUID(); inputStream = nil }
    }
    // Horizontal filled rectangles in canvas coordinates; independent of brush width.
    var fillRects: [SIMD4<Float>]? {
        didSet { geometryRevision = UUID() }
    }

    init(points: [PointerSample], style: PencilStyle, id: UUID = UUID()) {
        self.id = id
        self.points = points
        self.style = style
    }

    /// The same stroke under a new ID, for duplicated layers.
    func copy(id: UUID = UUID()) -> Stroke {
        var copy = Stroke(points: points, style: style, id: id)
        copy.locksTransparency = locksTransparency
        copy.transform = transform
        copy.raster = raster
        copy.excludedAreas = excludedAreas
        copy.erasures = erasures
        copy.fillRects = fillRects
        return copy
    }

    /// A placement of a shared eraser from the document's eraser table, in this stroke's coordinates.
    nonisolated struct StoredErasure: Codable, Equatable {
        let id: UUID
        let transform: StrokeTransform
    }
    /// Used only while a document is encoded or decoded; always empty in memory.
    /// Lasso attaches a copy of an eraser to every stroke it touched; the copies
    /// differ only in transform, so documents store each eraser once.
    fileprivate var storedErasures: [StoredErasure] = []
    /// An eraser inside this stroke (at any depth) carries references, which decoding resolves
    /// only on layer strokes.
    fileprivate var hasNestedReferences: Bool {
        erasures.contains { !$0.storedErasures.isEmpty || $0.hasNestedReferences }
    }

    private enum CodingKeys: String, CodingKey { case id, points, style, locksTransparency, fillRects, transform, raster, excludedAreas, erasures, erasureRefs }

    func encode(to encoder: Encoder) throws {
        var values = encoder.container(keyedBy: CodingKeys.self)
        try values.encode(id, forKey: .id)
        try values.encode(points, forKey: .points)
        try values.encode(style, forKey: .style)
        try values.encode(locksTransparency, forKey: .locksTransparency)
        try values.encodeIfPresent(fillRects, forKey: .fillRects)
        try values.encode(transform, forKey: .transform)
        try values.encodeIfPresent(raster, forKey: .raster)
        try values.encode(excludedAreas, forKey: .excludedAreas)
        // Inline copies remain for standalone strokes and anything the table cannot share.
        if !erasures.isEmpty { try values.encode(erasures, forKey: .erasures) }
        if !storedErasures.isEmpty { try values.encode(storedErasures, forKey: .erasureRefs) }
    }

    init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        // Older drawings have no IDs. Assign once, then persist on the next save.
        id = try values.decodeIfPresent(UUID.self, forKey: .id) ?? UUID()
        fillRects = try values.decodeIfPresent([SIMD4<Float>].self, forKey: .fillRects)
        points = try values.decode([PointerSample].self, forKey: .points)
        style = try values.decode(PencilStyle.self, forKey: .style)
        locksTransparency = try values.decodeIfPresent(Bool.self, forKey: .locksTransparency) ?? false
        transform = try values.decodeIfPresent(StrokeTransform.self, forKey: .transform) ?? .identity
        raster = try values.decodeIfPresent(StrokeRaster.self, forKey: .raster)
        excludedAreas = try values.decodeIfPresent([[SIMD2<Float>]].self, forKey: .excludedAreas) ?? []
        erasures = try values.decodeIfPresent([Stroke].self, forKey: .erasures) ?? []
        storedErasures = try values.decodeIfPresent([StoredErasure].self, forKey: .erasureRefs) ?? []
    }

    static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.fillRects == rhs.fillRects && lhs.id == rhs.id && lhs.points == rhs.points && lhs.style == rhs.style && lhs.locksTransparency == rhs.locksTransparency
            && lhs.transform == rhs.transform && lhs.raster == rhs.raster && lhs.excludedAreas == rhs.excludedAreas
            && lhs.erasures == rhs.erasures
    }
}

nonisolated struct CanvasLayer: Codable, Equatable, Identifiable {
    var id = UUID()
    var name = "Layer 1"
    var strokes: [Stroke] = []
    var isVisible = true
    var opacity: Float = 1
    var locksTransparency = false
    /// Clipping mask: the layer shows only over the paint of its base, the nearest
    /// unclipped layer below (`CanvasDocument.clippingBaseIndex`). The bottom layer is
    /// never clipped, whatever this says.
    var clipsToLayerBelow = false

    private enum CodingKeys: String, CodingKey {
        case id, name, strokes, isVisible, opacity, locksTransparency, clipsToLayerBelow
    }
}

nonisolated extension CanvasLayer {
    /// Older files have no clipping key; files from older apps keep decoding as before.
    init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        id = try values.decode(UUID.self, forKey: .id)
        name = try values.decode(String.self, forKey: .name)
        strokes = try values.decode([Stroke].self, forKey: .strokes)
        isVisible = try values.decode(Bool.self, forKey: .isVisible)
        opacity = try values.decode(Float.self, forKey: .opacity)
        locksTransparency = try values.decode(Bool.self, forKey: .locksTransparency)
        clipsToLayerBelow = try values.decodeIfPresent(Bool.self, forKey: .clipsToLayerBelow) ?? false
    }
}

nonisolated extension CanvasDocument {
    /// Whether the layer at `index` is drawn as a clipping mask over a base below it.
    func isClipped(at index: Int) -> Bool {
        index > 0 && index < layers.count && layers[index].clipsToLayerBelow
    }

    /// The base a clipped layer shows through: the nearest unclipped layer below it
    /// (the bottom layer always counts as one). Nil when the layer is not clipped.
    func clippingBaseIndex(of index: Int) -> Int? {
        guard isClipped(at: index) else { return nil }
        return layers.indices[..<index].last { !isClipped(at: $0) }
    }

    /// The layer at `index` is the base of clipped layers directly above it.
    func hasClippedLayers(above index: Int) -> Bool {
        isClipped(at: index + 1) && !isClipped(at: index)
    }

    /// Keeps clipping groups as they were after layers moved or were removed (`old` is
    /// the document before): a clipped layer whose base was removed or moved away is
    /// released instead of clipping to whatever now lies below it. `moved` joins the group
    /// it was dropped into (a clipped layer above it) and stays clipped only on top of
    /// another group; dropped elsewhere it is released. `merged`: layers replaced by one
    /// layer, which keeps its own setting and stays the base of layers clipped to them.
    mutating func repairClipping(after old: CanvasDocument, moved: UUID? = nil,
                                 merged: (ids: Set<UUID>, into: UUID)? = nil) {
        var oldBase: [UUID: UUID] = [:]
        for index in old.layers.indices {
            if let base = old.clippingBaseIndex(of: index) { oldBase[old.layers[index].id] = old.layers[base].id }
        }
        if let moved, let index = layers.firstIndex(where: { $0.id == moved }) {
            let wasClipped = oldBase[moved] != nil
            layers[index].clipsToLayerBelow = isClipped(at: index + 1) || (wasClipped && isClipped(at: index - 1))
        }
        // Bottom to top: a released layer becomes a base for the layers checked after it.
        for index in layers.indices where layers[index].id != moved && layers[index].id != merged?.into {
            guard var base = oldBase[layers[index].id] else { continue }
            if let merged, merged.ids.contains(base) { base = merged.into }
            if clippingBaseIndex(of: index).map({ layers[$0].id }) != base {
                layers[index].clipsToLayerBelow = false
            }
        }
    }
}

/// A frame drawn over every layer, shaped like the watch screen it was made on:
/// its inner edge follows the screen's rounded corners, concentric with them.
nonisolated struct CanvasFrame: Codable, Equatable {
    /// Thickness in canvas points; a document without a frame stores none.
    var width: Float
    var color = SIMD4<Float>(0, 0, 0, 1)
    /// Where the screen's corner curve starts, from the corner, as a share of its shorter
    /// side: the shape follows the canvas when it is resized and stays the same on a phone
    /// or another watch.
    var cornerRatio: Float
    /// The corner curve's superellipse exponent: |x|ⁿ + |y|ⁿ = 1. Watch screens are
    /// 2.6–3.4 (measured from simulator masks, 2026-12-02); 2 would be a circle.
    var cornerExponent: Float

    static let maximumWidth: Float = 80
    static let defaultCornerExponent: Float = 2.64

    init(width: Float, color: SIMD4<Float> = SIMD4(0, 0, 0, 1), cornerRatio: Float,
         cornerExponent: Float = CanvasFrame.defaultCornerExponent) {
        self.width = width
        self.color = color
        self.cornerRatio = cornerRatio
        self.cornerExponent = cornerExponent
    }

    private enum CodingKeys: String, CodingKey { case width, color, cornerRatio, cornerExponent }

    init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        let width = try values.decode(Float.self, forKey: .width)
        self.width = width.isFinite ? min(Self.maximumWidth, max(0, width)) : 0
        let color = try values.decodeIfPresent(SIMD4<Float>.self, forKey: .color) ?? SIMD4(0, 0, 0, 1)
        self.color = color.x.isFinite && color.y.isFinite && color.z.isFinite && color.w.isFinite
            ? simd_clamp(color, SIMD4(repeating: 0), SIMD4(repeating: 1)) : SIMD4(0, 0, 0, 1)
        let ratio = try values.decodeIfPresent(Float.self, forKey: .cornerRatio) ?? 0
        cornerRatio = ratio.isFinite ? min(0.5, max(0, ratio)) : 0
        let exponent = try values.decodeIfPresent(Float.self, forKey: .cornerExponent) ?? Self.defaultCornerExponent
        cornerExponent = exponent.isFinite ? min(8, max(1, exponent)) : Self.defaultCornerExponent
    }

    /// How far the screen's corner curve reaches along each edge, for a canvas of `size` points.
    func cornerSize(in size: CGSize) -> CGFloat {
        CGFloat(cornerRatio) * min(size.width, size.height)
    }

    /// The screen's shape over a canvas of `size` points (y down).
    func screen(canvas size: CGSize) -> CGPath {
        Self.superellipseRect(CGRect(origin: .zero, size: size), corner: cornerSize(in: size),
                              exponent: CGFloat(cornerExponent))
    }

    /// The frame in canvas points (y down), to fill with the even-odd rule: the canvas
    /// rectangle with the opening cut out. The opening is inset by the width; its corners
    /// keep the screen's curve, shorter by the width, so the band follows the screen's edge.
    func outline(canvas size: CGSize) -> CGPath {
        let path = CGMutablePath()
        let bounds = CGRect(origin: .zero, size: size)
        path.addRect(bounds)
        let inset = min(CGFloat(width), min(size.width, size.height) / 2)
        let opening = bounds.insetBy(dx: inset, dy: inset)
        if opening.width > 0, opening.height > 0 {
            path.addPath(Self.superellipseRect(opening, corner: max(0, cornerSize(in: size) - inset),
                                               exponent: CGFloat(cornerExponent)))
        }
        return path
    }

    /// A rectangle whose corners are quarter superellipses of size `corner`, as Apple
    /// Watch screens are. Core Graphics only, so every target can draw it.
    static func superellipseRect(_ rect: CGRect, corner: CGFloat, exponent: CGFloat) -> CGPath {
        let path = CGMutablePath()
        let a = max(0, min(corner, min(rect.width, rect.height) / 2))
        guard a > 0 else {
            path.addRect(rect)
            return path
        }
        let power = 2 / max(1, exponent)
        // Fine enough that a corner shows no facets at the canvas's largest zoom.
        let steps = 64
        // Clockwise on screen (y down): centre of each corner's curve, its direction, and
        // the angle it starts from (π/2 on a horizontal edge, 0 on a vertical one).
        let corners: [(center: CGPoint, sx: CGFloat, sy: CGFloat, fromTop: Bool)] = [
            (CGPoint(x: rect.maxX - a, y: rect.minY + a), 1, -1, true),
            (CGPoint(x: rect.maxX - a, y: rect.maxY - a), 1, 1, false),
            (CGPoint(x: rect.minX + a, y: rect.maxY - a), -1, 1, true),
            (CGPoint(x: rect.minX + a, y: rect.minY + a), -1, -1, false)
        ]
        path.move(to: CGPoint(x: rect.minX + a, y: rect.minY))
        for (center, sx, sy, fromTop) in corners {
            for step in 0...steps {
                let t = CGFloat(step) / CGFloat(steps)
                let angle = (fromTop ? 1 - t : t) * .pi / 2
                let x = pow(max(0, cos(angle)), power), y = pow(max(0, sin(angle)), power)
                path.addLine(to: CGPoint(x: center.x + sx * a * x, y: center.y + sy * a * y))
            }
        }
        path.closeSubpath()
        return path
    }
}

nonisolated struct CanvasDocument: Codable, Equatable {
    var id = UUID()
    // Stored bottom to top. The paper is always below every drawing layer.
    var layers: [CanvasLayer]
    var canvasSize: CGSize? = nil
    var resolution: Double = 72

    func size(fallback: CGSize) -> CGSize { canvasSize ?? fallback }
    var backgroundColor = SIMD4<Float>(1, 1, 1, 1)
    var backgroundIsVisible = true
    /// Lies above every layer; nil without one. Older apps ignore it.
    var frame: CanvasFrame?
    /// Present in saved files; nil in `CanvasController.document`, which keeps it apart from history.
    var metadata: ProjectMetadata?
    var effectiveBackgroundColor: SIMD4<Float> {
        var color = backgroundColor
        if !backgroundIsVisible { color.w = 0 }
        return color
    }
    var strokes: [Stroke] {
        get { layers.flatMap(\.strokes) }
        set {
            if layers.count == 1 { layers[0].strokes = newValue }
            else { layers = [CanvasLayer(strokes: newValue)] }
        }
    }

    init(strokes: [Stroke] = []) { layers = [CanvasLayer(strokes: strokes)] }

    private enum CodingKeys: String, CodingKey { case id, layers, backgroundColor, backgroundIsVisible, strokes, canvasSize, resolution, erasers, metadata, frame }
    init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        if let decoded = try values.decodeIfPresent([CanvasLayer].self, forKey: .layers) {
            layers = decoded
        } else {
            layers = [CanvasLayer(strokes: try values.decodeIfPresent([Stroke].self, forKey: .strokes) ?? [])]
        }
        // Rebuild each stroke's local eraser copies from the shared table. Copies made
        // from one table entry share its point storage in memory.
        let table = try values.decodeIfPresent([Stroke].self, forKey: .erasers) ?? []
        // Only layer strokes carry references, as the encoder writes them. Elsewhere (a table
        // entry, an inline eraser) they would be silently dropped, so the file is damaged,
        // as with a missing shared eraser.
        if table.contains(where: { !$0.storedErasures.isEmpty || $0.hasNestedReferences })
            || layers.contains(where: { $0.strokes.contains(where: \.hasNestedReferences) }) {
            throw DecodingError.dataCorruptedError(forKey: .erasers, in: values,
                debugDescription: "Eraser references outside layer strokes")
        }
        let erasers = Dictionary(table.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        for layer in layers.indices {
            for index in layers[layer].strokes.indices where !layers[layer].strokes[index].storedErasures.isEmpty {
                let placements = layers[layer].strokes[index].storedErasures
                layers[layer].strokes[index].erasures += try placements.map { placement in
                    guard var eraser = erasers[placement.id] else {
                        throw DecodingError.dataCorruptedError(forKey: .erasers, in: values,
                            debugDescription: "Missing shared eraser \(placement.id)")
                    }
                    eraser.transform = placement.transform
                    return eraser
                }
                layers[layer].strokes[index].storedErasures = []
            }
        }
        // Existing layered documents already carry a persistent layer identifier.
        id = try values.decodeIfPresent(UUID.self, forKey: .id) ?? layers.first?.id ?? UUID()
        canvasSize = try values.decodeIfPresent(CGSize.self, forKey: .canvasSize)
        if let size = canvasSize, !size.width.isFinite || !size.height.isFinite || size.width <= 0 || size.height <= 0 || size.width > 2048 || size.height > 2048 { canvasSize = nil }
        resolution = try values.decodeIfPresent(Double.self, forKey: .resolution) ?? 72
        if !resolution.isFinite || resolution <= 0 { resolution = 72 }
        if layers.isEmpty { layers = [CanvasLayer()] }
        backgroundIsVisible = try values.decodeIfPresent(Bool.self, forKey: .backgroundIsVisible) ?? true
        backgroundColor = try values.decodeIfPresent(SIMD4<Float>.self, forKey: .backgroundColor) ?? SIMD4(1, 1, 1, 1)
        // Older apps ignore this key; damaged metadata is dropped rather than failing the drawing.
        metadata = (try? values.decodeIfPresent(ProjectMetadata.self, forKey: .metadata)) ?? nil
        // A damaged frame is dropped too; a zero-width frame is no frame.
        frame = ((try? values.decodeIfPresent(CanvasFrame.self, forKey: .frame)) ?? nil).flatMap { $0.width > 0 ? $0 : nil }
    }
    func encode(to encoder: Encoder) throws {
        var values = encoder.container(keyedBy: CodingKeys.self)
        try values.encode(id, forKey: .id)
        try values.encodeIfPresent(canvasSize, forKey: .canvasSize)
        try values.encode(resolution, forKey: .resolution)
        let stored = storedForm()
        try values.encode(stored.layers, forKey: .layers)
        if !stored.erasers.isEmpty { try values.encode(stored.erasers, forKey: .erasers) }
        try values.encode(backgroundColor, forKey: .backgroundColor)
        try values.encode(backgroundIsVisible, forKey: .backgroundIsVisible)
        try values.encodeIfPresent(metadata, forKey: .metadata)
        try values.encodeIfPresent(frame, forKey: .frame)
    }

    /// The layers as files store them, with each shared eraser's body moved to the
    /// returned table (`erasers`) and a placement left on every stroke that uses it.
    fileprivate func storedForm() -> (layers: [CanvasLayer], erasers: [Stroke]) {
        var table: [Stroke] = []
        var tableIndex: [UUID: Int] = [:]
        // Copies of one eraser differ only by transform: store the body once and a
        // placement per stroke. Anything that does not match stays inline, unchanged.
        func sharingErasers(_ stroke: Stroke) -> Stroke {
            guard !stroke.erasures.isEmpty else { return stroke }
            var placements: [Stroke.StoredErasure] = []
            for eraser in stroke.erasures {
                guard eraser.erasures.isEmpty else { return stroke }
                var body = eraser
                body.transform = .identity
                if let existing = tableIndex[eraser.id] {
                    guard table[existing] == body else { return stroke }
                } else {
                    tableIndex[eraser.id] = table.count
                    table.append(body)
                }
                placements.append(.init(id: eraser.id, transform: eraser.transform))
            }
            var stored = stroke
            stored.erasures = []
            stored.storedErasures = placements
            return stored
        }
        var storedLayers = layers
        for layer in storedLayers.indices {
            storedLayers[layer].strokes = storedLayers[layer].strokes.map(sharingErasers)
        }
        return (storedLayers, table)
    }
}

nonisolated extension CanvasDocument {
    private static let layersSlot = Data(#""layers":[]"#.utf8)
    private static let strokesSlot = Data(#""strokes":[]"#.utf8)

    /// The JSON `JSONEncoder().encode(self)` writes, built one stroke at a time.
    /// Encoding the whole document at once first builds a tree of every value: for a
    /// 17.5 MB document (23 layers, 7048 strokes) its peak was 136 MiB above the
    /// document itself (Mac, 2026-12-09), and an autosave on top of the canvas's
    /// caches ended the watch app at its 300 MB limit. Here the peak is the output
    /// plus one stroke's tree. Same keys, values and formatter as the single pass,
    /// so every reader decodes it alike.
    func encodedJSON() throws -> Data {
        let encoder = JSONEncoder()
        // The document without layers gives every other key as the single pass writes
        // it; layers (and the eraser table they produce) go into its empty array. A key
        // pattern with an unescaped quote cannot occur inside a JSON string, so the slot
        // is found only where the encoder put it; otherwise encode in one pass.
        var shell = self
        shell.layers = []
        let shellData = try encoder.encode(shell)
        guard let layersEnd = Self.end(of: Self.layersSlot, in: shellData) else { return try encoder.encode(self) }
        let stored = storedForm()
        var output = Data()
        output.reserveCapacity(shellData.count + estimatedEncodedBytes)
        output.append(shellData[..<layersEnd])
        for (index, layer) in stored.layers.enumerated() {
            if index > 0 { output.append(UInt8(ascii: ",")) }
            var header = layer
            header.strokes = []
            let headerData = try encoder.encode(header)
            guard let strokesEnd = Self.end(of: Self.strokesSlot, in: headerData) else {
                try Self.appendEncoded(layer, to: &output, using: encoder)
                continue
            }
            output.append(headerData[..<strokesEnd])
            try Self.append(layer.strokes, to: &output, using: encoder)
            output.append(headerData[strokesEnd...])
        }
        output.append(UInt8(ascii: "]"))
        if !stored.erasers.isEmpty {
            output.append(Data(#","erasers":["#.utf8))
            try Self.append(stored.erasers, to: &output, using: encoder)
            output.append(UInt8(ascii: "]"))
        }
        output.append(shellData[(layersEnd + 1)...])
        return output
    }

    /// Roughly the size of `encodedJSON()`: ~76 bytes a point and ~490 a stroke in a
    /// 17.5 MB document, rounded up. A shared eraser counts once, as the file stores it,
    /// plus a placement per stroke (that document: 690 erasers, 4595 placements; the
    /// estimate was 27.7 MB counting every copy). Plans memory for a save before it encodes.
    var estimatedEncodedBytes: Int {
        var counted = Set<UUID>()
        func bytes(_ stroke: Stroke) -> Int {
            var total = stroke.points.count * 80 + 512 + (stroke.raster?.png.count ?? 0) * 4 / 3
            for eraser in stroke.erasures {
                total += 160
                if counted.insert(eraser.id).inserted { total += bytes(eraser) }
            }
            return total
        }
        return layers.reduce(4096) { total, layer in layer.strokes.reduce(total + 256) { $0 + bytes($1) } }
    }

    /// The index of the `]` closing `slot`'s empty array, when `slot` occurs exactly once.
    private static func end(of slot: Data, in data: Data) -> Int? {
        guard let range = data.range(of: slot),
              data.range(of: slot, in: range.upperBound..<data.endIndex) == nil else { return nil }
        return range.upperBound - 1
    }

    private static func appendEncoded<Value: Encodable>(_ value: Value, to output: inout Data,
                                                        using encoder: JSONEncoder) throws {
        // Older Foundation encodes through autoreleased objects: free each stroke's at once.
        try autoreleasepool { output.append(try encoder.encode(value)) }
    }

    private static func append(_ strokes: [Stroke], to output: inout Data, using encoder: JSONEncoder) throws {
        for (index, stroke) in strokes.enumerated() {
            if index > 0 { output.append(UInt8(ascii: ",")) }
            try appendEncoded(stroke, to: &output, using: encoder)
        }
    }
}

/// Facts about a drawing for display and editing: who made it, when, for how long,
/// on which devices and app versions. Stored only in the document file on this device
/// and in projects the user transfers or shares; never sent anywhere by the app.
/// Kept outside the canvas history: Undo/Redo never rewinds it.
nonisolated struct ProjectMetadata: Codable, Equatable {
    /// User-editable; nil until the user names the drawing or its author.
    var title: String?
    var author: String?
    /// First edit of the drawing. Legacy drawings estimate it from their file name.
    var createdAt: Date?
    /// Time zone of the first edit, to show the local time the drawing was started.
    var createdTimeZone: String?
    /// Last edit of the drawing (not the last save).
    var modifiedAt: Date?
    /// Seconds of drawing activity; pauses longer than `CanvasController.idleGap` count as that gap.
    var activeDuration: TimeInterval = 0
    var createdWith: AppRelease?
    var lastEditedWith: AppRelease?
    /// Devices the drawing was edited on, in order of first use.
    var devices: [Device] = []

    static let maximumTextLength = 200

    nonisolated struct AppRelease: Codable, Equatable {
        var version: String
        var build: String

        static let current = AppRelease(
            version: Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "",
            build: Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? "")
    }

    nonisolated struct Device: Codable, Equatable {
        /// Hardware model identifier, e.g. "Watch7,3"; never the user's device name.
        var model: String
        /// e.g. "watchOS 11.2", as of the last edit on this device.
        var system: String
        var firstUsedAt: Date?
        var lastUsedAt: Date?

        static let current: Device = {
            let environment = ProcessInfo.processInfo.environment
            var model = environment["SIMULATOR_MODEL_IDENTIFIER"] ?? ""
            if model.isEmpty {
                var info = utsname()
                uname(&info)
                model = withUnsafeBytes(of: info.machine) { bytes in
                    String(decoding: bytes.prefix { $0 != 0 }, as: UTF8.self)
                }
            }
            #if os(watchOS)
            let platform = "watchOS"
            #elseif os(iOS)
            let platform = "iOS"
            #else
            let platform = "macOS"
            #endif
            let os = ProcessInfo.processInfo.operatingSystemVersion
            let version = os.patchVersion > 0 ? "\(os.majorVersion).\(os.minorVersion).\(os.patchVersion)"
                : "\(os.majorVersion).\(os.minorVersion)"
            return Device(model: model, system: "\(platform) \(version)")
        }()
    }

    /// Fields the user edits; changing them is an unsaved change, unlike edit bookkeeping.
    var editableFields: [String?] { [title, author] }

    init() {}

    /// Records an edit made now on this device with this app.
    mutating func recordEdit(at date: Date, device: Device = .current, app: AppRelease = .current) {
        if createdAt == nil {
            createdAt = date
            createdTimeZone = TimeZone.current.identifier
        }
        if createdWith == nil { createdWith = app }
        modifiedAt = date
        if lastEditedWith != app { lastEditedWith = app }
        if let index = devices.firstIndex(where: { $0.model == device.model }) {
            devices[index].lastUsedAt = date
            if devices[index].system != device.system { devices[index].system = device.system }
        } else {
            var used = device
            used.firstUsedAt = date
            used.lastUsedAt = date
            devices.append(used)
        }
    }

    private enum CodingKeys: String, CodingKey {
        case title, author, createdAt, createdTimeZone, modifiedAt, activeDuration, createdWith, lastEditedWith, devices
    }

    // Every field decodes on its own: damaged metadata never keeps a drawing from opening.
    init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        func text(_ key: CodingKeys) -> String? {
            guard let value = (try? values.decodeIfPresent(String.self, forKey: key)) ?? nil else { return nil }
            let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
            return trimmed.isEmpty ? nil : String(trimmed.prefix(ProjectMetadata.maximumTextLength))
        }
        title = text(.title)
        author = text(.author)
        createdAt = Self.date(text(.createdAt))
        createdTimeZone = text(.createdTimeZone).flatMap { TimeZone(identifier: $0)?.identifier }
        modifiedAt = Self.date(text(.modifiedAt))
        let duration = (try? values.decodeIfPresent(Double.self, forKey: .activeDuration)) ?? nil
        activeDuration = duration.map { $0.isFinite ? max(0, $0) : 0 } ?? 0
        createdWith = (try? values.decodeIfPresent(AppRelease.self, forKey: .createdWith)) ?? nil
        lastEditedWith = (try? values.decodeIfPresent(AppRelease.self, forKey: .lastEditedWith)) ?? nil
        devices = ((try? values.decodeIfPresent([StoredDevice].self, forKey: .devices)) ?? nil)?
            .compactMap(\.device) ?? []
    }

    func encode(to encoder: Encoder) throws {
        var values = encoder.container(keyedBy: CodingKeys.self)
        try values.encodeIfPresent(title, forKey: .title)
        try values.encodeIfPresent(author, forKey: .author)
        try values.encodeIfPresent(createdAt.map(Self.string), forKey: .createdAt)
        try values.encodeIfPresent(createdTimeZone, forKey: .createdTimeZone)
        try values.encodeIfPresent(modifiedAt.map(Self.string), forKey: .modifiedAt)
        try values.encode(activeDuration, forKey: .activeDuration)
        try values.encodeIfPresent(createdWith, forKey: .createdWith)
        try values.encodeIfPresent(lastEditedWith, forKey: .lastEditedWith)
        try values.encode(devices.map(StoredDevice.init), forKey: .devices)
    }

    /// Dates are ISO 8601 strings so other tools can read them.
    private struct StoredDevice: Codable {
        var model: String
        var system: String?
        var firstUsedAt: String?
        var lastUsedAt: String?

        init(_ device: Device) {
            model = device.model
            system = device.system
            firstUsedAt = device.firstUsedAt.map(ProjectMetadata.string)
            lastUsedAt = device.lastUsedAt.map(ProjectMetadata.string)
        }

        var device: Device? {
            guard !model.isEmpty else { return nil }
            return Device(model: String(model.prefix(64)), system: String((system ?? "").prefix(64)),
                          firstUsedAt: ProjectMetadata.date(firstUsedAt),
                          lastUsedAt: ProjectMetadata.date(lastUsedAt))
        }
    }

    private static func formatter() -> ISO8601DateFormatter {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return formatter
    }

    /// The local time a file stem from `CanvasExporter.newFileStem(at:)` (or the older format without
    /// milliseconds) was created; nil for other names.
    static func fileDate(ofStem stem: String) -> Date? {
        guard let separator = stem.firstIndex(of: "_") else { return nil }
        let suffix = stem[stem.index(after: separator)...]
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        for format in ["yyyy-MM-dd_HH-mm-ss_SSS", "yyyy-MM-dd_HH-mm-ss"] where suffix.count >= format.count {
            formatter.dateFormat = format
            if let date = formatter.date(from: String(suffix.prefix(format.count))) { return date }
        }
        return nil
    }

    static func string(_ date: Date) -> String { formatter().string(from: date) }

    static func date(_ string: String?) -> Date? {
        guard let string else { return nil }
        // Accept timestamps written without fractional seconds, too.
        return formatter().date(from: string) ?? ISO8601DateFormatter().date(from: string)
    }
}
