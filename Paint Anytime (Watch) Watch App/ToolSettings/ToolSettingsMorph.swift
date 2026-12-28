import SwiftUI

/// A single glass surface grows down from the existing native toolbar slot.
struct ToolSettingsMorph: View {
    @ObservedObject var corner: ToolSettingsCorner
    private var diameter: CGFloat { MorphPanelGeometry.buttonDiameter }

    var body: some View {
        GeometryReader { geometry in
            let origin = geometry.frame(in: .global).origin
            let anchor = CGPoint(x: corner.frame.midX - origin.x,
                                 y: corner.frame.midY - origin.y)
            ZStack(alignment: .topLeading) {
                if corner.isExpanded {
                    Color.clear
                        .contentShape(Rectangle())
                        .onTapGesture { corner.onTap() }
                }
                CanvasMorphContent(isExpanded: corner.isExpanded) {
                    VStack(spacing: 0) {
                        action("Close", symbol: "xmark", perform: corner.onTap)
                            .accessibilityHidden(true)
                        action("Information", symbol: "info.circle", perform: corner.onInformation)
                        Button(action: corner.onPalette) {
                            CurrentPaletteIcon()
                                .frame(width: 18, height: 18)
                                .frame(width: diameter, height: diameter)
                                .contentShape(Rectangle())
                        }
                        .accessibilityLabel(L10n.text("Current palette"))
                        action(corner.previewHidden ? "Hide colors" : "Show all colors",
                               symbol: corner.previewHidden ? "eye" : "eye.slash",
                               perform: corner.onTogglePreview)
                            .disabled(corner.opensPalette != true)
                    }
                } collapsed: {
                    action("More", symbol: "ellipsis", perform: corner.onTap)
                        .accessibilityHidden(true)
                }
                .buttonStyle(CanvasMorphButtonStyle())
                .frame(width: diameter)
                .modifier(CanvasMorphGlass(isInteractive: false))
                .position(x: anchor.x,
                          y: anchor.y + (corner.isExpanded ? diameter * 1.5 : 0))
            }
        }
    }

    private func action(_ title: String, symbol: String, perform: @escaping () -> Void) -> some View {
        Button(action: perform) {
            Image(systemName: symbol)
                .font(.system(size: 17, weight: .medium))
                .frame(width: diameter, height: diameter)
                .contentShape(Rectangle())
        }
        .accessibilityLabel(L10n.text(title))
    }
}
