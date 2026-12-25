import SwiftUI

/// What is known about one palette, and the place to rename it.
struct PaletteInformationView: View {
    let entry: SavedInkPalette
    let isCurrent: Bool
    let onRename: (String) -> Void
    @AppStorage(NewFeature.storageKey) private var seenNewFeatures = ""

    var body: some View {
        let title = entry.palette.displayTitle
        List {
            Section {
                // Opens the system text input, which cannot be prefilled: the current name is its prompt.
                TextFieldLink(prompt: Text(verbatim: title)) {
                    let isNew = NewFeature.paletteRename.isNew(in: seenNewFeatures)
                    HStack {
                        Text(verbatim: title)
                            .foregroundStyle(isNew ? Color.newFeatureGold : Color.primary)
                        Spacer()
                        if isNew {
                            NewFeatureBadge()
                        }
                        Image(systemName: "character.cursor.ibeam")
                            .foregroundStyle(isNew ? AnyShapeStyle(Color.newFeatureGold) : AnyShapeStyle(HierarchicalShapeStyle.secondary))
                    }
                } onSubmit: { name in
                    NewFeature.paletteRename.markSeen()
                    onRename(name)
                }
                .marksNewFeatureSeen(.paletteRename)
                .accessibilityLabel(L10n.text("Rename") + ": " + title)
            }
            Section {
                LabeledContent(L10n.text("Colors"), value: number(entry.palette.allColors.count))
                LabeledContent(L10n.text("Selected colors"), value: number(entry.palette.selectedColors.count))
                // The same groups and icons as in the Visible palettes settings.
                if entry.isBuiltIn {
                    Label(L10n.text("Ready-made palettes"), systemImage: "paintpalette")
                } else {
                    Label(L10n.text("My palettes"), systemImage: "person.crop.square")
                }
                if isCurrent {
                    Label(L10n.text("Current palette"), systemImage: "checkmark.circle")
                }
            }
        }
        .navigationTitle(L10n.text("Palette"))
    }

    private func number(_ value: Int) -> String {
        value.formatted(.number.locale(Locale(identifier: AppLanguage.currentCode)))
    }
}
