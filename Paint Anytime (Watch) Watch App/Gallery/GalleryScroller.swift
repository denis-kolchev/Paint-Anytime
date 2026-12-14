import SwiftUI

/// The gallery grid's own vertical scroller, in place of a native ScrollView.
///
/// On watchOS a native ScrollView takes the Digital Crown whenever a finger touches it,
/// and no public API keeps only the Crown away from it. Every way of taking the Crown
/// back (reclaim on loss, on lift, at rest) either left the Crown scrolling the grid
/// during a drag or its inertia, or made the host and the scroller trade focus every
/// ~150 ms, each trade re-rendering the gallery (the jumpy scroll). Here nothing but the
/// gallery's Crown host is focusable: a finger scrolls, the Crown always zooms.
@MainActor @Observable
final class GalleryScrollModel {
    /// Distance scrolled from the top: 0 shows the first row below `topInset`.
    private(set) var offset: CGFloat = 0
    /// Inertia or a bounce back from an edge; nil at rest and under the finger.
    private(set) var motion: GalleryScrollMotion? { didSet { reportPhase() } }
    var contentHeight: CGFloat = 0 { didSet { if contentHeight != oldValue { settleBounds() } } }
    var viewportHeight: CGFloat = 0 { didSet { if viewportHeight != oldValue { settleBounds() } } }
    var topInset: CGFloat = 0 { didSet { if topInset != oldValue { settleBounds() } } }
    var bottomInset: CGFloat = 0 { didSet { if bottomInset != oldValue { settleBounds() } } }

    @ObservationIgnored private var dragOrigin: CGFloat? { didSet { reportPhase() } }
    @ObservationIgnored private var dragMoved = false
    @ObservationIgnored private var dragSlop: CGFloat = 0
    /// The touch stopped inertia: it only catches the grid, it does not open a tile.
    @ObservationIgnored private var dragCaughtMotion = false
    @ObservationIgnored private var motionEnd: Task<Void, Never>?
    /// The offset of the last drawn frame. The tile frames a zoom captures were laid out at
    /// it, not at `currentOffset`, which has run on since (device log: 3 pt).
    @ObservationIgnored private var drawnOffset: CGFloat?

    /// The scroller drew the grid at `offset`; called from its timeline, observes nothing.
    func drew(_ offset: CGFloat) { drawnOffset = offset }

    var maxOffset: CGFloat { max(0, contentHeight + topInset + bottomInset - viewportHeight) }
    var isDragging: Bool { dragOrigin != nil }

    /// The offset on screen at `time`, inertia included.
    func displayedOffset(at time: TimeInterval) -> CGFloat {
        motion?.position(at: time) ?? offset
    }

    /// The offset on screen now: what the grid shows if it stops here.
    var currentOffset: CGFloat { displayedOffset(at: Self.now) }

    /// Puts content position `y` (from the top of the grid) at viewport position `viewportY`,
    /// clamped to the grid's range. Stops inertia; no animation.
    func scroll(contentY y: CGFloat, toViewportY viewportY: CGFloat) {
        scroll(to: topInset + y - viewportY)
    }

    func scroll(to target: CGFloat) {
        cancelMotion()
        offset = clamped(target)
        GallerySignpostTracker.shared.scrollJumped(to: Double(offset))
    }

    /// Freezes inertia where it is on screen: at the last drawn frame, whose tile frames
    /// the zoom starts from.
    /// Returns how far the grid jumped to get back inside its range: an edge's bounce
    /// is cut short, and tile frames captured before the stop are off by that much.
    @discardableResult
    func stop() -> CGFloat {
        guard motion != nil else { return 0 }
        let position = drawnOffset ?? currentOffset
        cancelMotion()
        offset = clamped(position)
        return offset - position
    }

    // MARK: Finger

    func dragChanged(translation: CGFloat) {
        if dragOrigin == nil {
            // The touch catches the grid where it is on screen, inertia included.
            let position = currentOffset
            dragCaughtMotion = motion != nil
            cancelMotion()
            offset = position
            dragOrigin = position
            dragMoved = false
        }
        if !dragMoved, abs(translation) > Self.tapSlop {
            dragMoved = true
            // Start from the finger's current place, not with a jump the size of the slop.
            dragSlop = translation > 0 ? Self.tapSlop : -Self.tapSlop
        }
        guard dragMoved, let dragOrigin else { return }
        offset = rubberBanded(dragOrigin - (translation - dragSlop))
    }

    /// Ends the touch: inertia, a bounce back from an edge, or a tap (true) when the finger
    /// barely moved and did not catch a moving grid.
    func dragEnded(velocity: CGFloat) -> Bool {
        defer {
            dragOrigin = nil
            dragMoved = false
            dragCaughtMotion = false
        }
        guard dragOrigin != nil else { return false }
        guard dragMoved else {
            // A touch that caught inertia inside an edge's bounce still settles the edge.
            startMotion(velocity: 0)
            return !dragCaughtMotion
        }
        // The finger's velocity moves content; the offset moves the other way.
        startMotion(velocity: -velocity)
        return false
    }

