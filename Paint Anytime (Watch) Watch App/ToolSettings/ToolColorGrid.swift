import SwiftUI

/// Every palette color at once, using the palette editor’s three-column swatch layout.
struct ToolColorGrid: View {
    let presets: [InkPreset]
    /// The selected color, or `presets.count` while Add colors is selected.
    let selectedIndex: Int
    /// The selected color's name, shown above the grid and scrolling away with it.
    let title: String
    /// Room above the first row for the clock and toolbar, which the grid scrolls under.
    let topInset: CGFloat
    /// Room to scroll the last row fully above the overlaid page carousel.
    let bottomInset: CGFloat
    let includesAddButton: Bool
    let isEnabled: Bool
    let onSelect: (Int) -> Void
    let onAdd: () -> Void
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private static let ringGap: CGFloat = 3

    var body: some View {
        ScrollViewReader { proxy in
            ScrollView {
                VStack(alignment: .leading, spacing: 12) {
                Text(title)
                    .font(.headline)
                    .lineLimit(1)
                    .minimumScaleFactor(0.7)
                    .contentTransition(.identity)
                    .frame(maxWidth: .infinity)
                    .accessibilityHidden(true)
                LazyVGrid(columns: PaletteGridMetrics.columns, spacing: PaletteGridMetrics.verticalSpacing) {
                    ForEach(presets.indices, id: \.self) { index in
                        Button {
                            onSelect(index)
                        } label: {
                            cell(isSelected: index == selectedIndex) {
                                Circle().fill(presets[index].color)
                            }
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel(presets[index].name)
                        .accessibilityAddTraits(index == selectedIndex ? [.isSelected] : [])
                        .id(index)
                    }
                    if includesAddButton {
                        Button(action: onAdd) {
                            cell(isSelected: selectedIndex == presets.count) {
                                Circle().fill(.gray)
                                    .overlay {
                                        Image(systemName: "plus")
                                            .font(.system(size: 16, weight: .bold))
                                            .foregroundStyle(.black)
                                    }
                            }
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel(L10n.text("Add colors"))
                        .id(presets.count)
                    }
                }
                }
                // Match InkPaletteEditor: inset the content, not the scroll viewport.
                // The selection ring can then extend beyond a swatch without clipping.
                .padding(.horizontal, PaletteGridMetrics.horizontalInset)
                .padding(.bottom, 12)
            }
            .contentMargins(.top, topInset, for: .scrollContent)
            .contentMargins(.bottom, bottomInset, for: .scrollContent)
            .disabled(!isEnabled)
            .onAppear { proxy.scrollTo(selectedIndex, anchor: .center) }
            // Crown steps keep the selection on screen, scrolling only as far as needed.
            .onChange(of: selectedIndex) { _, index in
                withAnimation(reduceMotion ? nil : .easeOut(duration: 0.18)) {
                    proxy.scrollTo(index)
                }
            }
        }
    }

    private func cell(isSelected: Bool, @ViewBuilder swatch: () -> some View) -> some View {
        swatch()
            // Square from the column width; a grid row proposes no height of its own.
            .frame(width: PaletteGridMetrics.swatchDiameter, height: PaletteGridMetrics.swatchDiameter)
            .overlay { Circle().strokeBorder(.gray.opacity(0.5), lineWidth: 1) }
            .overlay {
                Circle()
                    .strokeBorder(.white, lineWidth: 2)
                    .padding(-Self.ringGap)
                    .opacity(isSelected ? 1 : 0)
            }
            .animation(reduceMotion ? nil : .easeOut(duration: 0.18), value: isSelected)
            .frame(maxWidth: .infinity)
            .contentShape(Rectangle())
    }
}
