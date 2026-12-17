//
//  WatchCanvasView.swift
//  Paint Anytime
//
//  Created by Denis Kolchev on 20.09.2026.
//

import SwiftUI
import WatchKit
import os

struct WatchCanvasView: View {
    @AppStorage(AppLanguage.storageKey) private var languageCode = AppLanguage.defaultCode
    @ObservedObject var controller: CanvasController
    @ObservedObject var lasso = WatchLassoController()
    @ObservedObject var tutorial = TutorialSession.inactive
    var lassoToolbarInput: WatchLassoToolbarInput? = nil
    var onArtworkPrepared: (Bool) -> Void = { _ in }
    var rendersArtwork = true
    var acceptsInput = true
    var acceptsZoomOnlyInput = false
    var protectedControls: [CanvasToolbarControl: CGRect] = [:]
    // Resolve live menu bounds only at gesture start, without observing menu animation.
    var protectedControlsProvider: (() -> [CanvasToolbarControl: CGRect])? = nil
    @Binding var isMovingCanvas: Bool
    var isEyedropperActive = false
    var onSampleColor: (SIMD4<Float>) -> Void = { _ in }
    @Environment(\.displayScale) private var displayScale
    @State private var fillWorker = WatchFillWorker()
    @State private var fillTask: Task<Void, Never>?
    @State private var fillRequestID: UUID?
    /// Tiles of the zoomed canvas above the paper raster; see `CanvasTileSet`.
    @State private var tileSet = CanvasTileSet()
    /// The paper raster shows the moving lasso selection; see `WatchRasterArtwork.onSelectionShown`.
    @State private var paperShowsSelection = false
    private struct TileRequest: Equatable {
        let plan: CanvasTilePlan?
        let isIdle: Bool
    }
    /// The viewport raster's planned place; a drag holds it until the finger lifts.
    private struct LiveRegionRequest: Equatable {
        let identity: [CGFloat]?
        let isDragging: Bool
    }
    @State private var eyedropper = CanvasEyedropper()
    var onCanvasInteraction: () -> Void = {}
    /// A short tap that landed on the canvas inside a protected control's zone. With the
    /// native bars hidden, taps on a drawn control sometimes reach the canvas under it
    /// instead of the control; the screen forwards them to that control.
    var onProtectedTap: (CanvasToolbarControl) -> Void = { _ in }
    /// Receives the zoom on every Crown change, for the status overlay.
    var zoomReadout: CanvasZoomReadout? = nil
    /// The protected control the current gesture started on.
    @State private var protectedStartControl: CanvasToolbarControl?
    @State private var crownZoom = 1.0
    /// The canvas viewport, for the Crown's zoom limit (the Crown modifier sits outside
    /// the GeometryReader).
    @State private var viewportSize = CGSize.zero
    @AppStorage(CanvasPixelView.storageKey) private var pixelMode = CanvasPixelView.Mode.smooth
    /// The tutorial's canvases keep the regular rendering. Auto follows the settled zoom
    /// (`zoom`, with the 100% snap), so it switches once per Crown detent at most.
    private var pixelGridScale: CGFloat? {
        guard !tutorial.isActive, viewportSize.width > 0, viewportSize.height > 0 else { return nil }
        let screenScale = displayScale * canvasFit(viewportSize) * CGFloat(zoom)
        return CanvasPixelView.activeGridScale(pixelMode, displayScale: displayScale, screenScale: screenScale)
    }
    @State private var offset = CGSize.zero
    @State private var panOrigin: CGSize?
    /// The eyedropper gesture under way: under the finger or by the handle.
    @State private var eyedropperGesture: EyedropperHandle.Gesture?
    @State private var acceptsCurrentGesture: Bool?
    @State private var lassoGestureStartBounds: CGRect?
    @State private var blockedEraserLayerID: UUID?
    @GestureState private var isDragging = false
    @State private var shapeHoldTask: Task<Void, Never>?
    @State private var shapeHoldAnchor: CGPoint?
    @State private var failedCircleImage: CGImage?
    @State private var failedCircleOpacity = 1.0
    @State private var failedCircleKind: ShapeRecognizer.Kind?
    @ObservedObject var guides = PerspectiveGuides.shared
    @ObservedObject var renderDebug = RenderDebugSettings.shared
    /// Queues live frames straight from the touch handler (Direct submit).
    @State private var liveSubmitter = LiveFrameSubmitter()
    /// Who draws the live stroke over zoom tiles, and lifted strokes held there.
    @State private var strokeRouting = TileStrokeRouting()
    /// One region raster over the visible area on the tiles' grid; see `TileStrokeRouting`.
    @State private var liveRegion: WatchRasterArtwork.Region?
    /// A viewport raster whose render failed (memory): shown at rest it would keep an old
    /// frame over the view, so the tiles show that place instead until the view moves.
    @State private var failedRegion: [CGFloat]?
    @State private var guideDrag: PerspectiveGuideDrag?
    /// Guide state before the current handle drag, recorded as one Undo step when it ends.
    @State private var guidesBeforeDrag: PerspectiveGuides.Snapshot?
    // A stroke that starts on a guide waits for its direction before choosing a ruler.
    @State private var isRulerPending = false
    @Environment(\.scenePhase) private var scenePhase

    private var showsGuides: Bool {
        guides.isEnabled && rendersArtwork && !lasso.isActive && tutorial.showsPerspectiveGuides
    }

    private var needsLayerRendering: Bool {
        controller.document.layers.count != 1 || controller.document.effectiveBackgroundColor != SIMD4(1, 1, 1, 1)
        || !controller.selectedLayer.isVisible || controller.selectedLayer.opacity != 1
        || controller.selectedLayer.locksTransparency || controller.containsTransparencyLockedStrokes
    }

    /// The ink tip draws above all layers; allow it only when nothing would cover,
    /// fade or clip the live stroke in the real frame.
    private var allowsInkTip: Bool {
        let layer = controller.selectedLayer
        return !lasso.isActive && layer.isVisible && layer.opacity >= 1 && !layer.locksTransparency
            && !controller.document.isClipped(at: controller.selectedLayerIndex)
            && controller.document.layers.last(where: { $0.isVisible && $0.opacity > 0 })?.id == layer.id
    }

    /// Zoom tiles are on screen and an opaque vector stroke may be drawn once above them
    /// (`VectorStrokeOverlay`) instead of by each tile: under the same conditions as the
    /// ink tip, and not in pixel view, where the tiles show blocky pixels the smooth
    /// geometry would jump to at the lift.
    private var strokeOverlayAllowed: Bool {
        RenderStageSwitches.isOn(.vectorStrokeOverlay) && !tileSet.tiles.isEmpty && pixelGridScale == nil
            && allowsInkTip
    }

    private func drawsOverTiles(_ style: PencilStyle) -> Bool {
        strokeOverlayAllowed && VectorStrokeOverlay.supports(style)
    }

    /// Who draws `stroke` (`TileStrokeRouting`), decided at its first sample.
    private func strokeRoute(_ stroke: Stroke, visible: CGRect, paper: CGSize) -> TileStrokeRouting.Route {
        strokeRouting.route(for: stroke, layerID: controller.selectedLayer.id) {
            if drawsOverTiles(stroke.style) { return .vectorOverlay }
            if viewportRasterTakes(stroke, visible: visible, paper: paper) { return .viewportRaster }
            return .tiles
        }
    }

