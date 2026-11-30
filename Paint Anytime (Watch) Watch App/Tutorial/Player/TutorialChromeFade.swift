import SwiftUI

/// Native toolbar items are inserted and removed without animation. In the tutorial a
/// page's top buttons fade in when the page appears and fade out before it leaves:
/// the player sets `tutorialChromeHidden`, waits for the fade, then changes the page.
struct TutorialChromeFade: ViewModifier {
    @Environment(\.tutorialChromeHidden) private var isHidden
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var isRevealed = false

    func body(content: Content) -> some View {
        let shows = isRevealed && !isHidden
        // The animation is scoped to the opacity and scale: a withAnimation in onAppear
        // also animated the toolbar's first layout, so the button flew in from the edge.
        content
            .animation(.easeInOut(duration: reduceMotion ? 0.15 : TutorialChromeFade.duration)) { view in
                view
                    // Grows in place from its centre, as a newly shown button does.
                    .scaleEffect(shows || reduceMotion ? 1 : 0.5)
                    .opacity(shows ? 1 : 0)
            }
            .onAppear { isRevealed = true }
            .onDisappear { isRevealed = false }
    }

    /// Matches the page crossfade, so buttons and page arrive and leave together.
    static let duration: Double = 0.25
}

extension View {
    /// Applies only in the tutorial; the editor's toolbar keeps its own behavior.
    @ViewBuilder func tutorialChromeFade(_ isActive: Bool = true) -> some View {
        if isActive { modifier(TutorialChromeFade()) } else { self }
    }
}

private struct TutorialChromeHiddenKey: EnvironmentKey {
    static let defaultValue = false
}

extension EnvironmentValues {
    /// The tutorial page is leaving; its top buttons fade out with it.
    var tutorialChromeHidden: Bool {
        get { self[TutorialChromeHiddenKey.self] }
        set { self[TutorialChromeHiddenKey.self] = newValue }
    }
}
