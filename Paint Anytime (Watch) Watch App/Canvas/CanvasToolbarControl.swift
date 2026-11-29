import CoreGraphics
import Foundation

enum CanvasToolbarControl: Hashable {
    case custom(Int)
    case more, tools, clear, undo, redo, save, morph, contentMorph, canvasToolsMorph
    /// The reference thumbnail in the bottom-trailing corner.
    case reference

    /// The control whose button contains `screenPoint`, given each control's frame in
    /// global screen coordinates.
    static func hit(at screenPoint: CGPoint, frames: [CanvasToolbarControl: CGRect]) -> CanvasToolbarControl? {
        for (control, frame) in frames {
            guard !frame.isNull && !frame.isEmpty else { continue }
            // Only the button itself blocks drawing, so tapping it never leaves a dot.
            // There is no extra no-draw zone around it: the canvas is drawable up to it.
            switch control {
            case .morph, .contentMorph, .canvasToolsMorph, .custom:
                // A collapsed (square) control is a round button: protect only its circle,
                // as its hit shape does. Expanded panels tile their rows as rectangles.
                if abs(frame.width - frame.height) < 1 {
                    if hypot(screenPoint.x - frame.midX, screenPoint.y - frame.midY) <= frame.width / 2 { return control }
                } else if frame.contains(screenPoint) { return control }
            case .reference:
                if frame.contains(screenPoint) { return control }
            case .more, .tools, .clear, .save, .undo, .redo:
                // The toolbar reports only the icon bounds; test the round 44 pt button.
                let radius = max(44, max(frame.width, frame.height)) / 2
                if hypot(screenPoint.x - frame.midX, screenPoint.y - frame.midY) <= radius { return control }
            }
        }
        return nil
    }
}
