import SwiftUI

/// Display-only transparency backing shared by the canvas and layer previews.
struct TransparencyCheckerboard: View {
    var body: some View {
        Canvas { context, size in
            for y in 0..<Int(ceil(size.height / 8)) {
                for x in 0..<Int(ceil(size.width / 8)) {
                    let rect = CGRect(x: CGFloat(x) * 8, y: CGFloat(y) * 8, width: 8, height: 8)
                    context.fill(Path(rect), with: .color((x + y).isMultiple(of: 2) ? .white : Color(white: 0.78)))
                }
            }
        }
    }
}
