import Foundation
import CoreGraphics
import Dispatch
import os

/// One switch for the canvas speed HUD and the per-stage render switches in the ⋯ menu.
/// Off: the menu and HUD disappear and every stage runs its shipping default, nothing
/// is measured. Release builds always compile it off.
nonisolated enum RenderDebug {
    #if DEBUG
    static let isEnabled = true
    #else
    static let isEnabled = false
    #endif
}

/// Debug builds: logs how the timelapse player keeps time (category "timelapse",
/// lines start with "[Timelapse]") and draws the same timing over the playing timelapse
/// (`TimelapseDebugPanel`; on the watch, ⋯ → Render debug → Debug info on screen shows
/// or hides it). While on, the other debug panels (gallery, canvas HUD, layout editor)
/// and debug console logs stay off. Release builds always compile it off. Set to false
/// to bring the others back as they were.
nonisolated enum TimelapseDebug {
    #if DEBUG
    static let isEnabled = true
    #else
    static let isEnabled = false
    #endif

    /// Measurement switches, kept per device; a player reads them when it opens, so a
    /// change applies the next time the timelapse is opened. The panel's setup line
    /// shows them (`½`, `noP`). The exported file never uses them. The keys exist in
    /// every build (the watch's Render debug screen compiles in Release); only debug
    /// builds read them.
    static let halfResolutionKey = "timelapseDebug.halfResolution"
    static let skipsPatchesKey = "timelapseDebug.skipsPatches"

    #if DEBUG

    /// Frames rendered at half the scale (a quarter of the pixels), shown stretched.
    static var halfResolution: Bool { UserDefaults.standard.bool(forKey: halfResolutionKey) }
    /// The player's layer cache records no Undo/Redo patches (crop + LZ4 of the new
    /// strokes' area, twice per frame); scrubbing back replays the layers instead.
    static var skipsPatches: Bool { UserDefaults.standard.bool(forKey: skipsPatchesKey) }
    #endif
}

/// Latency optimizations of the live stroke. All ship on; in debug builds the
/// Render debug menu can switch each off to compare the result live.
nonisolated enum RenderStage: Int, CaseIterable, Sendable {
    /// Queue the live frame from the touch handler itself, skipping the
    /// body → `.task(id:)` hop (up to one run-loop pass, about one display frame).
    case directSubmit
    /// Draw the samples the displayed bitmap does not cover yet with the brush's vector
    /// geometry in the touch's own SwiftUI update (opaque vector brushes only).
    case inkTip
    /// Pencil and pastel keep one grain per paper cell for the gesture and
    /// recompute only cells near new polygons (`WatchStrokeDrawing.DryGrainField`).
    case incrementalDryGrains
    /// With incremental grains: write grain coverage straight into the float frame
    /// (`WatchStrokeDrawing.DryPixelFill`) instead of Core Graphics path fills.
    case pixelDryFill
    /// Zoom tiles: opaque vector brushes are drawn once, as vector geometry above every
    /// tile, instead of by each tile in its own frame (`VectorStrokeOverlay`).
    case vectorStrokeOverlay
    /// Zoom tiles: other brushes are drawn by one region raster over the visible area,
    /// kept warm on the tiles' pixel grid, instead of by each tile (`TileStrokeRouting`).
    case viewportStrokeRaster

    /// Shipping behaviour: every stage on (incremental grains and pixel fill since 2026-11-06).
    var isDefaultOn: Bool { true }

    var title: String {
        switch self {
        case .directSubmit: "Direct submit"
        case .inkTip: "Live ink tip"
        case .incrementalDryGrains: "Incremental dry grains"
        case .pixelDryFill: "Pixel dry fill"
        case .vectorStrokeOverlay: "Vector stroke over tiles"
        case .viewportStrokeRaster: "Viewport stroke raster"
        }
    }

    var detail: String {
        switch self {
        case .directSubmit: "Off: queue via body/.task"
        case .inkTip: "Off: tip waits for bitmap"
        case .incrementalDryGrains: "Off: per-tile grain search. From the next stroke"
        case .pixelDryFill: "With incremental grains. Off: Core Graphics fills grains. From the next stroke"
        case .vectorStrokeOverlay: "Off: each zoom tile draws the stroke. From the next stroke"
        case .viewportStrokeRaster: "Off: each zoom tile draws other brushes, no extra raster. From the next stroke"
        }
    }
}

/// Lock-protected switches, read by the renderer actor and written by the menu.
nonisolated final class RenderStageSwitches: @unchecked Sendable {
    static let shared = RenderStageSwitches()
    private let lock = NSLock()
    private var disabled = Set(RenderStage.allCases.filter { !$0.isDefaultOn })

    static func isOn(_ stage: RenderStage) -> Bool {
        guard RenderDebug.isEnabled else { return stage.isDefaultOn }
        return !shared.disabledStages.contains(stage)
    }

    /// Stages switched away from their default.
    var changedCount: Int {
        let disabled = disabledStages
        return RenderStage.allCases.filter { disabled.contains($0) == $0.isDefaultOn }.count
    }

    var disabledStages: Set<RenderStage> {
        lock.lock(); defer { lock.unlock() }
        return disabled
    }

    func set(_ stage: RenderStage, isOn: Bool) {
        lock.lock(); defer { lock.unlock() }
        if isOn { disabled.remove(stage) } else { disabled.insert(stage) }
    }
}

/// Timed parts of one canvas frame, from touch sample to published image.
nonisolated enum RenderSpan: Int, CaseIterable, Sendable {
    /// System touch timestamp → start of the gesture handler.
    case event
    /// Main actor: gesture handler, stroke geometry and object erasing per sample.
    case input
    /// Sample applied in the handler → its live frame submitted to the queue.
    case dispatch
    /// Wait between submitting a frame and the renderer starting it.
    case queue
    /// Undo/Redo frame lookup, including its key.
    case history
    /// Committed ink: cache hit, promotion, snapshot or replay.
    case committed
    /// The stroke under the finger.
    case live
    /// Layer compositing and the final image.
    case composite
    /// Whole renderer call as seen from the main actor.
    case render
    /// Inside the renderer actor: the frame's own work.
    case work
    /// Renderer finished → the main-actor continuation started (waiting for the main thread).
    case back
    /// Pencil/pastel: dry geometry append and the changed-tile search.
    case dryPrep
    /// Pencil/pastel, incremental grains: updating the cells near new polygons.
    case dryUpdate
    /// Pencil/pastel: grain generation and contours for the changed tiles.
    case dryGrains
    /// Pencil/pastel: restoring and filling the changed tiles in the float frame.
    case dryDraw
    /// Pencil/pastel: snapshot and flatten of the changed tiles for display.
    case dryPublish
    /// Pencil/pastel: start of a live dry buffer (float frame + display copy of the
    /// committed ink, new geometry and grain field). Once per gesture unless the stroke
    /// stops extending the previous frame (a snapped shape being resized or turned).
    case dryBegin
    /// Main actor: `ShapeRecognizer` on the held stroke.
    case shapeRecognize
    /// Renderer: stroke-only image of the drawn shape, once per snapped shape.
    case shapeLayer
    /// Renderer: one moved-shape frame (background + transformed shape image).
    case shapePreview

    var label: String {
        switch self {
        case .event: "ev"
        case .input: "in"
        case .dispatch: "disp"
        case .queue: "q"
        case .history: "hist"
        case .committed: "ink"
        case .live: "live"
        case .composite: "comp"
        case .render: "frame"
        case .work: "work"
        case .back: "back"
        case .dryPrep: "prep"
        case .dryUpdate: "upd"
        case .dryGrains: "grain"
        case .dryDraw: "fill"
        case .dryPublish: "pub"
        case .dryBegin: "begin"
        case .shapeRecognize: "recog"
        case .shapeLayer: "layer"
        case .shapePreview: "prev"
        }
    }
}

