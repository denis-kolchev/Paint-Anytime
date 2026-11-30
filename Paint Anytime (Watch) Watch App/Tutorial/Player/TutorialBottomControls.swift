import SwiftUI

/// The tour's buttons along the bottom of the canvas: Undo, Redo and Save in the regular
/// toolbar's slots, Lasso or Layers in the lessons that open them, and the broom before
/// a clear. Each appears only on its step.
struct TutorialBottomControls: View {
    @ObservedObject var player: TutorialPlayerController
    /// Undo, Redo and Save are installed (the player animates the change).
    let showsHistoryControls: Bool
    /// The clear canvas button is installed (the player animates the change).
    let showsClearButton: Bool
    /// The history lesson alternates its hint between Undo and Redo.
    let historyEmphasizesRedo: Bool
    let hitDiameter: CGFloat
    /// The canvas size the drawing is saved at.
    let canvasSize: CGSize
    @Binding var controls: [CanvasToolbarControl: CGRect]
    /// Runs before Lasso or Layers opens: those leave canvas moving.
    let onOpenTool: () -> Void
    @Environment(\.displayScale) private var displayScale
    private var tutorial: TutorialSession { player.tutorial }
    private var controller: CanvasController { player.canvas }
    private var page: TutorialPlayerController.Page { player.page }

    /// Undo stands alone in the blending lesson, where it removes the crossing line.
    private var showsUndo: Bool { [.history, .undoMarkerLine].contains(tutorial.step) }

    var body: some View {
        if showsHistoryControls {
            HStack {
                // Keep the same four slots as the regular canvas toolbar.
                Button {} label: { BroomIcon() }
                    .buttonStyle(TutorialOverlayButtonStyle(hitDiameter: hitDiameter))
                    .hidden()
                    .disabled(true)
                    .allowsHitTesting(false)
                    .accessibilityHidden(true)
                Spacer(minLength: 0)
                Button {
                    player.undo()
                } label: {
                    Image(systemName: "arrow.uturn.backward")
                        .tutorialHint(tutorial, steps: [.history, .undoMarkerLine],
                                      isSuggested: tutorial.step == .undoMarkerLine
                                          || !historyEmphasizesRedo || !controller.canRedo)
                }
                .disabled(!controller.canUndo || !showsUndo)
                .buttonStyle(TutorialOverlayButtonStyle(hitDiameter: hitDiameter))
                .opacity(showsUndo ? 1 : 0)
                .allowsHitTesting(showsUndo)
                .accessibilityHidden(!showsUndo)
                .accessibilityLabel(L10n.text("Undo"))
                .trackCanvasControl(.undo, frames: $controls)
                Spacer(minLength: 0)
                Button {
                    player.redo()
                } label: { Image(systemName: "arrow.uturn.forward").tutorialHint(tutorial, steps: [.history], isSuggested: historyEmphasizesRedo || !controller.canUndo) }
                .disabled(!controller.canRedo || tutorial.step != .history)
                .buttonStyle(TutorialOverlayButtonStyle(hitDiameter: hitDiameter))
                .opacity(tutorial.step == .history ? 1 : 0)
                .allowsHitTesting(tutorial.step == .history)
                .accessibilityHidden(tutorial.step != .history)
                .accessibilityLabel(L10n.text("Redo"))
                .trackCanvasControl(.redo, frames: $controls)
                Spacer(minLength: 0)
                Button { player.save(size: canvasSize, scale: displayScale) } label: {
                    Image(systemName: "square.and.arrow.down").tutorialHint(tutorial, steps: [.saveDrawing])
                }
                .buttonStyle(TutorialOverlayButtonStyle(hitDiameter: hitDiameter))
                .opacity(tutorial.step == .saveDrawing ? 1 : 0)
                .allowsHitTesting(tutorial.step == .saveDrawing)
                .disabled(tutorial.step != .saveDrawing)
                .accessibilityHidden(tutorial.step != .saveDrawing)
                .accessibilityLabel(L10n.text("Save drawing"))
                .trackCanvasControl(.save, frames: $controls)
            }
            .transition(.opacity)
        }
        if page == .canvas && tutorial.step == .openLasso {
            HStack {
                Button {
                    onOpenTool()
                    player.openLasso()
                } label: {
                    Image(systemName: "lasso").tutorialHint(tutorial, steps: [.openLasso])
                }
                .buttonStyle(TutorialOverlayButtonStyle(hitDiameter: hitDiameter))
                .disabled(!tutorial.permits([.openLasso]))
                .accessibilityLabel(L10n.text("Lasso"))
                .trackCanvasControl(.canvasToolsMorph, frames: $controls)
                Spacer()
            }
        }
        if page == .canvas && tutorial.step == .openLayers {
            HStack {
                Button {
                    onOpenTool()
                    // Animated by the page content only (see `page == .layers` in the player).
                    player.openLayers()
                } label: {
                    Image(systemName: "square.3.layers.3d").tutorialHint(tutorial, steps: [.openLayers])
                }
                .buttonStyle(TutorialOverlayButtonStyle(hitDiameter: hitDiameter))
                .disabled(!tutorial.permits([.openLayers]))
                .accessibilityLabel(L10n.text("Layers"))
                .trackCanvasControl(.canvasToolsMorph, frames: $controls)
                Spacer()
            }
        }
        if showsClearButton {
            Group {
                HStack {
                    Button {
                        player.requestClear()
                    } label: { BroomIcon().tutorialHint(tutorial, steps: [.clearCanvas]) }
                    .buttonStyle(TutorialOverlayButtonStyle(diameter: GalleryMorphState.buttonDiameter,
                                                           hitDiameter: hitDiameter))
                    .disabled(!tutorial.permits([.clearCanvas]))
                    .accessibilityLabel(L10n.text("Clear canvas"))
                    .trackCanvasControl(.clear, frames: $controls)
                    Spacer()
                }
            }
            .transition(.opacity)
        }
    }
}
