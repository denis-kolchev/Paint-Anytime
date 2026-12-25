import Foundation

/// Built off the main thread when the gallery lists its folder in the background.
nonisolated struct CanvasExport: Identifiable, Equatable {
    var id: URL { url }
    let url: URL
    var isFavorite: Bool = false
    /// The user's name for the drawing; the filename stays its identity.
    var title: String? = nil
}
