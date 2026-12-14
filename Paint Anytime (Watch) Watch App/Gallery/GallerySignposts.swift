import os
import SwiftUI

/// Gallery timing on the watch, in two forms:
/// - Signposts for Instruments (Points of Interest). They cost a flag check unless a
///   trace is recording, so they stay in every build.
/// - One-line summaries in the Xcode console, prefixed `GAL` (filter the console by it).
///   On in Debug; in Release only with the launch argument `-GalleryTimingLog YES`,
///   which the "Gallery Profiling" scheme passes.
///
/// Zoom position: 0 = 5 columns, 1 = 3 columns, 2 = 1:1 photo; below 0 the Crown has
/// pulled past 5 columns (the rubber-band "7×7" grid), above 2 past the fitted photo.
///
/// Signpost intervals
/// - Zoom transition: whole zoom session, `begin` → hand-off back to the grid or pager.
/// - Zoom setup: building the captured slots in `GalleryGridZoom.begin`.
/// - Zoom images: the session's preview decode loop.
/// - Crown turn: first Crown tick → the Crown's idle callback.
/// - Settle: animation to a density, start → landed (or interrupted).
/// - Restore: landed → native grid or pager takes over (`completeGridZoom`).
/// - Overscroll 7×7 / Overscroll past 1:1: time spent beyond 5 columns or past 1:1.
/// - Zoom draw: one frame of the zoom overlay's Canvas; gaps between them are dropped frames.
/// - Grid scroll: `GalleryScroller` movement, drag through inertia.
/// - Crown unfocused: the gallery's Crown host lost focus until it got it back.
/// - Decode: one real image decode on the cache actor (cache hits emit nothing).
///
/// Console lines (`GAL …`)
/// - zoom: one per zoom session with its phases: Crown turn, idle wait, settles, restore,
///   frames (count, largest gap, gaps over 25 ms, slowest draw) and time in 7×7.
/// - 7×7 / past 1:1: each stay beyond the grid's ends.
/// - scroll: each native scroll with finger or NO FINGER (the Crown moved the grid),
///   distance, and gaps between scroll updates.
/// - scroll main: during that scroll, main-thread stalls (a 60 Hz probe firing late),
///   time in the tile-frames handler, tiles that entered the load margin (the Canvas grid
///   builds no tile views), thumbnails arrived, gallery body runs and Crown focus losses.
/// - crown unfocused (outside scrolls), grid moved while idle, slow decode (over 30 ms).
/// - scroll main and zoom end with thumbnails read from the disk cache vs decoded from
///   the PNG, and memory: footprint, its peak since launch, and room left (`MemoryHeadroom`).
/// - thumb cache: the disk cache's size once per launch; memory warning / critical.
nonisolated enum GallerySignposts {
    static let signposter = OSSignposter(subsystem: "com.deniskolchev.paintanytime.gallery",
                                         category: .pointsOfInterest)
    static let timingLog = Logger(subsystem: "com.deniskolchev.paintanytime.gallery", category: "timing")

    static let logsTiming: Bool = {
        #if DEBUG
        return true
        #else
        return UserDefaults.standard.bool(forKey: "GalleryTimingLog")
        #endif
    }()

    /// A frame gap above this counts as a hitch (two 60 Hz frames would be 33 ms).
    static let hitchMS = 25.0

    /// Grid thumbnails read from the disk cache vs decoded from the PNG (decoding actor).
    static let thumbStats = GalleryThumbStats()

    /// "thumbs disk N avg x max y ms, png N avg z ms": the thumbnails since the last call.
    static func takeThumbText() -> String {
        let counts = thumbStats.take()
        func avg(_ total: Double, _ count: Int) -> Int { count > 0 ? Int((total / Double(count)).rounded()) : 0 }
        // Not String(format:): on the watch (arm64_32) its specifiers for Int failed at run time.
        let diskAverage = counts.disk > 0 ? (counts.diskMS / Double(counts.disk) * 10).rounded() / 10 : 0
        let disk = "disk \(counts.disk) avg \(diskAverage) max \(Int(counts.diskMaxMS.rounded()))ms"
        return "thumbs \(disk), png \(counts.png) avg \(avg(counts.pngMS, counts.png))ms"
    }

    /// Starts a Decode interval; call `end()` when the decode returns.
    static func beginDecode(kind: String, pixels: Int) -> GalleryDecodeSignpost {
        let id = signposter.makeSignpostID()
        let state = signposter.beginInterval("Decode", id: id, "\(kind, privacy: .public) \(pixels)px")
        return GalleryDecodeSignpost(state: state, kind: kind, pixels: pixels,
                                     started: ProcessInfo.processInfo.systemUptime)
    }
}

