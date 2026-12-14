import os
import SwiftUI
import WatchKit

/// The click of a zoom started by a tap or Back, played once the zoom overlay has drawn a
/// frame. Played right after the zoom began, the synchronous haptic call sat in that update,
/// and the tap zoom's first frame came 160–230 ms late (device log 2026-12-14; a Crown zoom,
/// which has no click, drew after 33–48 ms).
@MainActor
final class GalleryZoomClick {
    static let shared = GalleryZoomClick()
    /// If no overlay frame is drawn by then (the zoom ended at once), click anyway. Longer
    /// than the late first frames seen, so the fallback does not race the frame it waits for.
    private static let fallback = 0.4
    private var requestedAt: Double?

    func request() {
        let time = ProcessInfo.processInfo.systemUptime
        requestedAt = time
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.fallback) { [weak self] in
            guard let self, self.requestedAt == time else { return }
            self.play(after: "no frame")
        }
    }

    /// The overlay drew a frame: the click follows on the next main-queue turn, after it.
    func frameDrawn() {
        guard requestedAt != nil else { return }
        DispatchQueue.main.async { [weak self] in self?.play(after: "first frame") }
    }

    private func play(after reason: String) {
        guard let requestedAt else { return }
        self.requestedAt = nil
        let started = ProcessInfo.processInfo.systemUptime
        WKInterfaceDevice.current().play(.click)
        let now = ProcessInfo.processInfo.systemUptime
        GalleryTapProbe.shared.click(after: reason, waitMS: (started - requestedAt) * 1000,
                                     tookMS: (now - started) * 1000)
        GalleryHandOffProbe.shared.note("haptic click after \(reason) +\(Int(((started - requestedAt) * 1000).rounded()))ms"
            + ", took \(Int(((now - started) * 1000).rounded()))ms")
    }
}

/// The phone's slot compositor, using CGImage on watch instead of UIKit images.
struct GalleryGridZoomOverlay: View {
    let zoom: GalleryGridZoom
    /// Taps during settlement or restore; the native grid ignores input meanwhile.
    var onTap: (CGPoint) -> Void = { _ in }
    @GestureState private var dragging = false
    /// The latest arrival whose fade has finished; the timeline then pauses.
    @State private var settledArrival: Date?

