import CoreGraphics
import Foundation
import WatchKit

/// A drag of one of the perspective guides' handles on the canvas. Locations are in the
/// canvas view's points; the guides change as the finger moves.
enum PerspectiveGuideDrag {
    case rotate(startAngle: CGFloat, startRotation: Double, snappedQuarter: Int?)
    case move(startCenter: CGPoint, isCentered: Bool)
    /// One of two vanishing points; the other stays fixed and the horizon passes through both.
    case vanishingPoint(index: Int, fixed: CGPoint, startPoint: CGPoint, snappedQuarter: Int?)

    // Screen points, so guides feel the same at every zoom level.
    private static let centerSnapRadius: CGFloat = 8
    private static let rotationSnap = (capture: 5 * Double.pi / 180, release: 8 * Double.pi / 180)

    /// The handle under `location`, or nil when the touch misses every handle.
    static func start(at location: CGPoint, guides: PerspectiveGuides, viewport: CanvasViewport) -> PerspectiveGuideDrag? {
        let layout = guides.layout(paperSize: viewport.paper)
        let transform = viewport.canvasToScreen
        let handles = layout.handles(transform)
        let radius = PerspectiveGuideLayout.handleHitRadius
        if hypot(location.x - handles.rotate.x, location.y - handles.rotate.y) <= radius {
            let center = layout.center.applying(transform)
            // An already aligned guide does not click again until it leaves the magnet.
            let quarter = Int((guides.rotation / (.pi / 2)).rounded())
            let isAligned = abs(guides.rotation - Double(quarter) * .pi / 2) < 0.0001
            return .rotate(startAngle: atan2(location.y - center.y, location.x - center.x),
                           startRotation: guides.rotation, snappedQuarter: isAligned ? (quarter % 4 + 4) % 4 : nil)
        }
        if hypot(location.x - handles.move.x, location.y - handles.move.y) <= radius {
            return .move(startCenter: guides.center, isCentered: guides.center == CGPoint(x: 0.5, y: 0.5))
        }
        let points = layout.vanishingPoints
        if layout.preset == .two, points.count == 2 {
            let distances = points.map { point -> CGFloat in
                let screen = point.applying(transform)
                return hypot(location.x - screen.x, location.y - screen.y)
            }
            let index = distances[0] <= distances[1] ? 0 : 1
            if distances[index] <= radius {
                let quarter = Int((guides.rotation / (.pi / 2)).rounded())
                let isAligned = abs(guides.rotation - Double(quarter) * .pi / 2) < 0.0001
                return .vanishingPoint(index: index, fixed: points[1 - index], startPoint: points[index],
                                       snappedQuarter: isAligned ? (quarter % 4 + 4) % 4 : nil)
            }
        }
        return nil
    }

