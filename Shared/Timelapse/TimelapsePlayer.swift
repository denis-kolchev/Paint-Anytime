import Combine
import SwiftUI
#if DEBUG
import os
#if os(watchOS)
import WatchKit
#endif
#endif

/// Plays a snapshot of the drawing back stroke by stroke, straight from its document:
/// nothing is stored for the timelapse. The watch scrubs with the Crown or a drag along
/// its progress bar, the iPhone with a slider.
///
/// Main actor stated here: the iPhone target, unlike the watch's, has no default isolation,
/// and the published frames drive the UI.
@MainActor
final class TimelapsePlayer: ObservableObject {
    /// The frame last shown; nil until the first one renders.
    @Published private(set) var image: CGImage?
    /// The frame the playback or the Crown asked for. The image follows it.
    @Published private(set) var position = 0
    @Published private(set) var isPlaying = false
    /// Takes effect from the next frame, also while playing.
    @Published var speed: TimelapseSpeed

    let sequence: TimelapseSequence
    let canvasSize: CGSize
    /// Starts over from the empty paper after the finished drawing has stayed on screen
    /// for `loopHold`, instead of stopping there. The watch loops; the iPhone stops.
    let loops: Bool
    private let scale: CGFloat
    private let renderer: TimelapseRenderer
    private var playback: Task<Void, Never>?
    private var scrubbing: Task<Void, Never>?
    private var requestedFrame: Int?
    /// The frame `image` shows.
    private var shownFrame = 0
    #if DEBUG
    /// `TimelapseDebug`: where the last rendered frame spent its time.
    private var lastRenderTiming: TimelapseRenderer.Timing?
    /// `TimelapseDebug`: the readout drawn over the timelapse (`TimelapseDebugPanel`).
    /// Not published: the panel polls it, so it never adds an update to playback.
    private(set) var debugOverlay = ""
    /// `TimelapseDebug` switches this player was made with (`½`, `noP`): the panel shows
    /// these, not the current settings, which apply only to a new player.
    private(set) var debugFlags = ""
    /// The rendered frame's size in pixels, for the log.
    var debugRasterPixels: (width: Int, height: Int) {
        (Int((canvasSize.width * scale).rounded(.up)), Int((canvasSize.height * scale).rounded(.up)))
    }
    #endif

    var frameCount: Int { sequence.frameCount }
    var isAtEnd: Bool { shownFrame >= frameCount }
    var progress: Double { frameCount == 0 ? 1 : Double(position) / Double(frameCount) }

    /// `screenPixels`: the longer side of the space the picture fills, in pixels. A large
    /// canvas is rendered at that resolution, not at its own size. `frameLimit`: the watch
    /// keeps the default; the iPhone asks for more, so slow speeds stay smooth.
    init(document: CanvasDocument, fallbackSize: CGSize, screenPixels: CGFloat, screenScale: CGFloat,
         speed: TimelapseSpeed = .normal, frameLimit: Int = TimelapseSequence.maximumFrames,
         loops: Bool = false) {
        sequence = TimelapseSequence(document: document, frameLimit: frameLimit)
        self.speed = speed
        self.loops = loops
        canvasSize = document.size(fallback: fallbackSize)
        let fitted = min(screenScale, screenPixels / max(1, max(canvasSize.width, canvasSize.height)))
        #if DEBUG
        let half = TimelapseDebug.halfResolution, skipsPatches = TimelapseDebug.skipsPatches
        scale = half ? fitted / 2 : fitted
        renderer = TimelapseRenderer(recordsPatches: !skipsPatches)
        debugFlags = (half ? " ½" : "") + (skipsPatches ? " noP" : "")
        #else
        scale = fitted
        renderer = TimelapseRenderer()
        #endif
    }

    /// Starts playing on first appearance; a drawing with nothing to play shows its paper.
    func start() {
        guard image == nil, playback == nil, scrubbing == nil else { return }
        if frameCount > 0 { play() } else { scrub(to: 0) }
    }