/// Thread-safe counters written by the decoding actor and read by the tracker.
nonisolated final class GalleryThumbStats: Sendable {
    nonisolated enum Source: Sendable { case disk, png }

    nonisolated struct Counts: Sendable {
        var disk = 0
        var diskMS = 0.0
        var diskMaxMS = 0.0
        var png = 0
        var pngMS = 0.0
    }

    private let state = OSAllocatedUnfairLock(initialState: Counts())

    func record(_ source: Source, ms: Double) {
        state.withLock { counts in
            switch source {
            case .disk:
                counts.disk += 1
                counts.diskMS += ms
                counts.diskMaxMS = max(counts.diskMaxMS, ms)
            case .png:
                counts.png += 1
                counts.pngMS += ms
            }
        }
    }

    func take() -> Counts {
        state.withLock { counts in
            defer { counts = Counts() }
            return counts
        }
    }
}

nonisolated struct GalleryDecodeSignpost {
    fileprivate let state: OSSignpostIntervalState
    fileprivate let kind: String
    fileprivate let pixels: Int
    fileprivate let started: Double

    func end() {
        GallerySignposts.signposter.endInterval("Decode", state)
        guard GallerySignposts.logsTiming else { return }
        let elapsed = (ProcessInfo.processInfo.systemUptime - started) * 1000
        guard elapsed > 30 else { return }
        let kind = self.kind, pixels = self.pixels
        GallerySignposts.timingLog.notice(
            "GAL slow decode \(kind, privacy: .public) \(pixels)px \(elapsed, format: .fixed(precision: 0))ms")
    }
}

/// Main-actor state behind the gallery's intervals: which ones are open, and the
/// counters reported when they close. Holds no observable state, so recording never
/// invalidates a view.
@MainActor
final class GallerySignpostTracker {
    static let shared = GallerySignpostTracker()

    private let signposter = GallerySignposts.signposter
    private let log = GallerySignposts.timingLog
    private let logs = GallerySignposts.logsTiming
    private var now: Double { ProcessInfo.processInfo.systemUptime }

    /// Phases of one zoom session, reported in its console line.
    private struct SessionStats {
        var began: Double
        var base: Int
        var crownTicks = 0
        var crownTurnMS: Double?
        var idleWaitMS: Double?
        var settles = 0
        var interruptions = 0
        var settlePlanMS = 0.0
        var settleRealMS = 0.0
        var restoreMS: Double?
        var restoreText = "—"
        var frames = 0
        var lastFrame: Double?
        var maxGapMS = 0.0
        var hitches = 0
        var maxDrawMS = 0.0
        var overscrollMS = 0.0
    }

    private var session: OSSignpostIntervalState?
    private var stats: SessionStats?
    private var settle: OSSignpostIntervalState?
    private var settleDestination = 0
    private var settleBeganAt = 0.0
    private var restore: OSSignpostIntervalState?
    private var restoreBeganAt = 0.0
    private var restoreColumns = 0
    private var restoreAttempts = 0
    private var restoreWaits: [String: Int] = [:]
    private var restoreResult = "—"
    private var overscrollIn: OSSignpostIntervalState?
    private var overscrollOut: OSSignpostIntervalState?
    private var overscrollBeganAt = 0.0
    private var overscrollDepth = 0.0
    private var crownTurn: OSSignpostIntervalState?
    private var crownTurnBeganAt = 0.0
    private var crownTicks = 0
    private var crownIgnored: [String: Int] = [:]
    private var lastCrownTick: Double?
    private var crownUnfocused: OSSignpostIntervalState?
    private var crownUnfocusedAt = 0.0
    private var crownHostFocused = true
    private var scroll: OSSignpostIntervalState?
    private var scrollBeganAt = 0.0
    private var scrollTouched = false
    private var scrollDistance = 0.0
    private var scrollUpdates = 0
    private var lastScrollUpdate: Double?
    private var scrollMaxGapMS = 0.0
    private var scrollHitches = 0

