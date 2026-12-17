import CoreGraphics

/// The canvas's zoom depth and pixel display for pictures shown scaled to fit: the
/// gallery's 1:1 photo and the full-screen reference (the reference image, or the canvas
/// in its place).
enum PictureZoom {
    /// The deepest zoom for a picture fitted at `fit` screen points per canvas point:
    /// the canvas's own limit (`WatchCanvasView.maximumZoomIndex`), where one point fills
    /// `maximumPointZoom` screen points, between its minimum and maximum limits.
    static func maximum(pointsPerCanvasPoint fit: CGFloat) -> Double {
        guard fit.isFinite, fit > 0 else { return WatchCanvasView.minimumMaximumZoom }
        return min(WatchCanvasView.maximumZoomLimit,
                   max(WatchCanvasView.minimumMaximumZoom, WatchCanvasView.maximumPointZoom / Double(fit)))
    }

    /// The same depth for a picture fitted at `fit` screen points per source pixel: a
    /// pixel counts as a saved canvas pixel at 2×, so it reaches 64 points.
    static func maximum(pointsPerPixel fit: CGFloat) -> Double {
        maximum(pointsPerCanvasPoint: fit * 2)
    }

    /// Screen points per pixel of a picture of `pixels` scaled to fit `viewport`.
    static func fit(pixels: CGSize, viewport: CGSize) -> CGFloat {
        guard pixels.width > 0, pixels.height > 0, viewport.width > 0, viewport.height > 0 else { return 0 }
        return min(viewport.width / pixels.width, viewport.height / pixels.height)
    }

    /// Sharp squares once one source pixel covers the canvas's Auto pixel side in screen
    /// pixels, as the canvas shows its saved pixel grid; smooth below that, where
    /// nearest-neighbour would only make edges jagged.
    static func showsPixels(pointsPerPixel fit: CGFloat, zoom: Double, displayScale: CGFloat) -> Bool {
        fit * CGFloat(zoom) * max(1, displayScale) >= CanvasPixelView.autoPixelSide - 0.001
    }
}
