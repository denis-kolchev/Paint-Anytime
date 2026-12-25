import SwiftUI

/// The saved-drawings grid's layout: its height for the scroller, every tile's frame
/// through `GalleryThumbnailFramesKey` (zoom destinations included), and one
/// accessibility element per drawing while VoiceOver runs. It builds no tile views:
/// `GalleryGridCanvas` draws the tiles, `GalleryGridStorage` loads their images.
struct SavedDrawingsGrid: View {
    let drawings: [CanvasExport]
    var isLoaded = true
    let errorMessage: String?
    let columns: Int
    let spacing: CGFloat
    let side: CGFloat
    let leadingSlots: Int
    let thumbnailPixels: Int
    let displayScale: CGFloat
    let loadsImages: Bool
    let isSelecting: Bool
    let selectedURLs: Set<URL>
    /// The tutorial allows opening and zooming tiles.
    let allowsOpening: Bool
    /// Not observed: image arrivals must not invalidate the grid.
    let gridStorage: GalleryGridStorage
    let onTap: (CanvasExport) -> Void
    @Environment(\.accessibilityVoiceOverEnabled) private var voiceOverEnabled

    var body: some View {
        let _ = MenuGalleryTransitionDiagnostics.shared.count("grid")
        Group {
            if let errorMessage {
                Text(errorMessage).foregroundStyle(.red).padding()
            } else if !isLoaded {
                // The list is still being read off the main thread.
                Color.clear
            } else if drawings.isEmpty {
                ContentUnavailableView(L10n.text("No drawings"), systemImage: "photo.on.rectangle")
            } else {
                let rows = (drawings.count + leadingSlots + columns - 1) / columns
                let height = CGFloat(rows) * side + CGFloat(max(0, rows - 1)) * spacing
                ZStack(alignment: .topLeading) {
                    Color.clear
                    if voiceOverEnabled {
                        accessibilityTiles
                    }
                }
                .frame(height: height)
                .background {
                    GeometryReader { gridGeometry in
                        // The layout is regular: one measured origin is enough for
                        // every tile, including offscreen zoom destinations.
                        let origin = gridGeometry.frame(in: .named("drawingGallery")).origin
                        Color.clear.preference(key: GalleryThumbnailFramesKey.self,
                            value: Dictionary(uniqueKeysWithValues: drawings.enumerated().map { index, drawing in
                                let slot = index + leadingSlots
                                return (drawing.id, CGRect(
                                    x: origin.x + CGFloat(slot % columns) * (side + spacing),
                                    y: origin.y + CGFloat(slot / columns) * (side + spacing),
                                    width: side, height: side))
                            }))
                    }
                }
                .padding(.bottom, 12)
            }
        }
        .onChange(of: imageConfig, initial: true) { _, config in
            gridStorage.configure(config)
        }
    }

    private var imageConfig: GalleryGridImageConfig {
        GalleryGridImageConfig(pixels: thumbnailPixels, displayScale: displayScale, loadsImages: loadsImages,
                               favorites: Set(drawings.lazy.filter(\.isFavorite).map(\.url)))
    }

    /// What the tile buttons were to VoiceOver; the Canvas itself is hidden from it.
    private var accessibilityTiles: some View {
        GalleryThumbnailGrid(columns: columns, spacing: spacing, side: side, leading: leadingSlots) {
            ForEach(drawings) { drawing in
                let isSelected = isSelecting && selectedURLs.contains(drawing.url)
                Color.clear
                    .accessibilityElement()
                    .accessibilityLabel(L10n.text("Open drawing"))
                    .accessibilityAddTraits(isSelected ? [.isButton, .isSelected] : .isButton)
                    .accessibilityAction {
                        if allowsOpening { onTap(drawing) }
                    }
            }
        }
    }
}

/// The gallery re-renders on every zoom, page and selection change. `onTap` is a new
/// closure each time, so without this the whole grid (every slot, every built tile)
/// re-ran its body on each of them, including the frames that start and end a zoom.
/// The closure only reaches the gallery's state storage, so a stale copy behaves the same.
extension SavedDrawingsGrid: Equatable {
    nonisolated static func == (lhs: Self, rhs: Self) -> Bool {
        MainActor.assumeIsolated {
            // Debug HUD: `grid==` counts comparisons, `grid≠…` the first input that differed.
            // A `grid` count without `grid==` means SwiftUI did not compare at all.
            let diagnostics = MenuGalleryTransitionDiagnostics.shared
            diagnostics.count("grid==")
            let difference: String? =
                lhs.drawings != rhs.drawings ? "drawings"
                : lhs.isLoaded != rhs.isLoaded ? "loaded"
                : lhs.errorMessage != rhs.errorMessage ? "error"
                : lhs.columns != rhs.columns ? "columns"
                : lhs.spacing != rhs.spacing ? "spacing"
                : lhs.side != rhs.side ? "side"
                : lhs.leadingSlots != rhs.leadingSlots ? "leading"
                : lhs.thumbnailPixels != rhs.thumbnailPixels ? "pixels"
                : lhs.displayScale != rhs.displayScale ? "scale"
                : lhs.loadsImages != rhs.loadsImages ? "loads"
                : lhs.isSelecting != rhs.isSelecting ? "selecting"
                : lhs.selectedURLs != rhs.selectedURLs ? "selected"
                : lhs.allowsOpening != rhs.allowsOpening ? "opening"
                : lhs.gridStorage !== rhs.gridStorage ? "storage"
                : nil
            if let difference { diagnostics.count("grid≠" + difference) }
            return difference == nil
        }
    }
}