    /// The viewport raster is shown, covers the view and has a frame there. Object erasing
    /// edits the document mid-stroke and stays with the tiles, like a lasso session.
    private func viewportRasterTakes(_ stroke: Stroke, visible: CGRect, paper: CGSize) -> Bool {
        RenderStageSwitches.isOn(.viewportStrokeRaster) && viewportRasterCovers(visible, paper: paper)
            && !(stroke.style.instrument == .eraser && stroke.style.eraserMode == .objects)
    }

    /// The viewport raster is on screen: it exists, no lasso session shows its own textures,
    /// and it appeared with a frame of the current revision (`TileStrokeRouting.viewportVisible`).
    /// Shown at rest too: it renders every revision as one frame, so an Undo or Redo changes
    /// the whole view at once instead of tile by tile. Its frames are opaque, also over
    /// transparent paper (`fillCheckerboard`); while it covers the view the rasters below
    /// are hidden (`hidesBelowViewport`), which spares compositing them.
    private var showsViewportRaster: Bool {
        strokeRouting.viewportVisible(liveRegion?.identity, revision: controller.documentRevision,
                                      allowed: !lasso.isActive)
    }

    /// The shown viewport raster covers all of the paper in view: the tiles below are hidden.
    private func viewportRasterCovers(_ visible: CGRect, paper: CGSize) -> Bool {
        guard showsViewportRaster, let region = liveRegion else { return false }
        let shown = visible.intersection(CGRect(origin: .zero, size: paper))
        let rect = CGRect(origin: region.origin, size: region.size).insetBy(dx: -1 / region.scale, dy: -1 / region.scale)
        return !shown.isNull && rect.contains(shown)
    }

    /// The region raster over the visible area that draws strokes of other brushes, or nil.
    /// On the tiles' pixel grid, so it matches them pixel for pixel; only once the tiles of
    /// their scale are complete (no fallback scale, whose memory it would add to); only over
    /// an opaque paper, so the tiles below never show through it.
    private func liveRegionPlan(size: CGSize, paper: CGSize) -> WatchRasterArtwork.Region? {
        // Kept through a lasso session (hidden, rendering behind), so it is warm when the
        // session ends; its edits hide the tiles until they rerender (`completeScale` nil),
        // which keeps a raster of their scale rather than dropping it.
        guard RenderStageSwitches.isOn(.viewportStrokeRaster), let scale = tileSet.tileScale,
              tileSet.fallbackScale == nil,
              tileSet.completeScale == scale || liveRegion?.scale == scale else { return nil }
        let view = viewport(size)
        // A couple of screen points of margin keep the view's edge pixels inside.
        let pad = 2 / max(0.01, CGFloat(view.zoom) * view.fit)
        let rect = view.visibleRect.insetBy(dx: -pad, dy: -pad).intersection(CGRect(origin: .zero, size: paper))
        guard !rect.isNull, !rect.isEmpty else { return nil }
        let minX = floor(rect.minX * scale), minY = floor(rect.minY * scale)
        let maxX = min(ceil(paper.width * scale), ceil(rect.maxX * scale))
        let maxY = min(ceil(paper.height * scale), ceil(rect.maxY * scale))
        guard maxX > minX, maxY > minY else { return nil }
        // Slightly under the pixel count, like `RegionTiling.tile`.
        let region = WatchRasterArtwork.Region(origin: CGPoint(x: minX / scale, y: minY / scale),
            size: CGSize(width: (maxX - minX - 0.001) / scale, height: (maxY - minY - 0.001) / scale),
            scale: scale)
        return region.identity == failedRegion ? nil : region
    }

    /// Moves the viewport raster: each new place renders every layer there again. After a
    /// pan, as soon as the finger lifts (nothing moves the view until the next gesture);
    /// after a Crown zoom, once it has been still for a moment. Never under a stroke or a
    /// hold it is showing.
    private func updateLiveRegion(size: CGSize, paper: CGSize) async {
        let plan = liveRegionPlan(size: size, paper: paper)
        guard plan != liveRegion, !isDragging else { return }
        let isPan = plan.map { next in liveRegion.map { $0.size == next.size && $0.scale == next.scale } ?? false } ?? false
        if plan != nil, !isPan {
            do { try await Task.sleep(for: .milliseconds(300)) } catch { return }
        }
        while controller.activeStroke != nil || strokeRouting.holdsViewportRaster {
            do { try await Task.sleep(for: .milliseconds(100)) } catch { return }
        }
        liveRegion = plan
    }

    /// Bottom to top: held lifted strokes, then the live one if the overlay draws it.
    /// Called in the live-stroke observer, which alone re-evaluates when a hold ends.
    private func overlayStrokes(drawsLive: Bool, document: CanvasDocument) -> [Stroke] {
        var strokes = strokeOverlayAllowed
            ? strokeRouting.heldVectorStrokes(in: document, layerID: controller.selectedLayer.id) : []
        if drawsLive, let stroke = controller.activeStroke {
            strokes.append(stroke)
        } else if controller.activeStroke == nil, strokeOverlayAllowed, strokeRouting.liftedRoute == .vectorOverlay,
                  let drawing = strokeRouting.drawing, drawing.layerID == controller.selectedLayer.id,
                  let lifted = document.layers.first(where: { $0.id == drawing.layerID })?
                      .strokes.last(where: { $0.id == drawing.strokeID }),
                  !strokes.contains(where: { $0.id == lifted.id }) {
            // Lifted, and the hold starts in `onChange` after this update: draw the committed
            // stroke meanwhile, or it would be missing for a frame.
            strokes.append(lifted)
        }
        return strokes
    }

    /// Pixels per canvas point of the rasters the vector overlay's strokes land in: the
    /// finest shown tiles over the view (their scale can sit under the screen's when the
    /// memory budget lowers it), else the paper's.
    private func overlayRasterScale(shownTiles: [RegionTile], visible: CGRect, paper: CGSize, fit: CGFloat) -> CGFloat {
        if let scale = shownTiles.filter({ $0.rect.intersects(visible) }).map(\.id.scale).max() { return scale }
        return WatchBitmapRenderer.rasterScale(displayScale: displayScale, zoom: 1, fit: fit, canvasSize: paper,
                                               layerCount: controller.document.layers.count)
    }

    /// The stroke drawn above the tiles is committed: keep it there until the rasters on
    /// screen show the commit, instead of letting it vanish and come back tile by tile.
    private func holdLiftedStroke(size: CGSize, paper: CGSize) {
        guard let drawing = strokeRouting.takeDrawing(), drawing.layerID == controller.selectedLayer.id,
              controller.selectedLayer.strokes.last(where: { $0.id == drawing.strokeID }) != nil else { return }
        strokeRouting.noteCommit(revision: controller.documentRevision)
        guard drawing.route != .tiles else { return }
        let visible = visibleCanvasRect(size)
        var rasters: Set<TileStrokeRouting.Raster> = []
        if viewportRasterCovers(visible, paper: paper) {
            // Only the viewport raster is visible: the tiles below catch up unseen.
            rasters.insert(.viewport)
        } else {
            let shown = tileSet.shownTiles().filter { $0.rect.intersects(visible) }
            rasters.formUnion(shown.map { .tile($0.id) })
            if !tileSet.coversView(visible, paper: paper, shownIDs: Set(shown.map(\.id))) {
                rasters.insert(.paper)
            }
            if showsViewportRaster { rasters.insert(.viewport) }
        }
        strokeRouting.hold(strokeID: drawing.strokeID, layerID: drawing.layerID, route: drawing.route,
                           revision: controller.documentRevision, over: rasters)
    }

