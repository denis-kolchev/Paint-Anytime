import SwiftUI

/// The gallery's one Crown host: a sibling layer of the grid, never on its ScrollView
/// or around it. The Crown only zooms the gallery; it never scrolls the grid.
/// On the ScrollView itself the native scroller received the same rotation: it
/// scrolled whenever the zoom ignored the turn (past 5 columns, while selecting).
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

extension View {
    /// Runs `action` when a finger drag of this scroll view ends (into inertia or rest).
    /// watchOS 10 has no scroll phases; there `reclaimCrown` on scroll activity remains.
    @ViewBuilder
    func onGalleryFingerScrollEnded(_ action: @escaping () -> Void) -> some View {
        if #available(watchOS 11.0, *) {
            onScrollPhaseChange { old, new in
                if old == .interacting, new != .interacting { action() }
            }
        } else {
            self
        }
    }
}
