import Combine
import SwiftUI
import WatchKit

/// Presents the reference full screen. Kept out of `ContentView.body`, which is
/// already at the type checker's limit.
struct ReferencePresentation: ViewModifier {
    @Binding var isPresented: Bool
    // Not observed: the full-screen view reads the drawing only when asked to show it.
    let controller: CanvasController
    let viewportSize: CGSize

    func body(content: Content) -> some View {
        content
            .fullScreenCover(isPresented: $isPresented) {
                ReferenceFullscreenView(controller: controller, viewportSize: viewportSize)
            }
    }
}

/// The reference as a photo opened full screen: Back returns to the thumbnail, the
/// bottom-leading circle opens its actions — the eyedropper, the canvas instead of the
/// reference and back, another gallery image, or removing the reference.
struct ReferenceFullscreenView: View {
    @AppStorage(AppLanguage.storageKey) private var languageCode = AppLanguage.defaultCode
    @ObservedObject var store = ReferenceImageStore.shared
    let controller: CanvasController
    let viewportSize: CGSize
    @AppStorage("watch.inkPalette.v1") private var paletteData = Data()
    @AppStorage("watch.inkPalettes.v2") private var palettesData = Data()
    /// The color the eyedropper took to the palette opened over the reference.
    @State private var paletteColor: SIMD4<Float>?
    @Environment(\.dismiss) private var dismiss
    @Environment(\.displayScale) private var displayScale
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var showsCanvas = false
    /// Rendered once, on the first switch to the canvas: the drawing cannot change here.
    @State private var canvasImage: CGImage?
    /// The drawing's size in canvas points, from that render.
    @State private var canvasPaper: CGSize?
    /// The first switch to the canvas is rendering it; a second tap waits for it.
    @State private var isRenderingCanvas = false
    /// The part of the canvas on screen, rendered again at the zoom once the Crown and
    /// the finger rest, over `canvasImage` that has only the screen's pixels.
    @State private var canvasDetail: ReferenceCanvasDetail?
    /// The full-resolution reference tiles on screen, past the preview's own pixels.
    /// Held, not observed: a decoded tile updates only `ReferenceTransformReader`.
    @State private var tileCache = ReferenceTileCache()
    @State private var choosesReplacement = false
    /// The gallery's 1:1 photo morph: the same native bottom slot, Back anchor and panel.
    @State private var morphState = GalleryMorphState()
    /// The eyedropper is sampling the picture on screen; nil when it is off.
    @State private var sample: ReferenceColorSample?
    @State private var isSampling = false
    /// A tap on the picture hides Back, the actions and the system clock, as in the gallery.
    @State private var isCleanViewing = false
    /// The canvas's Crown zoom, in only: the same stops, depth rule and 100% snap. The
    /// reference and the canvas shown in its place each keep their own zoom and position,
    /// restored from the store when the cover opens again.
    /// Held, not observed: a pan or a Crown step updates only the views that draw with
    /// them, not this whole cover with its toolbar, panel and covers.
    @State private var transform = ReferenceTransform(ReferenceImageStore.shared.viewerState)
    @State private var panOrigin: CGSize?
    /// Where the eyedropper's finger is on screen, to resample it when the zoom changes.
    @State private var sampleLocation: CGPoint?
    /// The eyedropper gesture under way: under the finger or by the handle.
    @State private var sampleGesture: EyedropperHandle.Gesture?
    @FocusState private var crownFocused: Bool
    /// The viewport of the picture on screen.
    private var viewport: ReferenceViewport {
        get { showsCanvas ? transform.canvas : transform.reference }
        nonmutating set {
            if showsCanvas { transform.canvas = newValue } else { transform.reference = newValue }
        }
    }
    private var crownZoom: Double { viewport.crownZoom }
    private var zoom: Double { viewport.zoom }
    private var offset: CGSize { viewport.offset }

    /// The picture on screen, which the eyedropper samples.
    private var shownImage: CGImage? { showsCanvas ? canvasImage ?? store.image : store.image }