    /// Main-thread work while the grid scrolls, reported in its console line.
    private struct ScrollWork {
        var prefCalls = 0
        var prefMS = 0.0
        var prefMaxMS = 0.0
        var tilesEntered = 0
        var tileImages = 0
        var galleryBodies = 0
        var focusLosses = 0
        var probes = 0
        var lastProbe: Double?
        var stalls = 0
        var stalledMS = 0.0
        var stallMaxMS = 0.0
    }
    private var scrollWork = ScrollWork()
    /// Fires every 1/60 s on the main run loop while the grid scrolls; a late firing
    /// means the main thread was busy for that long.
    private var stallProbe: Timer?

    private func columns(_ position: Double) -> String {
        if position < -0.001 { return "7×7" }
        if position > 2.001 { return ">1:1" }
        switch position {
        case ..<0.5: return "5c"
        case ..<1.5: return "3c"
        default: return "1c"
        }
    }

    private func ms(_ value: Double?) -> String {
        value.map { String(format: "%.0f", $0) } ?? "—"
    }

    // MARK: Zoom session

    func zoomBegan(base: Int, images: Int) {
        endSession(reason: "replaced", landed: nil)
        stats = SessionStats(began: now, base: base)
        _ = GallerySignposts.thumbStats.take()
        session = signposter.beginInterval("Zoom transition", id: .exclusive,
            "from \(base)c, \(images) images")
    }

    func zoomEnded(landed: Int?) {
        endSession(reason: nil, landed: landed)
    }

    private func endSession(reason: String?, landed: Int?) {
        if let settle { signposter.endInterval("Settle", settle, "session ended"); self.settle = nil }
        if let restore { signposter.endInterval("Restore", restore, "session ended"); self.restore = nil }
        zoomPosition(0)
        guard let session, let stats else { return }
        let path = "\(stats.base)c→" + (landed.map { "\($0)c" } ?? reason ?? "cancelled")
        signposter.endInterval("Zoom transition", session, "\(path, privacy: .public)")
        self.session = nil
        self.stats = nil
        guard logs else { return }
        let total = (now - stats.began) * 1000
        let trigger = stats.crownTicks > 0 ? "crown" : "tap"
        let crown = stats.crownTicks > 0
            ? "turn \(ms(stats.crownTurnMS)) idle-wait \(ms(stats.idleWaitMS)) | " : ""
        let settles = "settle \(stats.settles)×" + (stats.interruptions > 0 ? " (\(stats.interruptions) interrupted)" : "")
            + " plan \(ms(stats.settlePlanMS)) real \(ms(stats.settleRealMS))"
        let restore = "restore \(ms(stats.restoreMS)) \(stats.restoreText)"
        let frames = "frames \(stats.frames) max gap \(ms(stats.maxGapMS)) hitches \(stats.hitches) draw max \(ms(stats.maxDrawMS))"
        let overscroll = stats.overscrollMS > 0 ? " | 7×7 \(ms(stats.overscrollMS))" : ""
        let line = "GAL zoom \(path) \(trigger) \(ms(total))ms | \(crown)\(settles) | \(restore) | \(frames)\(overscroll)"
            + " | \(GallerySignposts.takeThumbText()) | \(MemoryHeadroom.summary())"
        log.notice("\(line, privacy: .public)")
    }

    // MARK: Zoom position (overscroll beyond 5 columns or past 1:1)

    func zoomPosition(_ position: Double) {
        if position < 0 {
            if overscrollIn == nil {
                overscrollDepth = 0
                overscrollBeganAt = now
                overscrollIn = signposter.beginInterval("Overscroll 7×7", id: .exclusive)
            }
            overscrollDepth = max(overscrollDepth, -position)
        } else if let overscrollIn {
            let depth = overscrollDepth, held = (now - overscrollBeganAt) * 1000
            signposter.endInterval("Overscroll 7×7", overscrollIn, "depth \(depth, format: .fixed(precision: 3))")
            self.overscrollIn = nil
            stats?.overscrollMS += held
            if logs {
                log.notice("GAL 7×7 held \(held, format: .fixed(precision: 0))ms depth \(depth, format: .fixed(precision: 3))")
            }
        }
        if position > 2 {
            if overscrollOut == nil {
                overscrollDepth = 0
                overscrollBeganAt = now
                overscrollOut = signposter.beginInterval("Overscroll past 1:1", id: .exclusive)
            }
            overscrollDepth = max(overscrollDepth, position - 2)
        } else if let overscrollOut {
            let depth = overscrollDepth, held = (now - overscrollBeganAt) * 1000
            signposter.endInterval("Overscroll past 1:1", overscrollOut, "depth \(depth, format: .fixed(precision: 3))")
            self.overscrollOut = nil
            if logs {
                log.notice("GAL past 1:1 held \(held, format: .fixed(precision: 0))ms depth \(depth, format: .fixed(precision: 3))")
            }
        }
    }

