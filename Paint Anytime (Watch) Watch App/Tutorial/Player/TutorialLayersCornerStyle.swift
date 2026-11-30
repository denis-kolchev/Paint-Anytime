import SwiftUI

/// Back and + of the Layers pages, and their transparent placeholders on the canvas step that
/// opens them. Canvas material: the whole button is drawn here, so it can stay invisible while
/// the toolbar moves the item. The canvas hides the clock, so its corners sit higher than the
/// Layers pages' and the toolbar slides the held item down as the page opens (about 17 pt on
/// the 49 mm simulator). With native chrome the system circle appeared in place but the icon
/// inside slid in from the corner; here the button appears once the item has arrived.
struct TutorialLayersCornerStyle: ViewModifier {
    let isPage: Bool
    let isLeavingPage: Bool
    let reduceMotion: Bool
    @State private var isRevealed = false

    /// The toolbar's own move of the item, measured at about 0.4 s.
    private static let toolbarSettleDelay: Duration = .milliseconds(420)

    func body(content: Content) -> some View {
        content
            .watchToolbarButtonStyle(diameter: MorphPanelGeometry.buttonDiameter,
                                     usesCanvasMaterial: true, hidesNativeChrome: !isPage)
            .opacity(isRevealed && !isLeavingPage ? 1 : 0)
            .scaleEffect(isRevealed || reduceMotion ? 1 : 0.5)
            .animation(.easeInOut(duration: reduceMotion ? 0.15 : TutorialChromeFade.duration),
                       value: isRevealed)
            // The circle leaves with the page, as the icon does through `tutorialChromeFade`.
            .animation(.easeInOut(duration: reduceMotion ? 0.15 : TutorialChromeFade.duration),
                       value: isLeavingPage)
            .task(id: isPage) {
                guard isPage else { isRevealed = false; return }
                do { try await Task.sleep(for: Self.toolbarSettleDelay) } catch { return }
                isRevealed = true
            }
    }
}
