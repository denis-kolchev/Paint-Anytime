import SwiftUI
import Combine
import simd

/// Present a fully materialized Core Graphics bitmap, using the same brush
/// geometry as export without SwiftUI's Canvas/ImageRenderer preparation path.
struct WatchRasterArtwork: View {
    var document: CanvasDocument? = nil
    var selectedLayerID: UUID? = nil
    var selectionPreview: WatchSelectionPreview? = nil
    var selectionSeed: WatchSelectionPreview? = nil
    let strokes: [Stroke]
    let activeStroke: Stroke?
    let documentID: ObjectIdentifier
    let documentRevision: UInt64
    var clearDocumentRevision: UInt64? = nil
    let activeStrokeRevision: UInt64
    let activeStrokeID: UInt64
    var onFramePrepared: (Bool) -> Void = { _ in }
    let zoom: Double
    /// The paper's on-screen scale at 100% zoom; see `WatchBitmapRenderer.rasterScale`.
    var fit: CGFloat = 1
    /// Lets the touch handler queue live frames directly (Direct submit).
    var liveSubmitter: LiveFrameSubmitter? = nil
    /// The rasters on screen whose document frames show together; nil publishes each
    /// frame when ready. See `FrameActivation`.
    var activation: FrameActivation? = nil
    /// The live ink tip is drawn above every layer, so the caller allows it only when
    /// nothing covers or clips the live layer: topmost, fully opaque, not alpha-locked.
    var allowsInkTip = false
    /// A viewport region rendered instead of the whole canvas; see `Region`.
    var region: Region? = nil
    /// Layout points per canvas point, with `paper` in canvas points. Zoom tiles are laid
    /// out in screen points (`zoom × fit`) rather than magnified by the paper's `scaleEffect`:
    /// SwiftUI rounds frames to display pixels in the space they are laid out in, and the
    /// zoom magnified that rounding (up to 0.25 pt per tile at fractional tile sizes) into
    /// a visible shift each time tiles of another scale replaced the ones on screen.
    /// Regions only: selection textures (the paper's) stay in canvas points.
    var layoutScale: CGFloat = 1
    var paper: CGSize? = nil
    /// Whether a region may keep showing a frame of its previous place or resolution
    /// until the new one is ready. Only while that frame's document is current and no
    /// stroke is being drawn below it: otherwise it would hide newer ink.
    var showsStaleRegionFrame = true
    /// Renders at utility priority: tiles around the view, prepared for a pan, must not
    /// take the cores from the tiles on screen or from the live stroke.
    var rendersInBackground = false
    /// Pixel view (`CanvasPixelView`): the saved grid's scale, nil when off. Caps the
    /// raster at that scale; rasters on it are magnified without smoothing.
    var pixelGridScale: CGFloat? = nil
    /// Lasso: the view the selection textures cover and the resolution it shows; see
    /// `WatchBitmapRenderer.SelectionViewport`. Nil keeps whole-paper textures.
    var selectionViewport: WatchBitmapRenderer.SelectionViewport? = nil
    /// Whether this raster shows the moving selection (its textures or a replay of the
    /// gesture). Until then the canvas keeps the zoom tiles, sharp and in place, above it.
    var onSelectionShown: (Bool) -> Void = { _ in }
    /// The seed session whose textures are prepared (or could not be): a drag may start.
    var onSelectionPrepared: (UUID) -> Void = { _ in }
    /// After a lasso commit, keep the last textures (the committed result, sharp over the
    /// view) until the zoom tiles above have rendered it, instead of the paper's own
    /// screen-resolution frame.
    var holdsSelectionFrame = false
    @State private var rasterZoom: Double = 1

    /// Part of the canvas rendered at a resolution the full canvas could not afford.
    /// The view still spans the paper; the region's frame sits at its own place in it,
    /// and nothing is drawn where it has no frame yet.
    struct Region: Equatable {
        /// Canvas points on whole pixels of `scale`.
        let origin: CGPoint
        let size: CGSize
        let scale: CGFloat
    }

    private func key(paperSize: CGSize) -> WatchBitmapRenderer.CacheKey {
        if let region {
            return WatchBitmapRenderer.CacheKey(documentID: documentID, documentRevision: documentRevision,
                                                size: region.size, scale: region.scale, origin: region.origin,
                                                isRegion: true, paper: paperSize)
        }
        // Keep the previous resolution until Crown input settles.
        let scale = WatchBitmapRenderer.rasterScale(displayScale: displayScale, zoom: rasterZoom,
            fit: fit, canvasSize: paperSize, layerCount: document?.layers.count ?? 1)
        return WatchBitmapRenderer.CacheKey(documentID: documentID,
            documentRevision: documentRevision, size: paperSize,
            scale: pixelGridScale.map { min(scale, $0) } ?? scale)
    }
    @Environment(\.displayScale) private var displayScale

    var body: some View {
        let _ = TutorialDebug.trace("raster.body")
        GeometryReader { geometry in
            let _ = TutorialDebug.trace("raster.geometry", "size=\(geometry.size)")
            let paperSize = paper ?? geometry.size
            RasterFrame(clearDocumentRevision: clearDocumentRevision, onFramePrepared: onFramePrepared, document: document, selectedLayerID: selectedLayerID, selectionPreview: selectionPreview, selectionSeed: selectionSeed, strokes: strokes, activeStroke: activeStroke,
                        activeStrokeRevision: activeStrokeRevision, activeStrokeID: activeStrokeID,
                        key: key(paperSize: paperSize), paperSize: paperSize, layoutScale: layoutScale,
                        isRegion: region != nil,
                        showsStaleFrame: showsStaleRegionFrame, rendersInBackground: rendersInBackground,
                        pixelGridScale: pixelGridScale, selectionViewport: selectionViewport,
                        onSelectionShown: onSelectionShown, onSelectionPrepared: onSelectionPrepared,
                        holdsSelectionFrame: holdsSelectionFrame,
                        liveSubmitter: liveSubmitter, activation: activation,
                        allowsInkTip: allowsInkTip && selectionPreview == nil)
        }
        .task(id: zoom) {
            do {
                try await Task.sleep(for: .milliseconds(200))
                try Task.checkCancellation()
                rasterZoom = max(1, zoom)
            } catch {
                // A new zoom value restarts the quiet period.
            }
        }
    }