    // MARK: Settle

    func settleBegan(from position: Double, to destination: Int, plannedSeconds: Double) {
        if let settle {
            signposter.endInterval("Settle", settle, "retargeted")
            self.settle = nil
            stats?.interruptions += 1
            stats?.settleRealMS += (now - settleBeganAt) * 1000
        }
        if let restore { signposter.endInterval("Restore", restore, "interrupted by settle"); self.restore = nil }
        settleDestination = destination
        settleBeganAt = now
        let from = columns(position)
        let plannedMS = plannedSeconds * 1000
        stats?.settles += 1
        stats?.settlePlanMS += plannedMS
        settle = signposter.beginInterval("Settle", id: .exclusive,
            "\(from, privacy: .public)→\(destination)c pos \(position, format: .fixed(precision: 2)) plan \(plannedMS, format: .fixed(precision: 0))ms")
    }

    func settleInterrupted(at position: Double) {
        guard let settle else { return }
        signposter.endInterval("Settle", settle,
            "interrupted at pos \(position, format: .fixed(precision: 2))")
        self.settle = nil
        stats?.interruptions += 1
        stats?.settleRealMS += (now - settleBeganAt) * 1000
    }

    func settleLanded() {
        guard let settle else { return }
        let destination = settleDestination
        signposter.endInterval("Settle", settle, "landed \(destination)c")
        self.settle = nil
        stats?.settleRealMS += (now - settleBeganAt) * 1000
    }

    // MARK: Restore (hand-back to the native grid or pager)

    func restoreBegan(columns: Int, shortcut: Bool) {
        if let restore { signposter.endInterval("Restore", restore, "replaced") }
        restoreAttempts = 0
        restoreWaits = [:]
        restoreResult = shortcut ? "shortcut" : "—"
        restoreBeganAt = now
        restoreColumns = columns
        let note = shortcut ? " (original grid kept)" : ""
        restore = signposter.beginInterval("Restore", id: .exclusive, "\(columns)c\(note, privacy: .public)")
    }

    func restoreAttempt() { restoreAttempts += 1 }

    /// Why one restore attempt did not finish: frame, size, offset or images.
    func restoreWaited(for reason: String) { restoreWaits[reason, default: 0] += 1 }

    func restoreFinished(_ result: String) { restoreResult = result }

    func restoreInterrupted() {
        guard let restore else { return }
        let attempts = restoreAttempts
        signposter.endInterval("Restore", restore, "interrupted after \(attempts) tries")
        self.restore = nil
    }

    func handOff() {
        guard let restore else { return }
        let joined = restoreWaits.sorted { $0.key < $1.key }.map { "\($0.key) \($0.value)" }.joined(separator: ", ")
        let waits = joined.isEmpty ? "none" : joined
        let result = restoreResult
        let attempts = restoreAttempts
        signposter.endInterval("Restore", restore,
            "\(result, privacy: .public), \(attempts) tries; waits: \(waits, privacy: .public)")
        self.restore = nil
        stats?.restoreMS = (now - restoreBeganAt) * 1000
        stats?.restoreText = "\(restoreColumns)c \(result) \(attempts) tries (waits: \(waits))"
    }

    // MARK: Zoom overlay frames

    /// One frame drawn by the zoom overlay, `began` and `ended` in system uptime seconds.
    func zoomFrame(began: Double, ended: Double) {
        guard logs, var frameStats = stats else { return }
        frameStats.frames += 1
        frameStats.maxDrawMS = max(frameStats.maxDrawMS, (ended - began) * 1000)
        if let last = frameStats.lastFrame {
            let gap = (began - last) * 1000
            frameStats.maxGapMS = max(frameStats.maxGapMS, gap)
            if gap > GallerySignposts.hitchMS { frameStats.hitches += 1 }
        }
        frameStats.lastFrame = began
        stats = frameStats
    }

    // MARK: Crown