    private var zoom: Double { CanvasZoomStops.shown(crownZoom) }

    /// Up to 51200%, stopping once one canvas point fills `maximumPointZoom` screen points
    /// (one saved pixel 64 points on a 2× display): a screen-sized canvas reaches 12800%
    /// (~1.5 points of it across the screen), a 1024 pt one 51200%. Never below
    /// `minimumMaximumZoom`. Rounded down to a Crown stop (`CanvasZoomStops`), so the
    /// limit is a round percent too.
    static let maximumZoomLimit = 512.0
    static let maximumPointZoom = 128.0
    static let minimumMaximumZoom = 32.0

    private var maximumZoomIndex: Int {
        guard viewportSize.width > 0, viewportSize.height > 0 else { return CanvasZoomStops.lastIndex(atMost: 8) }
        let fit = Double(canvasFit(viewportSize))
        guard fit.isFinite, fit > 0 else { return CanvasZoomStops.lastIndex(atMost: 8) }
        let limit = min(Self.maximumZoomLimit, max(Self.minimumMaximumZoom, Self.maximumPointZoom / fit))
        return CanvasZoomStops.lastIndex(atMost: limit)
    }
    private var maximumZoom: Double { CanvasZoomStops.all[maximumZoomIndex] }
    @FocusState private var crownFocused: Bool
    /// watchOS flashes the Crown indicator when the canvas takes Crown focus, for example
    /// as it appears after the welcome flow. The system can focus the canvas itself in the
    /// same update that makes it focusable, before any task runs, so the indicator is
    /// derived: hidden for every new focus request until this request has settled.
    @State private var crownIndicatorRequest: CrownFocusRequest?
    private var hidesCrownIndicator: Bool {
        crownIndicatorRequest != CrownFocusRequest(enabled: shouldFocusCrown, step: tutorial.step)
    }
    private var shouldFocusCrown: Bool {
        scenePhase == .active && (acceptsInput || acceptsZoomOnlyInput) && tutorial.allowsCanvasZoom
    }
    private struct CrownFocusRequest: Equatable {
        let enabled: Bool
        let step: TutorialStep
    }

