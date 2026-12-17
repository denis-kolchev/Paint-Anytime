import SwiftUI

/// The 1:1 photo's top-trailing morph: Edit drawing and Rename in one vertical panel.
/// Like the bottom actions, the visible glass is drawn here while a transparent native
/// toolbar button (`GalleryMorphToolbarButton` in the top bar) handles taps on the
/// collapsed circle and on the close row drawn under it.
struct GalleryEditActions: View {
    let state: GalleryMorphState
    let canvasOrigin: CGPoint
    let size: CGSize
    /// The photo's name, if the user gave it one.
    let photoTitle: String?
    var onEdit: () -> Void
    var onRename: (String) -> Void
    /// Off in the tutorial, which keeps its own hints.
    var showsNewFeatures = true
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @AppStorage(NewFeature.storageKey) private var seenNewFeatures = ""

    private var renameIsNew: Bool {
        showsNewFeatures && NewFeature.photoRename.isNew(in: seenNewFeatures)
    }

    private static let rowCount: CGFloat = 3
    /// The collapsed circle's symbol; the toolbar's Select circle morphs into it.
    static let collapsedSymbol = "pencil"

    private var isExpanded: Bool {
        get { state.isExpanded }
        nonmutating set { state.isExpanded = newValue }
    }

    var body: some View {
        let diameter = GalleryMorphState.buttonDiameter
        let anchor = state.toolbarFrame.flatMap { frame -> CGPoint? in
            guard !frame.isEmpty else { return nil }
            return CGPoint(x: frame.midX - canvasOrigin.x, y: frame.midY - canvasOrigin.y)
        } ?? CGPoint(x: size.width - 30, y: 26)
        // The panel grows down from the collapsed circle, as the canvas's drawing morph does.
        let top = anchor.y - diameter / 2
        let height = isExpanded ? diameter * Self.rowCount : diameter
        actions(diameter: diameter)
            .position(x: anchor.x, y: top + height / 2)
    }

    private func toggle() {
        withAnimation(reduceMotion ? nil : .spring(response: 0.35, dampingFraction: 0.8)) {
            isExpanded.toggle()
        }
    }

    private func collapse() {
        withAnimation(reduceMotion ? nil : .spring(response: 0.35, dampingFraction: 0.8)) {
            isExpanded = false
        }
    }

    private func actions(diameter: CGFloat) -> some View {
        CanvasMorphContent(isExpanded: isExpanded) {
            VStack(spacing: 0) {
                // Under the native slot, which closes the panel; kept for its glass row.
                Button(action: toggle) { icon("xmark", height: diameter) }
                    .accessibilityHidden(true)

                // A brush, not the collapsed circle's pencil: this row continues the drawing.
                Button { collapse(); onEdit() } label: { icon("paintbrush.pointed", height: diameter) }
                    .accessibilityLabel(L10n.text("Edit drawing"))

                // Opens the system text input, which cannot be prefilled: the current name is its prompt.
                TextFieldLink(prompt: Text(verbatim: photoTitle ?? L10n.text("Rename"))) {
                    icon("character.cursor.ibeam", height: diameter)
                        .newFeatureMark(renameIsNew)
                } onSubmit: { name in
                    NewFeature.photoRename.markSeen()
                    collapse()
                    onRename(name)
                }
                .marksNewFeatureSeen(.photoRename)
                .buttonStyle(.plain)
                .accessibilityLabel(L10n.text("Rename"))
                .accessibilityValue(photoTitle ?? "")
            }
        } collapsed: {
            Button(action: toggle) {
                icon(Self.collapsedSymbol, height: diameter)
                    // Rename inside is new.
                    .newFeatureMark(renameIsNew)
            }
            .accessibilityHidden(true)
        }
        .frame(width: diameter)
        .buttonStyle(.plain)
        .foregroundStyle(.primary)
        .modifier(GalleryMorphGlass())
    }

    private func icon(_ symbol: String, height: CGFloat) -> some View {
        Image(systemName: symbol)
            .font(.system(size: 17, weight: .semibold))
            .frame(maxWidth: .infinity)
            .frame(height: height)
            .contentShape(Rectangle())
    }
}
