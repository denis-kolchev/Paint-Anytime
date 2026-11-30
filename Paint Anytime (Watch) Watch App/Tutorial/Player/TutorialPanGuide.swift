import SwiftUI

/// The arrows over the canvas that invite the first pan, nudging in each direction.
struct TutorialPanGuide: View {
    let isShown: Bool
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var offset = CGSize.zero
    @State private var isVisible = false

    var body: some View {
        let transition: AnyTransition = reduceMotion
            ? .opacity : .scale(scale: 0.6).combined(with: .opacity)
        ZStack {
            if isShown {
                Image(systemName: "arrow.up.and.down.and.arrow.left.and.right")
                    .font(.title2.bold())
                    .foregroundStyle(.white)
                    .padding(10)
                    .background(.regularMaterial, in: Circle())
                    // Appears like the Crown mini watch: grows in with a light bounce.
                    .scaleEffect(isVisible || reduceMotion ? 1 : 0.6)
                    .offset(offset)
                    .opacity(isVisible ? 1 : 0)
                    .allowsHitTesting(false)
                    .accessibilityHidden(true)
                    .task { await run() }
                    // The first pan fades the guide out where it is, shrinking like the mini watch.
                    .transition(transition)
            }
        }
    }

    private func run() async {
        let offsets: [CGSize] = [
            CGSize(width: -24, height: 0), .zero,
            CGSize(width: 24, height: 0), .zero,
            CGSize(width: 0, height: -24), .zero,
            CGSize(width: 0, height: 24), .zero
        ]
        isVisible = false
        offset = .zero
        do {
            try await Task.sleep(for: .seconds(1))
            try Task.checkCancellation()
            let appear: Animation = reduceMotion ? .easeOut(duration: 0.2) : .spring(duration: 0.45, bounce: 0.3)
            withAnimation(appear) { isVisible = true }
            guard !reduceMotion else { return }
            // Let the bounce settle before the arrows start moving.
            try await Task.sleep(for: .milliseconds(450))
            while !Task.isCancelled {
                for next in offsets {
                    withAnimation(.easeInOut(duration: 0.45)) { offset = next }
                    try await Task.sleep(for: .milliseconds(500))
                }
            }
        // The next appearance resets both; resetting here would snap
        // the guide away in the middle of its fade-out.
        } catch {}
    }
}

/// "Artwork saved to gallery" over the canvas, centred above the lesson card.
struct TutorialSavedNotice: View {
    /// A new value for each save; nil hides the notice.
    let id: UUID?
    let bottomInset: CGFloat
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        let transition: AnyTransition = reduceMotion
            ? .opacity : .scale(scale: 0.85).combined(with: .opacity)
        ZStack {
            if let id {
                Text(L10n.text("Artwork saved to gallery"))
                    .font(.headline)
                    .multilineTextAlignment(.center)
                    .lineLimit(3)
                    .minimumScaleFactor(0.5)
                    .padding(.horizontal, 14)
                    .padding(.vertical, 9)
                    .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 14))
                    .padding(.horizontal, 42)
                    // Center in the space above the measured lesson card,
                    // leaving a gap even when localized tips become taller.
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .padding(.bottom, bottomInset)
                    .id(id)
                    .transition(transition)
                    .allowsHitTesting(false)
            }
        }
    }
}