    private struct RasterFrame: View {
        var clearDocumentRevision: UInt64?
        @Environment(\.accessibilityReduceMotion) private var reduceMotion
        @State private var clearOpacity = 1.0
        var onFramePrepared: (Bool) -> Void
        let document: CanvasDocument?
        let selectedLayerID: UUID?
        let selectionPreview: WatchSelectionPreview?
        let selectionSeed: WatchSelectionPreview?
        let strokes: [Stroke]
        let activeStroke: Stroke?
        let activeStrokeRevision: UInt64
        let activeStrokeID: UInt64
        let key: WatchBitmapRenderer.CacheKey
        let paperSize: CGSize
        /// Layout points per canvas point; see `WatchRasterArtwork.layoutScale`.
        let layoutScale: CGFloat
        /// A region shows nothing until its first frame, letting the canvas below show.
        let isRegion: Bool
        let showsStaleFrame: Bool
        let rendersInBackground: Bool
        let pixelGridScale: CGFloat?
        let selectionViewport: WatchBitmapRenderer.SelectionViewport?
        var onSelectionShown: (Bool) -> Void
        var onSelectionPrepared: (UUID) -> Void
        let holdsSelectionFrame: Bool
        var liveSubmitter: LiveFrameSubmitter?
        var activation: FrameActivation?
        var allowsInkTip: Bool

        @StateObject private var frames = CanvasFrameQueue()

        /// `key` without the raster scale: textures follow the viewport, not the paper's
        /// raster, so a scale change must not restart their preparation.
        private var sceneKey: WatchBitmapRenderer.CacheKey {
            WatchBitmapRenderer.CacheKey(documentID: key.documentID, documentRevision: key.documentRevision,
                                         size: key.size, scale: 0, origin: key.origin, isRegion: key.isRegion)
        }
        @State private var finishedTransform: CGAffineTransform?

        /// Textures of the same document state fit whatever raster scale they were
        /// prepared at: each image carries its own scale and place. Requiring the exact
        /// key hid them for every zoom step until they were prepared again, and the old
        /// frame (the selection still at its old place) showed meanwhile.
        private func fits(_ texture: WatchBitmapRenderer.SelectionTexture) -> Bool {
            WatchBitmapRenderer.SelectionRenderCache.sameScene(texture.key, key)
        }

        private var displayFrame: WatchBitmapRenderer.ScreenFrame? {
            if let preview = selectionPreview, let prepared = frames.preparedFrame,
               let texture = prepared.selection, texture.sessionID == preview.sessionID, fits(texture) {
                return prepared
            }
            if holdsSelectionFrame, selectionPreview == nil, let held = frames.heldSelection,
               held.revision == key.documentRevision {
                return held.frame
            }
            return frames.frame
        }

        private var hasSelectionTexture: Bool {
            guard let texture = displayFrame?.selection, let selectionPreview else { return false }
            return texture.sessionID == selectionPreview.sessionID && fits(texture)
        }

        /// The moving selection is on screen: its textures, or a published replay frame.
        private var showsSelection: Bool {
            guard let selectionPreview else { return false }
            return hasSelectionTexture || frames.frameSessionID == selectionPreview.sessionID
        }

        private func displayedTransform(_ texture: WatchBitmapRenderer.SelectionTexture) -> CGAffineTransform {
            if let selectionPreview, selectionPreview.sessionID == texture.sessionID {
                return selectionPreview.transform
            }
            // Hold the last interactive frame until the committed/cancelled frame
            // is ready, rather than snapping back while it is being rendered.
            return finishedTransform ?? texture.transform
        }

        /// A raster has `ceil(size × scale)` pixels. Shown over `size`, a fractional last
        /// column or row (scale 2.25 on a 205 pt canvas) stretched the whole image towards
        /// it: content drifted by up to a fraction of a pixel, which zoom magnifies into a
        /// visible jump against the sharp region and misplaced the pixel-exact live tiles.
        /// Each pixel spans exactly `1 / scale` points; the caller clips the overhang.
        private func isOnPixelGrid(_ scale: CGFloat) -> Bool {
            pixelGridScale.map { abs(scale - $0) < 0.01 } ?? false
        }

        private static func pointSize(of image: CGImage, key: WatchBitmapRenderer.CacheKey) -> CGSize {
            guard image.width == Int(ceil(key.size.width * key.scale)),
                  image.height == Int(ceil(key.size.height * key.scale)) else { return key.size }
            return CGSize(width: CGFloat(image.width) / key.scale, height: CGFloat(image.height) / key.scale)
        }

        // No stroke arrays or point comparisons in task identity.
        private struct Request: Equatable {
            let key: WatchBitmapRenderer.CacheKey
            let activeStrokeRevision: UInt64
            let sessionID: UUID?
            let transform: CGAffineTransform?
            var viewport: WatchBitmapRenderer.SelectionViewport? = nil
        }

        /// An image of `scale` pixels per point placed at `rect`'s corner, one pixel per
        /// `1 / scale` points (no stretch towards a fractional last column).
        private func placed(_ image: CGImage, at origin: CGPoint, scale: CGFloat) -> some View {
            Image(decorative: image, scale: scale)
                .pixelGrid(isOnPixelGrid(scale))
                .resizable()
                .frame(width: CGFloat(image.width) / scale, height: CGFloat(image.height) / scale)
                .offset(x: origin.x, y: origin.y)
                .frame(width: key.size.width, height: key.size.height, alignment: .topLeading)
        }

        /// The lasso preview: the static scene over `staticRect` (the low-resolution
        /// underlay elsewhere), the selected layer with the moving selection between
        /// its lower and upper strokes, then the layers above.
        private func selectionArtwork(_ frame: WatchBitmapRenderer.ScreenFrame,
                                      _ texture: WatchBitmapRenderer.SelectionTexture) -> some View {
            let area = texture.staticRect, scale = texture.staticScale
            let paper = CGRect(origin: .zero, size: key.size)
            return ZStack(alignment: .topLeading) {
                if let underlay = texture.underlay {
                    Image(decorative: underlay, scale: CGFloat(underlay.width) / max(1, key.size.width))
                        .resizable()
                        .frame(width: key.size.width, height: key.size.height)
                        .mask {
                            Path { path in
                                path.addRect(paper)
                                path.addRect(area)
                            }
                            .fill(style: FillStyle(eoFill: true))
                        }
                }
                placed(frame.background, at: area.origin, scale: scale)
                ZStack(alignment: .topLeading) {
                    if let image = texture.layerBelow {
                        placed(image, at: area.origin, scale: scale)
                    }
                    placed(texture.image, at: texture.rect.origin, scale: texture.scale)
                        .transformEffect(displayedTransform(texture))
                    if let image = texture.layerAbove {
                        placed(image, at: area.origin, scale: scale)
                    }
                }
                .frame(width: key.size.width, height: key.size.height, alignment: .topLeading)
                .clipped()
                .compositingGroup()
                .opacity(Double(texture.opacity))
                if let image = texture.upperLayers {
                    placed(image, at: area.origin, scale: scale)
                }
            }
            .frame(width: key.size.width, height: key.size.height, alignment: .topLeading)
            .clipped()
            .frame(width: paperSize.width, height: paperSize.height, alignment: .topLeading)
        }

