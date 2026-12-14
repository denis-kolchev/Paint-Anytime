import os
import SwiftUI
import Observation

/// Watch input adapter for the same captured slots and settlement rules as iPhone.
@MainActor
@Observable
final class GalleryGridZoom {
    private(set) var sessionID: UUID?
    private(set) var slots: [GalleryZoomSlot] = []
    private(set) var images: [URL: CGImage] = [:]
    /// When a tile that was showing its low-res preview got its sharp image;
    /// the overlay fades it in from that moment.
    private(set) var imageArrivals: [URL: Date] = [:]
    private(set) var bitmaps: [URL: GalleryBitmap] = [:]
    private(set) var snapshot: [URL] = []
    private(set) var leading: [Int: Int] = [:]
    private(set) var tops: [Int: CGFloat] = [:]
    private(set) var baseColumns = 5
    /// A tap moved this session from its way to 3 columns on to the photo (5 → 3 → 1 in one
    /// session): Back from the photo steps to 3 columns, as when 3 columns had landed first.
    @ObservationIgnored var passesThreeColumns = false
    private(set) var index = 0
    /// Position outside a settlement: Crown input, pans and settled endpoints.
    private var restingPosition: CGFloat = 0
    /// The running settlement. The overlay's animation timeline samples it every frame,
    /// so the motion follows display frames instead of a 16 ms sleep on the main actor.
    private(set) var settleCurve: GalleryZoomSettleCurve?
    /// The displayed position now; the overlay samples `position(at:)` per frame instead.
    var position: CGFloat { position(at: Date()) }
    var isSettling: Bool { settleCurve != nil }
    /// A settlement runs, has landed, or its commit waits for the restore.
    var hasDestination: Bool { settleCurve != nil || settledColumns != nil || pendingCommit != nil }

    func position(at date: Date) -> CGFloat {
        settleCurve?.position(at: date) ?? restingPosition
    }
    private(set) var offsetY: CGFloat = 0
    private(set) var pendingCommit: GalleryZoomCommit?
    private(set) var loadingID = UUID()
    private(set) var loadingComplete = false
    private(set) var errorMessage: String?
    private(set) var viewport: CGSize = .zero
    private(set) var topInset: CGFloat = 0
    private(set) var elasticAnchor: CGPoint = .zero
    private(set) var singleFrame: CGRect = .zero
    private(set) var isPanning = false
    /// Column count the running settlement heads to; nil during Crown input or pans.
    private(set) var settleDestination: Int?
    private var favorites: Set<URL> = []
    private var nativeGridIsOriginal = true
    private var baseLeading = 0
    private var layout = GalleryImageLayout()
    private var panRange: CGFloat = 0
    private var lastPan: CGFloat = 0
    /// The last pan's release: the overlay has no inertia, so the grid takes the flick over
    /// if the hand-off follows right after.
    @ObservationIgnored private(set) var panRelease: (velocity: CGFloat, at: TimeInterval)?
    @ObservationIgnored private var panStartOffset: CGFloat = 0
    private var settledColumns: Int?
    private var crownInput: Double = 0
    @ObservationIgnored private var animation: Task<Void, Never>?
    @ObservationIgnored private var animationID: UUID?

    #if DEBUG
    var debugPhase: String {
        if !active { return "native" }
        if pendingCommit != nil { return "restore" }
        if settledColumns != nil { return "wait-pan" }
        if animationID != nil { return "settle" }
        return "input"
    }
    #endif

    var target: URL? { snapshot.indices.contains(index) ? snapshot[index] : nil }
    /// Density the zoom ends on: the running settlement, a settled commit, or the
    /// nearest density while the Crown is still turning.
    var heading: Int {
        settleDestination ?? settledColumns
            ?? GalleryZoomRules.nearest(position: position, baseColumns: baseColumns, width: viewport.width)
    }
    var active: Bool { sessionID != nil }
    var presentationOffsetY: CGFloat { presentationOffsetY(position: position) }