    /// Inertia for a flick another view received: a finger that panned the zoom overlay
    /// keeps going in the grid once the zoom hands off. `velocity` is the finger's.
    func fling(velocity: CGFloat) {
        guard dragOrigin == nil else { return }
        cancelMotion()
        startMotion(velocity: -velocity)
    }

    /// A drag that the gallery took away (a zoom started): leave the grid where it is.
    func cancelDrag() {
        guard dragOrigin != nil else { return }
        dragOrigin = nil
        dragMoved = false
        dragCaughtMotion = false
        if offset != clamped(offset) { startMotion(velocity: 0) }
    }

    // MARK: Motion

    private func startMotion(velocity: CGFloat) {
        let motion = GalleryScrollMotion(start: Self.now, origin: offset, velocity: velocity,
                                         lower: 0, upper: maxOffset)
        guard let motion else {
            offset = clamped(offset)
            return
        }
        self.motion = motion
        motionEnd = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(motion.duration))
            guard !Task.isCancelled, let self, self.motion?.id == motion.id else { return }
            self.offset = motion.finalPosition
            self.motion = nil
            self.motionEnd = nil
        }
    }

    private func cancelMotion() {
        motionEnd?.cancel()
        motionEnd = nil
        if motion != nil { motion = nil }
    }

    /// The grid changed size (columns, rows, insets): keep the offset in range unless the
    /// finger or a motion owns it.
    private func settleBounds() {
        guard dragOrigin == nil, motion == nil else { return }
        let target = clamped(offset)
        if target != offset { offset = target }
    }

    /// Before the grid is measured, a target (a launch straight into a photo) is kept and
    /// clamped once the height arrives.
    private func clamped(_ value: CGFloat) -> CGFloat {
        contentHeight > 0 ? min(max(0, value), maxOffset) : max(0, value)
    }

    /// Past an edge the grid follows the finger less and less (the system's rubber band).
    private func rubberBanded(_ value: CGFloat) -> CGFloat {
        let dimension = max(1, viewportHeight)
        func band(_ distance: CGFloat) -> CGFloat {
            (1 - 1 / (distance * 0.55 / dimension + 1)) * dimension
        }
        if value < 0 { return -band(-value) }
        if value > maxOffset { return maxOffset + band(value - maxOffset) }
        return value
    }

    /// The phase the native scroller used to report: for the tiles' fades
    /// (`GalleryScrollActivity`), the timing log and the Debug HUD.
    private func reportPhase() {
        let phase = dragOrigin != nil ? "drag" : motion != nil ? "inertia" : "idle"
        GalleryScrollActivity.isScrolling = phase != "idle"
        GallerySignpostTracker.shared.scrollPhase(idle: phase == "idle", finger: phase == "drag", label: phase)
        #if DEBUG
        if GalleryDebug.isEnabled { WatchGalleryDiagnostics.shared.scrollPhase = phase }
        #endif
    }

    static let tapSlop: CGFloat = 6
    static var now: TimeInterval { Date.timeIntervalSinceReferenceDate }
}

/// Inertia, then (if it reaches an edge, or starts past one) a critically damped return
/// to that edge. A pure function of time, so a late or dropped frame shows the right
/// place instead of falling behind.
struct GalleryScrollMotion {
    let id = UUID()
    let start: TimeInterval
    let duration: TimeInterval
    let finalPosition: CGFloat

    private let origin: CGFloat
    private let velocity: CGFloat
    /// Decay until `edgeTime`, then the spring toward `edge`.
    private let edgeTime: TimeInterval
    private let edge: CGFloat
    private let springStart: CGFloat
    private let springVelocity: CGFloat
    private let hasSpring: Bool

    /// Velocity decay per second: the system's normal deceleration (0.998 per ms).
    static let decay: CGFloat = 2
    /// The edge spring's rate: a 1000 pt/s hit overshoots by about 28 pt.
    static let spring: CGFloat = 13
    /// Slower than this, the grid is at rest.
    static let restVelocity: CGFloat = 6
    /// A hard flick into an edge must not throw the grid off the screen.
    static let maxEdgeVelocity: CGFloat = 1500

    init?(start: TimeInterval, origin: CGFloat, velocity: CGFloat, lower: CGFloat, upper: CGFloat) {
        let k = Self.decay
        self.start = start
        self.origin = origin
        self.velocity = velocity
        if origin < lower || origin > upper {
            // Released past an edge: return to it, carrying the finger's velocity.
            let edge = origin < lower ? lower : upper
            self.edge = edge
            edgeTime = 0
            springStart = origin - edge
            springVelocity = max(-Self.maxEdgeVelocity, min(Self.maxEdgeVelocity, velocity))
            hasSpring = true
            duration = Self.springDuration
            finalPosition = edge
            return
        }
        guard abs(velocity) > Self.restVelocity else { return nil }
        let rest = log(abs(velocity) / Self.restVelocity) / k
        let travel = velocity / k * (1 - exp(-k * rest))
        let target = origin + travel
        if target < lower || target > upper {
            let edge = target < lower ? lower : upper
            // e^(-k t) = 1 - (edge - origin) k / v: when the decay reaches the edge.
            let remaining = max(1e-6, 1 - (edge - origin) * k / velocity)
            let hit = -log(remaining) / k
            let hitVelocity = velocity * remaining
            self.edge = edge
            edgeTime = TimeInterval(hit)
            springStart = 0
            springVelocity = max(-Self.maxEdgeVelocity, min(Self.maxEdgeVelocity, hitVelocity))
            hasSpring = true
            duration = TimeInterval(hit) + Self.springDuration
            finalPosition = edge
        } else {
            edge = 0
            edgeTime = TimeInterval(rest)
            springStart = 0
            springVelocity = 0
            hasSpring = false
            duration = TimeInterval(rest)
            finalPosition = target
        }
    }

