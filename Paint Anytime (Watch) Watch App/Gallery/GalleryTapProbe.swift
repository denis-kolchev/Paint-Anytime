import os
import SwiftUI

/// Console probe for tap zooms that fall behind quick taps (2026-12-14).
///
/// Records one burst of taps: from a tap while nothing is recording until the zoom is gone,
/// no tap waits in the queue, and 0.6 s passed since the last event. Prints `GAL tap …`
/// lines (filter the console by `GAL tap`): a summary, then the burst as timed events
/// (+ms from its first tap), a few per line.
///
/// What a tap can run into, and how the trace shows it:
/// - the grid's scroller: `tap#N grid` with how long the finger was down and how late the
///   gesture's end reached the handler (`late`); a touch that stopped the grid's inertia
///   is not a tap (`⚠︎TOUCH EATEN`);
/// - the zoom overlay (a zoom settles or restores): `tap#N overlay` with the zoom's phase;
///   the tap waits for the hand-off (`queued`), or is dropped (`ignored→1c`, `miss`);
///   a newer tap replaces a waiting one (`⚠︎REPLACED`), Back clears it (`⚠︎CLEARED`);
/// - its zoom: the synchronous start in the tap's update (`start sync`), the settle
///   (plan), the first overlay frame (`tap→frame`), landing (real vs plan), restore and
///   hand-off, then the waiting tap's replay (`replay tap#N waited`);
/// - the haptic click (`click … took`), which runs on the main thread;
/// - the main thread: a 60 Hz timer firing late (`stall`, `⚠︎STALL` from 100 ms), and
///   overlay frame gaps over 25 ms during a settle (`gap`);
/// - one main run-loop turn over 50 ms (`⚠︎LONG TURN`, stamped at its start): split into the
///   time before the UIKit/Core Animation commit (touches, gestures, our handlers, timers,
///   main-queue tasks) and the commit itself (SwiftUI's update, layout and drawing), with the
///   view bodies evaluated in that turn (`bodies`) and named work timed by
///   `MenuGalleryTransitionDiagnostics.measure` (`pref`, `vis`, `begin`, `draw`).
@MainActor
final class GalleryTapProbe {
    static let shared = GalleryTapProbe()

    private let log = GallerySignposts.timingLog
    private let logs = GallerySignposts.logsTiming
    private var now: Double { ProcessInfo.processInfo.systemUptime }

    /// The burst ends this long after its last event once the zoom is gone.
    private static let quietAfter = 0.6
    /// A burst longer than this is cut.
    private static let longest = 12.0
    private static let stallMS = 25.0
    private static let bigStallMS = 100.0
    private static let eventLimit = 120
    private static let lineEvents = 5

    private struct Burst {
        let began: Double
        var lastEvent: Double
        var taps = 0
        var results: [String: Int] = [:]
        var events: [String] = []
        var dropped = 0
        var flags: Set<String> = []
        var tapToFrame: [Double] = []
        var queueWaits: [Double] = []
        var settles = 0
        var settlePlanMS = 0.0
        var settleRealMS = 0.0
        var restoreMaxMS = 0.0
        var frameGaps = 0
        var frameGapMaxMS = 0.0
        var clickMaxMS = 0.0
        var startSyncMaxMS = 0.0
        var stalls = 0
        var stallMaxMS = 0.0
        var lastProbe: Double?
        var longTurns = 0
        var longTurnMaxMS = 0.0
        var longTurnMaxText = "—"
    }

    private var burst: Burst?
    private var timer: Timer?
    /// The tap whose handler runs now (`at`: when the tap was made), for the zoom it starts.
    private var handling: (number: Int, tapAt: Double, at: Double)?
    /// The tap waiting in the gallery's queue.
    private var queued: (number: Int, at: Double)?
    /// A tap's zoom that has not drawn its first frame yet.
    private var awaitingFrame: (number: Int, tapAt: Double, settleAt: Double?)?
    private var zoomActive = false
    private var settleAt: Double?
    private var settlePlanMS = 0.0
    private var lastSettleFrame: Double?
    private var restoreAt: Double?
    private var touchDownAt: Date?

