import SwiftUI

/// The canvas editor's first screen: the canvas and the free camera as cards to swipe
/// between, like the palette carousel, with Edit and Choose preset below them. Edit opens
/// the full-screen editor of the card in the middle; saving there returns here.
struct CanvasEditorBrowser: View {
    /// The current tool, shown wherever Tool settings appears.
    let instrument: DrawingInstrument
    @AppStorage(CanvasControlLayout.storageKey) private var storedLayout = Data()
    @AppStorage(CanvasControlLayout.enabledKey) private var customLayoutEnabled = false
    @AppStorage(CanvasControlLayout.cameraStorageKey) private var storedCameraLayout = Data()
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var current = CanvasLayoutKind.canvas
    /// The screen whose editor is open.
    @State private var editing: CanvasLayoutKind?
    @GestureState private var translation: CGFloat = 0

    private static let pages = CanvasLayoutKind.allCases

    var body: some View {
        NavigationStack {
            carousel
        }
        // Full screen like before: a sheet's clock band would take the taps of the
        // editor's Reset and checkmark.
        .fullScreenCover(item: $editing) { kind in
            CanvasLayoutEditorView(instrument: instrument, kind: kind)
        }
    }

    private func layout(for kind: CanvasLayoutKind) -> CanvasControlLayout {
        switch kind {
        case .canvas: CanvasControlLayout.current(from: storedLayout, enabled: customLayoutEnabled)
        case .camera: CanvasControlLayout.decode(storedCameraLayout, kind: .camera) ?? .cameraOriginal
        }
    }

    private var pageIndex: Int { Self.pages.firstIndex(of: current) ?? 0 }

    private var pageAnimation: Animation? {
        reduceMotion ? nil : .spring(response: 0.35, dampingFraction: 0.85)
    }

    private var carousel: some View {
        GeometryReader { viewport in
            let width = viewport.size.width
            let buttonHeight = min(36, viewport.size.height * 0.2)
            let verticalGap = min(8, viewport.size.height * 0.04)
            let bottomPadding: CGFloat = 3
            let titleHeight: CGFloat = 20
            let availableHeight = max(1, viewport.size.height - titleHeight - buttonHeight
                - verticalGap * 2 - bottomPadding)
            let cardWidth = min(width * 0.62, availableHeight * width / max(1, CanvasLayoutPreviewCard.height(forWidth: width)))
            let cardHeight = CanvasLayoutPreviewCard.height(forWidth: cardWidth)
            let gap = max(4, (width - cardWidth) / 2 - width * 0.08)
            let stride = cardWidth + gap

            VStack(spacing: verticalGap) {
                HStack(alignment: .top, spacing: 0) {
                    ForEach(Self.pages) { kind in
                        page(kind, cardWidth: cardWidth, titleHeight: titleHeight,
                             verticalGap: verticalGap, stride: stride)
                            .frame(width: stride)
                    }
                }
                .environment(\.layoutDirection, .leftToRight)
                .fixedSize(horizontal: true, vertical: false)
                .offset(x: (width - stride) / 2 - CGFloat(pageIndex) * stride + translation)
                .frame(width: width, height: titleHeight + verticalGap + cardHeight, alignment: .leading)
                .contentShape(Rectangle())
                .clipped()
                // A recognized swipe cancels the card's tap.
                .highPriorityGesture(pageGesture(stride: stride))
                .animation(pageAnimation, value: translation)

                HStack(spacing: 6) {
                    carouselButton(L10n.text("Edit"), height: buttonHeight) { editing = current }
                    // Presets are not available yet.
                    carouselButton(L10n.text("Choose preset"), height: buttonHeight) {}
                        .disabled(true)
                        .opacity(0.45)
                }
                .padding(.horizontal, 10)
            }
            .padding(.bottom, bottomPadding)
            .frame(width: width, height: viewport.size.height)
        }
        .ignoresSafeArea(.container, edges: .bottom)
    }

    private func page(_ kind: CanvasLayoutKind, cardWidth: CGFloat, titleHeight: CGFloat,
                      verticalGap: CGFloat, stride: CGFloat) -> some View {
        VStack(spacing: verticalGap) {
            Text(L10n.text(kind.title))
                .font(.headline)
                .lineLimit(1)
                .minimumScaleFactor(0.6)
                .frame(width: stride - 6, height: titleHeight)
                .opacity(titleOpacity(for: kind, stride: stride))
            Button {
                if kind == current {
                    editing = kind
                } else {
                    withAnimation(pageAnimation) { current = kind }
                }
            } label: {
                CanvasLayoutPreviewCard(layout: layout(for: kind), kind: kind,
                                        instrument: instrument, width: cardWidth)
            }
            .buttonStyle(.plain)
            .accessibilityLabel(L10n.text(kind.title))
            .accessibilityHint(L10n.text("Edit"))
            .accessibilityAdjustableAction { direction in
                switch direction {
                case .increment: selectPage(by: 1)
                case .decrement: selectPage(by: -1)
                @unknown default: break
                }
            }
        }
        .accessibilityHidden(kind != current)
    }

    /// Only the middle title and the one the swipe brings in are visible.
    private func titleOpacity(for kind: CanvasLayoutKind, stride: CGFloat) -> Double {
        guard let index = Self.pages.firstIndex(of: kind) else { return 0 }
        let position = CGFloat(pageIndex) - translation / stride
        return Double(max(0, 1 - abs(position - CGFloat(index))))
    }

    private func carouselButton(_ title: String, height: CGFloat,
                                action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(title)
                .font(.body.weight(.medium))
                .lineLimit(1)
                .minimumScaleFactor(0.5)
                .padding(.horizontal, 8)
                .frame(maxWidth: .infinity)
                .frame(height: height)
                .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .background {
            // The palette carousel's buttons.
            Capsule()
                .fill(LinearGradient(colors: [.white.opacity(0.14), .white.opacity(0.08)],
                                     startPoint: .top, endPoint: .bottom))
                .overlay { Capsule().strokeBorder(.white.opacity(0.1), lineWidth: 1) }
        }
    }

    private func selectPage(by step: Int) {
        let target = min(Self.pages.count - 1, max(0, pageIndex + step))
        withAnimation(pageAnimation) { current = Self.pages[target] }
    }

    private func pageGesture(stride: CGFloat) -> some Gesture {
        DragGesture(minimumDistance: 8)
            .updating($translation) { value, translation, _ in
                let atEdge = (pageIndex == 0 && value.translation.width > 0)
                    || (pageIndex == Self.pages.count - 1 && value.translation.width < 0)
                // Resist past the first and last card.
                translation = atEdge ? value.translation.width / 3 : value.translation.width
            }
            .onEnded { value in
                let travel = abs(value.predictedEndTranslation.width) > abs(value.translation.width)
                    ? value.predictedEndTranslation.width : value.translation.width
                guard abs(travel) > stride * 0.3 else { return }
                selectPage(by: travel < 0 ? 1 : -1)
            }
    }
}
