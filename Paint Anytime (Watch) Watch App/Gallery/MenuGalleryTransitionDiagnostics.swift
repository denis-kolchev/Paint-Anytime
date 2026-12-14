import Observation
import SwiftUI

/// Animated state of the menu → gallery transition, observed only where it is drawn.
@MainActor
@Observable
final class MenuGalleryTransitionState {
    var galleryOpacity: Double = 1
    /// The menu's system blur vanishes in one frame when its sheet is removed. The gallery
    /// carries its own blur and dim under the menu instead, then clears them gradually.
    var galleryBlur: CGFloat = 0
    var galleryDim: Double = 0
    var hidesMenuContent = false
    /// False while the gallery is only prewarmed under the menu: no Crown, no input.
    var galleryActive = true
    /// The grid has built its first tiles, so the transition will not stall on them.
    @ObservationIgnored private(set) var galleryReady = false
    @ObservationIgnored private var pendingStart: (@MainActor () -> Void)?

    /// A new gallery is being mounted invisibly, active or prewarmed.
    func prepareForMount(active: Bool) {
        galleryReady = false
        pendingStart = nil
        galleryOpacity = 0
        galleryBlur = Self.menuBlurRadius
        galleryDim = Self.menuDim
        hidesMenuContent = false
        galleryActive = active
    }

    /// Roughly the menu sheet's material over the gallery (tuned by eye on watch).
    static let menuBlurRadius: CGFloat = 20
    static let menuDim = 0.3

    func reset() {
        galleryReady = false
        pendingStart = nil
        galleryOpacity = 1
        galleryBlur = 0
        galleryDim = 0
        hidesMenuContent = false
        galleryActive = true
    }

    func markGalleryReady() {
        guard !galleryReady else { return }
        galleryReady = true
        MenuGalleryTransitionDiagnostics.shared.mark("ready")
        guard let start = pendingStart else { return }
        pendingStart = nil
        DispatchQueue.main.async { start() }
    }

    /// Runs `start` on the next run-loop turn once the grid is ready, or after `timeout`.
    func whenGalleryReady(timeout: Double, _ start: @escaping @MainActor () -> Void) {
        if galleryReady {
            DispatchQueue.main.async { start() }
            return
        }
        pendingStart = start
        DispatchQueue.main.asyncAfter(deadline: .now() + timeout) { [weak self] in
            guard let self, let start = self.pendingStart else { return }
            self.pendingStart = nil
            MenuGalleryTransitionDiagnostics.shared.mark("ready timeout")
            start()
        }
    }
}

/// Gives the Crown to the gallery when a prewarmed gallery becomes the active screen,
/// without making the gallery's own body depend on the flag.
struct GalleryActivationObserver: View {
    let state: MenuGalleryTransitionState
    let onActivate: () -> Void

    var body: some View {
        Color.clear
            .onChange(of: state.galleryActive) { _, active in
                if active { onActivate() }
            }
    }
}

/// Installs the gallery's toolbar only while the gallery is the active screen, reading
/// the flag here so the gallery's own body does not depend on it.
struct GalleryToolbarHost<Content: ToolbarContent>: View {
    let state: MenuGalleryTransitionState?
    @ToolbarContentBuilder var content: () -> Content

    var body: some View {
        Color.clear
            .allowsHitTesting(false)
            .accessibilityHidden(true)
            .toolbar {
                if state?.galleryActive ?? true { content() }
            }
    }
}

private struct GalleryIsHiddenKey: EnvironmentKey {
    static let defaultValue = false
}

extension EnvironmentValues {
    /// The canvas hides its gallery: fading it out after closing, or keeping it prewarmed.
    var galleryIsHidden: Bool {
        get { self[GalleryIsHiddenKey.self] }
        set { self[GalleryIsHiddenKey.self] = newValue }
    }
}

struct GalleryRevealOpacity: ViewModifier {
    let state: MenuGalleryTransitionState
    func body(content: Content) -> some View {
        content
            // Skipped entirely at zero, so the open gallery pays nothing for it.
            .blur(radius: state.galleryBlur, opaque: true)
            .overlay {
                if state.galleryDim > 0 {
                    Color.black.opacity(state.galleryDim).allowsHitTesting(false)
                }
            }
            .opacity(state.galleryOpacity)
    }
}

