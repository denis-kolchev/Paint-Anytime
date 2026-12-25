import SwiftUI

/// Presents a quick action's settings. Kept out of `ContentView.body`, which is
/// already at the type checker's limit.
struct QuickSettingsPresentation: ViewModifier {
    @Binding var action: CanvasQuickAction?
    // Not observed: the presented views observe it themselves, and drawing must not
    // re-evaluate this modifier.
    let controller: CanvasController
    let viewportSize: CGSize
    /// Keeps the text the editor made; the canvas places it once the sheet is gone.
    let onInsertText: (CanvasText) -> Void
    /// Runs after the settings sheet closes, when the canvas can show the inserted text.
    let onDismiss: () -> Void

    private var settingsAction: Binding<CanvasQuickAction?> {
        Binding(get: { action == .canvasEditor ? nil : action }, set: { action = $0 })
    }

    private var showsEditor: Binding<Bool> {
        Binding(get: { action == .canvasEditor }, set: { if !$0 { action = nil } })
    }

    func body(content: Content) -> some View {
        content
            .sheet(item: settingsAction, onDismiss: onDismiss) { action in
                CanvasQuickSettingsView(action: action, controller: controller, viewportSize: viewportSize,
                                        onInsertText: onInsertText)
            }
            // The canvas and free camera cards, full screen like the editor they open:
            // a sheet's clock band would take the taps of its Reset and Save buttons.
            .fullScreenCover(isPresented: showsEditor) {
                CanvasEditorBrowser(instrument: controller.pencilStyle.instrument)
            }
    }
}
