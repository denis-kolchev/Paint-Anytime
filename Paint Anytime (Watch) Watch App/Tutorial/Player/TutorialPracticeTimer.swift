import Observation
import SwiftUI

/// The practice countdown once the lesson's autosave is on, in the editor's own capsule:
/// a minute that ends in a save animation, and a copy in the tutorial gallery on the steps
/// that keep the picture. Only its overlay observes it, so a new minute or a save never
/// re-evaluates the whole player.
@MainActor @Observable
final class TutorialPracticeTimer {
    private(set) var range: ClosedRange<Date>?
    private(set) var isSaving = false
    /// The current saving step already kept its picture.
    @ObservationIgnored private var savedForStep = false

    /// The countdown runs a minute like the editor's; at 0:00 the wheel turns for a moment, as in
    /// a quiet autosave, and a new minute starts. Steps that end a picture save it at once.
    private static let seconds: TimeInterval = 60
    private static let saveDuration: Duration = .seconds(1)

    /// Starts the minute on the canvas once autosave is on. A step that keeps the picture
    /// (`savesDrawing`) saves it through `save` and shows the save at once; otherwise each
    /// minute ends with the same save animation, without a new picture. Runs until cancelled.
    func run(runs: Bool, savesDrawing: Bool, save: () -> Bool) async {
        // A replaced request can still start after its successor was scheduled: ✓ on Canvas
        // size moves the step and then the page in one update, so the request for the old
        // page starts already cancelled, on the canvas. Its save rendered a large canvas in
        // strips, which stop on cancellation, and the flag kept the next request from saving.
        guard !Task.isCancelled else { return }
        if !savesDrawing { savedForStep = false }
        guard runs else { return }
        if range == nil { restart() }
        // Synchronous on the main actor, so the request cannot be cancelled while it saves.
        // The copy goes to the tutorial gallery, for the selection lesson.
        if savesDrawing, !savedForStep, save() {
            savedForStep = true
            guard await showSave() else { return }
        }
        while let current = range {
            let wait = current.upperBound.timeIntervalSinceNow
            if wait > 0 {
                do {
                    try await Task.sleep(until: .now + .seconds(wait), tolerance: .milliseconds(20),
                                         clock: .continuous)
                } catch { return }
            }
            guard range == current else { return }
            guard await showSave() else { return }
        }
    }

    /// The countdown reads 0:00 while the wheel turns, then a new minute starts.
    /// Returns false when the task was cancelled during the save.
    private func showSave() async -> Bool {
        let now = Date()
        range = now.addingTimeInterval(-Self.seconds)...now
        isSaving = true
        let finished = (try? await Task.sleep(for: Self.saveDuration)) != nil
        isSaving = false
        restart()
        return finished
    }

    private func restart() {
        let start = Date()
        range = start...start.addingTimeInterval(Self.seconds)
    }
}

/// The countdown capsule centered at the hidden clock's height, as on the editor's canvas.
struct TutorialPracticeTimerOverlay: View {
    let timer: TutorialPracticeTimer
    /// The tour's Show timer hides it; the countdown still runs and saves before a clear.
    let isShown: Bool
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        let range = isShown ? timer.range : nil
        GeometryReader { overlay in
            if let range {
                AutosaveCountdownView(timerRange: range, isSaving: timer.isSaving)
                    .fixedSize()
                    .position(x: overlay.size.width / 2,
                              y: CanvasStatusOverlay.clockCenterY - overlay.frame(in: .global).minY)
                    .transition(.opacity)
            }
        }
        .ignoresSafeArea()
        .allowsHitTesting(false)
        .animation(.easeInOut(duration: reduceMotion ? 0.15 : 0.25), value: range == nil)
    }
}
