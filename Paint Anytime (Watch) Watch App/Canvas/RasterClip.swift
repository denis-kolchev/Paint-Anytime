import SwiftUI

/// `bounds` without `holes`, in layout points: canvas points × `scale`. Clips a raster
/// to where no raster above it shows a frame (transparent paper; see `WatchCanvasView`).
/// Without holes it is `bounds` itself, so the view keeps one structure whether it cuts
/// anything or not (a conditional modifier would recreate the raster and its caches).
struct RasterClip: Shape {
    private let clip: Path

    init(bounds: CGRect, holes: [CGRect], scale: CGFloat) {
        let rect = CGRect(x: bounds.minX * scale, y: bounds.minY * scale,
                          width: bounds.width * scale, height: bounds.height * scale)
        // Tiles are laid out a hair under their pixels (`RegionTiling.tile`): a few hundredths
        // of a point of overlap keep the raster below from showing along their seams.
        let pad: CGFloat = 0.02
        let cut = holes.map {
            CGRect(x: $0.minX * scale, y: $0.minY * scale, width: $0.width * scale, height: $0.height * scale)
                .insetBy(dx: -pad, dy: -pad)
        }.filter { $0.intersects(rect) }
        guard let first = cut.first else {
            clip = Path(rect)
            return
        }
        let union = cut.dropFirst().reduce(CGPath(rect: first, transform: nil)) {
            $0.union(CGPath(rect: $1, transform: nil))
        }
        clip = Path(CGPath(rect: rect, transform: nil).subtracting(union))
    }

    func path(in rect: CGRect) -> Path { clip }
}