    /// Applies the finger's move from `start` to `location` to `guides` and returns the
    /// drag to continue with (its magnet state may change).
    func updated(from start: CGPoint, to location: CGPoint, guides: PerspectiveGuides,
                 viewport: CanvasViewport) -> PerspectiveGuideDrag {
        let paper = viewport.paper
        switch self {
        case let .rotate(startAngle, startRotation, snappedQuarter):
            let center = guides.layout(paperSize: paper).center.applying(viewport.canvasToScreen)
            let angle = atan2(location.y - center.y, location.x - center.x)
            let proposed = PerspectiveGuides.normalizedRotation(startRotation + Double(angle - startAngle))
            // Magnetize horizontal and vertical orientations; a wider release radius prevents repeated clicks.
            let quarter = Int((proposed / (.pi / 2)).rounded())
            // Compare quadrants so crossing ±180° does not count as a new orientation.
            let quadrant = (quarter % 4 + 4) % 4
            let deviation = abs(proposed - Double(quarter) * .pi / 2)
            let snapped = deviation <= (snappedQuarter == quadrant ? Self.rotationSnap.release : Self.rotationSnap.capture)
            guides.rotation = snapped ? PerspectiveGuides.normalizedRotation(Double(quarter) * .pi / 2) : proposed
            if snapped && snappedQuarter != quadrant { WKInterfaceDevice.current().play(.click) }
            return .rotate(startAngle: startAngle, startRotation: startRotation,
                           snappedQuarter: snapped ? quadrant : nil)
        case let .move(startCenter, wasCentered):
            let scale = viewport.zoom * viewport.fit
            var point = CGPoint(x: startCenter.x * paper.width + (location.x - start.x) / scale,
                                y: startCenter.y * paper.height + (location.y - start.y) / scale)
            // A vanishing point may lie off the paper. One paper size of margin keeps the
            // handles reachable: at the 25% minimum zoom the viewport spans that far.
            point.x = min(2 * paper.width, max(-paper.width, point.x))
            point.y = min(2 * paper.height, max(-paper.height, point.y))
            let radius = (wasCentered ? 1.5 : 1) * Self.centerSnapRadius / scale
            let isCentered = hypot(point.x - paper.width / 2, point.y - paper.height / 2) <= radius
            if isCentered { point = CGPoint(x: paper.width / 2, y: paper.height / 2) }
            guides.center = CGPoint(x: point.x / max(paper.width, 1), y: point.y / max(paper.height, 1))
            if isCentered && !wasCentered { WKInterfaceDevice.current().play(.click) }
            return .move(startCenter: startCenter, isCentered: isCentered)
        case let .vanishingPoint(index, fixed, startPoint, snappedQuarter):
            let scale = viewport.zoom * viewport.fit
            var point = CGPoint(x: startPoint.x + (location.x - start.x) / scale,
                                y: startPoint.y + (location.y - start.y) / scale)
            // The same reachable margin as the guide center.
            point.x = min(2 * paper.width, max(-paper.width, point.x))
            point.y = min(2 * paper.height, max(-paper.height, point.y))
            // The horizon runs from the first point to the second.
            let delta = index == 1 ? CGPoint(x: point.x - fixed.x, y: point.y - fixed.y)
                                   : CGPoint(x: fixed.x - point.x, y: fixed.y - point.y)
            guard hypot(delta.x, delta.y) * scale >= 1 else { return self }
            let proposed = Double(atan2(delta.y, delta.x))
            // Keep a level horizon easy to hit, like the rotation handle.
            let quarter = Int((proposed / (.pi / 2)).rounded())
            let quadrant = (quarter % 4 + 4) % 4
            let deviation = abs(proposed - Double(quarter) * .pi / 2)
            let snapped = deviation <= (snappedQuarter == quadrant ? Self.rotationSnap.release : Self.rotationSnap.capture)
            let rotation = snapped ? PerspectiveGuides.normalizedRotation(Double(quarter) * .pi / 2) : proposed
            let axis = CGPoint(x: cos(rotation), y: sin(rotation))
            // Half the distance between the points maps to the view angle; the angle range limits it.
            let along = abs(delta.x * axis.x + delta.y * axis.y)
            let half = max(paper.width, paper.height) / 2
            let range = PerspectiveGuides.viewAngleRange
            let angle = min(range.upperBound, max(range.lowerBound,
                Double(2 * atan(half / max(along / 2, 0.001))) * 180 / .pi))
            let distance = half / CGFloat(tan(angle * .pi / 360))
            let sign: CGFloat = index == 1 ? 1 : -1
            let center = CGPoint(x: fixed.x + sign * axis.x * distance, y: fixed.y + sign * axis.y * distance)
            guides.rotation = rotation
            guides.viewAngle = angle
            guides.center = CGPoint(x: center.x / max(paper.width, 1), y: center.y / max(paper.height, 1))
            if snapped && snappedQuarter != quadrant { WKInterfaceDevice.current().play(.click) }
            return .vanishingPoint(index: index, fixed: fixed, startPoint: startPoint,
                                   snappedQuarter: snapped ? quadrant : nil)
        }
    }
}
