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
/// Console lines (`GAL …`), all about the zoom's settling ("доводка")
/// - zoom: one per session: Crown turns, idle waits, settles, restore, frames drawn while a
///   settle ran (largest gap, gaps over 25 ms, slowest draw), time in 7×7, pans, thumbnails
///   (disk cache vs PNG) and memory (`MemoryHeadroom`).
/// - trace: the same session as timed events (+ms from its start), a few per line:
///   target choice, Crown turns and idles, 7×7 in/out, settles, pans, commit, restore,
///   hand-off. `⚠︎` marks what the two open bugs look like:
///   - `⚠︎NOT CENTER`: the zoom started on a tile that is not the one nearest the screen's
///     center (a stale focus, e.g. the one a restore left behind);
///   - `⚠︎PANNED`: a Crown turn resumed a session whose grid a finger had moved, so the
///     zoom scales around the old point shifted by the pan;
///   - `⚠︎FOCUS OFFSCREEN`: the hand-off left a focus outside the screen (after a pan the
///     focus is recomputed from the center, as after a scroll);
///   - `⚠︎LINGER`: 7×7 stayed on screen long after the last Crown tick;
///   - `⚠︎CROWN JUMP`: one Crown step over 1.5 (the Crown's value out of step with the
///     gallery's), which zooms straight to 7×7 by itself;
///   - `⚠︎GRID SHIFT`: after a shortcut restore (original grid kept) the start tile is not
///     where the zoom drew it: a jump at the hand-off, and the next zoom's point moves.
///   `begin` also tells whether the grid was still scrolling and how old the captured tile
///   frames were (frames are reported only when the grid moves: old means at rest).
/// - 7×7: each stay beyond 5 columns, with what kept it there after the last Crown tick
///   (the Crown's idle callback, the settle) and the Crown's steps and velocity meanwhile:
///   shrinking outward steps at the deepest point look like inertia, not a finger.
/// - scroll: each `GalleryScroller` movement with finger or NO FINGER, distance, updates and
///   gaps between drawn positions; scroll main: main-thread stalls (a 60 Hz probe firing
///   late), the tile-frames handler, tiles that entered the load margin, thumbnails arrived,
///   gallery body runs, Crown focus losses, Crown ticks and zooms started during the scroll.
/// - crown unfocused (outside scrolls), grid moved while idle.
/// - memory warning / critical (`GalleryImageCache`).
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
        return GalleryDecodeSignpost(state: state)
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

    func end() {
        GallerySignposts.signposter.endInterval("Decode", state)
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

    /// A 7×7 stay this long after the last Crown tick is flagged `⚠︎LINGER`.
    private static let lingerMS = 500.0
    /// Trace events per console line (long lines get cut in the console).
    private static let traceLineEvents = 6
    private static let traceLimit = 60

    /// Phases of one zoom session, reported in its console lines.
    private struct SessionStats {
        var began: Double
        var base: Int
        var crownTicks = 0
        var turns = 0
        var turnMS = 0.0
        var idleWaitMaxMS: Double?
        var settles = 0
        var interruptions = 0
        var settlePlanMS = 0.0
        var settleRealMS = 0.0
        var restoreMS: Double?
        var restoreText = "—"
        var settleFrames = 0
        var lastSettleFrame: Double?
        var maxGapMS = 0.0
        var hitches = 0
        var maxDrawMS = 0.0
        var overscrollMS = 0.0
        var pans = 0
        var flags: Set<String> = []
        var trace: [String] = []
        var droppedEvents = 0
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
    private var overscrollPans = 0
    private var crownTurn: OSSignpostIntervalState?
    private var crownTurnBeganAt = 0.0
    private var crownTicks = 0
    private var crownIgnored: [String: Int] = [:]
    private var lastCrownTick: Double?
    private var lastCrownIdle: Double?
    private var lastCrownVelocity = 0.0
    private var panBeganAt = 0.0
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
        var crownTicks = 0
        var zoomsStarted = 0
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

    /// The tile the session started on and its center then, for the hand-off's shift check.
    private(set) var zoomTargetIndex: Int?
    private var zoomTargetMidY: Double?

    /// Crown input while 7×7 is on screen: finger or the Crown's own inertia?
    private struct OverscrollCrown {
        var deltas: [Double] = []
        var velocities: [Double] = []
        var outward = 0
        var inward = 0
        var depthMaxAt = 0.0
        var ticksAfterDepthMax = 0
    }
    private var overscrollCrown = OverscrollCrown()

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
        value.map { "\(Int($0.rounded()))" } ?? "—"
    }

    private func pos(_ value: Double) -> String {
        "\((value * 100).rounded() / 100)"
    }

    /// One timed event of the running session's trace.
    private func event(_ text: String) {
        guard logs, let began = stats?.began else { return }
        guard (stats?.trace.count ?? 0) < Self.traceLimit else { stats?.droppedEvents += 1; return }
        stats?.trace.append("+\(ms((now - began) * 1000)) \(text)")
    }

    private func flag(_ name: String) { stats?.flags.insert(name) }

    /// A free-form event from the view (taps and Back during a zoom).
    func note(_ text: String) { event(text) }

    // MARK: Zoom session

    func zoomBegan(base: Int, images: Int) {
        endSession(reason: "replaced", landed: nil)
        if scroll != nil { scrollWork.zoomsStarted += 1 }
        stats = SessionStats(began: now, base: base)
        _ = GallerySignposts.thumbStats.take()
        session = signposter.beginInterval("Zoom transition", id: .exclusive,
            "from \(base)c, \(images) images")
    }

    /// The tile the zoom starts on and how it was chosen, against the tile nearest the
    /// screen's center. `source`: selected, focus:<how the focus was set>, other.
    func zoomTarget(index: Int, source: String, frame: CGRect, viewportHeight: CGFloat,
                    nearestIndex: Int?, focal: String, scroll: String) {
        guard logs, stats != nil else { return }
        zoomTargetIndex = index
        zoomTargetMidY = stats?.base == 1 || frame == .zero ? nil : Double(frame.midY)
        let centerY = viewportHeight / 2
        var text = "begin \(stats?.base ?? 0)c on #\(index) via \(source)"
        if stats?.base == 1 {
            // The photo screen: the zoom starts from the fitted photo, not a tile.
        } else if frame == .zero {
            text += " ⚠︎NO FRAME (tile not laid out: zoom anchors at the top-left)"
            flag("NO FRAME")
        } else {
            text += ", tile midY \(ms(Double(frame.midY))) vs center \(ms(Double(centerY)))"
                + " (off \(ms(Double(frame.midY - centerY))))"
        }
        if let nearestIndex, nearestIndex != index, stats?.base != 1 {
            text += " ⚠︎NOT CENTER: nearest #\(nearestIndex)"
            flag("NOT CENTER")
        }
        event(text + ", \(focal), \(scroll)")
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
        zoomTargetIndex = nil
        zoomTargetMidY = nil
        guard logs else { return }
        let total = (now - stats.began) * 1000
        let trigger = stats.crownTicks > 0 ? "crown" : "tap"
        let crown = stats.crownTicks > 0
            ? "turns \(stats.turns) \(ms(stats.turnMS))ms, idle-wait max \(ms(stats.idleWaitMaxMS)) | " : ""
        let settles = "settle \(stats.settles)×" + (stats.interruptions > 0 ? " (\(stats.interruptions) interrupted)" : "")
            + " plan \(ms(stats.settlePlanMS)) real \(ms(stats.settleRealMS))"
        let restore = "restore \(ms(stats.restoreMS)) \(stats.restoreText)"
        let frames = "settle frames \(stats.settleFrames) max gap \(ms(stats.maxGapMS)) hitches \(stats.hitches) draw max \(ms(stats.maxDrawMS))"
        let overscroll = stats.overscrollMS > 0 ? " | 7×7 \(ms(stats.overscrollMS))" : ""
        let pans = stats.pans > 0 ? " | pans \(stats.pans)" : ""
        let flags = stats.flags.isEmpty ? "" : " | ⚠︎ " + stats.flags.sorted().joined(separator: ", ")
        let line = "GAL zoom \(path) \(trigger) \(ms(total))ms\(flags) | \(crown)\(settles) | \(restore) | \(frames)\(overscroll)\(pans)"
            + " | \(GallerySignposts.takeThumbText()) | \(MemoryHeadroom.summary())"
        log.notice("\(line, privacy: .public)")
        var trace = stats.trace
        if stats.droppedEvents > 0 { trace.append("… \(stats.droppedEvents) more events dropped") }
        let parts = stride(from: 0, to: trace.count, by: Self.traceLineEvents).map {
            trace[$0..<min(trace.count, $0 + Self.traceLineEvents)].joined(separator: " · ")
        }
        for (number, part) in parts.enumerated() {
            let traceLine = "GAL trace \(path) \(number + 1)/\(parts.count): \(part)"
            log.notice("\(traceLine, privacy: .public)")
        }
    }

    // MARK: Zoom position (overscroll beyond 5 columns or past 1:1)

    func zoomPosition(_ position: Double) {
        if position < 0 {
            if overscrollIn == nil {
                overscrollDepth = 0
                overscrollPans = 0
                overscrollBeganAt = now
                overscrollIn = signposter.beginInterval("Overscroll 7×7", id: .exclusive)
                overscrollCrown = OverscrollCrown()
                overscrollCrown.depthMaxAt = overscrollBeganAt
                event("7×7 in")
            }
            if -position > overscrollDepth + 0.0005 {
                overscrollDepth = -position
                overscrollCrown.depthMaxAt = now
                overscrollCrown.ticksAfterDepthMax = 0
            }
        } else if let overscrollIn {
            let depth = overscrollDepth, held = (now - overscrollBeganAt) * 1000
            signposter.endInterval("Overscroll 7×7", overscrollIn, "depth \(depth, format: .fixed(precision: 3))")
            self.overscrollIn = nil
            stats?.overscrollMS += held
            logOverscrollExit(held: held, depth: depth)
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

    /// What kept 7×7 on screen after the last Crown tick: the wait for the Crown's idle
    /// callback, the gap from idle to the settle, and the settle itself.
    private func logOverscrollExit(held: Double, depth: Double) {
        guard logs else { return }
        let time = now
        var breakdown = "no Crown tick"
        var linger = 0.0
        if let tick = lastCrownTick, tick >= overscrollBeganAt - 0.001 {
            linger = (time - tick) * 1000
            var parts: [String] = []
            if let idle = lastCrownIdle, idle >= tick {
                parts.append("idle-wait \(ms((idle - tick) * 1000))")
                if settleBeganAt >= idle {
                    parts.append("idle→settle \(ms((settleBeganAt - idle) * 1000))")
                    parts.append("settle \(ms((time - settleBeganAt) * 1000))")
                } else {
                    parts.append("no settle after idle")
                }
            } else if settleBeganAt >= tick {
                parts.append("settle without Crown idle after \(ms((settleBeganAt - tick) * 1000))")
                parts.append("settle \(ms((time - settleBeganAt) * 1000))")
            } else {
                parts.append("no Crown idle, no settle")
            }
            breakdown = "last tick→out \(ms(linger)): " + parts.joined(separator: ", ")
        }
        let lingers = linger > Self.lingerMS
        if lingers { flag("LINGER") }
        let pans = overscrollPans > 0 ? ", pans \(overscrollPans)" : ""
        let mark = lingers ? " ⚠︎LINGER" : ""
        event("7×7 out held \(ms(held))\(mark)")
        let line = "GAL 7×7 held \(ms(held))ms depth \(pos(depth))\(mark) | \(breakdown)\(pans) | \(overscrollCrownText(time: time))"
        log.notice("\(line, privacy: .public)")
    }

    /// Smooth, shrinking outward steps after the deepest point look like the Crown's inertia
    /// (the finger already off); uneven or reversing steps look like a finger still turning.
    private func overscrollCrownText(time: Double) -> String {
        let crown = overscrollCrown
        guard !crown.deltas.isEmpty else { return "crown in 7×7: no ticks" }
        func r(_ value: Double) -> String { "\((value * 1000).rounded() / 1000)" }
        func average(_ values: ArraySlice<Double>) -> Double {
            values.isEmpty ? 0 : values.reduce(0) { $0 + abs($1) } / Double(values.count)
        }
        let deltas = crown.deltas, velocities = crown.velocities
        let steps = "|Δ| first5 \(r(average(deltas.prefix(5)))) last5 \(r(average(deltas.suffix(5))))"
            + " max \(r(deltas.map(abs).max() ?? 0))"
        let speed = velocities.isEmpty ? "" : ", velocity first \(r(velocities.first ?? 0))"
            + " last \(r(velocities.last ?? 0)) max \(r(velocities.map(abs).max() ?? 0))"
        let deepest = "depth max at +\(ms((crown.depthMaxAt - overscrollBeganAt) * 1000)),"
            + " then \(crown.ticksAfterDepthMax) ticks over \(ms((time - crown.depthMaxAt) * 1000))ms"
        return "crown in 7×7: \(deltas.count) ticks (out \(crown.outward), in \(crown.inward)), \(steps)\(speed), \(deepest)"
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
        stats?.lastSettleFrame = nil
        let from = columns(position)
        let plannedMS = plannedSeconds * 1000
        stats?.settles += 1
        stats?.settlePlanMS += plannedMS
        settle = signposter.beginInterval("Settle", id: .exclusive,
            "\(from, privacy: .public)→\(destination)c pos \(position, format: .fixed(precision: 2)) plan \(plannedMS, format: .fixed(precision: 0))ms")
        event("settle \(from)→\(destination)c pos \(pos(position)) plan \(ms(plannedMS))")
    }

    func settleInterrupted(at position: Double) {
        guard let settle else { return }
        signposter.endInterval("Settle", settle,
            "interrupted at pos \(position, format: .fixed(precision: 2))")
        self.settle = nil
        stats?.interruptions += 1
        stats?.settleRealMS += (now - settleBeganAt) * 1000
        event("settle interrupted pos \(pos(position))")
    }

    func settleLanded() {
        guard let settle else { return }
        let destination = settleDestination
        signposter.endInterval("Settle", settle, "landed \(destination)c")
        self.settle = nil
        let real = (now - settleBeganAt) * 1000
        stats?.settleRealMS += real
        event("landed \(destination)c real \(ms(real))")
    }

    // MARK: Pan (a finger moving the zoomed grid)

    /// `state`: what the zoom was doing when the finger came down.
    func panBegan(position: Double, state: String, offsetY: Double) {
        panBeganAt = now
        stats?.pans += 1
        if overscrollIn != nil { overscrollPans += 1 }
        event("pan start at \(columns(position)) pos \(pos(position)) during \(state), offY \(ms(offsetY))")
    }

    func panEnded(offsetY: Double, moved: Double) {
        event("pan end offY \(ms(offsetY)) (moved \(ms(moved)) in \(ms((now - panBeganAt) * 1000))ms)")
    }

    // MARK: Commit (the settled zoom picks where the native grid lands)

    func commit(columns: Int, targetIndex: Int?, zoomIndex: Int, offsetY: Double, shortcut: Bool, viewportTop: Double) {
        let target = targetIndex.map { "#\($0)" } ?? "?"
        let moved = targetIndex.map { $0 != zoomIndex } ?? false
        let how = shortcut ? "original grid kept" : "row of \(target) at y \(ms(viewportTop))"
        event("commit \(columns)c \(how), zoom target #\(zoomIndex)\(moved ? " (row starts at \(target))" : ""), offY \(ms(offsetY))")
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
        event("restore \(columns)c\(note)")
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
        event("restore interrupted after \(attempts) tries")
    }

    /// The native grid or pager took over. `focusIndex`: the tile the next zoom will start
    /// on; `centerIndex`: the tile nearest the screen's center in the restored grid.
    /// `targetFrame`: the session's start tile in the native grid now. After a shortcut
    /// restore (original grid kept) it must sit where the zoom captured it; any shift is
    /// the jump seen at the hand-off and moves the next zoom's point.
    func handOff(focusIndex: Int?, focusSource: String = "", focusOnScreen: Bool? = nil,
                 centerIndex: Int?, columns: Int, targetFrame: CGRect? = nil) {
        let focus = focusIndex.map { "#\($0)" } ?? "none"
        var text = "hand-off focus \(focus)" + (focusSource.isEmpty ? "" : " (\(focusSource))")
        if focusOnScreen == false {
            text += " ⚠︎FOCUS OFFSCREEN"
            flag("FOCUS OFFSCREEN")
        }
        if restoreResult == "shortcut", let captured = zoomTargetMidY {
            if let targetFrame {
                let shift = Double(targetFrame.midY) - captured
                if abs(shift) >= 1 {
                    text += " ⚠︎GRID SHIFT \(ms(shift))pt (zoom drew #\(zoomTargetIndex ?? -1) at y \(ms(captured)), grid has it at \(ms(Double(targetFrame.midY))))"
                    flag("GRID SHIFT")
                } else {
                    text += ", grid in place"
                }
            } else {
                text += ", start tile has no frame"
            }
        }
        if columns != 1, let centerIndex {
            text += centerIndex == focusIndex ? " = center" : ", center #\(centerIndex)"
        }
        guard let restore else { event(text); return }
        let joined = restoreWaits.sorted { $0.key < $1.key }.map { "\($0.key) \($0.value)" }.joined(separator: ", ")
        let waits = joined.isEmpty ? "none" : joined
        let result = restoreResult
        let attempts = restoreAttempts
        signposter.endInterval("Restore", restore,
            "\(result, privacy: .public), \(attempts) tries; waits: \(waits, privacy: .public)")
        self.restore = nil
        let restoreMS = (now - restoreBeganAt) * 1000
        stats?.restoreMS = restoreMS
        stats?.restoreText = "\(restoreColumns)c \(result) \(attempts) tries (waits: \(waits))"
        event(text + " after restore \(ms(restoreMS))")
    }

    // MARK: Zoom overlay frames

    /// One frame drawn by the zoom overlay, `began` and `ended` in system uptime seconds.
    /// Only frames of a running settle count: between Crown ticks the overlay draws nothing.
    func zoomFrame(began: Double, ended: Double) {
        guard logs, settle != nil, var frameStats = stats else { return }
        frameStats.settleFrames += 1
        frameStats.maxDrawMS = max(frameStats.maxDrawMS, (ended - began) * 1000)
        if let last = frameStats.lastSettleFrame {
            let gap = (began - last) * 1000
            frameStats.maxGapMS = max(frameStats.maxGapMS, gap)
            if gap > GallerySignposts.hitchMS { frameStats.hitches += 1 }
        }
        frameStats.lastSettleFrame = began
        stats = frameStats
    }

    // MARK: Crown

    /// One Crown value delivered to the gallery's host. `route`: grid, photo, or ignored:<reason>.
    /// `focal`: where the zoom scales around on screen, for the first tick of a turn.
    func crownTick(position: Double, route: String, delta: Double = 0,
                   focal: @autoclosure () -> String? = nil, panned: Bool = false) {
        if crownTurn == nil {
            crownTicks = 0
            crownIgnored = [:]
            crownTurnBeganAt = now
            let from = columns(position)
            crownTurn = signposter.beginInterval("Crown turn", id: .exclusive,
                "\(route, privacy: .public) from \(from, privacy: .public)")
            if route == "grid" {
                var text = "crown turn from \(from) pos \(pos(position))"
                if logs, let focal = focal() { text += ", \(focal)" }
                if panned {
                    text += " ⚠︎PANNED"
                    flag("PANNED")
                }
                event(text)
            }
        }
        crownTicks += 1
        if scroll != nil { scrollWork.crownTicks += 1 }
        // A real turn moves at most ~1.2 per step; more is the Crown's value out of step
        // with the gallery's (`crownPosition` reset while the Crown still moved).
        if route == "grid", abs(delta) > 1.5 {
            flag("CROWN JUMP")
            event("⚠︎CROWN JUMP Δ \((delta * 1000).rounded() / 1000)")
        }
        if overscrollIn != nil, route == "grid", logs, overscrollCrown.deltas.count < 400 {
            overscrollCrown.deltas.append(delta)
            overscrollCrown.velocities.append(lastCrownVelocity)
            if delta < 0 { overscrollCrown.outward += 1 } else if delta > 0 { overscrollCrown.inward += 1 }
            overscrollCrown.ticksAfterDepthMax += 1
        }
        if route.hasPrefix("ignored") { crownIgnored[route, default: 0] += 1 }
        if route == "grid" { stats?.crownTicks += 1 }
        lastCrownTick = now
        signposter.emitEvent("Crown tick",
            "\(route, privacy: .public) pos \(position, format: .fixed(precision: 3))")
    }

    /// The Crown's own velocity from its change event (`DigitalCrownEvent.velocity`).
    func crownVelocity(_ velocity: Double) { lastCrownVelocity = velocity }

    func crownIdle(position: Double) {
        let time = now
        let wait = lastCrownTick.map { (time - $0) * 1000 } ?? -1
        lastCrownIdle = time
        signposter.emitEvent("Crown idle",
            "\(wait, format: .fixed(precision: 0))ms after last tick, pos \(position, format: .fixed(precision: 3))")
        guard let crownTurn else { return }
        let ignoredTotal = crownIgnored.values.reduce(0, +)
        let ticks = crownTicks, at = columns(position)
        signposter.endInterval("Crown turn", crownTurn,
            "\(ticks) ticks, \(ignoredTotal) ignored, idle after \(wait, format: .fixed(precision: 0))ms, at \(at, privacy: .public)")
        self.crownTurn = nil
        if var turnStats = stats {
            turnStats.turns += 1
            turnStats.turnMS += (time - crownTurnBeganAt) * 1000
            turnStats.idleWaitMaxMS = max(turnStats.idleWaitMaxMS ?? 0, wait)
            stats = turnStats
            event("crown idle \(ticks) ticks, wait \(ms(wait)) at \(at) pos \(pos(position))"
                + (ignoredTotal > 0 ? ", \(ignoredTotal) ignored" : ""))
        }
    }

    // MARK: Crown focus and grid scroll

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
            + " | Crown ticks \(work.crownTicks), zooms started \(work.zoomsStarted)"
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
