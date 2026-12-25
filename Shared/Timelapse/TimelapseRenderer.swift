import CoreGraphics
import Dispatch
import Foundation
import os
#if DEBUG
import Darwin
#endif

/// Renders timelapse frames off the main actor. Its own layer cache is kept from frame to
/// frame, so playing forward appends only the strokes new to each frame; going back
/// replays the layers that shrank.
actor TimelapseRenderer {
    /// Plays forward: no Undo copies of whole inks (`previousInks`). Frames reuse the
    /// composites below and above the focus layer (`render(focusLayerID:)`); the ink
    /// budget follows the memory left (`inkBudget(pressured:)`).
    private let layers: WatchBitmapRenderer.LayerCache
    /// The system's memory warnings for this renderer's cache (the canvas's renderers have
    /// their own, `WatchArtworkRenderer.memoryPressure`).
    private let memoryPressure: DispatchSourceMemoryPressure
    /// After a memory warning the ink budget stays small for the rest of the playback.
    private var pressured = false

    /// `recordsPatches`: off only for the `TimelapseDebug.skipsPatches` measurement.
    init(recordsPatches: Bool = true) {
        layers = WatchBitmapRenderer.LayerCache(keepsPreviousInks: false, recordsPatches: recordsPatches,
                                                inkBudget: Self.inkBudget(pressured: false))
        let source = DispatchSource.makeMemoryPressureSource(eventMask: [.warning, .critical],
                                                             queue: .global(qos: .userInitiated))
        memoryPressure = source
        source.setEventHandler { [weak self, weak source] in
            guard let event = source?.data else { return }
            let critical = event.contains(.critical)
            Task { await self?.relieveMemoryPressure(critical: critical) }
        }
        source.resume()
    }

    deinit {
        memoryPressure.cancel()
    }

    /// Warning: drop the copies that only save work later and shrink the float inks to
    /// the small budget now. Critical: drop the inks too; layers replay as frames need them.
    private func relieveMemoryPressure(critical: Bool) {
        pressured = true
        layers.releaseSpareCopies()
        layers.setInkBudget(Self.inkBudget(pressured: true))
        if critical { layers.releaseInks() }
    }

    /// Float inks (16 B/px) the timelapse keeps uncompressed, read again before each frame
    /// so it follows the memory left. A frame needs the float inks of the focus layer's
    /// clipping group (the layers above it come from `upperComposite`); the others only
    /// save a restore when the focus moves. Below the inks a frame needed, each frame
    /// restored ~20 of 24 layers from LZ4 (iPhone 15 Pro Max: ~100 ms of a 110 ms frame,
    /// 2026-12-09). The iPhone leaves the app gigabytes: a quarter of what is free now, up
    /// to 512 MB, never below the canvas's budget. The watch keeps the canvas's budget.
    /// After a memory warning: half the canvas's budget everywhere.
    nonisolated static func inkBudget(pressured: Bool) -> Int {
        let canvas = WatchBitmapRenderer.LayerCache.inkByteLimit
        if pressured { return canvas / 2 }
        #if os(iOS) && !targetEnvironment(simulator)
        let ceiling = 512 * 1024 * 1024
        let share = Int(Double(os_proc_available_memory()) * 0.25)
        return max(canvas, min(ceiling, share))
        #else
        return canvas
        #endif
    }

    #if DEBUG
    /// `TimelapseDebug`: where the last `render` spent its time, and the layer cache's
    /// running counts.
    nonisolated struct Timing: Sendable {
        var documentMS = 0.0
        var layersMS = 0.0
        var frameMS = 0.0
        /// Inside `layersMS`: producing each layer's ink (its new strokes included,
        /// `strokes.totalMS`) and compositing the layers into the frame.
        var committedMS = 0.0
        var compositeMS = 0.0
        var replayedStrokes = 0
        var compositeBuilds = 0
        /// Composites of the layers above the focus built so far (`upperComposite`).
        var upperBuilds = 0
        var compressedInkHits = 0
        /// Strokes drawn for this frame, their time, and the slowest one (`StrokeTimings`).
        var strokes = StrokeTimings.Summary()
        /// CPU time this thread spent on the layers. Far below `layersMS`: the thread
        /// waited (other work on the cores, memory the system had to supply).
        var layersCPUMS = 0.0
        /// The app's page faults and page-ins while the layers rendered (whole process).
        var faults = 0
        var pageins = 0
        /// The app's context switches while the layers rendered (whole process).
        var switches = 0
        /// CPU time of the app's other threads meanwhile: high, the renderer competed
        /// with the app's own work; low while the thread waited, the system held it.
        var otherCPUMS = 0.0
        /// Memory left before the app's limit after the frame, MiB.
        var headroomMiB = 0.0
        /// The layer cache's memory after the frame, MiB: current inks, compressed inks,
        /// Undo copies, Undo/Redo patches, composite.
        var cacheMiB = (inks: 0.0, compressed: 0.0, previous: 0.0, patches: 0.0, composite: 0.0)
        /// The layer cache's budget for float inks, MiB (`inkBudget`).
        var inkBudgetMiB = 0.0
    }

    /// The app's page faults and page-ins so far.
    nonisolated private static func taskEvents() -> (faults: Int, pageins: Int, switches: Int) {
        var info = task_events_info()
        var count = mach_msg_type_number_t(MemoryLayout<task_events_info>.size / MemoryLayout<natural_t>.size)
        let result = withUnsafeMutablePointer(to: &info) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                task_info(mach_task_self_, task_flavor_t(TASK_EVENTS_INFO), $0, &count)
            }
        }
        guard result == KERN_SUCCESS else { return (0, 0, 0) }
        return (Int(info.faults), Int(info.pageins), Int(info.csw))
    }

    nonisolated private static func mebibytes(
        _ bytes: (inks: Int, compressed: Int, previous: Int, patches: Int, composite: Int)
    ) -> (inks: Double, compressed: Double, previous: Double, patches: Double, composite: Double) {
        func mib(_ value: Int) -> Double { Double(value) / 1_048_576 }
        return (mib(bytes.inks), mib(bytes.compressed), mib(bytes.previous), mib(bytes.patches),
                mib(bytes.composite))
    }

    /// `RenderDiagnostics` totals of the ink and composite spans so far, ns.
    nonisolated private static func spanTotals() -> (committed: UInt64, composite: UInt64) {
        (RenderDiagnostics.shared.totalNS(.committed), RenderDiagnostics.shared.totalNS(.composite))
    }

    /// CPU time of the whole app so far, every thread, ms.
    nonisolated private static func processCPUMS() -> Double {
        var usage = rusage()
        guard getrusage(RUSAGE_SELF, &usage) == 0 else { return 0 }
        func ms(_ time: timeval) -> Double { Double(time.tv_sec) * 1000 + Double(time.tv_usec) / 1000 }
        return ms(usage.ru_utime) + ms(usage.ru_stime)
    }
    private(set) var lastTiming = Timing()

    /// `render` and where it spent its time, in one call: the player reads both without
    /// a second hop to this actor.
    func renderMeasured(_ sequence: TimelapseSequence, frame: Int, size: CGSize,
                        scale: CGFloat) -> (image: CGImage?, timing: Timing) {
        let image = render(sequence, frame: frame, size: size, scale: scale)
        return (image, lastTiming)
    }
    #endif

    /// The lowest layer, in compositing order, that the strokes new in `frame` go to:
    /// the layers under it are unchanged since the frame before and stay one cached
    /// composite. Without one (the first frame) every layer is composited, as before.
    /// Scrubbing away from the previous frame only costs that composite a rebuild.
    nonisolated private static func focusLayer(_ sequence: TimelapseSequence, frame: Int,
                                               document: CanvasDocument) -> UUID? {
        let new = sequence.stepCount(atFrame: frame - 1)..<sequence.stepCount(atFrame: frame)
        guard !new.isEmpty else { return nil }
        let changed = Set(sequence.steps[new].compactMap {
            document.layers.indices.contains($0.layer) ? document.layers[$0.layer].id : nil
        })
        return WatchBitmapRenderer.compositedLayers(document).first { changed.contains($0.layer.id) }?.layer.id
    }

    func render(_ sequence: TimelapseSequence, frame: Int, size: CGSize, scale: CGFloat) -> CGImage? {
        #if DEBUG
        let measuring = TimelapseDebug.isEnabled
        let started = measuring ? DispatchTime.now().uptimeNanoseconds : 0
        #endif
        layers.setInkBudget(Self.inkBudget(pressured: pressured))
        let document = sequence.document(atFrame: frame)
        #if DEBUG
        let built = measuring ? DispatchTime.now().uptimeNanoseconds : 0
        #endif
        guard !Task.isCancelled else { return nil }
        #if DEBUG
        if measuring { StrokeTimings.shared.begin() }
        let cpuStarted = measuring ? clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID) : 0
        let eventsStarted = measuring ? Self.taskEvents() : (faults: 0, pageins: 0, switches: 0)
        let processStarted = measuring ? Self.processCPUMS() : 0
        let spansStarted = measuring ? Self.spanTotals() : (committed: 0, composite: 0)
        #endif
        let layered = WatchBitmapRenderer.render(document: document, size: size, scale: scale,
                                                 cache: layers, checkerboard: true,
                                                 focusLayerID: Self.focusLayer(sequence, frame: frame,
                                                                               document: document))
        #if DEBUG
        let strokes = measuring ? StrokeTimings.shared.end() : StrokeTimings.Summary()
        let cpuMS = measuring ? Double(clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID) - cpuStarted) / 1e6 : 0
        let events = measuring ? Self.taskEvents() : (faults: 0, pageins: 0, switches: 0)
        let processMS = measuring ? Self.processCPUMS() - processStarted : 0
        let spansEnded = measuring ? Self.spanTotals() : (committed: 0, composite: 0)
        func spanMS(_ end: UInt64, _ start: UInt64) -> Double { end >= start ? Double(end - start) / 1e6 : 0 }
        #endif
        guard let image = layered, !Task.isCancelled else { return nil }
        #if DEBUG
        let rendered = measuring ? DispatchTime.now().uptimeNanoseconds : 0
        defer {
            if measuring {
                let ended = DispatchTime.now().uptimeNanoseconds
                lastTiming = Timing(documentMS: Double(built - started) / 1e6,
                                    layersMS: Double(rendered - built) / 1e6,
                                    frameMS: Double(ended - rendered) / 1e6,
                                    committedMS: spanMS(spansEnded.committed, spansStarted.committed),
                                    compositeMS: spanMS(spansEnded.composite, spansStarted.composite),
                                    replayedStrokes: layers.replayedStrokeCount,
                                    compositeBuilds: layers.compositeBuildCount,
                                    upperBuilds: layers.upperCompositeBuildCount,
                                    compressedInkHits: layers.compressedInkHits,
                                    strokes: strokes,
                                    layersCPUMS: cpuMS,
                                    faults: events.faults - eventsStarted.faults,
                                    pageins: events.pageins - eventsStarted.pageins,
                                    switches: events.switches - eventsStarted.switches,
                                    otherCPUMS: max(0, processMS - cpuMS),
                                    headroomMiB: Double(os_proc_available_memory()) / 1_048_576,
                                    cacheMiB: Self.mebibytes(layers.debugBytes),
                                    inkBudgetMiB: Double(layers.inkBudget) / 1_048_576)
            }
        }
        #endif
        // A cached render leaves the frame out; it lies over every layer, as on the canvas.
        guard let frame = document.frame,
              let output = WatchBitmapRenderer.makeDisplayContext(width: image.width, height: image.height)
        else { return image }
        output.draw(image, in: CGRect(x: 0, y: 0, width: image.width, height: image.height))
        WatchBitmapRenderer.drawFrame(frame, in: output, canvas: size, scale: scale, origin: .zero)
        return output.makeImage() ?? image
    }
}