        /// A region frame rendered for the current place and resolution always shows; it
        /// catches up with commits incrementally. An older one only on the conditions of
        /// `showsStaleRegionFrame`, and for the document revision on screen.
        private var showsRegionFrame: Bool {
            guard isRegion, let shown = frames.frameKey else { return true }
            if shown.origin == key.origin && shown.size == key.size && shown.scale == key.scale { return true }
            return showsStaleFrame && shown.documentRevision == key.documentRevision
        }

        @ViewBuilder
        private func artwork(_ frame: WatchBitmapRenderer.ScreenFrame) -> some View {
            if let texture = frame.selection {
                selectionArtwork(frame, texture)
            } else {
                documentArtwork(frame)
            }
        }

        private func documentArtwork(_ frame: WatchBitmapRenderer.ScreenFrame) -> some View {
            // A region frame keeps the place and size it was rendered for until its
            // successor arrives; panning must not move stale pixels to a new place.
            let shown = isRegion ? (frames.frameKey ?? key) : key
            let backgroundSize = Self.pointSize(of: frame.background, key: shown)
            let s = layoutScale
            // Image scale in pixels per layout point, so each image's own size is the frame it
            // is shown in. Pixels per canvas point (256 for a zoom tile at 12800%) made a 1 pt
            // image that SwiftUI resolved at about the display scale (~2 px) before
            // magnifying it ~128×: sharp tiles showed as blurry as the paper.
            let imageScale = s > 0 ? shown.scale / s : shown.scale
            return ZStack(alignment: .topLeading) {
                Image(decorative: frame.background, scale: imageScale)
                    .pixelGrid(isOnPixelGrid(shown.scale))
                    .resizable()
                    .frame(width: backgroundSize.width * s, height: backgroundSize.height * s)
                ForEach(frame.tiles) { tile in
                    Image(decorative: tile.image, scale: imageScale)
                        .pixelGrid(isOnPixelGrid(shown.scale))
                        .resizable()
                        .frame(width: tile.rect.width * s, height: tile.rect.height * s)
                        .offset(x: tile.rect.minX * s, y: tile.rect.minY * s)
                }
            }
            .frame(width: shown.size.width * s, height: shown.size.height * s, alignment: .topLeading)
            .clipped()
            .offset(x: shown.origin.x * s, y: shown.origin.y * s)
            .frame(width: paperSize.width * s, height: paperSize.height * s, alignment: .topLeading)
        }

        var body: some View {
            let _ = TutorialDebug.trace("raster.frame.body", "strokes=\(strokes.count) imageReady=\(frames.frame != nil)")
            let _ = RenderDiagnostics.bodyEvaluated()
            let _ = registerLiveSubmitter()
            let _ = registerActivation()
            Group {
                if let frame = displayFrame, showsRegionFrame {
                    artwork(frame)
                } else if isRegion {
                    Color.clear
                } else {
                    Color.white
                }
            }
            .overlay(alignment: .topLeading) {
                // Over a raster shown as pixel squares (Pixels, or Auto once pixels show)
                // the antialiased vector tip reads as a soft blob ahead of the blocky
                // stroke; the raster's own pixels catch up on the next frame instead.
                if allowsInkTip, RenderStageSwitches.isOn(.inkTip), !isOnPixelGrid(key.scale),
                   let stroke = frames.tipStroke(for: activeStroke) {
                    // The overlay spans the paper (in layout points), also above a region.
                    InkTipOverlay(stroke: stroke, renderedPoints: frames.renderedPoints(of: stroke),
                                  raster: CGRect(origin: key.origin, size: key.size), rasterScale: key.scale,
                                  isRegion: isRegion, layoutScale: layoutScale)
                        .frame(width: paperSize.width * layoutScale, height: paperSize.height * layoutScale,
                               alignment: .topLeading)
                }
            }
            .task(id: Request(key: key, activeStrokeRevision: activeStrokeRevision, sessionID: selectionPreview?.sessionID, transform: hasSelectionTexture ? nil : selectionPreview?.transform,
                              viewport: selectionPreview == nil ? nil : selectionViewport)) { @MainActor in
                if hasSelectionTexture { return }
                frames.submit(document: document, selectedLayerID: selectedLayerID, selectionPreview: selectionPreview,
                              selectionViewport: selectionViewport, strokes: strokes, activeStroke: activeStroke,
                              activeStrokeRevision: activeStrokeRevision, key: key, activeStrokeID: activeStrokeID,
                              animatesClear: activeStroke == nil && key.documentRevision == clearDocumentRevision,
                              priority: rendersInBackground ? .utility : nil)
            }
            .task(id: Request(key: selectionViewport == nil ? key : sceneKey, activeStrokeRevision: 0,
                              sessionID: selectionSeed?.sessionID, transform: nil, viewport: selectionViewport)) {
                await frames.prepareSelection(selectionSeed, key: key, viewport: selectionViewport,
                                              onReady: onSelectionPrepared)
            }
            .onChange(of: holdsSelectionFrame) { _, holds in
                if !holds { frames.releaseHeldSelection() }
            }
            .onChange(of: selectionSeed == nil) { _, closed in
                if closed, !holdsSelectionFrame { frames.releaseHeldSelection() }
            }
            .onChange(of: showsSelection, initial: true) { _, shown in onSelectionShown(shown) }
            .onChange(of: selectionPreview?.transform) { old, new in
                if new == nil, let old {
                    finishedTransform = old
                }
            }
            .onChange(of: selectionPreview?.sessionID) { old, new in
                if new == nil, let old {
                    frames.holdPreparedSelection(sessionID: old, revision: key.documentRevision)
                }
            }
            .transaction { $0.animation = nil }
            .overlay {
                if let transition = frames.clearTransition {
                    artwork(transition.frame)
                        .compositingGroup()
                        .opacity(clearOpacity)
                        .allowsHitTesting(false)
                        .accessibilityHidden(true)
                }
            }
            .task(id: frames.clearTransition?.id) {
                guard let transition = frames.clearTransition else { return }
                clearOpacity = 1
                await Task.yield()
                guard !Task.isCancelled else { return }
                let duration = reduceMotion ? 0.15 : 0.3
                withAnimation(.easeInOut(duration: duration)) { clearOpacity = 0 }
                do { try await Task.sleep(for: .seconds(duration)) } catch { return }
                if frames.clearTransition?.id == transition.id { frames.clearTransition = nil }
            }
            .onChange(of: frames.preparedResult) { _, result in
                guard let result, result.key == key else { return }
                onFramePrepared(result.succeeded)
            }
            .onDisappear { frames.stop() }
        }

