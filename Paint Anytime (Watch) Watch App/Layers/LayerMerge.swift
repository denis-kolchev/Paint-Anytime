import Foundation

/// Merges layers the way moving strokes between layers does: the merged layer holds the
/// strokes of the merged layers, bottom to top, and every stroke stays editable.
///
/// The look may change on purpose: layer opacity and clipping masks are not carried over,
/// and blends, erasers and alpha lock in upper layers now act on the strokes below them too.
/// Hidden layers are dropped, as in other editors; Undo restores them.
nonisolated enum LayerMerge {
    /// The merged layer replacing `ids` (`CanvasController.mergeLayers`); nil for fewer
    /// than two layers.
    static func merge(_ ids: Set<UUID>, in document: CanvasDocument) -> (ids: Set<UUID>, layer: CanvasLayer)? {
        let indices = document.layers.indices.filter { ids.contains(document.layers[$0].id) }
        let layers = indices.map { document.layers[$0] }
        guard layers.count >= 2, let bottom = layers.first, let top = layers.last else { return nil }
        // Keeping the lowest layer's ID lets the canvas reuse its cached ink.
        // The result takes the lowest layer's place in a clipping group.
        let merged = CanvasLayer(id: bottom.id, name: top.name,
                                 strokes: layers.filter(\.isVisible).flatMap(\.strokes),
                                 clipsToLayerBelow: indices.first.map { document.isClipped(at: $0) } ?? false)
        return (Set(layers.map(\.id)), merged)
    }
}