    var body: some View {
        let _ = TutorialDebug.trace("canvas.body", "input=\(acceptsInput) controls=\(protectedControls.count) \(tutorial.debugState)")
        let _ = RenderDiagnostics.bodyEvaluated(.canvas)
        GeometryReader { geometry in
            let paperSize = controller.document.size(fallback: geometry.size)
            let fit = canvasFit(geometry.size)
            let useLayers = lasso.isActive || needsLayerRendering
            Color(white: 0.16)
                .frame(width: geometry.size.width, height: geometry.size.height)
                .overlay {
                    // Hiding settings/gallery must not destroy the raster view's image and cache.
                    // Keep its identity so returning to the canvas displays the last frame immediately.
                    // Live samples re-evaluate only this observer, not the canvas or its menus.
                    LiveStrokeObserver(changes: controller.liveStroke) {
                        let displayedDocument = controller.document
                        // Evaluated per live sample too. Shown tiles stay on screen and draw the
                        // live stroke where it reaches them, at their resolution. The paper
                        // below draws it too unless shown tiles of the current scale cover the
                        // view (cheap: the paper is at screen resolution). Over zoom tiles the
                        // stroke is usually drawn above them instead (`TileStrokeRouting`).
                        let visibleRect = visibleCanvasRect(geometry.size)
                        // Padded by a few screen points, so a tile starts drawing the stroke
                        // before it arrives there.
                        let strokePad = 16 / max(0.01, CGFloat(zoom) * fit)
                        let strokeReach = controller.activeStroke.map {
                            WatchBitmapRenderer.reach(of: $0).insetBy(dx: -strokePad, dy: -strokePad)
                        } ?? .null
                        // A selection being moved, scaled or rotated lives only in the paper's
                        // selection textures: tiles of the document would show it in place.
                        // They stay until the paper shows it, sharp rather than a stale frame.
                        let shownTiles = lasso.previewState != nil && paperShowsSelection ? [] : tileSet.shownTiles()
                        let shownIDs = Set(shownTiles.map(\.id))
                        // Over zoom tiles the stroke is drawn once above them, by the vector
                        // overlay or the viewport raster; neither the tiles nor the paper draw it then.
                        let chosenRoute = controller.activeStroke.map {
                            strokeRoute($0, visible: visibleRect, paper: paperSize)
                        } ?? .tiles
                        // A viewport raster dropped mid-stroke (failed render): the tiles take over.
                        let route: TileStrokeRouting.Route = chosenRoute == .viewportRaster && liveRegion == nil
                            ? .tiles : chosenRoute
                        let liveIDs: Set<RegionTile.ID> = route != .tiles ? [] : Set(shownTiles.filter {
                            $0.rect.intersects(strokeReach) && $0.rect.intersects(visibleRect)
                        }.map(\.id))
                        let tilesCoverView = tileSet.coversView(visibleRect, paper: paperSize, shownIDs: shownIDs)
                        let paperIsLive = !tilesCoverView && route == .tiles
                        let strokesOverTiles = overlayStrokes(drawsLive: route == .vectorOverlay, document: displayedDocument)
                        let viewportRasterShown = showsViewportRaster
                        // Tiles under it are hidden: they render behind it at background priority,
                        // leaving the cores to the raster on screen (Undo shows sooner).
                        let viewportCovers = viewportRasterCovers(visibleRect, paper: paperSize)
                        // It alone is visible then: the rasters below are hidden (no compositing)
                        // and keep rendering. Its edge lies off screen (`liveRegionPlan` pads it).
                        let hidesBelowViewport = viewportCovers
                        // Near it (a pan's edges, a new place before its first frame), tiles still
                        // behind an Undo or Redo give way to the paper, which recalls that state
                        // from its history frames, instead of showing the old one cell by cell.
                        let staleTiles = liveRegion != nil ? strokeRouting.staleTiles : []
                        // Over transparent paper the tiles and the viewport raster carry the
                        // checkerboard in their frames (`fillCheckerboard`): opaque like over opaque
                        // paper, they hide what lies below, and the paper fills their seams.
                        // The ink tip draws above its own raster only: the paper's while it is live,
                        // else the tile under the newest sample.
                        let tipTile: RegionTile.ID? = paperIsLive ? nil : controller.activeStroke?.points.last.flatMap { last in
                            let p = CGPoint(x: CGFloat(last.position.x), y: CGFloat(last.position.y))
                                .applying(controller.activeStroke?.transform.affine ?? .identity)
                            return shownTiles.last { liveIDs.contains($0.id) && $0.rect.contains(p) }?.id
                        }
                        let screenScale = CGFloat(zoom) * fit
                        ZStack {
                            // Screen resolution of the whole paper: the region above sharpens the
                            // zoomed view within the memory budget. While a lasso selection moves,
                            // the paper shows its textures (the view at the tiles' resolution)
                            // instead, and after the commit until the tiles have caught up.
                            WatchRasterArtwork(document: useLayers ? displayedDocument : nil,
                                selectedLayerID: controller.selectedLayer.id, selectionPreview: lasso.previewState, selectionSeed: lasso.selectionSeed,
                                strokes: useLayers ? [] : (displayedDocument.layers.first?.strokes ?? []),
                                activeStroke: paperIsLive ? controller.activeStroke : nil, documentID: ObjectIdentifier(controller),
                                documentRevision: controller.documentRevision,
                                clearDocumentRevision: controller.clearDocumentRevision,
                                activeStrokeRevision: paperIsLive ? controller.activeStrokeRevision : 0,
                                activeStrokeID: controller.activeStrokeID, onFramePrepared: onArtworkPrepared,
                                onFrameShown: { strokeRouting.frameShown(.paper, revision: $0) }, zoom: 1,
                                fit: fit, liveSubmitter: paperIsLive ? liveSubmitter : nil,
                                allowsInkTip: paperIsLive && allowsInkTip, pixelGridScale: pixelGridScale,
                                selectionViewport: selectionViewport(size: geometry.size),
                                onSelectionShown: { paperShowsSelection = $0 },
                                onSelectionPrepared: { lasso.previewPrepared(sessionID: $0) },
                                holdsSelectionFrame: lasso.isActive && tileSet.isCompleting)
                            .frame(width: paperSize.width, height: paperSize.height)
                            // Hidden under the viewport raster; its checkerboard background stays.
                            .opacity(hidesBelowViewport ? 0 : 1)
                            .overlay {
                                if let failedCircleImage {
                                    Image(decorative: failedCircleImage, scale: displayScale)
                                        .resizable()
                                        .opacity(failedCircleOpacity)
                                        .allowsHitTesting(false)
                                        .accessibilityHidden(true)
                                        .task {
                                            do {
                                                // Let the initial opaque frame appear before starting the fade.
                                                try await Task.sleep(for: .milliseconds(20))
                                                withAnimation(.easeOut(duration: 0.22)) { failedCircleOpacity = 0 }
                                                try await Task.sleep(for: .milliseconds(220))
                                                self.failedCircleImage = nil
                                                tutorial.isFadingCircleAttempt = false
                                                tutorial.finishedCircleAttempt(kind: failedCircleKind)
                                            } catch {
                                                self.failedCircleImage = nil
                                                tutorial.isFadingCircleAttempt = false
                                            }
                                        }
                                }
                            }
                            .background {
                                if controller.document.effectiveBackgroundColor.w < 1 {
                                    TransparencyCheckerboard()
                                        .allowsHitTesting(false)
                                        .accessibilityHidden(true)
                                }
                            }
                            .clipped()
                            .overlay { Rectangle().strokeBorder(.gray.opacity(0.6), lineWidth: zoom < 1 ? 1 : 0) }
                            .scaleEffect(zoom * fit)
                            // Constrain layout after scaling: the paper must not resize the viewport.
                            .frame(width: geometry.size.width, height: geometry.size.height)
                            .offset(offset)
                            // Laid out in screen points, not magnified with the paper: see
                            // `WatchRasterArtwork.layoutScale`. Centred like the scaled paper.
                            ZStack(alignment: .topLeading) {
                                ForEach(tileSet.tiles) { tile in
                                    let live = liveIDs.contains(tile.id)
                                    WatchRasterArtwork(document: displayedDocument,
                                        selectedLayerID: controller.selectedLayer.id,
                                        strokes: [], activeStroke: live ? controller.activeStroke : nil,
                                        documentID: ObjectIdentifier(controller),
                                        documentRevision: controller.documentRevision,
                                        activeStrokeRevision: live ? controller.activeStrokeRevision : 0,
                                        activeStrokeID: controller.activeStrokeID,
                                        onFramePrepared: { succeeded in tileFramePrepared(tile.id, succeeded: succeeded) },
                                        onFrameShown: { strokeRouting.frameShown(.tile(tile.id), revision: $0) },
                                        zoom: zoom, fit: fit, liveSubmitter: live ? liveSubmitter : nil,
                                        allowsInkTip: live && tile.id == tipTile && allowsInkTip, region: tile.region,
                                        layoutScale: screenScale, paper: paperSize,
                                        rendersInBackground: viewportCovers || !tile.rect.intersects(visibleRect),
                                        pixelGridScale: pixelGridScale)
                                        .opacity(shownIDs.contains(tile.id) && !hidesBelowViewport
                                                 && !staleTiles.contains(tile.id) ? 1 : 0)
                                }
                            }
                            .frame(width: paperSize.width * screenScale, height: paperSize.height * screenScale,
                                   alignment: .topLeading)
                            .clipped()
                            .frame(width: geometry.size.width, height: geometry.size.height)
                            .offset(offset)
                            if let region = liveRegion {
                                // Shown over the view whenever it may be (`showsViewportRaster`),
                                // also at rest; hidden it still renders each revision (at background
                                // priority), so it is ready when it shows again.
                                let draws = route == .viewportRaster
                                WatchRasterArtwork(document: displayedDocument,
                                    selectedLayerID: controller.selectedLayer.id,
                                    strokes: [], activeStroke: draws ? controller.activeStroke : nil,
                                    documentID: ObjectIdentifier(controller),
                                    documentRevision: controller.documentRevision,
                                    activeStrokeRevision: draws ? controller.activeStrokeRevision : 0,
                                    activeStrokeID: controller.activeStrokeID,
                                    onFramePrepared: { succeeded in
                                        guard !succeeded, liveRegion == region else { return }
                                        failedRegion = region.identity
                                        liveRegion = nil
                                    },
                                    onFrameShown: { strokeRouting.viewportFrameShown(region.identity, revision: $0) },
                                    zoom: zoom, fit: fit, liveSubmitter: draws ? liveSubmitter : nil,
                                    allowsInkTip: draws && allowsInkTip, region: region,
                                    layoutScale: screenScale, paper: paperSize,
                                    // Hidden only in a lasso session; a new place renders at
                                    // full priority so it appears soon.
                                    rendersInBackground: lasso.isActive,
                                    pixelGridScale: pixelGridScale)
                                    .id(region.identity)
                                    .opacity(viewportRasterShown ? 1 : 0)
                                    .frame(width: paperSize.width * screenScale, height: paperSize.height * screenScale,
                                           alignment: .topLeading)
                                    .clipped()
                                    .frame(width: geometry.size.width, height: geometry.size.height)
                                    .offset(offset)
                            }
                            if !strokesOverTiles.isEmpty {
                                VectorStrokeOverlay(strokes: strokesOverTiles, visible: visibleRect,
                                                    layoutScale: screenScale,
                                                    rasterScale: overlayRasterScale(shownTiles: shownTiles,
                                                        visible: visibleRect, paper: paperSize, fit: fit))
                                    .frame(width: paperSize.width * screenScale, height: paperSize.height * screenScale,
                                           alignment: .topLeading)
                                    .clipped()
                                    .frame(width: geometry.size.width, height: geometry.size.height)
                                    .offset(offset)
                            }
                        }
                    }
                        .opacity(rendersArtwork ? 1 : 0)
                }
            .clipped()
            .overlay {
                // Over every layer, as in saved images; hidden with the artwork.
                if let frame = controller.document.frame {
                    CanvasFrameOverlay(frame: frame, canvasSize: paperSize,
                                       canvasToScreen: canvasToScreen(geometry.size))
                        .clipped()
                        .opacity(rendersArtwork ? 1 : 0)
                }
            }
            .overlay {
                ZStack {
                    if showsGuides {
                        PerspectiveGuidesOverlay(layout: guides.layout(paperSize: paperSize),
                            canvasToScreen: canvasToScreen(geometry.size), activeRuler: guides.activeRuler,
                            showsHandles: acceptsInput && !isMovingCanvas && !isEyedropperActive
                                && controller.activeStroke == nil && !isRulerPending)
                            .clipped()
                            .transition(.opacity)
                    }
                }
                // The tour's guides fade out once their lesson ends, after the stroke along them.
                // Only that change animates; the editor shows and hides them as before.
                .animation(.easeInOut(duration: 0.6), value: tutorial.showsPerspectiveGuides)
            }
            .overlay {
                if lasso.isActive {
                    WatchLassoOverlay(lasso: lasso, canvasToScreen: canvasToScreen(geometry.size))
                }
            }
            .overlay {
                LiveStrokeObserver(changes: controller.liveStroke) {
                if rendersArtwork, acceptsInput, isDragging, acceptsCurrentGesture == true,
                   !isMovingCanvas, !isEyedropperActive, !lasso.isActive,
                   let stroke = controller.activeStroke,
                   (stroke.style.instrument == .eraser || stroke.style.instrument == .blur),
                   let point = stroke.points.last?.position {
                    // Match the actual erasing radius and follow the paper's
                    // zoom and pan, keeping the outline itself 1.5 screen points.
                    let scale = zoom * fit
                    let diameter = CGFloat(stroke.style.width) * scale
                    let center = CGPoint(
                        x: (CGFloat(point.x) - paperSize.width / 2) * scale
                            + geometry.size.width / 2 + offset.width,
                        y: (CGFloat(point.y) - paperSize.height / 2) * scale
                            + geometry.size.height / 2 + offset.height)
                    Canvas { context, _ in
                        let ring = Path(ellipseIn: CGRect(
                            x: center.x - diameter / 2, y: center.y - diameter / 2,
                            width: diameter, height: diameter))
                        context.stroke(ring, with: .color(.black.opacity(0.65)), lineWidth: 1.5)
                    }
                    .clipped()
                    .allowsHitTesting(false)
                    .accessibilityHidden(true)
                }
                }
            }
            .overlay {
                if isEyedropperActive, let loupeImage = eyedropper.loupeImage, let loupePoint = eyedropper.loupePoint {
                    EyedropperLoupe(image: loupeImage, pixelSide: eyedropper.loupePixelSide,
                                    color: eyedropper.loupeColor)
                        .position(loupePoint)
                    EyedropperHandleBadge(loupe: loupePoint, screen: geometry.size,
                                          pinned: eyedropperGesture?.handleSide)
                }
            }
            .overlay {
                if fillRequestID != nil { ProgressView().allowsHitTesting(false) }
            }
            .overlay(alignment: renderDebug.hudPosition.alignment) {
                if RenderDebug.isEnabled, !TimelapseDebug.isEnabled, renderDebug.showsDebugInfo, renderDebug.showsHUD,
                   rendersArtwork {
                    RenderDebugOverlay()
                        .padding(renderDebug.hudPosition.insets)
                }
            }
            .overlay {
                if rendersArtwork && acceptsInput {
                    WatchLassoModeNotice(lasso: lasso)
                    SketchAssistNotice(lasso: lasso)
                }
            }
            .onChange(of: isEyedropperActive) { _, active in
                if active { prepareSampler(size: geometry.size) }
                else { eyedropper.reset() }
            }
            .onAppear { if isEyedropperActive { prepareSampler(size: geometry.size) } }
            .task(id: TileRequest(plan: tilePlan(size: geometry.size), isIdle: controller.activeStroke == nil)) {
                await updateTiles(size: geometry.size, paper: paperSize)
            }
            .task(id: LiveRegionRequest(identity: liveRegionPlan(size: geometry.size, paper: paperSize)?.identity,
                                        isDragging: isDragging)) {
                await updateLiveRegion(size: geometry.size, paper: paperSize)
            }
            .onChange(of: controller.activeStroke == nil) { _, idle in
                if idle {
                    tileSet.strokeEnded()
                    holdLiftedStroke(size: geometry.size, paper: paperSize)
                }
            }
            .onChange(of: geometry.size) { _, size in
                if isEyedropperActive { prepareSampler(size: size) }
            }
            .onChange(of: geometry.size, initial: true) { _, size in viewportSize = size }
            .onChange(of: controller.documentRevision) { _, revision in
                if isEyedropperActive { prepareSampler(size: geometry.size) }
                strokeRouting.documentChanged(to: revision, isStroking: controller.activeStroke != nil)
            }
            .onChange(of: crownZoom) { _, _ in
                if isEyedropperActive { updateSample(at: eyedropper.loupePoint ?? CGPoint(x: geometry.size.width / 2, y: geometry.size.height / 2), size: geometry.size) }
            }
            .onChange(of: WatchLassoToolbarInput.Mapping(
                frame: geometry.frame(in: .global), paperSize: paperSize, offset: offset,
                zoomScale: zoom * fit, rasterScale: min(4, max(1, displayScale)),
                enabled: acceptsInput && tutorial.acceptsActions && (lasso.isActive ? tutorial.allowsLassoInput : tutorial.allowsDrawing)
                    && !tutorial.isFadingCircleAttempt && scenePhase == .active), initial: true) { _, mapping in
                lassoToolbarInput?.mapping = mapping
            }
            .contentShape(Rectangle())
            .gesture(
                DragGesture(minimumDistance: 0)
                    .updating($isDragging) { _, state, _ in state = true }
                    .onChanged { value in dragChanged(value, geometry: geometry, paperSize: paperSize, fit: fit) }
                    .onEnded { value in dragEnded(value, geometry: geometry, paperSize: paperSize) },
                including: acceptsInput && tutorial.acceptsActions && !tutorial.isFadingCircleAttempt ? .all : .none
            )
        }
        .ignoresSafeArea()
        .alert(L10n.text("Layer is locked"), isPresented: Binding(
            get: { blockedEraserLayerID != nil },
            set: { if !$0 { blockedEraserLayerID = nil } }
        ), presenting: blockedEraserLayerID) { layerID in
            Button(L10n.text("Unlock")) {
                controller.updateLayer(layerID) { $0.locksTransparency = false }
            }
            Button(L10n.text("Cancel"), role: .cancel) {}
        }
        // Keep the Crown target registered throughout the canvas exercise. The
        // binding below still rejects zoom until the lesson permits it.
        .focusable(acceptsInput || acceptsZoomOnlyInput)
        .focused($crownFocused)
        .digitalCrownRotation(detent: Binding(
            // The Crown turns through stop indices; each detent is one round percent.
            // Positions are `crownStep` apart, not 1: the Crown's rotation per click
            // follows the value distance, and 1 per stop made every click take far more
            // turning than the earlier 0.05 log2 steps.
            get: { Double(CanvasZoomStops.index(nearest: crownZoom)) * CanvasZoomStops.crownStep },
            set: { position in applyCrownPosition(position) }
        ), from: 0, through: Double(maximumZoomIndex) * CanvasZoomStops.crownStep,
           by: CanvasZoomStops.crownStep, sensitivity: .low,
           isContinuous: false, isHapticFeedbackEnabled: false,
           onChange: { [step = tutorial.step] event in
                tutorial.usedCrown(in: step, velocity: event.velocity)
            })
        .digitalCrownAccessory(hidesCrownIndicator ? .hidden : .automatic)
        .accessibilityLabel(lasso.isActive ? L10n.text(lasso.mode.title) : isMovingCanvas ? L10n.text("Moving canvas") : L10n.text("Finger drawing canvas"))
        .accessibilityValue(L10n.format("Zoom %d percent", Int((zoom * 100).rounded())))
        .task(id: CrownFocusRequest(enabled: shouldFocusCrown, step: tutorial.step)) {
            crownFocused = false
            guard shouldFocusCrown else { return }
            // Zoom -> pan keeps zoom enabled, but replaces the lesson UI.
            // Reacquire focus after that transition too, not just false -> true.
            // watchOS 10 can discard focus requested in the same update that
            // enables a target. Wait for it to be installed in the focus tree.
            // Cancellation prevents a hidden canvas stealing focus from tools.
            let request = CrownFocusRequest(enabled: shouldFocusCrown, step: tutorial.step)
            do {
                try await Task.sleep(for: .milliseconds(100))
                try Task.checkCancellation()
                crownFocused = true
                // Long enough for the focus flash; turning in the meantime still zooms.
                try await Task.sleep(for: .milliseconds(800))
                try Task.checkCancellation()
                crownIndicatorRequest = request
            } catch {}
        }
        .onChange(of: isDragging) { _, dragging in
            if !dragging {
                // After a normal onEnded the touch is already closed and this does nothing.
                cancelShapeHold()
                // A normal onEnded already commits and clears the stroke.
                // A cancelled gesture has no onEnded and must not remain live. watchOS cancels
                // strokes started at the screen edge once its edge gesture takes over: keep
                // what was drawn up to its last sample. The tutorial grades its own strokes.
                if let last = controller.activeStroke?.points.last, !tutorial.isActive {
                    controller.endStroke(at: last)
                } else if controller.activeStroke != nil {
                    controller.cancelStroke()
                }
                lasso.cancelGesture()
                panOrigin = nil
                eyedropperGesture = nil
                acceptsCurrentGesture = nil
                protectedStartControl = nil
                endGuideInteraction()
            }
        }
        .onChange(of: isMovingCanvas) { _, moving in
            cancelShapeHold()
            if moving { controller.cancelStroke() }
            panOrigin = nil
            if !moving && zoom == 1 { crownZoom = 1 }
        }
        // A resized canvas or viewport can lower the limit below the current zoom.
        .onChange(of: maximumZoom) { _, limit in
            guard crownZoom > limit else { return }
            let ratio = limit / zoom
            crownZoom = limit
            offset = CGSize(width: offset.width * ratio, height: offset.height * ratio)
        }
        .onChange(of: acceptsInput) { _, enabled in
            TutorialDebug.trace("canvas.enabled.enter", "value=\(enabled)")
            defer { TutorialDebug.trace("canvas.enabled.exit", "focused=\(crownFocused)") }
            if !enabled { cancelFill(); cancelShapeHold(); controller.cancelStroke(); lasso.cancelGesture() }
        }
        .onChange(of: controller.documentRevision) { _, _ in
            cancelFill()
            if lasso.isActive {
                // A lasso edit (move, duplicate, delete, undo) jumps: a tile's frame of the old
                // revision would show the selection at its old place until the tile caught up.
                // Hide the tiles until they have rendered the new revision; the paper holds
                // the result meanwhile.
                tileSet.hideUntilRerendered()
            }
            lasso.documentChanged(controller)
        }
        .onChange(of: controller.selectedLayerID) { _, _ in cancelFill(); lasso.documentChanged(controller) }
        .alert(L10n.text("Could not create selection"), isPresented: Binding(
            get: { lasso.errorMessage != nil }, set: { if !$0 { lasso.errorMessage = nil } }
        )) {
            Button(L10n.text("OK"), role: .cancel) { lasso.errorMessage = nil }
        }
        .onChange(of: scenePhase) { _, phase in
            if phase != .active { cancelFill(); cancelShapeHold(); controller.cancelStroke(); lasso.cancelGesture() }
        }
        .onDisappear {
            cancelFill()
            cancelShapeHold()
            controller.cancelStroke()
            lasso.deactivate()
        }
    }

