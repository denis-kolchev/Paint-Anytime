import SwiftUI

/// The gallery's one Crown host: a layer over the grid. The Crown only zooms the gallery;
/// it never scrolls the grid, which has no native scroller to take it (`GalleryScroller`).
struct GalleryCrownInput: ViewModifier {
    enum Target: Hashable { case gallery }

    let target: Target
    let enabled: Bool
    let focus: FocusState<Target?>.Binding
    let position: Binding<Double>
    let onChange: (DigitalCrownEvent) -> Void
    let onIdle: () -> Void

    func body(content: Content) -> some View {
        content
            .focusable(enabled)
            // The host is a full-screen clear layer: no focus ring around the gallery.
            .focusEffectDisabled()
            .focused(focus, equals: target)
            .digitalCrownRotation(position, from: -1000, through: 1000,
                                  sensitivity: .low, isContinuous: false,
                                  isHapticFeedbackEnabled: false,
                                  onChange: onChange, onIdle: onIdle)
    }
}