    func togglePlayback() {
        isPlaying ? pause() : play()
    }

    /// From the frame on screen; at the end, again from the empty paper. `frame` starts
    /// from that frame instead: a scrub that resumes the playback where the finger let go,
    /// even if that frame has not rendered yet.
    func play(from frame: Int? = nil) {
        guard frameCount > 0, canvasSize.width > 0, canvasSize.height > 0, scale > 0 else { return }
        scrubbing?.cancel()
        scrubbing = nil
        requestedFrame = nil
        playback?.cancel()
        let first = frame.map { min(max($0, 0), frameCount) }
            ?? (image == nil || isAtEnd ? 0 : shownFrame + 1)
        isPlaying = true
        playback = Task { [weak self] in await self?.run(from: first) }
    }

    func pause() {
        playback?.cancel()
        playback = nil
        isPlaying = false
    }

    /// Stops the playback and shows `frame`. Crown turns or slider drags faster than
    /// frames render collapse into the latest one.
    func scrub(to frame: Int) {
        let target = min(max(frame, 0), frameCount)
        // The Crown's binding may write back the frame the playback just set.
        guard !(isPlaying && target == position) else { return }
        pause()
        position = target
        requestedFrame = target
        guard scrubbing == nil else { return }
        scrubbing = Task { [weak self] in await self?.renderRequestedFrames() }
    }

    func stop() {
        pause()
        scrubbing?.cancel()
        scrubbing = nil
        requestedFrame = nil
    }

    /// How long a looping playback keeps the finished drawing before it starts over.
    private static let loopHold: Duration = .seconds(1.5)

    /// Frames never come faster than this; a fast speed skips frames instead.
    private static let shortestInterval = 1.0 / 30

    /// Seconds per frame for the strokes to take `speed`'s time, the same as in the
    /// iPhone's exported file.
    private var exactInterval: Double {
        speed.drawingSeconds(steps: sequence.steps.count) / Double(max(1, frameCount))
    }

    /// How many frames each shown frame advances, and how long it stays.
    private var pacing: (stride: Int, interval: Duration) {
        let exact = exactInterval
        let stride = max(1, Int((Self.shortestInterval / exact).rounded(.up)))
        return (stride, .seconds(exact * Double(stride)))
    }

    private func run(from first: Int) async {
        #if DEBUG
        var log = TimelapseDebug.isEnabled ? PlaybackLog(self, from: first) : nil
        var completed = false
        defer {
            log?.end(shownFrame: shownFrame, completed: completed)
            if let log { debugOverlay = log.overlay(ended: completed ? "end" : "stopped") }
        }
        #endif
        var next = first
        while next <= frameCount {
            let started = ContinuousClock.now
            position = next
            guard let rendered = await renderFrame(next), !Task.isCancelled else { return }
            #if DEBUG
            let returned = ContinuousClock.now
            #endif
            show(rendered, frame: next)
            guard next < frameCount else {
                #if DEBUG
                log?.frame(next, of: self, timing: lastRenderTiming, started: started, returned: returned,
                           interval: nil, woke: ContinuousClock.now)
                if let log { debugOverlay = log.overlay(ended: nil) }
                #endif
                guard loops else { break }
                try? await Task.sleep(for: Self.loopHold)
                guard !Task.isCancelled else { return }
                #if DEBUG
                // Each pass gets its own log entry.
                log?.end(shownFrame: shownFrame, completed: true)
                if log != nil { log = PlaybackLog(self, from: 0) }
                #endif
                next = 0
                continue
            }
            // Read every frame, so a speed change applies at once; the last frame is never skipped.
            let pacing = pacing
            #if DEBUG
            let shown = next
            #endif
            next = min(frameCount, next + pacing.stride)
            try? await Task.sleep(until: started + pacing.interval, clock: .continuous)
            #if DEBUG
            log?.frame(shown, of: self, timing: lastRenderTiming, started: started, returned: returned,
                       interval: pacing.interval, woke: ContinuousClock.now)
            if let log { debugOverlay = log.overlay(ended: nil) }
            #endif
            guard !Task.isCancelled else { return }
        }
        #if DEBUG
        completed = true
        #endif
        playback = nil
        isPlaying = false
    }

