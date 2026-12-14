import SwiftUI

/// The saved-drawings thumbnail grid. Reports every tile's frame, including
/// offscreen zoom destinations, through `GalleryThumbnailFramesKey`.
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
    /// Not observed: bitmap reports must not invalidate the grid.
    let gridStorage: GalleryGridStorage
    let onTap: (CanvasExport) -> Void

    var body: some View {
        let _ = MenuGalleryTransitionDiagnostics.shared.count("grid")
        if let errorMessage {
            Text(errorMessage).foregroundStyle(.red).padding()
        } else if !isLoaded {
            // The list is still being read off the main thread.
            Color.clear
        } else if drawings.isEmpty {
            ContentUnavailableView(L10n.text("No drawings"), systemImage: "photo.on.rectangle")
        } else {
            GalleryThumbnailGrid(columns: columns, spacing: spacing, side: side, leading: leadingSlots) {
                ForEach(Array(drawings.enumerated()), id: \.element.id) { index, drawing in
                    // Only tiles near the viewport build a button and thumbnail; the rest
                    // are empty slots of the same size. Building all 90 took ~320 ms.
                    GalleryGridTile(drawing: drawing, side: side, thumbnailPixels: thumbnailPixels,
                                    displayScale: displayScale, loadsImages: loadsImages,
                                    isSelecting: isSelecting,
                                    isSelected: isSelecting && selectedURLs.contains(drawing.url),
                                    allowsOpening: allowsOpening,
                                    // Before the first frame report, assume the opening screens are visible.
                                    buildsBeforeMeasurement: index + leadingSlots < columns * 8,
                                    visibility: gridStorage.visibility(for: drawing.id),
                                    gridStorage: gridStorage, onTap: onTap)
                        .equatable()
                        .id(drawing.id)
                }
            }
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
}

/// One grid tile. The grid's body runs on most gallery updates (HUD `grid` ≈ `gal`), and
/// every built tile re-ran its own with it, because the tap and bitmap closures are new
/// each time: ~1300 tile bodies in one zoom (HUD `tile`), the 450 ms frames. Equal
/// without the closures, a tile now re-renders only when its own values change.
struct GalleryGridTile: View {
    let drawing: CanvasExport
    let side: CGFloat
    let thumbnailPixels: Int
    let displayScale: CGFloat
    let loadsImages: Bool
    let isSelecting: Bool
    let isSelected: Bool
    let allowsOpening: Bool
    let buildsBeforeMeasurement: Bool
    let visibility: GalleryThumbnailVisibility
    /// Not observed: bitmap reports must not invalidate the grid.
    let gridStorage: GalleryGridStorage
    let onTap: (CanvasExport) -> Void

    var body: some View {
        GalleryTileSlot(visibility: visibility, buildsBeforeMeasurement: buildsBeforeMeasurement) {
            // Not a Button: the grid is not hit-tested, `GalleryScroller` reports taps by
            // position (`tapGrid`), and a watch Button was the costliest part of building
            // the rows that enter the prefetch margin while the grid scrolls.
            GalleryThumbnailView(request: GalleryImageRequest(
                url: drawing.url, shortSidePixels: thumbnailPixels, displayScale: displayScale),
                side: side,
                loadsImage: loadsImages,
                visibility: visibility,
                isFavorite: drawing.isFavorite,
                showsPreviewBeforeMeasurement: buildsBeforeMeasurement,
                onDisplayedBitmap: { [gridStorage, id = drawing.id] bitmap in
                    gridStorage.bitmaps[id] = bitmap
                })
                .frame(width: side, height: side)
                .clipped()
                .overlay(alignment: .bottomTrailing) {
                    if isSelecting {
                        GallerySelectionMark(isSelected: isSelected, side: side)
                    }
                }
                .accessibilityElement(children: .ignore)
                .accessibilityLabel(L10n.text("Open drawing"))
                .accessibilityAddTraits(isSelected ? [.isButton, .isSelected] : .isButton)
                .accessibilityAction {
                    if allowsOpening { onTap(drawing) }
                }
        }
    }
}

/// `onTap` only reaches the gallery's state storage, so a stale copy behaves the same.
extension GalleryGridTile: Equatable {
    nonisolated static func == (lhs: Self, rhs: Self) -> Bool {
        MainActor.assumeIsolated {
            lhs.drawing == rhs.drawing
                && lhs.side == rhs.side
                && lhs.thumbnailPixels == rhs.thumbnailPixels
                && lhs.displayScale == rhs.displayScale
                && lhs.loadsImages == rhs.loadsImages
                && lhs.isSelecting == rhs.isSelecting
                && lhs.isSelected == rhs.isSelected
                && lhs.allowsOpening == rhs.allowsOpening
                && lhs.buildsBeforeMeasurement == rhs.buildsBeforeMeasurement
                && lhs.visibility === rhs.visibility
                && lhs.gridStorage === rhs.gridStorage
        }
    }
}

/// Observes one tile's proximity, so scrolling rebuilds only the tiles that cross the
/// prefetch margin, never the grid. Far slots stay laid out for scrolling and zoom.
struct GalleryTileSlot<Content: View>: View {
    let visibility: GalleryThumbnailVisibility
    let buildsBeforeMeasurement: Bool
    @ViewBuilder let content: () -> Content

    var body: some View {
        if !visibility.isHeld,
           visibility.isNearViewport || (!visibility.isMeasured && buildsBeforeMeasurement) {
            content()
        } else {
            Color.clear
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
