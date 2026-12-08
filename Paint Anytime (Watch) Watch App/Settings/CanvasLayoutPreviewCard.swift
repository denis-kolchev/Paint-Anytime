import SwiftUI
import WatchKit

/// A miniature of a screen's controls for the canvas editor's carousel: the watch screen
/// drawn white at full size with each slot's circle where the canvas places it, then
/// scaled down to the card.
struct CanvasLayoutPreviewCard: View {
    let layout: CanvasControlLayout
    let kind: CanvasLayoutKind
    let instrument: DrawingInstrument
    let width: CGFloat
    @Environment(\.layoutDirection) private var layoutDirection

    /// The watch screen, whose proportions every card keeps.
    static var screenSize: CGSize { WKInterfaceDevice.current().screenBounds.size }

    static func height(forWidth width: CGFloat) -> CGFloat {
        let screen = screenSize
        return screen.width > 0 ? width * screen.height / screen.width : width
    }

    var body: some View {
        let screen = Self.screenSize
        let scale = screen.width > 0 ? width / screen.width : 1
        let geometry = MorphPanelGeometry(size: screen, layoutDirection: layoutDirection)
        ZStack {
            Color.white
            if kind == .camera {
                // The editor's own mark for the free camera.
                Image(systemName: CanvasQuickAction.camera.symbol)
                    .font(.system(size: 40, weight: .regular))
                    .foregroundStyle(Color.black.opacity(0.12))
            }
            ForEach(layout.slots.indices.filter { !layout.slots[$0].isEmpty }, id: \.self) { index in
                let assignment = layout.slots[index]
                CanvasQuickActionIcon(action: assignment.actions[0], instrument: instrument,
                                      isMorph: assignment.isMorph, morphIcon: assignment.icon)
                    .foregroundStyle(Color.black.opacity(0.7))
                    .frame(width: geometry.diameter, height: geometry.diameter)
                    .background(Color.black.opacity(0.08), in: Circle())
                    .position(Self.slotCenter(index, geometry: geometry))
            }
        }
        .frame(width: screen.width, height: screen.height)
        // The editor's canvas is always white, whatever the system appearance.
        .environment(\.colorScheme, .light)
        .scaleEffect(scale)
        .frame(width: width, height: Self.height(forWidth: width))
        .clipShape(RoundedRectangle(cornerRadius: width * 0.18, style: .continuous))
        .accessibilityHidden(true)
    }

    /// Where the canvas draws a slot when it has not measured its toolbar: the top circles
    /// in the corners, the bottom row mirrored below them and spread evenly between.
    private static func slotCenter(_ index: Int, geometry: MorphPanelGeometry) -> CGPoint {
        let top = geometry.top + 18
        if index == 0 { return CGPoint(x: geometry.trailingX, y: top) }
        if index == CanvasControlLayout.topLeadingSlot { return CGPoint(x: geometry.leadingX, y: top) }
        let leading = geometry.leadingX
        return CGPoint(x: leading + (geometry.trailingX - leading) * CGFloat(index - 1) / 3,
                       y: geometry.size.height - top)
    }
}