    // MARK: - Touch

    private func dragChanged(_ value: DragGesture.Value, geometry: GeometryProxy, paperSize: CGSize, fit: CGFloat) {
        // Speed HUD: touch event age, then handler, stroke geometry, object erasing.
        let inputStarted = RenderDiagnostics.inputBegan(eventTime: value.time)
        defer { RenderDiagnostics.end(.input, inputStarted) }
        guard fillRequestID == nil, acceptsInput && tutorial.acceptsActions && !tutorial.isFadingCircleAttempt && blockedEraserLayerID == nil else {
            return
        }
        guard (lasso.isActive ? tutorial.allowsLassoInput : isMovingCanvas ? tutorial.allowsCanvasPan : tutorial.allowsDrawing) else {
            return
        }
        tutorial.activity()
        if acceptsCurrentGesture == nil {
            let protected = protectedControl(at: value.startLocation,
                canvasFrame: geometry.frame(in: .global))
            acceptsCurrentGesture = protected == nil
            protectedStartControl = protected
            if acceptsCurrentGesture == true {
                onCanvasInteraction()
                if lasso.isActive {
                    lassoGestureStartBounds = lasso.bounds
                    lasso.begin(at: canvasPoint(value.startLocation, size: geometry.size),
                        tolerance: WatchLassoGeometry.handleHitRadius / (zoom * fit),
                        visibleRect: CGRect(origin: .zero, size: geometry.size)
                            .applying(canvasToScreen(geometry.size).inverted()),
                        controller: controller)
                } else if showsGuides, !isMovingCanvas, !isEyedropperActive {
                    guideDrag = PerspectiveGuideDrag.start(at: value.startLocation, guides: guides,
                                                           viewport: viewport(geometry.size))
                    guidesBeforeDrag = guideDrag == nil ? nil : guides.snapshot
                }
            }
        }
        // Keep the initial decision even when controls hide or the finger moves away.
        guard acceptsCurrentGesture == true else { return }
        if lasso.isActive {
            cancelShapeHold()
            lasso.update(at: canvasPoint(value.location, size: geometry.size), pointSpacing: 1 / (zoom * fit))
            return
        }
        if isMovingCanvas && isEyedropperActive {
            let gesture = eyedropperGesture ?? EyedropperHandle.Gesture.begin(
                at: value.startLocation, loupe: eyedropper.loupePoint, screen: geometry.size)
            if eyedropperGesture == nil {
                eyedropperGesture = gesture
                // Confirm the grab once, as the lasso's handles do.
                if gesture.handleSide != nil { WKInterfaceDevice.current().play(.click) }
            }
            updateSample(at: gesture.location(finger: value.location, translation: value.translation,
                                              screen: geometry.size), size: geometry.size)
            return
        }
        if isMovingCanvas {
            cancelShapeHold()
            if panOrigin == nil { panOrigin = offset }
            let origin = panOrigin ?? offset
            let proposed = CGSize(width: origin.width + value.translation.width,
                                  height: origin.height + value.translation.height)
            let wasCentered = offset == .zero
            // Use screen points so the magnet feels the same at every zoom.
            // A wider release radius prevents repeated clicks near the boundary.
            let radius: CGFloat = wasCentered ? 12 : 8
            let isCentered = hypot(proposed.width, proposed.height) <= radius
            let nextOffset: CGSize = isCentered ? .zero : proposed
            if nextOffset != offset { tutorial.record(.panned) }
            offset = nextOffset
            if isCentered && !wasCentered {
                WKInterfaceDevice.current().play(.click)
            }
            return
        }
        if let guideDrag {
            cancelShapeHold()
            self.guideDrag = guideDrag.updated(from: value.startLocation, to: value.location, guides: guides,
                                               viewport: viewport(geometry.size))
            return
        }
        guard controller.pencilStyle.instrument != .fill else { return }
        if controller.pencilStyle.instrument == .eraser,
           controller.selectedLayer.isVisible,
           controller.selectedLayer.locksTransparency {
            // Reject the whole gesture; unlocking requires a fresh touch to erase.
            acceptsCurrentGesture = false
            cancelShapeHold()
            blockedEraserLayerID = controller.selectedLayer.id
            return
        }
        let start = canvasPoint(value.startLocation, size: geometry.size)
        // Preserve off-canvas samples so a stroke can enter the paper naturally.
        // The artwork view and exported bitmap clip ink to the canvas bounds.
        if controller.activeStroke == nil {
            let scale = zoom * fit
            let tolerance = Self.rulerTolerance / scale
            // With guides on every stroke follows one: a start between guides
            // snaps to the nearest, so nothing can be drawn off them.
            if !isRulerPending, guides.activeRuler == nil, showsGuides {
                isRulerPending = true
            }
            if isRulerPending {
                // Choose the ruler from the initial direction, measured on screen.
                guard hypot(value.location.x - value.startLocation.x,
                            value.location.y - value.startLocation.y) >= Self.rulerDecisionDistance
                else { return }
                isRulerPending = false
                guides.activeRuler = guides.layout(paperSize: paperSize).ruler(from: start,
                    toward: canvasPoint(value.location, size: geometry.size), tolerance: tolerance)
            }
            controller.beginStroke(at: sample(at: ruled(start), time: value.time))
            if BrushTimingLog.isEnabled { RenderDiagnostics.strokeBegan(strokeTimingInfo()) }
        }
        controller.continueStroke(at: sample(
            at: ruled(canvasPoint(value.location, size: geometry.size)), time: value.time))
        RenderDiagnostics.sampleApplied()
        liveSubmitter.submitLive(controller.activeStroke, revision: controller.activeStrokeRevision,
                                 strokeID: controller.activeStrokeID)
        // A ruled line is already exact; shape recognition would only distort it.
        if guides.activeRuler == nil { scheduleShapeHold(at: value.location) }
    }

