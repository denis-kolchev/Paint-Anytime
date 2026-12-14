import Observation
import SwiftUI

/// Whether the grid is moving, read when a tile's sharp image arrives (never in body):
/// tiles that get their image mid-scroll show it at once instead of starting a fade.
enum GalleryScrollActivity {
    static var isScrolling = false
}

/// What the grid's tiles decode: their size, and which drawings are favorites
/// (decorated tiles). Set by `SavedDrawingsGrid` when its inputs change.
struct GalleryGridImageConfig: Equatable {
    var pixels = 0
    var displayScale: CGFloat = 2
    var loadsImages = false
    var favorites: Set<URL> = []

    func request(for url: URL) -> GalleryImageRequest {
        .tile(GalleryImageRequest(url: url, shortSidePixels: pixels, displayScale: displayScale),
              isFavorite: favorites.contains(url))
    }
}

/// The only state the grid's Canvas observes: one change per arrived image, so the
/// grid redraws without the gallery or the grid's layout re-rendering.
@MainActor
@Observable
final class GalleryGridCanvasState {
    var revision = 0
    /// The latest image that fades in over its preview; the Canvas animates until it is done.
    var latestArrival: Date?
}

/// Scroll snapshots are consumed by gestures and handoff tasks, not by body.
/// Updating them must not invalidate the whole gallery on every scroll frame.
///
/// Also the grid's image loader. The grid is drawn by one Canvas (`GalleryGridCanvas`),
/// not a view per tile: building tile views cost 6–12 ms of main thread each on the
/// watch, so every new row was a dropped frame. Images for the screen and its prefetch
/// margin load here, nearest to the screen's middle first, a few at a time.
@MainActor
final class GalleryGridStorage {
    private(set) var frames: [URL: CGRect] = [:]
    /// Tiles decoded at the current size (zoom capture, restore readiness, the Canvas).
    var bitmaps: [URL: GalleryBitmap] = [:]
    /// An older image of the tile (another size, a replaced file), drawn until its
    /// current one arrives. Not counted as ready by the restore.
    private(set) var fallbacks: [URL: GalleryBitmap] = [:]
    /// When each image arrived, for its fade over the preview; none when it showed at once.
    private(set) var arrivals: [URL: Date] = [:]
    let canvas = GalleryGridCanvasState()
    var focusedDrawing: CanvasExport?
    /// Timing log: how `focusedDrawing` was last set (center, tap, restore, page…).
    var focusSource = "none"
    /// The Crown's inertia after a snap back from 7×7: its small outward steps are dropped
    /// until the Crown rests or turns for real, so the tail neither holds 7×7 nor starts
    /// a new zoom after the hand-off.
    var swallowsCrownInertia = false
    var lastCrownInputTarget: GalleryCrownInput.Target?
    /// The grid moved since `focusedDrawing` was last computed; the next read recomputes it.
    var focusIsStale = false
    /// The header's bottom edge: tiles above it do not count as centered.
    var focusTop: CGFloat = 0

    /// The tile nearest the viewport's center among those below the header, from the last
    /// reported frames. Computed when read (zoom start), not on every scroll frame.
    func nearestToCenter() -> URL? {
        nearest(to: CGPoint(x: viewport.width / 2, y: viewport.height / 2))
    }

    /// The tile on screen (below the header) nearest a point of the gallery's space.
    func nearest(to point: CGPoint) -> URL? {
        var best: (url: URL, distance: CGFloat)?
        for (url, frame) in frames where frame.maxY > focusTop && frame.minY < viewport.height {
            let distance = hypot(frame.midX - point.x, frame.midY - point.y)
            if best == nil || distance < best!.distance { best = (url, distance) }
        }
        return best?.url
    }

    /// Prewarm under the ⋯ menu. The Canvas grid has no tiles to build, so this only
    /// keeps the old call order: the release reports "ready" on the next turn.
    private(set) var holdsTiles = false
    private var releaseTask: Task<Void, Never>?
    /// Vertical prefetch margin, in points above and below the viewport. Nil is the
    /// full margin (`prefetchScreens`). A zoom hands the grid back loading only the screen
    /// and one row around it; the margin then grows a row per frame.
    private var narrowMargin: CGFloat?
    /// Screens loaded above and below the viewport.
    static let prefetchScreens: CGFloat = 1
    private var viewport: CGSize = .zero
    private var widenTask: Task<Void, Never>?

    private var config = GalleryGridImageConfig()
    /// Tiles inside the prefetch margin at the last update, nearest to the middle first.
    private var wanted: [URL] = []
    private var wantedSet: Set<URL> = []
    private var loads: [URL: (request: GalleryImageRequest, task: Task<Void, Never>)] = [:]
    /// The decoding actor is serial: a few requests in flight keep it busy, and a tile
    /// that scrolls in is not queued behind a whole margin of others.
    static let loadsInFlight = 3

    func configure(_ config: GalleryGridImageConfig) {
        guard config != self.config else { return }
        self.config = config
        startLoads(changed: true)
    }

    /// Call before the grid appears under the ⋯ menu.
    func holdNewTiles() {
        holdsTiles = true
    }

    /// Ends the prewarm hold and reports the grid ready on the next turn.
    func releaseHeldTiles(order: [URL], perStep: Int, onFinish: @escaping @MainActor () -> Void) {
        guard holdsTiles, releaseTask == nil else { return }
        releaseTask = Task { @MainActor [weak self] in
            await Task.yield()
            guard let self, !Task.isCancelled else { return }
            self.releaseAllTiles()
            onFinish()
        }
    }

    /// The gallery became active.
    func releaseAllTiles() {
        releaseTask?.cancel()
        releaseTask = nil
        holdsTiles = false
    }

