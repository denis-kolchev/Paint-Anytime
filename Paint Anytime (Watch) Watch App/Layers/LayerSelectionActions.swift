import SwiftUI
import WatchKit

/// Bottom panel of the layer list in selection mode, for the selected layers. Same glass
/// capsule as the gallery's selection panel. Order: the two settings that are switched on and
/// off and keep selection mode (visibility, clipping mask), then Duplicate and Merge, which
/// make new layers, and Delete last.
struct LayerSelectionActions: View {
    let selectedCount: Int
    let layerCount: Int
    /// Some selected layer is visible: the eye then hides them all, otherwise shows them.
    let hidesLayers: Bool
    /// Some selected layer can be clipped (it has a layer below).
    let canClip: Bool
    /// Every clippable selected layer is clipped: the mask button then releases them.
    let releasesClipping: Bool
    var onToggleVisibility: () -> Void
    var onToggleClipping: () -> Void
    var onDuplicate: () -> Void
    var onMerge: () -> Void
    var onDelete: () -> Void

    @AppStorage(NewFeature.storageKey) private var seenNewFeatures = ""

    private static let buttonCount: CGFloat = 5
    private var diameter: CGFloat { GalleryMorphState.buttonDiameter }
    /// Five full-size buttons are wider than a 41 mm screen: narrow them to fit.
    private var buttonWidth: CGFloat {
        min(diameter, (WKInterfaceDevice.current().screenBounds.width - 12) / Self.buttonCount)
    }

    var body: some View {
        HStack(spacing: 0) {
            action(hidesLayers ? "eye.slash" : "eye",
                   label: hidesLayers ? "Hide layers" : "Show layers",
                   enabled: selectedCount >= 1,
                   isNew: NewFeature.layerGroupVisibility.isNew(in: seenNewFeatures)) {
                NewFeature.layerGroupVisibility.markSeen()
                onToggleVisibility()
            }
            action("arrow.turn.left.down", label: "Clipping mask",
                   enabled: canClip,
                   isNew: NewFeature.clippingMask.isNew(in: seenNewFeatures)) {
                NewFeature.clippingMask.markSeen()
                onToggleClipping()
            }
            .accessibilityValue(releasesClipping ? L10n.text("On") : "")
            action("plus.square.on.square", label: "Duplicate",
                   enabled: selectedCount >= 1,
                   isNew: NewFeature.layerDuplicate.isNew(in: seenNewFeatures)) {
                NewFeature.layerDuplicate.markSeen()
                onDuplicate()
            }
            action("arrow.triangle.merge", label: "Merge layers",
                   enabled: selectedCount >= 2,
                   isNew: NewFeature.layerMerge.isNew(in: seenNewFeatures)) {
                NewFeature.layerMerge.markSeen()
                onMerge()
            }
            // Deleting layers is not new, so the trash stays as it was.
            // At least one layer always remains.
            action("trash", label: "Delete", enabled: selectedCount >= 1 && selectedCount < layerCount,
                   role: .destructive, perform: onDelete)
        }
        .frame(width: buttonWidth * Self.buttonCount, height: diameter)
        .buttonStyle(.plain)
        .foregroundStyle(.primary)
        .fixedSize()
        .modifier(GalleryMorphGlass())
    }

    private func action(_ symbol: String, label: String, enabled: Bool, isNew: Bool = false,
                        role: ButtonRole? = nil, perform: @escaping () -> Void) -> some View {
        Button(role: role, action: perform) {
            icon(symbol)
                .newFeatureMark(isNew, inset: 4)
        }
        .disabled(!enabled)
        .opacity(enabled ? 1 : 0.4)
        .accessibilityLabel(L10n.text(label))
    }

    private func icon(_ symbol: String) -> some View {
        Image(systemName: symbol)
            .font(.system(size: 17, weight: .medium))
            .contentTransition(.symbolEffect(.replace))
            .frame(height: diameter)
            .frame(maxWidth: .infinity)
            .contentShape(Rectangle())
    }
}