    /// The current run-loop turn: its start, the moment before the commit observers, and
    /// what ran in it.
    private var turnStart: Double?
    private var turnPreCommit: Double?
    private var turnCounts: [String: Int] = [:]
    private var turnDurations: [String: (total: Double, count: Int)] = [:]
    private var observers: [CFRunLoopObserver] = []
    private static let longTurnMS = 50.0
    /// Before UIKit's `_beforeCACommitHandler` (1 999 000) and the Core Animation commit (2 000 000).
    private static let preCommitOrder = 1_990_000

    /// Body counters and timers report only while this is true.
    var isRecording: Bool { burst != nil }

    private func ms(_ value: Double) -> String { "\(Int(value.rounded()))" }
    private func pos(_ value: Double) -> String { "\((value * 100).rounded() / 100)" }

    private func event(_ text: String) {
        guard let began = burst?.began else { return }
        burst?.lastEvent = now
        guard (burst?.events.count ?? 0) < Self.eventLimit else { burst?.dropped += 1; return }
        burst?.events.append("+\(ms((now - began) * 1000)) \(text)")
    }

    private func flag(_ name: String) { burst?.flags.insert(name) }

    private func startBurst() {
        guard logs, burst == nil else { return }
        burst = Burst(began: now, lastEvent: now, lastProbe: now)
        startTimer()
        installObservers()
    }

    // MARK: Touches on the grid's scroller

    /// The scroller saw a finger come down (called on every drag change; keeps the first).
    func touchChanged(_ time: Date) {
        guard logs, touchDownAt == nil else { return }
        touchDownAt = time
        // Before the tap: its own turn (handler, then the update it causes) is measured whole.
        installObservers()
    }

    /// The scroller's touch ended. `isTap`: it reports a tap; a still touch that is not a tap
    /// stopped the grid's inertia instead.
    func touchEnded(_ time: Date, moved: CGFloat, isTap: Bool) {
        guard logs else { return }
        let down = touchDownAt
        touchDownAt = nil
        let held = down.map { time.timeIntervalSince($0) * 1000 }
        // The gesture's time counts from boot (system uptime), not from 2001.
        let late = (ProcessInfo.processInfo.systemUptime - time.timeIntervalSinceReferenceDate) * 1000
        let lateText = late >= 0 && late < 10_000 ? ms(late) : "?"
        let details = "held \(held.map { ms($0) } ?? "—") late \(lateText)"
        if isTap {
            pendingTouch = details
        } else if abs(moved) <= GalleryScrollModel.tapSlop {
            startBurst()
            flag("TOUCH EATEN")
            event("⚠︎TOUCH EATEN grid touch stopped inertia, no tap (\(details))")
        }
    }

    /// The scroller was disabled under the finger (a zoom took over).
    func touchCancelled() {
        touchDownAt = nil
    }

    /// The touch details of the tap the scroller is about to report.
    private var pendingTouch: String?

    // MARK: Taps

    /// A tap reached the gallery. `source`: grid or overlay with the zoom's phase.
    func tap(source: String, result: String) {
        guard logs else { return }
        startBurst()
        guard burst != nil else { return }
        burst?.taps += 1
        let number = burst?.taps ?? 0
        burst?.results[result.components(separatedBy: " ").first ?? result, default: 0] += 1
        let touch = source == "grid" ? pendingTouch.map { " (\($0))" } ?? "" : ""
        pendingTouch = nil
        handling = (number, now, now)
        if result == "queued" {
            if let previous = queued {
                flag("REPLACED")
                event("⚠︎REPLACED tap#\(previous.number) waited \(ms((now - previous.at) * 1000)), lost")
            }
            queued = (number, now)
        }
        event("tap#\(number) \(source)\(touch) → \(result)")
    }

    /// The queued tap ran after the hand-off.
    func replayed(result: String) {
        guard let tap = queued else { return }
        queued = nil
        let wait = (now - tap.at) * 1000
        burst?.queueWaits.append(wait)
        handling = (tap.number, tap.at, now)
        if result == "dropped" { flag("DROPPED") }
        event("replay tap#\(tap.number) waited \(ms(wait)) → \(result == "dropped" ? "⚠︎DROPPED" : result)")
    }

    /// The gallery cleared the queued tap without running it.
    func queueCleared(reason: String) {
        guard let tap = queued else { return }
        queued = nil
        flag("CLEARED")
        event("⚠︎CLEARED tap#\(tap.number) by \(reason)")
    }