    private func dragEnded(_ value: DragGesture.Value, geometry: GeometryProxy, paperSize: CGSize) {
        cancelShapeHold()
        if acceptsCurrentGesture == false, let control = protectedStartControl,
           hypot(value.translation.width, value.translation.height) < Self.protectedTapSlop {
            // A tap, not a stroke: it belongs to the control it started on.
            onProtectedTap(control)
        }
        defer { acceptsCurrentGesture = nil; protectedStartControl = nil; panOrigin = nil; eyedropperGesture = nil; lassoGestureStartBounds = nil; endGuideInteraction() }
        guard acceptsInput && acceptsCurrentGesture == true else { return }
        if guideDrag != nil { return }
        if lasso.isActive {
            let previousRevision = controller.documentRevision
            lasso.end(at: canvasPoint(value.location, size: geometry.size), controller: controller,
                size: paperSize, scale: min(4, max(1, displayScale))) { selected in
                    tutorial.record(selected ? .selectedLasso : .failedLassoSelection)
                }
            if controller.documentRevision != previousRevision,
               lassoGestureStartBounds != nil, lasso.bounds != lassoGestureStartBounds {
                tutorial.record(.transformedLasso)
            }
            return
        }
        if isMovingCanvas {
            panOrigin = nil
            return
        }
        if controller.pencilStyle.instrument == .fill {
            let point = canvasPoint(value.startLocation, size: geometry.size)
            startFill(at: point, size: controller.document.size(fallback: geometry.size))
            return
        }
        if isRulerPending && controller.activeStroke == nil {
            // A tap leaves a dot on the nearest guide.
            let tap = canvasPoint(value.startLocation, size: geometry.size)
            controller.beginStroke(at: sample(
                at: guides.layout(paperSize: paperSize).snappedPoint(tap), time: value.time))
        }
        guard controller.activeStroke != nil else { return }
        let recognizedKind = controller.recognizedShapeKind
        if tutorial.isActive, tutorial.step == .holdCircle, tutorial.acceptsActions,
           recognizedKind != .circle, recognizedKind != .ellipse {
            controller.continueStroke(at: sample(
                at: ruled(canvasPoint(value.location, size: geometry.size)), time: value.time))
            if let stroke = controller.activeStroke,
               let image = WatchBitmapRenderer.layerThumbnail(strokes: [stroke], size: paperSize,
                   scale: WatchBitmapRenderer.rasterScale(displayScale: displayScale, zoom: zoom)) {
                failedCircleKind = recognizedKind
                failedCircleOpacity = 1
                failedCircleImage = image
                tutorial.isFadingCircleAttempt = true
                // Failed practice strokes never enter the artwork or undo history.
                controller.cancelStroke()
                return
            }
        }
        let previousCount = controller.document.strokes.count
        // Read before the gesture's cleanup clears the ruler.
        let followedGuide = guides.activeRuler != nil
        if controller.isShapeSnapped { RenderDiagnostics.shapeLifted() }
        RenderDiagnostics.strokeLifted()
        controller.endStroke(at: sample(
            at: ruled(canvasPoint(value.location, size: geometry.size)), time: value.time))
        if controller.document.strokes.count > previousCount {
            tutorial.finishedCircleAttempt(kind: recognizedKind)
            // Before .stroke, which counts a miss in the guide lesson.
            if followedGuide { tutorial.record(.drewAlongGuide) }
            if controller.pencilStyle.instrument == .eraser { tutorial.record(.erased) }
            tutorial.record(.stroke)
            tutorial.finishedStroke(in: controller.selectedLayer)
        }
    }