    func position(at time: TimeInterval) -> CGFloat {
        let t = max(0, time - start)
        if t >= duration { return finalPosition }
        if !hasSpring || t < edgeTime {
            let k = Self.decay
            return origin + velocity / k * (1 - exp(-k * CGFloat(t)))
        }
        // x(s) = (x0 + (v0 + ω x0) s) e^(-ω s): no oscillation, settles on the edge.
        let s = CGFloat(t - edgeTime)
        let omega = Self.spring
        return edge + (springStart + (springVelocity + omega * springStart) * s) * exp(-omega * s)
    }

    private static var springDuration: TimeInterval { TimeInterval(8 / spring) }
}

/// Lays `content` out at its full height and moves it with the scroll model. The content
/// is not hit-tested: one gesture here scrolls, catches inertia and reports taps, so a
/// tile's button can never fire at the end of a drag or while the grid still glides.
///
/// `pinned` stays the size of the viewport, under the content, and receives the offset
/// on screen each frame: the gallery draws its grid there (`GalleryGridCanvas`).
struct GalleryScroller<Content: View, Pinned: View>: View {
    let model: GalleryScrollModel
    let isEnabled: Bool
    /// Content passes behind the header above the first row and the panels below the last.
    let topInset: CGFloat
    let bottomInset: CGFloat
    let coordinateSpace: String
    let onActivity: () -> Void
    let onTap: (CGPoint) -> Void
    @ViewBuilder let content: Content
    @ViewBuilder let pinned: (CGFloat) -> Pinned

    var body: some View {
        GeometryReader { geometry in
            TimelineView(.animation(minimumInterval: nil, paused: model.motion == nil)) { context in
                let shown = model.displayedOffset(at: context.date.timeIntervalSinceReferenceDate)
                let _ = model.drew(shown)
                // Timing log: one call per drawn position, so gaps between them are dropped frames.
                let _ = GallerySignpostTracker.shared.scrollFrame(offset: Double(shown))
                ZStack(alignment: .top) {
                    pinned(shown)
                        .frame(width: geometry.size.width, height: geometry.size.height)
                        .allowsHitTesting(false)
                    content
                        .fixedSize(horizontal: false, vertical: true)
                        .frame(width: geometry.size.width, alignment: .top)
                        .onGeometryChange(for: CGFloat.self, of: { $0.size.height }) { height in
                            model.contentHeight = height
                        }
                        .allowsHitTesting(false)
                        .offset(y: model.topInset - shown)
                        .frame(width: geometry.size.width, height: geometry.size.height, alignment: .top)
                }
            }
            .onAppear {
                model.viewportHeight = geometry.size.height
                model.topInset = topInset
                model.bottomInset = bottomInset
            }
            .onChange(of: geometry.size.height) { _, height in model.viewportHeight = height }
        }
        .onChange(of: topInset) { _, inset in model.topInset = inset }
        .onChange(of: bottomInset) { _, inset in model.bottomInset = inset }
        .contentShape(Rectangle())
        .highPriorityGesture(dragGesture, including: isEnabled ? .all : .subviews)
        .onChange(of: isEnabled) { _, enabled in
            guard !enabled else { return }
            model.cancelDrag()
            model.stop()
        }
        .accessibilityScrollAction { edge in
            let page = max(1, model.viewportHeight - model.topInset - model.bottomInset)
            switch edge {
            case .top: model.scroll(to: model.offset - page)
            case .bottom: model.scroll(to: model.offset + page)
            default: break
            }
        }
    }

    private var dragGesture: some Gesture {
        DragGesture(minimumDistance: 0, coordinateSpace: .named(coordinateSpace))
            .onChanged { value in
                guard isEnabled else { return }
                GalleryTapProbe.shared.touchChanged(value.time)
                model.dragChanged(translation: value.translation.height)
                if abs(value.translation.height) > GalleryScrollModel.tapSlop { onActivity() }
            }
            .onEnded { value in
                guard isEnabled else {
                    GalleryTapProbe.shared.touchCancelled()
                    model.cancelDrag()
                    return
                }
                let isTap = model.dragEnded(velocity: value.velocity.height)
                // Timing log (`GAL tap`): how long the finger was down, and a still touch
                // that only stopped the grid's inertia.
                GalleryTapProbe.shared.touchEnded(value.time, moved: value.translation.height, isTap: isTap)
                if isTap {
                    onTap(value.location)
                } else {
                    onActivity()
                }
            }
    }
}
