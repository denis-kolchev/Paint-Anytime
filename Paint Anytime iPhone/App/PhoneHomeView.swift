import PhotosUI
import StoreKit
import SwiftUI
import UniformTypeIdentifiers

@MainActor
struct PhoneHomeView: View {
    @ObservedObject var photoInbox: WatchPhotoInbox

    @AppStorage("phoneGalleryColumnCount") private var storedColumnCount = 5
    /// The app root follows this default; the watch and the iPad share changes to it.
    @AppStorage(AppLanguage.storageKey) private var languageCode = AppLanguage.defaultCode
    @State private var previewCache = PhoneGalleryPreviewCache()
    @State private var zoom = PhoneGalleryZoomController()
    @State private var imageLayout = GalleryImageLayout()
    /// Modification dates of the listed drawings, to tell an added drawing from a rewritten one.
    @State private var imageDates: [URL: Date] = [:]
    @Environment(\.displayScale) private var displayScale
    @Environment(\.colorScheme) private var colorScheme
    @State private var galleryHeaderBottom: CGFloat = 0
    /// Window-space center of the navigation bar's More button; the header
    /// title is centered on it.
    @State private var barButtonMidY: CGFloat?
    // The header's material fade extends 40 pt below its bottom edge.
    private var galleryScrollTopInset: CGFloat { galleryHeaderBottom + 40 }
    @GestureState private var isPinching = false
    @Environment(\.horizontalSizeClass) private var horizontalSizeClass
    @Environment(\.verticalSizeClass) private var verticalSizeClass
    @State private var selectedDrawing: URL?
    /// Whether the drawing opens beside the gallery; read when a widget opens one.
    @State private var showsBookLayout = false
    @State private var navigationPath: [URL] = []
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.requestReview) private var requestReview
    @State private var importingProject = false
    @State private var importingPhoto = false
    @State private var pickedPhoto: PhotosPickerItem?
    @State private var preparingPhoto = false
    /// Non-nil while a PSD is converted into a project.
    @State private var photoshopImport: PhotoshopImportStatus?
    @State private var showingInboxError = false
    @State private var projectMessage: String?
    @State private var watchDestination: PaintDeepLink?
    /// TestFlight builds open the developer's pages at launch on the `DeveloperNote`
    /// schedule, and list them in More.
    @State private var showsDeveloperNote = false
    /// Only a scheduled showing counts toward the schedule; opening them from More does not.
    @State private var developerNoteIsScheduled = false
    @State private var isTestFlight = false
    /// True when iPhone Duo puts its vertical bar on the leading edge, as when
    /// folded in landscape. The More button then stays beside the title.
    @State private var verticalBarIsLeading = false
    /// What the system covers at the top corners, like iPhone Duo's time and
    /// Wi-Fi at the top right, which add no side safe-area inset.
    @State private var topOcclusion = PhoneTopOcclusion()
    @Environment(\.layoutDirection) private var layoutDirection
    private var columnOptions: [Int] { PhoneGalleryZoomController.columnOptions }
    private var columnCount: Int { columnOptions.contains(storedColumnCount) ? storedColumnCount : 5 }

    /// Current gallery values for the zoom controller's entry points.
    private var zoomContext: PhoneGalleryZoomContext {
        PhoneGalleryZoomContext(
            images: photoInbox.images, columnCount: columnCount, imageLayout: imageLayout,
            previewCache: previewCache, displayScale: displayScale, colorScheme: colorScheme,
            reduceMotion: reduceMotion, topInset: galleryScrollTopInset,
            setColumnCount: { storedColumnCount = $0 })
    }

    var body: some View {
        GeometryReader { container in
            let divisionX = bookDivisionX(in: container)
            let showsBook = divisionX != nil
            let showsDrawing = showsBook && selectedDrawing != nil
            // Keep both panes in one stable container while the gallery width
            // changes. The detail pane slides independently from the right edge.
            ZStack(alignment: .leading) {
                NavigationStack(path: $navigationPath) {
                    galleryViewport(showsBook: showsBook)
            // Artwork may extend beneath every system safe area; the header
            // keeps its own safe-area placement and material backdrop.
            .ignoresSafeArea(.container, edges: .all)
            .onChange(of: selectedDrawing != nil) { _, _ in
                resetGalleryZoom()
            }
            .navigationDestination(for: URL.self) { url in
                PhoneDrawingView(url: url, inbox: photoInbox)
            }
            .onReceive(photoInbox.$images) { images in
                // A sync can replace PNG contents without changing its URL.
                if let selectedDrawing, !images.contains(selectedDrawing) {
                    self.selectedDrawing = nil
                }
                // A sync can rewrite a file under the same URL: only then is everything
                // decoded again. Drawings arriving from the watch keep the tiles already shown.
                let dates = Self.modificationDates(of: images)
                let rewritten = images.contains { url in
                    imageDates[url].map { $0 != dates[url] } ?? false
                }
                imageDates = dates
                imageLayout = GalleryImageLayout(images: images, reusing: rewritten ? nil : imageLayout)
                // Low-res snapshots fill tiles until sharp previews decode.
                GalleryPreviewStore.shared.prepare(urls: images, displayScale: displayScale,
                                                   delay: .zero, revalidate: rewritten)
                if rewritten {
                    previewCache.invalidate()
                    previewCache = PhoneGalleryPreviewCache()
                }
                if zoom.pinchTarget != nil, images != zoom.zoomSnapshot { resetGalleryZoom() }
                previewCache.preparationPaused = zoom.pinchTarget != nil
            }
            .onDisappear { resetGalleryZoom() }
            // Restarts when the app or the gallery stops being in front, so the
            // request never interrupts a drawing.
            .task(id: scenePhase == .active && navigationPath.isEmpty && selectedDrawing == nil && !showsDeveloperNote) {
                await requestReviewIfDue()
            }
            .navigationTitle("Watch Gallery")
            // The More menu is a system bar item so iPhone Duo can move it into
            // the vertical bar below the status icons, like the drawing actions.
            // The header below draws the title, so the bar shows only the button.
            // A leading vertical bar would put it before the title instead.
            .toolbar {
                if !verticalBarIsLeading {
                    ToolbarItem(placement: .topBarTrailing) {
                        galleryMoreMenu
                    }
                }
            }
            // Without its item the bar would only cover the header button.
            .toolbar(verticalBarIsLeading ? .hidden : .visible, for: .navigationBar)
            .phoneGalleryBarTitleHidden()
            .navigationBarTitleDisplayMode(.inline)
            .toolbarBackground(.hidden, for: .navigationBar)
            // Keep artwork beneath the status area and header. An inset
            // reserves a separate top region and shifts the gallery viewport.
            .overlay(alignment: .top) {
                // The visible navigation bar adds its height to the top safe
                // area, so with the bar's button the header ignores that area
                // and centers the title on the button instead.
                let titleMidY = verticalBarIsLeading ? nil : barButtonMidY
                let startsAtWindowTop = titleMidY != nil
                PhoneGalleryHeader(menu: verticalBarIsLeading ? galleryMoreMenu : nil,
                                   titleMidY: titleMidY,
                                   leadingReserve: layoutDirection == .rightToLeft
                                       ? topOcclusion.right : topOcclusion.left)
                    // The header's bottom edge in window space; the gallery
                    // viewport starts at the window top. Ignoring the top safe
                    // area draws the header from the window top, but its reported
                    // frame keeps the bar's offset (about 116 pt on iPhone), which
                    // left that much empty space above the grid. The header pads
                    // its title from the window top, so its height is its bottom.
                    .onGeometryChange(for: CGFloat.self) { header in
                        startsAtWindowTop ? header.size.height : header.frame(in: .global).maxY
                    } action: { bottom in
                        if galleryHeaderBottom != bottom { galleryHeaderBottom = bottom }
                    }
                    .ignoresSafeArea(.container, edges: startsAtWindowTop ? .top : [])
                    .background {
                        // The bar turns the menu into a UIKit bar button, so it
                        // cannot be measured; it is centered in the bar instead.
                        if !verticalBarIsLeading {
                            PhoneNavigationBarMidYReader(midY: $barButtonMidY)
                                .allowsHitTesting(false)
                                .accessibilityHidden(true)
                        }
                    }
            }
            .overlay(alignment: .bottom) {
                if let photoshopImport {
                    PhotoshopImportProgressView(status: photoshopImport)
                        .padding(.bottom, container.safeAreaInsets.bottom + 12)
                        .transition(.move(edge: .bottom).combined(with: .opacity))
                } else if watchIsSending || cloudActivity.isActive {
                    VStack(spacing: 8) {
                        if watchIsSending { watchIndicator }
                        if cloudActivity.isActive { cloudIndicator }
                    }
                    .padding(.bottom, container.safeAreaInsets.bottom + 12)
                    .transition(.move(edge: .bottom).combined(with: .opacity))
                    .allowsHitTesting(false)
                }
            }
            .animation(reduceMotion ? nil : .smooth(duration: 0.3), value: photoshopImport != nil)
            .animation(reduceMotion ? nil : .smooth(duration: 0.3), value: watchIsSending)
            .animation(reduceMotion ? nil : .smooth(duration: 0.3), value: cloudActivity.isActive)
            .refreshable { photoInbox.synchronize() }
            .fileImporter(isPresented: $importingProject, allowedContentTypes: [.paintAnytimeProject, .photoshopImage, .jpeg, .json]) { result in
                switch result {
                case .success(let url): importProject(url)
                case .failure(let error): projectMessage = error.localizedDescription
                }
            }
            .photosPicker(isPresented: $importingPhoto, selection: $pickedPhoto, matching: .images)
            .task(id: pickedPhoto) { await importPickedPhoto() }
            .alert("Project", isPresented: Binding(get: { projectMessage != nil }, set: { if !$0 { projectMessage = nil } })) {
                Button("OK") { projectMessage = nil }
            } message: { Text(projectMessage ?? "") }
            // Alert bindings only update local presentation state. Clear the model
            // from onChange, outside SwiftUI's presentation binding update.
            .onChange(of: photoInbox.errorMessage, initial: true) { _, error in
                showingInboxError = error != nil
            }
            .onChange(of: showingInboxError) { _, presented in
                if !presented { photoInbox.clearError() }
            }
            .alert("Could not complete action", isPresented: $showingInboxError) {
                if photoInbox.photoPermissionRequiresSettings {
                    Button("Open Settings", action: openSettings)
                }
                Button("OK", role: .cancel) { showingInboxError = false }
            } message: { Text(photoInbox.errorMessage ?? "") }
                }
                .frame(width: showsDrawing ? (divisionX ?? container.size.width) : container.size.width)
                .ignoresSafeArea(.container, edges: .vertical)
                .clipped()
                if let divisionX, let url = selectedDrawing {
                    NavigationStack {
                        PhoneDrawingView(url: url, inbox: photoInbox, closeDrawing: closeSelectedDrawing)
                        .id(url)
                    }
                    .frame(width: container.size.width - divisionX)
                    .ignoresSafeArea(.container, edges: .bottom)
                    .clipped()
                    .overlay(alignment: .leading) {
                        Rectangle()
                            .fill(Color(uiColor: .separator))
                            .frame(width: 1 / displayScale)
                            .allowsHitTesting(false)
                    }
                    .offset(x: divisionX)
                    .transition(reduceMotion ? .opacity : .move(edge: .trailing))
                    .zIndex(1)
                }
            }
            .frame(width: container.size.width, height: container.size.height, alignment: .leading)
            .clipped()
            .background {
                if #available(iOS 27.1, *) {
                    PhoneVerticalBarEdgeReader(isLeading: $verticalBarIsLeading,
                                               topOcclusion: $topOcclusion)
                }
            }
            .onChange(of: showsBook) { _, expanded in
                moveSelection(toBook: expanded)
            }
            .onChange(of: showsBook, initial: true) { _, expanded in
                showsBookLayout = expanded
            }
            .onChange(of: container.size) { _, _ in
                resetGalleryZoom()
            }
        }
        // The clipped panes must include the status-bar region as well as the
        // home-indicator region; otherwise their top edge leaves a blank strip.
        .ignoresSafeArea(.container, edges: .all)
        .onOpenURL(perform: openURL)
        .accessibilityHidden(watchDestination != nil)
        .task {
            // The launch day counts before the check, whichever of this and onChange runs first.
            DeveloperNote.recordActiveDay()
            isTestFlight = await DeveloperNote.isTestFlight()
            if await DeveloperNote.isDue() {
                developerNoteIsScheduled = true
                showsDeveloperNote = true
            }
        }
        .onChange(of: scenePhase, initial: true) { _, phase in
            if phase == .active { DeveloperNote.recordActiveDay() }
        }
        .fullScreenCover(isPresented: $showsDeveloperNote) {
            PhoneDeveloperNoteView {
                if developerNoteIsScheduled { DeveloperNote.markShown() }
                developerNoteIsScheduled = false
                showsDeveloperNote = false
            }
        }
        .overlay {
            if let watchDestination {
                PhoneWatchDestinationView(destination: watchDestination) {
                    self.watchDestination = nil
                }
            }
        }
    }

    /// The scrolling grid, its zoom overlay and the gestures that drive it.
    /// Kept in this view because `isPinching` and the scroll proxy live here.
    private func galleryViewport(showsBook: Bool) -> some View {
            GeometryReader { geometry in
                let width = geometry.size.width
                let height = geometry.size.height
                ScrollViewReader { scrollProxy in
                ZStack {
                ScrollView {
                    if photoInbox.images.isEmpty,
                       !photoInbox.hasLoaded || watchIsSending || cloudActivity.isActive {
                        // Not listed yet, or the first drawings are on their way; the
                        // indicator at the bottom says what is coming.
                        ProgressView()
                            .frame(maxWidth: .infinity)
                            .padding(.top, 120)
                    } else if photoInbox.images.isEmpty {
                        PhoneGalleryEmptyState { photoInbox.synchronize() }
                    } else {
                        PhoneGalleryGrid(
                            images: photoInbox.images, columnCount: columnCount,
                            leadingSlots: zoom.leadingSlots, width: width,
                            previewCache: previewCache, imageLayout: imageLayout,
                            isZooming: zoom.pinchTarget != nil,
                            pendingZoomTarget: zoom.pendingZoomTarget) { url in
                            openDrawing(url, besideGallery: showsBook)
                        }
                    }
                }
                // Rest the grid below the header and its blur fade, so the first
                // row is never covered by the title, buttons or material.
                // Tile coordinates remain relative to the unpadded grid.
                .contentMargins(.top, galleryScrollTopInset, for: .scrollContent)
                // While Canvas is visible it owns both scale and translation.
                // Raw one-finger movement below pans it immediately; the hidden
                // native grid must not scroll in a different coordinate system.
                .scrollDisabled(zoom.pinchTarget != nil || zoom.hasTwoFingerContact || isPinching)
                // Let scrolling artwork remain visible through the header material.
                .scrollClipDisabled()
                }
                .overlay(alignment: .topLeading) {
                    if zoom.pinchTarget != nil {
                        PhoneGalleryZoomOverlay(
                            presentation: zoom.zoomPresentation, slots: zoom.zoomSlots,
                            previews: zoom.zoomPreviews,
                            lowResPreviews: zoom.zoomLowResPreviews,
                            previewArrivals: zoom.zoomPreviewArrivals,
                            sideBackdrops: zoom.zoomSideBackdrops, sideBackdropFrame: zoom.zoomSideBackdropFrame,
                            viewportInsets: geometry.safeAreaInsets)
                    }
                }
                .highPriorityGesture(
                    MagnifyGesture(minimumScaleDelta: 0)
                        .updating($isPinching) { _, active, _ in active = true }
                        .onChanged { value in
                            zoom.magnifyChanged(startAnchor: value.startAnchor, magnification: value.magnification,
                                                width: width, viewportHeight: height, context: zoomContext)
                        }
                        .onEnded { value in
                            zoom.magnifyEnded(startAnchor: value.startAnchor, magnification: value.magnification,
                                              width: width, viewportHeight: height, context: zoomContext)
                        }
                )
                .onChange(of: isPinching) { _, active in
                    guard !active else { return }
                    zoom.pinchEnded(width: width, viewportHeight: height,
                                    isPinching: { isPinching }, context: zoomContext)
                }
                .overlay {
                    // The observer sits on the window. While a drawing is pushed
                    // on top, the gallery stays alive beneath it and would start
                    // its own zoom from a pinch on the drawing.
                    if navigationPath.isEmpty {
                    PhoneGalleryTouchOverlay(onMovement: { positions in
                        zoom.touchesMoved(positions, width: width, viewportHeight: height, context: zoomContext)
                    }) { positions in
                        zoom.touchContactsChanged(positions, width: width, viewportHeight: height,
                                                  isPinching: { isPinching }, context: zoomContext)
                    }
                        .allowsHitTesting(false)
                        .accessibilityHidden(true)
                    }
                }
                #if DEBUG
                .overlay(alignment: .topTrailing) {
                    if PhoneGalleryDebug.showsDiagnostics {
                    PhoneGalleryFPSOverlay()
                        .frame(width: 140, height: 48)
                        .padding(8)
                        .allowsHitTesting(false)
                        .accessibilityHidden(true)
                    }
                }
                .overlay(alignment: .bottomTrailing) {
                    if PhoneGalleryDebug.showsDiagnostics {
                    PhoneGalleryGeometryDebugOverlay {
                        zoom.debugOverlayText(width: width, isPinching: isPinching)
                    }
                        .font(.system(size: 11, weight: .semibold, design: .monospaced))
                        .foregroundStyle(.white)
                        .padding(.horizontal, 8)
                        .padding(.vertical, 5)
                        .background(.black.opacity(0.75), in: RoundedRectangle(cornerRadius: 6))
                        .padding(8)
                        .allowsHitTesting(false)
                        .accessibilityHidden(true)
                    }
                }
                .task(id: zoom.gridFrame.minY) { await zoom.settleDebugScroll() }
                #endif
                .coordinateSpace(name: "phoneGalleryViewport")
                .task(id: zoom.zoomSessionID) {
                    guard let sessionID = zoom.zoomSessionID else { return }
                    await zoom.prepareZoomSideBackdrop(width: width, viewportHeight: height, sessionID: sessionID)
                }
                .task(id: zoom.zoomSessionID) {
                    guard let sessionID = zoom.zoomSessionID else { return }
                    await zoom.loadMissingPreviews(sessionID: sessionID)
                }
                .task(id: zoom.pendingZoomColumns) {
                    await zoom.restorePendingPosition(viewportHeight: height) { target, anchor in
                        scrollProxy.scrollTo(target, anchor: anchor)
                    }
                }
                .onPreferenceChange(PhoneGalleryMeasuredTilesKey.self) { frames in
                    zoom.updateMeasuredTiles(frames)
                }
                .onPreferenceChange(PhoneGalleryTargetFrameKey.self) { layout in
                    zoom.pendingZoomMeasuredFrame = layout
                }
                .onPreferenceChange(PhoneGalleryFrameKey.self) { layout in
                    zoom.updateGridLayout(layout, isPinching: isPinching)
                }
                }
            }
    }

    private func bookDivisionX(in geometry: GeometryProxy) -> CGFloat? {
        guard UIDevice.current.userInterfaceIdiom == .phone else { return nil }
        if #available(iOS 27.1, *) {
            // The active division remains authoritative when partially folded.
            let divisions = geometry.reservedRegions(kind: .division)
            if let fold = divisions.first(where: {
                $0.isActive && $0.frame.height > $0.frame.width
            }) {
                let middle = fold.frame.midX
                if middle > 0, middle < geometry.size.width { return middle }
            }
            // A horizontal hinge is not the requested book arrangement.
            if divisions.contains(where: { $0.isActive }) { return nil }
        }
        guard horizontalSizeClass == .regular, verticalSizeClass == .regular,
              geometry.size.width > geometry.size.height else { return nil }
        return geometry.size.width / 2
    }

    private var galleryMoreMenu: PhoneGalleryMoreMenu {
        var menu = PhoneGalleryMoreMenu(
            importPhoto: { importingPhoto = true },
            importProject: { importingProject = true },
            synchronize: { photoInbox.synchronize() },
            isPreparingPhoto: preparingPhoto,
            isImportingProject: photoshopImport != nil)
        if isTestFlight { menu.developerNote = { showsDeveloperNote = true } }
        menu.language = Binding(
            get: { AppLanguage.resolvedSavedCode(languageCode, preferences: Locale.preferredLanguages) },
            set: { LanguageCloudSync.shared.choose($0) })
        #if DEBUG
        // Sorted 1, 3, 5: zooming in moves to fewer columns.
        let options = columnOptions.sorted()
        if let index = options.firstIndex(of: columnCount) {
            menu.showsZoomItems = true
            if index > 0 { menu.zoomIn = { setColumnCountFromMenu(options[index - 1]) } }
            if index < options.count - 1 { menu.zoomOut = { setColumnCountFromMenu(options[index + 1]) } }
        }
        // Shows the review request now, without the days-of-use condition.
        menu.requestReview = { requestReview() }
        #endif
        return menu
    }

    /// Asks for an App Store review once this version has been used on enough days.
    private func requestReviewIfDue() async {
        guard scenePhase == .active else { return }
        PhoneReviewPrompt.recordActiveDay()
        // Never over the developer's pages.
        guard navigationPath.isEmpty, selectedDrawing == nil, !showsDeveloperNote,
              PhoneReviewPrompt.isDue() else { return }
        // Let the gallery settle after launch before the system sheet appears.
        try? await Task.sleep(for: .seconds(2))
        guard !Task.isCancelled, PhoneReviewPrompt.isDue() else { return }
        PhoneReviewPrompt.markRequested()
        requestReview()
    }

    #if DEBUG
    /// Debug menu zoom step: switches the grid at once, without the pinch animation.
    private func setColumnCountFromMenu(_ columns: Int) {
        guard zoom.pinchTarget == nil, !zoom.settlingZoom else { return }
        zoom.leadingSlots = 0
        storedColumnCount = columns
        resetGalleryZoom()
    }
    #endif

    private var drawingPresentationAnimation: Animation {
        reduceMotion ? .easeInOut(duration: 0.18) : .smooth(duration: 0.38)
    }

    private func resetGalleryZoom() {
        zoom.resetGalleryZoom(context: zoomContext)
    }

    private func openDrawing(_ url: URL, besideGallery: Bool) {
        // A recognized pinch owns the touch sequence, including release events.
        // A single route also prevents multiple tiles from opening together.
        guard !isPinching, !zoom.settlingZoom, Date() >= zoom.suppressOpeningUntil,
              navigationPath.isEmpty, photoInbox.images.contains(url) else { return }
        if besideGallery {
            withAnimation(drawingPresentationAnimation) {
                selectedDrawing = url
            }
        } else {
            navigationPath = [url]
        }
    }

    private func closeSelectedDrawing() {
        withAnimation(drawingPresentationAnimation) {
            selectedDrawing = nil
        }
    }

    private func moveSelection(toBook expanded: Bool) {
        resetGalleryZoom()
        // Moving an existing selection between layouts is not a new
        // presentation. Suppress inherited navigation animations too.
        var transaction = Transaction()
        transaction.disablesAnimations = true
        withTransaction(transaction) {
            if expanded {
                selectedDrawing = navigationPath.last
                navigationPath = []
            } else {
                navigationPath = selectedDrawing.map { [$0] } ?? []
                selectedDrawing = nil
            }
        }
    }

    private func openURL(_ url: URL) {
        if url.isFileURL {
            importProject(url)
            return
        }
        guard let destination = PaintDeepLink(url: url), destination != .app else { return }
        importingProject = false
        projectMessage = nil
        showingInboxError = false
        navigationPath = []
        selectedDrawing = nil
        resetGalleryZoom()
        watchDestination = destination == .gallery ? nil : destination
        // A gallery widget's artwork opens that drawing. On a cold launch the URL can
        // arrive before the app's start task has listed the gallery.
        photoInbox.start()
        guard destination == .gallery,
              let name = URLComponents(url: url, resolvingAgainstBaseURL: false)?
                .queryItems?.first(where: { $0.name == "artwork" })?.value,
              let drawing = photoInbox.images.first(where: { $0.lastPathComponent == name }) else { return }
        if showsBookLayout { selectedDrawing = drawing } else { navigationPath = [drawing] }
    }

    private var cloudActivity: CloudGalleryActivity { .shared }

    private var watchIsSending: Bool { photoInbox.isReceiving || !photoInbox.sending.isEmpty }

    private var watchIndicator: some View {
        let sending = photoInbox.sending
        return PhoneIncomingDrawingsIndicator(
            title: sending.isEmpty ? "Receiving drawings from Apple Watch…" : "Sending from Apple Watch",
            detail: sending.isEmpty ? nil : "Waiting for Apple Watch…",
            state: sending, placeholderSymbol: "applewatch")
    }

    /// Mostly seen on iPad, which gets every drawing through iCloud.
    private var cloudIndicator: some View {
        PhoneIncomingDrawingsIndicator(
            title: cloudActivity.incoming.isEmpty ? "Checking iCloud…" : "Receiving from iCloud",
            state: cloudActivity.incoming, placeholderSymbol: "icloud")
    }

    /// One stat per drawing, without opening the files.
    private static func modificationDates(of images: [URL]) -> [URL: Date] {
        var dates: [URL: Date] = [:]
        for url in images {
            dates[url] = (try? url.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate
        }
        return dates
    }

    private func openSettings() {
        if let url = URL(string: UIApplication.openSettingsURLString) { UIApplication.shared.open(url) }
    }

    private func importPickedPhoto() async {
        guard let item = pickedPhoto else { return }
        preparingPhoto = true
        defer {
            preparingPhoto = false
            pickedPhoto = nil
        }
        do {
            let message = try await PhonePhotoImport.importPhoto(item)
            // Shows the photo the import just added to the phone gallery.
            photoInbox.refresh()
            projectMessage = message
        } catch {
            guard !Task.isCancelled else { return }
            projectMessage = error.localizedDescription
        }
    }

    private func importProject(_ url: URL) {
        if url.pathExtension.lowercased() == "json" {
            do {
                try PhoneDrawingScriptTransfer.send(url)
                projectMessage = L10n.text("Drawing script queued for Apple Watch. Once transferred, open More → Drawing Scripts on your watch and tap Play.")
            } catch { projectMessage = error.localizedDescription }
            return
        }
        if url.pathExtension.lowercased() == PhotoshopExport.fileExtension {
            importPhotoshop(url)
            return
        }
        if UTType(filenameExtension: url.pathExtension)?.conforms(to: .jpeg) == true {
            importJPEG(url)
            return
        }
        let access = url.startAccessingSecurityScopedResource()
        defer { if access { url.stopAccessingSecurityScopedResource() } }
        do {
            let project = try PaintProject.read(url)
            let temporary = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString).appendingPathExtension(PaintProject.fileExtension)
            defer { try? FileManager.default.removeItem(at: temporary) }
            try project.write(to: temporary)
            try IncomingDrawingStore().receive(temporary, name: "Imported_" + UUID().uuidString + "." + PaintProject.fileExtension)
            photoInbox.refresh()
            projectMessage = L10n.text("Project imported. Open it in the gallery and tap Send to Apple Watch to continue editing on your watch.")
        } catch { projectMessage = error.localizedDescription }
    }

    /// A JPEG becomes a new drawing on the watch, exactly like a photo from the library.
    private func importJPEG(_ url: URL) {
        guard !preparingPhoto else { return }
        preparingPhoto = true
        Task {
            defer { preparingPhoto = false }
            do {
                let message = try await PhonePhotoImport.importPhoto(at: url)
                // Shows the photo the import just added to the phone gallery.
                photoInbox.refresh()
                projectMessage = message
            } catch { projectMessage = error.localizedDescription }
        }
    }

    /// Converts the PSD into a project in the phone gallery, like an imported project.
    /// Decoding a large file takes a while, so it runs off the main actor.
    private func importPhotoshop(_ url: URL) {
        // One at a time: the progress capsule shows a single import.
        guard photoshopImport == nil else { return }
        let status = PhotoshopImportStatus()
        photoshopImport = status
        Task {
            let access = url.startAccessingSecurityScopedResource()
            defer {
                if access { url.stopAccessingSecurityScopedResource() }
                photoshopImport = nil
            }
            let work = Task.detached(priority: .userInitiated) { () throws -> String? in
                let imported = try PhotoshopImport.project(from: url) { status.report($0) }
                let temporary = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
                    .appendingPathExtension(PaintProject.fileExtension)
                defer { try? FileManager.default.removeItem(at: temporary) }
                try imported.project.write(to: temporary)
                // Cancelling after this point would leave the drawing in the gallery anyway.
                try Task.checkCancellation()
                try IncomingDrawingStore().receive(temporary, name: "Imported_" + UUID().uuidString + "." + PaintProject.fileExtension)
                return imported.notice
            }
            status.work = work
            do {
                let notice = try await work.value
                status.finish()
                photoInbox.refresh()
                let message = L10n.text("Project imported. Open it in the gallery and tap Send to Apple Watch to continue editing on your watch.")
                projectMessage = notice.map { message + "\n\n" + $0 } ?? message
            } catch is CancellationError {
                // Cancelled from the progress capsule: nothing was added, nothing to say.
            } catch { projectMessage = error.localizedDescription }
        }
    }
}
