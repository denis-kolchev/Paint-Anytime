import SwiftUI

/// Whether the grid is moving, read when a tile's sharp image arrives (never in body):
/// tiles that get their image mid-scroll show it at once instead of starting a fade.
enum GalleryScrollActivity {
    static var isScrolling = false
}

/// Scroll snapshots are consumed by gestures and handoff tasks, not by body.
/// Updating them must not invalidate the whole gallery on every scroll frame.
@MainActor
final class GalleryGridStorage {
    private(set) var frames: [URL: CGRect] = [:]
    var bitmaps: [URL: GalleryBitmap] = [:]
    var focusedDrawing: CanvasExport?
    var lastCrownInputTarget: GalleryCrownInput.Target?
    /// The grid moved since `focusedDrawing` was last computed; the next read recomputes it.
    var focusIsStale = false
    /// The header's bottom edge: tiles above it do not count as centered.
    var focusTop: CGFloat = 0

    /// The tile nearest the viewport's center among those below the header, from the last
    /// reported frames. Computed when read (zoom start), not on every scroll frame.
    func nearestToCenter() -> URL? {
        let center = CGPoint(x: viewport.width / 2, y: viewport.height / 2)
        var best: (url: URL, distance: CGFloat)?
        for (url, frame) in frames where frame.maxY > focusTop && frame.minY < viewport.height {
            let distance = hypot(frame.midX - center.x, frame.midY - center.y)
            if best == nil || distance < best!.distance { best = (url, distance) }
        }
        return best?.url
    }
    private var visibilityByURL: [URL: GalleryThumbnailVisibility] = [:]
    /// Prewarm under the ⋯ menu: new tiles start held and are built a few per frame,
    /// not in one main-thread block, so the open menu keeps taking taps.
    private(set) var holdsTiles = false
    private var releaseTask: Task<Void, Never>?
    /// Vertical prefetch margin, in points above and below the viewport. Nil is the
    /// full margin (`prefetchScreens`). A zoom hands the grid back with only the screen and
    /// one row around it built; the margin then grows a row per frame.
    private var narrowMargin: CGFloat?
    /// Screens built above and below the viewport. Two built ~150 tiles at 5 columns
    /// (HUD `near-` 159 at a zoom's hand-back), and each re-render or column change paid
    /// for all of them; one screen ahead still builds a row long before it scrolls in.
    static let prefetchScreens: CGFloat = 1
    private var viewport: CGSize = .zero
    private var widenTask: Task<Void, Never>?
    /// Tiles that entered the prefetch margin while the grid scrolls, built a few per frame.
    /// A row used to build in one frame (5 tiles, 35–50 ms on the watch): a hitch per row.
    private var pendingTiles: Set<URL> = []
    private var buildTask: Task<Void, Never>?
    /// Margin tiles built per frame while scrolling, nearest to the screen first.
    static let tilesPerFrame = 2

    func visibility(for url: URL) -> GalleryThumbnailVisibility {
        if let existing = visibilityByURL[url] { return existing }
        let value = GalleryThumbnailVisibility()
        value.isHeld = holdsTiles
        visibilityByURL[url] = value
        return value
    }

    /// Call before the grid creates its tiles.
    func holdNewTiles() {
        holdsTiles = true
    }

    /// Releases the held tiles near the viewport in grid order, `perStep` per frame,
    /// then the rest, which build nothing while far away. Needs measured frames.
    func releaseHeldTiles(order: [URL], perStep: Int, onFinish: @escaping @MainActor () -> Void) {
        guard holdsTiles, releaseTask == nil else { return }
        let step = max(1, perStep)
        releaseTask = Task { @MainActor [weak self] in
            guard let self else { return }
            let near = order.filter { self.visibilityByURL[$0]?.isNearViewport == true }
            var index = 0
            while index < near.count {
                for url in near[index..<min(index + step, near.count)] {
                    self.visibilityByURL[url]?.isHeld = false
                }
                index += step
                // The released tiles build in this run-loop turn; input queued meanwhile
                // is handled before the next batch.
                try? await Task.sleep(for: .milliseconds(16))
                if Task.isCancelled { return }
            }
            self.releaseAllTiles()
            onFinish()
        }
    }

    /// The gallery became active: every remaining tile builds at once.
    func releaseAllTiles() {
        releaseTask?.cancel()
        releaseTask = nil
        holdsTiles = false
        for visibility in visibilityByURL.values where visibility.isHeld {
            visibility.isHeld = false
        }
    }

    func cancelTileRelease() {
        releaseTask?.cancel()
        releaseTask = nil
    }

    func update(frames: [URL: CGRect], viewport: CGSize) {
        self.frames = frames
        self.viewport = viewport
        applyVisibility()
    }

