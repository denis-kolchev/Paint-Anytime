import Foundation
import Observation

/// Who draws the live stroke while zoom tiles are on screen, and how long a lifted stroke
/// stays there. Tiles drawing it each in their own frame replayed it per tile and showed
/// it at their own pace, cut along the tile grid; making them wait for each other made
/// input lag. Instead one view draws it above them:
/// - `vectorOverlay`: opaque vector brushes, as geometry (`VectorStrokeOverlay`);
/// - `viewportRaster`: any other brush, by one region raster over the visible area
///   (`WatchCanvasView.liveRegion`), on the tiles' pixel grid and kept warm.
/// The tiles keep the committed document. After the lift the stroke is held there until
/// every raster on screen shows the revision that commits it; without the hold it vanished
/// and came back tile by tile. At rest the viewport raster stays shown over the view too,
/// so Undo, Redo and other edits change the whole view in one frame, not tile by tile.
@MainActor @Observable
final class TileStrokeRouting {
    enum Raster: Hashable {
        case paper
        case tile(RegionTile.ID)
        /// The viewport raster, whichever place it covers.
        case viewport
    }

    enum Route {
        /// Each raster the stroke crosses draws it (the previous behaviour).
        case tiles
        case vectorOverlay
        case viewportRaster
    }

    struct Held {
        let strokeID: UUID
        let layerID: UUID
        let route: Route
        /// The document revision that contains the stroke.
        let revision: UInt64
        /// Rasters on screen at the lift that have not shown `revision` yet.
        var waiting: Set<Raster>
    }

    /// The stroke being drawn, its layer and its route, chosen once per stroke: a route
    /// changing mid-stroke would hand the stroke to rasters that have not drawn it.
    struct Drawing {
        let strokeID: UUID
        let layerID: UUID
        let route: Route
    }

    private(set) var held: [Held] = []
    @ObservationIgnored private(set) var drawing: Drawing?
    /// Newest revision each raster has shown; read when a hold starts. One entry per tile
    /// ever created: small, and a fresh tile reports its first frame anyway.
    @ObservationIgnored private var shown: [Raster: UInt64] = [:]
    struct ViewportFrame: Equatable {
        /// `WatchRasterArtwork.Region.identity`.
        let identity: [CGFloat]
        let revision: UInt64
    }
    /// The viewport raster's newest frame. Observed: its first frame, or the frame that
    /// catches up with the document, may make it visible.
    private(set) var viewportFrame: ViewportFrame?
    /// The viewport raster on screen; see `viewportVisible`.
    @ObservationIgnored private var visibleViewport: [CGFloat]?
    /// Tiles showing a document state older than the last change that was not a stroke
    /// commit (Undo, Redo, a fill, a layer edit): hidden near the viewport raster so the
    /// paper, which recalls such states from its history frames, shows there instead.
    private(set) var staleTiles: Set<RegionTile.ID> = []
    @ObservationIgnored private var staleRevision: UInt64 = 0
    /// The revision of the last stroke commit; `documentChanged` tells commits from the rest.
    @ObservationIgnored private var commitRevision: UInt64?

    /// Longest hold: a raster that never reports (removed, or its render dropped) must not
    /// keep the stroke over newer pixels.
    static let maximumHold: Duration = .seconds(2)

    // MARK: Route

    /// The route of `stroke`, decided by `decide` the first time it is asked for. Called
    /// from the body; writes only unobserved state.
    func route(for stroke: Stroke, layerID: UUID, decide: () -> Route) -> Route {
        if let drawing, drawing.strokeID == stroke.id { return drawing.route }
        let route = decide()
        drawing = Drawing(strokeID: stroke.id, layerID: layerID, route: route)
        return route
    }

    /// The stroke lifted or was cancelled: the route it had, once.
    func takeDrawing() -> Drawing? {
        defer { drawing = nil }
        return drawing
    }

    /// The route of the stroke just lifted, until `takeDrawing`: between the lift and the
    /// hold that follows it in `onChange`, the stroke must stay where it was drawn.
    var liftedRoute: Route? { drawing?.route }

    // MARK: Frames