    /// One Crown value delivered to the gallery's host. `route`: grid, photo, or ignored:<reason>.
    func crownTick(position: Double, route: String) {
        if crownTurn == nil {
            crownTicks = 0
            crownIgnored = [:]
            crownTurnBeganAt = now
            let from = columns(position)
            crownTurn = signposter.beginInterval("Crown turn", id: .exclusive,
                "\(route, privacy: .public) from \(from, privacy: .public)")
        }
        crownTicks += 1
        if route.hasPrefix("ignored") { crownIgnored[route, default: 0] += 1 }
        if route == "grid" { stats?.crownTicks += 1 }
        lastCrownTick = now
        signposter.emitEvent("Crown tick",
            "\(route, privacy: .public) pos \(position, format: .fixed(precision: 3))")
    }

    func crownIdle(position: Double) {
        let wait = lastCrownTick.map { (now - $0) * 1000 } ?? -1
        signposter.emitEvent("Crown idle",
            "\(wait, format: .fixed(precision: 0))ms after last tick, pos \(position, format: .fixed(precision: 3))")
        guard let crownTurn else { return }
        let ignoredTotal = crownIgnored.values.reduce(0, +)
        let ticks = crownTicks, at = columns(position)
        signposter.endInterval("Crown turn", crownTurn,
            "\(ticks) ticks, \(ignoredTotal) ignored, idle after \(wait, format: .fixed(precision: 0))ms, at \(at, privacy: .public)")
        self.crownTurn = nil
        let turnMS = (now - crownTurnBeganAt) * 1000
        if stats != nil, stats?.crownTurnMS == nil {
            stats?.crownTurnMS = turnMS
            stats?.idleWaitMS = wait
        }
        if logs, ignoredTotal > 0 {
            let reasons = crownIgnored.sorted { $0.key < $1.key }.map { "\($0.key) \($0.value)" }.joined(separator: ", ")
            log.notice("GAL crown ignored \(ignoredTotal) of \(ticks) ticks: \(reasons, privacy: .public)")
        }
    }

    func crownFocus(_ focused: Bool) {
        crownHostFocused = focused
        if !focused, crownUnfocused == nil {
            crownUnfocusedAt = now
            crownUnfocused = signposter.beginInterval("Crown unfocused", id: .exclusive)
        } else if focused, let crownUnfocused {
            signposter.endInterval("Crown unfocused", crownUnfocused)
            self.crownUnfocused = nil
            if scroll != nil { scrollWork.focusLosses += 1 }
            if logs, scroll == nil {
                let lost = (now - crownUnfocusedAt) * 1000
                log.notice("GAL crown unfocused \(lost, format: .fixed(precision: 0))ms")
            }
        }
    }

    func crownRefocused() {
        signposter.emitEvent("Crown refocus")
    }

    // MARK: Grid scroll (`GalleryScroller`)

    func scrollPhase(idle: Bool, finger: Bool, label: String) {
        if !idle, scroll == nil {
            scrollTouched = false
            scrollDistance = 0
            scrollUpdates = 0
            lastScrollUpdate = nil
            scrollMaxGapMS = 0
            scrollHitches = 0
            scrollBeganAt = now
            scrollWork = ScrollWork()
            _ = GallerySignposts.thumbStats.take()
            if logs { startStallProbe() }
            let host = crownHostFocused ? "focused" : "unfocused"
            scroll = signposter.beginInterval("Grid scroll", id: .exclusive,
                "\(label, privacy: .public), Crown host \(host, privacy: .public)")
        }
        if finger { scrollTouched = true }
        guard idle, let scroll else { return }
        let source = scrollTouched ? "finger" : "NO FINGER"
        let distance = scrollDistance, tickAge = crownTickAge
        signposter.endInterval("Grid scroll", scroll,
            "\(source, privacy: .public) \(distance, format: .fixed(precision: 0))pt")
        if !scrollTouched, distance > 0.5 {
            signposter.emitEvent("Crown scrolled grid",
                "\(distance, format: .fixed(precision: 0))pt, last Crown tick \(tickAge, format: .fixed(precision: 0))ms ago")
        }
        self.scroll = nil
        stallProbe?.invalidate()
        stallProbe = nil
        guard logs, distance > 0.5 else { return }
        let duration = (now - scrollBeganAt) * 1000
        let updates = scrollUpdates, maxGap = scrollMaxGapMS, hitches = scrollHitches
        let crownNote = scrollTouched ? "" : " — Crown scrolled the grid? last tick \(ms(tickAge))ms ago"
        log.notice("GAL scroll \(source, privacy: .public) \(distance, format: .fixed(precision: 0))pt \(duration, format: .fixed(precision: 0))ms, updates \(updates), max gap \(maxGap, format: .fixed(precision: 0))ms, hitches \(hitches)\(crownNote, privacy: .public)")
        let work = scrollWork
        let mainLine = "GAL scroll main: stalls \(work.stalls) of \(work.probes) probes, stalled \(ms(work.stalledMS))ms, max \(ms(work.stallMaxMS))ms"
            + " | frames pref \(work.prefCalls)× total \(ms(work.prefMS))ms max \(String(format: "%.1f", work.prefMaxMS))ms"
            + " | tiles +\(work.tilesEntered), images \(work.tileImages) | gallery bodies \(work.galleryBodies) | Crown focus lost \(work.focusLosses)"
            + " | \(GallerySignposts.takeThumbText()) | \(MemoryHeadroom.summary())"
        log.notice("\(mainLine, privacy: .public)")
    }

