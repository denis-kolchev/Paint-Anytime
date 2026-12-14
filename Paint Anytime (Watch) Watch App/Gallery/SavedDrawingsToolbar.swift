import SwiftUI

/// Gallery toolbar: the photo's morph button, Select / Cancel (the edit morph over a 1:1 photo) and Back.
/// Every displayed value is passed in, so the items refresh with the gallery.
struct SavedDrawingsToolbar: ToolbarContent {
    let tutorial: TutorialSession
    let morphState: GalleryMorphState
    /// The 1:1 photo's top morph: Edit and Rename.
    let editMorphState: GalleryMorphState
    /// The photo's bottom morph button stays in the toolbar outside the tutorial, hidden over
    /// the grid and during zooms. Inserting it on the hand-off to 1:1 and removing it as a zoom
    /// out began rebuilt the native toolbar in those updates, and the top-trailing circle
    /// (Select ↔ pencil) stuttered with it (2026-12-14).
    let hostsMorphButton: Bool
    /// The 1:1 photo is settled and outside the tutorial.
    let showsMorphButton: Bool
    let hostsSelectButton: Bool
    let showsSelectButton: Bool
    let allowsBack: Bool
    let isSelecting: Bool
    let isLoading: Bool
    let isTransitioning: Bool
    let isCleanViewing: Bool
    let reduceMotion: Bool
    let onToggleSelecting: () -> Void
    let onBack: () -> Void

    var body: some ToolbarContent {
        let _ = MenuGalleryTransitionDiagnostics.shared.count("toolbar")
        if hostsMorphButton {
            ToolbarItemGroup(placement: .bottomBar) {
                // Transparent (the glass is `GalleryMorphActions`): only input is switched.
                GalleryMorphToolbarButton(state: morphState, collapsing: editMorphState)
                    .disabled(!showsMorphButton || isCleanViewing || isLoading || isTransitioning)
                    .allowsHitTesting(showsMorphButton && !isCleanViewing)
                    .accessibilityHidden(!showsMorphButton || isCleanViewing || isTransitioning)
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

    /// The native slot only: transparent, it takes taps. Its glass circle and symbol are
    /// `GalleryTrailingCircle`, drawn by the gallery next to the edit morph's own circle.
    /// When the toolbar drew it, the hand-off between the two circles (toolbar host vs.
    /// gallery) landed in different frames: a stutter both ways (device log 2026-12-14).
    private var selectButton: some View {
        Button(action: onToggleSelecting) {
            Image(systemName: "checkmark.circle")
                .opacity(0)
        }
        .disabled(isLoading || isTransitioning || !showsSelectButton)
        .watchToolbarButtonStyle(diameter: GalleryMorphState.toolbarDiameter, hidesNativeChrome: true)
        .allowsHitTesting(showsSelectButton)
        .accessibilityHidden(!showsSelectButton)
        .accessibilityLabel(L10n.text(isSelecting ? "Cancel" : "Select"))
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
            guard !morphState.freezesFrames else { return }
            if morphState.backButtonFrame != frame { morphState.backButtonFrame = frame }
        }
    }
}

/// The visible top-trailing circle over the grid and through every zoom: Select, Cancel, or
/// the edit morph's pencil while a zoom heads to 1:1. Drawn by the gallery at the toolbar
/// slot's frame (`editMorphState.toolbarFrame`, the same slot as the Select button), where
/// `GalleryEditActions` draws its collapsed circle over the settled photo: the two swap in
/// one update of one view tree, with the same glass, size and symbol.
struct GalleryTrailingCircle: View {
    let state: GalleryMorphState
    let canvasOrigin: CGPoint
    let size: CGSize
    let symbol: String
    let tutorial: TutorialSession
    let isSelecting: Bool
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        let _ = MenuGalleryTransitionDiagnostics.shared.count("morph")
        let diameter = GalleryMorphState.buttonDiameter
        // As `GalleryEditActions` places its collapsed circle.
        let anchor = state.toolbarFrame.flatMap { frame -> CGPoint? in
            guard !frame.isEmpty else { return nil }
            return CGPoint(x: frame.midX - canvasOrigin.x, y: frame.midY - canvasOrigin.y)
        } ?? CGPoint(x: size.width - 30, y: 26)
        // A plain crossfade between the old and new symbol (user's choice, 2026-12-14): Magic
        // Replace morphed the shapes frame by frame and looked jerky whenever the zoom's
        // first frames ran late; a fade only blends two finished images.
        ZStack {
            Image(systemName: symbol)
                .font(.system(size: 17, weight: .semibold))
                .id(symbol)
                .transition(.opacity)
        }
        .foregroundStyle(.primary)
        .animation(reduceMotion ? nil : .easeInOut(duration: 0.25), value: symbol)
        .frame(width: diameter, height: diameter)
            .modifier(GalleryMorphGlass())
            .tutorialHint(tutorial, steps: [.startSelection], isSuggested: !isSelecting)
            .position(anchor)
            .allowsHitTesting(false)
            .accessibilityHidden(true)
    }
}