/// View bodies counted per second: invalidations beyond the raster view show
/// SwiftUI work that runs alongside drawing.
nonisolated enum RenderCounter: Int, CaseIterable, Sendable {
    /// The raster view that presents canvas frames.
    case raster
    /// The canvas view: gestures, overlays, zoom.
    case canvas
    /// The whole canvas screen with toolbar and menus.
    case screen
}

/// Non-observable counters: recording must never invalidate the canvas. The HUD polls
/// `snapshot()`, which summarizes the interval since the previous poll and resets it.
nonisolated final class RenderDiagnostics: @unchecked Sendable {
    static let shared = RenderDiagnostics()

    /// Spans and counters are recorded: debug builds (HUD), or any build launched with
    /// `-BrushTimingLog YES` (per-stroke console summary, `BrushTimingLog`).
    static let isRecording = RenderDebug.isEnabled || BrushTimingLog.isEnabled

    private struct Accumulator {
        var total: UInt64 = 0
        var count = 0
        var maximum: UInt64 = 0
        mutating func add(_ value: UInt64) {
            total &+= value
            count += 1
            maximum = max(maximum, value)
        }
        var averageMS: Double { count == 0 ? 0 : Double(total) / Double(count) / 1_000_000 }
        var maximumMS: Double { Double(maximum) / 1_000_000 }
    }

    private let lock = NSLock()
    private var spans = Array(repeating: Accumulator(), count: RenderSpan.allCases.count)
    /// Submit → publish.
    private var latency = Accumulator()
    /// Touch event → publish. The screen shows it 1–2 vsyncs later.
    private var endToEnd = Accumulator()
    /// Uptime of the latest touch event and of the handler applying it; read by the next submit.
    private var lastEventAt: UInt64 = 0
    private var lastAppliedAt: UInt64 = 0
    private var liveFrames = 0
    private var committedFrames = 0
    private var coalescedFrames = 0
    private var bodies = Array(repeating: 0, count: RenderCounter.allCases.count)
    private var mainLag = Accumulator()
    /// Main run loop: one slice per wake (wake → about to sleep), and their sum.
    private var mainSlices = Accumulator()
    private var wokeAt: UInt64 = 0
    /// First frame published since the main thread last went idle, and publish → idle.
    private var publishedAt: UInt64 = 0
    private var publishToIdle = Accumulator()
    /// End of the latest renderer-actor call, closed by `resumedOnMain`.
    private var workEndedAt: UInt64 = 0
    /// Tiles in each published frame (SwiftUI images over the background).
    private var shownTiles = 0
    private var shownTilesMax = 0
    private var shownFrames = 0
    private var runLoopObservers: [CFRunLoopObserver] = []
    private var probeUsers = 0
    private var probeTimer: DispatchSourceTimer?
    private var probeInFlight = false
    private var path = "—"
    private var selectionPath = ""
    private var zoomTilePath = ""
    /// Pencil/pastel work per live frame, summed over the HUD window.
    private var dryFrames = 0
    private var dryIncremental = false
    private var dryPixel = false
    private var drySamples = 0
    private var dryTiles = 0
    private var dryGrainsBuilt = 0
    private var dryGrainHits = 0
    private var dryProbes = 0
    private var dryContours = 0
    private var windowStart = RenderDiagnostics.now()
    /// Duration of the latest renderer-actor frame call.
    private var lastWorkNS: UInt64 = 0
    /// The latest hold-to-shape gesture; kept until the next snap.
    private var shape = ShapeTimeline()
    /// `-BrushTimingLog`: the stroke being drawn, until its committed ink is published.
    private var stroke: BrushStrokeTiming?
    /// A lifted stroke whose ink was not shown when the next one began: its commit frame was
    /// replaced by the new stroke's live frame, which then brings the ink (`promoteLiveDry`).
    private var liftedStroke: BrushStrokeTiming?
    private var strokeNumber = 0
    private var strokeProbeStarted = false
    /// Per renderer call, read by the next published live frame.
    private var lastQueueNS: UInt64 = 0
    private var lastBackNS: UInt64 = 0

    /// One hold-to-shape gesture, from the hold timer to the committed ink after the lift.
    /// All times in ms. "+N" values are measured from the snap (or from the lift).
    private struct ShapeTimeline {
        var kind = ""
        var points = 0
        /// Hold timer scheduled (finger stopped) → recognizer started: 500 ms sleep + main-actor delay.
        var waitMS = 0.0
        var recognizeMS = 0.0
        var snapAt: UInt64 = 0
        /// Snap → first live frame queued, and → that frame published.
        var snapQueuedMS: Double?
        var snapInkMS: Double?
        /// That frame: renderer work, dry buffer start, dry stages and grains (full rebuild).
        var snapWorkMS = 0.0
        var snapBeginMS = 0.0
        var snapDry = ""
        /// Dry buffer restarts after the snap frame (move not similar to the reference).
        var restarts = 0
        var restartMaxMS = 0.0
        /// Shape image for the move preview (once), and when it was built after the snap.
        var layerMS: Double?
        var layerAtMS = 0.0
        var previews = 0
        var previewMaxMS = 0.0
        /// Longest touch event → published live frame after the snap: lag the finger feels.
        var e2eMaxMS = 0.0
        var liftAt: UInt64 = 0
        /// Lift → first frame queued / committed frame published.
        var liftQueuedMS: Double?
        var liftInkMS: Double?
        var liftWorkMS = 0.0
        var liftBeginMS = 0.0
        var liftDry = ""
        /// How committed ink was produced on the lift and its duration.
        var commit = "—"
        /// Main thread from the snap until the lift's ink: longest probe wait and busy slice.
        var lagMaxMS = 0.0
        var sliceMaxMS = 0.0

        /// Snap seen, committed ink after the lift not yet published.
        func isOpen(_ now: UInt64) -> Bool {
            snapAt != 0 && liftInkMS == nil && now &- snapAt < 30_000_000_000
        }
    }

    static func now() -> UInt64 { DispatchTime.now().uptimeNanoseconds }

    /// Start of a span; 0 when diagnostics are compiled out.
    @inline(__always) static func begin() -> UInt64 {
        isRecording ? now() : 0
    }

    @inline(__always) static func end(_ span: RenderSpan, _ start: UInt64) {
        guard isRecording, start != 0 else { return }
        shared.record(span, now() &- start)
    }

    @inline(__always) static func measure<T>(_ span: RenderSpan, _ body: () throws -> T) rethrows -> T {
        guard isRecording else { return try body() }
        let start = now()
        defer { shared.record(span, now() &- start) }
        return try body()
    }

    /// Start of the gesture handler: records how old the system touch event already is.
    /// Returns the start of the `.input` span.
    static func inputBegan(eventTime: Date) -> UInt64 {
        guard isRecording else { return 0 }
        let start = now()
        let ageNS = UInt64(eventAge(eventTime) * 1_000_000_000)
        shared.locked {
            shared.spans[RenderSpan.event.rawValue].add(ageNS)
            shared.lastEventAt = start &- min(start, ageNS)
            if shared.stroke?.liftAt == 0 { shared.stroke?.eventAge.add(ageNS) }
        }
        return start
    }

    /// watchOS stamps gesture values with the touch's uptime (seconds since boot) wrapped
    /// in a Date, not wall-clock time: `Date().timeIntervalSince(time)` then reads ~25 years.
    /// Accept either clock and reject anything outside one second.
    static func eventAge(_ eventTime: Date) -> TimeInterval {
        let stamp = eventTime.timeIntervalSinceReferenceDate
        let wall = Date().timeIntervalSinceReferenceDate - stamp
        let uptime = ProcessInfo.processInfo.systemUptime - stamp
        let age = abs(wall) < abs(uptime) ? wall : uptime
        return (0..<1).contains(age) ? age : 0
    }

    /// The handler applied the sample to the stroke; the next live submit closes `.dispatch`.
    static func sampleApplied() {
        guard isRecording else { return }
        shared.locked { shared.lastAppliedAt = now() }
    }

    /// Called when a frame is queued. Returns the touch-event time the frame answers
    /// (0 for frames without a live stroke) for the end-to-end figure.
    static func frameSubmitted(live: Bool) -> UInt64 {
        guard isRecording else { return 0 }
        return shared.locked { () -> UInt64 in
            let time = now()
            if shared.shape.isOpen(time) {
                if shared.shape.liftAt != 0 {
                    if shared.shape.liftQueuedMS == nil { shared.shape.liftQueuedMS = ms(time &- shared.shape.liftAt) }
                } else if live, shared.shape.snapQueuedMS == nil {
                    shared.shape.snapQueuedMS = ms(time &- shared.shape.snapAt)
                }
            }
            guard live else { return 0 }
            if shared.lastAppliedAt != 0 {
                shared.spans[RenderSpan.dispatch.rawValue].add(now() &- shared.lastAppliedAt)
                shared.lastAppliedAt = 0 // Count each sample once, not its duplicate submits.
            }
            return shared.lastEventAt
        }
    }

    static func framePublished(live: Bool, submittedAt: UInt64, eventAt: UInt64 = 0, tiles: Int = 0) {
        guard isRecording else { return }
        let end = now()
        let finished = shared.locked { () -> [String] in
            var lines: [String] = []
            // Any frame queued after its lift shows the earlier stroke's ink.
            if let lifted = shared.liftedStroke, submittedAt >= lifted.liftAt {
                var lifted = lifted
                shared.liftedStroke = nil
                lifted.inkNS = end &- lifted.liftAt
                lifted.inkWorkNS = shared.lastWorkNS
                lines = lifted.summary(endedAt: lifted.liftAt)
            }
            guard let liftAt = shared.stroke?.liftAt else { return lines }
            if live {
                // Mutated in place: a copy would duplicate the frame list on every frame.
                if liftAt == 0 || submittedAt < liftAt {
                    shared.stroke?.addFrame(publishedAt: end, eventAt: eventAt, work: shared.lastWorkNS,
                                            queue: shared.lastQueueNS, back: shared.lastBackNS, screenTiles: tiles)
                }
                return lines
            }
            // The first committed frame queued after the lift carries the stroke's ink.
            guard liftAt != 0, submittedAt >= liftAt, var stroke = shared.stroke else { return lines }
            shared.stroke = nil
            stroke.inkNS = end &- liftAt
            stroke.inkWorkNS = shared.lastWorkNS
            return lines + stroke.summary(endedAt: end)
        }
        if !finished.isEmpty { BrushTimingLog.emit(finished) }
        shared.locked {
            if live { shared.liveFrames += 1 } else { shared.committedFrames += 1 }
            if shared.shape.isOpen(end), submittedAt >= shared.shape.snapAt {
                let work = ms(shared.lastWorkNS)
                if shared.shape.liftAt != 0 {
                    if !live, submittedAt >= shared.shape.liftAt {
                        shared.shape.liftInkMS = ms(end &- shared.shape.liftAt)
                        shared.shape.liftWorkMS = work
                    }
                } else if live {
                    if shared.shape.snapInkMS == nil {
                        shared.shape.snapInkMS = ms(end &- shared.shape.snapAt)
                        shared.shape.snapWorkMS = work
                    }
                    if eventAt > shared.shape.snapAt, end > eventAt {
                        shared.shape.e2eMaxMS = max(shared.shape.e2eMaxMS, ms(end &- eventAt))
                    }
                }
            }
            if shared.publishedAt == 0 { shared.publishedAt = end }
            shared.shownTiles += tiles
            shared.shownTilesMax = max(shared.shownTilesMax, tiles)
            shared.shownFrames += 1
            if submittedAt != 0 { shared.latency.add(end &- submittedAt) }
            if eventAt != 0, end > eventAt { shared.endToEnd.add(end &- eventAt) }
        }
    }

    /// End of a renderer-actor frame call started at `start`.
    static func workEnded(_ start: UInt64) {
        guard isRecording, start != 0 else { return }
        let end = now()
        shared.locked {
            shared.spans[RenderSpan.work.rawValue].add(end &- start)
            shared.workEndedAt = end
            shared.lastWorkNS = end &- start
        }
    }

    /// The main-actor continuation after a renderer call started running.
    static func resumedOnMain() {
        guard isRecording else { return }
        let end = now()
        shared.locked {
            shared.lastBackNS = 0
            if shared.workEndedAt != 0, end > shared.workEndedAt {
                shared.spans[RenderSpan.back.rawValue].add(end &- shared.workEndedAt)
                shared.lastBackNS = end &- shared.workEndedAt
            }
            shared.workEndedAt = 0
        }
    }

    /// A pending frame was replaced by a newer one before rendering started.
    static func frameCoalesced() {
        guard isRecording else { return }
        shared.locked {
            shared.coalescedFrames += 1
            if shared.stroke?.liftAt == 0 { shared.stroke?.drops += 1 }
        }
    }

    /// One evaluation of a view body that the canvas depends on.
    static func bodyEvaluated(_ counter: RenderCounter = .raster) {
        guard isRecording else { return }
        shared.locked { shared.bodies[counter.rawValue] += 1 }
    }

    /// Main-thread responsiveness: every 50 ms a utility queue posts a block to the main
    /// queue and records how long it waited. Catches any main-actor work, not only drawing.
    func startMainProbe() {
        guard Self.isRecording else { return }
        locked {
            probeUsers += 1
            guard probeTimer == nil else { return }
            installRunLoopObservers()
            let timer = DispatchSource.makeTimerSource(queue: .global(qos: .utility))
            timer.schedule(deadline: .now() + .milliseconds(50), repeating: .milliseconds(50))
            timer.setEventHandler { [weak self] in self?.sendProbe() }
            probeTimer = timer
            timer.resume()
        }
    }

    func stopMainProbe() {
        locked {
            probeUsers = max(0, probeUsers - 1)
            guard probeUsers == 0 else { return }
            probeTimer?.cancel()
            probeTimer = nil
            probeInFlight = false
            for observer in runLoopObservers {
                CFRunLoopRemoveObserver(CFRunLoopGetMain(), observer, .commonModes)
            }
            runLoopObservers = []
            wokeAt = 0
            publishedAt = 0
        }
    }

    /// Main run loop busy slices: wake (first observer) → about to sleep (last observer,
    /// after SwiftUI and Core Animation have committed). A frame published in a slice
    /// adds publish → sleep: the main-thread cost SwiftUI pays to show it.
    /// Called with the lock held.
    private func installRunLoopObservers() {
        let wake = CFRunLoopObserverCreateWithHandler(nil, CFRunLoopActivity.afterWaiting.rawValue,
                                                      true, CFIndex.min) { [weak self] _, _ in
            guard let self else { return }
            let time = Self.now()
            self.locked { self.wokeAt = time }
        }
        let sleep = CFRunLoopObserverCreateWithHandler(nil, CFRunLoopActivity.beforeWaiting.rawValue,
                                                       true, CFIndex.max) { [weak self] _, _ in
            guard let self else { return }
            let time = Self.now()
            self.locked {
                if self.wokeAt != 0, time > self.wokeAt {
                    self.mainSlices.add(time &- self.wokeAt)
                    self.stroke?.mainSlices.add(time &- self.wokeAt)
                    if self.shape.isOpen(time) {
                        self.shape.sliceMaxMS = max(self.shape.sliceMaxMS, Self.ms(time &- self.wokeAt))
                    }
                }
                self.wokeAt = 0
                if self.publishedAt != 0, time > self.publishedAt { self.publishToIdle.add(time &- self.publishedAt) }
                self.publishedAt = 0
            }
        }
        for observer in [wake, sleep].compactMap({ $0 }) {
            CFRunLoopAddObserver(CFRunLoopGetMain(), observer, .commonModes)
            runLoopObservers.append(observer)
        }
    }

    private func sendProbe() {
        // One probe at a time: a stalled main thread then reports its full stall once.
        let send = locked { () -> Bool in
            guard !probeInFlight else { return false }
            probeInFlight = true
            return true
        }
        guard send else { return }
        let sent = Self.now()
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            let lag = Self.now() &- sent
            self.locked {
                self.probeInFlight = false
                self.mainLag.add(lag)
                self.stroke?.mainLag.add(lag)
                if self.shape.isOpen(sent) { self.shape.lagMaxMS = max(self.shape.lagMaxMS, Self.ms(lag)) }
            }
        }
    }

    /// One live pencil/pastel frame: stage boundaries (prep, upd, grain, fill, publish),
    /// new input samples, tiles redrawn and the geometry counters' deltas.
    /// `full`: the frame drew the whole stroke from a fresh buffer.
    static func dryFrame(stages: [UInt64], incremental: Bool, pixel: Bool = false, samples: Int, tiles: Int,
                         grainsBuilt: Int, grainHits: Int, probes: Int, contours: Int, full: Bool = false,
                         raster: DryRasterCounts = DryRasterCounts()) {
        guard isRecording, stages.count == 6, stages[0] != 0 else { return }
        let spans: [RenderSpan] = [.dryPrep, .dryUpdate, .dryGrains, .dryDraw, .dryPublish]
        shared.locked {
            for (index, span) in spans.enumerated() {
                shared.spans[span.rawValue].add(stages[index + 1] &- stages[index])
            }
            shared.dryFrames += 1
            shared.dryIncremental = incremental
            shared.dryPixel = pixel
            shared.drySamples += samples
            shared.dryTiles += tiles
            shared.dryGrainsBuilt += grainsBuilt
            shared.dryGrainHits += grainHits
            shared.dryProbes += probes
            shared.dryContours += contours
            if shared.stroke?.liftAt == 0 {
                shared.stroke?.pendingDry = BrushStrokeTiming.Dry(
                    prep: stages[1] &- stages[0], update: stages[2] &- stages[1], grain: stages[3] &- stages[2],
                    fill: stages[4] &- stages[3], publish: stages[5] &- stages[4], samples: samples, tiles: tiles,
                    grains: grainsBuilt, drawn: grainHits, probes: probes, full: full, pixel: pixel,
                    incremental: incremental, raster: raster)
            }
            // Full redraws inside a shape gesture: the snap frame and the exact render on lift.
            guard full, shared.shape.isOpen(stages[0]), stages[0] >= shared.shape.snapAt else { return }
            let text = "\(Int(ms(stages[2] &- stages[0])))+\(Int(ms(stages[3] &- stages[2])))"
                + "+\(Int(ms(stages[4] &- stages[3])))+\(Int(ms(stages[5] &- stages[4])))"
                + " \(grainsBuilt / 1000)k"
            if shared.shape.liftAt != 0 {
                shared.shape.liftDry = text
            } else if shared.shape.snapInkMS == nil, shared.shape.snapDry.isEmpty {
                shared.shape.snapDry = text
            }
        }
    }

    /// A live dry buffer was set up (`start` from `begin()`).
    static func dryBegan(_ start: UInt64) {
        guard isRecording, start != 0 else { return }
        let end = now()
        shared.locked {
            shared.spans[RenderSpan.dryBegin.rawValue].add(end &- start)
            if shared.stroke != nil {
                shared.stroke?.pendingBeginNS &+= end &- start
                shared.stroke?.begins.add(end &- start)
            }
            guard shared.shape.isOpen(end), start >= shared.shape.snapAt else { return }
            let value = ms(end &- start)
            if shared.shape.liftAt != 0 {
                shared.shape.liftBeginMS = value
            } else if shared.shape.snapInkMS == nil, shared.shape.snapBeginMS == 0 {
                shared.shape.snapBeginMS = value
            } else {
                shared.shape.restarts += 1
                shared.shape.restartMaxMS = max(shared.shape.restartMaxMS, value)
            }
        }
    }

    /// The hold recognizer ran. `scheduledAt`: when the hold timer was set (finger stopped).
    /// `kind` is nil when nothing snapped; a snap starts a new shape timeline.
    static func shapeRecognized(_ start: UInt64, scheduledAt: UInt64, kind: String?, points: Int) {
        guard isRecording, start != 0 else { return }
        let end = now()
        shared.locked {
            guard let kind else {
                shared.shape = ShapeTimeline(kind: "none", points: points,
                                             waitMS: ms(start &- min(start, scheduledAt)),
                                             recognizeMS: ms(end &- start))
                return
            }
            shared.shape = ShapeTimeline(kind: kind, points: points,
                                         waitMS: ms(start &- min(start, scheduledAt)),
                                         recognizeMS: ms(end &- start), snapAt: end)
        }
    }

    /// The finger lifted from a snapped shape.
    static func shapeLifted() {
        guard isRecording else { return }
        let time = now()
        shared.locked {
            guard shared.shape.isOpen(time), shared.shape.liftAt == 0 else { return }
            shared.shape.liftAt = time
        }
    }

    /// How the lifted shape became committed ink (`path`), from `start`. First call per lift wins.
    static func shapeCommitted(_ path: String, _ start: UInt64) {
        guard isRecording, start != 0 else { return }
        let end = now()
        shared.locked {
            if let lift = shared.stroke?.liftAt, lift != 0, start >= lift, shared.stroke?.commit.isEmpty == true {
                shared.stroke?.commit = "\(path) \(BrushTimingLog.ms(end &- start))"
            }
            guard shared.shape.isOpen(end), shared.shape.liftAt != 0, start >= shared.shape.liftAt,
                  shared.shape.commit == "—" else { return }
            shared.shape.commit = "\(path) \(Int(ms(end &- start)))"
        }
    }

    static func ms(_ nanoseconds: UInt64) -> Double { Double(nanoseconds) / 1_000_000 }

    /// Hold-to-shape timeline, kept until the next snap. Called with the lock held.
    private func shapeLines() -> [String] {
        let shape = self.shape
        guard !shape.kind.isEmpty else { return [] }
        func value(_ ms: Double?) -> String { ms.map { String(format: "%.0f", $0) } ?? "—" }
        let head = "hold \(shape.kind) \(shape.points)pt · wait \(value(shape.waitMS))"
            + String(format: " · recog %.1f", shape.recognizeMS)
        guard shape.snapAt != 0 else { return [head] }
        let snap = "snap q+\(value(shape.snapQueuedMS)) ink+\(value(shape.snapInkMS))"
            + " work \(value(shape.snapWorkMS)) begin \(value(shape.snapBeginMS))"
            + (shape.snapDry.isEmpty ? "" : " · \(shape.snapDry)")
        let move = "move layer " + (shape.layerMS.map { "\(Int($0))@+\(Int(shape.layerAtMS))" } ?? "—")
            + " · prev \(shape.previews)× max \(value(shape.previewMaxMS))"
            + " · rst \(shape.restarts) max \(value(shape.restartMaxMS)) · e2e max \(value(shape.e2eMaxMS))"
        let lift = shape.liftAt == 0 ? "lift —"
            : "lift q+\(value(shape.liftQueuedMS)) ink+\(value(shape.liftInkMS)) work \(value(shape.liftWorkMS))"
                + " begin \(value(shape.liftBeginMS)) · \(shape.commit)"
                + (shape.liftDry.isEmpty ? "" : " · \(shape.liftDry)")
        let main = "shape main lag max \(value(shape.lagMaxMS)) · slice max \(value(shape.sliceMaxMS))"
        return [head, snap, move, lift, main]
    }

    static func setPath(_ name: String) {
        guard isRecording else { return }
        shared.locked {
            shared.path = name
            if shared.stroke?.liftAt == 0 { shared.stroke?.paths.insert(name) }
        }
    }

    /// `-BrushTimingLog`: a stroke started under the finger. `info` describes the brush and
    /// the scene (build it only when `BrushTimingLog.isEnabled`). A previous stroke whose
    /// committed ink never published (cancelled, discarded) is summarized now, without the ink.
    static func strokeBegan(_ text: String) {
        guard BrushTimingLog.isEnabled else { return }
        let start = now()
        let (previous, startsProbe) = shared.locked { () -> ([String], Bool) in
            // Older strokes still waiting for ink are summarized without it.
            var previous = shared.liftedStroke?.summary(endedAt: shared.liftedStroke?.liftAt ?? start) ?? []
            shared.liftedStroke = nil
            if let current = shared.stroke {
                if current.liftAt != 0 {
                    shared.liftedStroke = current
                } else {
                    previous += current.summary(endedAt: start) // Cancelled, never lifted.
                }
            }
            shared.strokeNumber += 1
            shared.stroke = BrushStrokeTiming(number: shared.strokeNumber, info: text, startedAt: start)
            let startsProbe = !shared.strokeProbeStarted
            shared.strokeProbeStarted = true
            return (previous, startsProbe)
        }
        // The main-thread probe runs from the first stroke on while the log is on.
        if startsProbe { shared.startMainProbe() }
        if !previous.isEmpty { BrushTimingLog.emit(previous) }
    }

    /// One `DryGrainField.update` that did work: its steps and counters, kept for the
    /// stroke's next shown frame (`-BrushTimingLog` only).
    static func dryGrainsUpdated(_ counts: DryUpdateCounts) {
        guard BrushTimingLog.isEnabled else { return }
        shared.locked {
            guard shared.stroke?.liftAt == 0 else { return }
            if shared.stroke?.pendingUpdate == nil { shared.stroke?.pendingUpdate = DryUpdateCounts() }
            shared.stroke?.pendingUpdate?.add(counts)
        }
    }

    /// The finger lifted; the next committed frame closes the stroke's summary.
    static func strokeLifted() {
        guard BrushTimingLog.isEnabled else { return }
        let time = now()
        shared.locked {
            if shared.stroke?.liftAt == 0 { shared.stroke?.liftAt = time }
        }
    }

    /// How the lasso preview is drawn: exact or approximate textures (with their scales),
    /// preparing, or replay of the document per move (and why). Kept until the next change.
    /// Zoom tile state of the canvas (`WatchCanvasView.reportTiles`).
    static func setZoomTiles(_ text: String) {
        guard isRecording else { return }
        shared.locked { shared.zoomTilePath = text }
    }

    static func setSelectionPath(_ text: String) {
        guard isRecording else { return }
        shared.locked { shared.selectionPath = text }
    }

    private func record(_ span: RenderSpan, _ value: UInt64) {
        locked {
            spans[span.rawValue].add(value)
            if span == .queue { lastQueueNS = value }
            if span == .input, stroke?.liftAt == 0 { stroke?.input.add(value) }
            let time = Self.now()
            guard shape.isOpen(time), shape.liftAt == 0 else { return }
            switch span {
            case .shapeLayer:
                shape.layerMS = Self.ms(value)
                shape.layerAtMS = Self.ms(time &- shape.snapAt)
            case .shapePreview:
                shape.previews += 1
                shape.previewMaxMS = max(shape.previewMaxMS, Self.ms(value))
            default: break
            }
        }
    }

    /// Shown only while a pencil or pastel stroke was drawn in the window.
    /// Per-frame averages: tiles, grains built/reused, coverage probes, contour rebuilds.
    private func dryLines(_ ms: (RenderSpan) -> String) -> [String] {
        guard dryFrames > 0 else { return [] }
        func perFrame(_ value: Int) -> String { String(format: "%.0f", Double(value) / Double(dryFrames)) }
        return [
            (dryPixel ? "dry·px " : dryIncremental ? "dry·inc " : "dry·old ") + [RenderSpan.dryUpdate, .dryGrains, .dryDraw, .dryPublish].map(ms).joined(separator: " "),
            "pts \(perFrame(drySamples)) · tiles \(perFrame(dryTiles)) · grains \(perFrame(dryGrainsBuilt)) new"
                + " \(perFrame(dryGrainHits)) \(dryPixel ? "drawn" : "hit")",
        ]
    }

    private func locked<T>(_ body: () -> T) -> T {
        lock.lock(); defer { lock.unlock() }
        return body()
    }

    /// Running total of `span`, ns, for a caller timing its own work by difference
    /// (`TimelapseDebug`). The canvas HUD's `snapshot()` resets it.
    func totalNS(_ span: RenderSpan) -> UInt64 {
        locked { spans[span.rawValue].total }
    }

    func snapshot() -> String {
        let changed = RenderStageSwitches.shared.changedCount
        return locked {
            let now = Self.now()
            let seconds = max(0.001, Double(now &- windowStart) / 1_000_000_000)
            func rate(_ count: Int) -> String { String(format: "%.0f", Double(count) / seconds) }
            func ms(_ span: RenderSpan) -> String {
                "\(span.label) " + String(format: "%.1f", spans[span.rawValue].averageMS)
            }
            let frame = spans[RenderSpan.render.rawValue]
            let input = spans[RenderSpan.input.rawValue]
            func avgMax(_ value: Accumulator) -> String {
                String(format: "%.0f/%.0f", value.averageMS, value.maximumMS)
            }
            func avg(_ span: RenderSpan) -> String { String(format: "%.0f", spans[span.rawValue].averageMS) }
            // Frame = renderer work + waiting for the main thread after it + the rest
            // (hop to the renderer, setup on the main actor).
            let rest = max(0, frame.averageMS - spans[RenderSpan.work.rawValue].averageMS
                           - spans[RenderSpan.back.rawValue].averageMS)
            let busy = Double(mainSlices.total) / 1_000_000 / seconds / 10 // percent
            var extra: [String] = []
            for span in [RenderSpan.committed, .history, .composite] where spans[span.rawValue].averageMS >= 0.5 {
                extra.append(ms(span))
            }
            let tiles = shownFrames == 0 ? "—" : String(format: "%.0f/%d", Double(shownTiles) / Double(shownFrames), shownTilesMax)
            let text = ([
                "FPS \(rate(liveFrames)) live \(rate(committedFrames)) commit · drop \(coalescedFrames) · in \(rate(input.count))/s"
                    + (changed > 0 ? " · custom \(changed)" : ""),
                "e2e \(avgMax(endToEnd)) · ev \(avg(.event)) · q \(avg(.queue)) · in " + String(format: "%.1f", input.averageMS),
                "frame \(avgMax(frame)) = work \(avg(.work)) + back \(avg(.back)) + " + String(format: "%.0f", rest),
                String(format: "main busy %.0f%% · slice ", busy) + avgMax(mainSlices) + " · lag " + avgMax(mainLag),
                "pub→idle \(avgMax(publishToIdle)) · tiles \(tiles) · body \(rate(bodies[RenderCounter.raster.rawValue]))"
                    + "/\(rate(bodies[RenderCounter.canvas.rawValue]))/\(rate(bodies[RenderCounter.screen.rawValue]))",
            ] + (extra.isEmpty ? [] : [extra.joined(separator: " ") + " · \(path)"])
              + (selectionPath.isEmpty ? [] : ["lasso " + selectionPath])
              + (zoomTilePath.isEmpty ? [] : ["zt " + zoomTilePath])
              + dryLines(ms)
              + shapeLines()).joined(separator: "\n")
            spans = Array(repeating: Accumulator(), count: RenderSpan.allCases.count)
            latency = Accumulator()
            endToEnd = Accumulator()
            liveFrames = 0
            committedFrames = 0
            coalescedFrames = 0
            bodies = Array(repeating: 0, count: RenderCounter.allCases.count)
            mainLag = Accumulator()
            mainSlices = Accumulator()
            publishToIdle = Accumulator()
            shownTiles = 0; shownTilesMax = 0; shownFrames = 0
            dryFrames = 0; drySamples = 0; dryTiles = 0; dryGrainsBuilt = 0
            dryGrainHits = 0; dryProbes = 0; dryContours = 0
            windowStart = now
            return text
        }
    }
}

