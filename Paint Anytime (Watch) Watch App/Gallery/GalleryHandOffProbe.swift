import os
import SwiftUI

/// Console probe for the black flash between the grid and the 1:1 photo (2026-12-14).
///
/// Records one zoom session that starts or ends at 1:1, from `zoomBegan` until 0.7 s after
/// the hand-off to the pager or the grid, and prints it as `GAL 1:1 …` lines (filter the
/// console by `GAL 1:1`). Sessions between grid densities print nothing.
///
/// What can be black on screen, and what each place reports:
/// - the zoom overlay: what it drew for the session's target photo each frame
///   (sharp, fading, low-res, or `none` = a black rect: `⚠︎OVERLAY BLANK`);
/// - the pager after the hand-off (`TabView`): the selected page's source (original,
///   page, cache, transition, low-res, none = `⚠︎PAGE BLACK`), its appear/disappear
///   (`⚠︎PAGE GONE`), how far it sits from the screen horizontally (visibility below 1 =
///   `⚠︎PAGE OFF`) and its vertical correction (`⚠︎PAGE YFIX`);
/// - the grid after the hand-off: tiles its Canvas drew (0 = an empty black screen:
///   `⚠︎GRID EMPTY`), sharp / preview / gray;
/// - the main thread: a 60 Hz timer firing late (`stall`, `⚠︎STALL` from 100 ms): the
///   last drawn frame stays on screen meanwhile.
/// The log cannot see the display itself. Since 2026-12-14 the hand-off to the pager waits
/// for the page's `page drawn` report (a Canvas marker in the page); `⚠︎PAGE DRAW TIMEOUT`
/// means it never came and the overlay left after 600 ms anyway.
@MainActor
final class GalleryHandOffProbe {
    static let shared = GalleryHandOffProbe()

    private let log = GallerySignposts.timingLog
    private let logs = GallerySignposts.logsTiming
    private var now: Double { ProcessInfo.processInfo.systemUptime }

    /// How long after the hand-off the pager or grid is watched.
    private static let afterHandOff = 0.7
    private static let stallMS = 25.0
    private static let bigStallMS = 100.0
    private static let eventLimit = 60
    private static let lineEvents = 5

    private struct Record {
        let began: Double
        let base: Int
        var commit: Int?
        var handOffAt: Double?
        var events: [String] = []
        var dropped = 0
        var flags: Set<String> = []
        var overlayFrames: [String: Int] = [:]
        var lastOverlayTarget: String?
        var lastOverlayFrame: Double?
        var lastOverlayPosition = 0.0
        var stalls = 0
        var stallMaxMS = 0.0
        var lastProbe: Double?
        var pagerBodies = 0
        var pageSource: String?
        var pageSourceAtHandOff: String?
        var pageVisibility: Double?
        var pageYFix: Double?
        var pageAppeared = false
        var gridDraws = 0
        var gridEmptyDraws = 0
        var lastGridTiles: String?
    }

    private var record: Record?
    private var timer: Timer?
    private var finishTask: Task<Void, Never>?

    /// Cheap checks for the views that report every frame.
    var isRecording: Bool { record != nil }
    var watchesAfterHandOff: Bool { record?.handOffAt != nil }

    /// "396×484" or "none", for the bitmaps the log names.
    static func pixels(_ bitmap: GalleryBitmap?) -> String {
        bitmap.map { "\($0.image.width)×\($0.image.height)" } ?? "none"
    }

    private func ms(_ value: Double) -> String { "\(Int(value.rounded()))" }
    private func pos(_ value: Double) -> String { "\((value * 100).rounded() / 100)" }

    private func event(_ text: String) {
        guard let began = record?.began else { return }
        guard (record?.events.count ?? 0) < Self.eventLimit else { record?.dropped += 1; return }
        record?.events.append("+\(ms((now - began) * 1000)) \(text)")
    }

    private func flag(_ name: String) { record?.flags.insert(name) }

    // MARK: Session

    func zoomBegan(base: Int) {
        guard logs else { return }
        finish(reason: "next zoom")
        var started = Record(began: now, base: base)
        // From the start: a stall right after it (a tap zoom's first frame came 160–230 ms
        // late) was invisible while the first gap was only measured from the timer's first fire.
        started.lastProbe = started.began
        record = started
        event("zoom from \(base)c")
        startTimer()
    }

    /// The zoom model was reset. Without a hand-off the session was cancelled.
    func zoomEnded() {
        guard record != nil, record?.handOffAt == nil else { return }
        finish(reason: "reset without hand-off")
    }

    /// `restoreGridZoom` started for `columns`; `details` describe what the destination has
    /// ready (the photo's bitmaps, or how the grid is placed).
    func restore(columns: Int, details: String) {
        guard record != nil else { return }
        record?.commit = columns
        event("restore \(columns)c: \(details)")
    }

