import Foundation
import SwiftUI

enum ToolSetting: Int, CaseIterable {
    // Keep stored page identifiers stable; display order is defined by the view.
    case width, color, instrument, mode, direction, opacity, sensitivity, blurStrength, blurRadius
    var title: String {
        switch self {
        case .blurStrength: L10n.text("Blur strength")
        case .blurRadius: L10n.text("Blur radius")
        case .sensitivity: L10n.text("Sensitivity")
        case .opacity: L10n.text("Opacity")
        case .width: L10n.text("Width")
        case .color: L10n.text("Color")
        case .instrument: L10n.text("Tool")
        case .mode: L10n.text("Mode")
        case .direction: L10n.text("Angle")
        }
    }

    func helpDescription(for style: PencilStyle) -> String {
        switch self {
        case .blurStrength: L10n.text("Sets how strongly the brush softens existing marks.")
        case .blurRadius: L10n.text("Sets how far nearby pixels are mixed. Larger radii produce softer details.")
        case .width: L10n.text("Sets the stroke width or eraser size.")
        case .color: L10n.text("Sets the drawing color. Choose Add colors to edit your palette.")
        case .instrument: style.instrument.helpDescription
        case .mode: style.eraserMode.helpDescription
        case .direction: L10n.text("Sets the flat nib angle. The angle changes the stroke shape and width as you draw in different directions.")
        case .opacity: L10n.format("Sets paint coverage: %1$@ is invisible, %2$@ gives the brush its full coverage. Textured and translucent brushes retain their character. For the pixel eraser, this sets erasing strength.", L10n.percent(0), L10n.percent(1))
        case .sensitivity: L10n.format("Higher fill tolerance includes more colors and opacity levels on the current layer. Use the plus and minus buttons for %@ steps. Hold a button to repeat, or turn the Digital Crown.", L10n.percent(0.01))
        }
    }
}

/// Uses a fixed Crown step independent of rotation speed.
struct SteppedCrownModifier: ViewModifier {
    @Binding var value: Double
    let range: ClosedRange<Double>
    var sensitivity: DigitalCrownRotationalSensitivity = .high
    var crownUnitsPerStep: Double = 4
    var context = 0
    var isEnabled = true
    @State private var crownPosition: Double?
    var onChange: (DigitalCrownEvent) -> Void = { _ in }

    // Preserve partial travel so four Crown units produce one setting unit.
    private var crownValue: Binding<Double> {
        Binding {
            crownPosition ?? value * crownUnitsPerStep
        } set: { proposed in
            let position = min(range.upperBound * crownUnitsPerStep,
                               max(range.lowerBound * crownUnitsPerStep, proposed))
            crownPosition = position
            value = settingValue(for: position)
        }
    }

    private func settingValue(for position: Double) -> Double {
        min(range.upperBound, max(range.lowerBound, (position / crownUnitsPerStep).rounded()))
    }

    @ViewBuilder
    func body(content: Content) -> some View {
        if isEnabled {
            crownControlled(content)
        } else {
            content
        }
    }

    private func crownControlled(_ content: Content) -> some View {
        content
            .digitalCrownRotation(
                detent: crownValue,
                from: range.lowerBound * crownUnitsPerStep,
                through: range.upperBound * crownUnitsPerStep, by: 1,
                sensitivity: sensitivity, isContinuous: false, isHapticFeedbackEnabled: true,
                onChange: onChange)
            .onChange(of: value) { _, newValue in
                // Buttons and other edits start the next turn at the updated value.
                if let crownPosition, settingValue(for: crownPosition) != newValue {
                    self.crownPosition = nil
                }
            }
            .onChange(of: context) { _, _ in crownPosition = nil }
            .onDisappear { crownPosition = nil }
    }
}
