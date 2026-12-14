import SwiftUI
import WatchKit

struct SavedDrawingsView: View {
    @Environment(\.tutorialHintReservedHeight) private var tutorialHintReservedHeight
    @Environment(\.galleryIsHidden) private var galleryIsHidden
    @ObservedObject var tutorial = TutorialSession.inactive
    var galleryFolder: URL? = nil
    var initialArtworkFilename: String? = nil
    var initialBitmap: GalleryBitmap? = nil
    @AppStorage(AppLanguage.storageKey) private var languageCode = AppLanguage.defaultCode
    var needsDiscardConfirmation = false
    var isPreparingCanvas = false
    var preparationError: String? = nil
    /// While the gallery fades in, tiles keep their low-resolution previews; decoding
    /// sharp thumbnails then would stall the transition's frames.
    var defersThumbnails = false
    /// Menu → gallery coordination: readiness for the transition, and whether the gallery
    /// is active or only prewarmed under the menu. Observed only by a small child view.
    var transitionState: MenuGalleryTransitionState? = nil
    @State private var drawingToEdit: CanvasExport?
    @State private var pendingEdit: CanvasExport?
    @State private var confirmedEdit: CanvasExport?
    /// The saved drawing whose project loads for its timelapse, then the loaded timelapse.
    @State private var drawingForTimelapse: CanvasExport?
    @State private var timelapse: GalleryTimelapse?
    private var isLoading: Bool { drawingToEdit != nil || drawingForTimelapse != nil || isPreparingCanvas }
    var onClose: () -> Void
    var onEditDrawing: (CanvasDocument) -> Void
    @StateObject private var controller = GalleryController()
    private var drawings: [CanvasExport] { controller.drawings }
    @State private var zoomLevel = 0
    @State private var returnGridLevel = 1
    @State private var crownPosition = 0.0
    @State private var selectedDrawing: CanvasExport?
    private var focusedDrawing: CanvasExport? {
        get {
            if gridStorage.focusIsStale {
                gridStorage.focusIsStale = false
                if let id = gridStorage.nearestToCenter(),
                   let drawing = drawings.first(where: { $0.id == id }) {
                    gridStorage.focusedDrawing = drawing
                    gridStorage.focusSource = "center"
                }
            }
            return gridStorage.focusedDrawing
        }
        nonmutating set {
            gridStorage.focusIsStale = false
            gridStorage.focusedDrawing = newValue
            gridStorage.focusSource = "assigned"
        }
    }
    @State private var pendingDeletion: CanvasExport?
    // Grid selection mode: tiles toggle membership instead of zooming.
    @State private var isSelecting = false
    @State private var selectedURLs: Set<URL> = []
    @State private var confirmsSelectionDeletion = false
    private var selectedDrawings: [CanvasExport] { drawings.filter { selectedURLs.contains($0.url) } }
    // Keep the toolbar item mounted through grid zoom: inserting or removing it
    // mid-transition makes the native toolbar drop the icon.
    // The tutorial installs the button for its whole selection lesson and shows it per step.
    private var hostsSelectButton: Bool { (!tutorial.isActive || tutorial.teachesGallerySelection) && !drawings.isEmpty }
    private var showsSelectButton: Bool {
        hostsSelectButton && !showsFullscreen
            && tutorial.permits([.startSelection, .selectDrawings, .favoriteSelection])
    }
    /// The edit morph draws its own glass over the settled photo (outside the tutorial).
    private var showsEditActions: Bool { showsFullscreen && !isTransitioning && !tutorial.isActive }
    /// The top-trailing circle shows Edit while a 1:1 photo is shown or a zoom heads to one,
    /// so the symbol changes as the zoom starts, not after it lands. A Crown turn keeps the
    /// current symbol until it settles on a density.
    private var trailingShowsEdit: Bool {
        guard !tutorial.isActive else { return false }
        if isTransitioning, let destination = gridZoom.settleDestination { return destination == 1 }
        return showsFullscreen
    }
    private var trailingSymbol: String {
        trailingShowsEdit ? GalleryEditActions.collapsedSymbol : (isSelecting ? "xmark" : "checkmark.circle")
    }
    /// The trailing circle (`GalleryTrailingCircle`) covers the grid and every zoom; over the settled photo the edit
    /// morph's identical circle replaces it in the same update. The tutorial has no edit
    /// morph and keeps Select's own fade.
    private var showsTrailingCircle: Bool {
        guard hostsSelectButton, !showsEditActions else { return false }
        return tutorial.isActive ? showsSelectButton : true
    }
    /// Tiles respond while the tour lets them open, or toggle them in its selection lesson.
    private var allowsTileInput: Bool { tutorial.allowsGalleryZoom || (isSelecting && tutorial.allowsGallerySelection) }
    @State private var showsFullscreen = false
    @State private var isCleanViewing = false
    @State private var showsFullscreenActions = false
    @State private var morphState = GalleryMorphState()
    /// The 1:1 photo's top morph: Edit and Rename.
    @State private var editMorphState = GalleryMorphState()
    /// Crown zoom inside the settled 1:1 photo; the grid zoom never sees it.
    @State private var photoZoom = GalleryPhotoZoom()
    /// A Crown turn that began on the photo zoom stays there until the Crown rests,
    /// so zooming out stops at the fitted photo instead of running into the grid.
    @State private var crownTurnZoomsPhoto = false
    @State private var photoPanStart: CGSize?
    /// Written on every swipe frame; only the favorite morph observes it.
    @State private var pageVisibility = GalleryPageVisibility()
    @State private var galleryScrollTarget: URL?
    @State private var gridStorage = GalleryGridStorage()
    private var thumbnailFrames: [URL: CGRect] { gridStorage.frames }
    private var thumbnailBitmaps: [URL: GalleryBitmap] { gridStorage.bitmaps }
    @State private var gridZoom = GalleryGridZoom()
    @State private var galleryViewport: CGSize = .zero
    @State private var galleryTopInset: CGFloat = 0
    @State private var leadingSlots = 0
    @State private var imageLayout = GalleryImageLayout()
    /// A tile tapped while the zoom compositor owned input; replayed once it hands back.
    /// `url == nil` is a queued Back (leave the gallery after zooming out to 5 columns).
    @State private var queuedTap: (url: URL?, session: UUID?)?
    @State private var transitionBitmap: GalleryBitmap?
    @State private var displayedBitmap: GalleryBitmap?
    /// The zoomed photo, drawn under the pager while a zoom hands over to it and shortly
    /// after. The pager's `TabView` showed nothing for 100–150 ms after the hand-off even
    /// once its page had drawn (device logs 2026-12-14: the main thread stays busy right
    /// after it), and the black backdrop under it flashed. Same frame as the page's photo.
    @State private var pagerBackdrop: GalleryBitmap?
    @FocusState private var crownTarget: GalleryCrownInput.Target?
    @State private var scroller = GalleryScrollModel()
    private var crownFocused: Bool {
        get { crownTarget != nil }
        nonmutating set {
            // A gallery prewarmed under the menu must not take the Crown from it.
            let isActive = transitionState?.galleryActive ?? true
            crownTarget = newValue && isActive ? .gallery : nil
        }
    }
    /// The Crown belongs to the gallery's zoom whenever no sheet, confirmation, load or
    /// tutorial instruction has it. It never scrolls the grid: the native scroller would
    /// take it whenever the zoom's focus was lost.
    private var wantsGalleryCrown: Bool {
        (transitionState?.galleryActive ?? true) && !isLoading && pendingDeletion == nil
            && timelapse == nil && pendingEdit == nil && !confirmsSelectionDeletion
            && !tutorial.showsInstruction && tutorial.allowsGalleryZoom
    }
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.displayScale) private var displayScale

    private enum FullscreenControlsPhase: Hashable { case hidden, visible }
    private var fullscreenControlsPhase: FullscreenControlsPhase {
        guard showsFullscreen, selectedDrawing != nil else { return .hidden }
        return isTransitioning ? .hidden : .visible
    }

    // Taps replace the phone's pinch: 5 → 3 → the existing photo screen.
    // The final zoom step uses its morph actions rather than a one-column grid.
    private let fullscreenLevel = 2
    private var gridLevel: Int { showsFullscreen ? returnGridLevel : zoomLevel }
    private var columnCount: Int { gridLevel == 0 ? 5 : 3 }
    private var isTransitioning: Bool { gridZoom.active }

    private var galleryContent: some View {
        GeometryReader { geometry in
            let _ = MenuGalleryTransitionDiagnostics.shared.count("galC")
            let spacing: CGFloat = 2
            let width = (geometry.size.width - spacing * CGFloat(columnCount - 1)) / CGFloat(columnCount)
            let navigationHeight: CGFloat = max(60, geometry.safeAreaInsets.top + 38)
            // The first row starts below the back button and clock. This is a
            // scroll-content inset, so subsequent rows can pass behind the header.
            // Share it with zoom geometry to keep both layouts aligned.
            let contentTopInset: CGFloat = navigationHeight + 4
            let thumbnailPixels = Int(ceil(width * displayScale / 32)) * 32
            ZStack(alignment: .topLeading) {
                Color.black
                // Not a ScrollView: a native one takes the Crown on every touch and during its
                // inertia, and reclaiming it traded focus several times a second, each trade
                // re-running this whole view (see `GalleryScroller`).
                GalleryScroller(
                    model: scroller,
                    isEnabled: !(gridZoom.active || showsFullscreen),
                    // The first row starts below the header; rows scroll behind it. The last
                    // row scrolls fully above the tutorial card and the selection panel.
                    topInset: contentTopInset,
                    bottomInset: tutorialHintReservedHeight + (isSelecting ? selectionPanelInset : 0),
                    coordinateSpace: "drawingGallery",
                    onActivity: { tutorial.activity() },
                    onTap: tapGrid
                ) {
                    SavedDrawingsGrid(
                        drawings: drawings, isLoaded: controller.hasLoaded,
                        errorMessage: controller.errorMessage,
                        columns: columnCount, spacing: spacing, side: width,
                        leadingSlots: leadingSlots, thumbnailPixels: thumbnailPixels,
                        displayScale: displayScale,
                        // Not paused during a zoom: flipping it at the zoom's start re-ran every
                        // built tile in that frame. The hidden grid starts no loads meanwhile
                        // anyway: nothing scrolls or resizes it until the restore.
                        loadsImages: !defersThumbnails,
                        isSelecting: isSelecting, selectedURLs: selectedURLs,
                        allowsOpening: allowsTileInput,
                        gridStorage: gridStorage, onTap: tapThumbnail)
                        .equatable()
                } pinned: { offset in
                    // The tiles, drawn at this frame's offset; `SavedDrawingsGrid` only lays out.
                    if controller.hasLoaded, controller.errorMessage == nil {
                        GalleryGridCanvas(offset: offset, topInset: contentTopInset, drawings: drawings,
                                          columns: columnCount, side: width, spacing: spacing,
                                          leading: leadingSlots, isSelecting: isSelecting,
                                          selectedURLs: selectedURLs, storage: gridStorage)
                    }
                }
                .allowsHitTesting(!showsFullscreen && !isTransitioning && allowsTileInput)
                .accessibilityHidden(showsFullscreen || gridZoom.active)
                .onChange(of: zoomLevel) { previousLevel, level in
                    if !gridZoom.active, previousLevel != fullscreenLevel, level < fullscreenLevel, let drawing = focusedDrawing {
                        centerGrid(on: drawing.id, columns: level == 0 ? 5 : 3, width: geometry.size.width,
                                   viewport: geometry.size)
                    }
                }
                .onChange(of: galleryScrollTarget) { _, id in
                    guard !gridZoom.active, showsFullscreen, let id else { return }
                    centerGrid(on: id, columns: columnCount, width: geometry.size.width, viewport: geometry.size)
                }
                .task(id: gridZoom.pendingCommit?.id) {
                    await restoreGridZoom(size: geometry.size, navigationHeight: navigationHeight)
                }
                // Keep native layout mounted underneath the captured zoom slots.
                .opacity(gridZoom.active || showsFullscreen ? 0 : 1)

                if showsFullscreen {
                    Color.black.allowsHitTesting(false)
                    if let pagerBackdrop, pagerBackdrop.url == selectedDrawing?.url {
                        pagerBackdropImage(pagerBackdrop, size: geometry.size)
                    }
                    GalleryFullscreenPager(
                        drawings: drawings, selectedID: selectedDrawing?.id, size: geometry.size,
                        canvasOriginX: geometry.frame(in: .global).minX,
                        canvasOriginY: geometry.frame(in: .global).minY,
                        displayScale: displayScale,
                        loadsNearbyPages: !gridZoom.active || gridZoom.pendingCommit?.columns == 1,
                        isTransitioning: isTransitioning, transitionBitmap: transitionBitmap,
                        respectsSafeArea: tutorial.isActive, zoom: photoZoom,
                        onSelect: selectPage, onDisplayedBitmap: pageDisplayed, onDrawnBitmap: pageDrawn,
                        onTap: toggleCleanViewing, onVisibilityChange: setPageVisibility)
                        .equatable()
                        // A zoomed photo pans instead of paging.
                        .allowsHitTesting(!isTransitioning && tutorial.allowsGalleryPaging && !photoZoom.isZoomed)
                        .accessibilityHidden(isTransitioning)
                    if photoZoom.isZoomed && !isTransitioning {
                        Color.clear
                            .contentShape(Rectangle())
                            .gesture(photoPanGesture(viewport: geometry.size))
                            .onTapGesture(perform: toggleCleanViewing)
                    }
                }

                if gridZoom.active {
                    GalleryGridZoomOverlay(zoom: gridZoom, onTap: tapDuringZoom)
                }
                GalleryHeaderBackdrop(height: navigationHeight + 24,
                                      zoom: gridZoom, showsFullscreen: showsFullscreen)
                // The Crown's only host: the grid has no focusable scroller to take it.
                Color.clear
                    .allowsHitTesting(false)
                    .accessibilityHidden(true)
                    .modifier(crownInput())
            }
            .frame(width: geometry.size.width, height: geometry.size.height)
            .clipped()
            .overlay(alignment: .bottomLeading) {
                if showsFullscreen && !isTransitioning && !tutorial.isActive,
                   let selectedDrawing {
                    GalleryFavoriteProgressReader(visibility: pageVisibility, drawings: drawings,
                                                  selectedID: selectedDrawing.id) { favoriteProgress in
                        GalleryMorphActions(state: morphState,
                                            canvasOrigin: geometry.frame(in: .global).origin,
                                            drawing: current(selectedDrawing), size: geometry.size,
                                            isFavorite: drawings.first(where: { $0.id == selectedDrawing.id })?.isFavorite ?? false,
                                            favoriteProgress: favoriteProgress,
                                            onTimelapse: { playTimelapse(of: selectedDrawing) },
                                            onFavorite: { favorite in
                                                controller.setFavorite(favorite, for: selectedDrawing, in: galleryFolder)
                                            }, onDelete: {
                                                crownFocused = false
                                                pendingDeletion = selectedDrawing
                                            })
                    }
                        .opacity(isCleanViewing || !showsFullscreenActions ? 0 : 1)
                        .animation(reduceMotion ? nil : .easeInOut(duration: 0.25), value: isCleanViewing)
                        .allowsHitTesting(!isCleanViewing && showsFullscreenActions && !isTransitioning)
                        .accessibilityHidden(isCleanViewing || !showsFullscreenActions || isTransitioning)

                }
            }
            .overlay(alignment: .topTrailing) {
                if showsEditActions, let selectedDrawing {
                    GalleryEditActions(state: editMorphState,
                                       canvasOrigin: geometry.frame(in: .global).origin,
                                       size: geometry.size,
                                       photoTitle: current(selectedDrawing).title,
                                       onEdit: { editDrawing(selectedDrawing) },
                                       onRename: { name in
                                           controller.rename(selectedDrawing, to: name, in: galleryFolder)
                                           crownFocused = tutorial.allowsGalleryZoom
                                       })
                        // No fade-in: `GalleryTrailingCircle` below showed the same glass and
                        // symbol up to this update, in this same overlay.
                        .opacity(isCleanViewing ? 0 : 1)
                        .animation(reduceMotion ? nil : .easeInOut(duration: 0.25), value: isCleanViewing)
                        .allowsHitTesting(!isCleanViewing && showsFullscreenActions && !isTransitioning)
                        .accessibilityHidden(isCleanViewing || !showsFullscreenActions || isTransitioning)
                } else if hostsSelectButton, transitionState?.galleryActive ?? true {
                    // Same view tree as the edit morph above: the two circles swap in one update.
                    GalleryTrailingCircle(state: editMorphState,
                                          canvasOrigin: geometry.frame(in: .global).origin,
                                          size: geometry.size,
                                          symbol: trailingSymbol, tutorial: tutorial,
                                          isSelecting: isSelecting)
                        // The tutorial hint's motion follows the toolbar button's enabled state.
                        .disabled(isLoading || isTransitioning || !showsSelectButton)
                        // Only Select's own appearance changes (the tutorial) fade.
                        .opacity(showsTrailingCircle ? 1 : 0)
                        .animation(reduceMotion ? nil : .easeInOut(duration: 0.25), value: showsSelectButton)
                }
            }
            .overlay(alignment: .bottom) {
                if isSelecting && !showsFullscreen && !isTransitioning {
                    GallerySelectionActions(
                        drawings: selectedDrawings,
                        tutorial: tutorial,
                        onFavorite: { favorite in
                            for drawing in selectedDrawings {
                                controller.setFavorite(favorite, for: drawing, in: galleryFolder)
                            }
                            guard tutorial.isActive else { return }
                            // The widget preview after this lesson shows exactly these pictures.
                            if favorite { tutorial.favoritedDrawings = selectedDrawings.map(\.url) }
                            tutorial.record(.favoritedSelection)
                            // Leave selection so the hearts show on the tiles and Back leaves the gallery.
                            setSelecting(false)
                        },
                        onDelete: {
                            crownFocused = false
                            confirmsSelectionDeletion = true
                        })
                        // In the tutorial the panel sits just above the lesson card.
                        .padding(.bottom, tutorial.isActive ? tutorialHintReservedHeight + 6 : 8)
                        .transition(.scale(scale: 0.6).combined(with: .opacity))
                }
            }
            .overlay {
                if isLoading {
                    LoadingDimOverlay()
                }
            }
            #if DEBUG
            .overlay(alignment: .bottomTrailing) {
                if GalleryDebug.isEnabled {
                    WatchGalleryDebugOverlay {
                        WatchGalleryDiagnostics.shared.inputText(zoom: gridZoom,
                            focus: crownTarget == nil ? "none" : "gallery", dragging: gridZoom.isPanning) + "\n" +
                        WatchGalleryDiagnostics.shared.gridText(zoom: gridZoom,
                            urls: drawings.map(\.url), selected: selectedDrawing?.url,
                            focused: focusedDrawing?.url, displayed: displayedBitmap?.url,
                            frames: thumbnailFrames, columns: columnCount,
                            leading: leadingSlots, topInset: galleryTopInset)
                    }
                        .padding(.trailing, 4)
                        .padding(.bottom, max(4, tutorialHintReservedHeight))
                }
            }
            #endif
            .allowsHitTesting(!isLoading)
            .coordinateSpace(name: "drawingGallery")
            .onAppear {
                galleryViewport = geometry.size
                galleryTopInset = contentTopInset
            }
            .onChange(of: contentTopInset) { _, inset in
                galleryTopInset = inset
                gridZoom.reset()
            }
            .onChange(of: geometry.size) { _, size in
                galleryViewport = size
                galleryTopInset = contentTopInset
                gridZoom.reset()
            }
            #if DEBUG
            .onAppear {
                // The tap panel lives at the app root (above the menu timeline); it polls this.
                WatchGalleryDiagnostics.shared.tapSnapshot = {
                    WatchGalleryDiagnostics.shared.tapText(zoom: gridZoom,
                        urls: drawings.map(\.url), queued: queuedTap.flatMap { $0.url == nil ? "back" : nil },
                        queuedURL: queuedTap?.url)
                }
            }
            #endif
            .onDisappear {
                #if DEBUG
                WatchGalleryDiagnostics.shared.tapSnapshot = nil
                #endif
                gridZoom.reset()
                gridStorage.clearBitmaps()
                // Never leave tiles held if this view comes back.
                if gridStorage.holdsTiles { gridStorage.releaseAllTiles() }
            }
            .task(id: gridZoom.loadingID) {
                await gridZoom.loadImages(scale: displayScale)
            }
            .onChange(of: gridZoom.errorMessage) { _, message in
                if let message { controller.errorMessage = message }
            }
            .onPreferenceChange(GalleryThumbnailFramesKey.self) { frames in
                let prefStarted = MenuGalleryTransitionDiagnostics.shared.clock()
                defer { MenuGalleryTransitionDiagnostics.shared.measure("pref", since: prefStarted) }
                #if DEBUG
                let debugStarted = GalleryDebug.isEnabled ? ProcessInfo.processInfo.systemUptime : 0
                defer {
                    if GalleryDebug.isEnabled {
                        let elapsed = (ProcessInfo.processInfo.systemUptime - debugStarted) * 1000
                        WatchGalleryDiagnostics.shared.geometry(elapsedMS: elapsed, frames: frames,
                            viewport: geometry.size, bitmaps: thumbnailBitmaps,
                            columns: columnCount, zooming: gridZoom.active)
                    }
                }
                #endif
                gridStorage.update(frames: frames, viewport: geometry.size)
                if !frames.isEmpty {
                    MenuGalleryTransitionDiagnostics.shared.markOnce("grid frames")
                    if gridStorage.holdsTiles {
                        // Prewarmed under the menu: a row per frame, ready once all are built.
                        let transitionState = transitionState
                        gridStorage.releaseHeldTiles(order: drawings.map(\.id), perStep: columnCount) {
                            MenuGalleryTransitionDiagnostics.shared.mark("tiles built", awaitsFrame: true)
                            transitionState?.markGalleryReady()
                        }
                    } else {
                        transitionState?.markGalleryReady()
                    }
                }
                // The centered tile is found when a zoom needs it, not on every scroll frame.
                if !showsFullscreen && !isTransitioning {
                    gridStorage.focusTop = navigationHeight
                    gridStorage.focusIsStale = true
                }
            }
        }
        .task(id: drawingToEdit?.id) {
            guard let drawing = drawingToEdit else { return }
            defer { drawingToEdit = nil }
            guard let document = await controller.loadDocument(for: drawing), !Task.isCancelled else { return }
            onEditDrawing(document)
        }
        .task(id: drawingForTimelapse?.id) {
            guard let drawing = drawingForTimelapse else { return }
            defer { drawingForTimelapse = nil }
            guard let document = await controller.loadDocument(for: drawing), !Task.isCancelled else { return }
            timelapse = GalleryTimelapse(id: drawing.id, document: document)
        }
        .onChange(of: preparationError) { _, error in
            if let error { controller.errorMessage = error }
        }
        .onChange(of: crownTarget) { _, target in
            GallerySignpostTracker.shared.crownFocus(target != nil)
            // Focus left the gallery's Crown host without a sheet or load taking it:
            // whatever took it must not scroll with the Crown, which only zooms here.
            if target == nil {
                MenuGalleryTransitionDiagnostics.shared.mark("crown lost")
                reclaimCrown()
            }
        }
        .onChange(of: isLoading) { _, loading in
            // The timelapse page owns the Crown while it is open.
            crownFocused = !loading && pendingDeletion == nil && timelapse == nil && tutorial.allowsGalleryZoom
        }
        .disabled(isLoading)
        .ignoresSafeArea(.container, edges: tutorial.isActive ? [] : .all)
        .requestsHiddenClock(isCleanViewing)
        // A gallery prewarmed under the menu shares the canvas's navigation bar, and toolbar
        // items ignore its zero opacity: its Select circle showed over the canvas and pushed
        // the canvas's trailing slot aside, so the drawn brush flew to the corner until the
        // gallery unmounted. Its items arrive when it is promoted. A child view reads the flag,
        // so promotion does not re-run this body.
        .background {
            GalleryToolbarHost(state: transitionState) {
                SavedDrawingsToolbar(
                    tutorial: tutorial, morphState: morphState, editMorphState: editMorphState,
                    hostsMorphButton: !tutorial.isActive,
                    showsMorphButton: showsFullscreen && !isTransitioning && !tutorial.isActive,
                    hostsSelectButton: hostsSelectButton, showsSelectButton: showsSelectButton,
                    allowsBack: tutorial.allowsGalleryBack, isSelecting: isSelecting,
                    isLoading: isLoading, isTransitioning: isTransitioning,
                    isCleanViewing: isCleanViewing, reduceMotion: reduceMotion,
                    onToggleSelecting: { setSelecting(!isSelecting) }, onBack: goBack)
            }
        }

        .overlay {
            if tutorial.isActive && showsFullscreen,
               !isTransitioning,
               tutorial.allowsGalleryDelete, let selectedDrawing {
                GalleryTutorialDeleteButton(
                    tutorial: tutorial, morphState: morphState,
                    showsActions: showsFullscreenActions, isTransitioning: isTransitioning,
                    isLoading: isLoading) {
                    crownFocused = false
                    tutorial.pauseReminders()
                    pendingDeletion = selectedDrawing
                }
            }
        }
        .task(id: fullscreenControlsPhase) {
            switch fullscreenControlsPhase {
            case .hidden:
                showsFullscreenActions = false
            case .visible:
                // Photo transitions finish with animations disabled; fade the
                // controls in a separate update, including in the tutorial.
                do { try await Task.sleep(for: .milliseconds(20)) } catch { return }
                guard !Task.isCancelled else { return }
                withAnimation(.easeOut(duration: reduceMotion ? 0.15 : 0.25)) {
                    showsFullscreenActions = true
                }

            }
        }
    }

    /// Returns the Crown to the zoom host, after the update that lost it, if nothing else
    /// should have it. Writes nothing while a host already holds it. The grid has no native
    /// scroller to take it, so this only follows sheets, alerts and the timelapse closing.
    private func reclaimCrown() {
        guard crownTarget == nil, wantsGalleryCrown else { return }
        Task { @MainActor in
            await Task.yield()
            guard crownTarget == nil, wantsGalleryCrown else { return }
            crownFocused = true
        }
    }

    /// Centers a tile of the grid laid out with `columns` (the layout may not have changed yet).
    private func centerGrid(on id: URL, columns: Int, width: CGFloat, viewport: CGSize) {
        guard let index = drawings.firstIndex(where: { $0.id == id }) else { return }
        let side = GalleryZoomRules.side(columns, width: width)
        let y = CGFloat((index + leadingSlots) / columns) * (side + GalleryZoomRules.spacing)
        scroller.scroll(contentY: y + side / 2, toViewportY: viewport.height / 2)
    }

    /// The scroller's tap: the tile under the finger, as its button would have reported it.
    private func tapGrid(at point: CGPoint) {
        guard let id = thumbnailFrames.first(where: { $0.value.contains(point) })?.key,
              let drawing = drawings.first(where: { $0.id == id }) else {
            GalleryTapProbe.shared.tap(source: "grid", result: "miss (no tile)")
            return
        }
        tapThumbnail(drawing)
    }

    /// One host for the grid, the zoom and the photo: focus never moves between hosts,
    /// so no handoff can drop a turn or leave the Crown to the grid's scroller.
    /// Selection keeps the Crown too (`updateCrownZoom` ignores it there).
    private func crownInput() -> GalleryCrownInput {
        let target = GalleryCrownInput.Target.gallery
        return GalleryCrownInput(target: target,
            enabled: !isLoading && pendingDeletion == nil && tutorial.allowsGalleryZoom,
            focus: $crownTarget,
            position: Binding(get: { crownPosition }, set: { value in
                gridStorage.lastCrownInputTarget = target
                updateCrownZoom(value)
            }),
            onChange: { [step = tutorial.step] event in
                tutorial.usedCrown(in: step, velocity: event.velocity)
                #if DEBUG
                if GalleryDebug.isEnabled { WatchGalleryDiagnostics.shared.crownVelocity = event.velocity }
                #endif
            }, onIdle: {
                // A short turn may end immediately after changing focus. Its
                // original host must still settle unless newer input superseded it.
                guard gridStorage.lastCrownInputTarget == target else { return }
                settleCrownZoom()
            })
    }

    private var galleryWithConfirmations: some View {
        galleryContent
        .disabled(isLoading)
        .onChange(of: isTransitioning || showsFullscreen) { _, _ in
            // Transfer ownership only when the presentation changes, never on
            // drag samples or scroll phases (which can interrupt native inertia).
            crownFocused = !isLoading && pendingDeletion == nil && tutorial.allowsGalleryZoom
        }
        .fullScreenCover(item: $pendingEdit, onDismiss: {
            // Start file loading only after Yes and dismissal of the confirmation.
            if let drawing = confirmedEdit {
                confirmedEdit = nil
                drawingToEdit = drawing
            } else {
                crownFocused = tutorial.allowsGalleryZoom
            }
        }) { drawing in
            DestructiveConfirmationView(
                title: L10n.text("Discard the previous unsaved canvas?"),
                confirmTitle: L10n.text("Yes")) {
                confirmedEdit = nil
                pendingEdit = nil
            } onConfirm: {
                confirmedEdit = drawing
                pendingEdit = nil
            }
        }
        .sheet(item: $timelapse, onDismiss: {
            crownFocused = tutorial.allowsGalleryZoom
        }) { timelapse in
            NavigationStack {
                WatchTimelapseView(document: timelapse.document, viewportSize: timelapseViewport)
            }
        }
        .fullScreenCover(item: $pendingDeletion, onDismiss: {
            tutorial.resumeReminders()
            crownFocused = tutorial.allowsGalleryZoom
        }) { drawing in
            DestructiveConfirmationView(title: deletionConfirmationTitle, confirmTitle: L10n.text("Delete")) {
                pendingDeletion = nil
            } onConfirm: {
                // Prepare the updated grid while confirmation still
                // covers the pager. Its dismissal then reveals the grid directly.
                withoutAnimation { deleteDrawing(drawing) }
                withAnimation(.easeInOut(duration: reduceMotion ? 0.15 : 0.3)) {
                    pendingDeletion = nil
                }
            }
        }
    }

    var body: some View {
        // Debug HUD counters (Debug info on screen); free when not recording.
        let _ = MenuGalleryTransitionDiagnostics.shared.count("gal")
        galleryWithConfirmations
        .fullScreenCover(isPresented: $confirmsSelectionDeletion, onDismiss: {
            crownFocused = tutorial.allowsGalleryZoom
        }) {
            DestructiveConfirmationView(title: selectionDeletionTitle, confirmTitle: L10n.text("Delete"),
                                        fitsScreen: true) {
                confirmsSelectionDeletion = false
            } onConfirm: {
                withoutAnimation { deleteSelectedDrawings() }
                withAnimation(.easeInOut(duration: reduceMotion ? 0.15 : 0.3)) {
                    confirmsSelectionDeletion = false
                }
            }
        }
        .alert(L10n.text("Error"), isPresented: Binding(
            get: { controller.errorMessage != nil }, set: { if !$0 { controller.errorMessage = nil } }
        )) { Button(L10n.text("OK"), role: .cancel) { controller.errorMessage = nil } }
        message: { Text(controller.errorMessage ?? "") }
        .onReceive(NotificationCenter.default.publisher(for: .galleryDrawingsDeleted)) { _ in
            handleRemoteDeletions()
        }
        .onReceive(NotificationCenter.default.publisher(for: .paintProjectImported)) { _ in
            controller.reload(in: galleryFolder)
        }
        .onReceive(NotificationCenter.default.publisher(for: .galleryDrawingSaved)) { notification in
            guard let url = notification.object as? URL else { return }
            gridStorage.invalidateImage(at: url)
            controller.reload(in: galleryFolder)
        }
         .onAppear {
            let diagnostics = MenuGalleryTransitionDiagnostics.shared
            diagnostics.mark("gal appear", awaitsFrame: true)
            let reloadStarted = ProcessInfo.processInfo.systemUptime
            defer {
                diagnostics.note("reload ms", value: (ProcessInfo.processInfo.systemUptime - reloadStarted) * 1000)
                diagnostics.note("drawings", value: Double(drawings.count))
            }
            // The view can survive a presentation while its files change in place.
            // Refresh mounted cells even when their URLs and grid sizes are unchanged.
            gridStorage.clearBitmaps()
            crownFocused = tutorial.allowsGalleryZoom
            // Prewarmed under the ⋯ menu: the menu must keep taking taps while the grid
            // builds, so its tiles are released a row per frame once measured.
            if transitionState?.galleryActive == false { gridStorage.holdNewTiles() }
            if galleryFolder == nil && initialArtworkFilename == nil {
                // The grid builds once the list arrives; the transition waits for that.
                controller.reloadInBackground()
            } else {
                // A direct launch must find its drawing now.
                controller.reload(in: galleryFolder)
            }
            if let filename = initialArtworkFilename,
               let drawing = drawings.first(where: { $0.url.lastPathComponent == filename }) {
                // Direct launches open at 1:1 without a transition from a grid tile.
                transitionBitmap = initialBitmap?.url == drawing.url ? initialBitmap : nil
                focusedDrawing = drawing
                selectedDrawing = drawing
                zoomLevel = fullscreenLevel
                crownPosition = Double(fullscreenLevel)
                showsFullscreen = true
                galleryScrollTarget = drawing.id
            }
        }
        .onChange(of: controller.hasLoaded) { _, loaded in
            // No tiles will report frames: the transition may start now.
            if loaded && (drawings.isEmpty || controller.errorMessage != nil) {
                transitionState?.markGalleryReady()
            }
        }
        .background {
            if let transitionState {
                GalleryActivationObserver(state: transitionState) {
                    crownFocused = tutorial.allowsGalleryZoom
                    // Gallery chosen before the prewarm finished: build the rest now. The
                    // transition waits for them; without frames yet, their report marks it.
                    guard gridStorage.holdsTiles else { return }
                    gridStorage.releaseAllTiles()
                    if !gridStorage.frames.isEmpty {
                        DispatchQueue.main.async { transitionState.markGalleryReady() }
                    }
                }
            }
        }
        .task(id: drawings.map(\.url)) {
            // Reading every file's proportions on the main actor blocked the first gallery
            // frame for ~0.5 s (HUD: list ready → frame). A zoom started before this lands
            // uses square proportions for photos it has no bitmap for.
            let urls = drawings.map(\.url)
            let previous = imageLayout
            let layout = await Task.detached(priority: .userInitiated) {
                GalleryImageLayout(images: urls, reusing: previous)
            }.value
            guard !Task.isCancelled else { return }
            imageLayout = layout
        }
        .onChange(of: drawings.map(\.url), initial: true) { _, urls in
            if gridZoom.active, urls != gridZoom.snapshot { gridZoom.reset() }
            leadingSlots = 0
            gridStorage.retain(urls: Set(urls))
            GalleryPreviewStore.shared.prepare(urls: urls, displayScale: displayScale)
            selectedURLs.formIntersection(urls)
        }
        .onChange(of: tutorial.showsInstruction) { _, showing in
            crownFocused = !showing && tutorial.allowsGalleryZoom && pendingDeletion == nil
            if !showing && showsFullscreen && !isTransitioning { tutorial.record(.galleryFullscreen) }
        }
        .onChange(of: selectedDrawing?.id) { _, id in
            if pagerBackdrop != nil, pagerBackdrop?.url != id { pagerBackdrop = nil }
            resetPhotoZoom()
        }
        .onChange(of: showsFullscreen) { _, fullscreen in
            collapseMorphs()
            if !fullscreen { resetPhotoZoom() }
            if fullscreen { setSelecting(false) }
            if !fullscreen { pageVisibility.values = [:] }
            tutorial.galleryIsFullscreen = fullscreen
            // Reduce Motion opens directly, so isTransitioning never changes.
            // Record the ready fullscreen state even without an animation callback.
            if fullscreen && !isTransitioning { tutorial.record(.galleryFullscreen) }
        }
        .task(id: pagerBackdrop != nil && !isTransitioning) {
            // The pager has had time to draw its page after the hand-off (the stall after it
            // was 100–155 ms on device): the photo under it goes.
            guard pagerBackdrop != nil, !isTransitioning else { return }
            do { try await Task.sleep(for: .milliseconds(Self.pagerBackdropHoldMS)) } catch { return }
            withoutAnimation { pagerBackdrop = nil }
            GalleryHandOffProbe.shared.note("pager backdrop off")
        }
        // Closing: the canvas's toolbar items join the bar while the gallery fades out, and the
        // gallery's slots slid to the leading corner, the Select circle with them (2026-12-15).
        // Their last frames hold until the gallery is gone. In this update the bar has not
        // been laid out again yet, so the frozen frames are the ones the gallery was using.
        .onChange(of: galleryIsHidden, initial: true) { _, hidden in
            morphState.freezesFrames = hidden
            editMorphState.freezesFrames = hidden
        }
        // Black-flash probe, toolbar part: when the top-trailing circle changes hands and symbol.
        .onChange(of: trailingShowsEdit) { _, edit in
            GalleryHandOffProbe.shared.note("button symbol → \(edit ? "pencil" : "select")")
        }
        .onChange(of: showsTrailingCircle) { _, shown in
            GalleryHandOffProbe.shared.note("select circle \(shown ? "on" : "off")")
        }
        .onChange(of: showsEditActions) { _, shown in
            GalleryHandOffProbe.shared.note("edit circle \(shown ? "on" : "off")")
        }
        .onChange(of: isTransitioning) { _, transitioning in
            if transitioning { collapseMorphs() }
            if !transitioning {
                gridStorage.widenRetention(row: GalleryZoomRules.side(columnCount, width: galleryViewport.width)
                    + GalleryZoomRules.spacing)
            }
            if !transitioning && showsFullscreen { tutorial.record(.galleryFullscreen) }
        }
    }

    private var deletionConfirmationTitle: String {
        let key = galleryFolder == nil
            ? "Delete from Apple Watch and iPhone? Export it first to keep a copy."
            : "Delete the image?"
        return L10n.text(key)
    }

    private var selectionDeletionTitle: String {
        let key = galleryFolder == nil
            ? "Delete the selected images from Apple Watch and iPhone? Export them first to keep a copy."
            : "Delete the selected images?"
        return L10n.text(key)
    }

    private let selectionPanelInset: CGFloat = GalleryMorphState.buttonDiameter + 12

    private func setSelecting(_ selecting: Bool) {
        guard isSelecting != selecting else { return }
        withAnimation(reduceMotion ? nil : .spring(response: 0.35, dampingFraction: 0.8)) {
            isSelecting = selecting
            if !selecting { selectedURLs = [] }
        }
        tutorial.record(selecting ? .startedSelection : .cancelledSelection)
    }

    private func toggleSelection(_ drawing: CanvasExport) {
        if selectedURLs.contains(drawing.url) { selectedURLs.remove(drawing.url) }
        else { selectedURLs.insert(drawing.url) }
        WKInterfaceDevice.current().play(.click)
        tutorial.record(selectedURLs.count >= 2 ? .selectedDrawings : .deselectedDrawings)
    }

    private func deleteSelectedDrawings() {
        for drawing in selectedDrawings {
            _ = controller.delete(drawing, in: galleryFolder)
        }
        focusedDrawing = nil
        isSelecting = false
        selectedURLs = []
        WKInterfaceDevice.current().play(.click)
    }

    private func handleRemoteDeletions() {
        guard galleryFolder == nil else { return }
        controller.reload()
        if let pendingDeletion, !drawings.contains(where: { $0.id == pendingDeletion.id }) {
            self.pendingDeletion = nil
        }
        if let focusedDrawing, !drawings.contains(where: { $0.id == focusedDrawing.id }) {
            self.focusedDrawing = nil
            returnToGrid()
        }
    }

    private func tapThumbnail(_ drawing: CanvasExport) {
        if isSelecting {
            GalleryTapProbe.shared.tap(source: "grid", result: "select")
            toggleSelection(drawing)
            return
        }
        guard tutorial.allowsGalleryZoom else {
            GalleryTapProbe.shared.tap(source: "grid", result: "blocked (tutorial)")
            #if DEBUG
            WatchGalleryDiagnostics.shared.tap(drawing.url, source: "grid", result: "tutorial")
            #endif
            return
        }
        #if DEBUG
        WatchGalleryDiagnostics.shared.tap(drawing.url, source: "grid", result: zoomLevel == 0 ? "zoom 3c" : "open")
        #endif
        GalleryTapProbe.shared.tap(source: "grid",
            result: (zoomLevel == 0 ? "zoom→3c" : "open") + " #\(drawings.firstIndex { $0.id == drawing.id } ?? -1)")
        tutorial.activity()
        focusedDrawing = drawing
        gridStorage.focusSource = "tap"
        if zoomLevel == 0 { setZoom(1) }
        else { open(drawing) }
    }

    /// The native grid ignores taps while the compositor is mounted, so a second tap
    /// mid-animation used to be lost. A tap on the zoom's photo zooms on at once; one on
    /// another photo is queued and replayed as soon as the grid returns.
    private func tapDuringZoom(at point: CGPoint) {
        let url = gridZoom.url(at: point)
        func record(_ result: String) {
            let phase = gridZoom.isSettling ? "settle→\(gridZoom.heading)c"
                : gridZoom.pendingCommit.map { "restore \($0.columns)c" } ?? "input"
            GalleryTapProbe.shared.tap(source: "overlay \(phase) pos \((Double(gridZoom.position) * 100).rounded() / 100)",
                                       result: result)
            GallerySignpostTracker.shared.note("tap \(result) during \(gridZoom.isSettling ? "settle" : gridZoom.pendingCommit != nil ? "restore" : "input")")
            #if DEBUG
            WatchGalleryDiagnostics.shared.tap(url, source: "zoom \(gridZoom.debugPhase)", result: result)
            #endif
        }
        guard !isSelecting, tutorial.allowsGalleryZoom else { return record("blocked") }
        // Already heading to the photo screen: nothing further to zoom into.
        guard gridZoom.heading != 1 else { return record("ignored→1c") }
        guard let url else { return record("miss") }
        tutorial.activity()
        // The zoom's own photo under the finger: on to the next density in this session at
        // once, as Back does when zooming out. Queued, the tap waited for the landing, the
        // restore and a new zoom's first frame (device log 2026-12-14: 450–710 ms after the
        // tap, against 30 ms for Back's retarget). Another photo still waits in the queue.
        if url == gridZoom.target {
            let destination = gridZoom.heading == 5 ? 3 : 1
            if destination == 1, gridZoom.baseColumns == 5 { gridZoom.passesThreeColumns = true }
            // The newer tap supersedes one waiting for the old destination, as Back does.
            if queuedTap != nil { GalleryTapProbe.shared.queueCleared(reason: "tap retarget") }
            queuedTap = nil
            record("retarget→\(destination)c")
            let started = ProcessInfo.processInfo.systemUptime
            gridStorage.focusSource = "tap retarget"
            gridZoom.settle(to: destination, reduceMotion: reduceMotion)
            playZoomClick()
            GalleryTapProbe.shared.zoomStarted("retarget→\(destination)c",
                syncMS: (ProcessInfo.processInfo.systemUptime - started) * 1000)
            return
        }
        queuedTap = (url, gridZoom.sessionID)
        record("queued")
    }

    private func replayQueuedTap(session: UUID?) {
        guard let tap = queuedTap else { return }
        queuedTap = nil
        let url = tap.url
        // A tap from a zoom that was reset (size change, error) must not fire later.
        guard tap.session == session, !isTransitioning else {
            GalleryTapProbe.shared.replayed(result: "dropped")
            #if DEBUG
            WatchGalleryDiagnostics.shared.replayed(result: "dropped")
            #endif
            return
        }
        guard let url else {
            GalleryTapProbe.shared.replayed(result: "back")
            #if DEBUG
            WatchGalleryDiagnostics.shared.replayed(result: "back")
            #endif
            goBack()
            return
        }
        guard !showsFullscreen, let drawing = drawings.first(where: { $0.url == url }) else {
            GalleryTapProbe.shared.replayed(result: "dropped")
            #if DEBUG
            WatchGalleryDiagnostics.shared.replayed(result: "dropped")
            #endif
            return
        }
        GalleryTapProbe.shared.replayed(result: zoomLevel == 0 ? "zoom→3c" : "open")
        #if DEBUG
        WatchGalleryDiagnostics.shared.replayed(result: zoomLevel == 0 ? "zoom 3c" : "open")
        #endif
        focusedDrawing = drawing
        gridStorage.focusSource = "queued tap"
        if zoomLevel == 0 { setZoom(1) }
        else { open(drawing) }
    }

    private func goBack() {
        guard !isLoading else { return }
        guard tutorial.allowsGalleryBack else { return }
        tutorial.activity()
        // Back first returns a zoomed photo to fit, keeping the photo open.
        if showsFullscreen, !isTransitioning, photoZoom.isZoomed {
            resetPhotoZoom(animated: true)
            WKInterfaceDevice.current().play(.click)
            return
        }
        guard !isTransitioning else { return backDuringZoom() }
        GalleryTapProbe.shared.back(result: isSelecting ? "end select" : showsFullscreen
            ? "→\(returnGridLevel == 0 ? 5 : 3)c" : zoomLevel > 0 ? "→5c" : "close")
        #if DEBUG
        WatchGalleryDiagnostics.shared.back(result: isSelecting ? "end select" : showsFullscreen
            ? "→\(returnGridLevel == 0 ? 5 : 3)c" : zoomLevel > 0 ? "→5c" : "close")
        #endif
        if isSelecting { setSelecting(false); return }
        if showsFullscreen { setZoom(returnGridLevel) }
        else if zoomLevel > 0 { setZoom(zoomLevel - 1) }
        else { onClose() }
    }

    /// Back while the compositor owns input. The zoom target does not matter for
    /// zooming out, so retarget the running settlement at once (as the Crown does)
    /// instead of waiting for the restore. Only leaving the gallery waits.
    private func backDuringZoom() {
        let heading = gridZoom.heading
        let destination: Int
        switch heading {
        case 1:
            let base = gridZoom.baseColumns
            // After a tap that went on from 3 columns, Back undoes that step only.
            destination = base == 1 ? (returnGridLevel == 0 ? 5 : 3) : gridZoom.passesThreeColumns ? 3 : base
        case 3: destination = 5
        default:
            GalleryTapProbe.shared.queueCleared(reason: "Back (queued close)")
            GalleryTapProbe.shared.back(result: "queued close during zoom")
            queuedTap = (nil, gridZoom.sessionID)
            GallerySignpostTracker.shared.note("back queued close")
            #if DEBUG
            WatchGalleryDiagnostics.shared.back(result: "queued close (\(gridZoom.debugPhase))")
            #endif
            return
        }
        // A newer Back supersedes a tile tap waiting for the old destination.
        if queuedTap != nil { GalleryTapProbe.shared.queueCleared(reason: "Back") }
        queuedTap = nil
        GalleryTapProbe.shared.back(result: "retarget \(heading)c→\(destination)c during zoom")
        #if DEBUG
        WatchGalleryDiagnostics.shared.back(result: "retarget \(heading)c→\(destination)c (\(gridZoom.debugPhase))")
        #endif
        GallerySignpostTracker.shared.note("back retarget \(heading)c→\(destination)c")
        gridZoom.settle(to: destination, reduceMotion: reduceMotion)
        playZoomClick()
    }

    @MainActor
    private func restoreGridZoom(size: CGSize, navigationHeight: CGFloat) async {
        guard let commit = gridZoom.pendingCommit else { return }
        MenuGalleryTransitionDiagnostics.shared.mark("restore", awaitsFrame: true)
        GallerySignpostTracker.shared.restoreBegan(columns: commit.columns, shortcut: commit.anchorY == -1)
        #if DEBUG
        if GalleryDebug.isEnabled {
            WatchGalleryDiagnostics.shared.restoreAt = ProcessInfo.processInfo.systemUptime
            WatchGalleryDiagnostics.shared.restoreAttempts = 0
            WatchGalleryDiagnostics.shared.restoreReady = false
            WatchGalleryDiagnostics.shared.restoreError = 0
        }
        #endif
        if commit.columns == 1 {
            guard let drawing = drawings.first(where: { $0.id == gridZoom.target }) else {
                gridZoom.reset()
                return
            }
            let alreadyDisplayed = showsFullscreen && selectedDrawing?.url == drawing.url && displayedBitmap != nil
            MenuGalleryTransitionDiagnostics.shared.mark(alreadyDisplayed ? "pager kept" : "pager", awaitsFrame: true)
            GallerySignpostTracker.shared.restoreFinished(alreadyDisplayed ? "pager kept" : "pager image")
            if GalleryHandOffProbe.shared.isRecording {
                let px = GalleryHandOffProbe.pixels
                let pageCache = GalleryPageImageCache.shared.bitmap(for: .page(url: drawing.url, viewport: size,
                                                                               displayScale: displayScale))
                let preview = GalleryPreviewStore.shared.slot(for: drawing.url).preview != nil
                GalleryHandOffProbe.shared.restore(columns: 1, details:
                    "transition \(px(gridZoom.bitmaps[drawing.url])), zoom loads \(gridZoom.loadingComplete ? "done" : "RUNNING")"
                    + ", page cache \(px(pageCache)), preview \(preview ? "yes" : "NO")"
                    + (alreadyDisplayed ? ", pager kept (displayed \(px(displayedBitmap)))"
                        : (showsFullscreen ? ", pager shown, other page" : ", pager created now") + ", photo backdrop on"))
            }
            withoutAnimation {
                // A double tap from 5 columns opens the photo in one session; Back still
                // returns through 3 columns, as it did when each tap was its own zoom.
                returnGridLevel = gridZoom.baseColumns == 5 && !gridZoom.passesThreeColumns ? 0 : 1
                focusedDrawing = drawing
                gridStorage.focusSource = "pager"
                selectedDrawing = drawing
                transitionBitmap = gridZoom.bitmaps[drawing.url]
                pagerBackdrop = alreadyDisplayed ? nil : gridZoom.bitmaps[drawing.url]
                zoomLevel = fullscreenLevel
                showsFullscreen = true
            }
            if alreadyDisplayed {
                completeGridZoom()
                return
            }
            // The overlay stays until the selected page reports its image drawn into a frame
            // (`pageDrawn`). Should that report never come, the photo is shown anyway.
            do { try await Task.sleep(for: .milliseconds(Self.pageDrawTimeoutMS)) } catch { return }
            guard gridZoom.pendingCommit?.id == commit.id else { return }
            GalleryHandOffProbe.shared.note("⚠︎PAGE DRAW TIMEOUT \(Self.pageDrawTimeoutMS)ms")
            completeGridZoom()
            return
        }
        MenuGalleryTransitionDiagnostics.shared.mark("grid \(commit.columns)c", awaitsFrame: true)
        // Same columns and leading as the grid underneath: the restore only scrolls it, like a
        // finger would, so it does not wait for the new rows' images (device log: a restore
        // after a pan waited 141 ms on them while the next flicks kept restarting it).
        let onlyScrolls = !showsFullscreen && commit.columns == columnCount && commit.leading == leadingSlots
        if GalleryHandOffProbe.shared.isRecording {
            GalleryHandOffProbe.shared.restore(columns: commit.columns, details:
                (commit.anchorY == -1 ? "original grid kept" : onlyScrolls ? "only scrolls" : "relayout")
                + (showsFullscreen ? ", pager removed now" : "") + ", grid offset \(Int(scroller.currentOffset.rounded()))")
        }
        if commit.anchorY != -1 {
            gridZoom.nativeLayoutWillChange()
        }
        if commit.anchorY != -1, !onlyScrolls {
            // The new column count resizes every built tile: keep only the screen built
            // until the hand-back, then widen the prefetch a row per frame.
            gridStorage.narrowRetention(row: GalleryZoomRules.side(commit.columns, width: size.width)
                + GalleryZoomRules.spacing)
        }
        withoutAnimation {
            showsFullscreen = false
            selectedDrawing = nil
            zoomLevel = commit.columns == 5 ? 0 : 1
            returnGridLevel = zoomLevel
            leadingSlots = commit.leading
            if let target = gridZoom.target {
                focusedDrawing = drawings.first { $0.url == target }
                // The zoom's own target, not the committed (centered) tile: after a pan
                // they differ. The hand-off line checks it against the center.
                gridStorage.focusSource = "restore"
            }
        }
        if commit.anchorY == -1 {
            completeGridZoom()
            return
        }
        // The tile's row in the new layout: the grid is placed exactly, no anchor search.
        let restoredSide = GalleryZoomRules.side(commit.columns, width: size.width)
        let restoredY = drawings.firstIndex(where: { $0.id == commit.target }).map {
            CGFloat(($0 + commit.leading) / commit.columns) * (restoredSide + GalleryZoomRules.spacing)
        }
        var attempt = 0
        while !Task.isCancelled {
            guard !Task.isCancelled, gridZoom.pendingCommit?.id == commit.id else { return }
            // Repeated until the new height is measured: the first try may clamp to the old one.
            if let restoredY { scroller.scroll(contentY: restoredY, toViewportY: commit.viewportTop) }
            attempt += 1
            GallerySignpostTracker.shared.restoreAttempt()
            MenuGalleryTransitionDiagnostics.shared.count("try")
            #if DEBUG
            if GalleryDebug.isEnabled { WatchGalleryDiagnostics.shared.restoreAttempts = attempt }
            #endif
            do { try await Task.sleep(for: .milliseconds(16)) } catch { return }
            guard gridZoom.pendingCommit?.id == commit.id else { continue }
            guard let frame = thumbnailFrames[commit.target] else {
                GallerySignpostTracker.shared.restoreWaited(for: "no frame")
                continue
            }
            let side = GalleryZoomRules.side(commit.columns, width: size.width)
            guard abs(frame.width - side) < 1 else {
                GallerySignpostTracker.shared.restoreWaited(for: "old size")
                continue
            }
            let visible = thumbnailFrames.filter {
                $0.value.maxY > 0 && $0.value.minY < size.height
            }
            let prepared = onlyScrolls || gridZoom.loadingComplete
                || visible.keys.allSatisfy { thumbnailBitmaps[$0] != nil }
            #if DEBUG
            if GalleryDebug.isEnabled {
                WatchGalleryDiagnostics.shared.restoreError = frame.minY - commit.viewportTop
                WatchGalleryDiagnostics.shared.restoreReady = prepared
            }
            #endif
            if abs(frame.minY - commit.viewportTop) < 1, prepared {
                MenuGalleryTransitionDiagnostics.shared.mark("aligned \(attempt)")
                GallerySignpostTracker.shared.restoreFinished("aligned")
                completeGridZoom()
                return
            }
            GallerySignpostTracker.shared.restoreWaited(for: abs(frame.minY - commit.viewportTop) >= 1
                ? (prepared ? "offset" : "offset+images") : "images")
            if attempt >= 4, prepared, frame.maxY > navigationHeight, frame.minY < size.height {
                MenuGalleryTransitionDiagnostics.shared.mark("visible \(attempt)")
                GallerySignpostTracker.shared.restoreFinished("visible, not aligned")
                completeGridZoom()
                return
            }
        }
    }

    private func beginGridZoom(target: CanvasExport) {
        guard !gridZoom.active else { return }
        // Timing log: whether the grid was still moving, and how old the tile frames the
        // zoom captures are (they lag the grid drawn during inertia).
        let scrollNote: String
        if GallerySignposts.logsTiming {
            let state = scroller.isDragging ? "drag" : scroller.motion != nil ? "inertia" : "idle"
            let before = scroller.currentOffset
            let age = (ProcessInfo.processInfo.systemUptime - gridStorage.framesUpdatedAt) * 1000
            scrollNote = "scroll \(state) at \(Int(before.rounded())), frames \(Int(age.rounded()))ms old"
        } else {
            scrollNote = ""
        }
        // A zoom during inertia starts from the tiles on screen now.
        // A zoom during an edge's bounce: the grid returns inside its range now, so the zoom
        // starts from the tiles where the grid will be, not where the bounce drew them (device
        // logs: the original grid came back 5–9 pt off at the hand-off).
        let edgeJump = scroller.stop()
        // Debug HUD (Debug info on screen): this zoom's events and its frames over 25 ms.
        MenuGalleryTransitionDiagnostics.shared.begin(origin: "begin",
            title: "ZOOM from \(showsFullscreen ? 1 : columnCount)c")
        var cached = thumbnailBitmaps
        if let displayedBitmap, displayedBitmap.url == target.url { cached[target.url] = displayedBitmap }
        let drawnFrame = thumbnailFrames[target.id] ?? .zero
        let frame = drawnFrame == .zero ? .zero : drawnFrame.offsetBy(dx: 0, dy: -edgeJump)
        let modelStarted = MenuGalleryTransitionDiagnostics.shared.clock()
        defer {
            MenuGalleryTransitionDiagnostics.shared.measure("begin", since: modelStarted)
            MenuGalleryTransitionDiagnostics.shared.mark("model", awaitsFrame: true)
        }
        gridZoom.begin(images: drawings.map(\.url), target: target.url,
            baseColumns: showsFullscreen ? 1 : columnCount, baseLeading: showsFullscreen ? 0 : leadingSlots,
            sourceFrame: frame, viewport: galleryViewport, topInset: galleryTopInset,
            bottomInset: tutorialHintReservedHeight + 12, layout: imageLayout,
            cached: cached, favorites: Set(drawings.filter(\.isFavorite).map(\.url)), crown: crownPosition)
        if GallerySignposts.logsTiming, gridZoom.active, let index = drawings.firstIndex(where: { $0.id == target.id }) {
            let source = selectedDrawing?.id == target.id ? "selected"
                : gridStorage.focusedDrawing?.id == target.id ? "focus:\(gridStorage.focusSource)" : "other"
            let nearest = showsFullscreen ? nil : gridStorage.nearestToCenter()
                .flatMap { id in drawings.firstIndex { $0.id == id } }
            GallerySignpostTracker.shared.zoomTarget(index: index, source: source,
                frame: frame,
                viewportHeight: galleryViewport.height, nearestIndex: nearest, focal: gridZoom.focalText,
                scroll: scrollNote + (abs(edgeJump) >= 0.5 ? ", edge bounce cut \(Int(edgeJump.rounded()))pt" : ""))
        }
        resetPhotoZoom()
        isCleanViewing = false
        collapseMorphs()
    }

    private func setZoom(_ level: Int) {
        guard !isTransitioning, let target = selectedDrawing ?? focusedDrawing ?? drawings.first else { return }
        let started = ProcessInfo.processInfo.systemUptime
        beginGridZoom(target: target)
        gridZoom.settle(to: level == 0 ? 5 : 3, reduceMotion: reduceMotion)
        playZoomClick()
        GalleryTapProbe.shared.zoomStarted("zoom→\(level == 0 ? 5 : 3)c",
            syncMS: (ProcessInfo.processInfo.systemUptime - started) * 1000)
    }

    private func updateCrownZoom(_ value: Double) {
        #if DEBUG
        if GalleryDebug.isEnabled {
            let reason = isLoading ? "loading" : pendingDeletion != nil ? "delete" :
                !tutorial.allowsGalleryZoom ? "tutorial" : "accepted"
            WatchGalleryDiagnostics.shared.crown(value, result: reason)
        }
        #endif
        guard !isLoading, pendingDeletion == nil, !isSelecting, tutorial.allowsGalleryZoom else {
            let reason = isLoading ? "loading" : pendingDeletion != nil ? "delete" : isSelecting ? "selecting" : "tutorial"
            GallerySignpostTracker.shared.crownTick(position: Double(gridZoom.position), route: "ignored:" + reason)
            return
        }
        tutorial.activity()
        // On the settled photo, turning in (or any turn while zoomed) zooms the photo;
        // turning out from the fitted photo still zooms out to the grid.
        if showsFullscreen, !gridZoom.active, !tutorial.isActive, let bitmap = displayedBitmap,
           bitmap.url == selectedDrawing?.url {
            let delta = value - crownPosition
            if crownTurnZoomsPhoto || photoZoom.isZoomed || delta > 0 {
                crownTurnZoomsPhoto = true
                crownPosition = value
                var zoom = photoZoom
                // A click marks reaching 8× or the fitted photo.
                if zoom.zoom(byCrown: delta, imageSize: bitmap.originalSize, viewport: galleryViewport) {
                    WKInterfaceDevice.current().play(.click)
                }
                withoutAnimation { photoZoom = zoom }
                GallerySignpostTracker.shared.crownTick(position: 2, route: "photo")
                return
            }
        }
        let delta = value - crownPosition
        // Past 5 columns the Crown's inertia sends shrinking outward steps for up to a second
        // after the finger leaves (device logs: |Δ| 0.2–0.5 down to 0.001, all outward), and
        // its idle callback waits for them: 7×7 stayed on screen 0.7–2.3 s. The first small
        // outward step there snaps back; the rest of the tail is dropped.
        let inertiaStep = delta < 0 && -delta < Self.crownInertiaStep
        if gridStorage.swallowsCrownInertia {
            // A higher bar to resume than to snap back: the tail hovered around 0.05 and
            // flipped between the two every 25 ms (device log: −0.073, −0.045, −0.062…).
            if delta <= 0, -delta < Self.crownResumeStep {
                crownPosition = value
                if gridZoom.active { gridZoom.absorbCrown(value) }
                GallerySignpostTracker.shared.crownTick(position: Double(gridZoom.position),
                    route: "ignored:inertia", delta: delta)
                return
            }
            gridStorage.swallowsCrownInertia = false
            GallerySignpostTracker.shared.note("crown turns again (Δ \((delta * 1000).rounded() / 1000))")
        }
        // After the inertia check: a step of the tail must not open a zoom. It used to, after
        // every hand-off, and that zoom had no destination: it stayed at 5 columns with the
        // grid's scroller disabled, so the finger panned it instead of scrolling.
        if !gridZoom.active {
            guard let target = selectedDrawing ?? focusedDrawing ?? drawings.first else { return }
            beginGridZoom(target: target)
        }
        if gridZoom.active, inertiaStep, gridZoom.position < 0 {
            gridStorage.swallowsCrownInertia = true
            crownPosition = value
            gridZoom.absorbCrown(value)
            GallerySignpostTracker.shared.crownTick(position: Double(gridZoom.position),
                route: "ignored:inertia", delta: delta)
            GallerySignpostTracker.shared.note("crown inertia (Δ \((delta * 1000).rounded() / 1000)) → snap back")
            gridZoom.settle(to: 5, reduceMotion: reduceMotion)
            return
        }
        gridZoom.updateCrown(value)
        crownPosition = value
        GallerySignpostTracker.shared.crownTick(position: Double(gridZoom.position), route: "grid",
            delta: delta, focal: gridZoom.focalText, panned: gridZoom.offsetY != 0)
    }

    private func settleCrownZoom() {
        #if DEBUG
        if GalleryDebug.isEnabled { WatchGalleryDiagnostics.shared.crownIdleEvents += 1 }
        #endif
        crownTurnZoomsPhoto = false
        GallerySignpostTracker.shared.crownIdle(position: Double(gridZoom.position))
        // The snap back already settles (or has handed back): settling again would restart
        // it with the slow return-to-base timing.
        if gridStorage.swallowsCrownInertia {
            gridStorage.swallowsCrownInertia = false
            if !gridZoom.active {
                // The reset the hand-off skipped while the Crown still moved.
                crownPosition = Double(zoomLevel)
            } else if !gridZoom.hasDestination {
                // A zoom with nowhere to go keeps the grid's scroller off: never leave one.
                GallerySignpostTracker.shared.note("idle settles a zoom left without destination")
                gridZoom.settle(reduceMotion: reduceMotion)
            }
            return
        }
        gridZoom.settle(reduceMotion: reduceMotion)
    }

    private func photoPanGesture(viewport: CGSize) -> some Gesture {
        DragGesture(minimumDistance: 2)
            .onChanged { value in
                guard let bitmap = displayedBitmap else { return }
                let start = photoPanStart ?? photoZoom.offset
                photoPanStart = start
                var zoom = photoZoom
                zoom.pan(to: CGSize(width: start.width + value.translation.width,
                                    height: start.height + value.translation.height),
                         imageSize: bitmap.originalSize, viewport: viewport)
                withoutAnimation { photoZoom = zoom }
            }
            .onEnded { _ in photoPanStart = nil }
    }

    private func resetPhotoZoom(animated: Bool = false) {
        photoPanStart = nil
        crownTurnZoomsPhoto = false
        guard photoZoom != GalleryPhotoZoom() else { return }
        if animated && !reduceMotion {
            withAnimation(.easeInOut(duration: 0.25)) { photoZoom.reset() }
        } else {
            withoutAnimation { photoZoom.reset() }
        }
    }

    /// A Crown step outward smaller than this, past 5 columns, is the Crown's inertia.
    /// Turns by a finger measured 0.1–0.5 per step at their start.
    private static let crownInertiaStep = 0.05
    /// After a snap back, an outward step must be at least this to count as a new turn.
    private static let crownResumeStep = 0.12
    /// How long after a pan's release the hand-off still continues it with inertia.
    private static let flingHandOffWindow: TimeInterval = 0.3

    private func completeGridZoom() {
        #if DEBUG
        WatchGalleryDiagnostics.shared.zoomCompleted()
        #endif
        MenuGalleryTransitionDiagnostics.shared.mark("hand-off", awaitsFrame: true)
        // A finger moved the grid during the zoom: the start tile went with it (device logs:
        // the next zoom started 190 pt above the screen). As after a scroll, the next zoom
        // starts from the tile nearest the screen's center. (Chaining "the tile under the last
        // start point" drifted by up to half a row per zoom: 117 → 99 → 84.)
        if !showsFullscreen, gridZoom.offsetY != 0 {
            gridStorage.focusIsStale = true
        }
        if GallerySignposts.logsTiming {
            func index(_ id: URL?) -> Int? { id.flatMap { id in drawings.firstIndex { $0.id == id } } }
            let start = GallerySignpostTracker.shared.zoomTargetIndex
                .flatMap { drawings.indices.contains($0) ? thumbnailFrames[drawings[$0].id] : nil }
            // Read through `focusedDrawing`: a stale focus is recomputed from the center here.
            let focus = focusedDrawing
            let focusFrame = focus.flatMap { thumbnailFrames[$0.id] }
            let onScreen: Bool? = showsFullscreen ? nil : focusFrame.map {
                $0.maxY > gridStorage.focusTop && $0.minY < galleryViewport.height
            } ?? false
            GallerySignpostTracker.shared.handOff(focusIndex: index(focus?.id),
                focusSource: gridStorage.focusSource, focusOnScreen: onScreen,
                centerIndex: showsFullscreen ? nil : index(gridStorage.nearestToCenter()),
                columns: showsFullscreen ? 1 : columnCount, targetFrame: start)
        } else {
            GallerySignpostTracker.shared.handOff(focusIndex: nil, centerIndex: nil, columns: 1)
        }
        if GalleryHandOffProbe.shared.isRecording {
            GalleryHandOffProbe.shared.handOff(showsFullscreen
                ? "to pager, displayed \(GalleryHandOffProbe.pixels(displayedBitmap))"
                : "to grid \(columnCount)c at offset \(Int(scroller.currentOffset.rounded()))")
        }
        let session = gridZoom.sessionID
        // The overlay has no inertia: a flick released just before the hand-off goes on in the grid.
        let release = showsFullscreen ? nil : gridZoom.panRelease
        gridZoom.reset()
        if let release, ProcessInfo.processInfo.systemUptime - release.at < Self.flingHandOffWindow,
           abs(release.velocity) > 50 {
            scroller.fling(velocity: release.velocity)
            GallerySignpostTracker.shared.note("flick handed to grid \(Int(release.velocity.rounded())) pt/s")
        }
        // Not while the Crown's inertia still runs (a snap back from 7×7 hands off before it
        // ends): the Crown keeps its own value then, so the next step arrived as a jump of
        // −4…−25 and started a new zoom straight into 7×7, over and over, and the finger
        // panned those zooms instead of scrolling. The Crown's idle callback resets it.
        if !gridStorage.swallowsCrownInertia { crownPosition = Double(zoomLevel) }
        // Unlike the phone's pinch lift, a watch zoom leaves no stray tap behind,
        // so the grid accepts the next tap immediately (no 0.3 s suppression).
        replayQueuedTap(session: session)
    }

    private func open(_ drawing: CanvasExport) {
        guard !isTransitioning else { return }
        let started = ProcessInfo.processInfo.systemUptime
        focusedDrawing = drawing
        beginGridZoom(target: drawing)
        gridZoom.settle(to: 1, reduceMotion: reduceMotion)
        playZoomClick()
        GalleryTapProbe.shared.zoomStarted("open→1c",
            syncMS: (ProcessInfo.processInfo.systemUptime - started) * 1000)
    }

    /// The click of a zoom started by a tap or Back, after the overlay's first frame
    /// (`GalleryZoomClick`).
    private func playZoomClick() {
        GalleryZoomClick.shared.request()
    }

    private func returnToGrid() {
        if queuedTap != nil { GalleryTapProbe.shared.queueCleared(reason: "return to grid") }
        queuedTap = nil
        pagerBackdrop = nil
        gridZoom.reset()
        resetPhotoZoom()
        isCleanViewing = false
        showsFullscreen = false
        selectedDrawing = nil
        displayedBitmap = nil
        transitionBitmap = nil
        zoomLevel = returnGridLevel
        crownPosition = Double(returnGridLevel)
    }

    private func withoutAnimation(_ action: () -> Void) {
        var transaction = Transaction()
        transaction.disablesAnimations = true
        withTransaction(transaction, action)
    }

    private func selectPage(_ id: URL?) {
        guard tutorial.allowsGalleryPaging, !isTransitioning, id != selectedDrawing?.id,
              let drawing = drawings.first(where: { $0.id == id }) else { return }
        tutorial.activity()
        selectedDrawing = drawing
        focusedDrawing = drawing
        galleryScrollTarget = drawing.id
    }

    private func pageDisplayed(_ drawing: CanvasExport, bitmap: GalleryBitmap) {
        guard drawing.id == selectedDrawing?.id else { return }
        if gridZoom.pendingCommit?.columns == 1 {
            // Not the hand-off yet: the page was only built, not drawn (`pageDrawn`).
            GalleryHandOffProbe.shared.note("page reports displayed \(GalleryHandOffProbe.pixels(bitmap))")
            displayedBitmap = bitmap
        } else if !isTransitioning {
            displayedBitmap = bitmap
        }
    }

    /// The selected page's image is in a rendered frame: the zoom overlay can leave.
    private func pageDrawn(_ drawing: CanvasExport, bitmap: GalleryBitmap) {
        guard drawing.id == selectedDrawing?.id, gridZoom.pendingCommit?.columns == 1 else { return }
        GalleryHandOffProbe.shared.note("page drawn \(GalleryHandOffProbe.pixels(bitmap))")
        displayedBitmap = bitmap
        completeGridZoom()
    }

    /// How long the photo stays under the pager after the hand-off.
    private static let pagerBackdropHoldMS = 500

    /// The photo as the pager's page lays it out (`GalleryFullscreenPage.pageImage`).
    private func pagerBackdropImage(_ bitmap: GalleryBitmap, size: CGSize) -> some View {
        let frame = GalleryArtworkLayout.frame(imageSize: bitmap.originalSize, viewport: size, fitsViewport: true)
        return Image(decorative: bitmap.image, scale: 1)
            .resizable()
            .frame(width: frame.width, height: frame.height)
            .position(x: frame.midX, y: frame.midY)
            .frame(width: size.width, height: size.height, alignment: .topLeading)
            .allowsHitTesting(false)
            .accessibilityHidden(true)
    }

    /// Longest wait for the page's draw report before the overlay leaves anyway. Building
    /// the pager took ~105 ms plus ~100 ms of other work in device logs (2026-12-14).
    private static let pageDrawTimeoutMS = 600

    private func toggleCleanViewing() {
        guard showsFullscreen, zoomLevel == fullscreenLevel, !isTransitioning,
              !tutorial.isActive else { return }
        collapseMorphs()
        isCleanViewing.toggle()
    }

    private func setPageVisibility(_ id: URL, _ visibility: Double?) {
        // Geometry supplies the animation progress, so do not ease these updates.
        // Skip unchanged values: a write still notifies the favorite morph.
        if id == selectedDrawing?.id { GalleryHandOffProbe.shared.page(visibility: visibility) }
        guard pageVisibility.values[id] != visibility else { return }
        withoutAnimation { pageVisibility.values[id] = visibility }
    }

    private func deleteDrawing(_ drawing: CanvasExport) {
        guard controller.delete(drawing, in: galleryFolder) else { return }
        focusedDrawing = nil
        returnToGrid()
        WKInterfaceDevice.current().play(.click)
        tutorial.record(.deleted)
    }

    /// The listed drawing: a selected copy keeps the name it had when it was selected.
    private func current(_ drawing: CanvasExport) -> CanvasExport {
        drawings.first { $0.id == drawing.id } ?? drawing
    }

    private func collapseMorphs() {
        morphState.isExpanded = false
        editMorphState.isExpanded = false
    }

    /// The saved drawing's own strokes, not the open canvas: its project loads off the main
    /// thread behind the loading dim, then plays on a page of its own.
    private func playTimelapse(of drawing: CanvasExport) {
        guard !isLoading, timelapse == nil else { return }
        crownFocused = false
        drawingForTimelapse = drawing
    }

    /// The canvas size a project without one falls back to: the watch screen.
    private var timelapseViewport: CGSize {
        galleryViewport.width > 0 ? galleryViewport : WKInterfaceDevice.current().screenBounds.size
    }

    private func editDrawing(_ drawing: CanvasExport) {
        guard !isLoading else { return }
        crownFocused = false
        if needsDiscardConfirmation {
            confirmedEdit = nil
            pendingEdit = drawing
        } else {
            drawingToEdit = drawing
        }
    }

}

/// A saved drawing's project, loaded for its timelapse page.
struct GalleryTimelapse: Identifiable {
    let id: URL
    let document: CanvasDocument
}

/// The parent re-renders during the menu → gallery transition. Its closures are never
/// equal, so without this SwiftUI re-ran the 90-tile body (~300 ms) on every such update.
/// The closures only write the parent's state, so stale copies behave the same.
extension SavedDrawingsView: Equatable {
    nonisolated static func == (lhs: Self, rhs: Self) -> Bool {
        MainActor.assumeIsolated {
            lhs.tutorial === rhs.tutorial
                && lhs.galleryFolder == rhs.galleryFolder
                && lhs.initialArtworkFilename == rhs.initialArtworkFilename
                && lhs.initialBitmap === rhs.initialBitmap
                && lhs.needsDiscardConfirmation == rhs.needsDiscardConfirmation
                && lhs.isPreparingCanvas == rhs.isPreparingCanvas
                && lhs.preparationError == rhs.preparationError
                && lhs.defersThumbnails == rhs.defersThumbnails
                && lhs.transitionState === rhs.transitionState
        }
    }
}
