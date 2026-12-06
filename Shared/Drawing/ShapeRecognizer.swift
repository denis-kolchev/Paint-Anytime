import Foundation
import simd

/// Geometry-only recognition; does not depend on brush width, color or rendering.
nonisolated enum ShapeRecognizer {
    enum Kind: String { case line, arc, circle, ellipse, rectangle, square, triangle, quadrilateral
        case pentagon, hexagon, regularPolygon, arrow, curvedArrow, blockArrow, cloud, star, heart, speechBubble }
    struct Result {
        let kind: Kind
        let confidence: Float
        let points: [SIMD2<Float>]
        let anchor: SIMD2<Float>
    }
    private struct Candidate {
        let kind: Kind
        let error: Float
        let points: [SIMD2<Float>]
        let anchor: SIMD2<Float>
    }

    /// `chordTolerance`: how far the straight segments of a curved outline may stray from
    /// the curve, in points. Fewer points are cheaper, but show as facets on clean ink.
    static func recognize(_ samples: [PointerSample], chordTolerance: Float = 0.02) -> Result? {
        guard samples.count >= 3, samples.allSatisfy({ $0.position.x.isFinite && $0.position.y.isFinite }) else { return nil }
        var raw: [SIMD2<Float>] = []
        for sample in samples where raw.last.map({ simd_distance($0, sample.position) > 0.2 }) ?? true {
            raw.append(sample.position)
        }
        guard raw.count >= 3 else { return nil }
        let length = pathLength(raw)
        let minP = raw.reduce(raw[0]) { simd_min($0, $1) }, maxP = raw.reduce(raw[0]) { simd_max($0, $1) }
        let size = maxP - minP, diagonal = simd_length(size)
        guard diagonal >= 12, length >= 16, length < diagonal * 7 else { return nil }
        let points = resample(raw, count: 80)
        let start = raw[0], end = raw[raw.count - 1]
        let loop = closedLoop(raw, diagonal: diagonal)
        var candidates: [Candidate] = []

        // A wide seam may still be an intentional arc, so both readings compete.
        if loop.map({ $0.gap > diagonal * 0.12 }) ?? true {
            let span = simd_distance(start, end)
            if span > diagonal * 0.75, length / max(1, span) < 1.15 {
                let error = rms(points.map { distance($0, start, end) }) / diagonal
                let worst = points.map { distance($0, start, end) }.max() ?? 0
                if error < 0.035, worst < max(2, diagonal * 0.085) {
                    candidates.append(Candidate(kind: .line, error: error, points: [start, end], anchor: start))
                }
            }
            if let arc = arc(points, diagonal: diagonal) { candidates.append(arc) }
            if let curved = curvedArrow(raw, diagonal: diagonal) { candidates.append(curved) }
            if let arrow = arrow(raw.count > 256 ? resample(raw, count: 256) : raw, diagonal: diagonal) { candidates.append(arrow) }
        }
        if let loop {
            // Explicit closure removes a small hand-drawn seam for polygon fitting.
            let outline = loop.points + [loop.points[0]]
            let ring = resample(outline, count: 80)
            var closed: [Candidate] = []
            let polygonFit = polygon(ring, diagonal: diagonal)
            if let polygonFit { closed.append(polygonFit) }
            // Five or more sharp corners make a polygon even when a circle fits within tolerance.
            if polygonFit.map({ $0.points.count < 6 }) ?? true,
               let ellipse = ellipse(resample(loop.points, count: 80), diagonal: diagonal,
                                     chordTolerance: chordTolerance) { closed.append(ellipse) }
            closed += templateCandidates(outline, diagonal: diagonal, chordTolerance: chordTolerance)
            if let cloud = cloud(resample(outline, count: 128), diagonal: diagonal,
                                 chordTolerance: chordTolerance) { closed.append(cloud) }
            let penalty = max(0, loop.gap / diagonal - 0.08) * 0.05
            candidates += closed.map { Candidate(kind: $0.kind, error: $0.error + penalty, points: $0.points, anchor: $0.anchor) }
        }
        let sorted = candidates.sorted { $0.error < $1.error }
        guard let best = sorted.first, best.error < 0.045 else { return nil }
        // Ambiguous curves are preferable to an incorrect snap.
        if let other = sorted.dropFirst().first(where: { $0.kind != best.kind }),
           other.error - best.error < 0.002 { return nil }
        return Result(kind: best.kind, confidence: max(0, 1 - best.error * 4),
                      points: best.points, anchor: best.anchor)
    }

    /// Finds the drawn loop where the stroke's end comes closest to its beginning,
    /// cutting an overshoot past the start, so the end need not land on it exactly.
    private static func closedLoop(_ raw: [SIMD2<Float>], diagonal: Float) -> (points: [SIMD2<Float>], gap: Float)? {
        let dense = resample(raw, count: 160)
        let n = dense.count
        guard n >= 20 else { return nil }
        let head = 0..<(n / 4), tail = (n * 3 / 5)..<n
        var gap = Float.infinity
        for i in head { for j in tail { gap = min(gap, simd_distance(dense[i], dense[j])) } }
        guard gap <= max(3, diagonal * 0.25) else { return nil }
        // Among near-closest pairs keep the longest loop, so an outline that
        // revisits a point is not cut short.
        let slack = max(0.5, diagonal * 0.01)
        var best = (0, n - 1), span = -1
        for i in head {
            for j in tail where j - i > span && simd_distance(dense[i], dense[j]) <= gap + slack {
                best = (i, j); span = j - i
            }
        }
        // Cut the original samples, keeping their detail for vertex counting.
        var cumulative: [Float] = [0]
        for (a, b) in zip(raw, raw.dropFirst()) { cumulative.append(cumulative[cumulative.count - 1] + simd_distance(a, b)) }
        let step = cumulative[cumulative.count - 1] / Float(n - 1)
        func rawIndex(_ k: Int) -> Int { cumulative.firstIndex { $0 >= Float(k) * step - 0.001 } ?? raw.count - 1 }
        let lower = rawIndex(best.0), upper = max(lower, rawIndex(best.1))
        let points: [SIMD2<Float>] = [dense[best.0]] + raw[lower..<upper] + [dense[best.1]]
        guard pathLength(points) > diagonal * 2 else { return nil }
        return (points, simd_distance(points[0], points[points.count - 1]))
    }

    /// Counts direction changes sharper than about 31° over three-sample chords.
    /// Light smoothing keeps hand jitter on a circle from reading as corners.
    private static func sharpCorners(_ ring: [SIMD2<Float>]) -> Int {
        let raw = Array(ring.dropLast()), n = raw.count
        guard n >= 16 else { return 0 }
        let p = (0..<n).map { i -> SIMD2<Float> in (raw[(i + n - 1) % n] + raw[i] * 2 + raw[(i + 1) % n]) / 4 }
        let turns = (0..<n).map { i -> Float in
            let a = p[i] - p[(i + n - 3) % n], b = p[(i + 3) % n] - p[i]
            return abs(atan2(a.x * b.y - a.y * b.x, simd_dot(a, b)))
        }
        return (0..<n).filter { i in
            turns[i] > 0.55 && (1...4).allSatisfy { turns[(i + n - $0) % n] < turns[i] && turns[(i + $0) % n] <= turns[i] }
        }.count
    }

    private static func ellipse(_ p: [SIMD2<Float>], diagonal: Float, chordTolerance: Float) -> Candidate? {
        let mean = p.reduce(SIMD2<Float>.zero, +) / Float(p.count)
        var xx: Float = 0, yy: Float = 0, xy: Float = 0
        for point in p { let d = point - mean; xx += d.x * d.x; yy += d.y * d.y; xy += d.x * d.y }
        let angle = 0.5 * atan2(2 * xy, xx - yy)
        let u = SIMD2<Float>(cos(angle), sin(angle)), v = SIMD2<Float>(-u.y, u.x)
        let local = p.map { SIMD2(simd_dot($0 - mean, u), simd_dot($0 - mean, v)) }
        let low = local.reduce(local[0]) { simd_min($0, $1) }, high = local.reduce(local[0]) { simd_max($0, $1) }
        var radius = (high - low) / 2
        guard min(radius.x, radius.y) >= 5, max(radius.x, radius.y) / min(radius.x, radius.y) < 5 else { return nil }
        let centerLocal = (low + high) / 2
        let center = mean + u * centerLocal.x + v * centerLocal.y
        let isCircle = max(radius.x, radius.y) / min(radius.x, radius.y) < 1.12
        if isCircle { radius = SIMD2(repeating: (radius.x + radius.y) / 2) }
        let radial = p.map { point -> SIMD2<Float> in
            let d = point - center
            return SIMD2(simd_dot(d, u) / radius.x, simd_dot(d, v) / radius.y)
        }
        let errors = radial.map { abs(simd_length($0) - 1) * min(radius.x, radius.y) }
        guard (errors.max() ?? 0) < diagonal * 0.1 else { return nil }
        var winding: Float = 0, absoluteTurn: Float = 0
        for (a, b) in zip(radial, radial.dropFirst()) {
            let turn = atan2(a.x * b.y - a.y * b.x, simd_dot(a, b))
            winding += turn; absoluteTurn += abs(turn)
        }
        guard abs(winding) > 5.2, abs(winding) < 7.2, absoluteTurn < 8 else { return nil }
        let initial = atan2(radial[0].y, radial[0].x)
        let direction: Float = winding >= 0 ? 1 : -1
        // Fewest vertices that keep every chord within `chordTolerance` of the curve: with a
        // uniform parameter step dt the chord sags at most max(radius)·dt²/8. A denser ring
        // looks the same but is expensive for pencil and pastel: their grain field is rebuilt
        // for the whole snapped shape, and short overlapping segments multiply that cost
        // (watch HUD 2026-11-08: 241 points → 458 ms of 556 ms in the snap frame).
        let steps = 2 * Float.pi * (max(radius.x, radius.y) / (8 * chordTolerance)).squareRoot()
        let count = min(240, max(24, Int(steps.rounded(.up))))
        var ideal = (0..<count).map { index -> SIMD2<Float> in
            let t = initial + direction * 2 * .pi * Float(index) / Float(count)
            return center + u * (cos(t) * radius.x) + v * (sin(t) * radius.y)
        }
        ideal.append(ideal[0])
        return Candidate(kind: isCircle ? .circle : .ellipse, error: rms(errors) / diagonal,
                         points: ideal, anchor: center)
    }

    private static func polygon(_ ring: [SIMD2<Float>], diagonal: Float) -> Candidate? {
        // Split the loop at its farthest point before RDP, avoiding identical
        // endpoints. Merge the arbitrary start if it lies in a straight side.
        let split = ring.indices.max { simd_distance(ring[$0], ring[0]) < simd_distance(ring[$1], ring[0]) } ?? 0
        guard split > 0, split < ring.count - 1 else { return nil }
        let tolerance = max(1.2, diagonal * 0.045)
        var corners = Array(simplify(Array(ring[0...split]), tolerance: tolerance).dropLast())
            + Array(simplify(Array(ring[split...]), tolerance: tolerance).dropLast())
        var changed = true
        while changed && corners.count > 3 {
            changed = false
            for i in corners.indices {
                let before = corners[(i + corners.count - 1) % corners.count]
                let after = corners[(i + 1) % corners.count]
                // A rounded hand-drawn corner can leave two vertices close together.
                if distance(corners[i], before, after) < tolerance
                    || simd_distance(corners[i], after) < diagonal * 0.05 {
                    corners.remove(at: i); changed = true; break
                }
            }
        }
        guard (3...8).contains(corners.count) else { return nil }
        // RDP alone cuts a wobbly circle into five to seven sides; a polygon
        // must also turn sharply at (nearly) every vertex.
        if corners.count >= 5, sharpCorners(ring) < corners.count - 1 { return nil }
        let minimumSide = diagonal * (corners.count > 4 ? 0.08 : 0.15)
        var crossSign: Float = 0
        for i in corners.indices {
            let a = corners[(i + 1) % corners.count] - corners[i]
            let b = corners[(i + 2) % corners.count] - corners[(i + 1) % corners.count]
            guard simd_length(a) > minimumSide else { return nil }
            let cross = a.x * b.y - a.y * b.x
            if crossSign == 0 { crossSign = cross }
            guard cross * crossSign > 0 else { return nil }
        }
        let center = corners.reduce(SIMD2<Float>.zero, +) / Float(corners.count)
        var kind: Kind = corners.count == 3 ? .triangle : corners.count == 5 ? .pentagon
            : corners.count == 6 ? .hexagon : .regularPolygon
        // Five or more sides snap only to a regular polygon: equal sides and angles,
        // rotated and scaled to the drawn corners in their drawing order.
        if corners.count >= 5 {
            let n = corners.count, step = 2 * Float.pi / Float(n) * (crossSign >= 0 ? 1 : -1)
            var z = SIMD2<Float>.zero
            for (k, corner) in corners.enumerated() {
                let d = corner - center, q = SIMD2(cos(Float(k) * step), sin(Float(k) * step))
                z += SIMD2(d.x * q.x + d.y * q.y, d.y * q.x - d.x * q.y)
            }
            z /= Float(n)
            guard simd_length(z) > diagonal * 0.1 else { return nil }
            corners = (0..<n).map { k in
                let q = SIMD2(cos(Float(k) * step), sin(Float(k) * step))
                return center + SIMD2(z.x * q.x - z.y * q.y, z.x * q.y + z.y * q.x)
            }
        }
        if corners.count == 4 {
            let rectangular = corners.indices.allSatisfy { i in
                let a = simd_normalize(corners[(i + 1) % 4] - corners[i])
                let b = simd_normalize(corners[(i + 2) % 4] - corners[(i + 1) % 4])
                return abs(simd_dot(a, b)) < 0.3
            }
            if rectangular {
            let axis = simd_normalize((corners[1] - corners[0]) + (corners[2] - corners[3]))
            let normal = SIMD2<Float>(-axis.y, axis.x)
            let local = corners.map { SIMD2(simd_dot($0 - center, axis), simd_dot($0 - center, normal)) }
            let low = local.reduce(local[0]) { simd_min($0, $1) }, high = local.reduce(local[0]) { simd_max($0, $1) }
            var radius = (high - low) / 2
            let square = max(radius.x, radius.y) / min(radius.x, radius.y) < 1.12
            if square { radius = SIMD2(repeating: (radius.x + radius.y) / 2) }
            corners = local.map { center + axis * ($0.x >= 0 ? radius.x : -radius.x)
                                        + normal * ($0.y >= 0 ? radius.y : -radius.y) }
            kind = square ? .square : .rectangle
            } else { kind = .quadrilateral }
        }
        let ideal = corners + [corners[0]]
        let error = fitError(ring, polyline: ideal)
        guard error.maximum < diagonal * 0.09,
              pathLength(ring) / max(1, pathLength(ideal)) < 1.25 else { return nil }
        return Candidate(kind: kind, error: error.rms / diagonal, points: ideal, anchor: center)
    }

    /// Single-gesture arrows: shaft -> tip -> wing -> tip -> opposite wing.
    private static func arrow(_ points: [SIMD2<Float>], diagonal: Float) -> Candidate? {
        // Coarser retries let a wobbly shaft or wing still reduce to five vertices.
        for tolerance: Float in [0.025, 0.04, 0.06] {
            let vertices = simplify(points, tolerance: max(1, diagonal * tolerance))
            if vertices.count == 5, let arrow = arrow(points, vertices: vertices, diagonal: diagonal) { return arrow }
        }
        return nil
    }

    private static func arrow(_ points: [SIMD2<Float>], vertices: [SIMD2<Float>], diagonal: Float) -> Candidate? {
        let start = vertices[0], tip = vertices[1]
        let length = simd_distance(start, tip)
        guard length > diagonal * 0.65 else { return nil }
        let axis = (tip - start) / length, normal = SIMD2<Float>(-axis.y, axis.x)
        let wing1 = vertices[2], wing2 = vertices[vertices.count - 1]
        if simd_distance(vertices[3], tip) > length * 0.12 { return nil }
        let a = wing1 - tip, b = wing2 - tip
        let back1 = -simd_dot(a, axis), back2 = -simd_dot(b, axis)
        let side1 = simd_dot(a, normal), side2 = simd_dot(b, normal)
        guard back1 > length * 0.1, back2 > length * 0.1,
              back1 < length * 0.5, back2 < length * 0.5,
              side1 * side2 < 0, min(abs(side1), abs(side2)) > length * 0.06,
              max(abs(side1), abs(side2)) < length * 0.4,
              abs(back1 - back2) < length * 0.15 else { return nil }
        let back = (back1 + back2) / 2, side = (abs(side1) + abs(side2)) / 2
        let sign: Float = side1 > 0 ? 1 : -1
        let firstWing = tip - axis * back + normal * side * sign
        let secondWing = tip - axis * back - normal * side * sign
        let ideal = [start, tip, firstWing, tip, secondWing]
        let error = fitError(points, polyline: ideal)
        guard error.maximum < diagonal * 0.09 else { return nil }
        return Candidate(kind: .arrow, error: error.rms / diagonal, points: ideal, anchor: start)
    }


    /// Scalloped outlines: four to ten outward bumps meeting at inward cusps.
    /// Hand-drawn bumps are deep and uneven, which a wavy template cannot follow.
    private static func cloud(_ ring: [SIMD2<Float>], diagonal: Float, chordTolerance: Float) -> Candidate? {
        let p = Array(ring.dropLast()), n = p.count
        guard n >= 48 else { return nil }
        var area: Float = 0
        for i in 0..<n { let a = p[i], b = p[(i + 1) % n]; area += a.x * b.y - a.y * b.x }
        let orientation: Float = area >= 0 ? 1 : -1
        // Positive turns follow the outline's winding; cusps turn sharply against it.
        let turns = (0..<n).map { i -> Float in
            let a = p[i] - p[(i + n - 2) % n], b = p[(i + 2) % n] - p[i]
            return orientation * atan2(a.x * b.y - a.y * b.x, simd_dot(a, b))
        }
        let cusps = (0..<n).filter { i in
            turns[i] < -0.5 && (1...3).allSatisfy { turns[(i + n - $0) % n] > turns[i] && turns[(i + $0) % n] >= turns[i] }
        }
        guard (4...10).contains(cusps.count) else { return nil }
        var ideal: [SIMD2<Float>] = [], bumps: [CircularArc] = []
        for (k, first) in cusps.enumerated() {
            let count = (cusps[(k + 1) % cusps.count] - first + n) % n
            let lobe = (0...count).map { p[(first + $0) % n] }
            guard lobe.count >= 6 else { return nil }
            let a = lobe[0], c = lobe[lobe.count - 1], chord = c - a
            let inner = lobe.indices.dropFirst(2).dropLast(2)
            // A lobe bulges outward and stays round, unlike a star's pointed tip.
            guard let peak = inner.max(by: { distance(lobe[$0], a, c) < distance(lobe[$1], a, c) }),
                  distance(lobe[peak], a, c) > simd_length(chord) * 0.2,
                  orientation * (chord.x * (lobe[peak].y - a.y) - chord.y * (lobe[peak].x - a.x)) < 0,
                  inner.allSatisfy({ turns[(first + $0) % n] < 1.6 }),
                  let bump = CircularArc(from: a, through: lobe[peak], to: c) else { return nil }
            ideal += bump.points(count: 16).dropLast()
            bumps.append(bump)
        }
        ideal.append(ideal[0])
        let error = fitError(ring, polyline: ideal)
        guard error.rms < diagonal * 0.04, error.maximum < diagonal * 0.1 else { return nil }
        let center = p.reduce(SIMD2<Float>.zero, +) / Float(n)
        // Bumps rounder than a semicircle run into their neighbours before reaching a deep
        // cusp. Cut both where they first cross, or the overlap shows as a tail inside the cloud.
        var from = [Float](repeating: 0, count: bumps.count), to = [Float](repeating: 1, count: bumps.count)
        for k in bumps.indices {
            let next = (k + 1) % bumps.count, a = bumps[k], b = bumps[next]
            let axis = b.center - a.center, d = p[cusps[next]] - a.center
            guard simd_length_squared(axis) > 0.000001 else { continue }
            // Two circles meet at the cusp and at its mirror image across their centers.
            let crossing = a.center + axis * (2 * simd_dot(d, axis) / simd_length_squared(axis)) - d
            // Each end may lose less than half a bump, so something always remains.
            guard let end = a.fraction(at: crossing), end > 0.5,
                  let start = b.fraction(at: crossing), start < 0.5 else { continue }
            to[k] = end
            from[next] = start
        }
        var outline: [SIMD2<Float>] = []
        for k in bumps.indices { outline += bumps[k].points(from: from[k], to: to[k], count: 64).dropLast() }
        outline.append(outline[0])
        return Candidate(kind: .cloud, error: error.rms / diagonal,
                         points: simplify(outline, tolerance: chordTolerance), anchor: center)
    }

    private nonisolated struct CircularArc {
        let center: SIMD2<Float>
        let radius: Float, start: Float, sweep: Float

        /// The arc from `a` through `b` to `c`; nil when they are nearly collinear.
        init?(from a: SIMD2<Float>, through b: SIMD2<Float>, to c: SIMD2<Float>) {
            let u = b - a, v = c - a
            let determinant = 2 * (u.x * v.y - u.y * v.x)
            guard abs(determinant) > 0.001 * simd_length_squared(v) else { return nil }
            let uu = simd_length_squared(u), vv = simd_length_squared(v)
            let center = a + SIMD2((v.y * uu - u.y * vv) / determinant,
                                  (u.x * vv - v.x * uu) / determinant)
            func angle(_ p: SIMD2<Float>) -> Float { atan2(p.y - center.y, p.x - center.x) }
            let start = angle(a)
            let toB = Self.counterClockwise(start, angle(b)), toC = Self.counterClockwise(start, angle(c))
            self.center = center
            self.radius = simd_distance(a, center)
            self.start = start
            // Go the way that passes through `b`.
            self.sweep = toB < toC ? toC : toC - 2 * .pi
        }

        /// Points between two fractions of the arc, both included.
        func points(from: Float = 0, to: Float = 1, count: Int) -> [SIMD2<Float>] {
            (0...count).map { i -> SIMD2<Float> in
                let t = start + sweep * (from + (to - from) * Float(i) / Float(count))
                return center + SIMD2(cos(t), sin(t)) * radius
            }
        }

        /// How far along the arc a point of its circle lies (0...1); nil when the arc misses it.
        func fraction(at p: SIMD2<Float>) -> Float? {
            let angle = atan2(p.y - center.y, p.x - center.x)
            let turn = sweep >= 0 ? Self.counterClockwise(start, angle) : Self.counterClockwise(angle, start)
            return turn <= abs(sweep) ? turn / abs(sweep) : nil
        }

        private static func counterClockwise(_ from: Float, _ to: Float) -> Float {
            let d = (to - from).truncatingRemainder(dividingBy: 2 * .pi)
            return d < 0 ? d + 2 * .pi : d
        }
    }

    /// Fit an open circular arc, preserving direction and rejecting reversals.
    private static func arc(_ p: [SIMD2<Float>], diagonal: Float) -> Candidate? {
        let a = p[0], b = p[p.count / 2], c = p[p.count - 1]
        let u = b - a, v = c - a
        let determinant = 2 * (u.x * v.y - u.y * v.x)
        guard abs(determinant) > diagonal * diagonal * 0.04 else { return nil }
        let uu = simd_length_squared(u), vv = simd_length_squared(v)
        let center = a + SIMD2((v.y * uu - u.y * vv) / determinant,
                              (u.x * vv - v.x * uu) / determinant)
        let radius = simd_distance(a, center)
        let errors = p.map { abs(simd_distance($0, center) - radius) }
        var sweep: Float = 0, total: Float = 0
        for (a, b) in zip(p, p.dropFirst()) {
            let x = a - center, y = b - center
            let turn = atan2(x.x * y.y - x.y * y.x, simd_dot(x, y))
            sweep += turn; total += abs(turn)
        }
        guard abs(sweep) > 0.45, abs(sweep) < 5.5, total < abs(sweep) + 0.2,
              (errors.max() ?? 0) < diagonal * 0.065,
              rms(errors) < diagonal * 0.025 else { return nil }
        let initial = atan2(a.y - center.y, a.x - center.x)
        let ideal = (0...80).map { i -> SIMD2<Float> in
            let t = initial + sweep * Float(i) / 80
            return center + SIMD2(cos(t), sin(t)) * radius
        }
        return Candidate(kind: .arc, error: rms(errors) / diagonal, points: ideal, anchor: a)
    }

    private static func curvedArrow(_ p: [SIMD2<Float>], diagonal: Float) -> Candidate? {
        for tolerance: Float in [0.025, 0.04] {
            let vertices = simplify(p, tolerance: max(1, diagonal * tolerance))
            if vertices.count >= 6, let arrow = curvedArrow(p, vertices: vertices, diagonal: diagonal) { return arrow }
        }
        return nil
    }

    private static func curvedArrow(_ p: [SIMD2<Float>], vertices: [SIMD2<Float>], diagonal: Float) -> Candidate? {
        let tip = vertices[vertices.count - 4]
        guard let index = p.indices.first(where: { simd_distance(p[$0], tip) < 0.01 }), index >= 3,
              let shaft = arc(resample(Array(p[...index]), count: 80), diagonal: diagonal) else { return nil }
        let tangent = simd_normalize(shaft.points.last! - shaft.points[shaft.points.count - 3])
        let length = pathLength(shaft.points)
        let fakeStart = tip - tangent * length
        let head = [fakeStart] + Array(vertices.suffix(4))
        guard let fitted = arrow(head, diagonal: length) else { return nil }
        let ideal = shaft.points + fitted.points.dropFirst(2)
        let error = fitError(p, polyline: Array(ideal))
        guard error.maximum < diagonal * 0.075 else { return nil }
        return Candidate(kind: .curvedArrow, error: error.rms / diagonal,
                         points: Array(ideal), anchor: p[0])
    }

    /// How a template may be deformed to follow the drawing.
    private enum TemplateFit {
        /// Wider, narrower or slanted, but not flattened.
        case affine
        /// Stretched along and across its mirror axis, never slanted.
        case mirrored
        /// Rotated and uniformly scaled only, keeping every symmetry.
        case similar
    }

    private static func templateFit(_ kind: Kind) -> TemplateFit {
        switch kind {
        case .pentagon, .hexagon, .regularPolygon, .star: .similar
        case .heart, .blockArrow: .mirrored
        default: .affine
        }
    }

    /// Least-squares transform of the centered `base` onto the input, given the
    /// cross moments `cx = Σ c·b.x`, `cy = Σ c·b.y` and the template moments.
    /// A rotation R with columns u, v = ⊥u and scales s satisfies RᵀR = I, so the
    /// template's bxy term cancels and the optimum has a closed form.
    private static func fitTransform(_ fit: TemplateFit, cx: SIMD2<Float>, cy: SIMD2<Float>,
                                     bxx: Float, bxy: Float, byy: Float,
                                     affineInverse: simd_float2x2) -> simd_float2x2? {
        // v·cy = u·w for v = (-u.y, u.x).
        let w = SIMD2(cy.y, -cy.x)
        switch fit {
        case .affine:
            return simd_float2x2(cx, cy) * affineInverse
        case .similar:
            let energy = bxx + byy, sum = cx + w
            guard energy > 0, simd_length(sum) > 0 else { return nil }
            let u = simd_normalize(sum), scale = simd_length(sum) / energy
            return simd_float2x2(u * scale, SIMD2(-u.y, u.x) * scale)
        case .mirrored:
            guard bxx > 0, byy > 0 else { return nil }
            // Maximize (u·cx)²/bxx + (u·w)²/byy: the leading eigenvector of M.
            let a = cx.x * cx.x / bxx + w.x * w.x / byy
            let b = cx.x * cx.y / bxx + w.x * w.y / byy
            let c = cx.y * cx.y / bxx + w.y * w.y / byy
            let angle = 0.5 * atan2(2 * b, a - c)
            let u = SIMD2(cos(angle), sin(angle)), v = SIMD2(-u.y, u.x)
            return simd_float2x2(u * (simd_dot(u, cx) / bxx), v * (simd_dot(v, cy) / byy))
        }
    }

    /// Closed outlines are matched in stroke order, in both directions and at
    /// every seam. Each template deforms only as its `TemplateFit` allows, so
    /// symmetric shapes stay symmetric.
    private static func templateCandidates(_ ring: [SIMD2<Float>], diagonal: Float,
                                           chordTolerance: Float) -> [Candidate] {
        let count = 64
        let input = Array(resample(ring, count: count + 1).dropLast())
        let center = input.reduce(.zero, +) / Float(count)
        let centered = input.map { $0 - center }
        let inputEnergy = centered.reduce(Float(0)) { $0 + simd_length_squared($1) }
        var results: [Candidate] = []
        let split = ring.indices.max { simd_distance(ring[$0], ring[0]) < simd_distance(ring[$1], ring[0]) } ?? 0
        var vertices = Array(simplify(Array(ring[...split]), tolerance: diagonal * 0.009).dropLast())
            + Array(simplify(Array(ring[split...]), tolerance: diagonal * 0.009).dropLast())
        var removed = true
        while removed && vertices.count > 3 {
            removed = false
            for i in vertices.indices {
                let previous = vertices[(i + vertices.count - 1) % vertices.count]
                let next = vertices[(i + 1) % vertices.count]
                if distance(vertices[i], previous, next) < diagonal * 0.009 {
                    vertices.remove(at: i)
                    removed = true
                    break
                }
            }
        }
        for (kind, outline, shown) in outlines {
            if [.pentagon, .hexagon, .regularPolygon].contains(kind), vertices.count != outline.count - 1 { continue }
            let template = Array(resample(outline, count: count + 1).dropLast())
            let mean = template.reduce(SIMD2<Float>.zero, +) / Float(count)
            let base = template.map { $0 - mean }
            // Affine least squares: the template's own moments do not depend on
            // the seam, so only the cross moments change per ordering.
            var bxx: Float = 0, bxy: Float = 0, byy: Float = 0
            for b in base { bxx += b.x * b.x; bxy += b.x * b.y; byy += b.y * b.y }
            let determinant = bxx * byy - bxy * bxy
            guard determinant > 0 else { continue }
            let inverse = simd_float2x2(SIMD2(byy, -bxy) / determinant, SIMD2(-bxy, bxx) / determinant)
            let fitKind = templateFit(kind)
            var bestResidual = Float.infinity
            var bestFit: (ordered: [SIMD2<Float>], transform: simd_float2x2, direction: Int)?
            for direction in [-1, 1] {
                for offset in 0..<count {
                    let ordered = (0..<count).map { base[(offset + direction * $0 + count) % count] }
                    var cx = SIMD2<Float>.zero, cy = SIMD2<Float>.zero
                    for (b, c) in zip(ordered, centered) { cx += c * b.x; cy += c * b.y }
                    guard let transform = fitTransform(fitKind, cx: cx, cy: cy, bxx: bxx, bxy: bxy, byy: byy,
                                                       affineInverse: inverse) else { continue }
                    // Σ|c − T·b|² for any T: the bxy term vanishes only for the constrained fits.
                    let p = transform.columns.0, q = transform.columns.1
                    let residual = inputEnergy - 2 * (simd_dot(p, cx) + simd_dot(q, cy))
                        + simd_dot(p, p) * bxx + 2 * simd_dot(p, q) * bxy + simd_dot(q, q) * byy
                    guard residual < bestResidual, isMildStretch(transform) else { continue }
                    bestResidual = residual
                    bestFit = (ordered, transform, direction)
                }
            }
            guard let fit = bestFit else { continue }
            let ideal = fit.ordered.map { center + fit.transform * $0 }
            // Ordered distance rejects a scribble crossing the outline; distance
            // between the outlines then scores uneven pacing along it fairly.
            let pointwise = zip(input, ideal).map { simd_distance($0, $1) }
            guard rms(pointwise) < diagonal * 0.08 else { continue }
            let forward = fitError(input, polyline: ideal + [ideal[0]])
            let backward = fitError(ideal, polyline: input + [input[0]])
            let error = max(forward.rms, backward.rms) / diagonal
            guard error < 0.04, max(forward.maximum, backward.maximum) < diagonal * 0.1 else { continue }
            // `ideal` is evenly spaced, so it steps over corners and cuts them off: it only
            // scores the match. The stroke gets the outline's own vertices.
            var exact = shown.dropLast().map { point -> SIMD2<Float> in center + fit.transform * (point - mean) }
            if fit.direction < 0 { exact.reverse() }
            // Start near the drawn start but inside a side: pencils have flat ends, which
            // would leave a notch in a corner.
            let n = exact.count
            let middles = (0..<n).map { i -> SIMD2<Float> in (exact[i] + exact[(i + 1) % n]) / 2 }
            let seam = middles.indices.min {
                simd_distance(middles[$0], ideal[0]) < simd_distance(middles[$1], ideal[0])
            } ?? 0
            var closed = [middles[seam]]
            for i in 1...n { closed.append(exact[(seam + i) % n]) }
            closed.append(middles[seam])
            results.append(Candidate(kind: kind, error: error,
                                     points: simplify(closed, tolerance: chordTolerance), anchor: center))
        }
        return results
    }

    /// Closed outlines: `match` is compared with the drawing, `shown` replaces it.
    private static let outlines: [(kind: Kind, match: [SIMD2<Float>], shown: [SIMD2<Float>])] = {
        var result: [(kind: Kind, match: [SIMD2<Float>], shown: [SIMD2<Float>])] = []
        func closed(_ kind: Kind, _ p: [SIMD2<Float>], shown: [SIMD2<Float>]? = nil) {
            let shown = shown ?? p
            result.append((kind, p + [p[0]], shown + [shown[0]]))
        }
        // Beyond twelve sides small watch strokes are indistinguishable from circles.
        for n in 5...12 {
            let p = (0..<n).map { i -> SIMD2<Float> in
                let t = Float(i) * 2 * .pi / Float(n)
                return SIMD2(cos(t), sin(t))
            }
            closed(n == 5 ? .pentagon : n == 6 ? .hexagon : .regularPolygon, p)
        }
        for inner: Float in [0.4, 0.5, 0.6] {
            closed(.star, (0..<10).map { i in
                let t = Float(i) * .pi / 5 - .pi / 2
                return SIMD2(cos(t), sin(t)) * (i.isMultiple(of: 2) ? 1 : inner)
            })
        }
        closed(.heart, (0..<256).map { i in
            let t = Float(i) * 2 * .pi / 256
            let x = 16 * pow(sin(t), 3)
            let y = -(13 * cos(t) - 5 * cos(2*t) - 2 * cos(3*t) - cos(4*t))
            return SIMD2(x / 16, y / 16)
        })
        for lobes in [5, 6, 7, 8] {
            closed(.cloud, (0..<160).map { i in
                let t = Float(i) * 2 * .pi / 160
                let r: Float = 1 + 0.14 * cos(Float(lobes) * t)
                return SIMD2(cos(t) * r * 1.4, sin(t) * r)
            })
        }
        closed(.blockArrow, [SIMD2(-1,-0.3), SIMD2(0.2,-0.3), SIMD2(0.2,-0.7),
                             SIMD2(1,0), SIMD2(0.2,0.7), SIMD2(0.2,0.3), SIMD2(-1,0.3)])
        closed(.speechBubble, [SIMD2(-1,-0.7), SIMD2(1,-0.7), SIMD2(1,0.5),
                               SIMD2(0.2,0.5), SIMD2(-0.5,1), SIMD2(-0.4,0.5), SIMD2(-1,0.5)])
        // An oval with a tail between the two angles.
        func bubble(from: Float, to: Float) -> [SIMD2<Float>] {
            let sweep = 2 * Float.pi - (to - from)
            var outline = (0...200).map { i -> SIMD2<Float> in
                let t = to + sweep * Float(i) / 200
                return SIMD2(cos(t) * 1.4, sin(t))
            }
            outline.append(SIMD2(0.1, 1.65))
            return outline
        }
        // Hand-drawn tails are often slivers; a wider one stays open under a thick line.
        closed(.speechBubble, bubble(from: 0.7, to: 1.1), shown: bubble(from: 0.65, to: 1.45))
        return result
    }()

    /// Rejects transforms that flatten a template or stretch one axis beyond 1.8×.
    private static func isMildStretch(_ t: simd_float2x2) -> Bool {
        let p = t.columns.0, q = t.columns.1
        let trace = simd_dot(p, p) + simd_dot(q, q), area = p.x * q.y - p.y * q.x
        let root = sqrt(max(0, trace * trace / 4 - area * area))
        let low = trace / 2 - root, high = trace / 2 + root
        return low > 0 && high < low * 3.24
    }

    private static func fitError(_ p: [SIMD2<Float>], polyline: [SIMD2<Float>]) -> (rms: Float, maximum: Float) {
        let errors = p.map { point in
            zip(polyline, polyline.dropFirst()).map { distance(point, $0.0, $0.1) }.min() ?? .infinity
        }
        return (rms(errors), errors.max() ?? .infinity)
    }
    private static func rms(_ values: [Float]) -> Float { sqrt(values.reduce(0) { $0 + $1 * $1 } / Float(max(1, values.count))) }
    private static func pathLength(_ p: [SIMD2<Float>]) -> Float { zip(p, p.dropFirst()).reduce(0) { $0 + simd_distance($1.0, $1.1) } }
    private static func distance(_ p: SIMD2<Float>, _ a: SIMD2<Float>, _ b: SIMD2<Float>) -> Float {
        let d = b - a, length = simd_length_squared(d)
        guard length > 0.000001 else { return simd_distance(p, a) }
        return simd_distance(p, a + d * min(1, max(0, simd_dot(p - a, d) / length)))
    }
    private static func simplify(_ p: [SIMD2<Float>], tolerance: Float) -> [SIMD2<Float>] {
        guard p.count > 2 else { return p }
        var best: Float = 0, index = 0
        for i in 1..<(p.count - 1) {
            let error = distance(p[i], p[0], p[p.count - 1])
            if error > best { best = error; index = i }
        }
        guard best > tolerance else { return [p[0], p[p.count - 1]] }
        return Array(simplify(Array(p[0...index]), tolerance: tolerance).dropLast())
            + simplify(Array(p[index...]), tolerance: tolerance)
    }
    private static func resample(_ points: [SIMD2<Float>], count: Int) -> [SIMD2<Float>] {
        let step = pathLength(points) / Float(count - 1)
        guard step > 0 else { return points }
        var result = [points[0]], remaining = step
        for (a, b) in zip(points, points.dropFirst()) {
            let delta = b - a, length = simd_length(delta)
            guard length > 0 else { continue }
            var consumed: Float = 0
            while remaining <= length - consumed, result.count < count - 1 {
                consumed += remaining
                result.append(a + delta * (consumed / length))
                remaining = step
            }
            remaining -= length - consumed
        }
        result.append(points[points.count - 1])
        return result
    }
}