    /// Before the grid changes its column count under a finished zoom: build only what
    /// the screen shows, so the hand-back frame does not create dozens of tiles and
    /// their decodes do not queue ahead of the visible ones.
    func narrowRetention(row: CGFloat) {
        widenTask?.cancel()
        widenTask = nil
        narrowMargin = max(1, row)
        // Far tiles go in the same update as the column change, so it resizes
        // only the tiles around the screen.
        applyVisibility()
    }

    /// The grid is native again: restore the full prefetch margin a row per frame.
    func widenRetention(row: CGFloat) {
        guard narrowMargin != nil, widenTask == nil else { return }
        let step = max(1, row)
        widenTask = Task { @MainActor [weak self] in
            while true {
                do { try await Task.sleep(for: .milliseconds(16)) } catch { return }
                guard let self, let margin = self.narrowMargin else { return }
                let next = margin + step
                self.narrowMargin = next >= self.viewport.height * Self.prefetchScreens ? nil : next
                MenuGalleryTransitionDiagnostics.shared.count("widen")
                self.applyVisibility()
                if self.narrowMargin == nil {
                    self.widenTask = nil
                    return
                }
            }
        }
    }

    private func applyVisibility() {
        let started = MenuGalleryTransitionDiagnostics.shared.clock()
        defer { MenuGalleryTransitionDiagnostics.shared.measure("vis", since: started) }
        let fullMargin = viewport.height * Self.prefetchScreens
        let retainedArea = CGRect(origin: .zero, size: viewport)
            .insetBy(dx: -viewport.width, dy: -min(fullMargin, narrowMargin ?? fullMargin))
        let screen = CGRect(origin: .zero, size: viewport)
        // Only a moving grid queues: opening, a zoom's hand-back and the widening margin
        // still build at once, as they wait for those tiles.
        let queues = GalleryScrollActivity.isScrolling
        var entered = 0
        defer { GallerySignpostTracker.shared.tilesEntered(entered) }
        for (url, visibility) in visibilityByURL {
            let frame = frames[url]
            let nearby = frame?.intersects(retainedArea) == true
            if nearby, !visibility.isNearViewport {
                if queues, let frame, !frame.intersects(screen) {
                    pendingTiles.insert(url)
                } else {
                    pendingTiles.remove(url)
                    visibility.isNearViewport = true
                    entered += 1
                    // Tiles that start (+) or stop (−) building in this update.
                    MenuGalleryTransitionDiagnostics.shared.count("near+")
                }
            } else if !nearby {
                pendingTiles.remove(url)
                if visibility.isNearViewport {
                    visibility.isNearViewport = false
                    MenuGalleryTransitionDiagnostics.shared.count("near-")
                }
            }
            if !visibility.isMeasured, frames[url] != nil { visibility.isMeasured = true }
            if !nearby {
                bitmaps.removeValue(forKey: url)
                visibility.fallback = nil
            }
        }
        drainPendingTiles()
    }

    /// Builds queued margin tiles a few per frame until none are left.
    private func drainPendingTiles() {
        guard buildTask == nil, !pendingTiles.isEmpty else { return }
        buildTask = Task { @MainActor [weak self] in
            while true {
                guard let self, !self.pendingTiles.isEmpty else { break }
                self.buildPendingTiles(Self.tilesPerFrame)
                do { try await Task.sleep(for: .milliseconds(16)) } catch { break }
            }
            self?.buildTask = nil
        }
    }

    private func buildPendingTiles(_ count: Int) {
        let middle = viewport.height / 2
        func distance(_ url: URL) -> CGFloat { frames[url].map { abs($0.midY - middle) } ?? .infinity }
        let next = pendingTiles.sorted { distance($0) < distance($1) }.prefix(count)
        for url in next {
            pendingTiles.remove(url)
            visibilityByURL[url]?.isNearViewport = true
            MenuGalleryTransitionDiagnostics.shared.count("near+")
        }
        GallerySignpostTracker.shared.tilesEntered(next.count)
    }

    func retain(urls: Set<URL>) {
        pendingTiles = pendingTiles.filter { urls.contains($0) }
        frames = frames.filter { urls.contains($0.key) }
        bitmaps = bitmaps.filter { urls.contains($0.key) }
        visibilityByURL = visibilityByURL.filter { urls.contains($0.key) }
    }

    func clearBitmaps() {
        bitmaps.removeAll()
        for visibility in visibilityByURL.values {
            visibility.fallback = nil
            visibility.contentRevision = UUID()
        }
    }

    func invalidateImage(at url: URL) {
        // Tiles read this cache synchronously; the file under it just changed.
        GalleryThumbnailMemoryCache.shared.remove(url)
        bitmaps.removeValue(forKey: url)
        guard let visibility = visibilityByURL[url] else { return }
        visibility.fallback = nil
        visibility.contentRevision = UUID()
    }
}
