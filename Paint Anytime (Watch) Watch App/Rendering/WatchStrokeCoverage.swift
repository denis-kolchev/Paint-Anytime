import Accelerate
import SwiftUI
import simd

/// Coverage for one gesture; append-only once the marker opening angle settles.
/// Pigment uses the original backdrop so retracing does not darken a stroke.
nonisolated final class WatchStrokeCoverage {
    struct Geometry {
        var primitives: [(path: Path, band: Int)] = []
        var endCap: Path?
        var exclusionPaths: [Path] = []
        var bounds: CGRect {
            primitives.reduce(endCap?.boundingRect ?? .null) { $0.union($1.path.boundingRect) }
        }
    }

    // Recording uses the exact same primitive generator as live coverage, but no raster work.
    private var recordedGeometry: Geometry?
    private var exclusionPaths: [Path] = []

    static func geometry(for stroke: Stroke) throws -> Geometry {
        let recorder = WatchStrokeCoverage(style: stroke.style, width: 1, height: 1, scale: 1)
        recorder.recordedGeometry = Geometry()
        // Recorded stamps are drawn later through the stroke's transform, on any raster of the
        // canvas: the 2048 pt canvas limit and 512 pt around it, in the stroke's own coordinates.
        recorder.reachable = CGRect(x: -512, y: -512, width: 3_072, height: 3_072)
            .applying(stroke.transform.affine.inverted())
            .intersection(CGRect(x: -1_048_576, y: -1_048_576, width: 2_097_152, height: 2_097_152))
        var source = stroke
        source.transform = .identity
        source.excludedAreas = []
        _ = try recorder.append(source)
        var geometry = recorder.recordedGeometry!
        if stroke.transform != .identity {
            geometry.primitives = geometry.primitives.map {
                (path: $0.path.applying(stroke.transform.affine), band: $0.band)
            }
            geometry.endCap = geometry.endCap?.applying(stroke.transform.affine)
        }
        geometry.exclusionPaths = WatchStrokeDrawing.exclusionPaths(for: stroke)
        return geometry
    }

    func replay(_ geometry: Geometry) throws -> CGRect {
        exclusionPaths = geometry.exclusionPaths
        var dirty = CGRect.null
        for primitive in geometry.primitives {
            dirty = dirty.union(try merge(primitive.path, band: primitive.band))
        }
        if let cap = geometry.endCap {
            endCap = try patch(cap)
            dirty = dirty.union(endCap?.rect ?? .null)
        }
        return dirty
    }

    enum RenderError: Error { case allocation }

    let style: PencilStyle
    let width: Int
    let height: Int
    private let scale: CGFloat
    /// Canvas point at the top-left pixel; non-zero for a viewport region.
    private let origin: CGPoint
    private let masks: [UnsafeMutablePointer<Float>]
    private let scratch: UnsafeMutablePointer<Float>
    private var distanceToNext: Float
    private var stampIndex = 0
    /// Canvas points where a watercolor stamp can still change this raster (or, when recording,
    /// any raster). Only segments longer than `maximumStampsPerSegment` stamps are clipped to it.
    private var reachable: CGRect
    /// A 2048 pt canvas diagonal at the smallest spacing (0.5 pt) is under 6 000 stamps.
    private static let maximumStampsPerSegment: Float = 65_536
    private(set) var processedPointCount = 0
    private(set) var lastProcessedPoint: PointerSample?
    private var firstPoint: PointerSample?
    private var markerDirection: SIMD2<Float>?
    private var markerOrientationSettled = false
    private var markerBounds = CGRect.null
    private var endCap: Patch?
    private var patchContext: CGContext?
    private(set) var rasterizedPrimitiveCount = 0

    private struct Patch {
        let context: CGContext
        // Integer pixel coordinates in bitmap row order (top to bottom).
        let rect: CGRect
        var pixels: UnsafeMutablePointer<Float> {
            // A reused bitmap may be taller than the patch; drawing occupies its bottom rows.
            context.data!.assumingMemoryBound(to: Float.self) + (context.height - Int(rect.height)) * stride
        }
        var stride: Int { context.bytesPerRow / MemoryLayout<Float>.stride }
    }

    init(style: PencilStyle, width: Int, height: Int, scale: CGFloat, origin: CGPoint = .zero) {
        self.style = style
        self.width = width
        self.height = height
        self.scale = scale
        self.origin = origin
        reachable = CGRect(x: origin.x, y: origin.y, width: CGFloat(width) / scale, height: CGFloat(height) / scale)
        distanceToNext = max(0.5, style.width * 0.12)
        masks = (0..<(style.instrument == .watercolor ? 6 : 1)).map { _ in
            let pixels = UnsafeMutablePointer<Float>.allocate(capacity: width * height)
            pixels.initialize(repeating: 0, count: width * height)
            return pixels
        }
        scratch = .allocate(capacity: width * 5)
        scratch.initialize(repeating: 0, count: width * 5)
    }

    deinit {
        for mask in masks { mask.deallocate() }
        scratch.deallocate()
    }

    func canAppend(_ stroke: Stroke) -> Bool {
        guard stroke.style == style, stroke.points.count >= processedPointCount else { return false }
        guard processedPointCount > 0 else { return true }
        return stroke.points.first == firstPoint && stroke.points[processedPointCount - 1] == lastProcessedPoint
    }

    /// Returns only the changed rectangle. Event batches and full replay use the same
    /// primitive order, making live drawing, stroke completion, and export agree.
    func append(_ stroke: Stroke) throws -> CGRect {
        if stroke.transform != .identity || !stroke.excludedAreas.isEmpty { return try replay(Self.geometry(for: stroke)) }
        var dirty = CGRect.null
        guard stroke.points.count > processedPointCount else { return dirty }
        if processedPointCount == 0 { firstPoint = stroke.points.first }
        if style.instrument == .watercolor {
            if processedPointCount == 0, let first = stroke.points.first, Self.isFinite(first.position) {
                dirty = dirty.union(try stamp(at: first.position))
            }
            for index in max(1, processedPointCount)..<stroke.points.count {
                let a = stroke.points[index - 1].position
                let delta = stroke.points[index].position - a
                let length = simd_length(delta)
                // Non-finite points (NaN, ±inf) made the loop below endless.
                guard length > 0.001, length.isFinite, Self.isFinite(a) else { continue }
                let spacing = max(0.5, style.width * 0.12)
                var distance = distanceToNext
                if (length - distance) / spacing > Self.maximumStampsPerSegment {
                    distance = try stampReachable(from: a, delta: delta, length: length, spacing: spacing,
                                                  first: distance, dirty: &dirty)
                } else {
                    while distance <= length {
                        dirty = dirty.union(try stamp(at: a + delta * (distance / length)))
                        distance += spacing
                    }
                }
                distanceToNext = distance - length
            }
        } else {
            // While the opening direction settles, replace its old coverage so
            // rotating the beginning leaves no ghost of the previous footprint.
            dirty = dirty.union(endCap?.rect ?? .null)
            var startIndex = max(1, processedPointCount)
            if !markerOrientationSettled {
                let orientation = BrushGeometry.markerOrientation(for: stroke)
                markerOrientationSettled = orientation.settled
                if markerDirection != orientation.direction {
                    markerDirection = orientation.direction
                    startIndex = 1
                    dirty = dirty.union(markerBounds)
                    masks[0].update(repeating: 0, count: width * height)
                    markerBounds = .null
                    endCap = nil
                    recordedGeometry = recordedGeometry.map { _ in Geometry() }
                }
            }
            if let direction = markerDirection {
                for index in startIndex..<stroke.points.count {
                    guard Self.isFinite(stroke.points[index - 1].position),
                          Self.isFinite(stroke.points[index].position) else { continue }
                    let polygon = BrushGeometry.markerSegment(
                        from: stroke.points[index - 1].position, to: stroke.points[index].position,
                        width: style.width, direction: direction)
                    let bounds = try merge(markerPath(polygon), band: 0)
                    markerBounds = markerBounds.union(bounds)
                    dirty = dirty.union(bounds)
                }
            } else if let first = stroke.points.first, Self.isFinite(first.position) {
                endCap = try patch(markerPath(BrushGeometry.markerNib(
                    at: first.position, width: style.width, direction: SIMD2(0, 1))))
            }
            dirty = dirty.union(endCap?.rect ?? .null)
        }
        processedPointCount = stroke.points.count
        lastProcessedPoint = stroke.points.last
        return dirty
    }

    private static func isFinite(_ point: SIMD2<Float>) -> Bool { point.x.isFinite && point.y.isFinite }

    /// Stamps of one very long segment (a damaged file's huge coordinate): only those that can
    /// reach `reachable`, at the positions the plain loop would use, with `stampIndex` advanced
    /// past the skipped ones. Returns the distance after the last stamp, as the plain loop does.
    private func stampReachable(from a: SIMD2<Float>, delta: SIMD2<Float>, length: Float, spacing: Float,
                                first: Float, dirty: inout CGRect) throws -> Float {
        let count = first <= length ? ((Double(length) - Double(first)) / Double(spacing)).rounded(.down) + 1 : 0
        let radius = Double(style.width) / 2 + 1
        var stamped = 0.0
        if let span = Self.clip(from: a, delta: delta, length: length,
                                to: reachable.insetBy(dx: -radius, dy: -radius)) {
            let low = max(0, ((span.lowerBound - Double(first)) / Double(spacing)).rounded(.up))
            let high = min(count - 1, ((span.upperBound - Double(first)) / Double(spacing)).rounded(.down))
            if low <= high {
                stampIndex &+= Int(min(low, 1e15))
                // `high - low` is bounded by the reachable area; `low` alone may be astronomic.
                for offset in 0...Int(high - low) {
                    let distance = first + Float(low + Double(offset)) * spacing
                    dirty = dirty.union(try stamp(at: a + delta * (distance / length)))
                }
                stamped = low + (high - low + 1)
            }
        }
        stampIndex &+= Int(min(count - stamped, 1e15))
        return first + Float(count) * spacing
    }

    /// The distances along `a + delta · t` (t in 0...1) inside `rect` (Liang–Barsky).
    private static func clip(from a: SIMD2<Float>, delta: SIMD2<Float>, length: Float,
                             to rect: CGRect) -> ClosedRange<Double>? {
        var t0 = 0.0, t1 = 1.0
        let p = [-Double(delta.x), Double(delta.x), -Double(delta.y), Double(delta.y)]
        let q = [Double(a.x) - rect.minX, rect.maxX - Double(a.x), Double(a.y) - rect.minY, rect.maxY - Double(a.y)]
        for side in 0..<4 {
            if p[side] == 0 {
                if q[side] < 0 { return nil }
                continue
            }
            let ratio = q[side] / p[side]
            if p[side] < 0 { t0 = max(t0, ratio) } else { t1 = min(t1, ratio) }
        }
        return t0 <= t1 ? (t0 * Double(length))...(t1 * Double(length)) : nil
    }

    private func stamp(at position: SIMD2<Float>) throws -> CGRect {
        var dirty = CGRect.null
        for band in 0..<6 {
            let r = WatchStrokeDrawing.watercolorRadius(width: style.width, band: band, index: stampIndex)
            let shape = Path(ellipseIn: CGRect(x: Double(position.x) - r, y: Double(position.y) - r,
                                               width: r * 2, height: r * 2))
            dirty = dirty.union(try merge(shape, band: band))
        }
        stampIndex += 1
        return dirty
    }

    private func markerPath(_ polygon: [SIMD2<Float>]) -> Path {
        var path = Path()
        guard let first = polygon.first else { return path }
        path.move(to: point(first))
        for vertex in polygon.dropFirst() { path.addLine(to: point(vertex)) }
        path.closeSubpath()
        return path
    }

    private func point(_ p: SIMD2<Float>) -> CGPoint { CGPoint(x: CGFloat(p.x), y: CGFloat(p.y)) }

    private func patch(_ path: Path, reusable: Bool = false) throws -> Patch? {
        if recordedGeometry != nil {
            recordedGeometry?.endCap = path
            return nil
        }
        let transform = CGAffineTransform(a: scale, b: 0, c: 0, d: -scale,
                                          tx: -origin.x * scale, ty: CGFloat(height) + origin.y * scale)
        let bounds = path.boundingRect.applying(transform).insetBy(dx: -1, dy: -1).integral
            .intersection(CGRect(x: 0, y: 0, width: width, height: height))
        guard !bounds.isNull, !bounds.isEmpty else { return nil }
        let context: CGContext
        if reusable, let cached = patchContext,
           cached.width >= Int(bounds.width), cached.height >= Int(bounds.height) {
            context = cached
        } else {
            let bitmapWidth = max(Int(bounds.width), reusable ? (patchContext?.width ?? 0) : 0)
            let bitmapHeight = max(Int(bounds.height), reusable ? (patchContext?.height ?? 0) : 0)
            guard let allocated = CGContext(data: nil, width: bitmapWidth, height: bitmapHeight,
                                           bitsPerComponent: 32, bytesPerRow: 0,
                                           space: CGColorSpaceCreateDeviceGray(),
                                           bitmapInfo: CGImageAlphaInfo.none.rawValue | CGBitmapInfo.floatComponents.rawValue | CGBitmapInfo.byteOrder32Little.rawValue),
                  allocated.data != nil else { throw RenderError.allocation }
            context = allocated
            if reusable { patchContext = context }
        }
        context.saveGState()
        defer { context.restoreGState() }
        context.clear(CGRect(x: 0, y: 0, width: bounds.width, height: bounds.height))
        context.translateBy(x: -bounds.minX, y: -bounds.minY)
        context.concatenate(transform)
        WatchBitmapRenderer.exclude(exclusionPaths, from: context)
        context.setFillColor(gray: 1, alpha: 1)
        context.addPath(path.cgPath)
        context.fillPath()
        rasterizedPrimitiveCount += 1
        return Patch(context: context,
                     rect: CGRect(x: bounds.minX, y: CGFloat(height) - bounds.maxY,
                                  width: bounds.width, height: bounds.height))
    }

    private func merge(_ path: Path, band: Int) throws -> CGRect {
        if recordedGeometry != nil {
            recordedGeometry?.primitives.append((path, band))
            return .null
        }
        guard let patch = try patch(path, reusable: true) else { return .null }
        let rect = patch.rect
        for row in 0..<Int(rect.height) {
            let destination = masks[band] + (Int(rect.minY) + row) * width + Int(rect.minX)
            // Maximum coverage preserves opacity at intersections, including antialiased edges.
            vDSP_vmax(destination, 1, patch.pixels + row * patch.stride, 1,
                      destination, 1, vDSP_Length(rect.width))
        }
        return rect
    }

    /// Evaluate the hybrid formula directly in premultiplied RGBA. Native vector
    /// operations avoid unoptimized per-channel loops in Debug as well as Release.
    /// `base` may equal `output` during full replay; live frames use an immutable base.
    func composite(dirty rect: CGRect, over base: CGContext, into output: CGContext, erasure: CGContext? = nil) {
        guard !rect.isNull, !rect.isEmpty, let baseData = base.data, let outputData = output.data else { return }
        let basePixels = baseData.assumingMemoryBound(to: Float.self)
        let outputPixels = outputData.assumingMemoryBound(to: Float.self)
        let baseStride = base.bytesPerRow / MemoryLayout<Float>.stride
        let outputStride = output.bytesPerRow / MemoryLayout<Float>.stride
        // 8-bit alpha-only eraser mask (`WatchBitmapRenderer.erasureMask`).
        let erasurePixels = erasure?.data?.assumingMemoryBound(to: UInt8.self)
        let erasureStride = erasure?.bytesPerRow ?? 0
        let erasureAlpha = scratch + width * 4
        var unit: Float = 1 / 255
        let count = Int(rect.width)
        let n = vDSP_Length(count)
        let alpha = scratch
        let sourceFactor = scratch + width * 2
        let coefficient = scratch + width * 3
        var one: Float = 1
        var minusOne: Float = -1
        // watercolor-blend.md: C = (1-a)D + aS[(1-k) + kD].
        // Full watercolor coverage uses a=1; marker keeps its previous parameters.
        let k = style.blendingMode.multiplyWeight(for: style.instrument)
        var minusK = -k
        for y in Int(rect.minY)..<Int(rect.maxY) {
            let x = Int(rect.minX)
            let offset = y * width + x
            if style.instrument == .watercolor {
                // Average nested coverage masks for an opaque center and soft edges.
                vDSP_vclr(alpha, 1, n)
                for mask in masks {
                    vDSP_vadd(alpha, 1, mask + offset, 1, alpha, 1, n)
                }
                var bandWeight = Float(1) / Float(masks.count)
                vDSP_vsmul(alpha, 1, &bandWeight, alpha, 1, n)
            } else {
                alpha.update(from: masks[0] + offset, count: count)
                if let cap = endCap, y >= Int(cap.rect.minY), y < Int(cap.rect.maxY) {
                    let lo = max(x, Int(cap.rect.minX))
                    let hi = min(Int(rect.maxX), Int(cap.rect.maxX))
                    if hi > lo {
                        vDSP_vmax(alpha + lo - x, 1,
                                  cap.pixels + (y - Int(cap.rect.minY)) * cap.stride + lo - Int(cap.rect.minX), 1,
                                  alpha + lo - x, 1, vDSP_Length(hi - lo))
                    }
                }
                var opacity: Float = 0.7
                vDSP_vsmul(alpha, 1, &opacity, alpha, 1, n)
            }
            var inkAlpha = style.color.w * style.effectiveOpacity
            vDSP_vsmul(alpha, 1, &inkAlpha, alpha, 1, n)
            if let erasurePixels {
                vDSP_vfltu8(erasurePixels + y * erasureStride + x, 1, erasureAlpha, 1, n)
                vDSP_vsmul(erasureAlpha, 1, &unit, erasureAlpha, 1, n)
                vDSP_vmul(alpha, 1, erasureAlpha, 1, alpha, 1, n)
            }
            let backdrop = basePixels + y * baseStride + x * 4
            let destination = outputPixels + y * outputStride + x * 4
            if !style.blendingMode.usesMultiplyFastPath {
                for pixel in 0..<count {
                    let offset = pixel * 4
                    let baseColor = SIMD4<Float>(backdrop[offset], backdrop[offset + 1],
                                                 backdrop[offset + 2], backdrop[offset + 3])
                    var sourceColor = style.color
                    sourceColor.w = alpha[pixel]
                    let result = style.blendingMode.composite(base: baseColor, source: sourceColor,
                                                              instrument: style.instrument)
                    for channel in 0..<4 { destination[offset + channel] = result[channel] }
                }
                continue
            }
            // For premultiplied D with alpha Ad:
            // C = D(1-a+akS) + aS(1-kAd); Ac = Ad + a(1-Ad).
            vDSP_vsmsa(backdrop + 3, 4, &minusK, &one, sourceFactor, 1, n)
            vDSP_vmul(alpha, 1, sourceFactor, 1, sourceFactor, 1, n)
            for channel in 0..<3 {
                var source = style.color[channel]
                var factor = k * source - 1
                vDSP_vsmsa(alpha, 1, &factor, &one, coefficient, 1, n)
                vDSP_vmul(backdrop + channel, 4, coefficient, 1, destination + channel, 4, n)
                vDSP_vsma(sourceFactor, 1, &source, destination + channel, 4, destination + channel, 4, n)
            }
            vDSP_vsmsa(backdrop + 3, 4, &minusOne, &one, coefficient, 1, n)
            vDSP_vmul(alpha, 1, coefficient, 1, coefficient, 1, n)
            vDSP_vadd(backdrop + 3, 4, coefficient, 1, destination + 3, 4, n)
        }
    }
}