    private func renderRequestedFrames() async {
        while let target = requestedFrame, !Task.isCancelled {
            requestedFrame = nil
            guard let rendered = await renderFrame(target), !Task.isCancelled else { break }
            show(rendered, frame: target)
        }
        if !Task.isCancelled { scrubbing = nil }
    }

    private func renderFrame(_ frame: Int) async -> CGImage? {
        #if DEBUG
        if TimelapseDebug.isEnabled {
            let measured = await renderer.renderMeasured(sequence, frame: frame, size: canvasSize, scale: scale)
            lastRenderTiming = measured.timing
            return measured.image
        }
        #endif
        return await renderer.render(sequence, frame: frame, size: canvasSize, scale: scale)
    }

    private func show(_ rendered: CGImage, frame: Int) {
        image = rendered
        shownFrame = frame
    }
}

#if DEBUG
/// `TimelapseDebug`: one console line when playback starts, one per shown frame and one
/// when it ends, category "timelapse", each starting with "[Timelapse]".
///
/// Per frame: `render` is the renderer's own time (`doc` builds the frame's document,
/// `layers` draws and composites the layers, `frame` lays the canvas frame over); `await`
/// runs from asking for the frame to having it back on the main actor, so `main`
/// (await − render) is the actor hops and any wait for a busy main thread; `total` is the
/// whole step with its sleep, and `late` how far that ran past the planned `interval`.
private struct PlaybackLog {
    private static let logger = Logger(subsystem: Bundle.main.bundleIdentifier ?? "PaintAnytime",
                                       category: "timelapse")

    private let began = ContinuousClock.now
    private let firstFrame: Int
    private let plannedSeconds: Double
    private let speed: TimelapseSpeed
    private var speedChanged = false
    private var shown = 0
    private var renderTotal = 0.0
    private var renderMax = 0.0
    private var awaitTotal = 0.0
    private var lateTotal = 0.0
    private var firstCounts: TimelapseRenderer.Timing?
    private var lastCounts = TimelapseRenderer.Timing()
    /// Where the last frame's layer time went, and where the worst frame's went.
    private var lastBreakdown = ""
    private var worstBreakdown = ""
    private let frames: Int
    private let layerCount: Int
    /// Device, raster, speed, frames, stride and interval, for the panel: one screenshot
    /// compares the watch and the iPhone without the console.
    private let setup: String
    /// The last frame's numbers, for the on-screen readout.
    private var last = (frame: 0, strokes: 0, render: 0.0, layers: 0.0, cpu: 0.0, main: 0.0, interval: 0.0,
                        late: 0.0)
    /// The frame shown before the one being logged: its strokes are already drawn, so
    /// the new ones are the steps between the two (more than one frame at fast speeds).
    private var previousFrame: Int
    /// The slowest frame so far and what it added.
    private var worst: (frame: Int, render: Double, mix: StrokeMix, timing: TimelapseRenderer.Timing)?
    /// Whether the system may be throttling the app: frames shown while it was not active
    /// (wrist down, dimmed screen), the app state at the worst frame, the hottest thermal
    /// state seen and Low Power Mode. Footprint: the app's memory at the start and now.
    private var inactiveFrames = 0
    private var worstState = ""
    private var thermalMax = 0
    private var lowPowerSeen = false
    private let startFootprintMiB = PlaybackLog.footprintMiB
    private var footprintMiB = 0.0

