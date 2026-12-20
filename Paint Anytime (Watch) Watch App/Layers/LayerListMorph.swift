import SwiftUI

/// Native top-bar slot of the layer list's morph. It takes the taps and reports its frame;
/// `LayerListMorphPanel` draws the visible glass over it.
struct LayerListMorphButton: View {
    let state: GalleryMorphState
    let isSelecting: Bool
    var onCancelSelection: () -> Void
    /// False while a layer's settings cover the list.
    var tracksFrame = true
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
        .toolbarSlotFrame(Binding(get: { state.toolbarFrame }, set: { state.toolbarFrame = $0 }),
                          isTracking: tracksFrame)
    }
}

extension View {
    /// Reports where a toolbar slot rests, for a control drawn over the navigation host.
    /// On a push or pop the stack slides the slot with its page, laying it out anew on every
    /// frame (first at the bar's top-leading corner); following that was laggy and ended off
    /// the mark. So only a frame the slot keeps for 150 ms counts, none while `isTracking` is
    /// false (a pushed page parks the list's bar off screen), and none until the slide back
    /// is over. The control slides in itself.
    func toolbarSlotFrame(_ frame: Binding<CGRect?>, isTracking: Bool = true) -> some View {
        modifier(ToolbarSlotFrameReader(frame: frame, isTracking: isTracking))
    }
}

private struct ToolbarSlotFrameReader: ViewModifier {
    @Binding var frame: CGRect?
    let isTracking: Bool
    @State private var measuredFrame: CGRect?
    /// When the list last became the top page. A watch reports the sliding slot only now and
    /// then, so one report can rest 150 ms short of the end; taken as settled, ⋯ and ✓ stopped
    /// beside their place and jumped once the last report came. Nothing counts until the
    /// stack's slide is surely over.
    @State private var trackingSince = Date.distantPast
    private static let transitionDuration: TimeInterval = 0.7

    func body(content: Content) -> some View {
        content
            .onGeometryChange(for: CGRect.self) { geometry in
                geometry.frame(in: .global)
            } action: { newFrame in
                guard !newFrame.isEmpty else { return }
                NSLog("DBGSLOT measured %@ tracking %d", "\(newFrame)", isTracking ? 1 : 0) // DBGSLOT
                measuredFrame = newFrame
            }
            .onChange(of: isTracking) { _, isTracking in
                if isTracking { trackingSince = .now }
            }
            .task(id: TrackedFrame(frame: measuredFrame, isTracking: isTracking)) {
                guard isTracking, let measuredFrame, measuredFrame != frame else { return }
                // The first frame places the control at once.
                if frame != nil {
                    try? await Task.sleep(for: .milliseconds(150))
                    guard !Task.isCancelled else { return }
                    let remaining = trackingSince.addingTimeInterval(Self.transitionDuration)
                        .timeIntervalSinceNow
                    if remaining > 0 {
                        try? await Task.sleep(for: .seconds(remaining))
                        guard !Task.isCancelled else { return }
                    }
                }
                NSLog("DBGSLOT accept %@ (was %@)", "\(measuredFrame)", "\(String(describing: frame))") // DBGSLOT
                frame = measuredFrame
            }
    }

    private struct TrackedFrame: Equatable {
        let frame: CGRect?
        let isTracking: Bool
    }
}

/// The visible ✓ circle of the layer list, drawn over the navigation host at the native
/// slot's resting frame; the slot under it keeps the tap and the VoiceOver label. Glass in a
/// toolbar slot stretches toward the motion while the page slides in, and the symbol does
/// not, so the ✓ looked off-centre; here circle and symbol move as one.
struct LayerListDoneGlass: View {
    let slotFrame: CGRect?
    /// The host's global origin, measured outside the slide-in transition: an offset applied
    /// by the transition moves this view's own global frame too and would cancel itself out.
    var hostOrigin: CGPoint? = nil
    /// As large as the ⋯ circle across the bar.
    static let diameter: CGFloat = GalleryMorphState.buttonDiameter

    var body: some View {
        GeometryReader { geometry in
            if let slotFrame, !slotFrame.isEmpty {
                let origin = hostOrigin ?? geometry.frame(in: .global).origin
                circle
                    .position(x: slotFrame.midX - origin.x, y: slotFrame.midY - origin.y)
            }
        }
        .ignoresSafeArea()
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }

    @ViewBuilder private var circle: some View {
        let symbol = Image(systemName: "checkmark")
            .foregroundStyle(.green)
            // Hidden on the symbol itself: the slot under it is VoiceOver's Done button.
            .accessibilityHidden(true)
            .frame(width: Self.diameter, height: Self.diameter)
        if #available(watchOS 26, *) {
            symbol
                .glassEffect(.regular, in: Circle())
                .environment(\.colorScheme, .dark)
        } else {
            symbol.background(.ultraThinMaterial, in: Circle())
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
    /// Which layers this instance draws. The list's page draws the backdrop, which slides with
    /// the page and stays under the bar; the panel is drawn by the navigation host, outside the
    /// pages, so it stays put while a layer's settings slide away (see `WatchLayersView`).
    var parts: Parts = .all
    /// As in `LayerListDoneGlass`: the host's origin, measured outside the slide-in transition.
    var hostOrigin: CGPoint? = nil
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.layoutDirection) private var layoutDirection
    @AppStorage(NewFeature.storageKey) private var seenNewFeatures = ""

    struct Parts: OptionSet {
        let rawValue: Int
        /// The legacy bar shade and the tap catcher that closes the open panel.
        static let backdrop = Parts(rawValue: 1)
        static let panel = Parts(rawValue: 2)
        static let all: Parts = [.backdrop, .panel]
    }

    private let rowCount: CGFloat = 4
    private var diameter: CGFloat { GalleryMorphState.buttonDiameter }

    var body: some View {
        GeometryReader { geometry in
            let anchor = slotCenter(in: geometry)
            let height = state.isExpanded ? diameter * rowCount : diameter
            ZStack {
                if parts.contains(.backdrop) {
                    legacyBarShade(height: anchor.y + diameter / 2 + 4)
                    if state.isExpanded {
                        // A tap beside the open panel closes it instead of selecting a card.
                        Color.clear
                            .contentShape(Rectangle())
                            .onTapGesture(perform: collapse)
                            .accessibilityHidden(true)
                    }
                }
                if parts.contains(.panel) {
                    panel
                        .position(x: anchor.x, y: anchor.y - diameter / 2 + height / 2)
                }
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
                    // Selection's panel holds new buttons of its own.
                    isNew: NewFeature.anyNew(NewFeature.layerSelectionPanel, in: seenNewFeatures)) {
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
                // Select (with the new buttons of its panel) and Rename inside are new.
                .newFeatureMark(!isSelecting && NewFeature.anyNew(NewFeature.layerSelectionPanel + [.layerRename],
                                                                   in: seenNewFeatures))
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
        let origin = hostOrigin ?? geometry.frame(in: .global).origin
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