        /// Hand the touch handler a closure with this body's layout and document, so a
        /// live frame can be queued without waiting for the `.task(id:)` hop. Assigning a
        /// plain property during body publishes nothing and invalidates no view.
        /// Joins or leaves the group of rasters on screen; plain properties only, as above.
        private func registerActivation() {
            if let registered = frames.activation, registered !== activation {
                registered.unregister(frames)
            }
            frames.activation = activation
            activation?.register(frames)
        }

        private func registerLiveSubmitter() {
            // A raster that stops drawing the live stroke must stop taking direct submits.
            if let registered = frames.liveRegistration, registered !== liveSubmitter {
                registered.unregister(frames)
            }
            frames.liveRegistration = liveSubmitter
            guard let liveSubmitter else { return }
            guard selectionPreview == nil, !hasSelectionTexture else {
                liveSubmitter.unregister(frames)
                return
            }
            let frames = frames, document = document, selectedLayerID = selectedLayerID
            let strokes = strokes, key = key
            liveSubmitter.register(frames) { [weak liveSubmitter] stroke, revision, strokeID in
                frames.submit(document: document, selectedLayerID: selectedLayerID, selectionPreview: nil,
                              strokes: strokes, activeStroke: stroke, activeStrokeRevision: revision,
                              key: key, activeStrokeID: strokeID, gate: liveSubmitter)
            }
        }
    }
}

/// Live frames of every raster that draws the stroke (the paper and the zoom tiles it
/// crosses), rendered in lockstep and shown together.
///
/// Each raster has its own frame queue. Published as each finished, neighbouring tiles
/// showed different lengths of the stroke at once: it looked cut along the tile grid.
/// Like a compositor that activates a new tree only once every tile it needs is ready
/// (Chromium's pending → active tree), a round hands one sample to every raster that
/// does not show it yet and publishes their frames in the same main-actor turn once all
/// are rendered. The next round starts with the newest sample: the stroke advances at
/// the pace of the slowest tile, never torn. Document frames (the commit after lift,
/// Undo/Redo) are shown together by `FrameActivation`.
///
/// Direct submit: the touch handler starts a round in the same run-loop pass that applied
/// the sample. The `.task(id:)` submit of a live raster only offers its sample here.
@MainActor
final class LiveFrameSubmitter {
    fileprivate typealias Submit = (Stroke, UInt64, UInt64) -> Void

    private struct Member {
        weak var queue: CanvasFrameQueue?
        var submit: Submit
    }
    private struct QueueRef { weak var queue: CanvasFrameQueue? }
    private struct Sample {
        let stroke: Stroke
        let revision: UInt64
        let strokeID: UInt64
    }
    private struct Round {
        let number: UInt64
        let strokeID: UInt64
        let revision: UInt64
        var waiting: Set<ObjectIdentifier>
        let queues: [QueueRef]
    }
    /// The live frame a raster has on screen.
    private struct Shown {
        let strokeID: UInt64
        let revision: UInt64
        let queue: QueueRef
    }

    /// Rasters drawing the live stroke now, keyed by their frame queue. Each closure
    /// carries the layout and document of the raster's latest body evaluation.
    private var members: [ObjectIdentifier: Member] = [:]
    private var latest: Sample?
    private var round: Round?
    private var roundNumber: UInt64 = 0
    private var shown: [ObjectIdentifier: Shown] = [:]

    /// A raster that does not finish a round (a tile far slower than the rest, or a lost
    /// job) stops holding back the others; its frame shows when it catches up.
    private static let roundTimeout: Duration = .milliseconds(800)

    func submitLive(_ stroke: Stroke?, revision: UInt64, strokeID: UInt64) {
        guard RenderStageSwitches.isOn(.directSubmit), let stroke else { return }
        _ = offer(stroke, revision: revision, strokeID: strokeID)
    }

    /// Object erasing edits the document mid-stroke: a member's captured document would be
    /// stale, so each raster queues its own `.task(id:)` frame, ungated, as before.
    private static func bypasses(_ stroke: Stroke) -> Bool {
        stroke.style.instrument == .eraser && stroke.style.eraserMode == .objects
    }

    // MARK: Membership

    fileprivate func register(_ queue: CanvasFrameQueue, submit: @escaping Submit) {
        members[ObjectIdentifier(queue)] = Member(queue: queue, submit: submit)
    }

    /// Called during body evaluation: anything that publishes frames waits for the next turn.
    fileprivate func unregister(_ queue: CanvasFrameQueue) {
        let id = ObjectIdentifier(queue)
        guard members.removeValue(forKey: id) != nil else { return }
        if round?.waiting.remove(id) != nil { scheduleSettle() }
    }

    fileprivate func isMember(_ queue: CanvasFrameQueue) -> Bool {
        members[ObjectIdentifier(queue)] != nil
    }

    /// The queue stopped (its raster left the screen).
    fileprivate func forget(_ queue: CanvasFrameQueue) {
        let id = ObjectIdentifier(queue)
        members[id] = nil
        shown[id] = nil
        _ = round?.waiting.remove(id)
        scheduleSettle()
    }

    // MARK: Live rounds

    /// Records the newest sample and starts a round if none is running. False when the
    /// stroke is not gated: the caller queues its frame directly.
    fileprivate func offer(_ stroke: Stroke, revision: UInt64, strokeID: UInt64) -> Bool {
        if Self.bypasses(stroke) { return false }
        if let latest, latest.strokeID == strokeID, latest.revision >= revision {
            // Already known (the `.task(id:)` echo of a direct submit).
        } else {
            latest = Sample(stroke: stroke, revision: revision, strokeID: strokeID)
        }
        startRoundIfIdle()
        return true
    }

