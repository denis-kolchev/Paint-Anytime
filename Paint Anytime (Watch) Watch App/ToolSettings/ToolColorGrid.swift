import SwiftUI

/// Every palette color at once, in place of the stroke preview. Four per row fit a whole
/// palette in a few rows, where a one-column list scrolled as far as the carousel.
struct ToolColorGrid: View {
    let presets: [InkPreset]
    /// The selected color, or `presets.count` while Add colors is selected.
    let selectedIndex: Int
    /// The selected color's name, shown above the grid and scrolling away with it.
    let title: String
    /// Room above the first row for the clock and toolbar, which the grid scrolls under.
    let topInset: CGFloat
    /// Room below the last row for the toggle drawn over the grid's trailing corner.
    let bottomInset: CGFloat
    let includesAddButton: Bool
    let isEnabled: Bool
    let onSelect: (Int) -> Void
    let onAdd: () -> Void
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    /// The largest swatch; narrower watches shrink it to fit four columns with the ring.
    private static let swatchSize: CGFloat = 30
    private static let ringGap: CGFloat = 3
    private let columns = Array(repeating: GridItem(.flexible(), spacing: 4), count: 4)

    var body: some View {
        ScrollViewReader { proxy in
            ScrollView {
                Text(title)
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .minimumScaleFactor(0.7)
                    .contentTransition(.identity)
                    .frame(maxWidth: .infinity)
                    .accessibilityHidden(true)
                LazyVGrid(columns: columns, spacing: 4) {
                    ForEach(presets.indices, id: \.self) { index in
                        Button {
                            onSelect(index)
                        } label: {
                            cell(isSelected: index == selectedIndex) {
                                Circle().fill(presets[index].color)
                            }
                        }
                        .buttonStyle(.borderless)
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
                        .buttonStyle(.borderless)
                        .accessibilityLabel(L10n.text("Add colors"))
                        .id(presets.count)
                    }
                }
                .padding(.vertical, 4)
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
            .aspectRatio(1, contentMode: .fit)
            .overlay { Circle().strokeBorder(.gray.opacity(0.5), lineWidth: 1) }
            .overlay {
                Circle()
                    .strokeBorder(.white, lineWidth: 2)
                    .padding(-Self.ringGap)
                    .opacity(isSelected ? 1 : 0)
            }
            .animation(reduceMotion ? nil : .easeOut(duration: 0.18), value: isSelected)
            .padding(Self.ringGap)
            .frame(maxWidth: Self.swatchSize + 2 * Self.ringGap)
            .frame(maxWidth: .infinity)
            .contentShape(Rectangle())
    }
}