    var body: some View {
        NavigationStack {
            GeometryReader { geometry in
                ZStack {
                    Color.black
                    // Only this reads the zoom, the position and the decoded tiles.
                    ReferenceTransformReader(transform: transform, tileCache: tileCache) {
                        picture(size: geometry.size)
                    }
                        .frame(width: geometry.size.width, height: geometry.size.height)
                        .contentShape(Rectangle())
                        .onTapGesture(perform: toggleCleanViewing)
                        .gesture(DragGesture(minimumDistance: 0).onChanged { value in
                            dragSample(value, size: geometry.size)
                        }.onEnded { _ in sampleGesture = nil }, including: isSampling ? .all : .subviews)
                        // The picture moves under the finger at any zoom, as the canvas in its move mode.
                        .gesture(panGesture, including: !isSampling ? .all : .subviews)
                    if isSampling, let sample {
                        let loupe = screenPoint(sample.point, size: geometry.size)
                        ReferenceLoupe(sample: sample, point: loupe, zoom: zoom)
                        EyedropperHandleBadge(loupe: loupe, screen: geometry.size,
                                              pinned: sampleGesture?.handleSide)
                    }
                }
                .frame(width: geometry.size.width, height: geometry.size.height)
                // The canvas thumbnail maps the saved offset with this size.
                .onGeometryChange(for: CGSize.self) { $0.size } action: { size in
                    if store.viewerState.screenSize != size { store.viewerState.screenSize = size }
                }
                .focusable(!choosesReplacement && paletteColor == nil)
                .focused($crownFocused)
                // The canvas's Crown: one detent per stop, `crownStep` apart. Zoom in only:
                // the picture already fits the screen at 100%.
                .digitalCrownRotation(detent: Binding(
                    get: { Double(CanvasZoomStops.index(nearest: crownZoom)) * CanvasZoomStops.crownStep },
                    set: { position in setCrownPosition(position, size: geometry.size) }
                ), from: Double(Self.fittedStopIndex) * CanvasZoomStops.crownStep,
                   through: Double(maximumStopIndex(size: geometry.size)) * CanvasZoomStops.crownStep,
                   by: CanvasZoomStops.crownStep, sensitivity: .low,
                   isContinuous: false, isHapticFeedbackEnabled: false)
                .modifier(ReferenceTransformTasks(transform: transform, size: geometry.size,
                                                  showsCanvas: showsCanvas, tiles: store.tiles,
                                                  isPanning: panOrigin != nil, hasCanvas: canvasImage != nil,
                                                  updateTiles: { updateTiles(size: geometry.size) },
                                                  updateCanvasDetail: { await updateCanvasDetail(size: geometry.size) }))
                .onReceive(tileCache.$images) { _ in
                    // Published before the change: sample on the next turn, with it.
                    Task { @MainActor in resampleForNewPixels(size: geometry.size) }
                }
                .onChange(of: canvasDetail.map { ObjectIdentifier($0.image) }) {
                    resampleForNewPixels(size: geometry.size)
                }
                .overlay(alignment: .bottomLeading) {
                    ReferenceMorphActions(state: morphState,
                                          canvasOrigin: geometry.frame(in: .global).origin,
                                          size: geometry.size, showsCanvas: showsCanvas,
                                          onEyedropper: { startSampling(size: geometry.size) },
                                          onToggleCanvas: toggleCanvas,
                                          onReplace: { choosesReplacement = true },
                                          // Nothing left to remove once the image is gone.
                                          onRemove: store.image == nil ? nil : { store.remove() })
                        .opacity(isSampling || isCleanViewing ? 0 : 1)
                        .animation(reduceMotion ? nil : .easeInOut(duration: 0.25), value: isCleanViewing)
                        .allowsHitTesting(!isSampling && !isCleanViewing)
                        .accessibilityHidden(isSampling || isCleanViewing)
                }
            }
            .ignoresSafeArea()
            .toolbar {
                // The cover's own dismiss slot: a leading item of its own would sit beside
                // the system close button instead of replacing it.
                ToolbarItem(placement: .cancellationAction) { backButton }
                // Always installed: balancing Back centers the system clock, as in the gallery
                // and on the canvas. Outside the eyedropper the slot is empty and inert.
                ToolbarItem(placement: .topBarTrailing) { confirmButton }
                if !isSampling {
                    ToolbarItemGroup(placement: .bottomBar) {
                        GalleryMorphToolbarButton(state: morphState)
                            .disabled(isCleanViewing)
                            .accessibilityHidden(isCleanViewing)
                        Spacer(minLength: 0)
                    }
                }
            }
        }
        // Over the reference, not pushed onto its stack: a pop back relays out this page's
        // toolbar mid-transition, so Back and the "⋯" slot drew with other insets and then
        // jumped into place. Under a cover the page and its toolbar stay where they are.
        .fullScreenCover(isPresented: $choosesReplacement) {
            NavigationStack {
                ReferencePickerView {
                    canvasImage = nil
                    canvasDetail = nil
                    tileCache.removeAll()
                    showsCanvas = false
                    transform.reference = ReferenceViewport()
                }
            }
        }
        // The canvas under the cover gives up the Crown; take it here, and again on
        // coming back from the replacement picker or the palette. watchOS 10 can drop focus
        // requested in the same update that installs the target, so wait for it as the canvas does.
        .task(id: choosesReplacement || paletteColor != nil) {
            crownFocused = false
            guard !choosesReplacement, paletteColor == nil else { return }
            try? await Task.sleep(for: .milliseconds(100))
            guard !Task.isCancelled else { return }
            crownFocused = true
        }
        .onChange(of: store.image == nil) { _, removed in
            if removed { dismiss() }
        }
        .onAppear(perform: restoreCanvasViewport)
        // Kept for the next opening, once, on the way out: `viewerState` is published, so a
        // write on every frame of a pan updated this cover and the canvas thumbnail twice.
        .onDisappear(perform: saveViewports)
        // A full-screen cover is outside the app root's clock host, so it brings its own,
        // like the canvas editor.
        .requestsHiddenClock(isCleanViewing)
        .modifier(ClockVisibilityHost())
        // The sampled color goes to the palette as on the canvas, and saving it comes back
        // to this reference, whether it was opened from the canvas or from settings.
        .fullScreenCover(isPresented: Binding(get: { paletteColor != nil },
                                              set: { if !$0 { paletteColor = nil } })) {
            InkPaletteBrowser(library: InkPaletteLibrary.decode(palettesData, legacy: paletteData),
                              controller: controller, initialColor: paletteColor) { library in
                if let data = try? JSONEncoder().encode(library) { palettesData = data }
                // The color just picked is in the active palette, so it stays current.
                if !library.activePalette.selectedColors.contains(where: { $0.rgba == controller.drawingColor }),
                   let first = library.activePalette.selectedColors.first {
                    controller.setDrawingColor(first.rgba)
                }
            }
            .environment(\.colorScheme, .dark)
        }
    }

