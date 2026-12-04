import SwiftUI

/// A vertical column of choices scrolled by the Crown, as the brush editor's tool column.
struct TextOptionPicker<Option: View>: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    private var choiceAnimation: Animation? { reduceMotion ? nil : .easeOut(duration: 0.18) }
    let count: Int
    let selection: Int
    let title: (Int) -> String
    let onSelect: (Int) -> Void
    @ViewBuilder let option: (Int) -> Option

    private let rowHeight: CGFloat = 36
    private let rowStep: CGFloat = 40

    /// Only the rows near the choice are built: the font list is long.
    private func visibleIndices(height: CGFloat) -> [Int] {
        let reach = Int((height / 2 / rowStep).rounded(.up)) + 2
        return (0..<count).filter { abs($0 - selection) <= reach }
    }

    var body: some View {
        VStack(spacing: 2) {
            chevron("chevron.up", isActive: selection > 0)
            GeometryReader { geometry in
                ZStack(alignment: .top) {
                    ForEach(visibleIndices(height: geometry.size.height), id: \.self) { index in
                        Button {
                            onSelect(index)
                        } label: {
                            option(index)
                                .foregroundStyle(Color.primary)
                                .scaleEffect(reduceMotion || selection == index ? 1 : 0.72)
                                .frame(width: 40, height: rowHeight)
                                .contentShape(Rectangle())
                        }
                        .buttonStyle(.borderless)
                        .accessibilityLabel(title(index))
                        .accessibilityAddTraits(selection == index ? [.isSelected] : [])
                        .offset(y: CGFloat(index - selection) * rowStep + (geometry.size.height - rowHeight) / 2)
                    }
                }
                .frame(width: geometry.size.width, height: geometry.size.height, alignment: .top)
                .animation(choiceAnimation, value: selection)
                .contentShape(Rectangle())
                .clipped()
                .overlay {
                    RoundedRectangle(cornerRadius: 10)
                        .strokeBorder(.white, lineWidth: 1.5)
                        .frame(width: rowHeight, height: rowHeight)
                        .allowsHitTesting(false)
                        .accessibilityHidden(true)
                }
            }
            chevron("chevron.down", isActive: selection < count - 1)
            Text(verbatim: "\(min(selection + 1, count))/\(count)")
                .font(.system(size: 9).monospacedDigit())
                .foregroundStyle(.secondary)
        }
    }

    private func chevron(_ symbol: String, isActive: Bool) -> some View {
        Image(systemName: symbol)
            .font(.system(size: 9, weight: .bold))
            .opacity(isActive ? 1 : 0.25)
            .accessibilityHidden(true)
    }
}
