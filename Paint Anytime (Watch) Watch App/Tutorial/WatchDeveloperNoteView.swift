import SwiftUI

/// The developer's pages for TestFlight testers, one message per page with Next under it:
/// who makes the app and for how long, a request to buy it on the App Store, and where
/// to send ideas and bugs. The last button leaves through `onFinish`.
struct WatchDeveloperNoteView: View {
    /// Next before the language question, Continue before the editor, Done from Help.
    let finishTitle: String
    let onFinish: () -> Void
    @Environment(\.openURL) private var openURL
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var page = 0
    /// Counted once, so the duration cannot change while the pages are open.
    @State private var developmentTime = DeveloperNote.developmentTime()

    private static let pageCount = 3
    /// As on the welcome flow's Later page: the button sits inside the rounded corners.
    private static let buttonInset: CGFloat = 10

    var body: some View {
        VStack(spacing: 6) {
            ScrollView {
                VStack(spacing: 10) { content }
                    .multilineTextAlignment(.center)
                    .frame(maxWidth: .infinity)
                    .fixedSize(horizontal: false, vertical: true)
            }
            // A new page starts at its top and crossfades with the previous one.
            .id(page)
            .transition(.opacity)
            .padding(.horizontal, Self.buttonInset + 6)
            Button(page < Self.pageCount - 1 ? L10n.text("Next") : finishTitle, action: next)
                .watchProminentActionButtonStyle()
                .padding(.horizontal, Self.buttonInset)
                .padding(.bottom, 4)
        }
        .padding(.top, 2)
        // The button moves into the bottom safe area, leaving the text more room.
        .ignoresSafeArea(.container, edges: .bottom)
        .animation(.easeInOut(duration: reduceMotion ? 0.15 : 0.3), value: page)
    }

    @ViewBuilder private var content: some View {
        switch page {
        case 0:
            Text(DeveloperNote.hello())
                .font(.headline)
            Text(developmentTime)
        case 1:
            Text(DeveloperNote.supportRequest())
        default:
            Text(DeveloperNote.feedbackRequest())
            Button {
                // watchOS handles mail availability and any error UI.
                if let url = DeveloperNote.mailURL { openURL(url) }
            } label: {
                Label(L10n.text("Email"), systemImage: "envelope")
            }
            .watchActionButtonStyle()
            Link(destination: DeveloperNote.issuesURL) {
                Label { Text(verbatim: "GitHub") } icon: { Image(systemName: "exclamationmark.bubble") }
            }
            .watchActionButtonStyle()
        }
    }

    private func next() {
        if page < Self.pageCount - 1 {
            page += 1
        } else {
            onFinish()
        }
    }
}

/// The same pages opened again from Help; the last button returns to Help.
struct WatchDeveloperNotePage: View {
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        WatchDeveloperNoteView(finishTitle: L10n.text("Done")) { dismiss() }
            .navigationTitle(L10n.text("From the Developer"))
            .toolbarTitleDisplayMode(.inline)
    }
}
