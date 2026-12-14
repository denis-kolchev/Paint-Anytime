import SwiftUI

/// The 1:1 photo pager over the saved-drawings grid. The gallery owns the
/// selection; this view reports page changes, taps and page visibility.
struct GalleryFullscreenPager: View {
    let drawings: [CanvasExport]
    let selectedID: URL?
    let size: CGSize
    let canvasOriginX: CGFloat
    let canvasOriginY: CGFloat
    let displayScale: CGFloat
    /// Neighbor pages may load: no grid zoom, or one that ends in this pager.
    let loadsNearbyPages: Bool
    let isTransitioning: Bool
    let transitionBitmap: GalleryBitmap?
    /// The tutorial keeps the system safe areas.
    let respectsSafeArea: Bool
    /// Crown zoom applied to the selected page.
    let zoom: GalleryPhotoZoom
    let onSelect: (URL?) -> Void
    let onDisplayedBitmap: (CanvasExport, GalleryBitmap) -> Void
    /// The selected page's image was drawn into a frame (only while `isTransitioning`).
    let onDrawnBitmap: (CanvasExport, GalleryBitmap) -> Void
    let onTap: () -> Void
    /// Visibility in 0...1 for a page, or nil once the page disappears.
    let onVisibilityChange: (URL, Double?) -> Void

    var body: some View {
        let _ = MenuGalleryTransitionDiagnostics.shared.count("pager")
        let selectedIndex = drawings.firstIndex(where: { $0.id == selectedID }) ?? 0
        let _ = GalleryHandOffProbe.shared.pagerBody(selectedIndex: selectedIndex, pages: drawings.count)
        TabView(selection: Binding<URL?>(get: { selectedID }, set: onSelect)) {
            ForEach(Array(drawings.enumerated()), id: \.element.id) { index, drawing in
                GalleryFullscreenPage(url: drawing.url, size: size, canvasOriginY: canvasOriginY,
                                      displayScale: displayScale,
                                      isNearby: abs(index - selectedIndex) <= 1 && loadsNearbyPages,
                                      fallback: transitionBitmap?.url == drawing.url ? transitionBitmap : nil,
                                      respectsSafeArea: respectsSafeArea,
                                      fitsViewport: true,
                                      isSelected: drawing.id == selectedID,
                                      zoom: drawing.id == selectedID ? zoom : GalleryPhotoZoom(),
                                      onDisplayedBitmap: { bitmap in
                                          onDisplayedBitmap(drawing, bitmap)
                                      },
                                      reportsDraw: isTransitioning,
                                      onDrawnBitmap: { bitmap in
                                          onDrawnBitmap(drawing, bitmap)
                                      })
                    .contentShape(Rectangle())
                    .onTapGesture(perform: onTap)
                    .onGeometryChange(for: Double.self) { page in
                        let distance = abs(page.frame(in: .global).minX - canvasOriginX)
                        return max(0, 1 - Double(distance / max(size.width, 1)))
                    } action: { visibility in
                        // Read each native page directly; no preference propagation through TabView.
                        onVisibilityChange(drawing.id, visibility)
                    }
                    .onDisappear {
                        onVisibilityChange(drawing.id, nil)
                    }
                    .tag(Optional(drawing.id))
            }
        }
        .tabViewStyle(.page(indexDisplayMode: .never))
        .onAppear { GalleryHandOffProbe.shared.pager(appeared: true) }
        .onDisappear { GalleryHandOffProbe.shared.pager(appeared: false) }
        .ignoresSafeArea(.container, edges: respectsSafeArea ? [] : .all)
        .frame(width: size.width, height: size.height, alignment: .topLeading)
        .position(x: size.width / 2, y: size.height / 2)
        .task(id: isTransitioning ? nil : selectedID) {
            guard !isTransitioning else { return }
            // Warm the screen-sized neighbors even if TabView has not mounted those
            // pages yet, so a swipe finds them in the synchronous page cache.
            for index in [selectedIndex, selectedIndex - 1, selectedIndex + 1] {
                guard !Task.isCancelled else { return }
                guard drawings.indices.contains(index) else { continue }
                _ = await GalleryImageCache.shared.load(GalleryImageRequest.page(
                    url: drawings[index].url, viewport: size, displayScale: displayScale))
            }
        }
    }
}

/// Like the grid: the gallery's closures are new on every re-render, which re-ran the
/// TabView and its page list on each zoom step that touched the gallery's state.
extension GalleryFullscreenPager: Equatable {
    nonisolated static func == (lhs: Self, rhs: Self) -> Bool {
        MainActor.assumeIsolated {
            lhs.drawings == rhs.drawings
                && lhs.selectedID == rhs.selectedID
                && lhs.size == rhs.size
                && lhs.canvasOriginX == rhs.canvasOriginX
                && lhs.canvasOriginY == rhs.canvasOriginY
                && lhs.displayScale == rhs.displayScale
                && lhs.loadsNearbyPages == rhs.loadsNearbyPages
                && lhs.isTransitioning == rhs.isTransitioning
                && lhs.transitionBitmap === rhs.transitionBitmap
                && lhs.respectsSafeArea == rhs.respectsSafeArea
                && lhs.zoom == rhs.zoom
        }
    }
}
