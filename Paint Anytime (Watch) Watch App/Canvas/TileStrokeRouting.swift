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
/// and came back tile by tile.
@MainActor @Observable
final class TileStrokeRouting {
    enum Raster: Hashable {
        case paper
        case tile(RegionTile.ID)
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
    /// Newest revision each raster has shown; read when a hold starts.
    @ObservationIgnored private var shown: [Raster: UInt64] = [:]
    /// The viewport raster's identity (`WatchRasterArtwork.Region.identity`) and the
    /// revision of its newest frame.
    @ObservationIgnored private var viewportFrame: (identity: [CGFloat], revision: UInt64)?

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
        viewportFrame = (identity, revision)
    }

    /// Whether the viewport raster `identity` can take a stroke at `revision`: its newest
    /// frame shows that revision, or it is holding a lifted stroke (its frame shows that
    /// stroke, live or committed, and the next commit builds on it).
    func viewportRasterIsCurrent(_ identity: [CGFloat], revision: UInt64) -> Bool {
        guard let viewportFrame, viewportFrame.identity == identity else { return false }
        return viewportFrame.revision == revision || holdsViewportRaster
    }

    // MARK: Holds

    var holdsViewportRaster: Bool { held.contains { $0.route == .viewportRaster } }

    /// The stroke was committed at `revision`: keep it above `rasters` (those on screen
    /// now) until each shows that revision.
    func hold(strokeID: UUID, layerID: UUID, route: Route, revision: UInt64, over rasters: Set<Raster>) {
        guard route != .tiles else { return }
        shown = shown.filter { rasters.contains($0.key) }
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

    /// Another document state (Undo, Redo, the next commit): the viewport raster no longer
    /// holds older strokes. It shows the new state when it has rendered it, like the tiles;
    /// a newer commit holds it again. Vector holds stay: the overlay alone draws them.
    func documentChanged(to revision: UInt64) {
        guard held.contains(where: { $0.route == .viewportRaster && $0.revision < revision }) else { return }
        held.removeAll { $0.route == .viewportRaster && $0.revision < revision }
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