    /// The gallery's clean viewing: a tap folds the actions and hides or shows the chrome.
    private func toggleCleanViewing() {
        guard !isSampling else { return }
        withAnimation(reduceMotion ? nil : .spring(response: 0.35, dampingFraction: 0.8)) {
            morphState.isExpanded = false
        }
        isCleanViewing.toggle()
    }

    private func picture(size: CGSize) -> some View {
        ZStack {
            if let image = store.image {
                referencePicture(image, size: size)
                    .scaleEffect(transform.reference.zoom)
                    .offset(transform.reference.offset)
                    .opacity(showsCanvas && canvasImage != nil ? 0 : 1)
                    .accessibilityElement(children: .ignore)
                    .accessibilityLabel(L10n.text("Reference image"))
            }
            if let canvasImage {
                canvasPicture(canvasImage, size: size)
                    .scaleEffect(transform.canvas.zoom)
                    .offset(transform.canvas.offset)
                    .opacity(showsCanvas ? 1 : 0)
                    .accessibilityHidden(!showsCanvas)
            }
        }
        .animation(.easeInOut(duration: reduceMotion ? 0.1 : 0.25), value: showsCanvas)
    }

    /// The preview scaled to fit, and over it the full-resolution tiles on screen. Both
    /// turn into sharp squares, as the canvas's pixel grid, once a pixel is large enough.
    private func referencePicture(_ image: CGImage, size: CGSize) -> some View {
        let pixels = CGSize(width: image.width, height: image.height)
        let rect = GalleryArtworkLayout.frame(imageSize: pixels, viewport: size, fitsViewport: true)
        let zoom = transform.reference.zoom
        let tiles = store.tiles
        let tileFit = tiles.map { rect.width / $0.pixelSize.width } ?? 0
        let tileImages = tiles.map { tileCache.images(of: $0) } ?? []
        return ZStack(alignment: .topLeading) {
            Image(decorative: image, scale: 1)
                .resizable()
                .pixelGrid(PictureZoom.showsPixels(pointsPerPixel: rect.width / max(1, pixels.width),
                                                   zoom: zoom, displayScale: displayScale))
                .frame(width: rect.width, height: rect.height)
                .position(x: rect.midX, y: rect.midY)
            if let tiles {
                let sharp = PictureZoom.showsPixels(pointsPerPixel: tileFit, zoom: zoom, displayScale: displayScale)
                ForEach(tileImages) { tile in
                    let pixelRect = tiles.rect(tile.index)
                    Image(decorative: tile.image, scale: 1)
                        .resizable()
                        .pixelGrid(sharp)
                        .frame(width: pixelRect.width * tileFit, height: pixelRect.height * tileFit)
                        .position(x: rect.minX + pixelRect.midX * tileFit, y: rect.minY + pixelRect.midY * tileFit)
                }
            }
        }
        .frame(width: size.width, height: size.height)
    }

    /// The canvas at the screen's resolution, and over it the part on screen rendered
    /// again at the zoom, up to the saved pixel grid that then shows as squares.
    private func canvasPicture(_ image: CGImage, size: CGSize) -> some View {
        let pixels = CGSize(width: image.width, height: image.height)
        let rect = GalleryArtworkLayout.frame(imageSize: pixels, viewport: size, fitsViewport: true)
        let fit = canvasPaper.map { rect.width / max(1, $0.width) } ?? 0
        return ZStack(alignment: .topLeading) {
            Image(decorative: image, scale: 1)
                .resizable()
                .frame(width: rect.width, height: rect.height)
                .position(x: rect.midX, y: rect.midY)
            if let detail = canvasDetail, fit > 0 {
                let width = CGFloat(detail.image.width) / detail.scale * fit
                let height = CGFloat(detail.image.height) / detail.scale * fit
                Image(decorative: detail.image, scale: 1)
                    .resizable()
                    .pixelGrid(PictureZoom.showsPixels(pointsPerPixel: fit / detail.scale,
                                                       zoom: transform.canvas.zoom, displayScale: displayScale))
                    .frame(width: width, height: height)
                    .position(x: rect.minX + detail.origin.x * fit + width / 2,
                              y: rect.minY + detail.origin.y * fit + height / 2)
            }
        }
        .frame(width: size.width, height: size.height)
    }

    /// Back, or the eyedropper's ✕ while it samples: the same slot, as on the canvas.
    private var backButton: some View {
        // Same hidden-chrome slot and glass circle as the gallery's photo Back.
        Button {
            if isSampling { stopSampling() } else { dismiss() }
        } label: {
            Image(systemName: "chevron.left").opacity(0)
        }
        .watchToolbarButtonStyle(diameter: GalleryMorphState.toolbarDiameter, hidesNativeChrome: true)
        .overlay {
            Image(systemName: isSampling ? "xmark" : "chevron.left")
                .font(.system(size: 17, weight: .semibold))
                .foregroundStyle(.primary)
                .contentTransition(.opacity)
                .frame(width: GalleryMorphState.buttonDiameter, height: GalleryMorphState.buttonDiameter)
                .modifier(CanvasMorphGlass(adaptsToCanvas: true))
                .allowsHitTesting(false)
                .accessibilityHidden(true)
        }
        .disabled(isCleanViewing)
        .opacity(isCleanViewing ? 0 : 1)
        .animation(reduceMotion ? nil : .easeInOut(duration: 0.25), value: isCleanViewing)
        .allowsHitTesting(!isCleanViewing)
        .accessibilityHidden(isCleanViewing)
        .accessibilityLabel(L10n.text(isSampling ? "Cancel" : "Back"))
        // The actions panel lines up under Back, as in the gallery.
        .onGeometryChange(for: CGRect.self) { geometry in
            geometry.frame(in: .global)
        } action: { frame in
            if morphState.backButtonFrame != frame { morphState.backButtonFrame = frame }
        }
    }