    func presentationOffsetY(position: CGFloat) -> CGFloat { offsetY * min(1, max(0, 2 - position)) }

    /// Where in the 3 → 1 stage the photos around the focal one start to fade.
    private static let neighborFadeStart: CGFloat = 0.4

    /// The pager shows the fitted photo alone on black. A photo narrower or wider than the
    /// screen leaves its neighbors in view at the 1:1 end of the zoom, and the hand-off to
    /// the pager dropped them in one frame; they fade out over the end of the zoom instead
    /// (and back in when zooming out of 1:1).
    func slotOpacity(_ slot: GalleryZoomSlot, position: CGFloat) -> Double {
        guard position > 1, let target, slot.images[1] != target else { return 1 }
        let progress = min(1, max(0, (min(2, position) - 1 - Self.neighborFadeStart) / (1 - Self.neighborFadeStart)))
        return Double(1 - progress * progress * (3 - 2 * progress))
    }

    /// Timing log: the screen point the zoom scales around, and how far a pan moved it
    /// from where the session started.
    var focalText: String {
        let anchor = Int((elasticAnchor.y + topInset).rounded())
        let pan = Int(presentationOffsetY.rounded())
        return "focal y \(anchor + pan)" + (pan != 0 ? " (start \(anchor), pan \(pan))" : "")
    }

    func begin(images urls: [URL], target: URL, baseColumns: Int, baseLeading: Int,
               sourceFrame: CGRect, viewport: CGSize, topInset: CGFloat, bottomInset: CGFloat,
               layout: GalleryImageLayout, cached: [URL: GalleryBitmap], favorites: Set<URL>, crown: Double) {
        guard let index = urls.firstIndex(of: target), viewport.width > 0, viewport.height > topInset + bottomInset else { return }
        reset()
        GallerySignpostTracker.shared.zoomBegan(base: baseColumns, images: urls.count)
        let setup = GallerySignposts.signposter.beginInterval("Zoom setup")
        defer { GallerySignposts.signposter.endInterval("Zoom setup", setup) }
        self.snapshot = urls
        self.favorites = favorites
        self.index = index
        self.baseColumns = baseColumns
        self.baseLeading = baseLeading
        self.viewport = CGSize(width: viewport.width, height: viewport.height - topInset - bottomInset)
        self.topInset = topInset
        self.layout = layout
        self.crownInput = crown
        self.restingPosition = GalleryZoomRules.position(baseColumns)
        self.bitmaps = cached
        self.images = cached.mapValues(\.image)
        self.imageArrivals = [:]
        let size = cached[target]?.originalSize ?? CGSize(width: viewport.width,
            height: layout.height(for: target, width: viewport.width))
        singleFrame = GalleryArtworkLayout.frame(imageSize: size, viewport: viewport, fitsViewport: true)
            .offsetBy(dx: 0, dy: -topInset)
        let focalY = baseColumns == 1 ? singleFrame.midY : sourceFrame.midY - topInset
        elasticAnchor = CGPoint(x: baseColumns == 1 ? singleFrame.midX : sourceFrame.midX, y: focalY)
        leading = [baseColumns: baseLeading]
        for density in GalleryZoomRules.densities where density != baseColumns {
            let proposed = GalleryZoomRules.leading(index: index, sourceColumns: baseColumns,
                sourceLeading: baseLeading, destination: density)
            leading[density] = proposed
            let placement = GalleryZoomRules.placement(index: index, images: urls, columns: density,
                leading: proposed, width: viewport.width, height: self.viewport.height,
                layout: layout, fractionY: 0.5, viewportY: focalY)
            let top = GalleryZoomRules.itemTop(index: index, columns: density, leading: proposed, width: viewport.width, layout: layout)
            if top - placement.top <= GalleryZoomRules.side(density, width: viewport.width) + GalleryZoomRules.spacing {
                leading[density] = 0
            }
        }
        for density in GalleryZoomRules.densities {
            if density == 1 { tops[density] = singleFrame.minY }
            else if density == baseColumns { tops[density] = sourceFrame.minY - topInset }
            else {
                tops[density] = GalleryZoomRules.placement(index: index, images: urls, columns: density,
                    leading: leading[density] ?? 0, width: viewport.width, height: self.viewport.height,
                    layout: layout, fractionY: 0.5, viewportY: focalY).top
            }
        }
        sessionID = UUID()
        rebuildSlots()
    }

