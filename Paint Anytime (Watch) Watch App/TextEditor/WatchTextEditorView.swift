import SwiftUI

/// Typing text and setting how it looks, laid out as the brush editor: a large preview,
/// the current setting's control beside it and the carousel of settings below.
struct WatchTextEditorView: View {
    @AppStorage(AppLanguage.storageKey) private var languageCode = AppLanguage.defaultCode
    let controller: CanvasController
    /// Places the text on the canvas, given the preview's width.
    let onInsert: (CanvasText, CGFloat) -> Void
    @AppStorage("watch.inkPalette.v1") private var paletteData = Data()
    @AppStorage("watch.inkPalettes.v2") private var palettesData = Data()
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.layoutDirection) private var layoutDirection
    @FocusState private var crownFocused: Bool
    @State private var content = CanvasText.saved()
    @State private var pageIndex = 0
    @State private var previewWidth: CGFloat = 0
    @State private var showsHiddenLayerAlert = false
    @State private var fonts: [TextFont] = []
    @State private var colors = InkPreset.all

    private enum Page: String {
        case font = "Font", color = "Color", alignment = "Alignment"
        case outline = "Outline", outlineColor = "Outline color", size = "Size"
    }

    /// The outline's color follows its width, so showing or hiding it never moves the Outline page.
    private var pages: [Page] {
        content.outline > 0
            ? [.font, .color, .alignment, .outline, .outlineColor, .size]
            : [.font, .color, .alignment, .outline, .size]
    }

    private var page: Page { pages[min(pageIndex, pages.count - 1)] }
    private var usesValueControl: Bool { page == .outline || page == .size }
    private var pageAnimation: Animation? { reduceMotion ? nil : .easeInOut(duration: 0.3) }

    var body: some View {
        VStack(spacing: 4) {
            HStack(spacing: 8) {
                VStack(spacing: 4) {
                    preview
                    if !usesValueControl {
                        Text(verbatim: valueTitle)
                            .font(.caption2)
                            .lineLimit(1)
                            .minimumScaleFactor(0.7)
                    }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                control
                    .frame(width: 40)
                    .frame(maxHeight: .infinity)
                    // Each setting has its own control, which fades in with its page.
                    .id(page)
                    .transition(.opacity)
            }
            .animation(pageAnimation, value: page)
            CanvasResizeCarousel(selection: $pageIndex, titles: pages.map(\.rawValue))
                .frame(height: 30)
        }
        .padding(.horizontal, 10)
        // Below the toolbar, as in the brush editor.
        .padding(.top, 42)
        .padding(.bottom, 8)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .contentShape(Rectangle())
        .simultaneousGesture(DragGesture(minimumDistance: 20).onEnded { value in
            guard abs(value.translation.width) > abs(value.translation.height) else { return }
            let forward = (value.translation.width < 0) == (layoutDirection == .leftToRight)
            pageIndex = min(pages.count - 1, max(0, pageIndex + (forward ? 1 : -1)))
        })
        .focusable()
        .focused($crownFocused)
        .modifier(SteppedCrownModifier(value: crownValue, range: crownRange,
                                       sensitivity: .low, crownUnitsPerStep: 1, context: pageIndex))
        .ignoresSafeArea()
        .environment(\.colorScheme, .dark)
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                Button(action: insert) {
                    Image(systemName: "checkmark").foregroundStyle(.green)
                }
                .watchToolbarButtonStyle()
                .disabled(content.text.allSatisfy(\.isWhitespace))
                .accessibilityLabel(L10n.text("Done"))
            }
        }
        .alert(L10n.text("Layer is hidden"), isPresented: $showsHiddenLayerAlert) {
            Button(L10n.text("Show layer")) {
                controller.updateLayer(controller.selectedLayer.id) {
                    $0.isVisible = true
                    if $0.opacity <= 0 { $0.opacity = 1 }
                }
                onInsert(content, previewWidth)
            }
            Button(L10n.text("Cancel"), role: .cancel) {}
        }
        .onAppear {
            colors = InkPaletteLibrary.decode(palettesData, legacy: paletteData).activePalette.selectedColors
        }
        .onChange(of: pageIndex) { _, _ in crownFocused = true }
        .onDisappear { content.save() }
        .task(id: content.text) {
            crownFocused = true
            // Reading every font's letters takes a moment the first time.
            let text = content.text
            let available = await Task.detached { TextFont.available(for: text) }.value
            if !Task.isCancelled { fonts = available }
        }
    }

    private var preview: some View {
        Canvas { context, size in
            context.withCGContext { content.draw(in: $0, canvas: size) }
        }
        .background(ToolStrokePreview.paperColor)
        .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { previewWidth = $0 }
        .accessibilityElement()
        .accessibilityLabel(content.text)
        .overlay {
            if content.text.isEmpty {
                textInput {
                    Label(L10n.text("Enter text"), systemImage: "character.cursor.ibeam")
                        .font(.caption)
                        .foregroundStyle(.black)
                        .padding(8)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
            }
        }
        .overlay(alignment: .bottomTrailing) {
            if !content.text.isEmpty {
                textInput { inputIcon("character.cursor.ibeam") }
                    .buttonStyle(.plain)
                    .accessibilityLabel(L10n.text("Enter text"))
            }
        }
        .overlay(alignment: .bottomLeading) {
            if !content.text.isEmpty {
                newLineInput
                    .buttonStyle(.plain)
                    .accessibilityLabel(L10n.text("New line"))
            }
        }
        .clipShape(ToolStrokePreview.viewportShape)
    }

    /// Opens the system text input, which cannot be prefilled: the current text is its prompt.
    private func textInput<Content: View>(@ViewBuilder label: () -> Content) -> some View {
        TextFieldLink(prompt: Text(verbatim: content.text.isEmpty ? L10n.text("Enter text") : content.text)) {
            label()
        } onSubmit: { text in
            content.text = text
            crownFocused = true
        }
    }

    /// Opens the system text input for a line added below the current text.
    private var newLineInput: some View {
        TextFieldLink(prompt: Text(verbatim: L10n.text("New line"))) {
            inputIcon("return")
        } onSubmit: { line in
            if !line.isEmpty { content.text += "\n" + line }
            crownFocused = true
        }
    }

    private func inputIcon(_ systemName: String) -> some View {
        Image(systemName: systemName)
            .font(.system(size: 13, weight: .bold))
            .foregroundStyle(.white)
            .frame(width: 28, height: 28)
            .background(.black.opacity(0.55), in: Circle())
            .padding(5)
            .contentShape(Rectangle())
    }

    @ViewBuilder private var control: some View {
        switch page {
        case .font:
            TextOptionPicker(count: fonts.count, selection: fontIndex, title: { fonts[$0].id },
                             onSelect: select) { index in
                Text(verbatim: "Aa").font(Font(TextFont.font(fonts[index].id, size: 18)))
            }
        case .alignment:
            TextOptionPicker(count: alignments.count, selection: alignmentIndex, title: { alignments[$0].title },
                             onSelect: select) { index in
                Image(systemName: alignments[index].symbol)
            }
        case .color, .outlineColor:
            ToolColorPicker(presets: colors, colorIndex: colorIndex, isActive: true, isEnabled: true,
                            onSelect: select)
        case .outline, .size:
            ToolValueControl(value: crownValue, range: crownRange, valueTitle: valueTitle,
                             title: L10n.text(page.rawValue), isEnabled: true)
        }
    }

    private let alignments = CanvasText.Alignment.allCases
    private var alignmentIndex: Int { alignments.firstIndex(of: content.alignment) ?? 0 }
    private var fontIndex: Int { fonts.firstIndex { $0.id == content.font } ?? 0 }
    private var colorIndex: Int {
        let color = page == .outlineColor ? content.outlineColor : content.color
        return colors.firstIndex { $0.rgba == color } ?? 0
    }

    private var valueTitle: String {
        switch page {
        case .font: fonts.indices.contains(fontIndex) ? fonts[fontIndex].id : ""
        case .alignment: content.alignment.title
        case .color, .outlineColor: colors.indices.contains(colorIndex) ? colors[colorIndex].name : ""
        case .outline: L10n.format("%d pt", Int(content.outline))
        case .size: L10n.format("%d pt", Int(content.size))
        }
    }

    private var crownRange: ClosedRange<Double> {
        // The Crown needs a range that is never empty; `select` ignores missing choices.
        switch page {
        case .font: 0...Double(max(1, fonts.count - 1))
        case .alignment: 0...Double(alignments.count - 1)
        case .color, .outlineColor: 0...Double(max(1, colors.count - 1))
        case .outline: CanvasText.outlineRange
        case .size: CanvasText.sizeRange
        }
    }

    /// One focused Crown target; changing the page changes what it edits.
    private var crownValue: Binding<Double> {
        Binding {
            switch page {
            case .font: Double(fontIndex)
            case .alignment: Double(alignmentIndex)
            case .color, .outlineColor: Double(colorIndex)
            case .outline: content.outline
            case .size: content.size
            }
        } set: { proposed in
            let value = min(crownRange.upperBound, max(crownRange.lowerBound, proposed.rounded()))
            switch page {
            case .outline: content.outline = value
            case .size: content.size = value
            case .font, .alignment, .color, .outlineColor: select(Int(value))
            }
        }
    }

    private func insert() {
        // A hidden layer would hide the text too, and the lasso could not move it.
        let layer = controller.selectedLayer
        guard layer.isVisible, layer.opacity > 0 else { return showsHiddenLayerAlert = true }
        onInsert(content, previewWidth)
    }

    private func select(_ index: Int) {
        switch page {
        case .font: if fonts.indices.contains(index) { content.font = fonts[index].id }
        case .alignment: if alignments.indices.contains(index) { content.alignment = alignments[index] }
        case .color: if colors.indices.contains(index) { content.color = colors[index].rgba }
        case .outlineColor: if colors.indices.contains(index) { content.outlineColor = colors[index].rgba }
        case .outline, .size: break
        }
        crownFocused = true
    }
}
