import SwiftUI

/// Native top-bar slot of the layer list's morph. It takes the taps and reports its frame;
/// `LayerListMorphPanel` draws the visible glass over it.
struct LayerListMorphButton: View {
    let state: GalleryMorphState
    let isSelecting: Bool
    var onCancelSelection: () -> Void
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private var label: String {
        if isSelecting { return "Cancel" }
        return state.isExpanded ? "Close" : "More"
    }

    var body: some View {
        Button {
            if isSelecting {
                onCancelSelection()
            } else {
                withAnimation(reduceMotion ? nil : .spring(response: 0.35, dampingFraction: 0.8)) {
                    state.isExpanded.toggle()
                }
            }
        } label: {
            Image(systemName: "ellipsis")
                .frame(width: 18, height: 18)
                .opacity(0)
        }
        .watchToolbarButtonStyle(diameter: GalleryMorphState.toolbarDiameter, hidesNativeChrome: true)
        .accessibilityLabel(L10n.text(label))
        .onGeometryChange(for: CGRect.self) { geometry in
            geometry.frame(in: .global)
        } action: { frame in
            if !frame.isEmpty, state.toolbarFrame != frame { state.toolbarFrame = frame }
        }
    }
}

/// The leading circle of the layer list grows down into a column: Close, Select, Add layer, Rename.
/// In selection mode it stays a circle with the cross that ends the selection.
struct LayerListMorphPanel: View {
    let state: GalleryMorphState
    let isSelecting: Bool
    /// The drawing layer, outlined in the list; Rename applies to it.
    let selectedLayerName: String
    var onSelect: () -> Void
    var onAdd: () -> Void
    var onRename: (String) -> Void
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.layoutDirection) private var layoutDirection
    @AppStorage(NewFeature.storageKey) private var seenNewFeatures = ""

    private let rowCount: CGFloat = 4
    private var diameter: CGFloat { GalleryMorphState.buttonDiameter }

    var body: some View {
        GeometryReader { geometry in
            let anchor = slotCenter(in: geometry)
            let height = state.isExpanded ? diameter * rowCount : diameter
            ZStack {
                legacyBarShade(height: anchor.y + diameter / 2 + 4)
                if state.isExpanded {
                    // A tap beside the open panel closes it instead of selecting a card.
                    Color.clear
                        .contentShape(Rectangle())
                        .onTapGesture(perform: collapse)
                        .accessibilityHidden(true)
                }
                panel
                    .position(x: anchor.x, y: anchor.y - diameter / 2 + height / 2)
            }
        }
        .ignoresSafeArea()
    }

    private var panel: some View {
        CanvasMorphContent(isExpanded: state.isExpanded) {
            VStack(spacing: 0) {
                // The native toolbar slot lies over this row and carries its VoiceOver label.
                row("xmark", label: "Close", action: collapse)
                    .accessibilityHidden(true)
                row("checkmark.circle", label: "Select",
                    isNew: NewFeature.layerSelection.isNew(in: seenNewFeatures)) {
                    NewFeature.layerSelection.markSeen()
                    collapse()
                    onSelect()
                }
                row("plus", label: "Add layer") {
                    collapse()
                    onAdd()
                }
                // Opens the system text input directly. It cannot be prefilled, so the
                // current name is the prompt; cancelling keeps it.
                TextFieldLink(prompt: Text(verbatim: selectedLayerName)) {
                    icon("character.cursor.ibeam")
                        .newFeatureMark(NewFeature.layerRename.isNew(in: seenNewFeatures))
                } onSubmit: { name in
                    NewFeature.layerRename.markSeen()
                    collapse()
                    onRename(name)
                }
                .marksNewFeatureSeen(.layerRename)
                .accessibilityLabel(L10n.text("Rename") + ": " + selectedLayerName)
            }
        } collapsed: {
            icon(isSelecting ? "xmark" : "ellipsis")
                .contentTransition(.symbolEffect(.replace))
                // Select and Rename inside are new.
                .newFeatureMark(!isSelecting && NewFeature.anyNew([.layerSelection, .layerRename], in: seenNewFeatures))
                .allowsHitTesting(false)
                .accessibilityHidden(true)
        }
        .frame(width: diameter)
        .buttonStyle(CanvasMorphButtonStyle())
        .modifier(CanvasMorphGlass(isInteractive: false))
    }

    private func row(_ symbol: String, label: String, isNew: Bool = false,
                     action: @escaping () -> Void) -> some View {
        Button(action: action) { icon(symbol).newFeatureMark(isNew) }
            .accessibilityLabel(L10n.text(label))
            .accessibilityValue(isNew ? L10n.text("New") : "")
    }

    private func icon(_ symbol: String) -> some View {
        Image(systemName: symbol)
            .font(.system(size: 17, weight: .semibold))
            .frame(width: diameter, height: diameter)
            .contentShape(Rectangle())
    }

    private func collapse() {
        withAnimation(reduceMotion ? nil : .spring(response: 0.35, dampingFraction: 0.8)) {
            state.isExpanded = false
        }
    }

    private func slotCenter(in geometry: GeometryProxy) -> CGPoint {
        let fallback = MorphPanelGeometry(size: geometry.size, layoutDirection: layoutDirection)
        guard let frame = state.toolbarFrame else {
            return CGPoint(x: fallback.leadingX, y: fallback.top + diameter / 2)
        }
        let origin = geometry.frame(in: .global).origin
        return CGPoint(x: frame.midX - origin.x, y: frame.midY - origin.y)
    }

    /// Stands in for the bar material that `LayerListBarBackground` hides.
    @ViewBuilder private func legacyBarShade(height: CGFloat) -> some View {
        if #available(watchOS 26, *) {
            EmptyView()
        } else {
            LinearGradient(colors: [.black, .black.opacity(0.8), .clear], startPoint: .top, endPoint: .bottom)
                .frame(height: max(0, height))
                .frame(maxHeight: .infinity, alignment: .top)
                .allowsHitTesting(false)
                .accessibilityHidden(true)
        }
    }
}

/// watchOS 10 and 11 draw the bar's material over the list's overlays, which would blur the morph.
struct LayerListBarBackground: ViewModifier {
    let hostsMorph: Bool

    @ViewBuilder
    func body(content: Content) -> some View {
        if #available(watchOS 26, *) {
            content
        } else {
            content.toolbarBackground(hostsMorph ? .hidden : .automatic, for: .navigationBar)
        }
    }
}