    private func rebuildSlots() {
        slots = GalleryZoomRules.slots(images: snapshot, index: index, baseColumns: baseColumns,
            baseLeading: baseLeading, leading: leading, tops: tops,
            width: viewport.width, height: viewport.height, layout: layout,
            panRange: panRange, singlePhotoFrame: singleFrame)
        loadingComplete = false
        loadingID = UUID()
    }

    func loadImages(scale: CGFloat) async {
        guard let session = sessionID, let target else { return }
        let requestID = loadingID
        let urls = Set(slots.flatMap { $0.images.values }).sorted {
            abs((snapshot.firstIndex(of: $0) ?? 0) - index) < abs((snapshot.firstIndex(of: $1) ?? 0) - index)
        }
        // Its own id: a pan can start the next load before this one returns.
        let loadingSignpost = GallerySignposts.signposter.beginInterval("Zoom images",
            id: GallerySignposts.signposter.makeSignpostID(), "\(urls.count) images")
        var loaded = 0
        defer {
            let count = loaded
            GallerySignposts.signposter.endInterval("Zoom images", loadingSignpost, "\(count) loaded")
        }
        for url in urls {
            guard !Task.isCancelled, sessionID == session, loadingID == requestID else { return }
            // Freeze prepared images through the interaction; only missing previews
            // and the focal photo's full-sized transition copy are decoded here.
            if images[url] != nil, url != target { continue }
            let pixels = Int(ceil(GalleryZoomRules.side(url == target ? 1 : 3, width: viewport.width) * scale / 32)) * 32
            let request = GalleryImageRequest(url: url, shortSidePixels: pixels, displayScale: scale)
            let bitmap: GalleryBitmap?
            let shown: CGImage?
            if url != target && favorites.contains(url) {
                // Decorated on the decoding actor: this loop runs while the zoom animates.
                let tile = await GalleryImageCache.shared.loadFavoriteTile(request.favoriteTile)
                bitmap = tile?.base
                shown = tile?.decorated.image
            } else {
                bitmap = await GalleryImageCache.shared.load(request)
                shown = bitmap?.image
            }
            guard !Task.isCancelled, sessionID == session, loadingID == requestID else { return }
            if let bitmap, let shown {
                MenuGalleryTransitionDiagnostics.shared.count("zload")
                if images[url] == nil { imageArrivals[url] = Date() }
                loaded += 1
                images[url] = shown
                bitmaps[url] = bitmap
            } else if url == target, images[url] == nil {
                errorMessage = L10n.text("Could not open the image.")
                reset(keepingError: true)
                return
            }
        }
        if !Task.isCancelled, sessionID == session, loadingID == requestID { loadingComplete = true }
    }

    func updateCrown(_ value: Double) {
        guard active else { return }
        interrupt()
        // Integrate deltas against the currently displayed size. A new turn during
        // settlement resumes from that frame, not the previous animation target.
        let delta = CGFloat(value - crownInput)
        crownInput = value
        let requested = GalleryZoomRules.requestedSide(position: position, width: viewport.width)
        let small = GalleryZoomRules.side(5, width: viewport.width)
        let large = GalleryZoomRules.side(1, width: viewport.width)
        // Logarithmic Crown travel follows the phone's proportional magnification.
        let next = requested * pow(large / small, delta / 2)
        restingPosition = GalleryZoomRules.position(requestedSide: next, width: viewport.width)
        GallerySignpostTracker.shared.zoomPosition(Double(restingPosition))
    }