    @MainActor init(_ player: TimelapsePlayer, from first: Int) {
        previousFrame = max(0, first - 1)
        firstFrame = first
        self.frames = player.frameCount
        layerCount = player.sequence.document.layers.count
        speed = player.speed
        let sequence = player.sequence
        let interval = player.speed.drawingSeconds(steps: sequence.steps.count) / Double(max(1, player.frameCount))
        let planned = interval * Double(max(0, player.frameCount - first))
        plannedSeconds = planned
        let stride = max(1, Int(((1.0 / 30) / interval).rounded(.up)))
        let pixels = player.debugRasterPixels
        let canvas = player.canvasSize
        let frames = player.frameCount
        let speedName = player.speed.rawValue
        setup = "\(Self.machine) \(pixels.width)x\(pixels.height)px \(speedName)x "
            + "fr \(frames) s\(stride) \(String(format: "%.1f", interval * 1000 * Double(stride)))ms"
            + player.debugFlags
        Self.logger.notice("""
            [Timelapse] start device=\(Self.machine, privacy: .public) \
            from=\(first, privacy: .public) frames=\(frames, privacy: .public) \
            steps=\(sequence.steps.count, privacy: .public) \
            layers=\(sequence.document.layers.count, privacy: .public) \
            canvas=\(Int(canvas.width), privacy: .public)x\(Int(canvas.height), privacy: .public)pt \
            raster=\(pixels.width, privacy: .public)x\(pixels.height, privacy: .public)px \
            speed=\(speedName, privacy: .public)x \
            planned=\(planned, format: .fixed(precision: 2), privacy: .public)s \
            interval=\(interval * 1000, format: .fixed(precision: 1), privacy: .public)ms \
            stride=\(stride, privacy: .public) \
            headroom=\(Self.headroomMiB, format: .fixed(precision: 0), privacy: .public)MiB
            """)
    }

    @MainActor mutating func frame(_ frame: Int, of player: TimelapsePlayer, timing: TimelapseRenderer.Timing?,
                                   started: ContinuousClock.Instant, returned: ContinuousClock.Instant,
                                   interval: Duration?, woke: ContinuousClock.Instant) {
        if player.speed != speed { speedChanged = true }
        let timing = timing ?? TimelapseRenderer.Timing()
        if firstCounts == nil { firstCounts = timing }
        let previousCounts = lastCounts
        lastCounts = timing
        lastBreakdown = Self.breakdown(timing, since: previousCounts)
        let render = timing.documentMS + timing.layersMS + timing.frameMS
        let waited = Self.ms(returned - started)
        let total = Self.ms(woke - started)
        let planned = interval.map(Self.ms) ?? 0
        let late = interval == nil ? 0 : total - planned
        shown += 1
        renderTotal += render
        renderMax = max(renderMax, render)
        awaitTotal += waited
        lateTotal += max(0, late)
        let sequence = player.sequence
        let mix = StrokeMix(sequence, steps: sequence.stepCount(atFrame: min(previousFrame, frame))
                                ..< sequence.stepCount(atFrame: frame))
        previousFrame = frame
        let strokes = mix.strokes
        let frames = player.frameCount
        last = (frame, strokes, render, timing.layersMS, timing.layersCPUMS, waited - render, planned, late)
        let state = Self.appState
        let thermal = ProcessInfo.processInfo.thermalState.rawValue
        let lowPower = ProcessInfo.processInfo.isLowPowerModeEnabled
        let footprint = Self.footprintMiB
        if state != "act" { inactiveFrames += 1 }
        thermalMax = max(thermalMax, thermal)
        lowPowerSeen = lowPowerSeen || lowPower
        footprintMiB = footprint
        if render > worst?.render ?? -1 {
            worst = (frame, render, mix, timing)
            worstState = state
            worstBreakdown = lastBreakdown
        }
        let mixText = mix.summary
        let kinds = mix.kinds
        let strokeTimes = timing.strokes
        let slowest = strokeTimes.slowest
        Self.logger.notice("""
            [Timelapse] frame=\(frame, privacy: .public)/\(frames, privacy: .public) \
            strokes=+\(strokes, privacy: .public) \
            new: \(mixText, privacy: .public) [\(kinds, privacy: .public)] \
            drawn=\(strokeTimes.strokes, privacy: .public) \
            in \(strokeTimes.totalMS, format: .fixed(precision: 1), privacy: .public)ms \
            slowest=\(strokeTimes.slowestMS, format: .fixed(precision: 1), privacy: .public)ms \
            (\(slowest, privacy: .public)) \
            render=\(render, format: .fixed(precision: 1), privacy: .public)ms \
            (doc \(timing.documentMS, format: .fixed(precision: 1), privacy: .public) \
            layers \(timing.layersMS, format: .fixed(precision: 1), privacy: .public) \
            cpu \(timing.layersCPUMS, format: .fixed(precision: 1), privacy: .public) \
            other \(timing.otherCPUMS, format: .fixed(precision: 1), privacy: .public) \
            csw \(timing.switches, privacy: .public) \
            faults \(timing.faults, privacy: .public) pageins \(timing.pageins, privacy: .public) \
            headroom \(timing.headroomMiB, format: .fixed(precision: 0), privacy: .public)MiB \
            frame \(timing.frameMS, format: .fixed(precision: 1), privacy: .public)) \
            await=\(waited, format: .fixed(precision: 1), privacy: .public)ms \
            main=\(waited - render, format: .fixed(precision: 1), privacy: .public)ms \
            interval=\(planned, format: .fixed(precision: 1), privacy: .public)ms \
            total=\(total, format: .fixed(precision: 1), privacy: .public)ms \
            late=\(late, format: .fixed(precision: 1), privacy: .public)ms \
            app=\(state, privacy: .public) thermal=\(thermal, privacy: .public) \
            lowPower=\(lowPower, privacy: .public) \
            footprint=\(footprint, format: .fixed(precision: 0), privacy: .public)MiB
            """)
    }

