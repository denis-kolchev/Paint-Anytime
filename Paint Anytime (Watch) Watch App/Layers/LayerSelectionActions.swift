import SwiftUI

/// Bottom panel of the layer list in selection mode: Duplicate, Merge and Delete for the
/// selected layers. Same glass capsule as the gallery's selection panel.
struct LayerSelectionActions: View {
    let selectedCount: Int
    let layerCount: Int
    let isMerging: Bool
    var onDuplicate: () -> Void
    var onMerge: () -> Void
    var onDelete: () -> Void

    private var diameter: CGFloat { GalleryMorphState.buttonDiameter }

    var body: some View {
        HStack(spacing: 0) {
            action("plus.square.on.square", label: "Duplicate",
                   enabled: selectedCount >= 1, perform: onDuplicate)
            if isMerging {
                ProgressView()
                    .frame(height: diameter)
                    .frame(maxWidth: .infinity)
            } else {
                action("arrow.triangle.merge", label: "Merge layers",
                       enabled: selectedCount >= 2, perform: onMerge)
            }
            // At least one layer always remains.
            action("trash", label: "Delete", enabled: selectedCount >= 1 && selectedCount < layerCount,
                   role: .destructive, perform: onDelete)
        }
        .frame(width: diameter * 3, height: diameter)
        .disabled(isMerging)
        .buttonStyle(.plain)
        .foregroundStyle(.primary)
        .fixedSize()
        .modifier(GalleryMorphGlass())
    }

    private func action(_ symbol: String, label: String, enabled: Bool, role: ButtonRole? = nil,
                        perform: @escaping () -> Void) -> some View {
        Button(role: role, action: perform) {
            icon(symbol)
        }
        .disabled(!enabled)
        .opacity(enabled ? 1 : 0.4)
        .accessibilityLabel(L10n.text(label))
    }

    private func icon(_ symbol: String) -> some View {
        Image(systemName: symbol)
            .font(.system(size: 17, weight: .medium))
            .frame(height: diameter)
            .frame(maxWidth: .infinity)
            .contentShape(Rectangle())
    }
}