    /// Follows the Crown's value without moving: steps the gallery drops (its inertia
    /// after a snap back) must not add up into the next real turn.
    func absorbCrown(_ value: Double) {
        crownInput = value
    }

    func settle(to requested: Int? = nil, reduceMotion: Bool) {
        guard active else { return }
        interrupt()
        let columns = requested ?? GalleryZoomRules.nearest(position: position, baseColumns: baseColumns, width: viewport.width)
        let timing = GalleryZoomRules.settlement(position: position, baseColumns: baseColumns, destination: columns)
        let session = sessionID
        let token = UUID()
        animationID = token
        settleDestination = columns
        #if DEBUG
        WatchGalleryDiagnostics.shared.settleBegan(destination: columns, duration: reduceMotion ? 0 : timing.duration)
        #endif
        MenuGalleryTransitionDiagnostics.shared.mark("settle→\(columns)", awaitsFrame: true)
        GallerySignpostTracker.shared.settleBegan(from: Double(position), to: columns,
            plannedSeconds: reduceMotion ? 0 : timing.duration)
        let endPosition = GalleryZoomRules.position(columns)
        let curve = GalleryZoomSettleCurve(began: Date(), duration: reduceMotion ? 0 : timing.duration,
            startSize: GalleryZoomRules.sizeProgress(position),
            endSize: GalleryZoomRules.sizeProgress(endPosition),
            endPosition: endPosition, gridTransition: timing.gridTransition)
        settleCurve = curve
        // Only the end needs a timer; the frames come from the overlay's timeline.
        animation = Task { @MainActor [weak self] in
            // The curve runs from `began`, so the timer waits only for what is left of it.
            // A full-length sleep started late when the update that mounts a zoom held the
            // main thread first: the photo stood still at its end for another 200–380 ms
            // (device log 2026-12-14: 5c→3c landed after 656–816 ms of a 440 ms plan).
            let remaining = curve.duration - Date().timeIntervalSince(curve.began)
            if remaining > 0 {
                do { try await Task.sleep(for: .seconds(remaining)) } catch { return }
            }
            guard let self, self.sessionID == session, self.animationID == token else { return }
            #if DEBUG
            WatchGalleryDiagnostics.shared.settleEnded()
            #endif
            MenuGalleryTransitionDiagnostics.shared.mark("landed", awaitsFrame: true)
            GallerySignpostTracker.shared.settleLanded()
            self.settleCurve = nil
            self.restingPosition = endPosition
            GallerySignpostTracker.shared.zoomPosition(Double(endPosition))
            self.settledColumns = columns
            self.commitIfReady()
        }
    }

    private func interrupt() {
        if pendingCommit != nil {
            MenuGalleryTransitionDiagnostics.shared.mark("interrupt")
            GallerySignpostTracker.shared.restoreInterrupted()
        }
        // Input resumes from the frame on screen, not from the settlement's target.
        if let settleCurve {
            restingPosition = settleCurve.position(at: Date())
            self.settleCurve = nil
            GallerySignpostTracker.shared.settleInterrupted(at: Double(restingPosition))
        }
        animation?.cancel()
        animation = nil
        animationID = nil
        settleDestination = nil
        settledColumns = nil
        pendingCommit = nil
    }