// MARK: - Per-stroke console log

/// Per-stroke timing in the Xcode console, lines prefixed `BRUSH #n` (filter the console
/// by `BRUSH`). Off unless the app is launched with `-BrushTimingLog YES`: the
/// "Brush Profiling" scheme passes it in Release, where Swift loops run at shipping speed
/// (Debug -Onone inflates the grain stages several times). Every brush is logged, so
/// pencil and pastel can be compared with monoline under the same conditions.
/// Times in ms; one summary per stroke, printed when its committed ink is shown:
/// - head: brush, width, opacity, zoom, zoom tiles, layers, strokes in the document; render paths.
/// - time: finger down → lift; touches handled (rate, handler avg/max, touch event age avg);
///   live frames shown (rate), frames replaced before rendering (drop); gaps between shown
///   frames over 25 / 50 ms, the longest, and finger down → first frame.
/// - avg/p90/max: e2e touch → frame shown; renderer work; queue wait; wait for the main
///   thread after the work.
/// - dry (pencil/pastel): per-frame averages of the stages and counters, frames that
///   redrew the whole stroke (full), dry buffer starts (count, total, max).
/// - quarters: the gesture cut in four by time: work / e2e / frames / grains drawn in each,
///   to see cost growing with the stroke's length.
/// - main: probe wait max, busy share and longest busy slice of the main thread.
/// - lift: lift → committed ink shown, its renderer work, how the ink was made.
/// - slow: the three slowest frames (work over 16 ms): index, time from finger down, parts.
nonisolated enum BrushTimingLog {
    static let isEnabled = UserDefaults.standard.bool(forKey: "BrushTimingLog")
    static let logger = Logger(subsystem: "com.deniskolchev.paintanytime.canvas", category: "brush")

    static func emit(_ lines: [String]) {
        for line in lines { logger.notice("\(line, privacy: .public)") }
    }

    /// Milliseconds: one decimal under 10, whole above. No String(format:): its Int
    /// specifiers failed at run time on the watch (arm64_32).
    static func ms(_ ns: UInt64) -> String { ms(Double(ns) / 1_000_000) }
    static func ms(_ value: Double) -> String {
        guard value.isFinite else { return "—" }
        if value >= 10 { return String(Int(value.rounded())) }
        return String((value * 10).rounded() / 10)
    }

    struct Stat {
        var total: UInt64 = 0
        var count = 0
        var maximum: UInt64 = 0
        mutating func add(_ value: UInt64) { total &+= value; count += 1; maximum = max(maximum, value) }
        var average: UInt64 { count == 0 ? 0 : total / UInt64(count) }
    }
}