    /// The app's state: act (active), inact (inactive: dimmed or covered), bg.
    @MainActor private static var appState: String {
        #if os(watchOS)
        switch WKApplication.shared().applicationState {
        case .active: return "act"
        case .inactive: return "inact"
        case .background: return "bg"
        @unknown default: return "?"
        }
        #else
        switch UIApplication.shared.applicationState {
        case .active: return "act"
        case .inactive: return "inact"
        case .background: return "bg"
        @unknown default: return "?"
        }
        #endif
    }

    /// The app's memory as the system counts it against its limit, MiB.
    private static var footprintMiB: Double {
        var info = task_vm_info_data_t()
        var count = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<integer_t>.size)
        let result = withUnsafeMutablePointer(to: &info) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &count)
            }
        }
        return result == KERN_SUCCESS ? Double(info.phys_footprint) / 1_048_576 : 0
    }

    func end(shownFrame: Int, completed: Bool) {
        let played = Self.ms(ContinuousClock.now - began) / 1000
        let first = firstCounts ?? lastCounts
        let ratio = plannedSeconds > 0 ? played / plannedSeconds : 0
        let renderAverage = shown > 0 ? renderTotal / Double(shown) : 0
        let awaitAverage = shown > 0 ? awaitTotal / Double(shown) : 0
        Self.logger.notice("""
            [Timelapse] end \(completed ? "completed" : "stopped", privacy: .public) \
            frames=\(self.firstFrame, privacy: .public)-\(shownFrame, privacy: .public) \
            shown=\(self.shown, privacy: .public) \
            played=\(played, format: .fixed(precision: 2), privacy: .public)s \
            planned=\(self.plannedSeconds, format: .fixed(precision: 2), privacy: .public)s \
            ratio=\(ratio, format: .fixed(precision: 2), privacy: .public) \
            renderAvg=\(renderAverage, format: .fixed(precision: 1), privacy: .public)ms \
            renderMax=\(self.renderMax, format: .fixed(precision: 1), privacy: .public)ms \
            awaitAvg=\(awaitAverage, format: .fixed(precision: 1), privacy: .public)ms \
            lateSum=\(self.lateTotal / 1000, format: .fixed(precision: 2), privacy: .public)s \
            replayedStrokes=\(self.lastCounts.replayedStrokes - first.replayedStrokes, privacy: .public) \
            compositeBuilds=\(self.lastCounts.compositeBuilds - first.compositeBuilds, privacy: .public) \
            compressedInkHits=\(self.lastCounts.compressedInkHits - first.compressedInkHits, privacy: .public) \
            speedChanged=\(self.speedChanged, privacy: .public) \
            headroom=\(Self.headroomMiB, format: .fixed(precision: 0), privacy: .public)MiB
            """)
    }

    /// A few short lines for the panel over the timelapse; `ended`: "end" or "stopped"
    /// once playback is over, nil while it plays.
    func overlay(ended: String?) -> String {
        let played = Self.ms(ContinuousClock.now - began) / 1000
        let ratio = plannedSeconds > 0 ? played / plannedSeconds : 0
        let average = shown > 0 ? renderTotal / Double(shown) : 0
        func f(_ value: Double) -> String { String(format: "%.1f", value) }
        func s(_ value: Double) -> String { String(format: "%.2f", value) }
        var lines = [
            "\(ended ?? "frame") \(last.frame)/\(frames) +\(last.strokes) st",
            "render \(f(last.render)) cpu \(f(last.cpu)) late \(f(last.late))",
            lastBreakdown,
            "time \(s(played))/\(s(plannedSeconds)) s ×\(s(ratio)) avg \(f(average))",
            setup,
        ]
        if let worst {
            lines.append("worst f\(worst.frame) +\(worst.mix.strokes) st \(f(worst.render)) ms")
            lines.append(worst.mix.summary)
            lines.append(worstBreakdown)
            let timing = worst.timing
            lines.append("cpu \(f(timing.layersCPUMS)) other \(f(timing.otherCPUMS)) csw \(timing.switches)")
            lines.append("flt \(timing.faults) pin \(timing.pageins) free \(Int(timing.headroomMiB))M")
            lines.append("\(worstState) inact \(inactiveFrames) th\(thermalMax) lp\(lowPowerSeen ? 1 : 0) "
                         + "mem \(Int(startFootprintMiB))+\(Int(footprintMiB - startFootprintMiB))M")
            // cb: composites built this playback; about one per frame means none was reused.
            let cache = lastCounts.cacheMiB
            let builds = lastCounts.compositeBuilds - (firstCounts ?? lastCounts).compositeBuilds
            lines.append("ink \(Int(cache.inks))/\(Int(lastCounts.inkBudgetMiB)) lz \(Int(cache.compressed)) pt \(Int(cache.patches)) "
                         + "cmp \(Int(cache.composite))M cb \(builds) "
                         + "ub \(lastCounts.upperBuilds - (firstCounts ?? lastCounts).upperBuilds) L\(layerCount)")
            lines.append("st \(timing.strokes.strokes) in \(f(timing.strokes.totalMS)) "
                         + "top \(f(timing.strokes.slowestMS)) cpu \(f(timing.strokes.slowestCPUMS))")
            lines.append(timing.strokes.slowest)
        }
        return lines.joined(separator: "\n")
    }

    /// `ink` producing the layers' inks without their new strokes (`st`), `comp`
    /// compositing them, `etc` the rest of the render (frame document, paper, cache keys,
    /// canvas frame), `rp` strokes replayed and `lzh` compressed inks restored this frame.
    private static func breakdown(_ timing: TimelapseRenderer.Timing, since previous: TimelapseRenderer.Timing) -> String {
        func f(_ value: Double) -> String { String(format: "%.1f", value) }
        let replayed = max(0, timing.replayedStrokes - previous.replayedStrokes)
        let restored = max(0, timing.compressedInkHits - previous.compressedInkHits)
        return "ink \(f(max(0, timing.committedMS - timing.strokes.totalMS))) st \(f(timing.strokes.totalMS)) "
            + "comp \(f(timing.compositeMS)) "
            + "etc \(f(max(0, timing.layersMS - timing.committedMS - timing.compositeMS) + timing.documentMS + timing.frameMS)) "
            + "rp \(replayed) lzh \(restored)"
    }

    private static func ms(_ duration: Duration) -> Double {
        let parts = duration.components
        return Double(parts.seconds) * 1000 + Double(parts.attoseconds) / 1e15
    }

    /// Memory left before the app's limit; 0 in the Simulator.
    private static var headroomMiB: Double { Double(os_proc_available_memory()) / 1_048_576 }

    /// The hardware model, such as "Watch7,1" or "iPhone17,1".
    private static var machine: String {
        var info = utsname()
        uname(&info)
        return withUnsafeBytes(of: &info.machine) { bytes in
            String(decoding: bytes.prefix { $0 != 0 }, as: UTF8.self)
        }
    }
}