    func back(result: String) {
        guard logs else { return }
        startBurst()
        handling = nil
        event("back → \(result)")
    }

    /// A tap or its replay started a zoom; `syncMS`: begin, settle and click request in that update.
    func zoomStarted(_ text: String, syncMS: Double) {
        guard burst != nil else { return }
        let startSyncMax = max(burst?.startSyncMaxMS ?? 0, syncMS)
        burst?.startSyncMaxMS = startSyncMax
        if let handling, now - handling.at < 0.05 {
            awaitingFrame = (handling.number, handling.tapAt, settleAt)
            event("tap#\(handling.number) starts \(text), start sync \(ms(syncMS))")
        } else {
            event("starts \(text), start sync \(ms(syncMS))")
        }
        handling = nil
    }

    // MARK: Zoom (forwarded by GallerySignpostTracker)

    func zoomBegan(base: Int) {
        zoomActive = true
        event("zoom from \(base)c")
    }

    func settleBegan(from: String, to destination: Int, position: Double, planMS: Double) {
        guard burst != nil else { return }
        // A settle retargeted before it landed.
        if let running = settleAt {
            burst?.settleRealMS += (now - running) * 1000
            event("settle retargeted after \(ms((now - running) * 1000))")
        }
        settleAt = now
        settlePlanMS = planMS
        lastSettleFrame = nil
        burst?.settles += 1
        burst?.settlePlanMS += planMS
        if awaitingFrame != nil, awaitingFrame?.settleAt == nil { awaitingFrame?.settleAt = now }
        event("settle \(from)→\(destination)c pos \(pos(position)) plan \(ms(planMS))")
    }

    func settleInterrupted(position: Double) {
        guard burst != nil, let settleAt else { return }
        burst?.settleRealMS += (now - settleAt) * 1000
        self.settleAt = nil
        event("settle interrupted pos \(pos(position))")
    }

    func settleLanded(destination: Int) {
        guard burst != nil, let settleAt else { return }
        let real = (now - settleAt) * 1000
        burst?.settleRealMS += real
        self.settleAt = nil
        event("landed \(destination)c real \(ms(real)) (plan \(ms(settlePlanMS)), +\(ms(real - settlePlanMS)))")
    }

    func restoreBegan(columns: Int, shortcut: Bool) {
        guard burst != nil else { return }
        restoreAt = now
        event("restore \(columns)c\(shortcut ? " (grid kept)" : "")")
    }

    func handOff() {
        zoomActive = false
        guard burst != nil else { return }
        let restore = restoreAt.map { (now - $0) * 1000 }
        restoreAt = nil
        if let restore {
            let restoreMax = max(burst?.restoreMaxMS ?? 0, restore)
            burst?.restoreMaxMS = restoreMax
        }
        event("hand-off" + (restore.map { " after restore \(ms($0))" } ?? "")
            + (queued.map { ", tap#\($0.number) waiting" } ?? ""))
    }

    func zoomEnded() {
        zoomActive = false
        settleAt = nil
        restoreAt = nil
        if burst != nil, awaitingFrame != nil {
            event("zoom ended before tap#\(awaitingFrame?.number ?? 0)'s first frame")
        }
        awaitingFrame = nil
    }

    /// One overlay frame, `began` in system uptime seconds.
    func zoomFrame(began: Double) {
        guard burst != nil else { return }
        if let waiting = awaitingFrame {
            awaitingFrame = nil
            let total = (began - waiting.tapAt) * 1000
            burst?.tapToFrame.append(total)
            let afterSettle = waiting.settleAt.map { ", settle→frame \(ms((began - $0) * 1000))" } ?? ""
            if total >= 150 { flag("SLOW FRAME") }
            event("\(total >= 150 ? "⚠︎SLOW FRAME " : "")first frame for tap#\(waiting.number): tap→frame \(ms(total))\(afterSettle)")
        }
        guard settleAt != nil else { lastSettleFrame = nil; return }
        if let last = lastSettleFrame {
            let gap = (began - last) * 1000
            if gap > GallerySignposts.hitchMS {
                burst?.frameGaps += 1
                let frameGapMax = max(burst?.frameGapMaxMS ?? 0, gap)
                burst?.frameGapMaxMS = frameGapMax
                event("gap \(ms(gap))")
            }
        }
        lastSettleFrame = began
    }