    /// Head of the `-BrushTimingLog` stroke summary: brush and scene the stroke starts in.
    private func strokeTimingInfo() -> String {
        let style = controller.pencilStyle
        func short(_ value: Double) -> String { String((value * 100).rounded() / 100) }
        return "\(style.instrument) w\(short(Double(style.width))) op\(short(Double(style.effectiveOpacity)))"
            + " · zoom \(short(zoom)) tiles \(tileSet.tiles.count)"
            + " · layers \(controller.document.layers.count) strokes \(controller.document.strokes.count)"
    }

    private func protectedControl(at point: CGPoint, canvasFrame: CGRect) -> CanvasToolbarControl? {
        let screenPoint = CGPoint(x: canvasFrame.minX + point.x, y: canvasFrame.minY + point.y)
        return CanvasToolbarControl.hit(at: screenPoint, frames: protectedControlsProvider?() ?? protectedControls)
    }

    // Screen points, so guides feel the same at every zoom level.
    private static let rulerTolerance: CGFloat = 10
    private static let rulerDecisionDistance: CGFloat = 6
    /// A protected-zone touch that moved less than this is a tap for its control.
    private static let protectedTapSlop: CGFloat = 12

    private func ruled(_ point: CGPoint) -> CGPoint {
        guides.activeRuler?.project(point) ?? point
    }

    private func endGuideInteraction() {
        if guideDrag != nil { guides.savePlacement() }
        if let guidesBeforeDrag, controller.historyCompanion === guides {
            controller.recordCompanionChange(from: guidesBeforeDrag)
        }
        guideDrag = nil
        guidesBeforeDrag = nil
        isRulerPending = false
        if guides.activeRuler != nil { guides.activeRuler = nil }
    }

