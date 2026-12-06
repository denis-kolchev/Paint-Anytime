import SwiftUI
import UIKit

/// Room the system takes from each side edge of the top safe area, as with the
/// time and Wi-Fi on the open iPhone Duo, which add no side safe-area inset.
struct PhoneTopOcclusion: Equatable {
    var left: CGFloat = 0
    var right: CGFloat = 0
}

/// Reports whether the system places its vertical bar (iPhone Duo) on the
/// leading edge, and what the system covers at the top corners. SwiftUI has no
/// environment value for `UITraitCollection.verticalBarEdge` or reserved
/// regions, so a hosted UIView reads them.
@available(iOS 27.1, *)
struct PhoneVerticalBarEdgeReader: UIViewRepresentable {
    @Binding var isLeading: Bool
    @Binding var topOcclusion: PhoneTopOcclusion

    func makeUIView(context: Context) -> ReaderView {
        let view = ReaderView()
        view.isUserInteractionEnabled = false
        view.onChange = { isLeading = $0; topOcclusion = $1 }
        return view
    }

    func updateUIView(_ view: ReaderView, context: Context) {
        view.onChange = { isLeading = $0; topOcclusion = $1 }
    }

    final class ReaderView: UIView {
        var onChange: ((Bool, PhoneTopOcclusion) -> Void)?
        private var reported: (isLeading: Bool, topOcclusion: PhoneTopOcclusion)?

        override func didMoveToWindow() {
            super.didMoveToWindow()
            report()
            // The status area may register its region after this view appears.
            DispatchQueue.main.async { [weak self] in self?.report() }
        }

        // Rotation and folding resize this full-screen view and change the
        // safe area, so layout covers every change of the bar's edge.
        override func layoutSubviews() {
            super.layoutSubviews()
            report()
        }

        override func safeAreaInsetsDidChange() {
            super.safeAreaInsetsDidChange()
            report()
        }

        private func report() {
            guard let window else { return }
            // The trait gives the system's preferred edge whether or not the bar
            // currently shows, so moving the button cannot flip the result.
            let isLeading = window.traitCollection.verticalBarEdge == .leading
            let occlusion = topOcclusion()
            if let reported, reported.isLeading == isLeading, reported.topOcclusion == occlusion { return }
            reported = (isLeading, occlusion)
            // UIKit layout can run during a SwiftUI update; publish afterwards.
            DispatchQueue.main.async { [weak self] in self?.onChange?(isLeading, occlusion) }
        }

        /// Active occlusion regions in the top safe area that touch a side edge.
        /// On the open iPhone Duo in portrait the time and Wi-Fi reserve one at
        /// the top right; the status bar frame and vertical bar edge say nothing.
        private func topOcclusion() -> PhoneTopOcclusion {
            var occlusion = PhoneTopOcclusion()
            let top = safeAreaInsets.top
            guard top > 0 else { return occlusion }
            for region in reservedRegions(kind: .occlusion) where region.isActive {
                let frame = region.frame
                // Wider regions span the top rather than sit in a corner.
                guard frame.minY < top, frame.width < bounds.width / 2 else { continue }
                if frame.maxX >= bounds.maxX - 1 {
                    occlusion.right = max(occlusion.right, bounds.maxX - frame.minX - safeAreaInsets.right)
                } else if frame.minX <= bounds.minX + 1 {
                    occlusion.left = max(occlusion.left, frame.maxX - bounds.minX - safeAreaInsets.left)
                }
            }
            return occlusion
        }
    }
}