    /// The canvas eyedropper's green ✓: takes the sampled color to the palette over the reference.
    private var confirmButton: some View {
        Button {
            guard let color = sample?.color else { return }
            stopSampling()
            paletteColor = color
        } label: {
            Image(systemName: "checkmark").opacity(0)
        }
        .disabled(!isSampling || sample == nil)
        .watchToolbarButtonStyle(diameter: GalleryMorphState.toolbarDiameter, hidesNativeChrome: true)
        .overlay {
            Image(systemName: "checkmark")
                .font(.system(size: 17, weight: .semibold))
                .foregroundStyle(.green)
                .frame(width: GalleryMorphState.buttonDiameter, height: GalleryMorphState.buttonDiameter)
                .modifier(CanvasMorphGlass(adaptsToCanvas: true))
                .opacity(sample == nil ? 0.45 : 1)
                .allowsHitTesting(false)
                .accessibilityHidden(true)
        }
        .opacity(isSampling ? 1 : 0)
        .animation(reduceMotion ? nil : .easeInOut(duration: 0.2), value: isSampling)
        .allowsHitTesting(isSampling)
        .accessibilityHidden(!isSampling)
        .accessibilityLabel(L10n.text("Done"))
    }

    /// The 100% stop: the fitted picture, the Crown's lower end.
    private static let fittedStopIndex = CanvasZoomStops.all.firstIndex(of: 1) ?? 0

    /// The canvas's depth rule for the picture on screen: one pixel of the reference's
    /// largest copy, or one point of the drawing, reaches what the canvas lets it reach.
    private func maximumStopIndex(size: CGSize) -> Int {
        let limit: Double
        if showsCanvas, let canvasPaper {
            let fit = GalleryArtworkLayout.frame(imageSize: canvasPaper, viewport: size, fitsViewport: true).width
                / max(1, canvasPaper.width)
            limit = PictureZoom.maximum(pointsPerCanvasPoint: fit)
        } else if let image = store.image {
            let pixels = store.tiles?.pixelSize ?? CGSize(width: image.width, height: image.height)
            limit = PictureZoom.maximum(pointsPerPixel: PictureZoom.fit(pixels: pixels, viewport: size))
        } else {
            limit = 8
        }
        return max(Self.fittedStopIndex, CanvasZoomStops.lastIndex(atMost: limit))
    }

    /// The canvas's Crown zoom about the screen center: the 100% snap clicks, and the
    /// picture keeps its offset there.
    private func setCrownPosition(_ position: Double, size: CGSize) {
        let index = min(maximumStopIndex(size: size),
                        max(Self.fittedStopIndex, Int((position / CanvasZoomStops.crownStep).rounded())))
        setCrownZoom(CanvasZoomStops.all[index], size: size)
    }

    private func setCrownZoom(_ value: Double, size: CGSize) {
        guard panOrigin == nil, value != crownZoom else { return }
        var next = viewport
        let previousZoom = next.zoom
        let wasSnapped = previousZoom == 1
        next.crownZoom = value
        if next.zoom == 1 && !wasSnapped { WKInterfaceDevice.current().play(.click) }
        // Keep the picture point at the screen center fixed, at 100% too: the Crown limits
        // only the zoom, so the picture stays where it was moved.
        let ratio = next.zoom / previousZoom
        next.offset = CGSize(width: next.offset.width * ratio, height: next.offset.height * ratio)
        viewport = next
        if isSampling, let sampleLocation { updateSample(at: sampleLocation, size: size) }
    }

    /// Decodes the reference tiles on screen once the zoom passes the preview's pixels,
    /// and drops every tile when it does not (the canvas on screen included).
    private func updateTiles(size: CGSize) {
        guard !showsCanvas, let image = store.image, let tiles = store.tiles else {
            tileCache.show([], of: nil)
            return
        }
        let zoom = transform.reference.zoom
        let screenPixels = zoom * Double(max(1, displayScale))
        let previewFit = PictureZoom.fit(pixels: CGSize(width: image.width, height: image.height), viewport: size)
        let tileFit = PictureZoom.fit(pixels: tiles.pixelSize, viewport: size)
        // Tiles from where the preview runs out of pixels, but not while a screen pixel
        // would still cover more than two of theirs: that bounds the decoded tiles to
        // about twice the screen in each direction, at most 5 × 5.
        guard Double(previewFit) * screenPixels > 1, Double(tileFit) * screenPixels > 0.5,
              let unit = transform.reference.visiblePart(imageSize: tiles.pixelSize, screen: size) else {
            tileCache.show([], of: nil)
            return
        }
        let pixels = CGRect(x: unit.minX * tiles.pixelSize.width, y: unit.minY * tiles.pixelSize.height,
                            width: unit.width * tiles.pixelSize.width, height: unit.height * tiles.pixelSize.height)
        tileCache.show(tiles.indices(covering: pixels), of: tiles)
    }