    private func sample(at point: CGPoint, time: Date) -> PointerSample {
        PointerSample(position: SIMD2(Float(point.x), Float(point.y)),
                      pressure: 1, timestamp: time.timeIntervalSinceReferenceDate)
    }

    // MARK: - Crown zoom

    private func applyCrownPosition(_ position: Double) {
        guard tutorial.allowsCanvasZoom else { return }
        guard (acceptsInput || acceptsZoomOnlyInput) && !isDragging && controller.activeStroke == nil else { return }
        let index = min(maximumZoomIndex, max(0, Int((position / CanvasZoomStops.crownStep).rounded())))
        let value = CanvasZoomStops.all[index]
        guard abs(value - crownZoom) > 0.000_1 else { return }
        let previousZoom = zoom
        let wasSnapped = previousZoom == 1
        if !lasso.isActive { isMovingCanvas = true }
        crownZoom = value
        zoomReadout?.show(zoom)
        // Keep the canvas point at the viewport center fixed, including
        // when entering or leaving the 100% zoom snap range.
        let ratio = zoom / previousZoom
        offset = CGSize(width: offset.width * ratio, height: offset.height * ratio)
        tutorial.changedZoom()
        if zoom == 1 && !wasSnapped { WKInterfaceDevice.current().play(.click) }
    }

    // MARK: - Fill

    private func cancelFill() {
        fillTask?.cancel()
        fillTask = nil
        fillRequestID = nil
    }

    private func startFill(at point: CGPoint, size: CGSize) {
        guard fillRequestID == nil, controller.selectedLayer.isVisible else { return }
        let layer = controller.selectedLayer
        let revision = controller.documentRevision
        let style = controller.pencilStyle
        let requestID = UUID()
        fillRequestID = requestID
        fillTask = Task { @MainActor in
            let result = await fillWorker.fill(layer: layer, size: size, point: point, style: style)
            guard fillRequestID == requestID else { return }
            fillTask = nil
            fillRequestID = nil
            guard !Task.isCancelled, controller.documentRevision == revision,
                  controller.selectedLayer.id == layer.id, let result else { return }
            controller.commitFill(result)
            tutorial.record(.filled)
        }
    }

    // MARK: - Eyedropper

    /// Renders the document for the eyedropper off the main thread; see `CanvasEyedropper`.
    private func prepareSampler(size: CGSize) {
        controller.cancelStroke()
        let document = controller.document
        let paper = document.size(fallback: size)
        let scale = CanvasEyedropper.renderScale(displayScale: displayScale, fit: canvasFit(size), zoom: zoom)
        let revision = controller.documentRevision
        let center = CGPoint(x: size.width / 2, y: size.height / 2)
        eyedropper.prepare(document: document, paper: paper, scale: scale,
            isCurrent: { controller.documentRevision == revision },
            onReady: { location in updateSample(at: location ?? center, size: size) })
    }

    private func updateSample(at location: CGPoint, size: CGSize) {
        if let color = eyedropper.sample(at: location, viewport: viewport(size)) { onSampleColor(color) }
    }

    // MARK: - Shape hold

    private func cancelShapeHold() {
        shapeHoldTask?.cancel()
        shapeHoldTask = nil
        shapeHoldAnchor = nil
    }

    private func scheduleShapeHold(at location: CGPoint) {
        guard let stroke = controller.activeStroke, stroke.style.instrument != .eraser,
              !controller.isShapeSnapped else { cancelShapeHold(); return }
        // Measure jitter on screen, keeping hold sensitivity stable under zoom.
        if let anchor = shapeHoldAnchor, hypot(location.x - anchor.x, location.y - anchor.y) < 2 { return }
        shapeHoldTask?.cancel()
        shapeHoldAnchor = location
        let gestureID = stroke.id
        let tolerance = Float(2 / zoom)
        let scheduledAt = RenderDiagnostics.begin()
        shapeHoldTask = Task { @MainActor in
            do {
                try await Task.sleep(for: .milliseconds(500))
                try Task.checkCancellation()
                guard controller.activeStroke?.id == gestureID, !isMovingCanvas,
                      tutorial.acceptsActions, tutorial.allowsDrawing else { return }
                let recognizeStarted = RenderDiagnostics.begin()
                let snapped = controller.recognizeActiveShape(adjustmentTolerance: tolerance)
                RenderDiagnostics.shapeRecognized(recognizeStarted, scheduledAt: scheduledAt,
                    kind: snapped ? controller.recognizedShapeKind.map { "\($0)" } : nil,
                    points: controller.activeStroke?.points.count ?? 0)
                if snapped {
                    WKInterfaceDevice.current().play(.click)
                    tutorial.finishedCircleAttempt(kind: controller.recognizedShapeKind, isStrokeComplete: false)
                }
            } catch { }
        }
    }

    // MARK: - Zoom tiles

    private func tilePlan(size: CGSize) -> CanvasTilePlan? {
        tileSet.plan(viewport: viewport(size), displayScale: displayScale, pixelGridScale: pixelGridScale,
                     document: controller.document, revision: controller.documentRevision)
    }

    private func updateTiles(size: CGSize, paper: CGSize) async {
        // A stroke keeps the tiles it draws in; tiles still rendering go on, new
        // ones are requested after lift.
        guard controller.activeStroke == nil else { return }
        guard let plan = tilePlan(size: size) else {
            if !tileSet.isClear { tileSet.clear() }
            tileSet.report(planless: zoom > 1)
            return
        }
        guard tileSet.needsApplying(plan) else { return }
        // Render new tiles only once zoom and pan have settled. 150 ms: an abandoned
        // tile stops at its next stroke (`renderInk` checks cancellation).
        do { try await Task.sleep(for: .milliseconds(150)) } catch { return }
        guard controller.activeStroke == nil else { return }
        tileSet.apply(plan, paper: paper, visible: visibleCanvasRect(size), isStroking: false)
    }

    private func tileFramePrepared(_ id: RegionTile.ID, succeeded: Bool) {
        guard tileSet.contains(id) else { return }
        guard succeeded else {
            tileSet.markFailed(id)
            return
        }
        // Frames after the first change nothing; skip the state write.
        guard !tileSet.readyTiles.contains(id) else { return }
        tileSet.markReady(id, isStroking: controller.activeStroke != nil, zoom: zoom)
    }

    private func selectionViewport(size: CGSize) -> WatchBitmapRenderer.SelectionViewport? {
        guard lasso.isActive else { return nil }
        return tileSet.selectionViewport(viewport: viewport(size), displayScale: displayScale,
            pixelGridScale: pixelGridScale, layerCount: controller.document.layers.count)
    }

    // MARK: - Geometry

    private func viewport(_ size: CGSize) -> CanvasViewport {
        CanvasViewport(viewSize: size, paper: controller.document.size(fallback: size), zoom: zoom, offset: offset)
    }

    private func canvasToScreen(_ size: CGSize) -> CGAffineTransform { viewport(size).canvasToScreen }

    /// Canvas points shown in a viewport of `size`, possibly beyond the paper.
    private func visibleCanvasRect(_ size: CGSize) -> CGRect { viewport(size).visibleRect }

    private func canvasFit(_ size: CGSize) -> CGFloat {
        CanvasViewport.fitScale(viewSize: size, paper: controller.document.size(fallback: size))
    }

    private func canvasPoint(_ point: CGPoint, size: CGSize) -> CGPoint { viewport(size).canvasPoint(point) }
}
