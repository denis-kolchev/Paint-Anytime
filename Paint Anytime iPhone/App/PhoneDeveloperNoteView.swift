import SwiftUI

/// The developer's pages for TestFlight testers, as on the watch: who makes the app and
/// for how long, a request to buy it on the App Store, and where to send ideas and bugs.
/// Shown full screen; the last button leaves through `onFinish`.
struct PhoneDeveloperNoteView: View {
    let onFinish: () -> Void
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var page = 0
    /// Counted once, so the duration cannot change while the pages are open.
    @State private var developmentTime = DeveloperNote.developmentTime()

    private static let pageCount = 3

    var body: some View {
        VStack(spacing: 24) {
            ScrollView {
                VStack(spacing: 20) {
                    Image(systemName: symbol)
                        .font(.system(size: 56, weight: .regular))
                        .foregroundStyle(.tint)
                        .accessibilityHidden(true)
                    content
                }
                .multilineTextAlignment(.center)
                .frame(maxWidth: 520)
                .frame(maxWidth: .infinity)
                .padding(.horizontal, 24)
                .padding(.top, 64)
            }
            .scrollBounceBehavior(.basedOnSize)
            // A new page starts at its top and crossfades with the previous one.
            .id(page)
            .transition(.opacity)

            VStack(spacing: 16) {
                pageIndicator
                Button(action: next) {
                    Text(page < Self.pageCount - 1 ? L10n.text("Next") : L10n.text("Continue"))
                        .font(.headline)
                        .frame(maxWidth: 480)
                        .frame(minHeight: 34)
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.large)
            }
            .padding(.horizontal, 24)
            .padding(.bottom, 16)
        }
        .animation(.easeInOut(duration: reduceMotion ? 0.15 : 0.3), value: page)
    }

    private var symbol: String {
        switch page {
        case 0: "hand.wave"
        case 1: "heart"
        default: "bubble.left.and.text.bubble.right"
        }
    }

    @ViewBuilder private var content: some View {
        switch page {
        case 0:
            Text(DeveloperNote.hello())
                .font(.title.bold())
            Text(developmentTime)
                .font(.title3)
            Text(DeveloperNote.effort())
                .font(.title3)
        case 1:
            Text(DeveloperNote.supportRequest())
                .font(.title3)
            Link(destination: DeveloperNote.appStoreURL) {
                Label { Text(verbatim: "App Store") } icon: { Image(systemName: "bag") }
            }
            .buttonStyle(.bordered)
        default:
            Text(DeveloperNote.feedbackRequest())
                .font(.title3)
            HStack(spacing: 12) {
                if let mailURL = DeveloperNote.mailURL {
                    Link(destination: mailURL) {
                        Label(L10n.text("Email"), systemImage: "envelope")
                    }
                }
                Link(destination: DeveloperNote.issuesURL) {
                    Label { Text(verbatim: "GitHub") } icon: { Image(systemName: "exclamationmark.bubble") }
                }
            }
            .buttonStyle(.bordered)
        }
    }

    private var pageIndicator: some View {
        HStack(spacing: 8) {
            ForEach(0..<Self.pageCount, id: \.self) { index in
                Circle()
                    .fill(index == page ? Color.primary : Color.secondary.opacity(0.35))
                    .frame(width: 7, height: 7)
            }
        }
        .accessibilityHidden(true)
    }

    private func next() {
        if page < Self.pageCount - 1 {
            page += 1
        } else {
            onFinish()
        }
    }
}
