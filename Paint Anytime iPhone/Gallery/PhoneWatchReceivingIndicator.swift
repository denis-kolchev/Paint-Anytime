import SwiftUI
import UIKit

/// Shows what is on its way from the watch: the drawings it has queued, with tiny
/// previews, how much of them has been sent, then that the phone is adding them.
/// Without it a drawing appeared in the gallery at no foreseeable moment.
struct PhoneWatchReceivingIndicator: View {
    /// Empty once the watch has sent everything and the phone is still adding it.
    let sending: WatchSendingState

    private static let shownPreviews = DrawingSendProtocol.maximumPreviews

    var body: some View {
        HStack(spacing: 12) {
            if !sending.isEmpty { previews }
            VStack(alignment: .leading, spacing: 6) {
                Text(sending.isEmpty ? LocalizedStringKey("Receiving drawings from Apple Watch…")
                                     : LocalizedStringKey("Sending from Apple Watch"))
                    .font(.subheadline.weight(.medium))
                if let fraction = sending.fraction {
                    ProgressView(value: fraction)
                        .animation(.easeOut(duration: 0.3), value: fraction)
                } else if !sending.isEmpty {
                    Text("Waiting for Apple Watch…")
                        .font(.caption).foregroundStyle(.secondary)
                }
            }
            if sending.isEmpty || sending.fraction == nil {
                ProgressView()
            }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 12)
        .frame(maxWidth: 360)
        .background(.regularMaterial, in: .rect(cornerRadius: 18))
        .shadow(color: .black.opacity(0.12), radius: 12, y: 4)
        .padding(.horizontal, 16)
        .accessibilityElement(children: .combine)
        .accessibilityValue(sending.fraction.map {
            Text($0, format: .percent.precision(.fractionLength(0)))
        } ?? Text(verbatim: ""))
    }

    /// The first drawings coming, overlapping, then how many more.
    private var previews: some View {
        HStack(spacing: -10) {
            ForEach(Array(sending.names.prefix(Self.shownPreviews).enumerated()), id: \.element) { index, name in
                thumbnail(for: name)
                    .zIndex(Double(Self.shownPreviews - index))
            }
            let more = sending.names.count - Self.shownPreviews
            if more > 0 {
                Text(verbatim: "+\(more)")
                    .font(.caption2.weight(.semibold).monospacedDigit())
                    .foregroundStyle(.secondary)
                    .padding(.leading, 14)
            }
        }
        .accessibilityHidden(true)
    }

    private func thumbnail(for name: String) -> some View {
        Group {
            if let data = sending.previews[name], let image = UIImage(data: data) {
                Image(uiImage: image)
                    .resizable()
                    .interpolation(.medium)
                    .aspectRatio(contentMode: .fill)
            } else {
                Image(systemName: "applewatch")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .background(Color(uiColor: .secondarySystemFill))
            }
        }
        .frame(width: 30, height: 30)
        .clipShape(.rect(cornerRadius: 7))
        .overlay {
            RoundedRectangle(cornerRadius: 7)
                .strokeBorder(Color(uiColor: .systemBackground), lineWidth: 1.5)
        }
    }
}