    func cancelTileRelease() {
        releaseTask?.cancel()
        releaseTask = nil
    }

    /// Timing log: when the tile frames were last reported (system uptime).
    private(set) var framesUpdatedAt = 0.0

    func update(frames: [URL: CGRect], viewport: CGSize) {
        framesUpdatedAt = ProcessInfo.processInfo.systemUptime
        self.frames = frames
        self.viewport = viewport
        applyVisibility()
    }

    /// Before the grid changes its column count under a finished zoom: load only what
    /// the screen shows, so its decodes do not queue behind the margin's.
    func narrowRetention(row: CGFloat) {
        widenTask?.cancel()
        widenTask = nil
        narrowMargin = max(1, row)
        applyVisibility()
    }

    /// The grid is shown again: restore the full prefetch margin a row per frame.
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
        let middle = viewport.height / 2
        var near: [(url: URL, distance: CGFloat)] = []
        for (url, frame) in frames where frame.intersects(retainedArea) {
            near.append((url, abs(frame.midY - middle)))
        }
        near.sort { $0.distance < $1.distance }
        let nextWanted = near.map(\.url)
        let nextSet = Set(nextWanted)
        GallerySignpostTracker.shared.tilesEntered(nextSet.subtracting(wantedSet).count)
        // Far tiles give their memory back; their loads stop.
        var dropped = false
        for url in wantedSet where !nextSet.contains(url) {
            loads.removeValue(forKey: url)?.task.cancel()
            if bitmaps.removeValue(forKey: url) != nil { dropped = true }
            if fallbacks.removeValue(forKey: url) != nil { dropped = true }
            arrivals.removeValue(forKey: url)
        }
        wanted = nextWanted
        wantedSet = nextSet
        startLoads(changed: dropped)
    }

    /// Shows what the memory cache already holds, then starts decodes for the rest,
    /// nearest first, up to `loadsInFlight`.
    private func startLoads(changed: Bool = false) {
        var changed = changed
        defer { if changed { canvas.revision &+= 1 } }
        guard config.loadsImages, config.pixels > 0 else { return }
        for url in wanted {
            let request = config.request(for: url)
            if let current = bitmaps[url] {
                if current.request == request { continue }
                // Another size: drawn until the new one arrives, but no longer "ready".
                bitmaps[url] = nil
                fallbacks[url] = current
                changed = true
            }
            if let cached = GalleryThumbnailMemoryCache.shared.bitmap(for: request) {
                show(cached, at: url, fades: false)
                changed = true
                continue
            }
            if let load = loads[url] {
                if load.request == request { continue }
                load.task.cancel()
                loads[url] = nil
            }
            guard loads.count < Self.loadsInFlight else { continue }
            loads[url] = (request, Task { [weak self] in
                await self?.load(request, at: url)
            })
        }
    }

    private func load(_ request: GalleryImageRequest, at url: URL) async {
        #if DEBUG
        if GalleryDebug.isEnabled { WatchGalleryDiagnostics.shared.beganLoad() }
        defer {
            if GalleryDebug.isEnabled { WatchGalleryDiagnostics.shared.endedLoad(cancelled: Task.isCancelled) }
        }
        #endif
        let loaded: GalleryBitmap?
        let shown: GalleryBitmap?
        if request.decoratesFavorite {
            // Decorated on the decoding actor, not here on the main actor.
            let tile = await GalleryImageCache.shared.loadFavoriteTile(request)
            loaded = tile?.base
            shown = tile?.decorated
        } else {
            loaded = await GalleryImageCache.shared.load(request)
            shown = loaded
        }
        guard !Task.isCancelled, loads[url]?.request == request else { return }
        loads[url] = nil
        MenuGalleryTransitionDiagnostics.shared.loadFinished()
        if let loaded { GalleryPreviewStore.shared.record(loaded) }
        if let shown {
            // Fades over the preview only if nothing sharp was drawn there before, and
            // not while the grid moves (it shows at once, as the tile views did).
            show(shown, at: url, fades: fallbacks[url] == nil && !GalleryScrollActivity.isScrolling)
            GallerySignpostTracker.shared.tileImageArrived()
        }
        startLoads(changed: shown != nil)
    }

    private func show(_ bitmap: GalleryBitmap, at url: URL, fades: Bool) {
        bitmaps[url] = bitmap
        fallbacks[url] = nil
        if fades {
            let now = Date()
            arrivals[url] = now
            canvas.latestArrival = now
        } else {
            arrivals[url] = nil
        }
    }

    func retain(urls: Set<URL>) {
        for (url, load) in loads where !urls.contains(url) {
            load.task.cancel()
            loads[url] = nil
        }
        frames = frames.filter { urls.contains($0.key) }
        bitmaps = bitmaps.filter { urls.contains($0.key) }
        fallbacks = fallbacks.filter { urls.contains($0.key) }
        arrivals = arrivals.filter { urls.contains($0.key) }
        wanted = wanted.filter { urls.contains($0) }
        wantedSet = wantedSet.intersection(urls)
        canvas.revision &+= 1
    }

    /// The files may have changed while the gallery was away: decode the tiles again.
    func clearBitmaps() {
        for load in loads.values { load.task.cancel() }
        loads.removeAll()
        bitmaps.removeAll()
        fallbacks.removeAll()
        arrivals.removeAll()
        startLoads(changed: true)
    }

    func invalidateImage(at url: URL) {
        // The grid reads this cache synchronously; the file under it just changed.
        GalleryThumbnailMemoryCache.shared.remove(url)
        loads.removeValue(forKey: url)?.task.cancel()
        // The old image stays on screen until the new one arrives.
        if let current = bitmaps.removeValue(forKey: url) { fallbacks[url] = current }
        startLoads(changed: true)
    }
}