    /// Renders the canvas on screen at the zoom once the Crown and the finger rest. Up to
    /// the saved pixel grid (2× on these screens): deeper, its pixels show as squares, as
    /// on the canvas. The region is about the screen's pixels, plus a margin for small moves.
    private func updateCanvasDetail(size: CGSize) async {
        guard showsCanvas, panOrigin == nil, let canvasImage, let paper = canvasPaper,
              paper.width > 0, paper.height > 0 else { return }
        try? await Task.sleep(for: .milliseconds(200))
        guard !Task.isCancelled else { return }
        let zoom = transform.canvas.zoom
        let fitted = GalleryArtworkLayout.frame(imageSize: paper, viewport: size, fitsViewport: true)
        // The screen-resolution canvas is still sharp: nothing to add.
        guard fitted.width * CGFloat(zoom) * displayScale > CGFloat(canvasImage.width) * 1.05 else {
            canvasDetail = nil
            return
        }
        guard let unit = transform.canvas.visiblePart(imageSize: paper, screen: size) else { return }
        let fit = fitted.width / paper.width
        let scale = min(fit * CGFloat(zoom) * displayScale, CanvasPixelView.gridScale(displayScale: displayScale))
        let margin = 0.25
        let visible = CGRect(x: unit.minX * paper.width, y: unit.minY * paper.height,
                             width: unit.width * paper.width, height: unit.height * paper.height)
            .insetBy(dx: -unit.width * paper.width * margin, dy: -unit.height * paper.height * margin)
            .intersection(CGRect(origin: .zero, size: paper))
        guard !visible.isNull, visible.width > 0, visible.height > 0 else { return }
        // Whole pixels of `scale`, slightly under the count so `ceil(size × scale)` cannot
        // add a row (as `RegionTiling.tile`).
        let minX = floor(visible.minX * scale), minY = floor(visible.minY * scale)
        let maxX = ceil(visible.maxX * scale), maxY = ceil(visible.maxY * scale)
        let origin = CGPoint(x: minX / scale, y: minY / scale)
        let regionSize = CGSize(width: (maxX - minX - 0.001) / scale, height: (maxY - minY - 0.001) / scale)
        if let current = canvasDetail, current.scale == scale,
           current.region.contains(visible.insetBy(dx: unit.width * paper.width * margin / 2,
                                                   dy: unit.height * paper.height * margin / 2)) {
            return
        }
        let document = controller.document
        let work = Task.detached(priority: .userInitiated) {
            WatchBitmapRenderer.render(document: document, size: regionSize, scale: scale, origin: origin,
                                       isRegion: true, paper: paper, drawsFrame: true)
        }
        let image = await withTaskCancellationHandler { await work.value } onCancel: { work.cancel() }
        guard !Task.isCancelled, let image else { return }
        canvasDetail = ReferenceCanvasDetail(image: image, origin: origin, scale: scale)
    }

    private var panGesture: some Gesture {
        DragGesture(minimumDistance: 6)
            .onChanged { value in
                if panOrigin == nil { panOrigin = offset }
                let origin = panOrigin ?? offset
                let proposed = CGSize(width: origin.width + value.translation.width,
                                      height: origin.height + value.translation.height)
                // The canvas's centering magnet, in screen points.
                let wasCentered = offset == .zero
                let isCentered = hypot(proposed.width, proposed.height) <= (wasCentered ? 12 : 8)
                viewport.offset = isCentered ? .zero : proposed
                if isCentered && !wasCentered { WKInterfaceDevice.current().play(.click) }
            }
            .onEnded { _ in panOrigin = nil }
    }

    /// A screen point in the unzoomed, scaled-to-fit frame the eyedropper samples.
    private func fittedPoint(_ point: CGPoint, size: CGSize) -> CGPoint {
        CGPoint(x: (point.x - size.width / 2 - offset.width) / zoom + size.width / 2,
                y: (point.y - size.height / 2 - offset.height) / zoom + size.height / 2)
    }

    private func screenPoint(_ point: CGPoint, size: CGSize) -> CGPoint {
        CGPoint(x: (point.x - size.width / 2) * zoom + size.width / 2 + offset.width,
                y: (point.y - size.height / 2) * zoom + size.height / 2 + offset.height)
    }

    private func startSampling(size: CGSize) {
        withAnimation(reduceMotion ? nil : .spring(response: 0.35, dampingFraction: 0.8)) {
            morphState.isExpanded = false
        }
        isCleanViewing = false
        isSampling = true
        // Starts at the center, like the canvas eyedropper.
        updateSample(at: CGPoint(x: size.width / 2, y: size.height / 2), size: size)
    }

    private func stopSampling() {
        isSampling = false
        sample = nil
        sampleLocation = nil
        sampleGesture = nil
    }

    /// The canvas eyedropper's gesture: the handle moves the loupe by the finger's travel,
    /// a touch elsewhere samples under the finger.
    private func dragSample(_ value: DragGesture.Value, size: CGSize) {
        guard isSampling else { return }
        let gesture = sampleGesture ?? EyedropperHandle.Gesture.begin(
            at: value.startLocation, loupe: sample.map { screenPoint($0.point, size: size) }, screen: size)
        if sampleGesture == nil {
            sampleGesture = gesture
            if gesture.handleSide != nil { WKInterfaceDevice.current().play(.click) }
        }
        updateSample(at: gesture.location(finger: value.location, translation: value.translation, screen: size),
                     size: size)
    }

