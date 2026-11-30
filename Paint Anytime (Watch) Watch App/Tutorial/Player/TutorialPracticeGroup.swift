import SwiftUI

/// The group the canvas editor lesson made, in the top circle it chose. Drawn like the
/// canvas's custom controls: a glass circle at the top that grows into a column of its
/// actions. Only the eraser toggle acts; the eyedropper answers with the unavailable
/// haptic, so the lesson stays on its one exercise.
struct TutorialPracticeGroup: View {
    @ObservedObject var player: TutorialPlayerController
    /// Measured toolbar controls: the group reports its frame and takes the place of the
    /// native brush or ••• buttons the lessons measured.
    @Binding var controls: [CanvasToolbarControl: CGRect]
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.layoutDirection) private var layoutDirection
    @State private var isExpanded = false
    private var tutorial: TutorialSession { player.tutorial }
    private var controller: CanvasController { player.canvas }

    var body: some View {
        GeometryReader { proxy in
            if let slot = player.practiceGroupSlot, let assignment = player.practiceLayout?.slots[slot] {
                let geometry = MorphPanelGeometry(size: proxy.size, layoutDirection: layoutDirection)
                let diameter = geometry.diameter
                let expanded = isExpanded
                let height = expanded ? diameter * CGFloat(assignment.actions.count) : diameter
                let anchor = anchorPoint(slot, geometry: geometry, proxy: proxy)
                CanvasMorphContent(isExpanded: expanded) {
                    VStack(spacing: 0) {
                        ForEach(assignment.actions) { action in
                            actionButton(action, height: diameter)
                        }
                    }
                } collapsed: {
                    Button {
                        guard player.openPracticeGroup() else { return }
                        withAnimation(reduceMotion ? nil : .spring(response: 0.35, dampingFraction: 0.8)) {
                            isExpanded = true
                        }
                    } label: {
                        CanvasQuickActionIcon(action: assignment.actions[0],
                                              instrument: controller.pencilStyle.instrument,
                                              isMorph: true, morphIcon: assignment.icon)
                            .tutorialHint(tutorial, steps: [.openPracticeGroup])
                            .frame(width: diameter, height: diameter)
                            .contentShape(Circle())
                    }
                    .buttonStyle(CanvasMorphButtonStyle())
                    .accessibilityLabel(L10n.format("Morph: %@", assignment.actions
                        .map { L10n.text($0.title) }.joined(separator: ", ")))
                }
                .frame(width: diameter)
                .modifier(CanvasMorphGlass(adaptsToCanvas: true, isInteractive: false))
                .trackCanvasControl(.custom(slot), frames: $controls)
                .position(x: anchor.x, y: anchor.y + (height - diameter) / 2)
                .transition(.opacity)
            }
        }
        .ignoresSafeArea()
        .onChange(of: player.practiceGroupSlot) { _, slot in
            if slot == nil { isExpanded = false }
        }
    }

    /// Where the canvas puts this corner's button: the tutorial measured its native brush
    /// and ••• buttons in earlier lessons, so the group takes their place; otherwise the
    /// fallback the editor's own custom layout uses.
    private func anchorPoint(_ slot: Int, geometry: MorphPanelGeometry, proxy: GeometryProxy) -> CGPoint {
        let isLeading = slot == CanvasControlLayout.topLeadingSlot
        let origin = proxy.frame(in: .global).origin
        if let frame = controls[isLeading ? .more : .tools], !frame.isEmpty {
            let point = CGPoint(x: frame.midX - origin.x, y: frame.midY - origin.y)
            if CGRect(origin: .zero, size: proxy.size).insetBy(dx: 4, dy: 4).contains(point) { return point }
        }
        return CGPoint(x: isLeading ? geometry.leadingX : geometry.trailingX, y: geometry.top + 18)
    }

    private func actionButton(_ action: CanvasQuickAction, height: CGFloat) -> some View {
        let acts = action == .eraserToggle
        return Button {
            guard acts, tutorial.permits([.toggleEraser, .eraseStroke]) else {
                return UnavailableActionFeedback.play()
            }
            // Like the canvas: an action other than Undo or Redo collapses the group.
            withAnimation(reduceMotion ? nil : .spring(response: 0.35, dampingFraction: 0.8)) {
                isExpanded = false
            }
            player.toggleEraser()
        } label: {
            CanvasQuickActionIcon(action: action, instrument: controller.pencilStyle.instrument)
                .tutorialHint(tutorial, steps: [.toggleEraser], isSuggested: acts)
                .frame(width: MorphPanelGeometry.buttonDiameter, height: height)
                .contentShape(Rectangle())
        }
        .buttonStyle(CanvasMorphButtonStyle())
        .environment(\.isCanvasActionUnavailable, !acts)
        .accessibilityLabel(L10n.text(action.title))
    }
}