    private func startRoundIfIdle() {
        guard round == nil, let latest else { return }
        // Rasters that already show this sample (a tile that joined after the round that
        // rendered it is the one that does not) keep their frame.
        let due = members.filter { id, member in
            guard member.queue != nil else { return false }
            guard let current = shown[id] else { return true }
            return current.strokeID != latest.strokeID || current.revision != latest.revision
        }
        guard !due.isEmpty else { return }
        roundNumber &+= 1
        let number = roundNumber
        round = Round(number: number, strokeID: latest.strokeID, revision: latest.revision,
                      waiting: Set(due.keys), queues: due.values.map { QueueRef(queue: $0.queue) })
        for member in due.values { member.submit(latest.stroke, latest.revision, latest.strokeID) }
        Task { @MainActor [weak self] in
            try? await Task.sleep(for: Self.roundTimeout)
            guard let self, self.round?.number == number else { return }
            self.completeRound()
        }
    }

    /// A queue rendered its frame of a round and holds it. False when the round is over
    /// (timed out or superseded): the queue drops the frame.
    fileprivate func finished(_ queue: CanvasFrameQueue, strokeID: UInt64, revision: UInt64) -> Bool {
        let id = ObjectIdentifier(queue)
        guard var current = round, current.strokeID == strokeID, current.revision == revision,
              current.waiting.remove(id) != nil else { return false }
        round = current
        if current.waiting.isEmpty { completeRound() }
        return true
    }

    /// A queue replaced a round's job before rendering it (a commit after lift).
    fileprivate func abandoned(_ queue: CanvasFrameQueue, strokeID: UInt64, revision: UInt64) {
        guard let current = round, current.strokeID == strokeID, current.revision == revision,
              current.waiting.contains(ObjectIdentifier(queue)) else { return }
        _ = round?.waiting.remove(ObjectIdentifier(queue))
        // Inside the queue's own submit: settle in the next turn.
        scheduleSettle()
    }

    private func completeRound() {
        guard let current = round else { return }
        round = nil
        for ref in current.queues {
            guard let queue = ref.queue else { continue }
            let id = ObjectIdentifier(queue)
            // Timed out: still rendering, it shows its frame when a later round completes.
            if current.waiting.contains(id) { continue }
            if queue.releaseHeldLive() {
                shown[id] = Shown(strokeID: current.strokeID, revision: current.revision, queue: ref)
            }
        }
        startRoundIfIdle()
    }

    private func scheduleSettle() {
        Task { @MainActor [weak self] in
            guard let self else { return }
            if let round = self.round, round.waiting.isEmpty { self.completeRound() }
        }
    }
}

/// Document frames of the rasters on screen (the zoom tiles over the view and the paper
/// where it shows), activated together.
///
/// A document change (Undo/Redo, the commit after lift, any edit) reaches every raster in
/// the same body evaluation, but each renders it in its own queue: published as each
/// finished, the change appeared tile by tile across the grid. Like a compositor that
/// activates a new tree only once the tiles it needs are rasterized, each member holds
/// its first frame of a new document state until every member has settled on the newest
/// one (nothing queued or rendering, latest request at that revision), then all publish
/// in one main-actor turn. A member that is too slow stops holding back the rest after
/// `timeout`. Live stroke frames are coordinated by `LiveFrameSubmitter` instead.
@MainActor
final class FrameActivation {
    private struct Member { weak var queue: CanvasFrameQueue? }
    private var members: [ObjectIdentifier: Member] = [:]
    private var deadline: Task<Void, Never>?

    /// A frame of a new state shows at the latest this long after the first one is held.
    private static let timeout: Duration = .milliseconds(500)

    fileprivate func register(_ queue: CanvasFrameQueue) {
        members[ObjectIdentifier(queue)] = Member(queue: queue)
    }

    /// Called during body evaluation (the raster left the screen or the group): its held
    /// frame and the others' check wait for the next turn.
    fileprivate func unregister(_ queue: CanvasFrameQueue) {
        guard members.removeValue(forKey: ObjectIdentifier(queue)) != nil else { return }
        Task { @MainActor [weak self] in
            queue.releaseHeldDocument()
            self?.check()
        }
    }

    fileprivate func isMember(_ queue: CanvasFrameQueue) -> Bool {
        members[ObjectIdentifier(queue)] != nil
    }

    /// A member holds a frame of a new document state.
    fileprivate func held() {
        if deadline == nil {
            deadline = Task { @MainActor [weak self] in
                try? await Task.sleep(for: Self.timeout)
                guard let self, !Task.isCancelled else { return }
                self.deadline = nil
                self.releaseAll()
            }
        }
        check()
    }

    /// Releases the held frames once every member has settled on the newest state.
    fileprivate func check() {
        let queues = members.values.compactMap(\.queue)
        guard queues.contains(where: \.holdsDocumentFrame) else { return }
        // A member whose `.task(id:)` has not queued the new revision yet still requests
        // the old one: it is not settled, even with nothing queued.
        let target = queues.map(\.requestedDocumentRevision).max() ?? 0
        guard queues.allSatisfy({ $0.isSettled(at: target) }) else { return }
        releaseAll()
    }

    private func releaseAll() {
        deadline?.cancel()
        deadline = nil
        for queue in members.values.compactMap(\.queue) { queue.releaseHeldDocument() }
    }
}

/// Live ink tip: the samples the displayed bitmap does not include yet, drawn with the
/// brush's own vector geometry in the touch's SwiftUI update.
/// Only opaque vector brushes qualify: drawn over the bitmap they match it exactly,
/// while textured or translucent brushes would differ or double their coverage.
private struct InkTipOverlay: View {
    let stroke: Stroke
    let renderedPoints: Int
    /// Canvas points of the raster below and its pixels per point.
    let raster: CGRect
    let rasterScale: CGFloat
    let isRegion: Bool
    /// Layout points per canvas point (zoom tiles: screen points).
    var layoutScale: CGFloat = 1
    @Environment(\.displayScale) private var displayScale

    /// Largest side of the tip's Canvas in pixels.
    private static let maximumPixelSide: CGFloat = 2048

    static func supports(_ style: PencilStyle) -> Bool {
        switch style.instrument {
        case .monoline, .pen, .fountainPen, .reed:
            return style.color.w * style.effectiveOpacity >= 0.999
        default:
            return false
        }
    }