    private func updateSample(at location: CGPoint, size: CGSize) {
        guard isSampling else { return }
        let layers = sampleLayers(size: size)
        guard !layers.isEmpty else { return }
        sampleLocation = location
        sample = ReferenceColorSample(layers: layers, location: fittedPoint(location, size: size)) ?? sample
    }

    /// What the eyedropper samples, layered as `referencePicture` and `canvasPicture` draw
    /// it: the screen-sized picture, then the decoded full-resolution tiles or the canvas
    /// rendered at the zoom.
    private func sampleLayers(size: CGSize) -> [ReferenceSampleLayer] {
        guard let image = shownImage else { return [] }
        let rect = GalleryArtworkLayout.frame(imageSize: CGSize(width: image.width, height: image.height),
                                              viewport: size, fitsViewport: true)
        var layers = [ReferenceSampleLayer(image: image, rect: rect)]
        if showsCanvas, canvasImage != nil {
            if let detail = canvasDetail, let paper = canvasPaper, paper.width > 0 {
                let fit = rect.width / paper.width
                layers.append(ReferenceSampleLayer(image: detail.image, rect: CGRect(
                    x: rect.minX + detail.origin.x * fit, y: rect.minY + detail.origin.y * fit,
                    width: CGFloat(detail.image.width) / detail.scale * fit,
                    height: CGFloat(detail.image.height) / detail.scale * fit)))
            }
        } else if let tiles = store.tiles {
            let tileFit = rect.width / tiles.pixelSize.width
            for tile in tileCache.images(of: tiles) {
                let pixels = tiles.rect(tile.index)
                layers.append(ReferenceSampleLayer(image: tile.image, rect: CGRect(
                    x: rect.minX + pixels.minX * tileFit, y: rect.minY + pixels.minY * tileFit,
                    width: pixels.width * tileFit, height: pixels.height * tileFit)))
            }
        }
        return layers
    }

    /// Samples again once finer pixels arrive under the finger: a decoded tile, or the
    /// canvas rendered at the zoom.
    private func resampleForNewPixels(size: CGSize) {
        if isSampling, let sampleLocation { updateSample(at: sampleLocation, size: size) }
    }

    /// Hands the zooms and positions to the store for the next opening and the canvas
    /// thumbnail. A removed reference keeps the store's reset.
    private func saveViewports() {
        var state = store.viewerState
        if store.image != nil { state.reference = transform.reference }
        state.canvas = transform.canvas
        // One publish, and none when nothing moved.
        if state.reference != store.viewerState.reference || state.canvas != store.viewerState.canvas {
            store.viewerState = state
        }
    }

    /// Another drawing size makes the saved canvas zoom meaningless: start it over.
    private func restoreCanvasViewport() {
        let size = controller.document.size(fallback: viewportSize)
        guard store.viewerState.canvasSize != size else { return }
        store.viewerState.canvasSize = size
        transform.canvas = ReferenceViewport()
    }

    private func toggleCanvas() {
        guard !isRenderingCanvas else { return }
        guard !showsCanvas && canvasImage == nil else {
            showsCanvas.toggle()
            return
        }
        let document = controller.document
        let size = document.size(fallback: viewportSize)
        // Screen resolution is enough to look at: a large canvas is not rendered at full size.
        let screenSide = max(viewportSize.width, viewportSize.height) * displayScale
        let scale = min(displayScale, screenSide / max(1, max(size.width, size.height)))
        guard size.width > 0, size.height > 0, scale > 0 else { return UnavailableActionFeedback.play() }
        // Off the main actor: a large drawing held the reference, the Crown and the panel
        // still for the whole render. The canvas appears when it is ready.
        isRenderingCanvas = true
        Task {
            let rendered = await Task.detached(priority: .userInitiated) {
                WatchBitmapRenderer.render(document: document, size: size, scale: scale, drawsFrame: true)
            }.value
            isRenderingCanvas = false
            // A replacement picked meanwhile asked for the reference.
            guard !choosesReplacement else { return }
            guard let rendered else { return UnavailableActionFeedback.play() }
            canvasImage = rendered
            canvasPaper = size
            showsCanvas = true
        }
    }
}

/// The part of the canvas the full-screen view rendered at its zoom.
private struct ReferenceCanvasDetail {
    let image: CGImage
    /// Its top-left corner in canvas points.
    let origin: CGPoint
    /// Pixels per canvas point.
    let scale: CGFloat

    /// The canvas points it covers.
    var region: CGRect {
        CGRect(x: origin.x, y: origin.y, width: CGFloat(image.width) / scale, height: CGFloat(image.height) / scale)
    }
}

/// The full-screen view's zoom and position for the reference and for the canvas shown
/// in its place. A class held in the view's `@State`, so the view does not observe it:
/// only `ReferenceTransformReader` and `ReferenceTransformTasks` do.
final class ReferenceTransform: ObservableObject {
    @Published var reference: ReferenceViewport
    @Published var canvas: ReferenceViewport

    init(_ state: ReferenceViewerState) {
        reference = state.reference
        canvas = state.canvas
    }
}

/// Draws `content` again on every change of the zoom, the position or the decoded tiles,
/// without updating the view that built it.
private struct ReferenceTransformReader<Content: View>: View {
    @ObservedObject var transform: ReferenceTransform
    @ObservedObject var tileCache: ReferenceTileCache
    @ViewBuilder let content: () -> Content

    var body: some View { content() }
}

