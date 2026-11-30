import Foundation
import Observation

/// What `VectorStrokeOverlay` draws above the zoom tiles besides the live stroke: lifted
/// strokes until every raster on screen shows the revision that commits them. The tiles
/// do not draw a stroke the overlay draws, so without the hold it vanished at the lift
/// and came back tile by tile as each tile rendered the commit.
@MainActor @Observable
final class VectorStrokeOverlayModel {
    enum Raster: Hashable {
        case paper
        case tile(RegionTile.ID)
    }

    struct Held {
        let strokeID: UUID
        let layerID: UUID
        /// The document revision that contains the stroke.
        let revision: UInt64
        /// Rasters on screen at the lift that have not shown `revision` yet.
        var waiting: Set<Raster>
    }

    /// The stroke being drawn and its layer, recorded when it starts.
    struct Drawing {
        let strokeID: UUID
        let layerID: UUID
    }

    private(set) var held: [Held] = []
    @ObservationIgnored var drawing: Drawing?
    /// Newest revision each raster has shown; read when a hold starts.
    @ObservationIgnored private var shown: [Raster: UInt64] = [:]

    /// Longest hold: a raster that never reports (removed, or its render dropped) must not
    /// keep the stroke over newer pixels.
    static let maximumHold: Duration = .seconds(2)

    func frameShown(_ raster: Raster, revision: UInt64) {
        shown[raster] = revision
        // Write `held` only when it changes: every write re-evaluates the overlay.
        guard held.contains(where: { revision >= $0.revision && $0.waiting.contains(raster) }) else { return }
        var next = held
        for index in next.indices where revision >= next[index].revision {
            next[index].waiting.remove(raster)
        }
        next.removeAll { $0.waiting.isEmpty }
        held = next
    }

    /// The stroke was committed at `revision`: keep drawing it above `rasters` (those on
    /// screen now) until each shows that revision.
    func hold(strokeID: UUID, layerID: UUID, revision: UInt64, over rasters: Set<Raster>) {
        shown = shown.filter { rasters.contains($0.key) }
        let waiting = rasters.filter { (shown[$0] ?? 0) < revision }
        guard !waiting.isEmpty else { return }
        held.append(Held(strokeID: strokeID, layerID: layerID, revision: revision, waiting: waiting))
        Task { [weak self] in
            try? await Task.sleep(for: Self.maximumHold)
            self?.release(strokeID)
        }
    }

    func release(_ strokeID: UUID) {
        guard held.contains(where: { $0.strokeID == strokeID }) else { return }
        held.removeAll { $0.strokeID == strokeID }
    }

    /// Held strokes of `layerID` still in the document, oldest first. Undo may remove one
    /// before its hold ends; the rasters never had it, so it simply stops being drawn.
    func heldStrokes(in document: CanvasDocument, layerID: UUID) -> [Stroke] {
        guard !held.isEmpty, let layer = document.layers.first(where: { $0.id == layerID }) else { return [] }
        return held.compactMap { hold in
            guard hold.layerID == layerID else { return nil }
            return layer.strokes.last { $0.id == hold.strokeID }
        }
    }
}
