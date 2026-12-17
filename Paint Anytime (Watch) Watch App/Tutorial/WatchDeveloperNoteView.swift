import SwiftUI

/// The developer's pages for TestFlight testers, one message per page: who makes the app
/// and for how long, a request to buy it on the App Store, and where to send ideas and bugs.
/// The host turns the pages with `WatchDeveloperNoteArrow` in its top trailing toolbar slot,
/// so the whole screen is left to the text and the contact buttons.
struct WatchDeveloperNoteView: View {
    @Binding var page: Int
    /// Set three seconds after each page appears, so there is time to read it before
    /// the arrow offers the next one.
    @Binding var arrowIsShown: Bool
    /// False while the host has the pages faded out; the reading time starts once seen.
    var isVisible = true
    @Environment(\.openURL) private var openURL
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    /// Counted once, so the duration cannot change while the pages are open.
    @State private var developmentTime = DeveloperNote.developmentTime()

    static let pageCount = 3
    /// Keeps the text and buttons inside the rounded corners.
    private static let horizontalInset: CGFloat = 16
    private static let readingTime: Duration = .seconds(3)

    var body: some View {
        GeometryReader { proxy in
            ScrollView {
                VStack(spacing: 10) { content }
                    .multilineTextAlignment(.center)
                    .frame(maxWidth: .infinity)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.horizontal, Self.horizontalInset)
                    .padding(.vertical, 2)
                    // Centered below the clock when the page fits; a longer one scrolls from its top.
                    .frame(minHeight: proxy.size.height)
            }
            // A new page starts at its top and crossfades with the previous one.
            .id(page)
            .transition(.opacity)
        }
        .animation(.easeInOut(duration: reduceMotion ? 0.15 : 0.3), value: page)
        .task(id: ReadingTimer(page: page, isVisible: isVisible)) {
            arrowIsShown = false
            guard isVisible else { return }
            try? await Task.sleep(for: Self.readingTime)
            guard !Task.isCancelled else { return }
            withAnimation(.easeInOut(duration: reduceMotion ? 0.15 : 0.3)) { arrowIsShown = true }
        }
    }

    private struct ReadingTimer: Equatable {
        let page: Int
        let isVisible: Bool
    }

    @ViewBuilder private var content: some View {
        switch page {
        case 0:
            Text(DeveloperNote.hello())
                .font(.headline)
            Text(developmentTime)
            Text(DeveloperNote.effort())
        case 1:
            Text(DeveloperNote.supportRequest())
        default:
            Text(DeveloperNote.feedbackRequest())
            // Side by side, so the message and both contacts fit on one screen;
            // stacked only when the labels are too wide (large text, long languages).
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 6) { contactButtons }
                VStack(spacing: 6) { contactButtons }
            }
        }
    }

    @ViewBuilder private var contactButtons: some View {
        Button {
            // watchOS handles mail availability and any error UI.
            if let url = DeveloperNote.mailURL { openURL(url) }
        } label: {
            Label(L10n.text("Email"), systemImage: "envelope")
                .lineLimit(1)
                .fixedSize()
        }
        .watchActionButtonStyle()
        Link(destination: DeveloperNote.issuesURL) {
            Label { Text(verbatim: "GitHub") } icon: { Image(systemName: "exclamationmark.bubble") }
                .lineLimit(1)
                .fixedSize()
        }
        .watchActionButtonStyle()
    }
}

/// The forward arrow for the developer's pages, in the host's top trailing toolbar slot.
/// It has the toolbar button size of the clock-centering slot it replaces, and the host
/// keeps that invisible slot there until the page's reading time has passed.
struct WatchDeveloperNoteArrow: View {
    /// Next, or what the last page leads to (Continue before the editor).
    let label: String
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            Image(systemName: "arrow.right")
                .font(.system(size: 15, weight: .semibold))
        }
        .watchToolbarButtonStyle()
        .accessibilityLabel(label)
    }
}