/// What follows the zoom and position: the reference tiles on screen, the canvas render
/// at the zoom and the spoken zoom. A modifier, so a change re-runs only this body, not
/// the content it wraps.
private struct ReferenceTransformTasks: ViewModifier {
    @ObservedObject var transform: ReferenceTransform
    let size: CGSize
    let showsCanvas: Bool
    let tiles: ReferenceTiles?
    let isPanning: Bool
    let hasCanvas: Bool
    let updateTiles: @MainActor () -> Void
    let updateCanvasDetail: @MainActor @Sendable () async -> Void

    func body(content: Content) -> some View {
        let zoom = (showsCanvas ? transform.canvas : transform.reference).zoom
        content
            // Synchronous and cheap: the cache ignores the same set of tiles.
            .onChange(of: TileRequest(viewport: transform.reference, size: size,
                                      showsCanvas: showsCanvas, tiles: tiles), initial: true) {
                updateTiles()
            }
            .task(id: CanvasDetailRequest(viewport: transform.canvas, size: size, showsCanvas: showsCanvas,
                                          isPanning: isPanning, hasCanvas: hasCanvas)) {
                await updateCanvasDetail()
            }
            .accessibilityValue(L10n.format("Zoom %d percent", Int(zoom * 100)))
    }
}

/// What the reference tiles on screen depend on.
private struct TileRequest: Equatable {
    let viewport: ReferenceViewport
    let size: CGSize
    let showsCanvas: Bool
    let tiles: ReferenceTiles?
}

/// What the canvas's zoomed render depends on.
private struct CanvasDetailRequest: Equatable {
    let viewport: ReferenceViewport
    let size: CGSize
    let showsCanvas: Bool
    let isPanning: Bool
    let hasCanvas: Bool
}

/// The reference's actions as the gallery's 1:1 photo panel (`GalleryMorphActions`):
/// the ellipsis sits on the native bottom slot under Back and expands to the trailing side
/// into Close, eyedropper, show canvas / reference, replace and remove.
private struct ReferenceMorphActions: View {
    let state: GalleryMorphState
    let canvasOrigin: CGPoint
    let size: CGSize
    let showsCanvas: Bool
    /// Nil when the eyedropper is not offered.
    let onEyedropper: (() -> Void)?
    let onToggleCanvas: () -> Void
    let onReplace: () -> Void
    /// Nil when there is no reference image left to remove.
    let onRemove: (() -> Void)?
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        // Same geometry as the gallery: the native slot's height, Back's horizontal center,
        // and a panel as wide as the gallery's with equal screen-edge insets.
        let anchor = state.toolbarFrame.flatMap { frame -> CGPoint? in
            guard !frame.isEmpty else { return nil }
            return CGPoint(x: frame.midX - canvasOrigin.x, y: frame.midY - canvasOrigin.y)
        } ?? CGPoint(x: 30, y: size.height - 26)
        let diameter = GalleryMorphState.buttonDiameter
        let centerX = state.backButtonFrame.map { $0.midX - canvasOrigin.x } ?? anchor.x
        let left = centerX - diameter / 2
        // Close, show canvas and replace, plus the optional eyedropper and remove.
        let cellCount = 3 + (onEyedropper == nil ? 0 : 1) + (onRemove == nil ? 0 : 1)
        let expandedWidth = min(36 * CGFloat(cellCount), max(0, size.width - left * 2))
        let panelWidth = state.isExpanded ? expandedWidth : diameter
        panel(expandedWidth: expandedWidth)
            .position(x: left + panelWidth / 2, y: anchor.y)
    }

    private func toggle() {
        withAnimation(reduceMotion ? nil : .spring(response: 0.35, dampingFraction: 0.8)) {
            state.isExpanded.toggle()
        }
    }

    private func collapse() {
        withAnimation(reduceMotion ? nil : .spring(response: 0.35, dampingFraction: 0.8)) {
            state.isExpanded = false
        }
    }

    private func panel(expandedWidth: CGFloat) -> some View {
        CanvasMorphContent(isExpanded: state.isExpanded) {
            HStack(spacing: 0) {
                // Equal cells without spacers, as in the gallery: every point of the
                // interactive capsule belongs to the nearest action.
                Button(action: toggle) { icon("xmark", width: nil) }
                    .accessibilityLabel(L10n.text("Close"))
                if let onEyedropper {
                    Button(action: onEyedropper) { icon("eyedropper", width: nil) }
                        .accessibilityLabel(L10n.text("Eyedropper"))
                }
                // One icon in both states; green marks the canvas on screen, as the
                // canvas toolbar marks its active eyedropper.
                Button(action: onToggleCanvas) {
                    icon("square.on.square", width: nil)
                        .foregroundStyle(showsCanvas ? AnyShapeStyle(.green) : AnyShapeStyle(.primary))
                }
                .accessibilityLabel(L10n.text("Show canvas"))
                .accessibilityAddTraits(showsCanvas ? [.isSelected] : [])
                Button {
                    collapse()
                    onReplace()
                } label: {
                    // The same symbol as Choose image in the reference settings.
                    icon("photo.on.rectangle", width: nil)
                }
                .accessibilityLabel(L10n.text("Replace image"))
                if let onRemove {
                    Button(role: .destructive, action: onRemove) { icon("trash", width: nil) }
                        .accessibilityLabel(L10n.text("Remove image"))
                }
            }
            .frame(width: expandedWidth, height: GalleryMorphState.buttonDiameter)
        } collapsed: {
            Button(action: toggle) { icon("ellipsis", width: GalleryMorphState.buttonDiameter) }
                // The native bottom slot above it carries the label and the taps.
                .accessibilityHidden(true)
        }
        .buttonStyle(.plain)
        .foregroundStyle(.primary)
        .fixedSize()
        .modifier(GalleryMorphGlass())
    }

    /// `width: nil` fills an equal share of the expanded panel.
    private func icon(_ symbol: String, width: CGFloat?) -> some View {
        Image(systemName: symbol)
            .font(.system(size: 17, weight: .medium))
            .frame(width: width, height: GalleryMorphState.buttonDiameter)
            .frame(maxWidth: width == nil ? .infinity : nil)
            .contentShape(Rectangle())
    }
}