    /// The zoom's haptic click: `waitMS` after it was requested, `tookMS` on the main thread.
    func click(after reason: String, waitMS: Double, tookMS: Double) {
        guard burst != nil else { return }
        let clickMax = max(burst?.clickMaxMS ?? 0, tookMS)
        burst?.clickMaxMS = clickMax
        event("click after \(reason) +\(ms(waitMS)), took \(ms(tookMS))")
    }

    // MARK: Run-loop turns

    /// A view body or call (`MenuGalleryTransitionDiagnostics.count`), for this turn's list.
    func count(_ name: String) {
        guard burst != nil else { return }
        turnCounts[name, default: 0] += 1
    }

    /// Named main-actor work (`MenuGalleryTransitionDiagnostics.measure`) in this turn.
    func measure(_ name: String, ms elapsed: Double) {
        guard burst != nil else { return }
        let previous = turnDurations[name] ?? (0, 0)
        turnDurations[name] = (previous.total + elapsed, previous.count + 1)
    }

    private func installObservers() {
        guard logs, observers.isEmpty else { return }
        let loop = CFRunLoopGetMain()
        // A turn starts on waking up, or on a pass that did not sleep.
        let start = CFRunLoopObserverCreateWithHandler(nil,
            CFRunLoopActivity.afterWaiting.rawValue | CFRunLoopActivity.beforeTimers.rawValue,
            true, Int.min) { _, _ in
            MainActor.assumeIsolated { GalleryTapProbe.shared.turnBegan() }
        }
        let preCommit = CFRunLoopObserverCreateWithHandler(nil, CFRunLoopActivity.beforeWaiting.rawValue,
            true, Self.preCommitOrder) { _, _ in
            MainActor.assumeIsolated { GalleryTapProbe.shared.turnBeforeCommit() }
        }
        let end = CFRunLoopObserverCreateWithHandler(nil,
            CFRunLoopActivity.beforeWaiting.rawValue | CFRunLoopActivity.exit.rawValue,
            true, Int.max) { _, _ in
            MainActor.assumeIsolated { GalleryTapProbe.shared.turnEnded() }
        }
        for observer in [start, preCommit, end].compactMap({ $0 }) {
            CFRunLoopAddObserver(loop, observer, .commonModes)
            observers.append(observer)
        }
    }

    /// The observers stay installed (logging builds only): a burst starts inside the tap's
    /// turn, which has to be timed from its start.
    private func clearTurn() {
        turnStart = nil
        turnPreCommit = nil
        turnCounts = [:]
        turnDurations = [:]
    }

    private func turnBegan() {
        // Passes that do not sleep belong to one turn: the screen waits for all of them.
        guard turnStart == nil else { return }
        turnStart = now
        turnPreCommit = nil
    }

    private func turnBeforeCommit() {
        guard turnStart != nil else { return }
        turnPreCommit = now
    }

    private func turnEnded() {
        guard let start = turnStart else { return }
        let end = now
        let total = (end - start) * 1000
        if total >= Self.longTurnMS, burst != nil {
            let before = turnPreCommit.map { ($0 - start) * 1000 }
            let commit = turnPreCommit.map { (end - $0) * 1000 }
            var text = "⚠︎LONG TURN \(ms(total)): before commit \(before.map { ms($0) } ?? "—")"
                + ", commit \(commit.map { ms($0) } ?? "—")"
            let bodies = turnCounts.sorted { $0.key < $1.key }.map { "\($0.key) \($0.value)" }
            if !bodies.isEmpty { text += " | bodies " + bodies.joined(separator: ", ") }
            let work = turnDurations.sorted { $0.key < $1.key }
                .map { "\($0.key) \($0.value.count)×\(ms($0.value.total))" }
            if !work.isEmpty { text += " | timed " + work.joined(separator: ", ") }
            flag("LONG TURN")
            burst?.longTurns += 1
            if total > (burst?.longTurnMaxMS ?? 0) {
                burst?.longTurnMaxMS = total
                burst?.longTurnMaxText = "before commit \(before.map { ms($0) } ?? "—"), commit \(commit.map { ms($0) } ?? "—")"
            }
            if let began = burst?.began, (burst?.events.count ?? 0) < Self.eventLimit {
                burst?.events.append("+\(ms((start - began) * 1000)) \(text)")
            }
        }
        turnStart = nil
        turnPreCommit = nil
        turnCounts = [:]
        turnDurations = [:]
    }

