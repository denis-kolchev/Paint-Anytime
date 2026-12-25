import SwiftUI
import UIKit

/// Shows what is on its way to the gallery: the drawings coming, with tiny previews, and
/// how far they have got. Used for the watch (via WatchConnectivity) and for iCloud,
/// mostly on iPad. Without it a drawing appeared in the gallery at no foreseeable moment.
struct PhoneIncomingDrawingsIndicator: View {
    let title: LocalizedStringKey
    /// Shown under the title while there is no progress to show.
    var detail: LocalizedStringKey? = nil
    let state: IncomingDrawingsState
    /// Stands in for a drawing whose preview has not come.
    var placeholderSymbol = "photo"

    private static let shownPreviews = DrawingSendProtocol.maximumPreviews

    var body: some View {
        HStack(spacing: 12) {
            if !state.isEmpty { previews }
            VStack(alignment: .leading, spacing: 6) {
                Text(title)
                    .font(.subheadline.weight(.medium))
                if let fraction = state.fraction {
                    ProgressView(value: fraction)
                        .animation(.easeOut(duration: 0.3), value: fraction)
                } else if let detail {
                    Text(detail)
                        .font(.caption).foregroundStyle(.secondary)
                }
            }
            if state.fraction == nil {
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
        .accessibilityValue(state.fraction.map {
            Text($0, format: .percent.precision(.fractionLength(0)))
        } ?? Text(verbatim: ""))
    }

    /// The first drawings coming, overlapping, then how many more.
    private var previews: some View {
        HStack(spacing: -10) {
            ForEach(Array(state.names.prefix(Self.shownPreviews).enumerated()), id: \.element) { index, name in
                thumbnail(for: name)
                    .zIndex(Double(Self.shownPreviews - index))
            }
            let more = state.names.count - Self.shownPreviews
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
            if let data = state.previews[name], let image = UIImage(data: data) {
                Image(uiImage: image)
                    .resizable()
                    .interpolation(.medium)
                    .aspectRatio(contentMode: .fill)
            } else {
                Image(systemName: placeholderSymbol)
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
