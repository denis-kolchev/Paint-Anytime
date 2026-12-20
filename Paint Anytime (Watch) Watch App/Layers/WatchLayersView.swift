import SwiftUI
import Combine
import WatchKit

struct WatchLayersView: View {
    @ObservedObject var controller: CanvasController
    let canvasSize: CGSize
    @ObservedObject var tutorial: TutorialSession = .inactive
    /// The tutorial hosts this list in its own navigation stack and pages.
    var embedsNavigation = true
    /// The tutorial installs + in its own toolbar beside Back, so both arrive with the page
    /// instead of + flying into place inside the page's crossfade.
    var showsAddButton = true
    /// The tutorial sets the title outside the page's crossfade: set here, the navigation bar
    /// laid out under that animation, and the title, clock and buttons flew into place.
    var showsTitle = true
    var onEditLayer: ((UUID) -> Void)? = nil
    @Environment(\.tutorialHintReservedHeight) private var tutorialHintReservedHeight
    private let rowSpacing: CGFloat = 4
    // Selection mode, as in the gallery: cards toggle membership for the bottom panel's actions.
    @State private var isSelecting = false
    @State private var selectedLayerIDs: Set<UUID> = []
    @State private var confirmsSelectionDeletion = false
    /// The tutorial hosts its own +, and has no selection lesson.
    private var showsActions: Bool { showsAddButton && !tutorial.isActive }
    /// The bottom panel acts on the selected layers, so it exists only in selection mode.
    private var bottomPanelInset: CGFloat { isSelecting ? GalleryMorphState.buttonDiameter + 12 : 0 }
    @State private var morphState = GalleryMorphState()
    /// The native ✓ slot's frame, where `LayerListDoneGlass` draws the visible circle.
    @State private var doneSlotFrame: CGRect?
    @State private var editingLayer: UUID?
    @State private var pendingLayerDeletion: UUID?
    @State private var showsPaperEditor = false
    @GestureState private var isTouchingLayers = false
    @State private var pendingLayerHold: UUID?
    @State private var touchStart: CGPoint?
    @State private var touchLocation: CGPoint?
    @State private var fingerScrollStart: CGFloat = 0
    @State private var isFingerScrolling = false
    @State private var fingerScrollRequest: LayerFingerScrollRequest?
    @State private var scrollContentOffset: CGFloat?
    @State private var contentFrame: CGRect = .zero
    @State private var contentID = UUID()
    private var isReordering: Bool { draggedLayer != nil }
    @State private var draggedLayer: UUID?
    @State private var selectionBlockedUntil = Date.distantPast
    @State private var reorderTarget: UUID?
    @State private var dragOffset: CGFloat = 0
    @State private var dragLocationY: CGFloat?
    @State private var dragGrabOffset: CGFloat = 0
    @State private var canvasRowID = UUID()
    @State private var autoScrollRequest: CGFloat = 0
    @State private var heldEdge: Int?
    @State private var edgeEnteredAt: Date?
    @State private var lastScrollTick: Date?
    private let scrollClock = Timer.publish(every: 1.0 / 30, on: .main, in: .common).autoconnect()
    @State private var scrollViewport: CGRect = .zero
    @State private var rowFrames: [UUID: CGRect] = [:]
    /// A sideways swipe on a card toggles its clipping mask: right clips it to the
    /// layer below (the card slides into the indent), left releases it.
    @State private var isSwipingClip = false
    /// The card the swipe offset applies to; kept after release so it springs back.
    @State private var swipedLayer: UUID?
    @State private var swipeOffset: CGFloat = 0
    @State private var swipeArmed = false
    /// The layer-order lesson shows which card to hold: it presses in, waits, and lets go.
    @State private var grabHintScale: CGFloat = 1
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.dismiss) private var dismiss
    @Environment(\.layoutDirection) private var layoutDirection

    private var previewAspectRatio: CGFloat {
        canvasSize.width > 0 && canvasSize.height > 0
            ? canvasSize.width / canvasSize.height : 200.0 / 240.0
    }

    var body: some View {
        if embedsNavigation {
            NavigationStack { layerList }
                // Outside the pages: drawn in a page, ⋯ slid with the page on top of its slot's
                // own slide, and jumped. Here ⋯ and ✓ rest at their slots and slide in from the
                // leading side as the list returns, like the native items, in one animation.
                .overlay {
                    GeometryReader { host in
                        let origin = host.frame(in: .global).origin
                        ZStack {
                            if showsActions && showsListPage {
                                if drawsDoneOverHost {
                                    LayerListDoneGlass(slotFrame: doneSlotFrame, hostOrigin: origin)
                                        .transition(barItemTransition)
                                }
                                morphPanel(parts: .panel, hostOrigin: origin)
                                    // Collapsed, the native slot under it takes the tap.
                                    .allowsHitTesting(morphState.isExpanded)
                                    .transition(barItemTransition)
                            }
                        }
                        .animation(reduceMotion ? .easeInOut(duration: 0.2) : .easeOut(duration: 0.35),
                                   value: showsListPage)
                    }
                    .ignoresSafeArea()
                }
        } else {
            layerList
        }
    }

    private var layerList: some View {
        ScrollViewReader { proxy in
            ScrollView {
                VStack(spacing: rowSpacing) {
                    ForEach(Array(controller.document.layers.reversed())) { layer in
                        ZStack {
                            layerRow(layer)
                                .offset(y: rowOffset(layer.id))
                                .animation(
                                    layer.id == draggedLayer || reduceMotion ? nil : .easeInOut(duration: 0.18),
                                    value: reorderTarget
                                )
                                .scaleEffect(draggedLayer == layer.id && !reduceMotion ? 1.04
                                             : grabHintLayer == layer.id ? grabHintScale : 1)
                        }
                            // Scroll targets and measurements must use the stationary slot.
                            .id(layer.id)
                            // Measure the layout slot, outside the visual drag/preview transforms.
                            .background {
                                GeometryReader { geometry in
                                    Color.clear.preference(key: LayerRowFrames.self,
                                        value: [layer.id: geometry.frame(in: .global)])
                                }
                            }
                            .zIndex(draggedLayer == layer.id ? 1 : 0)
                    }
                    LayerCard(title: L10n.text("Canvas"), canvasSize: canvasSize,
                              onSelect: nil,
                              onEdit: { if !tutorial.isActive && !isSelecting { showsPaperEditor = true } }) {
                        CanvasBackgroundPreview(color: controller.document.effectiveBackgroundColor)
                            .aspectRatio(previewAspectRatio, contentMode: .fit)
                    }
                    // The paper is not a layer: it cannot be selected, merged or deleted.
                    .opacity(isSelecting ? 0.45 : 1)
                    .allowsHitTesting(!isSelecting)
                    .id(canvasRowID)
                    .background {
                        GeometryReader { geometry in
                            Color.clear.preference(key: LayerRowFrames.self,
                                value: [canvasRowID: geometry.frame(in: .global)])
                        }
                    }
                }
                .padding(.horizontal, 6)
                .padding(.top, 8)
                // Keep the last card scrollable above the tutorial's lesson card.
                .padding(.bottom, tutorial.isActive ? tutorialHintReservedHeight + 8 : 8 + bottomPanelInset)
                .id(contentID)
                .background {
                    GeometryReader { geometry in
                        Color.clear.preference(key: LayerContentFrame.self,
                                               value: geometry.frame(in: .global))
                    }
                }
            }
            .onPreferenceChange(LayerContentFrame.self) { contentFrame = $0 }
            .scrollDisabled(isReordering || isSwipingClip)
            // One touch observer handles scrolling and held-layer movement
            // across the whole list, including card buttons and empty space.
            .simultaneousGesture(layerListGesture)
            .task(id: pendingLayerHold) {
                guard let id = pendingLayerHold else { return }
                do { try await Task.sleep(for: .milliseconds(450)) } catch { return }
                guard !Task.isCancelled, isTouchingLayers,
                      pendingLayerHold == id, let location = touchLocation,
                      let frame = rowFrames[id] else { return }
                var transaction = Transaction(animation: nil)
                transaction.disablesAnimations = true
                withTransaction(transaction) {
                    controller.selectLayer(id)
                    selectionBlockedUntil = .distantFuture
                    draggedLayer = id
                    dragGrabOffset = location.y - frame.midY
                    dragLocationY = location.y
                }
            }
            .onGeometryChange(for: CGRect.self) { geometry in
                let frame = geometry.frame(in: .global)
                return CGRect(x: frame.minX, y: frame.minY + geometry.safeAreaInsets.top,
                              width: frame.width,
                              height: max(0, frame.height
                                  - geometry.safeAreaInsets.top - geometry.safeAreaInsets.bottom))
            } action: { scrollViewport = $0 }
            .onPreferenceChange(LayerRowFrames.self) {
                rowFrames = $0
                updateDragPosition()
            }
            .modifier(LayerScrollPositionModifier(request: autoScrollRequest,
                                                   fingerRequest: fingerScrollRequest,
                                                   currentOffset: $scrollContentOffset))
            .onChange(of: fingerScrollRequest) { _, request in
                // Older watchOS can align the entire content to an arbitrary
                // anchor, which also gives continuous finger scrolling.
                if #available(watchOS 11.0, *) { return }
                guard let request else { return }
                let maximum = max(0, contentFrame.height - scrollViewport.height)
                guard maximum > 0 else { return }
                let fraction = min(1, max(0, request.offset / maximum))
                withAnimation(request.animated && !reduceMotion ? .easeOut(duration: 0.25) : nil) {
                    proxy.scrollTo(contentID, anchor: UnitPoint(x: 0.5, y: fraction))
                }
            }
            .onReceive(scrollClock) { now in
                guard let velocity = autoScrollVelocity else {
                    heldEdge = nil
                    edgeEnteredAt = nil
                    lastScrollTick = nil
                    return
                }
                let direction = velocity < 0 ? -1 : 1
                if heldEdge != direction {
                    heldEdge = direction
                    edgeEnteredAt = now
                    lastScrollTick = nil
                    return
                }
                guard let edgeEnteredAt, now.timeIntervalSince(edgeEnteredAt) >= 0.45 else { return }
                if #available(watchOS 11.0, *) {
                    let elapsed = min(0.1, now.timeIntervalSince(lastScrollTick ?? now.addingTimeInterval(-1.0 / 30)))
                    autoScrollRequest += velocity * CGFloat(elapsed)
                    lastScrollTick = now
                } else {
                    // Older watches scroll by rows; vary the interval with the same speed curve.
                    let rowHeight = draggedLayer.flatMap { rowFrames[$0]?.height } ?? 60
                    let interval = Double((rowHeight + rowSpacing) / abs(velocity))
                    guard now.timeIntervalSince(lastScrollTick ?? .distantPast) >= interval else { return }
                    scrollDuringDrag(direction: direction, proxy: proxy)
                    lastScrollTick = now
                }
            }
        }
        .onChange(of: isTouchingLayers) { _, active in
            if !active {
                if draggedLayer != nil {
                    selectionBlockedUntil = Date().addingTimeInterval(0.2)
                }
                resetDrag()
            }
        }
        .overlay {
            // Low on the screen like the lasso's panel (`MorphControls`): its center sits
            // 30 pt above the screen's bottom edge, outside the safe area.
            ZStack(alignment: .bottom) {
                Color.clear
                if isSelecting {
                    LayerSelectionActions(
                        selectedCount: selectedLayerIDs.count,
                        layerCount: controller.document.layers.count,
                        hidesLayers: selectedLayersHaveVisible,
                        canClip: !selectedClippableIDs.isEmpty,
                        releasesClipping: selectedLayersAllClipped,
                        onToggleVisibility: toggleSelectedVisibility,
                        onToggleClipping: toggleSelectedClipping,
                        onDuplicate: {
                            controller.duplicateLayers(selectedLayerIDs)
                            setSelecting(false)
                        },
                        onMerge: mergeSelectedLayers,
                        onDelete: { confirmsSelectionDeletion = true })
                        .padding(.bottom, 30 - GalleryMorphState.buttonDiameter / 2)
                        .transition(reduceMotion ? .opacity : .scale(scale: 0.6).combined(with: .opacity))
                }
            }
            .ignoresSafeArea(edges: .bottom)
        }
        .overlay {
            if showsActions {
                morphPanel(parts: embedsNavigation ? .backdrop : .all)
            }
        }
        .modifier(LayerListBarBackground(hostsMorph: showsActions))
        .onChange(of: controller.document.layers.map(\.id)) { _, ids in
            selectedLayerIDs.formIntersection(ids)
        }
        .onDisappear {
            resetDrag()
        }
        .task(id: grabHintLayer) { await runGrabHint() }
        .layersNavigationTitle(showsTitle)
        .toolbar {
            if showsActions {
                // ⋯ on the leading side and ✓ on the trailing one, as in the app's other menus.
                // Taking the cancellation slot also keeps watchOS from inserting its own ✕.
                ToolbarItem(placement: .cancellationAction) {
                    LayerListMorphButton(state: morphState, isSelecting: isSelecting,
                                         onCancelSelection: { setSelecting(false) },
                                         tracksFrame: showsListPage)
                }
                ToolbarItem(placement: .confirmationAction) {
                    // Layer edits apply as they are made, so ✓ only leaves the list.
                    Button { dismiss() } label: {
                        Image(systemName: "checkmark").foregroundStyle(.green)
                            .opacity(drawsDoneOverHost ? 0 : 1)
                    }
                    .watchToolbarButtonStyle(hidesNativeChrome: drawsDoneOverHost)
                    .accessibilityLabel(L10n.text("Done"))
                    .toolbarSlotFrame($doneSlotFrame, isTracking: showsListPage)
                }
            }
        }
        .navigationDestination(isPresented: Binding(
            get: { editingLayer != nil }, set: { if !$0 { editingLayer = nil } }
        )) {
            if let id = editingLayer {
                LayerSettingsView(controller: controller, layerID: id, canvasSize: canvasSize)
            }
        }
        .fullScreenCover(isPresented: Binding(
            get: { pendingLayerDeletion != nil },
            set: { if !$0 { pendingLayerDeletion = nil } }
        )) {
            DestructiveConfirmationView(title: L10n.text("Delete this layer?"), confirmTitle: L10n.text("Delete")) {
                pendingLayerDeletion = nil
            } onConfirm: {
                if let id = pendingLayerDeletion { controller.deleteLayer(id) }
                pendingLayerDeletion = nil
            }
        }
        .fullScreenCover(isPresented: $confirmsSelectionDeletion) {
            DestructiveConfirmationView(
                title: L10n.text(selectedLayerIDs.count == 1 ? "Delete this layer?" : "Delete the selected layers?"),
                confirmTitle: L10n.text("Delete")) {
                confirmsSelectionDeletion = false
            } onConfirm: {
                controller.deleteLayers(selectedLayerIDs)
                confirmsSelectionDeletion = false
                setSelecting(false)
            }
        }
        .navigationDestination(isPresented: $showsPaperEditor) {
            LayerSettingsView(controller: controller, layerID: nil, canvasSize: canvasSize)
        }
    }

    /// From watchOS 26 the bar's glass stretches while its page slides, so the visible ✓ is
    /// drawn over the host (`LayerListDoneGlass`); earlier systems keep the toolbar's circle.
    private var drawsDoneOverHost: Bool {
        guard embedsNavigation else { return false }
        if #available(watchOS 26, *) { return true }
        return false
    }

    /// The native bar items travel about 25 pt toward the trailing side as the list returns
    /// and back as a page covers it; ⋯ and ✓ over the host do the same while fading.
    private var barItemTransition: AnyTransition {
        guard !reduceMotion else { return .opacity }
        return .offset(x: layoutDirection == .rightToLeft ? 25 : -25).combined(with: .opacity)
    }

    /// The list is the stack's visible page: no layer's or the paper's settings are pushed.
    private var showsListPage: Bool { editingLayer == nil && !showsPaperEditor }

    private func morphPanel(parts: LayerListMorphPanel.Parts, hostOrigin: CGPoint? = nil) -> some View {
        LayerListMorphPanel(state: morphState, isSelecting: isSelecting,
                            selectedLayerName: controller.selectedLayer.displayName,
                            onSelect: { setSelecting(true) },
                            onAdd: { controller.addLayer() },
                            onRename: renameSelectedLayer,
                            parts: parts, hostOrigin: hostOrigin)
    }

    /// The new layer while the lesson asks to hold it and nothing touches the list.
    private var grabHintLayer: UUID? {
        tutorial.isActive && tutorial.step == .moveLayerDown && tutorial.acceptsActions
            && draggedLayer == nil && !isTouchingLayers ? controller.selectedLayer.id : nil
    }

    /// Pressed as if grabbed, held for a moment, then released, until the user holds it.
    @MainActor private func runGrabHint() async {
        withAnimation(.easeOut(duration: 0.15)) { grabHintScale = 1 }
        guard grabHintLayer != nil, !reduceMotion else { return }
        do {
            try await Task.sleep(for: .milliseconds(700))
            while !Task.isCancelled {
                withAnimation(.easeInOut(duration: 0.22)) { grabHintScale = 0.93 }
                try await Task.sleep(for: .milliseconds(650))
                withAnimation(.spring(duration: 0.4, bounce: 0.35)) { grabHintScale = 1 }
                try await Task.sleep(for: .milliseconds(1400))
            }
        } catch {}
    }

    private func layerRow(_ layer: CanvasLayer) -> some View {
        LayerCard(title: layer.displayName, canvasSize: canvasSize, onSelect: {
            guard draggedLayer == nil, !isReordering, !tutorial.isActive,
                  Date() >= selectionBlockedUntil else { return }
            if isSelecting { toggleSelection(layer.id) } else { controller.selectLayer(layer.id) }
        }, onEdit: {
            guard draggedLayer == nil, !isReordering, tutorial.permits([.openLayerSettings]),
                  Date() >= selectionBlockedUntil else { return }
            if isSelecting { toggleSelection(layer.id); return }
            if let onEditLayer { onEditLayer(layer.id) } else { editingLayer = layer.id }
        }, tutorial: controller.selectedLayer.id == layer.id ? tutorial : .inactive,
           isMember: isSelecting ? selectedLayerIDs.contains(layer.id) : nil) {
            // Hidden layers are dimmed, so hiding from selection mode shows at once.
            LayerThumbnail(layer: layer, canvasSize: canvasSize)
                .opacity(layer.isVisible ? 1 : 0.35)
        }
        .accessibilityAddTraits(isHighlighted(layer.id) ? [.isSelected] : [])
        .accessibilityAction(named: Text(L10n.text("Move up"))) { move(layer.id, up: true) }
        .accessibilityAction(named: Text(L10n.text("Move down"))) { move(layer.id, up: false) }
        .accessibilityActions {
            if controller.document.layers.count > 1 && !tutorial.isActive {
                Button(L10n.text("Delete")) { pendingLayerDeletion = layer.id }
            }
            if canClip(layer.id) {
                Button(L10n.text("Clipping mask")) { toggleClipping(layer.id) }
            }
        }
        .overlay {
            RoundedRectangle(cornerRadius: 10)
                .strokeBorder(isHighlighted(layer.id) ? Color.accentColor : .clear, lineWidth: 2)
                .transaction { $0.disablesAnimations = true }
                .allowsHitTesting(false)
        }
        .sensoryFeedback(.selection, trigger: draggedLayer) { oldValue, newValue in
            newValue == layer.id && oldValue != newValue
        }
        // Only the card follows the finger; the indent and the arrow stay in the slot.
        .offset(x: swipedLayer == layer.id ? swipeOffset : 0)
        // Clipped layers are indented under their base with the arrow, as in Photoshop.
        .padding(.leading, isClipped(layer.id) ? clippedIndent : 0)
        .background(alignment: .leading) {
            let opacity = clippingIconOpacity(layer.id)
            if opacity > 0 {
                LayerClippingIcon()
                    .font(.system(size: 11, weight: .bold))
                    .foregroundStyle(swipedLayer == layer.id && swipeArmed && !isClipped(layer.id)
                                     ? Color.accentColor : .secondary)
                    .frame(width: clippedIndent)
                    .opacity(opacity)
                    .accessibilityHidden(true)
            }
        }
        .accessibilityValue(isClipped(layer.id) ? L10n.text("Clipping mask") : "")
    }

    private let clippedIndent: CGFloat = 14
    /// "Чуть" смахнуть: a short swipe is enough, the rest of the travel resists.
    private let clipSwipeThreshold: CGFloat = 22

    private func isClipped(_ id: UUID) -> Bool {
        controller.document.layers.firstIndex { $0.id == id }.map { controller.document.isClipped(at: $0) } ?? false
    }

    /// A clipping mask needs a layer below; the tutorial and selection mode keep layers as they are.
    private func canClip(_ id: UUID) -> Bool {
        guard !isSelecting, !tutorial.isActive,
              let index = controller.document.layers.firstIndex(where: { $0.id == id }) else { return false }
        return index > 0
    }

    private func toggleClipping(_ id: UUID) {
        guard canClip(id) else { return }
        let clips = !isClipped(id)
        controller.updateLayer(id) { $0.clipsToLayerBelow = clips }
        NewFeature.clippingMask.markSeen()
    }

    /// The arrow fades in as an unclipped card uncovers the indent, and out as a clipped one leaves it.
    private func clippingIconOpacity(_ id: UUID) -> Double {
        let clipped = isClipped(id)
        guard swipedLayer == id, swipeOffset != 0 else { return clipped ? 1 : 0 }
        let progress = Double(min(1, abs(swipeOffset) / clipSwipeThreshold))
        if clipped { return swipeOffset < 0 ? 1 - progress : 1 }
        return swipeOffset > 0 ? progress : 0
    }

    /// Follows the finger toward the allowed side up to the threshold, then resists;
    /// the other side (or a layer that cannot clip) only gives a little.
    private func updateClipSwipe(_ id: UUID, translation: CGFloat) {
        let allowed = canClip(id)
        let direction: CGFloat = isClipped(id) ? -1 : 1
        let toward = translation * direction
        func resist(_ distance: CGFloat) -> CGFloat { min(10, distance * 0.25) }
        let travel: CGFloat
        if allowed && toward > 0 {
            travel = min(toward, clipSwipeThreshold) + resist(max(0, toward - clipSwipeThreshold))
        } else {
            travel = toward > 0 ? resist(toward) : -resist(-toward)
        }
        swipeOffset = travel * direction
        let armed = allowed && toward >= clipSwipeThreshold
        if armed != swipeArmed {
            swipeArmed = armed
            if armed { WKInterfaceDevice.current().play(.click) }
        }
    }

    private var layerListGesture: some Gesture {
        DragGesture(minimumDistance: 0, coordinateSpace: .global)
            .updating($isTouchingLayers) { _, state, _ in state = true }
            .onChanged { drag in
                if touchStart == nil {
                    touchStart = drag.startLocation
                    fingerScrollStart = max(0, scrollContentOffset
                        ?? (scrollViewport.minY - contentFrame.minY))
                    let touchedLayer = rowFrames.first { id, frame in
                        id != canvasRowID && frame.contains(drag.startLocation)
                    }?.key
                    pendingLayerHold = touchedLayer.flatMap { canMove($0) ? $0 : nil }
                }
                touchLocation = drag.location
                if draggedLayer != nil {
                    dragLocationY = drag.location.y
                    updateDragPosition()
                } else if isSwipingClip, let id = swipedLayer {
                    updateClipSwipe(id, translation: drag.translation.width)
                } else if !isFingerScrolling, hypot(drag.translation.width, drag.translation.height) > 8,
                          abs(drag.translation.width) > abs(drag.translation.height) * 1.3,
                          let id = clipSwipeCandidate(at: drag.startLocation) {
                    // A mostly sideways start on a card swipes it instead of scrolling the list.
                    pendingLayerHold = nil
                    selectionBlockedUntil = .distantFuture
                    var transaction = Transaction(animation: nil)
                    transaction.disablesAnimations = true
                    withTransaction(transaction) {
                        isSwipingClip = true
                        swipedLayer = id
                        swipeArmed = false
                        updateClipSwipe(id, translation: drag.translation.width)
                    }
                } else if isFingerScrolling || hypot(drag.translation.width, drag.translation.height) > 8 {
                    pendingLayerHold = nil
                    isFingerScrolling = true
                    selectionBlockedUntil = Date().addingTimeInterval(0.2)
                    // This recognizer may own the pan on watchOS. Drive the offset
                    // ourselves instead of waiting for a second scroll recognizer.
                    // An absolute target avoids adding native and custom deltas twice.
                    fingerScrollRequest = LayerFingerScrollRequest(
                        offset: fingerScrollStart - drag.translation.height)
                }
            }
            .onEnded { drag in
                defer { resetDrag() }
                if isSwipingClip, let id = swipedLayer {
                    updateClipSwipe(id, translation: drag.translation.width)
                    let commits = swipeArmed
                    // The flag and the spring-back share one animation, so the card
                    // settles straight into (or out of) the clipped indent.
                    withAnimation(reduceMotion ? nil : .snappy(duration: 0.25)) {
                        if commits { toggleClipping(id) }
                        swipeOffset = 0
                    }
                    return
                }
                if isFingerScrolling {
                    selectionBlockedUntil = Date().addingTimeInterval(0.2)
                    fingerScrollRequest = LayerFingerScrollRequest(
                        offset: fingerScrollStart - drag.predictedEndTranslation.height,
                        animated: !reduceMotion)
                    return
                }
                guard let id = draggedLayer else { return }
                selectionBlockedUntil = Date().addingTimeInterval(0.2)
                dragLocationY = drag.location.y
                updateDragPosition()
                guard let target = reorderTarget else { return }
                controller.moveLayer(id, to: target)
                tutorial.movedLayer(id, in: controller.document)
            }
    }

    // Card bounds activate scrolling; the finger's distance to the physical screen
    // edge controls speed. The viewport ends before the screen's safe-area margins.
    private var autoScrollVelocity: CGFloat? {
        guard let draggedLayer, let dragLocationY,
              let origin = rowFrames[draggedLayer], scrollViewport.height > 0 else { return nil }
        let edgeZone = min(origin.height / 2 + 20, scrollViewport.height / 2)
        let center = dragLocationY - dragGrabOffset
        let topDistance = center - scrollViewport.minY
        let bottomDistance = scrollViewport.maxY - center
        let screen = WKInterfaceDevice.current().screenBounds
        let direction: CGFloat
        let proximity: CGFloat
        if topDistance < edgeZone, topDistance <= bottomDistance {
            direction = -1
            let entryY = scrollViewport.minY + edgeZone + dragGrabOffset
            proximity = (entryY - dragLocationY) / max(1, entryY - screen.minY)
        } else if bottomDistance < edgeZone {
            direction = 1
            let entryY = scrollViewport.maxY - edgeZone + dragGrabOffset
            proximity = (dragLocationY - entryY) / max(1, screen.maxY - entryY)
        } else {
            return nil
        }
        let progress = min(1, max(0, proximity))
        // Restore the original speed range and reserve the fastest motion for the
        // screen edge, rather than saturating as soon as the card leaves the list.
        return direction * (24 + (180 - 24) * progress * progress)
    }

    private func scrollDuringDrag(direction: Int, proxy: ScrollViewProxy) {
        let ids = controller.document.layers.reversed().map(\.id) + [canvasRowID]
        let frames = ids.compactMap { id in
            rowFrames[id].map { (id: id, frame: $0) }
        }
        // Reveal the next clipped row using a standard anchor instead of deriving
        // a fractional anchor from the moving row's screen position.
        let target = direction < 0
            ? frames.last(where: { $0.frame.minY < scrollViewport.minY - 1 })
            : frames.first(where: { $0.frame.maxY > scrollViewport.maxY + 1 })
        guard let target else { return }
        var transaction = Transaction()
        transaction.disablesAnimations = true
        withTransaction(transaction) {
            proxy.scrollTo(target.id, anchor: direction < 0 ? .top : .bottom)
        }
    }

    private func updateDragPosition() {
        guard let draggedLayer, let dragLocationY, let origin = rowFrames[draggedLayer] else { return }
        dragOffset = dragLocationY - dragGrabOffset - origin.midY
        reorderTarget = dropTarget(for: draggedLayer, translation: dragOffset)
    }

    private func resetDrag() {
        pendingLayerHold = nil
        touchStart = nil
        touchLocation = nil
        isFingerScrolling = false
        // Cancellation must not leave selection blocked indefinitely.
        if selectionBlockedUntil == .distantFuture {
            selectionBlockedUntil = Date().addingTimeInterval(0.2)
        }
        draggedLayer = nil
        isSwipingClip = false
        swipeArmed = false
        if swipeOffset != 0 {
            withAnimation(reduceMotion ? nil : .snappy(duration: 0.25)) { swipeOffset = 0 }
        }
        reorderTarget = nil
        dragOffset = 0
        dragLocationY = nil
        dragGrabOffset = 0
        heldEdge = nil
        edgeEnteredAt = nil
        lastScrollTick = nil
    }

    // Keep document order unchanged until release, so one drag produces one undo step.
    // Neighbors preview their destination using offsets from stable layout slots.
    private func rowOffset(_ id: UUID) -> CGFloat {
        guard let draggedLayer else { return 0 }
        if id == draggedLayer { return dragOffset }
        let ids = controller.document.layers.reversed().map(\.id)
        guard let reorderTarget,
              let source = ids.firstIndex(of: draggedLayer),
              let destination = ids.firstIndex(of: reorderTarget),
              let index = ids.firstIndex(of: id),
              let origin = rowFrames[draggedLayer] else { return 0 }
        let distance = origin.height + rowSpacing
        if destination < source, (destination..<source).contains(index) { return distance }
        if destination > source, ((source + 1)...destination).contains(index) { return -distance }
        return 0
    }

    private func dropTarget(for id: UUID, translation: CGFloat) -> UUID? {
        guard let origin = rowFrames[id] else { return nil }
        let center = origin.midY + translation
        // The canvas is a scroll target, but never a layer reorder destination.
        let neighbors = rowFrames.filter { $0.key != id && $0.key != canvasRowID }
        if translation < 0 {
            return neighbors.filter { $0.value.midY < origin.midY && center <= $0.value.midY }
                .min { $0.value.midY < $1.value.midY }?.key
        }
        if translation > 0 {
            return neighbors.filter { $0.value.midY > origin.midY && center >= $0.value.midY }
                .max { $0.value.midY < $1.value.midY }?.key
        }
        return nil
    }

    /// The tutorial keeps the layer order fixed, except for moving the new layer in its lesson.
    /// Selection mode keeps it fixed too: a hold there is a tap that toggles membership.
    private func canMove(_ id: UUID) -> Bool {
        !isSelecting
            && (!tutorial.isActive || (tutorial.permits([.moveLayerDown]) && id == controller.selectedLayer.id))
    }

    /// Any layer card can be swiped (the bottom one only resists); the paper cannot.
    private func clipSwipeCandidate(at location: CGPoint) -> UUID? {
        guard !isSelecting, !tutorial.isActive else { return nil }
        return rowFrames.first { id, frame in id != canvasRowID && frame.contains(location) }?.key
    }

    /// The outline marks selection members in selection mode, the drawing layer otherwise.
    private func isHighlighted(_ id: UUID) -> Bool {
        isSelecting ? selectedLayerIDs.contains(id) : controller.selectedLayer.id == id
    }

    private func setSelecting(_ selecting: Bool) {
        guard isSelecting != selecting else { return }
        resetDrag()
        withAnimation(reduceMotion ? nil : .easeInOut(duration: 0.2)) {
            isSelecting = selecting
            if !selecting { selectedLayerIDs = [] }
        }
    }

    private func renameSelectedLayer(_ input: String) {
        let name = input.trimmingCharacters(in: .whitespacesAndNewlines)
        let layer = controller.selectedLayer
        guard !name.isEmpty, name != layer.displayName else { return }
        controller.updateLayer(layer.id) { $0.name = name }
    }

    private func toggleSelection(_ id: UUID) {
        if selectedLayerIDs.contains(id) { selectedLayerIDs.remove(id) } else { selectedLayerIDs.insert(id) }
    }

    private var selectedLayersHaveVisible: Bool {
        controller.document.layers.contains { selectedLayerIDs.contains($0.id) && $0.isVisible }
    }

    /// Selected layers with a layer below: the bottom layer has nothing to clip to.
    private var selectedClippableIDs: Set<UUID> {
        Set(controller.document.layers.dropFirst().map(\.id).filter(selectedLayerIDs.contains))
    }

    private var selectedLayersAllClipped: Bool {
        let ids = selectedClippableIDs
        return !ids.isEmpty && controller.document.layers.indices.allSatisfy {
            !ids.contains(controller.document.layers[$0].id) || controller.document.isClipped(at: $0)
        }
    }

    /// Hides the selected layers if any of them is visible, otherwise shows them all.
    /// Selection mode stays, so the result can be seen and switched back.
    private func toggleSelectedVisibility() {
        let visible = !selectedLayersHaveVisible
        controller.updateLayers(selectedLayerIDs) { $0.isVisible = visible }
    }

    /// Clips every clippable selected layer to the layer below, or releases them all when
    /// they are all clipped already. Selection mode stays, as for visibility.
    private func toggleSelectedClipping() {
        let ids = selectedClippableIDs
        guard !ids.isEmpty else { return }
        let clips = !selectedLayersAllClipped
        withAnimation(reduceMotion ? nil : .snappy(duration: 0.25)) {
            controller.updateLayers(ids) { $0.clipsToLayerBelow = clips }
        }
    }

    /// Joins the selected layers' strokes into one layer (`LayerMerge`), as moving them would.
    private func mergeSelectedLayers() {
        guard let merge = LayerMerge.merge(selectedLayerIDs, in: controller.document) else { return }
        controller.mergeLayers(merge.ids, into: merge.layer)
        setSelecting(false)
    }

    private func move(_ id: UUID, up: Bool) {
        guard canMove(id) else { return }
        let layers = controller.document.layers
        guard let index = layers.firstIndex(where: { $0.id == id }) else { return }
        let target = index + (up ? 1 : -1)
        guard layers.indices.contains(target) else { return }
        controller.moveLayer(id, to: layers[target].id)
        tutorial.movedLayer(id, in: controller.document)
    }
}