/// Timeline of the menu → gallery transition, in milliseconds from the tap,
/// plus frame gaps while it runs. Debug builds only; release calls do nothing.
@MainActor
@Observable
final class MenuGalleryTransitionDiagnostics {
    static let shared = MenuGalleryTransitionDiagnostics()
    #if DEBUG
    /// Separate from `GalleryDebug`, which also installs fixture images.
    nonisolated static let isEnabled = true
    #else
    nonisolated static let isEnabled = false
    #endif

    /// Only this flag is observed: it unpauses the HUD's frame clock. Only the HUD reads it.
    private(set) var isRecording = false
    /// The same flag, unobserved, for the recording calls. Tile and gallery bodies call them:
    /// reading `isRecording` there made every built tile re-render when a recording started
    /// (the first frame of each zoom) and again when it stopped.
    @ObservationIgnored private var recording = false
    /// Body evaluations and other calls during the recording, by name.
    @ObservationIgnored private var counts: [String: Int] = [:]
    /// Main-actor time spent in named work during the recording: total, slowest and count.
    @ObservationIgnored private var durations: [String: (total: Double, worst: Double, count: Int)] = [:]

    @ObservationIgnored private var run = 0
    /// The HUD's first line: the menu → gallery transition, or a grid ↔ 1:1 zoom.
    @ObservationIgnored private var title = "MENU→GALLERY"
    @ObservationIgnored private var start: Double = 0
    @ObservationIgnored private var events: [(String, Double)] = []
    @ObservationIgnored private var lastFrame: Double?
    @ObservationIgnored private var frames = 0
    @ObservationIgnored private var longFrames: [(at: Double, gap: Double)] = []
    /// By event index: a zoom repeats names (a second settle, a second restore).
    @ObservationIgnored private var firstFrameAfter: [Int: Double] = [:]
    @ObservationIgnored private var awaitingFrame: [Int] = []
    @ObservationIgnored private var tiles: [URL: String] = [:]
    @ObservationIgnored private var stopTask: Task<Void, Never>?
    @ObservationIgnored private var marked: Set<String> = []
    @ObservationIgnored private var loads = 0
    @ObservationIgnored private var loadSpan: (first: Double, last: Double)?

    private var now: Double { ProcessInfo.processInfo.systemUptime }
    private func ms(_ time: Double) -> Double { (time - start) * 1000 }