    func note(_ text: String) {
        guard record != nil else { return }
        // "⚠︎PAGE DRAW TIMEOUT 600ms" also flags "PAGE DRAW TIMEOUT" in the summary.
        if text.hasPrefix("⚠︎") {
            flag(String(text.dropFirst().prefix { !$0.isNumber }).trimmingCharacters(in: .whitespaces))
        }
        event(text)
    }

    /// `completeGridZoom`: the overlay goes away in this update.
    func handOff(_ details: String) {
        guard record != nil, record?.handOffAt == nil else { return }
        record?.handOffAt = now
        let pageSource = record?.pageSource
        record?.pageSourceAtHandOff = pageSource
        let sinceOverlay = record?.lastOverlayFrame.map { " (last overlay frame \(ms((now - $0) * 1000))ms ago at pos \(pos(record?.lastOverlayPosition ?? 0)))" } ?? " (overlay drew nothing)"
        event("HAND-OFF \(details)\(sinceOverlay)")
        if record?.commit == 1, record?.pageSource == "none" || record?.pageSource == nil {
            flag("PAGE BLACK")
            event("⚠︎PAGE BLACK at hand-off: selected page has \(record?.pageSource ?? "no body yet")")
        }
        finishTask?.cancel()
        finishTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(Self.afterHandOff))
            guard !Task.isCancelled else { return }
            self?.finish(reason: nil)
        }
    }

    // MARK: Zoom overlay

    /// One overlay frame: what it drew for the target photo (`offscreen` when it was not drawn).
    func overlayFrame(position: Double, target: String) {
        guard record != nil else { return }
        record?.overlayFrames[target, default: 0] += 1
        record?.lastOverlayFrame = now
        record?.lastOverlayPosition = position
        if target != record?.lastOverlayTarget {
            let first = record?.lastOverlayTarget == nil
            record?.lastOverlayTarget = target
            if target.hasPrefix("none") || target.hasPrefix("fade/no lowres") {
                flag("OVERLAY BLANK")
                event("⚠︎OVERLAY BLANK target \(target) at pos \(pos(position))")
            } else {
                event("overlay \(first ? "first frame" : "now") target \(target) at pos \(pos(position))")
            }
        }
    }

    // MARK: Pager (grid → 1:1)

    func pagerBody(selectedIndex: Int, pages: Int) {
        guard record != nil else { return }
        record?.pagerBodies += 1
        if record?.pagerBodies == 1 { event("pager body #\(selectedIndex) of \(pages)") }
    }

    func pager(appeared: Bool) {
        guard record != nil else { return }
        event(appeared ? "pager appear" : "pager disappear")
    }

    /// The selected page's body ran with this image source.
    func page(source: String, pixels: String) {
        guard record != nil, source != record?.pageSource else { return }
        let before = record?.pageSource
        record?.pageSource = source
        let afterHandOff = record?.handOffAt != nil
        if source == "none", afterHandOff {
            flag("PAGE BLACK")
            event("⚠︎PAGE BLACK selected page lost its image (was \(before ?? "—"))")
        } else {
            event("page source \(before ?? "—")→\(source) \(pixels)")
        }
    }

    func page(appeared: Bool) {
        guard record != nil else { return }
        if appeared { record?.pageAppeared = true }
        if !appeared, record?.handOffAt != nil {
            flag("PAGE GONE")
            event("⚠︎PAGE GONE selected page disappeared after hand-off")
        } else {
            event(appeared ? "page appear" : "page disappear")
        }
    }

    /// The selected page's vertical correction inside `TabView` (0 when in place).
    func page(yFix: Double) {
        guard record != nil else { return }
        let rounded = yFix.rounded()
        guard rounded != record?.pageYFix else { return }
        let first = record?.pageYFix == nil
        record?.pageYFix = rounded
        if rounded != 0, record?.handOffAt != nil {
            flag("PAGE YFIX")
            event("⚠︎PAGE YFIX \(ms(rounded))pt")
        } else {
            event("page \(first ? "first geometry" : "y"), yfix \(ms(rounded))pt")
        }
    }

    /// Share of the selected page on screen, from its horizontal position in `TabView`.
    func page(visibility: Double?) {
        guard record != nil else { return }
        let rounded = visibility.map { ($0 * 100).rounded() / 100 }
        guard rounded != record?.pageVisibility else { return }
        record?.pageVisibility = rounded
        guard let rounded else { event("page visibility gone"); return }
        if rounded < 0.99, record?.handOffAt != nil {
            flag("PAGE OFF")
            event("⚠︎PAGE OFF visibility \(rounded)")
        } else {
            event("page visibility \(rounded)")
        }
    }

    // MARK: Grid (1:1 → grid)

    /// One grid Canvas draw after the hand-off.
    func gridDrawn(offset: Double, tiles: Int, sharp: Int, preview: Int, gray: Int) {
        guard record?.handOffAt != nil else { return }
        record?.gridDraws += 1
        let text = "\(tiles) tiles (sharp \(sharp), preview \(preview), gray \(gray))"
        if tiles == 0 {
            record?.gridEmptyDraws += 1
            if record?.gridEmptyDraws == 1 {
                flag("GRID EMPTY")
                event("⚠︎GRID EMPTY at offset \(ms(offset))")
            }
        } else if text != record?.lastGridTiles {
            event("grid drew \(text) at offset \(ms(offset))")
        }
        record?.lastGridTiles = text
    }

    // MARK: Main-thread stalls

    private func startTimer() {
        timer?.invalidate()
        let probe = Timer(timeInterval: 1.0 / 60, repeats: true) { _ in
            MainActor.assumeIsolated { GalleryHandOffProbe.shared.timerFired() }
        }
        RunLoop.main.add(probe, forMode: .common)
        timer = probe
    }

    private func timerFired() {
        guard record != nil else { return }
        let time = now
        if let last = record?.lastProbe {
            let gap = (time - last) * 1000
            if gap > Self.stallMS {
                record?.stalls += 1
                let stallMax = max(record?.stallMaxMS ?? 0, gap)
                record?.stallMaxMS = stallMax
                if gap >= Self.bigStallMS { flag("STALL") }
                // Stamped at the stall's start: the screen froze from there.
                if let began = record?.began, (record?.events.count ?? 0) < Self.eventLimit {
                    record?.events.append("+\(ms((last - began) * 1000)) stall \(ms(gap))ms")
                }
            }
        }
        record?.lastProbe = time
    }

    // MARK: Output

    private func finish(reason: String?) {
        finishTask?.cancel()
        finishTask = nil
        timer?.invalidate()
        timer = nil
        guard var record = self.record else { return }
        self.record = nil
        guard logs, record.base == 1 || record.commit == 1 else { return }
        let path = "\(record.base)c→" + (record.commit.map { "\($0)c" } ?? "—")
        let total = (now - record.began) * 1000
        var parts = ["\(ms(total))ms"]
        if let reason { parts.append("cut: \(reason)") }
        if let handOff = record.handOffAt {
            parts.append("hand-off at +\(ms((handOff - record.began) * 1000))")
        } else {
            parts.append("no hand-off")
        }
        let overlay = record.overlayFrames.sorted { $0.key < $1.key }.map { "\($0.key) \($0.value)" }
        parts.append("overlay target: " + (overlay.isEmpty ? "no frames" : overlay.joined(separator: ", ")))
        if record.commit == 1 {
            parts.append("page at hand-off \(record.pageSourceAtHandOff ?? "no body")"
                + ", now \(record.pageSource ?? "—"), visibility \(record.pageVisibility.map { "\($0)" } ?? "—")"
                + ", yfix \(record.pageYFix.map { ms($0) } ?? "—"), pager bodies \(record.pagerBodies)")
        } else if record.handOffAt != nil {
            parts.append("grid draws \(record.gridDraws), empty \(record.gridEmptyDraws)")
        }
        // Nothing drew the grid after the overlay left: the screen kept whatever was there.
        if record.commit != 1, record.handOffAt != nil, record.gridDraws == 0 {
            record.flags.insert("GRID NOT REDRAWN")
        }
        parts.append("stalls \(record.stalls) max \(ms(record.stallMaxMS))ms")
        let flags = record.flags.isEmpty ? "" : " | ⚠︎ " + record.flags.sorted().joined(separator: ", ")
        let summary = "GAL 1:1 \(path)\(flags) | " + parts.joined(separator: " | ")
        log.notice("\(summary, privacy: .public)")
        // Stalls are stamped at their start, so they can land out of order.
        var events = record.events.sorted { stamp($0) < stamp($1) }
        if record.dropped > 0 { events.append("… \(record.dropped) more dropped") }
        let lines = stride(from: 0, to: events.count, by: Self.lineEvents).map {
            events[$0..<min(events.count, $0 + Self.lineEvents)].joined(separator: " · ")
        }
        for (number, line) in lines.enumerated() {
            let text = "GAL 1:1 trace \(path) \(number + 1)/\(lines.count): \(line)"
            log.notice("\(text, privacy: .public)")
        }
    }

    private func stamp(_ event: String) -> Int {
        Int(event.dropFirst().prefix { $0.isNumber }) ?? 0
    }
}