/// Inside one or more `DryGrainField.update` calls: time per step and what each step did.
/// 1 register: new polygons into the 2 pt probe tiles. 2 own: cells inside new polygons
/// (visited, of them by corner fans; claimed empty cells; cells a segment took from a fan).
/// 3 cover: cells within the feather of new polygons (visited; with probes left to test;
/// whose probe bits changed). 4 rebuild: touched cells (owner rebuilt, of them safely inside
/// vs probed 8× again; grains whose drawn band or outline changed).
nonisolated struct DryUpdateCounts {
    var calls = 0
    var resets = 0
    var reset = false
    var segments = 0, joins = 0
    var registerNS: UInt64 = 0, ownNS: UInt64 = 0, coverNS: UInt64 = 0, rebuildNS: UInt64 = 0
    var ownVisited = 0, ownVisitedJoin = 0, claimed = 0, takenFromJoin = 0
    var coverVisited = 0, coverTested = 0, coverChanged = 0
    var touched = 0, baseBuilt = 0, safelyInside = 0, probedAll = 0, changed = 0
    var rebuildSplit = DryRebuildSplit()

    mutating func add(_ other: DryUpdateCounts) {
        calls += max(1, other.calls)
        resets += other.resets + (other.reset ? 1 : 0)
        segments += other.segments; joins += other.joins
        registerNS &+= other.registerNS; ownNS &+= other.ownNS
        coverNS &+= other.coverNS; rebuildNS &+= other.rebuildNS
        ownVisited += other.ownVisited; ownVisitedJoin += other.ownVisitedJoin
        claimed += other.claimed; takenFromJoin += other.takenFromJoin
        coverVisited += other.coverVisited; coverTested += other.coverTested; coverChanged += other.coverChanged
        touched += other.touched; baseBuilt += other.baseBuilt; safelyInside += other.safelyInside
        probedAll += other.probedAll; changed += other.changed
        rebuildSplit.add(other.rebuildSplit)
    }

    /// "reg 0.2 own 3.1 cover 6.0 rebuild 4.2 · poly 2s+2j · own 5200(j 3100) +900 ←0
    ///  · cover 9000/1200 Δ300 · touched 1200 base 900 (safe 600, probe 300) Δ1100".
    var text: String {
        typealias L = BrushTimingLog
        return "reg \(L.ms(registerNS)) own \(L.ms(ownNS)) cover \(L.ms(coverNS)) rebuild \(L.ms(rebuildNS))"
            + " · poly \(segments)s+\(joins)j\(resets > 0 ? " RESET×\(resets)" : "")"
            + " · own \(ownVisited)(j \(ownVisitedJoin)) +\(claimed) ←\(takenFromJoin)"
            + " · cover \(coverVisited)/\(coverTested) Δ\(coverChanged)"
            + " · touched \(touched) base \(baseBuilt) (safe \(safelyInside), probe \(probedAll)) Δ\(changed)"
            + " · " + rebuildSplit.text(rebuildNS: rebuildNS, touched: touched, built: baseBuilt, probed: probedAll)
    }

    /// Per-frame average of `frames` frames.
    func divided(by frames: Int) -> DryUpdateCounts {
        let n = max(1, frames), u = UInt64(n)
        var out = DryUpdateCounts()
        out.calls = calls / n; out.resets = resets
        out.segments = segments / n; out.joins = joins / n
        out.registerNS = registerNS / u; out.ownNS = ownNS / u; out.coverNS = coverNS / u; out.rebuildNS = rebuildNS / u
        out.ownVisited = ownVisited / n; out.ownVisitedJoin = ownVisitedJoin / n
        out.claimed = claimed / n; out.takenFromJoin = takenFromJoin / n
        out.coverVisited = coverVisited / n; out.coverTested = coverTested / n; out.coverChanged = coverChanged / n
        out.touched = touched / n; out.baseBuilt = baseBuilt / n; out.safelyInside = safelyInside / n
        out.probedAll = probedAll / n; out.changed = changed / n
        out.rebuildSplit = rebuildSplit.divided(by: n)
        return out
    }
}