/// `TimelapseDebug`: what a frame added, to tell which strokes are expensive to draw.
/// `erasers` are the pixel erasers the new strokes carry (`Stroke.erasures`): an eraser
/// used later is stored on every stroke it cut, so an early stroke arrives with all of them.
private struct StrokeMix {
    var strokes = 0
    var points = 0
    var erasers = 0
    var eraserPoints = 0
    var fills = 0
    var rasters = 0
    var locked = 0
    var cutouts = 0
    private var instruments: [DrawingInstrument: Int] = [:]

    init(_ sequence: TimelapseSequence, steps: Range<Int>) {
        let layers = sequence.document.layers
        for step in sequence.steps[steps.clamped(to: sequence.steps.indices)] {
            let stroke = layers[step.layer].strokes[step.stroke]
            strokes += 1
            points += stroke.points.count
            erasers += stroke.erasures.count
            eraserPoints += stroke.erasures.reduce(0) { $0 + $1.points.count }
            if stroke.fillRects != nil { fills += 1 }
            if stroke.raster != nil { rasters += 1 }
            if stroke.locksTransparency { locked += 1 }
            cutouts += stroke.excludedAreas.count
            instruments[stroke.style.instrument, default: 0] += 1
        }
    }

    /// Short enough for one line on the watch.
    var summary: String {
        "er \(erasers)/\(Self.short(eraserPoints)) fill \(fills) img \(rasters) lk \(locked) cut \(cutouts)"
    }

