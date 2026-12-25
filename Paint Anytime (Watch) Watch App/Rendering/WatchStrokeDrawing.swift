import SwiftUI
import simd

// Procedural watchOS brushes. Apple Pencil pressure/tilt and PencilKit's
// proprietary ink textures are not available to this finger-driven canvas.
nonisolated enum WatchStrokeDrawing {
    static func commands(for stroke: Stroke, region: CGRect? = nil, dryGeometry: DryGeometry? = nil) -> [WatchDrawingCommand] {
        guard stroke.raster == nil else { return [] }
        var context = WatchDrawingContext()
        let localRegion = region.map { $0.applying(stroke.transform.affine.inverted()) }
        draw(stroke, region: localRegion, dryGeometry: dryGeometry, in: &context)
        let exclusions = exclusionPaths(for: stroke)
        guard stroke.transform != .identity || !exclusions.isEmpty else { return context.storage.commands }
        return context.storage.commands.map { command in
            let outline: CGPath
            switch command.shape {
            case .fill(let path): outline = path.cgPath
            case .stroke(let path, let style):
                outline = path.cgPath.copy(strokingWithWidth: style.lineWidth,
                    lineCap: style.lineCap, lineJoin: style.lineJoin, miterLimit: style.miterLimit)
            }
            var transform = stroke.transform.affine
            let path = outline.copy(using: &transform) ?? outline
            return WatchDrawingCommand(shape: .fill(Path(path)), rgba: command.rgba,
                opacity: command.opacity, blendMode: command.blendMode, usesOpacityLayer: command.usesOpacityLayer,
                exclusionPaths: exclusions)
        }
    }

    static func exclusionPaths(for stroke: Stroke) -> [Path] {
        stroke.excludedAreas.map { polygon in
            var path = Path()
            if let first = polygon.first {
                path.move(to: point(first))
                for vertex in polygon.dropFirst() { path.addLine(to: point(vertex)) }
                path.closeSubpath()
            }
            return path.applying(stroke.transform.affine)
        }
    }

    // Cancel shared pixel edges, then round each closed contour. A single path
    // preserves holes and avoids seams between the saved horizontal spans.
    private static func smoothFillPath(_ rects: [SIMD4<Float>]) -> Path {
        guard let step = rects.first?.w, step > 0 else { return Path() }
        struct Vertex: Hashable { let x: Int; let y: Int }
        struct Edge: Hashable { let start: Vertex; let end: Vertex }
        var edges = Set<Edge>()
        func edge(_ a: Vertex, _ b: Vertex) {
            if edges.remove(Edge(start: b, end: a)) == nil {
                edges.insert(Edge(start: a, end: b))
            }
        }
        for rect in rects {
            let left = Int((rect.x / step).rounded())
            let right = Int(((rect.x + rect.z) / step).rounded())
            let y = Int((rect.y / step).rounded())
            let bottom = Int(((rect.y + rect.w) / step).rounded())
            guard right > left, bottom > y else { continue }
            for x in left..<right {
                edge(Vertex(x: x, y: y), Vertex(x: x + 1, y: y))
                edge(Vertex(x: x + 1, y: bottom), Vertex(x: x, y: bottom))
            }
            for row in y..<bottom {
                edge(Vertex(x: right, y: row), Vertex(x: right, y: row + 1))
                edge(Vertex(x: left, y: row + 1), Vertex(x: left, y: row))
            }
        }
        var outgoing: [Vertex: Set<Vertex>] = [:]
        for edge in edges { outgoing[edge.start, default: []].insert(edge.end) }
        func point(_ v: Vertex) -> CGPoint {
            CGPoint(x: CGFloat(v.x) * CGFloat(step), y: CGFloat(v.y) * CGFloat(step))
        }
        func midpoint(_ a: CGPoint, _ b: CGPoint) -> CGPoint {
            CGPoint(x: (a.x + b.x) / 2, y: (a.y + b.y) / 2)
        }
        var path = Path()
        while let start = outgoing.keys.first {
            var vertices = [start]
            var current = start
            while let next = outgoing[current]?.first {
                outgoing[current]?.remove(next)
                if outgoing[current]?.isEmpty == true { outgoing[current] = nil }
                current = next
                if current == start { break }
                vertices.append(current)
            }
            guard current == start, vertices.count >= 3 else { continue }
            let rawPoints = vertices.map(point)
            // Filter only within one source pixel, keeping the contour close to
            // the detected boundary while removing the staircase's sharp turns.
            let points = rawPoints.indices.map { index in
                var x: CGFloat = 0
                var y: CGFloat = 0
                for offset in -2...2 {
                    let sample = rawPoints[(index + offset + rawPoints.count) % rawPoints.count]
                    let weight: CGFloat = offset == 0 ? 3 : (abs(offset) == 1 ? 2 : 1)
                    x += sample.x * weight
                    y += sample.y * weight
                }
                return CGPoint(x: x / 9, y: y / 9)
            }
            path.move(to: midpoint(points.last!, points[0]))
            for index in points.indices {
                path.addQuadCurve(to: midpoint(points[index], points[(index + 1) % points.count]),
                                  control: points[index])
            }
            path.closeSubpath()
        }
        return path
    }

    private static func draw(_ stroke: Stroke, region: CGRect?, dryGeometry: DryGeometry?, in context: inout WatchDrawingContext) {
        guard !stroke.points.isEmpty else { return }
        let ink = stroke.style.color
        var paint = context
        switch stroke.style.instrument {
        case .fill:
            var path = Path()
            if stroke.style.smoothFill {
                path = smoothFillPath(stroke.fillRects ?? [])
            } else {
                for rect in stroke.fillRects ?? [] {
                    path.addRect(CGRect(x: CGFloat(rect.x), y: CGFloat(rect.y),
                                        width: CGFloat(rect.z), height: CGFloat(rect.w)))
                }
            }
            paint.fill(path, with: .color(ink))
        case .blur:
            // Opaque coverage mask; the bitmap renderer supplies the filtered ink.
            let mask = SIMD4<Float>(0, 0, 0, 1)
            paint.stroke(centerline(stroke), with: .color(mask), style: StrokeStyle(
                lineWidth: CGFloat(stroke.style.width), lineCap: .round, lineJoin: .round))
            drawDotIfNeeded(stroke, ink: mask, in: &paint)
        case .monoline:
            paint.stroke(centerline(stroke), with: .color(ink), style: StrokeStyle(
                lineWidth: CGFloat(stroke.style.width), lineCap: .round, lineJoin: .round))
            drawDotIfNeeded(stroke, ink: ink, in: &paint)
        case .pen:
            paint.fill(Path(BrushGeometry.roundPath(for: stroke)), with: .color(ink))
        case .fountainPen, .reed:
            paint.fill(shape(FountainPenGeometry.polygons(for: stroke)), with: .color(ink))
        case .marker:
            // Composite marker coverage once, even when a long path is drawn in batches.
            paint.usesOpacityLayer = true
            paint.opacity *= 0.7
            paint.blendMode = .multiply
            paint.fill(shape(BrushGeometry.markerPolygons(for: stroke)), with: .color(ink))
        case .pencil, .crayon:
            dryTexture(stroke, ink: ink, region: region, geometry: dryGeometry, in: &paint)
        case .watercolor:
            watercolor(stroke, ink: ink, in: &paint)
        case .eraser:
            guard stroke.style.eraserMode == .pixels else { return }
            // Erase alpha, never paint white over the drawing.
            paint.blendMode = .destinationOut
            paint.opacity *= Double(stroke.style.effectiveOpacity)
            paint.usesOpacityLayer = true
            paint.stroke(centerline(stroke), with: .color(SIMD4<Float>(0, 0, 0, 1)), style: StrokeStyle(
                lineWidth: CGFloat(stroke.style.width), lineCap: .round, lineJoin: .round))
            drawDotIfNeeded(stroke, ink: SIMD4<Float>(0, 0, 0, 1), in: &paint)
        }
    }

    private static func centerline(_ stroke: Stroke) -> Path {
        var path = Path()
        guard let first = stroke.points.first else { return path }
        path.move(to: point(first.position))
        for sample in stroke.points.dropFirst() { path.addLine(to: point(sample.position)) }
        return path
    }

    private static func drawDotIfNeeded(_ stroke: Stroke, ink: SIMD4<Float>, in context: inout WatchDrawingContext) {
        guard stroke.points.count == 1, let sample = stroke.points.first else { return }
        let radius = CGFloat(stroke.style.width) / 2
        context.fill(Path(ellipseIn: CGRect(x: CGFloat(sample.position.x) - radius,
                                           y: CGFloat(sample.position.y) - radius,
                                           width: radius * 2, height: radius * 2)), with: .color(ink))
    }

    private static func shape(_ polygons: [[SIMD2<Float>]]) -> Path {
        var path = Path()
        for polygon in polygons {
            guard let first = polygon.first else { continue }
            path.move(to: point(first))
            for vertex in polygon.dropFirst() { path.addLine(to: point(vertex)) }
            path.closeSubpath()
        }
        return path
    }

    // Paper-space grain: increasing the nib width exposes more grains instead
    // of spreading a fixed number over a larger footprint. One cell is deposited
    // only once per gesture, including joins and retraced sections.
    private static func dryTexture(_ stroke: Stroke, ink: SIMD4<Float>, region: CGRect?, geometry: DryGeometry?,
                               in context: inout WatchDrawingContext) {
        if let region, let field = geometry?.grainField, let geometry {
            // Incremental grains of the live gesture (default; Render debug → Incremental dry grains).
            field.draw(stroke, ink: ink, region: region, geometry: geometry, in: &context)
            return
        }
        let pastel = stroke.style.instrument == .crayon
        let geometry = geometry ?? DryGeometry()
        geometry.append(stroke)
        let travel = geometry.travel
        let contact = pastel ? 0.09 + 0.91 * min(1, Double(travel) / 4) : 1
        if let region, let paths = geometry.unchangedContours(in: region, contact: contact) {
            for band in paths.indices {
                var layer = context
                let pigment = pastel ? [0.48, 0.72, 0.93] : [0.56, 0.76, 0.94]
                layer.opacity *= pigment[band % 3] * [0.30, 0.65, 1.0][band / 3] * contact
                layer.fill(paths[band], with: .color(ink))
            }
            return
        }
        let strokeSeed = stroke.id.uuidString.utf8.reduce(0) { ($0 &* 31) &+ Int($1) }
        let cellSize = 0.48
        let footprints = geometry.index
        let feather = Double(max(0.35, min(2.4, stroke.style.width * 0.20)))
        let probes = (0..<8).map { index in
            let angle = Double(index) * Double.pi / 4
            return CGPoint(x: cos(angle) * feather, y: sin(angle) * feather)
        }
        var deposited = Set<SIMD2<Int>>()
        var visibleGrains: [DryGeometry.Grain] = []
        // Grains beyond this area (canvas points: the 2048 pt canvas limit and 512 pt around it, far
        // more than blur margins) never reach a raster. A damaged file's huge coordinate otherwise
        // made the loop below run for hours. The local limit keeps the cell indices below far inside
        // Int (a near-zero scale maps the area to astronomic local coordinates); a stroke shrunk 256×
        // still fits.
        let reachable = CGRect(x: -512, y: -512, width: 3_072, height: 3_072)
            .applying(stroke.transform.affine.inverted())
            .intersection(CGRect(x: -1_048_576, y: -1_048_576, width: 2_097_152, height: 2_097_152))
        let candidates = region.map { footprints.candidates(in: $0.insetBy(dx: -2, dy: -2)) }
            ?? Array(geometry.polygons.indices)
        // Segments always own grains before corner fans, as in full replay.
        let ordered = candidates.sorted {
            if geometry.isJoin[$0] != geometry.isJoin[$1] { return !geometry.isJoin[$0] }
            return $0 < $1
        }
        for polygonIndex in ordered {
            guard !Task.isCancelled else { return }
            let polygon = geometry.polygons[polygonIndex]
            let searchBounds = (region.map { footprints.bounds[polygonIndex].intersection($0.insetBy(dx: -2, dy: -2)) }
                ?? footprints.bounds[polygonIndex]).intersection(reachable)
            guard !searchBounds.isNull, !searchBounds.isEmpty else { continue }
            let delta = polygon.count == 4 ? polygon[3] - polygon[0]
                : (polygon.last ?? .zero) - (polygon.dropFirst().first ?? .zero)
            let frame = geometry.frames[polygonIndex]
            let tangent = frame?.tangent ?? (simd_length(delta) > 0.001 ? simd_normalize(delta) : SIMD2<Float>(0, 1))
            let normal = SIMD2<Float>(-tangent.y, tangent.x)
            let bounds = searchBounds
            guard !bounds.isNull, !bounds.isEmpty else { continue }
            let minX = Int(floor(bounds.minX / cellSize))
            let maxX = Int(floor(bounds.maxX / cellSize))
            let minY = Int(floor(bounds.minY / cellSize))
            let maxY = Int(floor(bounds.maxY / cellSize))
            for y in minY...maxY {
                guard !Task.isCancelled else { return }
                // Only the cells this row of the polygon reaches: a thin diagonal segment's
                // bounds are mostly empty. Cells outside fail `contains` below either way.
                guard let span = Self.span(of: polygon, rows: Double(y) * cellSize, Double(y + 1) * cellSize) else { continue }
                let rowMinX = max(minX, Int(max(Double(minX), ((span.lowerBound - cellSize) / cellSize).rounded(.down))))
                let rowMaxX = min(maxX, Int(min(Double(maxX), ((span.upperBound + cellSize) / cellSize).rounded(.down))))
                guard rowMinX <= rowMaxX else { continue }
                for x in rowMinX...rowMaxX {
                    let cell = SIMD2<Int>(x, y)
                    guard !deposited.contains(cell) else { continue }
                    let seed = (x &* 73856093) ^ (y &* 19349663) ^ strokeSeed
                    let cached = geometry.grainCache[cell]
                    let center = cached?.center ?? CGPoint(
                        x: (Double(x) + noise(seed)) * cellSize,
                        y: (Double(y) + noise(seed &+ 1)) * cellSize)
                    guard cached?.owner == polygonIndex || footprints.contains(center, in: polygonIndex) else { continue }
                    deposited.insert(cell)
                    let localRevision = footprints.revision(in: CGRect(x: center.x, y: center.y, width: 0, height: 0)
                        .insetBy(dx: -feather, dy: -feather))
                    let reusable = cached.map {
                        $0.owner == polygonIndex && ($0.fullCoverage || $0.revision == localRevision)
                    } ?? false
                    let grain: DryGeometry.Grain?
                    if reusable {
                        grain = cached?.grain
                        geometry.grainCacheHits += 1
                    } else {
                        var fullCoverage = false
                        grain = { () -> DryGeometry.Grain? in
                            // Density and opacity fall near the boundary of the complete
                            // stroke, not at individual event segments. Broken edge grains
                            // retain the flat cap without a hard rectangular silhouette.
                            let local = SIMD2<Float>(Float(center.x), Float(center.y)) - (frame?.origin ?? .zero)
                            let alongDistance = simd_dot(local, tangent)
                            let acrossDistance = abs(simd_dot(local, normal))
                            let margin = Float(feather) + 0.0001
                            let safelyInside = !geometry.isJoin[polygonIndex] && frame != nil &&
                                alongDistance > margin && alongDistance < (frame?.length ?? 0) - margin &&
                                acrossDistance < max(0.1, stroke.style.width) / 2 - margin
                            let inside = safelyInside ? 8 : probes.reduce(0) { count, offset in
                                count + (footprints.contains(CGPoint(
                                    x: center.x + offset.x, y: center.y + offset.y)) ? 1 : 0)
                            }
                            fullCoverage = inside == 8
                            geometry.coverageProbeCount += safelyInside ? 0 : 8
                            let coverage = Double(inside) / Double(probes.count)
                            let edgeDensity = 0.12 + 0.88 * pow(coverage, 3)
                            guard noise(seed &+ 11) < edgeDensity else { return nil }
                            let edgeBand = coverage > 0.87 ? 2 : (coverage > 0.62 ? 1 : 0)
                            // Overlapping irregular grains form dense graphite clusters.
                            // Coarser paper tooth modulates them independently of nib width.
                            let toothX = Int(floor(Double(center.x) / 1.8))
                            let toothY = Int(floor(Double(center.y) / 1.8))
                            let tooth = noise((toothX &* 83492791) ^ (toothY &* Int(truncatingIfNeeded: UInt32(2971215073))) ^ strokeSeed)
                            let centerVector = SIMD2<Float>(Float(center.x), Float(center.y))
                            // Long correlated grooves come from the nib, while paper
                            // tooth supplies smaller chips. The grains themselves are
                            // compact, avoiding the previous field of little dashes.
                            var groove = 0.5
                            var wear = 0.5
                            if pastel {
                                let relative = centerVector - (frame?.origin ?? stroke.points[0].position)
                                let acrossNib = Double(simd_dot(relative, normal))
                                let pathDistance = Double((frame?.distance ?? 0) +
                                    min(frame?.length ?? 0, max(0, simd_dot(relative, tangent))))
                                let lane = acrossNib / 0.85
                                let laneIndex = Int(floor(lane))
                                let laneFraction = lane - floor(lane)
                                let laneBlend = laneFraction * laneFraction * (3 - 2 * laneFraction)
                                let grooveA = noise((laneIndex &* 961748941) ^ strokeSeed)
                                let grooveB = noise(((laneIndex &+ 1) &* 961748941) ^ strokeSeed)
                                groove = grooveA + (grooveB - grooveA) * laneBlend
                                let run = pathDistance / 14
                                let runIndex = Int(floor(run))
                                let runFraction = run - floor(run)
                                let runBlend = runFraction * runFraction * (3 - 2 * runFraction)
                                let wearA = noise((runIndex &* 982451653) ^ (laneIndex &* 31) ^ strokeSeed)
                                let wearB = noise(((runIndex &+ 1) &* 982451653) ^ (laneIndex &* 31) ^ strokeSeed)
                                wear = wearA + (wearB - wearA) * runBlend
                            }
                            let scraped = groove < 0.30 && wear > 0.20
                            let gap = pastel ? (scraped ? 0.92 : (tooth < 0.15 ? 0.48 : 0.015))
                                : (tooth < 0.22 ? 0.30 : 0.025)
                            guard noise(seed &+ 2) > gap else { return nil }
                            let pigmentBand = pastel
                                ? (groove > 0.57 ? 2 : min(2, Int(noise(seed &+ 3) * 3)))
                                : min(2, Int(noise(seed &+ 3) * 3))
                            let band = edgeBand * 3 + pigmentBand
                            let grainScale: Float = tooth < 0.22 ? 0.75 : 1
                            let halfWidth = Float(pastel ? 0.25 + noise(seed &+ 4) * 0.21
                                                  : 0.30 + noise(seed &+ 4) * 0.34) * grainScale
                            let halfLength = Float(pastel ? 0.28 + noise(seed &+ 5) * 0.32
                                                   : 0.24 + noise(seed &+ 5) * 0.32) * grainScale
                            let angle = pastel ? atan2(tangent.y, tangent.x) + Float(noise(seed &+ 6) - 0.5) * 0.28
                                : Float(noise(seed &+ 6)) * 2 * Float.pi
                            let along = SIMD2<Float>(cos(angle), sin(angle))
                            let across = SIMD2<Float>(-along.y, along.x)
                            let p = SIMD2<Float>(Float(center.x), Float(center.y))
                            let u = across * halfWidth
                            let v = along * halfLength
                            return DryGeometry.Grain(a: p - u - v * 0.7, b: p + u * 0.6 - v,
                                                     c: p + u + v * 0.5, d: p - u * 0.7 + v, band: band)
                        }()
                        geometry.grainBuildCount += 1
                        // Bounded per-gesture memory, including cached empty cells.
                        // Eviction affects speed only, never pigment or random seeds.
                        geometry.grainCache[cell] = DryGeometry.CachedGrain(owner: polygonIndex,
                            revision: localRevision, center: center, fullCoverage: fullCoverage, grain: grain)
                    }
                    if let grain { visibleGrains.append(grain) }
                }
            }
        }
        guard !Task.isCancelled else { return }
        let bands = geometry.contours(for: visibleGrains, region: region, contact: contact)
        for band in bands.indices {
            var layer = context
            let pigment = pastel ? [0.48, 0.72, 0.93] : [0.56, 0.76, 0.94]
            // Contact builds over a short travel distance, independent of the
            // number of touch events. A circular rub quickly becomes saturated.
            layer.opacity *= pigment[band % 3] * [0.30, 0.65, 1.0][band / 3] * contact
            layer.fill(bands[band], with: .color(ink))
        }
    }

    /// Bounded least-recently-used storage. Hits and eviction are constant time.
    final class RecentCache<Key: Hashable, Value> {
        private final class Node {
            let key: Key
            var value: Value
            weak var previous: Node?
            var next: Node?
            init(_ key: Key, _ value: Value) { self.key = key; self.value = value }
        }
        private let capacity: Int
        private var entries: [Key: Node] = [:]
        private var first: Node?
        private var last: Node?
        init(capacity: Int) { self.capacity = capacity }
        private func touch(_ node: Node) {
            if last === node { return }
            if let previous = node.previous { previous.next = node.next }
            else if first === node { first = node.next }
            node.next?.previous = node.previous
            node.previous = last; node.next = nil
            last?.next = node
            last = node
            if first == nil { first = node }
        }
        subscript(key: Key) -> Value? {
            get {
                guard let node = entries[key] else { return nil }
                touch(node)
                return node.value
            }
            set {
                guard let value = newValue else { return }
                if let node = entries[key] { node.value = value; touch(node); return }
                let node = Node(key, value)
                entries[key] = node
                touch(node)
                if entries.count > capacity, let victim = first {
                    first = victim.next; first?.previous = nil
                    victim.next = nil
                    entries.removeValue(forKey: victim.key)
                }
            }
        }
        func removeAll(keepingCapacity: Bool = false) {
            // Detach iteratively, avoiding recursive destruction of a long chain.
            while let node = first { first = node.next; node.next = nil }
            last = nil
            entries.removeAll(keepingCapacity: keepingCapacity)
        }
        deinit { removeAll() }
    }

    /// Append-only geometry and spatial index owned by one active gesture.
    final class DryGeometry {
        struct Grain: Equatable {
            let a: SIMD2<Float>
            let b: SIMD2<Float>
            let c: SIMD2<Float>
            let d: SIMD2<Float>
            let band: Int
        }
        private struct Contours {
            let grains: [Grain]
            let paths: [Path]
            let contact: Double
            let revision: UInt64
            var coverageRevision: Int
        }
        private let contourCache = RecentCache<SIMD4<Double>, Contours>(capacity: 64)
        private var nextContourRevision: UInt64 = 0
        var contourBuildCount = 0
        /// Set for gestures drawn with the incremental grain field; nil keeps `dryTexture`.
        var grainField: DryGrainField?
        /// Incremented whenever the polygons are discarded and rebuilt.
        private(set) var generation = 0
        private(set) var contourCacheHits = 0

        private func regionKey(_ rect: CGRect) -> SIMD4<Double> {
            SIMD4(Double(rect.minX), Double(rect.minY), Double(rect.width), Double(rect.height))
        }

        func unchangedContours(in region: CGRect, contact: Double) -> [Path]? {
            guard let entry = contourCache[regionKey(region)], entry.contact == contact,
                  entry.coverageRevision == index.revision(in: region.insetBy(dx: -5, dy: -5)) else { return nil }
            contourCacheHits += 1
            return entry.paths
        }

        func contourRevision(in region: CGRect) -> UInt64? {
            contourCache[regionKey(region)]?.revision
        }

        func contours(for grains: [Grain], region: CGRect?, contact: Double) -> [Path] {
            let key = region.map(regionKey)
            let previous = key.flatMap { contourCache[$0] }
            let sameGrains = previous.map { $0.grains == grains } ?? false
            if sameGrains, let previous, previous.contact == contact {
                contourCacheHits += 1
                if let key, let region {
                    var validated = previous
                    validated.coverageRevision = index.revision(in: region.insetBy(dx: -5, dy: -5))
                    contourCache[key] = validated
                }
                return previous.paths
            }
            let paths: [Path]
            if sameGrains, let previous {
                // Opening pressure changes opacity without changing the contours.
                paths = previous.paths
                contourCacheHits += 1
            } else {
                let bands = (0..<9).map { _ in CGMutablePath() }
                for grain in grains {
                    let path = bands[grain.band]
                    path.move(to: point(grain.a))
                    path.addLine(to: point(grain.b))
                    path.addLine(to: point(grain.c))
                    path.addLine(to: point(grain.d))
                    path.closeSubpath()
                }
                paths = bands.map { Path($0) }
                contourBuildCount += 1
            }
            if let key {
                nextContourRevision &+= 1
                contourCache[key] = Contours(grains: grains, paths: paths, contact: contact,
                                             revision: nextContourRevision,
                    coverageRevision: region.map { index.revision(in: $0.insetBy(dx: -5, dy: -5)) } ?? 0)
            }
            return paths
        }

        struct CachedGrain {
            let owner: Int
            let revision: Int
            let center: CGPoint
            let fullCoverage: Bool
            let grain: Grain?
        }
        let grainCache = RecentCache<SIMD2<Int>, CachedGrain>(capacity: 32768)
        var grainBuildCount = 0
        var grainCacheHits = 0
        var coverageProbeCount = 0
        struct Frame {
            let origin: SIMD2<Float>
            let tangent: SIMD2<Float>
            let length: Float
            let distance: Float
        }
        var polygons: [[SIMD2<Float>]] = []
        var frames: [Frame?] = []
        var isJoin: [Bool] = []
        var index = DryFootprintIndex(polygons: [])
        private var firstFrames: [SIMD2<Float>: Frame] = [:]
        private var points: [SIMD2<Float>] = []
        private var count = 0
        private var distance: Float = 0
        private(set) var travel: Float = 0

        func append(_ stroke: Stroke) {
            guard stroke.points.count > count else { return }
            // The tiny opening changes from a resting footprint to a moving nib.
            if travel < 0.5 {
                generation &+= 1
                polygons.removeAll(); frames.removeAll(); isJoin.removeAll()
                grainCache.removeAll(keepingCapacity: true)
                contourCache.removeAll(keepingCapacity: true)
                index = DryFootprintIndex(polygons: [])
                firstFrames.removeAll(); points.removeAll()
                count = 0; distance = 0; travel = 0
            }
            for i in count..<stroke.points.count {
                let p = stroke.points[i].position
                if i > 0 { travel += simd_distance(stroke.points[i - 1].position, p) }
                guard let previous = points.last else { points.append(p); continue }
                // Coalesce only exactly collinear forward samples within this
                // batch. Original document points and all turns are retained.
                if i + 1 < stroke.points.count {
                    let a = p - previous
                    let b = stroke.points[i + 1].position - p
                    if a.x * b.y - a.y * b.x == 0 && simd_dot(a, b) > 0 { continue }
                }
                let length = simd_distance(previous, p)
                guard length > 0.001 else { continue }
                let frame = Frame(origin: previous, tangent: (p - previous) / length,
                                  length: length, distance: distance)
                if firstFrames[previous] == nil { firstFrames[previous] = frame }
                let tail = Array(points.suffix(2)) + [p]
                let samples = tail.map { PointerSample(position: $0, pressure: 1, timestamp: 0) }
                let shapes = BrushGeometry.pencilPolygons(for: Stroke(points: samples, style: stroke.style))
                let segmentIndex = tail.count - 2
                add(shapes[segmentIndex], frame: frame, join: false)
                if shapes.count > tail.count - 1 {
                    add(shapes[shapes.count - 1], frame: firstFrames[previous], join: true)
                }
                distance += length
                points.append(p)
            }
            count = stroke.points.count
            if points.count == 1 || (stroke.style.instrument == .crayon && travel < 0.5), let p = points.first {
                generation &+= 1
                polygons.removeAll(); frames.removeAll(); isJoin.removeAll()
                grainCache.removeAll(keepingCapacity: true)
                contourCache.removeAll(keepingCapacity: true)
                index = DryFootprintIndex(polygons: [])
                let r = stroke.style.instrument == .crayon
                    ? max(0.1, stroke.style.width) * 0.38 : min(3, max(0.1, stroke.style.width)) / 2
                add([p + SIMD2(-r, -r), p + SIMD2(r, -r), p + SIMD2(r, r), p + SIMD2(-r, r)],
                    frame: nil, join: false)
            }
        }

        private func add(_ polygon: [SIMD2<Float>], frame: Frame?, join: Bool) {
            polygons.append(polygon); frames.append(frame); isJoin.append(join)
            index.append(polygon)
        }
    }

    /// Exact vector coverage with a spatial broad phase; no raster mask or
    /// resolution-dependent approximation is introduced into the texture.
    struct DryFootprintIndex {
        private(set) var paths: [CGPath] = []
        private(set) var bounds: [CGRect] = []
        private struct Rectangle {
            let origin: SIMD2<Double>
            let u: SIMD2<Double>
            let v: SIMD2<Double>
            let u2: Double
            let v2: Double
        }
        private var rectangles: [Rectangle?] = []
        /// Inward half-planes of a convex polygon (corner fans): `dot(point - origin, normal)`
        /// is the distance inside that edge. Stored flat; `convexEdges[index]` is the range.
        private struct HalfPlane {
            let origin: SIMD2<Double>
            let normal: SIMD2<Double>
        }
        private var halfPlanes: [HalfPlane] = []
        private var convexEdges: [Range<Int>?] = []
        /// Distance from an edge, in points, inside which Core Graphics decides.
        private static let convexMargin = 0.0001
        private var tiles: [SIMD2<Int>: [Int]] = [:]
        private let tileSize: CGFloat = 8
        private var tileRevisions: [SIMD2<Int>: Int] = [:]
        /// Polygons whose bounds span more tiles than `maximumTiles` (far beyond any canvas,
        /// as from a damaged file's huge coordinate) or are not finite. Filing one in every
        /// tile it covers never finished; every query checks these instead.
        private var oversized: [Int] = []
        private var oversizedRevision = 0
        /// A 2048 pt canvas spans 65 536 tiles; four times that leaves room for margins and transforms.
        private static let maximumTiles = 1 << 18
        /// Tile coordinates are clamped here so `Int` conversion never traps; the clamp is
        /// monotonic, so a polygon and a query that overlap still share a tile.
        private static let tileLimit: CGFloat = 1e15

        /// The tiles `rect` covers, or nil when its bounds are not finite.
        private func tileRange(_ rect: CGRect) -> (x: ClosedRange<Int>, y: ClosedRange<Int>)? {
            guard rect.minX.isFinite, rect.minY.isFinite, rect.maxX.isFinite, rect.maxY.isFinite else { return nil }
            func tile(_ value: CGFloat) -> Int {
                Int(min(Self.tileLimit, max(-Self.tileLimit, (value / tileSize).rounded(.down))))
            }
            return (tile(rect.minX)...tile(rect.maxX), tile(rect.minY)...tile(rect.maxY))
        }

        private static func tileCount(_ range: (x: ClosedRange<Int>, y: ClosedRange<Int>)) -> Double {
            Double(range.x.count) * Double(range.y.count)
        }

        init(polygons: [[SIMD2<Float>]]) {
            for polygon in polygons { append(polygon) }
        }

        mutating func append(_ polygon: [SIMD2<Float>]) {
            let path = shape([polygon]).cgPath
            let rect = path.boundingBoxOfPath
            let index = paths.count
            paths.append(path); bounds.append(rect)
            var rectangle: Rectangle?
            if polygon.count == 4 {
                let p = polygon.map { SIMD2<Double>(Double($0.x), Double($0.y)) }
                let u = p[1] - p[0], v = p[3] - p[0]
                let u2 = simd_length_squared(u), v2 = simd_length_squared(v)
                if u2 > 0, v2 > 0, abs(simd_dot(u, v)) < 1e-8 * sqrt(u2 * v2),
                   simd_length(p[2] - (p[0] + u + v)) < 0.000001 {
                    rectangle = Rectangle(origin: p[0], u: u, v: v, u2: u2, v2: v2)
                }
            }
            rectangles.append(rectangle)
            convexEdges.append(rectangle == nil ? appendConvex(polygon) : nil)
            guard !rect.isNull, !rect.isEmpty else { return }
            guard let range = tileRange(rect), Self.tileCount(range) <= Double(Self.maximumTiles) else {
                oversized.append(index)
                oversizedRevision = paths.count
                return
            }
            for y in range.y {
                for x in range.x {
                    tiles[SIMD2(x, y), default: []].append(index)
                    tileRevisions[SIMD2(x, y)] = paths.count
                }
            }
        }

        /// Half-planes of `polygon` when it is a simple convex polygon, else nil (Core Graphics
        /// only). Fans from `BrushGeometry.pencilPolygons` turn at most π, so they qualify.
        private mutating func appendConvex(_ polygon: [SIMD2<Float>]) -> Range<Int>? {
            // Distinct consecutive vertices; a repeated vertex adds no edge.
            var points: [SIMD2<Double>] = []
            for vertex in polygon {
                let p = SIMD2<Double>(Double(vertex.x), Double(vertex.y))
                guard p.x.isFinite, p.y.isFinite else { return nil }
                if let last = points.last, last == p { continue }
                points.append(p)
            }
            if points.count > 1, points.first == points.last { points.removeLast() }
            guard points.count >= 3 else { return nil }
            // Twice the signed area gives the orientation; a sliver is left to Core Graphics.
            var area = 0.0
            for i in points.indices {
                let a = points[i], b = points[(i + 1) % points.count]
                area += a.x * b.y - a.y * b.x
            }
            guard abs(area) > 1e-6 else { return nil }
            let orientation: Double = area > 0 ? 1 : -1
            // Convex and simple: every turn goes the same way and they add up to one full turn.
            var turning = 0.0
            for i in points.indices {
                let a = points[i], b = points[(i + 1) % points.count], c = points[(i + 2) % points.count]
                let u = b - a, v = c - b
                let cross = u.x * v.y - u.y * v.x
                if cross * orientation < -1e-9 * simd_length(u) * simd_length(v) { return nil }
                turning += atan2(cross, simd_dot(u, v))
            }
            guard abs(abs(turning) - 2 * Double.pi) < 1e-6 else { return nil }
            let start = halfPlanes.count
            for i in points.indices {
                let a = points[i], b = points[(i + 1) % points.count]
                let edge = b - a
                let length = simd_length(edge)
                guard length > 0 else { continue }
                // Left normal for a counter-clockwise polygon, right for clockwise: inward.
                let normal = SIMD2(-edge.y, edge.x) * (orientation / length)
                halfPlanes.append(HalfPlane(origin: a, normal: normal))
            }
            return start..<halfPlanes.count
        }

        func revision(in rect: CGRect) -> Int {
            guard !rect.isNull else { return 0 }
            // A query too large to walk may have changed anywhere.
            guard let range = tileRange(rect), Self.tileCount(range) <= Double(Self.maximumTiles) else { return paths.count }
            var result = oversizedRevision
            for y in range.y {
                for x in range.x {
                    result = max(result, tileRevisions[SIMD2(x, y)] ?? 0)
                }
            }
            return result
        }

        func candidates(in rect: CGRect) -> [Int] {
            guard !rect.isNull, !rect.isEmpty else { return [] }
            guard let range = tileRange(rect), Self.tileCount(range) <= Double(Self.maximumTiles) else {
                return Array(paths.indices)
            }
            var result = Set(oversized)
            for y in range.y {
                for x in range.x {
                    for index in tiles[SIMD2(x, y)] ?? [] { result.insert(index) }
                }
            }
            return Array(result)
        }

        func contains(_ point: CGPoint, in index: Int) -> Bool {
            quickContains(point, in: index) ?? pathContains(point, in: index)
        }

        /// The answer without Core Graphics when `point` is clearly inside or outside a
        /// rectangle or convex polygon; nil near an edge or for other shapes.
        @inline(__always) func quickContains(_ point: CGPoint, in index: Int) -> Bool? {
            if let r = rectangles[index] {
                let d = SIMD2<Double>(Double(point.x), Double(point.y)) - r.origin
                let u = simd_dot(d, r.u) / r.u2, v = simd_dot(d, r.v) / r.v2
                let epsilon = 0.00001
                if u > epsilon && u < 1 - epsilon && v > epsilon && v < 1 - epsilon { return true }
                if u < -epsilon || u > 1 + epsilon || v < -epsilon || v > 1 + epsilon { return false }
                return nil
            }
            if let edges = convexEdges[index] {
                let p = SIMD2<Double>(Double(point.x), Double(point.y))
                var clearlyInside = true
                for edge in edges {
                    let plane = halfPlanes[edge]
                    let distance = simd_dot(p - plane.origin, plane.normal)
                    if distance < -Self.convexMargin { return false }
                    if distance <= Self.convexMargin { clearlyInside = false }
                }
                return clearlyInside ? true : nil
            }
            return nil
        }

        /// Core Graphics' answer, which keeps its edge conventions at boundaries.
        func pathContains(_ point: CGPoint, in index: Int) -> Bool {
            paths[index].contains(point)
        }

        func contains(_ point: CGPoint) -> Bool {
            guard let range = tileRange(CGRect(origin: point, size: .zero)) else { return false }
            let candidates = (tiles[SIMD2(range.x.lowerBound, range.y.lowerBound)] ?? []) + oversized
            for index in candidates {
                let rect = bounds[index]
                guard point.x >= rect.minX, point.x <= rect.maxX,
                      point.y >= rect.minY, point.y <= rect.maxY else { continue }
                if contains(point, in: index) { return true }
            }
            return false
        }
    }

    private static func watercolor(_ stroke: Stroke, ink: SIMD4<Float>, in context: inout WatchDrawingContext) {
        let points = BrushGeometry.spacedPoints(for: stroke, spacing: max(0.5, stroke.style.width * 0.12))
        // Nested translucent washes produce a soft edge. Each wash is filled once;
        // separate strokes build color, without dark joints between input samples.
        for band in 0..<6 {
            var wash = Path()
            for (index, position) in points.enumerated() {
                let r = watercolorRadius(width: stroke.style.width, band: band, index: index)
                wash.addEllipse(in: CGRect(x: Double(position.x) - r, y: Double(position.y) - r,
                                           width: r * 2, height: r * 2))
            }
            var layer = context
            layer.blendMode = .multiply
            layer.opacity *= 1 - pow(1 - 0.7, 1.0 / 6)
            layer.fill(wash, with: .color(ink))
        }
    }

    static func watercolorRadius(width: Float, band: Int, index: Int) -> Double {
        Double(width) / 2 * (1 - Double(band) * 0.105) * (0.92 + noise(index &* 13) * 0.08)
    }

    /// The x extent of `polygon` within the rows `top...bottom`, or nil when it misses them.
    /// A closed outline that reaches the band crosses it with some edge, so the clipped
    /// edges bound every interior point of the band (concave outlines included).
    static func span(of polygon: [SIMD2<Float>], rows top: Double, _ bottom: Double) -> ClosedRange<Double>? {
        var low = Double.infinity, high = -Double.infinity
        for index in polygon.indices {
            let a = polygon[index], b = polygon[(index + 1) % polygon.count]
            let ax = Double(a.x), ay = Double(a.y), bx = Double(b.x), by = Double(b.y)
            guard max(ay, by) >= top, min(ay, by) <= bottom else { continue }
            if ay == by {
                low = min(low, ax, bx); high = max(high, ax, bx)
                continue
            }
            let t0 = (max(top, min(ay, by)) - ay) / (by - ay)
            let t1 = (min(bottom, max(ay, by)) - ay) / (by - ay)
            let x0 = ax + (bx - ax) * t0, x1 = ax + (bx - ax) * t1
            low = min(low, x0, x1); high = max(high, x0, x1)
        }
        return low <= high ? low...high : nil
    }

    static func noise(_ seed: Int) -> Double {
        var value = UInt64(truncatingIfNeeded: seed) &+ 0x9e3779b97f4a7c15
        value = (value ^ (value >> 30)) &* 0xbf58476d1ce4e5b9
        value = (value ^ (value >> 27)) &* 0x94d049bb133111eb
        return Double((value ^ (value >> 31)) & 0xffff) / 65535
    }

    private static func point(_ p: SIMD2<Float>) -> CGPoint {
        CGPoint(x: CGFloat(p.x), y: CGFloat(p.y))
    }
}
