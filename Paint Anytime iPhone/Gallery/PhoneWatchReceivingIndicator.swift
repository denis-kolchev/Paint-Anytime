import SwiftUI

/// Shown while drawings from the watch are still being added to the gallery: a large
/// drawing takes a few seconds, and without this the gallery looked stuck.
struct PhoneWatchReceivingIndicator: View {
    var body: some View {
        HStack(spacing: 10) {
            ProgressView()
            Text("Receiving drawings from Apple Watch…")
                .font(.subheadline.weight(.medium))
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 12)
        .background(.regularMaterial, in: .capsule)
        .shadow(color: .black.opacity(0.12), radius: 12, y: 4)
        .padding(.horizontal, 16)
        .accessibilityElement(children: .combine)
    }
}