/// Work of `DryPixelFill` in one frame (`-BrushTimingLog`).
nonisolated struct DryRasterCounts {
    /// Work boxes (one per changed 32 px tile) and their pixels.
    var boxes = 0, boxPixels = 0
    /// Sample rows (8 per pixel) walked by grain quads.
    var rows = 0

    mutating func add(_ other: DryRasterCounts) {
        boxes += other.boxes; boxPixels += other.boxPixels; rows += other.rows
    }

    /// "boxes 12 (9800 px) rows 160000 (17/quad, 0.05µs/row) 0.9µs/quad".
    func text(frames: Int, grainNS: UInt64, quads: Int) -> String {
        let n = max(1, frames)
        func micro(_ ns: UInt64, _ count: Int) -> String {
            guard count > 0 else { return "—" }
            return String((Double(ns) / Double(count) / 10).rounded() / 100) + "µs"
        }
        let perQuad = quads > 0 ? String(rows / quads) : "—"
        return "boxes \(boxes / n) (\(boxPixels / n) px) rows \(rows / n) (\(perQuad)/quad, \(micro(grainNS, rows))/row)"
            + " \(micro(grainNS, quads))/quad"
    }
}

/// Where step 3 of `DryGrainField.update` (rebuild) spends its time, from clock laps per cell.
nonisolated struct DryRebuildSplit {
    /// Chunk lookup, cell read, seed and center.
    var lookNS: UInt64 = 0
    /// `OwnerBase` for a new owner polygon, `owners` times.
    var ownerNS: UInt64 = 0
    var owners = 0
    /// `buildBase`: outline, paper gap, pigment.
    var baseNS: UInt64 = 0
    /// `probeAll` for fresh cells near the edge.
    var probeNS: UInt64 = 0
    /// Coverage table, band and the cell write back.
    var bandNS: UInt64 = 0
    /// Change test and bucket insert.
    var markNS: UInt64 = 0
    /// One clock read; each lap above includes one.
    var clockNS: UInt64 = 0
    /// `probeAll`: polygon tests, those Core Graphics decided, tile scans and candidates listed.
    var probeTests = 0, probePaths = 0, probeScans = 0, probeCandidates = 0

    mutating func add(_ other: DryRebuildSplit) {
        lookNS &+= other.lookNS; ownerNS &+= other.ownerNS; owners += other.owners
        baseNS &+= other.baseNS; probeNS &+= other.probeNS
        bandNS &+= other.bandNS; markNS &+= other.markNS
        clockNS = max(clockNS, other.clockNS)
        probeTests += other.probeTests; probePaths += other.probePaths
        probeScans += other.probeScans; probeCandidates += other.probeCandidates
    }

    func divided(by n: Int) -> DryRebuildSplit {
        let u = UInt64(max(1, n))
        var out = self
        out.lookNS /= u; out.ownerNS /= u; out.owners = owners / max(1, n)
        out.baseNS /= u; out.probeNS /= u; out.bandNS /= u; out.markNS /= u
        let m = max(1, n)
        out.probeTests = probeTests / m; out.probePaths = probePaths / m
        out.probeScans = probeScans / m; out.probeCandidates = probeCandidates / m
        return out
    }

    /// "split look 0.8 owner 0.1×3 base 2.9 (0.9µs) probe 1.2 (1.4µs) band 0.4 mark 0.3 · other 0.2 · clk 42ns".
    func text(rebuildNS: UInt64, touched: Int, built: Int, probed: Int) -> String {
        typealias L = BrushTimingLog
        func perCell(_ ns: UInt64, _ count: Int) -> String {
            guard count > 0 else { return "—" }
            return String((Double(ns) / Double(count) / 100).rounded() / 10) + "µs"
        }
        let laps = lookNS &+ ownerNS &+ baseNS &+ probeNS &+ bandNS &+ markNS
        let other = rebuildNS > laps ? rebuildNS - laps : 0
        return "split look \(L.ms(lookNS)) (\(perCell(lookNS, touched)))"
            + " owner \(L.ms(ownerNS))×\(owners)"
            + " base \(L.ms(baseNS)) (\(perCell(baseNS, built)))"
            + " probe \(L.ms(probeNS)) (\(perCell(probeNS, probed)))"
            + " [test \(probeTests) cg \(probePaths) scan \(probeScans)×\(probeScans > 0 ? probeCandidates / probeScans : 0)]"
            + " band \(L.ms(bandNS)) (\(perCell(bandNS, touched)))"
            + " mark \(L.ms(markNS)) (\(perCell(markNS, touched)))"
            + " other \(L.ms(other)) · clk \(clockNS)ns"
    }
}