    /// Instruments with counts, and the strokes' own points, for the console.
    var kinds: String {
        let names = instruments.sorted { $0.value > $1.value }.map { "\($0.key)×\($0.value)" }
        return (names + ["pts \(points)"]).joined(separator: " ")
    }

    private static func short(_ value: Int) -> String {
        value < 1000 ? "\(value)" : String(format: "%.1fk", Double(value) / 1000)
    }
}

/// `TimelapseDebug`: the player's readout over the picture. Polls it four times a second,
/// so the panel never makes the timelapse view update more often.
struct TimelapseDebugPanel: View {
    let player: TimelapsePlayer
    var fontSize: CGFloat = 8
    @State private var text = "Timelapse —"

    var body: some View {
        Text(verbatim: text)
            .font(.system(size: fontSize, weight: .medium, design: .monospaced))
            .foregroundStyle(.white)
            .multilineTextAlignment(.leading)
            .fixedSize(horizontal: true, vertical: true)
            .padding(4)
            .background(.black.opacity(0.75), in: RoundedRectangle(cornerRadius: 4))
            .allowsHitTesting(false)
            .accessibilityHidden(true)
            .task {
                while !Task.isCancelled {
                    if !player.debugOverlay.isEmpty { text = player.debugOverlay }
                    do { try await Task.sleep(for: .milliseconds(250)) } catch { return }
                }
            }
    }
}
#endif
