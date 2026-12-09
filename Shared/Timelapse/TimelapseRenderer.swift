import CoreGraphics
import Dispatch
#if DEBUG
import Darwin
import os
#endif

/// Renders timelapse frames off the main actor. Its own layer cache is kept from frame to
/// frame, so playing forward appends only the strokes new to each frame; going back
/// replays the layers that shrank.
actor TimelapseRenderer {
    private let layers = WatchBitmapRenderer.LayerCache()

    #if DEBUG
    /// `TimelapseDebug`: where the last `render` spent its time, and the layer cache's
    /// running counts.
    nonisolated struct Timing: Sendable {
        var documentMS = 0.0
        var layersMS = 0.0
        var frameMS = 0.0
        var replayedStrokes = 0
        var compositeBuilds = 0
        var compressedInkHits = 0
        /// Strokes drawn for this frame, their time, and the slowest one (`StrokeTimings`).
        var strokes = StrokeTimings.Summary()
        /// CPU time this thread spent on the layers. Far below `layersMS`: the thread
        /// waited (other work on the cores, memory the system had to supply).
        var layersCPUMS = 0.0
        /// The app's page faults and page-ins while the layers rendered (whole process).
        var faults = 0
        var pageins = 0
        /// Memory left before the app's limit after the frame, MiB.
        var headroomMiB = 0.0
    }

    /// The app's page faults and page-ins so far.
    nonisolated private static func taskEvents() -> (faults: Int, pageins: Int) {
        var info = task_events_info()
        var count = mach_msg_type_number_t(MemoryLayout<task_events_info>.size / MemoryLayout<natural_t>.size)
        let result = withUnsafeMutablePointer(to: &info) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                task_info(mach_task_self_, task_flavor_t(TASK_EVENTS_INFO), $0, &count)
            }
        }
        guard result == KERN_SUCCESS else { return (0, 0) }
        return (Int(info.faults), Int(info.pageins))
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

    func render(_ sequence: TimelapseSequence, frame: Int, size: CGSize, scale: CGFloat) -> CGImage? {
        #if DEBUG
        let measuring = TimelapseDebug.isEnabled
        let started = measuring ? DispatchTime.now().uptimeNanoseconds : 0
        #endif
        let document = sequence.document(atFrame: frame)
        #if DEBUG
        let built = measuring ? DispatchTime.now().uptimeNanoseconds : 0
        #endif
        guard !Task.isCancelled else { return nil }
        #if DEBUG
        if measuring { StrokeTimings.shared.begin() }
        let cpuStarted = measuring ? clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID) : 0
        let eventsStarted = measuring ? Self.taskEvents() : (faults: 0, pageins: 0)
        #endif
        let layered = WatchBitmapRenderer.render(document: document, size: size, scale: scale,
                                                 cache: layers, checkerboard: true)
        #if DEBUG
        let strokes = measuring ? StrokeTimings.shared.end() : StrokeTimings.Summary()
        let cpuMS = measuring ? Double(clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID) - cpuStarted) / 1e6 : 0
        let events = measuring ? Self.taskEvents() : (faults: 0, pageins: 0)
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
                                    replayedStrokes: layers.replayedStrokeCount,
                                    compositeBuilds: layers.compositeBuildCount,
                                    compressedInkHits: layers.compressedInkHits,
                                    strokes: strokes,
                                    layersCPUMS: cpuMS,
                                    faults: events.faults - eventsStarted.faults,
                                    pageins: events.pageins - eventsStarted.pageins,
                                    headroomMiB: Double(os_proc_available_memory()) / 1_048_576)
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
