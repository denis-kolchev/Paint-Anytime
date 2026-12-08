import SwiftUI

/// Offers a timelapse video the watch asked for, over whatever the app shows: share it,
/// save it to Photos or discard it. A small notice shows while a video is being made.
struct PhoneTimelapseOffer: ViewModifier {
    @ObservedObject var inbox: PhoneTimelapseInbox
    @State private var sharing: PhoneShareRequest?

    func body(content: Content) -> some View {
        content
            .overlay(alignment: .top) {
                if inbox.isEncoding {
                    ProgressView("Making timelapse…")
                        .padding(.horizontal, 14)
                        .padding(.vertical, 10)
                        .background(.regularMaterial, in: Capsule())
                        .padding(.top, 8)
                        .transition(.opacity)
                        .allowsHitTesting(false)
                }
            }
            .animation(.easeInOut(duration: 0.2), value: inbox.isEncoding)
            .activityShare($sharing)
            .alert("Timelapse is ready", isPresented: offering, presenting: inbox.offered) { _ in
                Button("Share") {
                    if let url = inbox.takeForSharing() { sharing = .file(url) }
                }
                Button("Save to Photos") { inbox.saveToPhotos() }
                Button("Discard", role: .destructive) { inbox.discard() }
            } message: { _ in
                Text("Made from your Apple Watch drawing.")
            }
            // Separate views, so the two alerts never compete for one presentation.
            .background {
                Color.clear
                    .alert("Saved to Photos", isPresented: $inbox.savedToPhotos) {
                        Button("OK") {}
                    }
            }
            .background {
                Color.clear
                    .alert("Timelapse", isPresented: showingNotice) {
                        Button("OK") { inbox.notice = nil }
                    } message: { Text(inbox.notice ?? "") }
            }
    }

    /// Dismissing the alert leaves the choice to its buttons, which clear the offer.
    private var offering: Binding<Bool> {
        Binding(get: { inbox.offered != nil }, set: { _ in })
    }

    private var showingNotice: Binding<Bool> {
        Binding(get: { inbox.notice != nil }, set: { if !$0 { inbox.notice = nil } })
    }
}