    /// The canvas view magnifies everything by the zoom (`scaleEffect`), and a Canvas
    /// rasterizes at its own layout size: spanning the paper at the display scale, the
    /// tip was magnified up to ~600× at the zoom limit and showed a soft edge. The Canvas
    /// now covers only the tail, at the resolution of the raster below it (screen
    /// resolution in zoom tiles), and is shrunk back so the zoom restores its size.
    var body: some View {
        if let path = tailPath(), let area = area(of: path) {
            let k = magnification(for: area)
            let ink = stroke.style.color
            let color = Color(.sRGB, red: Double(ink.x), green: Double(ink.y), blue: Double(ink.z), opacity: 1)
            Canvas { context, _ in
                context.scaleBy(x: k, y: k)
                context.translateBy(x: -area.minX, y: -area.minY)
                switch path {
                case let .fill(shape):
                    context.fill(shape, with: .color(color))
                case let .stroke(line, style):
                    context.stroke(line, with: .color(color), style: style)
                }
            }
            .frame(width: area.width * k, height: area.height * k)
            .scaleEffect(layoutScale / k, anchor: .topLeading)
            .offset(x: area.minX * layoutScale, y: area.minY * layoutScale)
            .allowsHitTesting(false)
            .accessibilityHidden(true)
        }
    }

    /// The tail's bounds within reach of the raster below. A tile's tip runs into the
    /// neighbouring tiles, which have not drawn the newest samples either (live frames of
    /// all tiles show together, see `LiveFrameSubmitter`): it is not limited to its own
    /// tile. Limited to one tile around, a tail longer than that (a slow round at high
    /// zoom) was cut along the tile grid. `maximumPixelSide` bounds its cost.
    private func area(of path: TailPath) -> CGRect? {
        let bounds: CGRect
        switch path {
        case let .fill(shape): bounds = shape.boundingRect
        case let .stroke(line, style):
            bounds = line.boundingRect.insetBy(dx: -style.lineWidth / 2, dy: -style.lineWidth / 2)
        }
        let reach = isRegion ? CGRect.infinite : raster
        // One pixel of margin keeps the antialiased edge inside the Canvas.
        let pad = 1 / max(1, rasterScale)
        let area = bounds.insetBy(dx: -pad, dy: -pad).intersection(reach)
        guard !area.isNull, area.width > 0, area.height > 0 else { return nil }
        return area
    }

    /// Canvas points per canvas point: the raster's resolution over the display's, never
    /// below the display's resolution unless that exceeds `maximumPixelSide`.
    private func magnification(for area: CGRect) -> CGFloat {
        let display = max(1, displayScale)
        let wanted = max(1, rasterScale / display)
        let side = max(1, max(area.width, area.height) * display)
        return min(wanted, max(0.25, Self.maximumPixelSide / side))
    }

    private enum TailPath {
        case fill(Path)
        case stroke(Path, StrokeStyle)
    }

    /// The same geometry `WatchStrokeDrawing` uses for these brushes, for the tail only.
    private func tailPath() -> TailPath? {
        let samples = stroke.points
        guard Self.supports(stroke.style), !samples.isEmpty else { return nil }
        // Overlap the last rendered sample so the tail joins the bitmap without a gap.
        let start = min(samples.count - 1, max(0, renderedPoints - 1))
        let points = samples[start...].map(\.position)
        guard points.count > 1 || renderedPoints == 0 else { return nil }
        let width = max(0.1, stroke.style.width)
        switch stroke.style.instrument {
        case .monoline:
            if points.count == 1 {
                let r = CGFloat(width) / 2, p = points[0]
                return .fill(Path(ellipseIn: CGRect(x: CGFloat(p.x) - r, y: CGFloat(p.y) - r,
                                                    width: r * 2, height: r * 2)))
            }
            var line = Path()
            line.addLines(points.map { Self.point($0) })
            return .stroke(line, StrokeStyle(lineWidth: CGFloat(width), lineCap: .round, lineJoin: .round))
        case .pen:
            // Speed-dependent radii are smoothed from the stroke's start: take them
            // from the whole stroke, then build discs only for the tail.
            let radii = Array(BrushGeometry.radii(for: stroke)[start...])
            return .fill(Path(BrushGeometry.roundPath(points: points, radii: radii)))
        case .fountainPen, .reed:
            // The nib is swept segment by segment, so the tail alone matches exactly.
            var tail = stroke
            tail.points = Array(samples[start...])
            return .fill(Self.shape(FountainPenGeometry.polygons(for: tail)))
        default:
            return nil
        }
    }

    private static func point(_ p: SIMD2<Float>) -> CGPoint { CGPoint(x: CGFloat(p.x), y: CGFloat(p.y)) }

    private static func shape(_ polygons: [[SIMD2<Float>]]) -> Path {
        var path = Path()
        for polygon in polygons {
            guard let first = polygon.first else { continue }
            path.move(to: point(first))
            for vertex in polygon.dropFirst() { path.addLine(to: point(vertex)) }
            path.closeSubpath()
        }
        return path
    }
}

/// Finish the in-flight frame, replacing only the pending request. Continuous
/// input therefore cannot starve publication by cancelling every render.
@MainActor
private final class CanvasFrameQueue: ObservableObject {
    struct ClearTransition {
        let id = UUID()
        let frame: WatchBitmapRenderer.ScreenFrame
    }
    @Published var clearTransition: ClearTransition?
    struct PreparedResult: Equatable {
        let key: WatchBitmapRenderer.CacheKey
        let succeeded: Bool
    }
    @Published private(set) var preparedResult: PreparedResult?
    @Published private(set) var frame: WatchBitmapRenderer.ScreenFrame?
    /// The key `frame` was rendered for.
    private(set) var frameKey: WatchBitmapRenderer.CacheKey?
    /// The lasso session `frame` previews (textures or a replay), nil for a document frame.
    private(set) var frameSessionID: UUID?
    @Published private(set) var preparedFrame: WatchBitmapRenderer.ScreenFrame?
    private let renderer = WatchArtworkRenderer()
    private var preparationID = UUID()

    func prepareSelection(_ seed: WatchSelectionPreview?, key: WatchBitmapRenderer.CacheKey,
                          viewport: WatchBitmapRenderer.SelectionViewport? = nil,
                          onReady: (UUID) -> Void = { _ in }) async {
        let token = UUID()
        preparationID = token
        // Keep the previous interactive texture until its committed frame arrives.
        // A new seed is published as soon as the finger is released, and clearing
        // here could discard that texture before the view has a chance to hold it.
        guard let seed else { return }
        // Textures of this session exist: a new view or zoom prepares them again only once
        // it settles (the textures shown meanwhile still fit, stretched or with the underlay).
        if preparedFrame?.selection?.sessionID == seed.sessionID {
            do { try await Task.sleep(for: .milliseconds(150)) } catch { return }
        }
        RenderDiagnostics.setSelectionPath("preparing")
        let next = await renderer.prepareSelectionFrame(seed, key: key, viewport: viewport)
        guard !Task.isCancelled, preparationID == token else { return }
        guard next?.selection != nil else {
            // No textures could be made: the drag replays the document instead.
            onReady(seed.sessionID)
            return
        }
        preparedFrame = next
        onReady(seed.sessionID)
        // Second stage, after the textures are on screen: the scene outside their area.
        guard let full = await renderer.prepareSelectionUnderlay(seed, key: key, viewport: viewport),
              !Task.isCancelled, preparationID == token, full.selection?.sessionID == seed.sessionID else { return }
        preparedFrame = full
        if frame?.selection?.sessionID == seed.sessionID { frame = full }
    }