    var body: some View {
        let _ = MenuGalleryTransitionDiagnostics.shared.count("ovl")
        // Ticks while the zoom settles (the position is sampled per display frame) and
        // while a sharp image is fading in over its low-res preview.
        let latestArrival = zoom.imageArrivals.values.max()
        let fading = latestArrival != nil && latestArrival != settledArrival
        // Read here so Crown steps, a new settlement and pans redraw while the timeline
        // is paused; during a settlement these change only at its start and end.
        let _ = (zoom.position, zoom.offsetY)
        // Black-flash probe: what this frame drew for the zoom's photo.
        let probeTarget = GalleryHandOffProbe.shared.isRecording ? zoom.target : nil
        TimelineView(.animation(paused: !zoom.isSettling && !fading)) { timeline in
            let now = timeline.date
            let position = zoom.position(at: now)
            let bounded = min(2, max(0, position))
            let scale = 1 + position - bounded
            let from = bounded <= 1 ? 5 : 3
            let to = bounded <= 1 ? 3 : 1
            let progress = bounded <= 1 ? bounded : bounded - 1
            let blend = Double(progress * progress * (3 - 2 * progress))
            let offsetY = zoom.presentationOffsetY(position: position)
            Canvas { context, size in
                let drawStarted = MenuGalleryTransitionDiagnostics.shared.clock()
                defer { MenuGalleryTransitionDiagnostics.shared.measure("draw", since: drawStarted) }
                // One interval per drawn frame: gaps between them in Instruments are dropped frames.
                let frameSignpost = GallerySignposts.signposter.beginInterval("Zoom draw", id: .exclusive,
                    "pos \(Double(position), format: .fixed(precision: 3))")
                let frameBegan = ProcessInfo.processInfo.systemUptime
                defer {
                    GallerySignposts.signposter.endInterval("Zoom draw", frameSignpost)
                    GallerySignpostTracker.shared.zoomFrame(began: frameBegan,
                        ended: ProcessInfo.processInfo.systemUptime)
                    GalleryZoomClick.shared.frameDrawn()
                }
                context.fill(Path(CGRect(origin: .zero, size: size)), with: .color(.black))
                var targetDrawn: String?
                defer {
                    if probeTarget != nil {
                        GalleryHandOffProbe.shared.overlayFrame(position: Double(position),
                                                                target: targetDrawn ?? "offscreen")
                    }
                }
                let anchor = zoom.elasticAnchor
                let visible = CGRect(x: anchor.x - anchor.x / scale,
                    y: anchor.y - (anchor.y + offsetY + zoom.topInset) / scale,
                    width: size.width / scale, height: size.height / scale)
                context.translateBy(x: 0, y: zoom.topInset)
                context.translateBy(x: anchor.x, y: anchor.y + offsetY)
                context.scaleBy(x: scale, y: scale)
                context.translateBy(x: -anchor.x, y: -anchor.y)
                if position < 0 {
                    let stride = GalleryZoomRules.side(5, width: zoom.viewport.width) + GalleryZoomRules.spacing
                    let leading = zoom.leading[5] ?? 0
                    let anchorRow = (zoom.index + leading) / 5
                    for slot in zoom.slots {
                        guard let column = slot.columns[5], (0..<5).contains(column),
                              let rect = slot.frames[5] else { continue }
                        let row = anchorRow + Int(((rect.minY - (zoom.tops[5] ?? 0)) / stride).rounded())
                        for direction in [-1, 1] {
                            guard let url = GalleryZoomRules.backdropURL(images: zoom.snapshot,
                                leading: leading, row: row, column: column, direction: direction),
                                  hasImage(url) else { continue }
                            let copy = rect.offsetBy(dx: CGFloat(direction) * (zoom.viewport.width + GalleryZoomRules.spacing), dy: 0)
                            if copy.intersects(visible) { drawArtwork(url, in: copy, now: now, context: context) }
                        }
                    }
                }
                for slot in zoom.slots {
                    if position < 0, !(0..<5).contains(slot.columns[5] ?? -1) { continue }
                    guard let start = slot.frames[from], let end = slot.frames[to] else { continue }
                    let rect = CGRect(x: start.minX + (end.minX - start.minX) * progress,
                                      y: start.minY + (end.minY - start.minY) * progress,
                                      width: start.width + (end.width - start.width) * progress,
                                      height: start.height + (end.height - start.height) * progress)
                    guard rect.intersects(visible) else { continue }
                    // Neighbors fade out toward 1:1, where the pager shows the photo alone.
                    let opacity = zoom.slotOpacity(slot, position: position)
                    guard opacity > 0 else { continue }
                    var slotContext = context
                    slotContext.opacity = opacity
                    slotContext.fill(Path(rect), with: .color(.black))
                    if let url = slot.images[from] {
                        let drawn = drawArtwork(url, in: rect, now: now, context: slotContext)
                        if url == probeTarget { targetDrawn = drawn }
                    }
                    if !slot.preservesSource(from: from, to: to), slot.images[to] != slot.images[from] {
                        var destination = slotContext
                        destination.opacity *= blend
                        destination.drawLayer { layer in
                            layer.fill(Path(rect), with: .color(.black))
                            if let url = slot.images[to] {
                                let drawn = drawArtwork(url, in: rect, now: now, context: layer)
                                if url == probeTarget { targetDrawn = "\(drawn) (blended in)" }
                            }
                        }
                    }
                }
            }
        }
        .task(id: latestArrival) {
            guard let latestArrival else { return }
            try? await Task.sleep(for: .seconds(GalleryLowResFade.duration))
            guard !Task.isCancelled else { return }
            settledArrival = latestArrival
        }
        .contentShape(Rectangle())
        // This recognizer exists only while the compositor owns scrolling.
        // A recognizer on the permanent ancestor competes with watchOS ScrollView.
        .gesture(DragGesture(minimumDistance: 1)
            .updating($dragging) { _, active, _ in active = true }
            .onChanged { zoom.pan(to: $0.translation.height) }
            .onEnded { if zoom.isPanning { zoom.endPan(velocity: $0.velocity.height) } })
        .simultaneousGesture(SpatialTapGesture().onEnded { onTap($0.location) })
        .onChange(of: dragging) { _, active in
            if !active, zoom.isPanning { zoom.endPan() }
        }
        .accessibilityHidden(true)
    }

    private func hasImage(_ url: URL) -> Bool {
        zoom.images[url] != nil || GalleryPreviewStore.shared.slot(for: url).preview != nil
    }

    /// Tiles still decoding draw their low-resolution preview instead of a black
    /// cell; a sharp image that arrives later fades in over it. Returns what it drew,
    /// for the black-flash probe: sharp, fading, lowres, none, "fade/no lowres".
    @discardableResult
    private func drawArtwork(_ url: URL, in rect: CGRect, now: Date, context: GraphicsContext) -> String {
        let sharp = zoom.images[url]
        let opacity = sharp == nil ? 0
            : zoom.imageArrivals[url].map { GalleryLowResFade.opacity(elapsed: now.timeIntervalSince($0)) } ?? 1
        var drewLowRes = false
        if opacity < 1, let lowRes = GalleryPreviewStore.shared.slot(for: url).preview?.image {
            draw(lowRes, in: rect, context: context)
            drewLowRes = true
        }
        if let sharp, opacity > 0 {
            var faded = context
            faded.opacity *= opacity
            draw(sharp, in: rect, context: faded)
        }
        if opacity >= 1 { return "sharp \(sharp.map { "\($0.width)×\($0.height)" } ?? "")" }
        if opacity > 0 { return drewLowRes ? "fading" : "fade/no lowres" }
        return drewLowRes ? "lowres" : "none"
    }

    private func draw(_ bitmap: CGImage, in rect: CGRect, context: GraphicsContext) {
        guard rect.width > 0, rect.height > 0 else { return }
        let scale = max(rect.width / CGFloat(bitmap.width), rect.height / CGFloat(bitmap.height))
        var clipped = context
        clipped.clip(to: Path(rect))
        clipped.draw(Image(decorative: bitmap, scale: 1), in: CGRect(
            x: rect.midX - CGFloat(bitmap.width) * scale / 2,
            y: rect.midY - CGFloat(bitmap.height) * scale / 2,
            width: CGFloat(bitmap.width) * scale, height: CGFloat(bitmap.height) * scale))
    }
}
