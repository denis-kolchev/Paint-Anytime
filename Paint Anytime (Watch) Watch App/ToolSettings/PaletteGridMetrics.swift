import SwiftUI
import WatchKit

/// Shared physical swatch dimensions: the canvas and modal navigation hosts propose
/// different widths, so flexible columns alone cannot keep their circles identical.
enum PaletteGridMetrics {
    static let horizontalSpacing: CGFloat = 12
    static let verticalSpacing: CGFloat = 16
    static let horizontalInset: CGFloat = 10
    // Leave room for the navigation host's side margins on every watch size.
    static var swatchDiameter: CGFloat {
        max(1, (WKInterfaceDevice.current().screenBounds.width - 2 * horizontalInset
                - 20 - 2 * horizontalSpacing) / 3)
    }
    static var columns: [GridItem] {
        Array(repeating: GridItem(.fixed(swatchDiameter), spacing: horizontalSpacing), count: 3)
    }
}