    /// The photo drawn under a compositor point, using the overlay's transform.
    func url(at point: CGPoint) -> URL? {
        guard active else { return nil }
        let position = self.position
        let bounded = min(2, max(0, position))
        let scale = 1 + position - bounded
        let from = bounded <= 1 ? 5 : 3, to = bounded <= 1 ? 3 : 1
        let progress = bounded <= 1 ? bounded : bounded - 1
        let local = CGPoint(x: (point.x - elasticAnchor.x) / scale + elasticAnchor.x,
                            y: (point.y - topInset - elasticAnchor.y - presentationOffsetY(position: position)) / scale + elasticAnchor.y)
        for slot in slots.reversed() {
            if position < 0, !(0..<5).contains(slot.columns[5] ?? -1) { continue }
            guard let start = slot.frames[from], let end = slot.frames[to] else { continue }
            let rect = CGRect(x: start.minX + (end.minX - start.minX) * progress,
                              y: start.minY + (end.minY - start.minY) * progress,
                              width: start.width + (end.width - start.width) * progress,
                              height: start.height + (end.height - start.height) * progress)
            // A neighbor faded out at the 1:1 end of the zoom is not under the tap.
            guard rect.contains(local), slotOpacity(slot, position: position) >= 0.5 else { continue }
            let shown = progress < 0.5 || slot.preservesSource(from: from, to: to) ? slot.images[from] : slot.images[to]
            return shown ?? slot.images[from] ?? slot.images[to]
        }
        return nil
    }

    func pan(to translation: CGFloat) {
        guard active else { return }
        if !isPanning {
            if GallerySignposts.logsTiming {
                let state = isSettling ? "settle→\(settleDestination ?? 0)c"
                    : pendingCommit != nil ? "restore" : settledColumns.map { "landed \($0)c" } ?? "Crown input"
                panStartOffset = offsetY
                GallerySignpostTracker.shared.panBegan(position: Double(position), state: state, offsetY: Double(offsetY))
            }
            isPanning = true
            lastPan = 0
            panRelease = nil
            pendingCommit = nil
        }
        let delta = translation - lastPan
        lastPan = translation
        let position = self.position
        let bounded = min(2, max(0, position))
        let from = bounded <= 1 ? 5 : 3, to = bounded <= 1 ? 3 : 1
        let progress = bounded <= 1 ? bounded : bounded - 1
        func bounds(_ columns: Int) -> (top: CGFloat, bottom: CGFloat) {
            if columns == 1 { return (singleFrame.minY, singleFrame.maxY) }
            let side = GalleryZoomRules.side(columns, width: viewport.width)
            let start = (tops[columns] ?? 0) - GalleryZoomRules.itemTop(index: index, columns: columns,
                leading: leading[columns] ?? 0, width: viewport.width, layout: layout)
            let rows = (snapshot.count + (leading[columns] ?? 0) + columns - 1) / columns
            return (start, start + CGFloat(rows) * side + CGFloat(max(0, rows - 1)) * GalleryZoomRules.spacing)
        }
        let a = bounds(from), b = bounds(to)
        let scale = 1 + position - bounded
        let anchorY = elasticAnchor.y
        let top = anchorY + (a.top + (b.top - a.top) * progress - anchorY) * scale
        let bottom = anchorY + (a.bottom + (b.bottom - a.bottom) * progress - anchorY) * scale
        guard bottom - top > viewport.height else { return }
        offsetY = min(-top, max(viewport.height - bottom, offsetY + delta))
        if abs(offsetY) > panRange {
            panRange = abs(offsetY) + viewport.height
            rebuildSlots()
        }
    }

    func endPan(velocity: CGFloat = 0) {
        MenuGalleryTransitionDiagnostics.shared.mark("pan end")
        panRelease = (velocity, ProcessInfo.processInfo.systemUptime)
        GallerySignpostTracker.shared.panEnded(offsetY: Double(offsetY), moved: Double(offsetY - panStartOffset))
        isPanning = false
        lastPan = 0
        commitIfReady()
    }

    func nativeLayoutWillChange() {
        nativeGridIsOriginal = false
    }

