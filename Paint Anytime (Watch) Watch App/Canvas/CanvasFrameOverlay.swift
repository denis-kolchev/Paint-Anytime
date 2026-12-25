import SwiftUI
import WatchKit

/// The rounded corners of the screen the app runs on, which a new frame copies.
enum WatchScreenShape {
    /// Each screen's corner curve, by screen size in points: how far it reaches along
    /// each edge (points) and its superellipse exponent. watchOS has no API for them;
    /// fitted to `simctl io screenshot --mask=alpha` masks, within 0.4–0.7 px (2026-12-02).
    /// The Ultra 2 mask matched a screenshot from a real Ultra 2 within 1–3 px.
    /// Later models with the same screen size share their entry.
    private static let corners: [(size: CGSize, reach: CGFloat, exponent: Float)] = [
        (CGSize(width: 162, height: 197), 39.4, 2.96),  // 40 mm: Series 4–6, SE
        (CGSize(width: 184, height: 224), 49.3, 3.10),  // 44 mm: Series 4–6, SE
        (CGSize(width: 176, height: 215), 48.1, 2.64),  // 41 mm: Series 7–9
        (CGSize(width: 198, height: 242), 51.9, 2.64),  // 45 mm: Series 7–9
        (CGSize(width: 187, height: 223), 57.0, 2.64),  // 42 mm: Series 10 and later
        (CGSize(width: 208, height: 248), 64.2, 2.62),  // 46 mm: Series 10 and later
        (CGSize(width: 205, height: 251), 84.4, 3.34),  // 49 mm: Ultra, Ultra 2
        (CGSize(width: 211, height: 257), 86.2, 3.24)   // 49 mm: Ultra 3 and later
    ]

    /// The corner as `CanvasFrame` stores it: reach as a share of the shorter side, and exponent.
    static func corner(screen: CGSize) -> (ratio: Float, exponent: Float) {
        let side = max(1, min(screen.width, screen.height))
        guard let match = corners.first(where: {
            abs($0.size.width - screen.width) < 1 && abs($0.size.height - screen.height) < 1
        }) else {
            // An unknown screen gets the Series 10 shape, the most common recent one.
            return (0.305, CanvasFrame.defaultCornerExponent)
        }
        return (Float(match.reach / side), match.exponent)
    }

    @MainActor static var current: (ratio: Float, exponent: Float) {
        corner(screen: WKInterfaceDevice.current().screenBounds.size)
    }
}

/// The document's frame drawn over the canvas view: above every raster, the live
/// stroke and the paper, as saved images have it over every layer. Vector, so it stays
/// sharp at any zoom without touching the raster caches.
struct CanvasFrameOverlay: View {
    let frame: CanvasFrame
    let canvasSize: CGSize
    let canvasToScreen: CGAffineTransform

    var body: some View {
        Canvas { context, _ in
            let path = Path(frame.outline(canvas: canvasSize)).applying(canvasToScreen)
            context.fill(path, with: .color(frame.swiftUIColor), style: FillStyle(eoFill: true))
        }
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }
}

/// The screen's shape over a canvas, to clip a preview the way the watch shows it.
struct CanvasScreenShape: Shape {
    let frame: CanvasFrame
    let canvasSize: CGSize

    func path(in rect: CGRect) -> Path {
        let scale = CGAffineTransform(translationX: rect.minX, y: rect.minY)
            .scaledBy(x: rect.width / max(1, canvasSize.width), y: rect.height / max(1, canvasSize.height))
        return Path(frame.screen(canvas: canvasSize)).applying(scale)
    }
}

extension CanvasFrame {
    var swiftUIColor: Color {
        Color(.sRGB, red: Double(color.x), green: Double(color.y), blue: Double(color.z), opacity: Double(color.w))
    }
}
