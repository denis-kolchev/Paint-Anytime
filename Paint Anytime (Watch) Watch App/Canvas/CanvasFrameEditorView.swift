import SwiftUI

/// Canvas → Frame: the whole drawing with its frame, the frame's settings below it,
/// as the brush editor shows its stroke. A thickness of 0 is no frame.
/// The draft goes into the document as one Undo step when the page closes.
struct CanvasFrameEditorView: View {
    @AppStorage(AppLanguage.storageKey) private var languageCode = AppLanguage.defaultCode
    @AppStorage("watch.inkPalette.v1") private var paletteData = Data()
    @AppStorage("watch.inkPalettes.v2") private var palettesData = Data()
    @ObservedObject var controller: CanvasController
    let viewportSize: CGSize
    @Environment(\.displayScale) private var displayScale
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var draft: CanvasFrame
    @State private var preview: CGImage?
    /// The settings carousel's page; Thickness is the only one so far.
    @State private var page = 0
    @State private var showsColorEditor = false
    @FocusState private var crownFocused: Bool

    /// The width a frame starts with when its color is chosen before its thickness.
    private static let initialWidth: Float = 6

    init(controller: CanvasController, viewportSize: CGSize) {
        _controller = ObservedObject(wrappedValue: controller)
        self.viewportSize = viewportSize
        // Always the shape of this watch's screen, even for a frame made on another one.
        let corner = WatchScreenShape.current
        var frame = controller.document.frame ?? CanvasFrame(width: 0, cornerRatio: corner.ratio)
        frame.cornerRatio = corner.ratio
        frame.cornerExponent = corner.exponent
        _draft = State(initialValue: frame)
    }

    private var canvasSize: CGSize { controller.document.size(fallback: viewportSize) }

    /// A quarter of the shorter side keeps an opening in the middle on any canvas.
    private var maximumWidth: Double {
        let quarter = Double((min(canvasSize.width, canvasSize.height) / 4).rounded(.down))
        return max(1, min(Double(CanvasFrame.maximumWidth), quarter))
    }

    private var width: Binding<Double> {
        Binding {
            Double(draft.width)
        } set: { value in
            let next = Float(min(maximumWidth, max(0, value.rounded())))
            if next != draft.width { draft.width = next }
        }
    }

    private var valueTitle: String {
        draft.width > 0 ? L10n.format("%d pt", Int(draft.width)) : L10n.text("Off")
    }

    var body: some View {
        VStack(spacing: 4) {
            HStack(spacing: 8) {
                framePreview
                VStack(spacing: 4) {
                    ToolValueControl(value: width, range: 0...maximumWidth, valueTitle: valueTitle,
                                     title: L10n.text("Frame width"), isEnabled: true)
                        .frame(maxHeight: ToolValueControl.idealSize.height)
                    colorButton
                }
                .frame(width: 40)
            }
            .frame(maxHeight: .infinity)
            CanvasResizeCarousel(selection: $page, titles: ["Frame width"])
                .frame(height: 28)
        }
        .padding(.horizontal, 8)
        .padding(.bottom, 4)
        .ignoresSafeArea(.container, edges: .bottom)
        .navigationTitle(L10n.text("Frame"))
        .toolbarTitleDisplayMode(.inline)
        .contentShape(Rectangle())
        .focusable()
        .focused($crownFocused)
        .modifier(SteppedCrownModifier(value: width, range: 0...maximumWidth,
                                      sensitivity: .low, crownUnitsPerStep: 1, context: page))
        .navigationDestination(isPresented: $showsColorEditor) {
            CustomInkEditor(initialColor: draft.color, saveTitle: "Done",
                            eyedropperController: controller,
                            palette: InkPaletteLibrary.decode(palettesData, legacy: paletteData).activePalette) { preset in
                draft.color = preset.rgba
                // Choosing a color asks for a frame to see it on.
                if draft.width == 0 { draft.width = min(Self.initialWidth, Float(maximumWidth)) }
                // Saved now: this page may not appear again before the menu closes.
                commit()
            }
        }
        .onAppear { crownFocused = true }
        .onDisappear(perform: commit)
        .task {
            guard preview == nil else { return }
            let document = controller.document
            let size = canvasSize
            // About twice the preview's points: sharp enough, cheap on a large canvas.
            let scale = min(displayScale, 2 * 160 / max(1, max(size.width, size.height)))
            let rendered = await Task.detached(priority: .userInitiated) {
                WatchBitmapRenderer.render(document: document, size: size, scale: scale)
            }.value
            preview = rendered
        }
    }

    /// The drawing as the screen shows it: clipped to the screen's rounded shape, with the
    /// draft frame over every layer.
    private var framePreview: some View {
        GeometryReader { geometry in
            let size = canvasSize
            let scale = min(geometry.size.width / max(1, size.width), geometry.size.height / max(1, size.height))
            let screen = CanvasScreenShape(frame: draft, canvasSize: size)
            ZStack {
                CanvasBackgroundPreview(color: controller.document.effectiveBackgroundColor)
                if let preview {
                    Image(decorative: preview, scale: 1).resizable()
                }
                if draft.width > 0 {
                    CanvasFrameOverlay(frame: draft, canvasSize: size,
                                       canvasToScreen: CGAffineTransform(scaleX: scale, y: scale))
                }
            }
            .frame(width: size.width * scale, height: size.height * scale)
            .clipShape(screen)
            .overlay { screen.stroke(.white.opacity(0.25), lineWidth: 1) }
            .animation(reduceMotion ? nil : .easeOut(duration: 0.12), value: draft.width)
            .frame(width: geometry.size.width, height: geometry.size.height)
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(L10n.text("Frame"))
        .accessibilityValue(valueTitle)
    }

    /// Opens the color editor, as the canvas's color circle does in its layer settings.
    private var colorButton: some View {
        Button { showsColorEditor = true } label: {
            Circle()
                .fill(draft.swiftUIColor)
                .frame(width: 23, height: 23)
                .overlay { Circle().strokeBorder(.white.opacity(0.6), lineWidth: 1) }
                .frame(width: 40, height: 36)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(L10n.text("Frame color"))
    }

    /// One Undo step for the whole visit; the shape alone (another watch) is no change.
    private func commit() {
        let current = controller.document.frame
        guard draft.width != (current?.width ?? 0) || (draft.width > 0 && draft.color != current?.color) else { return }
        controller.setFrame(draft.width > 0 ? draft : nil)
    }
}