/// Keep the watchOS 11 scroll state out of the watchOS 10 view's stored properties.
private struct LayerScrollPositionModifier: ViewModifier {
    let request: CGFloat
    let fingerRequest: LayerFingerScrollRequest?
    @Binding var currentOffset: CGFloat?

    @ViewBuilder
    func body(content: Content) -> some View {
        if #available(watchOS 11.0, *) {
            content.modifier(LayerOffsetScrollModifier(request: request, fingerRequest: fingerRequest,
                                                       currentOffset: $currentOffset))
        } else {
            content
        }
    }
}

@available(watchOS 11.0, *)
private struct LayerOffsetScrollModifier: ViewModifier {
    let request: CGFloat
    let fingerRequest: LayerFingerScrollRequest?
    @Binding var currentOffset: CGFloat?
    @State private var position = ScrollPosition()
    @State private var geometry: ScrollGeometry?

    func body(content: Content) -> some View {
        content
            .scrollPosition($position)
            .onScrollGeometryChange(for: ScrollGeometry.self, of: { $0 }) { _, newGeometry in
                geometry = newGeometry
                currentOffset = newGeometry.contentOffset.y + newGeometry.contentInsets.top
            }
            .onChange(of: fingerRequest) { _, newRequest in
                guard let newRequest, let geometry else { return }
                let maximum = max(0, geometry.contentSize.height
                    + geometry.contentInsets.top + geometry.contentInsets.bottom
                    - geometry.containerSize.height)
                let target = min(maximum, max(0, newRequest.offset))
                if newRequest.animated {
                    withAnimation(.easeOut(duration: 0.25)) { position.scrollTo(y: target) }
                } else {
                    var transaction = Transaction(animation: nil)
                    transaction.disablesAnimations = true
                    withTransaction(transaction) { position.scrollTo(y: target) }
                }
            }
            .onChange(of: request) { oldRequest, newRequest in
                guard let geometry else { return }
                // ScrollPosition uses distance from the top, whereas ScrollGeometry's
                // resting contentOffset includes the negative top inset. Normalize both
                // the current position and the range before requesting either direction.
                let current = geometry.contentOffset.y + geometry.contentInsets.top
                let maximum = max(0, geometry.contentSize.height
                    + geometry.contentInsets.top + geometry.contentInsets.bottom
                    - geometry.containerSize.height)
                let next = min(maximum, max(0,
                    current + newRequest - oldRequest))
                guard abs(next - current) > 0.01 else { return }
                // Drive the actual offset, independently of row IDs and drop targets.
                var transaction = Transaction()
                transaction.disablesAnimations = true
                withTransaction(transaction) {
                    position.scrollTo(y: next)
                }
            }
    }
}

private struct LayerRowFrames: PreferenceKey {
    static let defaultValue: [UUID: CGRect] = [:]
    static func reduce(value: inout [UUID: CGRect], nextValue: () -> [UUID: CGRect]) {
        value.merge(nextValue(), uniquingKeysWith: { _, next in next })
    }
}

private struct LayerFingerScrollRequest: Equatable {
    let offset: CGFloat
    var animated = false
}

private struct LayerContentFrame: PreferenceKey {
    static let defaultValue: CGRect = .zero
    static func reduce(value: inout CGRect, nextValue: () -> CGRect) {
        value = nextValue()
    }
}

private extension View {
    /// Leaves the title unset when hidden, so an empty one never overrides the host's.
    @ViewBuilder func layersNavigationTitle(_ shows: Bool) -> some View {
        if shows { navigationTitle(L10n.text("Layers")) } else { self }
    }
}