/// A raster the full-screen view shows, placed in the unzoomed frame.
struct ReferenceSampleLayer {
    let image: CGImage
    /// Where it is drawn, in points of the unzoomed frame.
    let rect: CGRect
}

/// One eyedropper reading of the picture on screen: the pixel under the finger, its
/// color, and the canvas eyedropper's 11 × 11 lens crop centered on it. Locations are in
/// the unzoomed frame; the view maps the Crown zoom in and out.
///
/// The picture is layered as on screen: the whole picture first, then finer rasters over
/// parts of it (the full-resolution reference tiles, the canvas rendered at the zoom).
/// The finest layer under the finger sets the pixel grid, so the sampled pixel, its color
/// and the loupe's frame match what the screen shows, not the screen-sized preview.
struct ReferenceColorSample {
    let color: SIMD4<Float>
    let lens: CGImage
    /// Center of the sampled pixel in the unzoomed frame.
    let point: CGPoint
    /// Points one sampled pixel covers in the unzoomed frame.
    let pixelSide: CGFloat

    /// `layers` runs from the whole picture, which bounds sampling, to the finest.
    init?(layers: [ReferenceSampleLayer], location: CGPoint) {
        guard let base = layers.first, base.rect.width > 0, base.rect.height > 0 else { return nil }
        let bounds = base.rect
        // Dragging beyond the picture keeps sampling its nearest edge pixel.
        let inside = CGPoint(x: min(bounds.maxX.nextDown, max(bounds.minX, location.x)),
                             y: min(bounds.maxY.nextDown, max(bounds.minY, location.y)))
        guard let grid = layers.last(where: { $0.rect.contains(inside) && $0.image.width > 0 && $0.image.height > 0 })
        else { return nil }
        let fitX = grid.rect.width / CGFloat(grid.image.width)
        let fitY = grid.rect.height / CGFloat(grid.image.height)
        let x = min(grid.image.width - 1, max(0, Int(floor((inside.x - grid.rect.minX) / fitX))))
        let y = min(grid.image.height - 1, max(0, Int(floor((inside.y - grid.rect.minY) / fitY))))
        point = CGPoint(x: grid.rect.minX + (CGFloat(x) + 0.5) * fitX, y: grid.rect.minY + (CGFloat(y) + 0.5) * fitY)
        pixelSide = fitX

        // The lens in `grid`'s pixels, top-down, the sampled pixel at (5, 5).
        func lensRect(_ rect: CGRect) -> CGRect {
            let left = (rect.minX - grid.rect.minX) / fitX - CGFloat(x) + 5
            let top = (rect.minY - grid.rect.minY) / fitY - CGFloat(y) + 5
            let width = rect.width / fitX, height = rect.height / fitY
            return CGRect(x: left, y: 11 - top - height, width: width, height: height)
        }
        let lensBounds = CGRect(x: 0, y: 0, width: 11, height: 11)
        var rgba = [UInt8](repeating: 0, count: 11 * 11 * 4)
        guard let space = CGColorSpace(name: CGColorSpace.sRGB),
              let lens = rgba.withUnsafeMutableBytes({ bytes -> CGImage? in
            guard let context = CGContext(data: bytes.baseAddress, width: 11, height: 11,
                bitsPerComponent: 8, bytesPerRow: 44, space: space,
                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue)
            else { return nil }
            context.setFillColor(CGColor(gray: 0.16, alpha: 1))
            context.fill(lensBounds)
            // Transparent pixels read as black over the cover's black backdrop.
            context.setFillColor(CGColor(gray: 0, alpha: 1))
            context.fill(lensRect(bounds))
            context.interpolationQuality = .none
            for layer in layers {
                let rect = lensRect(layer.rect)
                if rect.intersects(lensBounds) { context.draw(layer.image, in: rect) }
            }
            return context.makeImage()
        }) else { return nil }
        self.lens = lens
        // The lens center is the sampled pixel, drawn the same way as the screen.
        let center = (5 * 11 + 5) * 4
        color = SIMD4(Float(rgba[center]) / 255, Float(rgba[center + 1]) / 255, Float(rgba[center + 2]) / 255, 1)
    }
}

/// The canvas eyedropper's loupe (`EyedropperLoupe`) over the reference's sampled pixel.
private struct ReferenceLoupe: View {
    let sample: ReferenceColorSample
    /// The sampled pixel's center on screen, under the zoom.
    let point: CGPoint
    let zoom: Double

    var body: some View {
        let color = sample.color
        EyedropperLoupe(image: sample.lens, pixelSide: sample.pixelSide * CGFloat(zoom),
                        color: CGColor(srgbRed: CGFloat(color.x), green: CGFloat(color.y),
                                       blue: CGFloat(color.z), alpha: 1))
            .position(point)
    }
}
