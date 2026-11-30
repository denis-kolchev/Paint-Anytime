import SwiftUI
import WatchKit

/// Prepare the paper before starting the demonstration. Removing this view on
/// first contact removes the dimming immediately and cancels the pending guide.
struct TutorialCirclePresentation: View {
    let guideHeight: CGFloat
    let isFadingAttempt: Bool
    @State private var paperOpacity = 0.0
    @State private var isGuideReady = false

    var body: some View {
        ZStack(alignment: .top) {
            Color.white.opacity(paperOpacity)
            if isGuideReady && !isFadingAttempt {
                TutorialCircleGuide()
                    .frame(height: guideHeight)
            }
        }
        .task {
            do {
                // Start alongside the failed stroke fade, using the same delay and duration.
                try await Task.sleep(for: .milliseconds(20))
                withAnimation(.easeOut(duration: 0.22)) { paperOpacity = 0.5 }
                try await Task.sleep(for: .milliseconds(220))
                try Task.checkCancellation()
                isGuideReady = true
            } catch { }
        }
    }
}

/// A display-only demonstration; never adds strokes to the practice drawing.
struct TutorialCircleGuide: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var startedAt = Date()

    // Use the same red swatch as the tutorial's color picker.
    private var ink: Color {
        InkPreset.all.first { $0.nameKey == "Red" }?.color ?? .red
    }

    var body: some View {
        TimelineView(.animation(minimumInterval: 1.0 / 30)) { timeline in
            let elapsed = max(0, timeline.date.timeIntervalSince(startedAt))
            let phase = elapsed.truncatingRemainder(dividingBy: 4.4)
            let drawn = min(1, max(0, (phase - 0.4) / 1.8))
            // Match the real recognizer's half-second hold before straightening.
            let straightened = min(1, max(0, (phase - 2.7) / 0.25))
            let visibility = min(1, max(0, (4.4 - phase) / 0.4))
            Canvas { context, size in
                // Keep the entire loop and contact marker below the clock and
                // above the coach card, even on the smallest watch viewport.
                let top = min(50.0, size.height * 0.5)
                let bottom = max(top, size.height - 12)
                let radiusX = size.width * 0.27
                let radiusY = min(radiusX * 0.65, max(0, (bottom - top) / 2 - 11) / 1.1)
                let center = CGPoint(x: size.width / 2, y: (top + bottom) / 2)
                var path = Path()
                let count = max(1, Int(drawn * 160))
                for index in 0...count {
                    let fraction = min(drawn, Double(index) / 160)
                    let point = point(at: fraction, radiusX: radiusX, radiusY: radiusY, center: center,
                                      straightened: straightened)
                    if index == 0 { path.move(to: point) }
                    else { path.addLine(to: point) }
                }
                context.opacity = visibility
                context.stroke(path, with: .color(ink),
                               style: StrokeStyle(lineWidth: 5, lineCap: .round, lineJoin: .round))
                let finger = point(at: drawn, radiusX: radiusX, radiusY: radiusY, center: center,
                                   straightened: straightened)
                // A stationary contact marker makes the hold visible after the loop closes.
                if phase >= 0.4 && phase < 3.15 {
                    let holding = drawn == 1 && straightened == 0
                    let pulse = holding && !reduceMotion ? 1 + 0.15 * sin((phase - 2.2) * .pi * 4) : 1
                    let marker = CGRect(x: finger.x - 8 * pulse, y: finger.y - 8 * pulse,
                                        width: 16 * pulse, height: 16 * pulse)
                    context.fill(Path(ellipseIn: marker), with: .color(.white.opacity(0.35)))
                    context.stroke(Path(ellipseIn: marker), with: .color(.white.opacity(0.85)), lineWidth: 1.5)
                }
            }
            .onChange(of: straightened == 1) { _, isCircle in
                // Match real shape recognition, once when each animated circle finishes snapping.
                guard isCircle, !reduceMotion else { return }
                WKInterfaceDevice.current().play(.click)
            }
        }
        .onAppear { startedAt = Date() }
    }

    private func point(at fraction: Double, radiusX: CGFloat, radiusY: CGFloat, center: CGPoint,
                       straightened: Double) -> CGPoint {
        let angle = fraction * .pi * 2 - .pi / 2
        // Periodic deviations close naturally, like a slightly uneven hand-drawn loop.
        let wobble = 1 + (1 - straightened)
            * (0.065 * sin(angle * 3 + 0.7) + 0.035 * sin(angle * 7 - 0.4))
        return CGPoint(x: center.x + radiusX * wobble * cos(angle),
                       y: center.y + radiusY * wobble * sin(angle))
    }
}
