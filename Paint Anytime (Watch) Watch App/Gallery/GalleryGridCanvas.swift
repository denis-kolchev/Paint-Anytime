import SwiftUI

/// The saved-drawings grid as one Canvas the size of the screen, drawn at the scroller's
/// offset (`GalleryScroller`'s pinned layer).
///
/// One view per tile cost 6–12 ms of main thread per tile on the watch: each new row
/// while scrolling was a dropped frame, and the main thread stayed busy for 50–70 % of a
/// long scroll even with every image cached. The zoom overlay already drew the same tiles
/// in one Canvas at 1–3 ms a frame. Here a frame draws only the rows on screen.
///
/// Images come from `GalleryGridStorage` (current size, else an older one, else the
/// 32 px preview). The Canvas redraws on scroll frames and on each arrival
/// (`GalleryGridCanvasState`); it animates only while an image fades in.
struct GalleryGridCanvas: View {
    /// The scroller's offset on screen this frame.
    let offset: CGFloat
    /// Where the first row starts when the offset is 0.
    let topInset: CGFloat
    let drawings: [CanvasExport]
    let columns: Int
    let side: CGFloat
    let spacing: CGFloat
    let leading: Int
    let isSelecting: Bool
    let selectedURLs: Set<URL>
    let storage: GalleryGridStorage
    /// The latest arrival whose fade has finished; the timeline then pauses.
    @State private var settledArrival: Date?

    nonisolated private enum Symbol: Hashable { case favorite, selected, unselected }
    /// What a tile showed, for the black-flash probe.
    nonisolated private enum TileKind: Hashable { case sharp, preview, gray }

    var body: some View {
        let _ = MenuGalleryTransitionDiagnostics.shared.count("canvas")
        let state = storage.canvas
        // Read so each arrived image redraws the grid.
        let _ = state.revision
        let latestArrival = state.latestArrival
        let fading = latestArrival != nil && latestArrival != settledArrival
        TimelineView(.animation(paused: !fading)) { timeline in
            let now = timeline.date
            let bitmaps = storage.bitmaps
            let fallbacks = storage.fallbacks
            let arrivals = storage.arrivals
            Canvas { context, size in
                // Black-flash probe: tiles drawn in the frames after a zoom hands back to the
                // grid. Read at draw time: the probe is not observed, so the body may not rerun.
                var drawn = [TileKind: Int]()
                defer {
                    if GalleryHandOffProbe.shared.watchesAfterHandOff {
                        GalleryHandOffProbe.shared.gridDrawn(offset: Double(offset),
                            tiles: drawn.values.reduce(0, +), sharp: drawn[.sharp] ?? 0,
                            preview: drawn[.preview] ?? 0, gray: drawn[.gray] ?? 0)
                    }
                }
                let stride = side + spacing
                guard columns > 0, stride > 0, !drawings.isEmpty else { return }
                let gridTop = topInset - offset
                let firstRow = max(0, Int(((0 - gridTop) / stride).rounded(.down)))
                let lastRow = Int(((size.height - gridTop) / stride).rounded(.down))
                guard lastRow >= firstRow else { return }
                for row in firstRow...lastRow {
                    for column in 0..<columns {
                        let index = row * columns + column - leading
                        guard index >= 0 else { continue }
                        guard index < drawings.count else { return }
                        let drawing = drawings[index]
                        let rect = CGRect(x: CGFloat(column) * stride, y: gridTop + CGFloat(row) * stride,
                                          width: side, height: side)
                        let kind = drawTile(drawing, in: rect, sharp: bitmaps[drawing.url] ?? fallbacks[drawing.url],
                                            arrived: arrivals[drawing.url], now: now, context: context)
                        drawn[kind, default: 0] += 1
                    }
                }
            } symbols: {
                GalleryFavoriteBadge(side: side).tag(Symbol.favorite)
                GallerySelectionMark(isSelected: true, side: side)
                    .frame(width: side, height: side).tag(Symbol.selected)
                GallerySelectionMark(isSelected: false, side: side)
                    .frame(width: side, height: side).tag(Symbol.unselected)
            }
        }
        .task(id: latestArrival) {
            guard let latestArrival else { return }
            try? await Task.sleep(for: .seconds(GalleryLowResFade.duration))
            guard !Task.isCancelled else { return }
            settledArrival = latestArrival
        }
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }

    /// The sharp image over its preview while it fades in; the preview with its heart
    /// until then; a gray cell without either.
    @discardableResult
    private func drawTile(_ drawing: CanvasExport, in rect: CGRect, sharp: GalleryBitmap?, arrived: Date?,
                          now: Date, context: GraphicsContext) -> TileKind {
        var kind = TileKind.sharp
        let opacity = sharp == nil ? 0
            : arrived.map { GalleryLowResFade.opacity(elapsed: now.timeIntervalSince($0)) } ?? 1
        if opacity < 1 {
            if let preview = GalleryPreviewStore.shared.slot(for: drawing.url).preview?.image {
                draw(preview, in: rect, context: context)
                if sharp == nil { kind = .preview }
                // A decorated favorite tile has its heart baked in; the preview does not.
                if drawing.isFavorite, let badge = context.resolveSymbol(id: Symbol.favorite) {
                    context.draw(badge, in: rect)
                }
            } else {
                context.fill(Path(rect), with: .color(.white.opacity(0.12)))
                if sharp == nil { kind = .gray }
            }
        }
        if let sharp, opacity > 0 {
            var faded = context
            faded.opacity = opacity
            draw(sharp.image, in: rect, context: faded)
        }
        if isSelecting, let mark = context.resolveSymbol(
            id: selectedURLs.contains(drawing.url) ? Symbol.selected : Symbol.unselected) {
            context.draw(mark, in: rect)
        }
        return kind
    }

    /// Aspect-fill, cropped to the tile, as the tile views' `scaledToFill().clipped()`.
    private func draw(_ image: CGImage, in rect: CGRect, context: GraphicsContext) {
        guard image.width > 0, image.height > 0 else { return }
        let scale = max(rect.width / CGFloat(image.width), rect.height / CGFloat(image.height))
        var clipped = context
        clipped.clip(to: Path(rect))
        clipped.draw(Image(decorative: image, scale: 1), in: CGRect(
            x: rect.midX - CGFloat(image.width) * scale / 2,
            y: rect.midY - CGFloat(image.height) * scale / 2,
            width: CGFloat(image.width) * scale, height: CGFloat(image.height) * scale))
    }
}
