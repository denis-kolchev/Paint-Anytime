import SwiftUI

/// Re-evaluates only its content for each live-stroke sample. The content closure is
/// rebuilt by the parent on structural changes and reads live values from the controller.
struct LiveStrokeObserver<Content: View>: View {
    @ObservedObject var changes: LiveStrokeChanges
    @ViewBuilder let content: () -> Content

    var body: some View { content() }
}