    /// The last textures of a committed gesture and the document revision they show.
    private(set) var heldSelection: (frame: WatchBitmapRenderer.ScreenFrame, revision: UInt64)?

    func releaseHeldSelection() { heldSelection = nil }

    func holdPreparedSelection(sessionID: UUID, revision: UInt64) {
        // Invalidate outstanding preview jobs so they cannot overwrite the held
        // final transform while the committed document is being rendered.
        if latest?.selectionPreview?.sessionID == sessionID {
            latest = nil
            pending = nil
        }
        if let preparedFrame, preparedFrame.selection?.sessionID == sessionID {
            frame = preparedFrame
            frameSessionID = sessionID
            heldSelection = (preparedFrame, revision)
        }
    }

    private struct Job {
        let document: CanvasDocument?
        let selectedLayerID: UUID?
        let selectionPreview: WatchSelectionPreview?
        let selectionViewport: WatchBitmapRenderer.SelectionViewport?
        let strokes: [Stroke]
        let activeStroke: Stroke?
        let key: WatchBitmapRenderer.CacheKey
        let activeStrokeID: UInt64
        let animatesClear: Bool
        let activeStrokeRevision: UInt64
        /// Diagnostics clock at submission; 0 when render debugging is compiled out.
        let submittedAt: UInt64
        /// Touch event this live frame answers, for the end-to-end figure; 0 otherwise.
        let eventAt: UInt64
        /// A round of `LiveFrameSubmitter`: the frame is held until the round completes.
        let gated: Bool
    }
    /// The submitter whose rounds this queue renders; see `LiveFrameSubmitter`.
    private weak var gate: LiveFrameSubmitter?
    /// A rendered round frame, published when every raster of the round has one.
    private var heldLive: (frame: WatchBitmapRenderer.ScreenFrame?, job: Job)?
    /// A frame of a new document state, published with those of the other rasters on
    /// screen; see `FrameActivation`.
    private var heldDocument: (frame: WatchBitmapRenderer.ScreenFrame?, job: Job)?
    /// The group this raster's document frames activate with, nil when it is not on screen.
    var activation: FrameActivation?
    private var pending: Job?
    private var latest: Job?
    private var worker: Task<Void, Never>?
    /// The job the worker is rendering, and which worker that is.
    private var running: Job?
    private var workerID: UInt64 = 0
    private var generation: UInt64 = 0

    func submit(document: CanvasDocument?, selectedLayerID: UUID?, selectionPreview: WatchSelectionPreview?,
                selectionViewport: WatchBitmapRenderer.SelectionViewport? = nil, strokes: [Stroke], activeStroke: Stroke?,
                activeStrokeRevision: UInt64 = 0, key: WatchBitmapRenderer.CacheKey,
                activeStrokeID: UInt64, animatesClear: Bool = false, priority: TaskPriority? = nil,
                gate: LiveFrameSubmitter? = nil) {
        // A live raster renders the stroke in the submitter's rounds: offer the sample there.
        if gate == nil, let activeStroke, selectionPreview == nil, let registration = liveRegistration,
           registration.isMember(self),
           registration.offer(activeStroke, revision: activeStrokeRevision, strokeID: activeStrokeID) {
            return
        }
        // Direct submit already queued this live sample; drop the `.task(id:)` duplicate.
        if gate == nil, let activeStroke, selectionPreview == nil, let latest,
           latest.selectionPreview == nil, latest.key == key,
           latest.activeStrokeID == activeStrokeID, latest.activeStroke?.id == activeStroke.id,
           latest.activeStrokeRevision == activeStrokeRevision { return }
        if let gate { self.gate = gate }
        if !animatesClear, clearTransition != nil { clearTransition = nil }
        if let replaced = pending {
            RenderDiagnostics.frameCoalesced()
            // Never rendered: its round must not wait for it.
            if replaced.gated {
                self.gate?.abandoned(self, strokeID: replaced.activeStrokeID, revision: replaced.activeStrokeRevision)
            }
        }
        let job = Job(document: document, selectedLayerID: selectedLayerID, selectionPreview: selectionPreview,
                      selectionViewport: selectionViewport, strokes: strokes, activeStroke: activeStroke, key: key, activeStrokeID: activeStrokeID, animatesClear: animatesClear,
                      activeStrokeRevision: activeStrokeRevision,
                      submittedAt: RenderDiagnostics.begin(),
                      eventAt: RenderDiagnostics.frameSubmitted(live: activeStroke != nil),
                      gated: gate != nil && activeStroke != nil)
        pending = job
        latest = job
        // A committed frame of another state can no longer be published (see `publish`), so
        // finishing it only delays this one: Undo or Redo pressed again waited for every
        // intermediate layer replay. Cancel it; replays check cancellation per stroke. Live
        // frames are never cancelled here: a new stroke may build on the commit in flight.
        if let worker, let running, running.activeStroke == nil, running.selectionPreview == nil,
           job.activeStroke == nil, job.selectionPreview == nil, running.key != job.key {
            worker.cancel()
            self.worker = nil
            self.running = nil
        }
        guard worker == nil else { return }
        let token = generation
        workerID &+= 1
        let id = workerID
        worker = Task(priority: priority) { [weak self] in
            guard let self else { return }
            while let job = self.pending, !Task.isCancelled {
                self.pending = nil
                self.running = job
                let next = await self.render(job)
                if self.workerID == id { self.running = nil }
                guard !Task.isCancelled, self.generation == token else { return }
                self.finish(next, for: job)
            }
            // A worker cancelled for a newer one must not clear its successor.
            if self.generation == token, self.workerID == id { self.worker = nil }
        }
    }