    private func startStallProbe() {
        stallProbe?.invalidate()
        let probe = Timer(timeInterval: 1.0 / 60, repeats: true) { _ in
            MainActor.assumeIsolated { GallerySignpostTracker.shared.stallProbeFired() }
        }
        RunLoop.main.add(probe, forMode: .common)
        stallProbe = probe
    }

    private func stallProbeFired() {
        let time = now
        if let last = scrollWork.lastProbe {
            let gap = (time - last) * 1000
            if gap > GallerySignposts.hitchMS {
                scrollWork.stalls += 1
                scrollWork.stalledMS += gap - 1000.0 / 60
            }
            scrollWork.stallMaxMS = max(scrollWork.stallMaxMS, gap)
        }
        scrollWork.lastProbe = time
        scrollWork.probes += 1
    }

    // MARK: Main-thread work reported while the grid scrolls

    /// One `GalleryThumbnailFramesKey` handler run, in milliseconds.
    func gridFramesReported(ms: Double) {
        guard scroll != nil else { return }
        scrollWork.prefCalls += 1
        scrollWork.prefMS += ms
        scrollWork.prefMaxMS = max(scrollWork.prefMaxMS, ms)
    }

    /// Tiles that started building because they entered the prefetch margin.
    func tilesEntered(_ count: Int) {
        guard scroll != nil, count > 0 else { return }
        scrollWork.tilesEntered += count
    }

    /// A grid tile received its decoded thumbnail on the main actor.
    func tileImageArrived() {
        guard scroll != nil else { return }
        scrollWork.tileImages += 1
    }

    /// `SavedDrawingsView.body` ran.
    func galleryBody() {
        guard scroll != nil else { return }
        scrollWork.galleryBodies += 1
    }

    func scrollMoved(by delta: Double) {
        guard abs(delta) > 0.01 else { return }
        if scroll != nil {
            scrollDistance += abs(delta)
            let time = now
            if let last = lastScrollUpdate {
                let gap = (time - last) * 1000
                scrollMaxGapMS = max(scrollMaxGapMS, gap)
                if gap > GallerySignposts.hitchMS { scrollHitches += 1 }
            }
            lastScrollUpdate = time
            scrollUpdates += 1
        } else {
            // Restores and taps scroll programmatically; the event says which was running.
            let context = restore != nil ? "restore" : session != nil ? "zoom" : "no zoom"
            let tickAge = crownTickAge
            signposter.emitEvent("Grid moved while idle",
                "\(delta, format: .fixed(precision: 1))pt during \(context, privacy: .public), last Crown tick \(tickAge, format: .fixed(precision: 0))ms ago")
            if logs, context == "no zoom" {
                log.notice("GAL grid moved while idle \(delta, format: .fixed(precision: 1))pt, last Crown tick \(tickAge, format: .fixed(precision: 0))ms ago")
            }
        }
    }

    private var crownTickAge: Double { lastCrownTick.map { (now - $0) * 1000 } ?? -1 }

    private var lastScrollOffset: Double?

    /// The gallery placed the grid itself (`GalleryScrollModel.scroll(to:)`: centering on a
    /// page, a restore): not a move to report.
    func scrollJumped(to offset: Double) {
        lastScrollOffset = offset
    }

    /// The scroller drew the grid at `offset` (once per frame of a drag or inertia).
    func scrollFrame(offset: Double) {
        defer { lastScrollOffset = offset }
        guard let last = lastScrollOffset else { return }
        scrollMoved(by: offset - last)
    }
}
