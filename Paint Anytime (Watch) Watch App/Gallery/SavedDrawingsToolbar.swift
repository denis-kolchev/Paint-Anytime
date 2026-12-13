import SwiftUI

/// Gallery toolbar: the photo's morph button, Select / Cancel (the edit morph over a 1:1 photo) and Back.
/// Every displayed value is passed in, so the items refresh with the gallery.
struct SavedDrawingsToolbar: ToolbarContent {
    let tutorial: TutorialSession
    let morphState: GalleryMorphState
    /// The 1:1 photo's top morph: Edit and Rename.
    let editMorphState: GalleryMorphState
    /// The 1:1 photo is settled and outside the tutorial.
    let showsMorphButton: Bool
    let hostsSelectButton: Bool
    let showsSelectButton: Bool
    /// The trailing circle shows the edit morph's symbol: a 1:1 photo is shown or being zoomed to.
    let trailingShowsEdit: Bool
    /// The trailing glass circle is drawn here: in the grid and through every zoom. Over the
    /// settled photo `GalleryEditActions` draws the identical circle instead, so Select and
    /// Edit are one circle whose symbol morphs, with no fade-out and fade-in gap between them.
    let showsTrailingCircle: Bool
    let allowsBack: Bool
    let isSelecting: Bool
    let isLoading: Bool
    let isTransitioning: Bool
    let isCleanViewing: Bool
    let reduceMotion: Bool
    let onToggleSelecting: () -> Void
    let onBack: () -> Void

    var body: some ToolbarContent {
        if showsMorphButton {
            ToolbarItemGroup(placement: .bottomBar) {
                GalleryMorphToolbarButton(state: morphState, collapsing: editMorphState)
                    .disabled(isCleanViewing || isLoading || isTransitioning)
                    .accessibilityHidden(isCleanViewing || isTransitioning)
                Spacer(minLength: 0)
            }
        }
        if hostsSelectButton {
            ToolbarItem(placement: .topBarTrailing) {
                // Select has no use over a 1:1 photo, so the edit morph (Edit, Rename) takes its slot there. The clock
                // stands between the corners and leaves no room right beside Back.
                ZStack {
                    selectButton
                    editMorphButton
                }
            }
        }
        if allowsBack {
            ToolbarItem(placement: .topBarLeading) {
                backButton
                    // The tutorial fades Back in with the gallery and out before it closes.
                    .tutorialChromeFade(tutorial.isActive)
            }
        }
    }

    private var selectButton: some View {
        // Same hidden-chrome slot and glass circle as the back button.
        Button(action: onToggleSelecting) {
            Image(systemName: "checkmark.circle")
                .opacity(0)
        }
        .disabled(isLoading || isTransitioning || !showsSelectButton)
        .watchToolbarButtonStyle(diameter: GalleryMorphState.toolbarDiameter, hidesNativeChrome: true)
        .overlay {
            Image(systemName: trailingSymbol)
                .font(.system(size: 17, weight: .semibold))
                .foregroundStyle(.primary)
                .modifier(GalleryTrailingSymbolTransition())
                .animation(reduceMotion ? nil : .snappy(duration: 0.3), value: trailingSymbol)
                .frame(width: GalleryMorphState.buttonDiameter,
                       height: GalleryMorphState.buttonDiameter)
                .modifier(CanvasMorphGlass(adaptsToCanvas: true))
                // The visible circle carries the hint; the button's own label stays transparent.
                .tutorialHint(tutorial, steps: [.startSelection], isSuggested: !isSelecting)
                .allowsHitTesting(false)
                .accessibilityHidden(true)
        }
        // Hand-offs to the edit morph's own circle are instant (both look the same);
        // only Select's own appearance changes, such as in the tutorial, fade.
        .opacity(showsTrailingCircle ? 1 : 0)
        .animation(reduceMotion ? nil : .easeInOut(duration: 0.25), value: showsSelectButton)
        .allowsHitTesting(showsSelectButton)
        .accessibilityHidden(!showsSelectButton)
        .accessibilityLabel(L10n.text(isSelecting ? "Cancel" : "Select"))
    }

    private var trailingSymbol: String {
        trailingShowsEdit ? GalleryEditActions.collapsedSymbol : (isSelecting ? "xmark" : "checkmark.circle")
    }

    /// The native slot of the photo's edit morph (`GalleryEditActions` draws its glass).
    private var editMorphButton: some View {
        let isShown = showsMorphButton && !isCleanViewing
        return GalleryMorphToolbarButton(state: editMorphState, collapsing: morphState, title: "Edit")
            .disabled(isLoading || !isShown)
            .opacity(isShown ? 1 : 0)
            .animation(reduceMotion ? nil : .easeInOut(duration: 0.25), value: isShown)
            .allowsHitTesting(isShown)
            .accessibilityHidden(!isShown)
    }

    private var backButton: some View {
        Button(action: onBack) {
            Image(systemName: "chevron.left")
                .opacity(0)
                .tutorialHint(tutorial, steps: [.returnToCanvas])
        }
        // Stays enabled during zoom: goBack retargets or queues the step back.
        .disabled(isCleanViewing || isLoading)
        .watchToolbarButtonStyle(diameter: GalleryMorphState.toolbarDiameter, hidesNativeChrome: true)
        .overlay {
            Image(systemName: "chevron.left")
                .font(.system(size: 17, weight: .semibold))
                .foregroundStyle(.primary)
                .frame(width: GalleryMorphState.buttonDiameter,
                       height: GalleryMorphState.buttonDiameter)
                .modifier(CanvasMorphGlass(adaptsToCanvas: true))
                .allowsHitTesting(false)
                .accessibilityHidden(true)
        }
        .opacity(isCleanViewing ? 0 : 1)
        .animation(reduceMotion ? nil : .easeInOut(duration: 0.25), value: isCleanViewing)
        .allowsHitTesting(!isCleanViewing)
        .accessibilityHidden(isCleanViewing)
        .accessibilityLabel(L10n.text("Back"))
        .onGeometryChange(for: CGRect.self) { geometry in
            geometry.frame(in: .global)
        } action: { frame in
            if morphState.backButtonFrame != frame { morphState.backButtonFrame = frame }
        }
    }
}

/// Select ↔ Edit and Select ↔ Cancel replace their symbol in place; Magic Replace where
/// the system has it.
private struct GalleryTrailingSymbolTransition: ViewModifier {
    func body(content: Content) -> some View {
        if #available(watchOS 11.0, *) {
            content.contentTransition(.symbolEffect(.replace.magic(fallback: .replace.downUp)))
        } else {
            content.contentTransition(.symbolEffect(.replace.downUp))
        }
    }
}
