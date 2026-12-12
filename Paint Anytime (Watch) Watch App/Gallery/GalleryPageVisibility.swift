import SwiftUI
import Observation

/// How much of each 1:1 page is on screen, written on every frame of a swipe.
/// Only the favorite morph reads it: kept in gallery `@State`, every swipe
/// frame rebuilt the whole gallery, including the hidden grid and all pages.
@MainActor
@Observable
final class GalleryPageVisibility {
    var values: [URL: Double] = [:]

    /// The favorite share of the visible pages, weighted by visibility.
    func favoriteProgress(drawings: [CanvasExport], selectedID: URL?) -> Double {
        var total = 0.0
        var favorite = 0.0
        for drawing in drawings {
            guard let visibility = values[drawing.id] else { continue }
            total += visibility
            if drawing.isFavorite { favorite += visibility }
        }
        guard total > 0 else {
            return drawings.first(where: { $0.id == selectedID })?.isFavorite == true ? 1 : 0
        }
        return favorite / total
    }
}

/// Reads page visibility in its own body, so only `content` follows the swipe.
struct GalleryFavoriteProgressReader<Content: View>: View {
    let visibility: GalleryPageVisibility
    let drawings: [CanvasExport]
    let selectedID: URL?
    @ViewBuilder let content: (Double) -> Content

    var body: some View {
        content(visibility.favoriteProgress(drawings: drawings, selectedID: selectedID))
    }
}
