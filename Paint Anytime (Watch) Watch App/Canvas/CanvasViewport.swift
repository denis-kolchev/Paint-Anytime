import CoreGraphics
import Foundation

/// How the paper sits in the canvas view: fitted to the view, scaled by the Crown zoom
/// around the view's centre and panned by `offset` (screen points).
struct CanvasViewport {
    let viewSize: CGSize
    let paper: CGSize
    let zoom: Double
    let offset: CGSize
    /// Screen points per canvas point at 100% zoom.
    let fit: CGFloat

    init(viewSize: CGSize, paper: CGSize, zoom: Double, offset: CGSize) {
        self.viewSize = viewSize
        self.paper = paper
        self.zoom = zoom
        self.offset = offset
        fit = Self.fitScale(viewSize: viewSize, paper: paper)
    }

    static func fitScale(viewSize: CGSize, paper: CGSize) -> CGFloat {
        // A zero-sized layout pass with no stored canvas size would divide 0 by 0;
        // NaN here reaches `.frame` and SwiftUI rejects it.
        guard paper.width > 0, paper.height > 0 else { return 1 }
        let fit = min(viewSize.width / paper.width, viewSize.height / paper.height)
        return fit.isFinite ? fit : 1
    }

    /// The canvas point under a point of the view.
    func canvasPoint(_ point: CGPoint) -> CGPoint {
        let scale = zoom * fit
        return CGPoint(x: (point.x - offset.width - viewSize.width / 2) / scale + paper.width / 2,
                       y: (point.y - offset.height - viewSize.height / 2) / scale + paper.height / 2)
    }

    var canvasToScreen: CGAffineTransform {
        let scale = zoom * fit
        return CGAffineTransform(a: scale, b: 0, c: 0, d: scale,
                                 tx: viewSize.width / 2 + offset.width - paper.width * scale / 2,
                                 ty: viewSize.height / 2 + offset.height - paper.height * scale / 2)
    }

    /// Canvas points shown in the view, possibly beyond the paper.
    var visibleRect: CGRect {
        let a = canvasPoint(.zero)
        let b = canvasPoint(CGPoint(x: viewSize.width, y: viewSize.height))
        return CGRect(x: min(a.x, b.x), y: min(a.y, b.y), width: abs(b.x - a.x), height: abs(b.y - a.y))
    }
}