    /// `origin` names time zero: the Gallery tap, or the ⋯ menu's opening for the prewarm.
    func begin(origin: String = "tap", title: String = "MENU→GALLERY") {
        guard Self.isEnabled else { return }
        run += 1
        self.title = title
        start = now
        events = [(origin, 0)]
        lastFrame = nil
        frames = 0
        longFrames = []
        firstFrameAfter = [:]
        awaitingFrame = []
        tiles = [:]
        marked = []
        loads = 0
        loadSpan = nil
        counts = [:]
        durations = [:]
        isRecording = true
        recording = true
        stopTask?.cancel()
        stopTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(2))
            guard !Task.isCancelled else { return }
            self?.recording = false
            self?.isRecording = false
        }
    }

    /// `awaitsFrame` also records when the next frame after this event was drawn.
    func mark(_ name: String, awaitsFrame: Bool = false) {
        guard Self.isEnabled, recording else { return }
        events.append((name, ms(now)))
        if awaitsFrame { awaitingFrame.append(events.count - 1) }
    }

    func markOnce(_ name: String) {
        guard Self.isEnabled, recording, !marked.contains(name) else { return }
        marked.insert(name)
        mark(name, awaitsFrame: true)
    }

    /// A sharp thumbnail arrived on the main actor during the transition.
    func loadFinished() {
        guard Self.isEnabled, recording else { return }
        let time = ms(now)
        loads += 1
        loadSpan = (loadSpan?.first ?? time, time)
    }

    func note(_ name: String, value: Double) {
        guard Self.isEnabled, recording else { return }
        events.append((name, value))
    }

    /// What a grid tile showed during the transition: sharp, low-res preview or gray.
    func tile(_ url: URL, _ kind: String) {
        guard Self.isEnabled, recording else { return }
        tiles[url] = kind
    }

    /// Counts a body evaluation or call. Safe in bodies: reads nothing observed.
    func count(_ name: String) {
        GalleryTapProbe.shared.count(name)
        guard Self.isEnabled, recording else { return }
        counts[name, default: 0] += 1
    }

    /// The current uptime, for `measure(_:since:)`; zero (and free) when not recording.
    func clock() -> Double {
        guard (Self.isEnabled && recording) || GalleryTapProbe.shared.isRecording else { return 0 }
        return now
    }

    /// Adds the main-actor time since `start` (from `clock()`) to `name`.
    func measure(_ name: String, since start: Double) {
        guard start > 0 else { return }
        let elapsed = (now - start) * 1000
        GalleryTapProbe.shared.measure(name, ms: elapsed)
        guard Self.isEnabled, recording else { return }
        let previous = durations[name] ?? (0, 0, 0)
        durations[name] = (previous.total + elapsed, max(previous.worst, elapsed), previous.count + 1)
    }

    /// Called by every HUD on every frame; two HUDs in one frame count once.
    func frame() {
        guard Self.isEnabled, recording else { return }
        let time = now
        if let lastFrame {
            let gap = (time - lastFrame) * 1000
            guard gap > 4 else { return }
            if gap > 25 { longFrames.append((ms(time), gap)) }
        }
        lastFrame = time
        frames += 1
        for index in awaitingFrame { firstFrameAfter[index] = ms(time) }
        awaitingFrame = []
    }

    var text: String {
        guard run > 0 else { return "menu→gallery: tap Gallery" }
        var lines = ["\(title) #\(run)\(isRecording ? " ●" : "")"]
        // A long zoom (repeated settles and restores) keeps its first 3 and last 8 events,
        // so the panel still fits on the watch screen.
        for (index, (name, value)) in events.enumerated() {
            if events.count > 11, index >= 3, index < events.count - 8 {
                if index == 3 { lines.append("… \(events.count - 11) more") }
                continue
            }
            var line = name.padding(toLength: 10, withPad: " ", startingAt: 0) + String(format: "%5.0f", value)
            if let drawn = firstFrameAfter[index] { line += String(format: " →frame %.0f", drawn) }
            lines.append(line)
        }
        let worst = longFrames.max { $0.gap < $1.gap }
        lines.append(String(format: "frames %d  long>25ms %d", frames, longFrames.count))
        if let worst { lines.append(String(format: "worst %.0fms @%.0f", worst.gap, worst.at)) }
        if !longFrames.isEmpty {
            lines.append(longFrames.prefix(5).map { String(format: "%.0f@%.0f", $0.gap, $0.at) }.joined(separator: " "))
        }
        if let loadSpan {
            lines.append(String(format: "sharp loads %d  %.0f…%.0f", loads, loadSpan.first, loadSpan.last))
        }
        // Several short lines: the HUD is narrower than the watch screen's text.
        func wrapped(_ prefix: String, _ items: [String]) -> [String] {
            stride(from: 0, to: items.count, by: 3).map { start in
                prefix + items[start..<min(start + 3, items.count)].joined(separator: " ")
            }
        }
        // Body evaluations (and calls) during the recording.
        lines += wrapped("n ", counts.sorted { $0.key < $1.key }.map { "\($0.key) \($0.value)" })
        // Main-actor ms: total/slowest×count.
        lines += wrapped("ms ", durations.sorted { $0.key < $1.key }.map {
            String(format: "%@ %.0f/%.0f×%d", $0.key, $0.value.total, $0.value.worst, $0.value.count)
        })
        return lines.joined(separator: "\n")
    }
}

/// Drawn both inside the menu sheet (which covers the app) and over the canvas
/// stack, so the timeline stays visible across the whole transition.
struct MenuGalleryTransitionHUD: View {
    @ObservedObject private var renderDebug = RenderDebugSettings.shared

    var body: some View {
        if MenuGalleryTransitionDiagnostics.isEnabled, renderDebug.showsDebugInfo {
            let diagnostics = MenuGalleryTransitionDiagnostics.shared
            TimelineView(.animation(minimumInterval: nil, paused: !diagnostics.isRecording)) { _ in
                let _ = diagnostics.frame()
                Text(verbatim: diagnostics.text)
                    .font(.system(size: 8, weight: .medium, design: .monospaced))
                    .foregroundStyle(.white)
                    .padding(4)
                    .background(.black.opacity(0.8), in: RoundedRectangle(cornerRadius: 4))
                    .fixedSize()
            }
            .allowsHitTesting(false)
            .accessibilityHidden(true)
        }
    }
}