    /// Render stage: lasso preview, layer compositor or the single-layer cache.
    private func render(_ job: Job) async -> WatchBitmapRenderer.ScreenFrame? {
        RenderDiagnostics.end(.queue, job.submittedAt)
        let started = RenderDiagnostics.begin()
        defer { RenderDiagnostics.end(.render, started) }
        let result: WatchBitmapRenderer.ScreenFrame?
        if let preview = job.selectionPreview {
            RenderDiagnostics.setPath("lasso")
            result = await renderer.selectionFrame(preview, key: job.key, viewport: job.selectionViewport)
        } else if let document = job.document {
            RenderDiagnostics.setPath("layers")
            result = await renderer.layeredFrame(document: document, activeStroke: job.activeStroke,
                selectedLayerID: job.selectedLayerID, key: job.key)
        } else {
            RenderDiagnostics.setPath("1-layer")
            result = await renderer.screenFrame(strokes: job.strokes, activeStroke: job.activeStroke,
                                                key: job.key, activeStrokeID: job.activeStrokeID)
        }
        // Renderer finished → this main-actor continuation runs: the wait for the main thread.
        RenderDiagnostics.resumedOnMain()
        return result
    }

    /// After render: a round frame waits for the other live rasters (`LiveFrameSubmitter`),
    /// a frame of a new document state for the other rasters on screen (`FrameActivation`);
    /// any other frame publishes now.
    private func finish(_ next: WatchBitmapRenderer.ScreenFrame?, for job: Job) {
        if job.gated {
            heldLive = (next, job)
            // May release this frame at once, with the rest of the round.
            if gate?.finished(self, strokeID: job.activeStrokeID, revision: job.activeStrokeRevision) != true {
                heldLive = nil
            }
            activation?.check()
            return
        }
        // A new document state over a frame on screen: another revision, or the live
        // stroke after lift (committed, or gone without a commit).
        if job.activeStroke == nil, job.selectionPreview == nil, let activation, activation.isMember(self),
           frame != nil, frameKey?.documentRevision != job.key.documentRevision || displayedStrokeID != nil {
            heldDocument = (next, job)
            activation.held()
            return
        }
        publish(next, for: job)
        activation?.check()
    }

    /// Something to release for `FrameActivation`.
    var holdsDocumentFrame: Bool { heldDocument != nil }

    /// The document revision this raster was last asked for.
    var requestedDocumentRevision: UInt64 {
        latest?.key.documentRevision ?? frameKey?.documentRevision ?? 0
    }

    /// Nothing queued or rendering, and the last request is at `target` or newer (or a
    /// live or lasso frame, coordinated elsewhere).
    func isSettled(at target: UInt64) -> Bool {
        guard pending == nil, running == nil else { return false }
        guard let latest else { return true }
        if latest.activeStroke != nil || latest.selectionPreview != nil { return true }
        return latest.key.documentRevision >= target
    }

    /// Publishes the held round frame; false when there was none (failed or dropped).
    fileprivate func releaseHeldLive() -> Bool {
        guard let held = heldLive else { return false }
        heldLive = nil
        // A newer live frame replaces a document frame still waiting.
        heldDocument = nil
        publish(held.frame, for: held.job)
        return true
    }

    fileprivate func releaseHeldDocument() {
        guard let held = heldDocument else { return }
        heldDocument = nil
        publish(held.frame, for: held.job)
    }

    /// Publish stage: hand a still-current frame to SwiftUI.
    private func publish(_ next: WatchBitmapRenderer.ScreenFrame?, for job: Job) {
        // An older prefix of this gesture is useful. An old document,
        // cancelled gesture or viewport must never replace the new one.
        if let latest = self.latest,
           ((latest.key == job.key && latest.selectionPreview?.sessionID == job.selectionPreview?.sessionID) || Self.sameSelectionDrag(latest, job)),
           latest.activeStrokeID == job.activeStrokeID,
           latest.activeStroke?.id == job.activeStroke?.id, let next {
            if job.animatesClear, self.preparedResult?.key.documentRevision != job.key.documentRevision, let previous = self.frame {
                self.clearTransition = ClearTransition(frame: previous)
            }
            // Ink tip bookkeeping: which samples the displayed bitmap already contains.
            displayedStrokeID = job.activeStroke?.id
            displayedPointCount = job.activeStroke?.points.count ?? 0
            if job.activeStroke == nil { heldTipStroke = nil }
            // Plain property, set before the published frame that re-evaluates the body.
            frameKey = job.key
            frameSessionID = job.selectionPreview?.sessionID
            self.frame = next
            // Assign only on change: every @Published write re-evaluates the raster body.
            let result = PreparedResult(key: job.key, succeeded: true)
            if self.preparedResult != result { self.preparedResult = result }
            RenderDiagnostics.framePublished(live: job.activeStroke != nil, submittedAt: job.submittedAt,
                                             eventAt: job.eventAt, tiles: next.tiles.count)
            if let texture = next.selection, let pending = self.pending,
               WatchBitmapRenderer.SelectionRenderCache.sameScene(pending.key, texture.key),
               pending.selectionPreview?.sessionID == texture.sessionID {
                self.pending = nil
            }
        } else if next == nil, self.latest?.key == job.key {
            self.preparedResult = PreparedResult(key: job.key, succeeded: false)
        }
    }

    // MARK: Live ink tip

    private var displayedStrokeID: UUID?
    private var displayedPointCount = 0
    /// The lifted stroke, kept until its committed frame is published so the tip
    /// does not vanish for the frame between lift and commit.
    private var heldTipStroke: Stroke?

    /// Called from body; writes only plain properties, never a published one.
    func tipStroke(for active: Stroke?) -> Stroke? {
        if let active {
            heldTipStroke = active
            return active
        }
        return heldTipStroke
    }

    func renderedPoints(of stroke: Stroke) -> Int {
        displayedStrokeID == stroke.id ? displayedPointCount : 0
    }

    private static func sameSelectionDrag(_ latest: Job, _ rendered: Job) -> Bool {
        // A slower frame from the current drag is still useful while the finger
        // moves. Never publish it after commit, cancellation, or another drag.
        latest.selectionPreview != nil && latest.selectionPreview?.sessionID == rendered.selectionPreview?.sessionID
            && latest.key.documentID == rendered.key.documentID
            && latest.key.size == rendered.key.size && latest.key.scale == rendered.key.scale
    }

    /// The submitter this queue takes direct live frames from; see `registerLiveSubmitter`.
    var liveRegistration: LiveFrameSubmitter?

    func stop() {
        liveRegistration?.unregister(self)
        liveRegistration = nil
        gate?.forget(self)
        activation?.unregister(self)
        activation = nil
        heldLive = nil
        heldDocument = nil
        generation &+= 1
        preparationID = UUID()
        preparedFrame = nil
        worker?.cancel()
        worker = nil
        running = nil
        pending = nil
        latest = nil
        heldTipStroke = nil
    }
}