    // MARK: Main-thread stalls and the burst's end

    private func startTimer() {
        timer?.invalidate()
        let probe = Timer(timeInterval: 1.0 / 60, repeats: true) { _ in
            MainActor.assumeIsolated { GalleryTapProbe.shared.timerFired() }
        }
        RunLoop.main.add(probe, forMode: .common)
        timer = probe
    }

    private func timerFired() {
        guard let current = burst else { return }
        let time = now
        if let last = current.lastProbe {
            let gap = (time - last) * 1000
            if gap > Self.stallMS {
                burst?.stalls += 1
                burst?.stallMaxMS = max(current.stallMaxMS, gap)
                if gap >= Self.bigStallMS { flag("STALL") }
                // Stamped at the stall's start: the screen froze from there.
                if current.events.count < Self.eventLimit {
                    burst?.events.append("+\(ms((last - current.began) * 1000)) stall \(ms(gap))")
                }
            }
        }
        burst?.lastProbe = time
        if time - current.began > Self.longest {
            finish(reason: "longer than \(Int(Self.longest)) s")
        } else if !zoomActive, queued == nil, time - current.lastEvent > Self.quietAfter {
            finish(reason: nil)
        }
    }

    // MARK: Output

    private func finish(reason: String?) {
        timer?.invalidate()
        timer = nil
        clearTurn()
        guard var burst = self.burst else { return }
        self.burst = nil
        handling = nil
        awaitingFrame = nil
        pendingTouch = nil
        if let tap = queued { burst.events.append("tap#\(tap.number) still queued at the end") }
        func summary(_ values: [Double]) -> String {
            guard !values.isEmpty else { return "—" }
            return "avg \(ms(values.reduce(0, +) / Double(values.count))) max \(ms(values.max() ?? 0))"
        }
        let results = burst.results.sorted { $0.key < $1.key }.map { "\($0.key) \($0.value)" }.joined(separator: ", ")
        var parts = ["\(burst.taps) taps in \(ms((burst.lastEvent - burst.began) * 1000))ms (\(results))"]
        if let reason { parts.append("cut: \(reason)") }
        parts.append("tap→frame \(summary(burst.tapToFrame))")
        parts.append("queue wait \(summary(burst.queueWaits))")
        parts.append("settles \(burst.settles) plan \(ms(burst.settlePlanMS)) real \(ms(burst.settleRealMS))")
        parts.append("restore max \(ms(burst.restoreMaxMS))")
        parts.append("start sync max \(ms(burst.startSyncMaxMS)), click max \(ms(burst.clickMaxMS))")
        parts.append("frame gaps \(burst.frameGaps) max \(ms(burst.frameGapMaxMS))")
        parts.append("stalls \(burst.stalls) max \(ms(burst.stallMaxMS))")
        parts.append("long turns \(burst.longTurns), worst \(ms(burst.longTurnMaxMS)) (\(burst.longTurnMaxText))")
        let flags = burst.flags.isEmpty ? "" : " | ⚠︎ " + burst.flags.sorted().joined(separator: ", ")
        let line = "GAL tap burst\(flags) | " + parts.joined(separator: " | ")
        log.notice("\(line, privacy: .public)")
        // Stalls are stamped at their start, so they can land out of order.
        var events = burst.events.sorted { stamp($0) < stamp($1) }
        if burst.dropped > 0 { events.append("… \(burst.dropped) more dropped") }
        let lines = stride(from: 0, to: events.count, by: Self.lineEvents).map {
            events[$0..<min(events.count, $0 + Self.lineEvents)].joined(separator: " · ")
        }
        for (number, text) in lines.enumerated() {
            let traceLine = "GAL tap trace \(number + 1)/\(lines.count): \(text)"
            log.notice("\(traceLine, privacy: .public)")
        }
    }

    private func stamp(_ event: String) -> Int {
        Int(event.dropFirst().prefix { $0.isNumber }) ?? 0
    }
}