/// One stroke from finger down to its committed ink, kept by `RenderDiagnostics` under its lock.
nonisolated struct BrushStrokeTiming {
    struct Dry {
        var prep, update, grain, fill, publish: UInt64
        var samples, tiles, grains, drawn, probes: Int
        var full, pixel, incremental: Bool
        var raster = DryRasterCounts()
    }

    struct Frame {
        /// Shown, ns after finger down.
        var at: UInt64
        var e2e: UInt64
        var work: UInt64
        var queue: UInt64
        var back: UInt64
        /// Dry buffer start inside this frame's work.
        var begin: UInt64
        var dry: Dry?
        var update: DryUpdateCounts?
    }

    let number: Int
    let info: String
    let startedAt: UInt64
    var liftAt: UInt64 = 0
    var input = BrushTimingLog.Stat()
    var eventAge = BrushTimingLog.Stat()
    var frames: [Frame] = []
    var drops = 0
    var screenTilesMax = 0
    var paths: Set<String> = []
    var pendingDry: Dry?
    var pendingUpdate: DryUpdateCounts?
    var pendingBeginNS: UInt64 = 0
    var begins = BrushTimingLog.Stat()
    var mainLag = BrushTimingLog.Stat()
    var mainSlices = BrushTimingLog.Stat()
    var commit = ""
    var inkNS: UInt64?
    var inkWorkNS: UInt64 = 0

    init(number: Int, info: String, startedAt: UInt64) {
        self.number = number
        self.info = info
        self.startedAt = startedAt
    }

    mutating func addFrame(publishedAt: UInt64, eventAt: UInt64, work: UInt64, queue: UInt64, back: UInt64,
                           screenTiles: Int) {
        frames.append(Frame(at: publishedAt &- min(publishedAt, startedAt),
                            e2e: eventAt != 0 && publishedAt > eventAt ? publishedAt &- eventAt : 0,
                            work: work, queue: queue, back: back, begin: pendingBeginNS, dry: pendingDry,
                            update: pendingUpdate))
        pendingDry = nil
        pendingUpdate = nil
        pendingBeginNS = 0
        screenTilesMax = max(screenTilesMax, screenTiles)
    }

    func summary(endedAt: UInt64) -> [String] {
        typealias L = BrushTimingLog
        let tag = "BRUSH #\(number)"
        let liveEnd = liftAt != 0 ? liftAt : endedAt
        let durationNS = liveEnd &- min(liveEnd, startedAt)
        let duration = Double(durationNS) / 1_000_000_000
        func rate(_ count: Int) -> String { duration > 0 ? String(Int((Double(count) / duration).rounded())) : "—" }
        func stats(_ values: [UInt64]) -> String {
            let sorted = values.filter { $0 > 0 }.sorted()
            guard let last = sorted.last else { return "—" }
            let total = sorted.reduce(UInt64(0), &+)
            let p90 = sorted[min(sorted.count - 1, sorted.count * 9 / 10)]
            return "\(L.ms(total / UInt64(sorted.count)))/\(L.ms(p90))/\(L.ms(last))"
        }
        // Gaps between shown live frames; the first frame's own delay is reported apart.
        var gaps: [UInt64] = []
        for index in frames.indices.dropFirst() { gaps.append(frames[index].at &- frames[index - 1].at) }
        let hitches = gaps.filter { $0 > 25_000_000 }.count
        let long = gaps.filter { $0 > 50_000_000 }.count

        var lines = [
            "\(tag) \(info) · \(paths.sorted().joined(separator: "+"))",
            "\(tag) time \(L.ms(durationNS))"
                + " · touches \(input.count) (\(rate(input.count))/s, handler \(L.ms(input.average))/\(L.ms(input.maximum)),"
                + " age \(L.ms(eventAge.average)))"
                + " · frames \(frames.count) (\(rate(frames.count))/s) drop \(drops)"
                + " · gaps >25 \(hitches) >50 \(long) max \(L.ms(gaps.max() ?? 0))"
                + " · first \(frames.first.map { L.ms($0.at) } ?? "—")",
            "\(tag) avg/p90/max e2e \(stats(frames.map(\.e2e))) · work \(stats(frames.map(\.work)))"
                + " · q \(stats(frames.map(\.queue))) · back \(stats(frames.map(\.back)))",
        ]

        let dry = frames.compactMap(\.dry)
        if !dry.isEmpty || begins.count > 0 {
            let n = max(1, dry.count)
            func avg(_ value: (Dry) -> UInt64) -> String { L.ms(dry.reduce(UInt64(0)) { $0 &+ value($1) } / UInt64(n)) }
            func perFrame(_ value: (Dry) -> Int) -> String { String(dry.reduce(0) { $0 + value($1) } / n) }
            let pixel = dry.last?.pixel ?? false
            let mode = dry.last.map { $0.pixel ? "px" : $0.incremental ? "inc" : "old" } ?? "—"
            lines.append("\(tag) dry·\(mode) per frame prep \(avg(\.prep)) upd \(avg(\.update)) grain \(avg(\.grain))"
                + " fill \(avg(\.fill)) pub \(avg(\.publish)) · pts \(perFrame(\.samples)) tiles \(perFrame(\.tiles))"
                + " grains \(perFrame(\.grains)) new \(perFrame(\.drawn)) \(pixel ? "drawn" : "hit")"
                + " probes \(perFrame(\.probes)) · full \(dry.filter(\.full).count)/\(dry.count)"
                + " · begin \(begins.count)× \(L.ms(begins.total)) max \(L.ms(begins.maximum))")
            if pixel {
                var raster = DryRasterCounts()
                for frame in dry { raster.add(frame.raster) }
                lines.append("\(tag) raster per frame " + raster.text(frames: n, grainNS: dry.reduce(UInt64(0)) { $0 &+ $1.grain },
                                                                     quads: dry.reduce(0) { $0 + $1.drawn }))
            }
        }

        let updates = frames.compactMap(\.update)
        if !updates.isEmpty {
            var total = DryUpdateCounts()
            for update in updates { total.add(update) }
            lines.append("\(tag) upd per frame " + total.divided(by: updates.count).text)
            // The first three updated frames: where the start of a stroke spends its time.
            for (index, frame) in frames.enumerated() where frame.update != nil {
                guard let update = frame.update, index < 3 else { break }
                lines.append("\(tag) upd #\(index) +\(L.ms(frame.at)) pts \(frame.dry?.samples ?? 0) " + update.text)
            }
        }

        if frames.count >= 8, let lastAt = frames.last?.at {
            let span = max(1, lastAt)
            var parts = Array(repeating: [Frame](), count: 4)
            for frame in frames { parts[min(3, Int(frame.at * 4 / span))].append(frame) }
            func column(_ value: (Frame) -> UInt64) -> String {
                parts.map { part in
                    part.isEmpty ? "—" : L.ms(part.reduce(UInt64(0)) { $0 &+ value($1) } / UInt64(part.count))
                }.joined(separator: " ")
            }
            var text = "\(tag) quarters work \(column(\.work)) · e2e \(column(\.e2e))"
                + " · frames \(parts.map { String($0.count) }.joined(separator: " "))"
            if !dry.isEmpty {
                text += " · drawn " + parts.map { part in
                    let parts = part.compactMap(\.dry)
                    return parts.isEmpty ? "—" : String(parts.reduce(0) { $0 + $1.drawn } / parts.count)
                }.joined(separator: " ")
            }
            lines.append(text)
        }

        let busy = duration > 0 ? Int((Double(mainSlices.total) / 1_000_000_000 / duration * 100).rounded()) : 0
        lines.append("\(tag) main lag max \(L.ms(mainLag.maximum)) · busy \(busy)% slice max \(L.ms(mainSlices.maximum))"
            + " · screen tiles max \(screenTilesMax)")
        lines.append("\(tag) lift ink " + (inkNS.map { "+\(L.ms($0)) work \(L.ms(inkWorkNS))" } ?? "— (not shown)")
            + (commit.isEmpty ? "" : " · \(commit)"))

        // The three slowest frames (work over 16 ms), one line each: os_log truncates long lines.
        let slow = frames.enumerated().sorted { $0.element.work > $1.element.work }.prefix(3)
        for item in slow where item.element.work > 16_000_000 {
            let frame = item.element
            var text = "\(tag) slow #\(item.offset) +\(L.ms(frame.at)) work \(L.ms(frame.work))"
            if frame.begin > 0 { text += " begin \(L.ms(frame.begin))" }
            if let dry = frame.dry {
                text += " (upd \(L.ms(dry.update)) grain \(L.ms(dry.grain)) fill \(L.ms(dry.fill))"
                    + " pub \(L.ms(dry.publish)) pts \(dry.samples) tiles \(dry.tiles) drawn \(dry.drawn)"
                    + (dry.full ? " FULL)" : ")")
                if dry.pixel { text += " · " + dry.raster.text(frames: 1, grainNS: dry.grain, quads: dry.drawn) }
            }
            if let update = frame.update { text += " · " + update.text }
            lines.append(text)
        }
        return lines
    }
}