    func frameShown(_ raster: Raster, revision: UInt64) {
        shown[raster] = revision
        if case let .tile(id) = raster, revision >= staleRevision, staleTiles.contains(id) {
            staleTiles.remove(id)
        }
        // Write `held` only when it changes: every write re-evaluates the views above tiles.
        guard held.contains(where: { revision >= $0.revision && $0.waiting.contains(raster) }) else { return }
        var next = held
        for index in next.indices where revision >= next[index].revision {
            next[index].waiting.remove(raster)
        }
        next.removeAll { $0.waiting.isEmpty }
        held = next
    }

    func viewportFrameShown(_ identity: [CGFloat], revision: UInt64) {
        let frame = ViewportFrame(identity: identity, revision: revision)
        if viewportFrame != frame { viewportFrame = frame }
        frameShown(.viewport, revision: revision)
    }

    /// Whether the viewport raster `identity` may be on screen at `revision`. It appears only
    /// with a frame of the current revision: a new place's first frame, or after a lasso
    /// session, during which it rendered behind at background priority and may lag. Once on
    /// screen it stays through document changes, showing each in one frame; a stroke it
    /// takes builds on what the view already shows. Called from the body; writes only
    /// unobserved state.
    func viewportVisible(_ identity: [CGFloat]?, revision: UInt64, allowed: Bool) -> Bool {
        guard allowed, let identity, viewportFrame?.identity == identity else {
            visibleViewport = nil
            return false
        }
        if visibleViewport == identity { return true }
        guard viewportFrame?.revision == revision else { return false }
        visibleViewport = identity
        return true
    }

    // MARK: Holds

    var holdsViewportRaster: Bool { held.contains { $0.route == .viewportRaster } }

    /// The stroke was committed at `revision`: keep it above `rasters` (those on screen
    /// now) until each shows that revision.
    func hold(strokeID: UUID, layerID: UUID, route: Route, revision: UInt64, over rasters: Set<Raster>) {
        guard route != .tiles else { return }
        // `shown` keeps every raster: one already on a revision never reports it again, and
        // forgetting it made the next hold wait for it until `maximumHold`.
        let waiting = rasters.filter { (shown[$0] ?? 0) < revision }
        guard !waiting.isEmpty else { return }
        held.append(Held(strokeID: strokeID, layerID: layerID, route: route, revision: revision, waiting: waiting))
        Task { [weak self] in
            try? await Task.sleep(for: Self.maximumHold)
            self?.release(strokeID)
        }
    }

    func release(_ strokeID: UUID) {
        guard held.contains(where: { $0.strokeID == strokeID }) else { return }
        held.removeAll { $0.strokeID == strokeID }
    }

    /// A stroke was committed at `revision`; called at the lift, before or after
    /// `documentChanged` for that revision.
    func noteCommit(revision: UInt64) { commitRevision = revision }

    /// Another document state (Undo, Redo, the next commit): the viewport raster no longer
    /// holds older strokes. It shows the new state when it has rendered it, like the tiles;
    /// a newer commit holds it again. Vector holds stay: the overlay alone draws them.
    /// A change that is not a stroke commit marks the tiles behind it stale. A commit is
    /// told apart by the stroke still awaiting `takeDrawing` or by `noteCommit`, whichever
    /// `onChange` runs first; changes during a stroke (object erasing) mark nothing.
    func documentChanged(to revision: UInt64, isStroking: Bool) {
        if held.contains(where: { $0.route == .viewportRaster && $0.revision < revision }) {
            held.removeAll { $0.route == .viewportRaster && $0.revision < revision }
        }
        guard !isStroking, drawing == nil, commitRevision != revision else { return }
        staleRevision = revision
        var stale: Set<RegionTile.ID> = []
        for (raster, shownRevision) in shown {
            if case let .tile(id) = raster, shownRevision < revision { stale.insert(id) }
        }
        if stale != staleTiles { staleTiles = stale }
    }

    /// Held vector strokes of `layerID` still in the document, oldest first. Undo may
    /// remove one before its hold ends; the rasters never had it, so it stops being drawn.
    func heldVectorStrokes(in document: CanvasDocument, layerID: UUID) -> [Stroke] {
        guard held.contains(where: { $0.route == .vectorOverlay }),
              let layer = document.layers.first(where: { $0.id == layerID }) else { return [] }
        return held.compactMap { hold in
            guard hold.route == .vectorOverlay, hold.layerID == layerID else { return nil }
            return layer.strokes.last { $0.id == hold.strokeID }
        }
    }
}
