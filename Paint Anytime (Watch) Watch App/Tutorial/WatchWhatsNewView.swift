import SwiftUI

/// One scrolling page: a title, the release's features with a gold symbol each, a hint
/// that new features stay gold in the menus until tried, and Continue at the end.
/// The Digital Crown scrolls it; Continue is reached after the list, as on iPhone.
/// Opened from Help it has no Continue: Back returns to the list.
struct WatchWhatsNewView: View {
    var onContinue: (() -> Void)? = nil
    @AppStorage(AppLanguage.storageKey) private var languageCode = AppLanguage.defaultCode

    /// Keeps the text inside the rounded corners.
    private static let horizontalInset: CGFloat = 10

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 12) {
                Text(L10n.format("What’s New in %@", WhatsNew.release))
                    .font(.title3.weight(.semibold))
                    .multilineTextAlignment(.center)
                    .frame(maxWidth: .infinity)
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityAddTraits(.isHeader)
                    .padding(.bottom, 2)

                ForEach(WhatsNew.items) { item in
                    WhatsNewRow(item: item)
                }

                Text(L10n.text("New features are marked in gold until you try them."))
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)

                if let onContinue {
                    Button(action: onContinue) {
                        Text(L10n.text("Continue"))
                            .frame(maxWidth: .infinity)
                    }
                    .watchProminentActionButtonStyle()
                    .tint(Color.newFeatureGold)
                    .foregroundStyle(.black)
                    .padding(.top, 4)
                }
            }
            .padding(.horizontal, Self.horizontalInset)
            .padding(.bottom, 4)
        }
        // Re-renders the texts when the language changes in another part of the app.
        .id(languageCode)
    }
}

private struct WhatsNewRow: View {
    let item: WhatsNew.Item

    var body: some View {
        HStack(alignment: .top, spacing: 8) {
            Image(systemName: item.symbol)
                .font(.system(size: 17, weight: .semibold))
                .foregroundStyle(Color.newFeatureGold)
                .frame(width: 24)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 1) {
                Text(L10n.text(item.title))
                    .font(.system(.body, weight: .semibold))
                Text(L10n.text(item.detail))
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            }
            .fixedSize(horizontal: false, vertical: true)
        }
        .accessibilityElement(children: .combine)
    }
}
