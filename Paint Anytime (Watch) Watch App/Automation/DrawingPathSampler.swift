import Foundation
import simd

/// Bounded adaptive subdivision in document coordinates, independent of playback FPS.
nonisolated enum DrawingPathSampler {
    struct Point: Sendable {
        var position: SIMD2<Float>
        var pressure: Float
        var distance: Float = 0
    }

    static func sample(_ command: DrawingScript.Command, width: Float, height: Float) throws -> [Point] {
        let scale = SIMD2(width, height)
        var output: [Point] = []
        func append(_ position: SIMD2<Float>, _ pressure: Float) throws {
            guard output.count < 8192 else {
                throw DrawingScript.Invalid.message("Path exceeds the local geometry budget.")
            }
            let distance = output.last.map { $0.distance + simd_distance($0.position, position) } ?? 0
            output.append(Point(position: position, pressure: pressure, distance: distance))
        }
        if command.op == "draw_stroke" {
            for point in command.points ?? [] {
                try append(SIMD2(point[0], point[1]) * scale, point.count == 3 ? point[2] : 1)
            }
        } else if let start = command.start {
            var p0 = SIMD2(start[0], start[1]) * scale
            var pressure = start[2]
            try append(p0, pressure)
            func subdivide(_ a: SIMD2<Float>, _ b: SIMD2<Float>, _ c: SIMD2<Float>, _ d: SIMD2<Float>,
                           _ p: Float, _ q: Float, _ depth: Int) throws {
                // Distance from control points to the finite chord also detects collinear loops.
                let chord = d - a
                let length2 = simd_length_squared(chord)
                func deviation(_ point: SIMD2<Float>) -> Float {
                    let t = length2 > 0 ? min(1, max(0, simd_dot(point - a, chord) / length2)) : 0
                    return simd_distance(point, a + chord * t)
                }
                if depth >= 12 || max(deviation(b), deviation(c)) <= 0.35 {
                    try append(d, q)
                    return
                }
                let ab = (a + b) / 2, bc = (b + c) / 2, cd = (c + d) / 2
                let abc = (ab + bc) / 2, bcd = (bc + cd) / 2
                let mid = (abc + bcd) / 2, pressure = (p + q) / 2
                try subdivide(a, ab, abc, mid, p, pressure, depth + 1)
                try subdivide(mid, bcd, cd, d, pressure, q, depth + 1)
            }
            for curve in command.curves ?? [] {
                let end = SIMD2(curve[4], curve[5]) * scale
                try subdivide(p0, SIMD2(curve[0], curve[1]) * scale,
                              SIMD2(curve[2], curve[3]) * scale, end, pressure, curve[6], 0)
                p0 = end
                pressure = curve[6]
            }
        }
        return output
    }
}