    private func commitIfReady() {
        guard let columns = settledColumns, !isPanning, let target else { return }
        // "=" marks the shortcut: the original grid is still in place, no relayout.
        MenuGalleryTransitionDiagnostics.shared.mark("commit \(columns)" + (columns == baseColumns && offsetY == 0 && nativeGridIsOriginal ? "=" : ""))
        if columns == 1 {
            pendingCommit = GalleryZoomCommit(columns: 1, leading: 0, target: target, anchorY: 0.5, viewportTop: singleFrame.minY + topInset)
            GallerySignpostTracker.shared.commit(columns: 1, targetIndex: index, zoomIndex: index,
                offsetY: Double(offsetY), shortcut: false, viewportTop: Double(singleFrame.minY + topInset))
            return
        }
        if columns == baseColumns, offsetY == 0, nativeGridIsOriginal {
            // The original grid is still mounted at its exact original offset.
            pendingCommit = GalleryZoomCommit(columns: columns, leading: baseLeading, target: target,
                anchorY: -1, viewportTop: (tops[columns] ?? 0) + topInset)
            GallerySignpostTracker.shared.commit(columns: columns, targetIndex: index, zoomIndex: index,
                offsetY: 0, shortcut: true, viewportTop: Double((tops[columns] ?? 0) + topInset))
            return
        }
        let placement = GalleryZoomRules.placement(index: index, images: snapshot, columns: columns,
            leading: leading[columns] ?? 0, width: viewport.width, height: viewport.height,
            layout: layout, fractionY: 0.5, viewportY: singleFrame.midY,
            capturedTop: tops[columns], offsetY: offsetY)
        let top = GalleryZoomRules.itemTop(index: index, columns: columns, leading: leading[columns] ?? 0, width: viewport.width, layout: layout)
        let scroll = top - placement.top
        let side = GalleryZoomRules.side(columns, width: viewport.width)
        let row = max(0, Int((scroll + viewport.height / 2) / (side + GalleryZoomRules.spacing)))
        let visibleIndex = min(snapshot.count - 1, max(0, row * columns - (leading[columns] ?? 0)))
        let visibleTop = GalleryZoomRules.itemTop(index: visibleIndex, columns: columns,
            leading: leading[columns] ?? 0, width: viewport.width, layout: layout) - scroll
        let denominator = viewport.height - side
        pendingCommit = GalleryZoomCommit(columns: columns, leading: leading[columns] ?? 0,
            target: snapshot[visibleIndex], anchorY: abs(denominator) > 1 ? visibleTop / denominator : 0.5,
            viewportTop: visibleTop + topInset)
        GallerySignpostTracker.shared.commit(columns: columns, targetIndex: visibleIndex, zoomIndex: index,
            offsetY: Double(offsetY), shortcut: false, viewportTop: Double(visibleTop + topInset))
    }

    func reset(keepingError: Bool = false) {
        if active { GallerySignpostTracker.shared.zoomEnded(landed: settledColumns) }
        interrupt()
        sessionID = nil
        passesThreeColumns = false
        panRelease = nil
        nativeGridIsOriginal = true
        loadingComplete = false
        slots = []
        images = [:]
        imageArrivals = [:]
        bitmaps = [:]
        snapshot = []
        offsetY = 0
        panRange = 0
        isPanning = false
        lastPan = 0
        if !keepingError { errorMessage = nil }
    }
}

/// A settlement's timing: the displayed position is a function of time, so any frame
/// samples it exactly, however late the main actor gets to it.
struct GalleryZoomSettleCurve {
    let began: Date
    let duration: Double
    let startSize: CGFloat
    let endSize: CGFloat
    let endPosition: CGFloat
    let gridTransition: Bool

    func position(at date: Date) -> CGFloat {
        let time = duration > 0 ? min(1, max(0, date.timeIntervalSince(began) / duration)) : 1
        if time >= 1 { return endPosition }
        let progress = GalleryZoomRules.easing(time, gridTransition: gridTransition)
        return GalleryZoomRules.positionFromSize(startSize + (endSize - startSize) * CGFloat(progress))
    }
}
