import Combine
import SwiftUI
import WatchKit

struct WatchToolSettingsView: View {
    @AppStorage(AppLanguage.storageKey) private var languageCode = AppLanguage.defaultCode
    @ObservedObject var controller: CanvasController
    @ObservedObject var tutorial = TutorialSession.inactive
    var tutorialColors: [InkPreset] = InkPaletteLibrary.tutorial.activePalette.selectedColors
    /// The tutorial owns the corner button, so it also presents Information through this.
    var tutorialShowsInformation: Binding<Bool>? = nil
    @Environment(\.tutorialHintReservedHeight) private var tutorialHintReservedHeight
    @State private var ownShowsInformation = false
    private var showsInformation: Bool {
        get { tutorialShowsInformation?.wrappedValue ?? ownShowsInformation }
        nonmutating set {
            if let binding = tutorialShowsInformation { binding.wrappedValue = newValue }
            else { ownShowsInformation = newValue }
        }
    }
    @AppStorage("watch.inkPalette.v1") private var paletteData = Data()
    @AppStorage("watch.inkPalettes.v2") private var palettesData = Data()
    /// The canvas's leading corner, which opens the palette or Information from here.
    var corner: ToolSettingsCorner? = nil
    @State private var showsPalette = false
    /// Add color opens the HSB and RGB editor straight away, not the palette first.
    @State private var showsColorEditor = false
    private var showsPaletteCover: Bool { showsPalette || showsColorEditor }
    @State private var selectsAddColor = false

    // Decode only when stored palettes change, not for every computed property
    // read during a page transition or Crown update.
    @State private var paletteLibrary = InkPaletteLibrary.initial
    /// The active palette's selected colors, built once per palette change: `colors` and
    /// `colorIndex` are read many times per body, and rebuilding the list each time made
    /// large palettes lag on every Crown step.
    @State private var paletteColors = InkPaletteLibrary.initial.activePalette.selectedColors

    private func reloadPaletteLibrary() {
        paletteLibrary = InkPaletteLibrary.decode(palettesData, legacy: paletteData)
        paletteColors = paletteLibrary.activePalette.selectedColors
    }
    private var isAddingColor: Bool { selectsAddColor }

    private func openPalette() {
        guard !tutorial.isActive else { return }
        crownFocused = false
        showsColorEditor = true
    }

    private func savePalettes(_ library: InkPaletteLibrary) {
        if let data = try? JSONEncoder().encode(library) { palettesData = data }
        let updated = library.activePalette
        if !updated.selectedColors.contains(where: { $0.rgba == controller.pencilStyle.color }),
           let first = updated.selectedColors.first {
            controller.pencilStyle.color = first.rgba
        }
        selectsAddColor = false
    }

    private func selectColor(_ index: Int) {
        if index == colors.count && includesAddColor {
            selectsAddColor = true
        } else if colors.indices.contains(index) {
            var index = index
            // Colors already on the canvas are skipped in the direction of travel,
            // and turning back onto them keeps the newly chosen one.
            if tutorial.locksLessonColor {
                guard index != colorIndex else { return }
                let step = index < colorIndex ? -1 : 1
                while colors.indices.contains(index), lessonColors.contains(colors[index].rgba) { index += step }
                guard colors.indices.contains(index) else { return }
            }
            selectsAddColor = false
            controller.pencilStyle.color = colors[index].rgba
        }
    }
    /// The Color page shows every color in a grid under a shrunken preview. Remembered,
    /// so whoever prefers the grid gets it on the next opening too.
    @AppStorage("watch.settings.colorGridExpanded") private var colorGridExpanded = false
    private var allowsColorGrid: Bool {
        AppReleaseFeatures.current.showsBrushEditorColorGrid && !tutorial.isActive
    }
    private var showsColorGrid: Bool { allowsColorGrid && colorGridExpanded && selection == .color }
    private var gridAnimation: Animation? {
        reduceMotion ? nil : .spring(response: 0.35, dampingFraction: 0.86)
    }

    private func setColorGridExpanded(_ expanded: Bool) {
        guard allowsColorGrid, colorGridExpanded != expanded else { return }
        WKInterfaceDevice.current().play(.click)
        withAnimation(gridAnimation) { colorGridExpanded = expanded }
        crownFocused = true
    }
    private let colorGridToggleSize: CGFloat = 28

    /// One button, at one spot under the color column in both layouts: the grid icon
    /// opens every color, the stroke icon brings the preview back.
    private var colorGridToggle: some View {
        Button {
            setColorGridExpanded(!colorGridExpanded)
        } label: {
            Image(systemName: showsColorGrid ? "scribble" : "square.grid.2x2.fill")
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(.white)
                .contentTransition(.symbolEffect(.replace))
                .frame(width: colorGridToggleSize, height: colorGridToggleSize)
                .background(.gray.opacity(0.4), in: Circle())
                .frame(width: 40, height: colorGridToggleSize)
                .contentShape(Rectangle())
        }
        .buttonStyle(.borderless)
        .disabled(!tutorial.allowsToolAdjustment(page: ToolSetting.color.rawValue))
        .accessibilityLabel(L10n.text(showsColorGrid ? "Hide colors" : "Show all colors"))
    }
    @State private var strokePreviewHeight: CGFloat = 0
    @Environment(\.layoutDirection) private var layoutDirection
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.scenePhase) private var scenePhase
    @FocusState private var crownFocused: Bool
    @AppStorage(WatchToolSettingsView.savedPageKey) private var savedPage = ToolSetting.color.rawValue
    @State private var selectedPage = 1
    @State private var didRestorePage = false

    private struct TutorialCrownFocusRequest: Equatable {
        let enabled: Bool
        let step: TutorialStep
        let page: Int
    }

    private var tutorialCrownFocusRequest: TutorialCrownFocusRequest {
        TutorialCrownFocusRequest(
            enabled: scenePhase == .active && !showsInformation && !showsPaletteCover && !tutorial.isPaletteLesson
                && tutorial.allowsToolAdjustment(page: selection.rawValue),
            step: tutorial.step, page: selection.rawValue)
    }

    private var selection: ToolSetting {
        get {
            let stored = ToolSetting(rawValue: selectedPage) ?? .color
            return availableSettings.contains(stored) ? stored : .instrument
        }
        nonmutating set { selectedPage = newValue.rawValue }
    }

    private var colors: [InkPreset] {
        guard tutorial.isActive else { return paletteColors }
        guard tutorial.locksLessonColor else { return tutorialColors }
        // Read live until the snapshot below is taken on appear, so the first frame matches.
        let used = lessonColors.isEmpty
            ? [controller.pencilStyle.color] + controller.document.layers.flatMap(\.strokes).map(\.style.color)
            : lessonColors
        // The repaint and layer-order lessons need a color that stands out from the drawing:
        // the colors on the canvas, and presets close to them (a color made on the wheel
        // near light blue hides Light blue), leave the list.
        let remaining = tutorialColors.filter { preset in
            !used.contains { TutorialColorSimilarity.isClose(preset.rgba, $0) }
        }
        return remaining.isEmpty ? tutorialColors : remaining
    }
    /// The tutorial reaches its palette through the corner button, so + is editor-only.
    private var includesAddColor: Bool { !tutorial.isActive }

    /// Pencil and pastel as they would look after a switch, so their previews are ready.
    private var upcomingTexturedStyles: [PencilStyle] {
        [DrawingInstrument.pencil, .crayon]
            .filter { instruments.contains($0) && $0 != controller.pencilStyle.instrument }
            .map(controller.style(for:))
    }

    private var isEraser: Bool { controller.pencilStyle.instrument == .eraser }
    private var instruments: [DrawingInstrument] {
        guard let tool = tutorial.lessonInstrument else { return DrawingInstrument.displayOrder }
        let brush = lessonBrush ?? controller.pencilStyle.instrument
        return DrawingInstrument.displayOrder.filter { $0 == brush || $0 == tool }
    }
    /// The brush in use when the fill or blur lesson opened the settings.
    @State private var lessonBrush: DrawingInstrument?
    /// Colors already on the canvas when a repaint or layer-order lesson opened the settings.
    @State private var lessonColors: [SIMD4<Float>] = []
    private var instrumentIndex: Int { instruments.firstIndex(of: controller.pencilStyle.instrument) ?? 0 }

    private var availableSettings: [ToolSetting] { Self.availableSettings(for: controller.pencilStyle) }

    static func availableSettings(for style: PencilStyle) -> [ToolSetting] {
        switch style.instrument {
        case .eraser: style.eraserMode == .pixels
            ? [.width, .opacity, .instrument, .mode]
            : [.width, .instrument, .mode]
        case .blur: [.blurStrength, .width, .blurRadius, .instrument]
        case .fill: [.color, .sensitivity, .opacity, .instrument]
        case .reed: [.color, .width, .opacity, .instrument, .direction]
        default: [.color, .width, .opacity, .instrument]
        }
    }

    static let savedPageKey = "watch.settings.lastPage"

    /// Whether the settings will open on the Color page, before they restore it on appear.
    static func opensOnColorPage(style: PencilStyle) -> Bool {
        let saved = UserDefaults.standard.object(forKey: savedPageKey) as? Int ?? ToolSetting.color.rawValue
        return saved == ToolSetting.color.rawValue && availableSettings(for: style).contains(.color)
    }

    /// Makes the next opening start on `page`, the page it then remembers anyway, so the
    /// corner shows the palette or Information from the first frame. A tool without
    /// that page keeps its own.
    static func opensNext(on page: ToolSetting, style: PencilStyle) {
        guard availableSettings(for: style).contains(page) else { return }
        UserDefaults.standard.set(page.rawValue, forKey: savedPageKey)
    }

    private var tutorialSwipeTarget: ToolSetting? {
        guard tutorial.acceptsActions, !showsInformation, !showsPaletteCover else { return nil }
        switch tutorial.step {
        case .openWidth: return .width
        case .openOpacity: return .opacity
        case .openTool, .chooseReed: return .instrument
        case .openAngle: return .direction
        default: return nil
        }
    }

    private var tutorialSwipeDirection: CGFloat? {
        guard let target = tutorialSwipeTarget,
              let currentIndex = availableSettings.firstIndex(of: selection),
              let targetIndex = availableSettings.firstIndex(of: target),
              currentIndex != targetIndex else { return nil }
        let forward = targetIndex > currentIndex
        return forward == (layoutDirection == .leftToRight) ? -1 : 1
    }

    private var valueTitle: String {
        switch selection {
        case .blurStrength: L10n.percent(Double(controller.pencilStyle.effectiveBlurStrength))
        case .blurRadius: L10n.format("%d pt", Int(controller.pencilStyle.effectiveBlurRadius))
        case .sensitivity: L10n.percent(Double(controller.pencilStyle.effectiveFillSensitivity))
        case .opacity: L10n.percent(Double(controller.pencilStyle.effectiveOpacity))
        case .width: L10n.format("%d pt", Int(controller.pencilStyle.width))
        case .color: isAddingColor ? L10n.text("Add colors") : colors[colorIndex].name
        case .instrument: controller.pencilStyle.instrument.title
        case .mode: controller.pencilStyle.eraserMode.title
        case .direction: "\(Int(controller.pencilStyle.reedAngle))°"
        }
    }

    private var usesValueControl: Bool {
        selection == .sensitivity || selection == .opacity || selection == .width || selection == .blurStrength || selection == .blurRadius
    }

    private func valueControl() -> some View {
        ToolValueControl(value: crownValue,
                         range: (selection == .width || selection == .blurRadius ? 1 : 0)...crownMaximum,
                         valueTitle: valueTitle, title: selection.title,
                         isEnabled: tutorial.allowsToolAdjustment(page: selection.rawValue))
    }

    private var crownMaximum: Double {
        switch selection {
        case .opacity, .sensitivity, .blurStrength: 100
        case .blurRadius: 30
        case .width: Double(controller.maximumWidth)
        case .color: Double(colors.count - (includesAddColor ? 0 : 1))
        case .instrument: Double(instruments.count - 1)
        case .mode: 1
        case .direction: 90
        }
    }

    private var colorIndex: Int {
        if isAddingColor { return colors.count }
        return colors.firstIndex { $0.rgba == controller.pencilStyle.color } ?? 0
    }

    // One focused Crown target; changing the page changes what it edits.
    private var crownValue: Binding<Double> {
        Binding {
            switch selection {
            case .blurStrength: Double((controller.pencilStyle.effectiveBlurStrength * 100).rounded())
            case .blurRadius: Double(controller.pencilStyle.effectiveBlurRadius)
            case .sensitivity: Double((controller.pencilStyle.effectiveFillSensitivity * 100).rounded())
            case .opacity: Double((controller.pencilStyle.effectiveOpacity * 100).rounded())
            case .width: Double(controller.pencilStyle.width)
            case .color: Double(colorIndex)
            case .instrument: Double(instrumentIndex)
            case .mode: Double(controller.pencilStyle.eraserMode.rawValue)
            case .direction: Double(controller.pencilStyle.reedAngle)
            }
        } set: { value in
            guard !showsInformation, !showsPaletteCover, !tutorial.isPaletteLesson,
                  tutorial.allowsToolAdjustment(page: selection.rawValue) else { return }
            tutorial.activity()
            if selection == .instrument {
                let index = min(instruments.count - 1, max(0, Int(value.rounded())))
                if index > instrumentIndex { tutorial.record(.browsedTools) }
                controller.selectInstrument(instruments[index])
                return
            }
            var style = controller.pencilStyle
            switch selection {
            case .blurStrength:
                style.blurStrength = Float(min(100, max(0, value.rounded()))) / 100
            case .blurRadius:
                style.blurRadius = Float(min(30, max(1, value.rounded())))
            case .sensitivity:
                style.fillSensitivity = Float(min(100, max(0, value.rounded()))) / 100
            case .opacity:
                style.opacity = Float(min(100, max(0, value.rounded()))) / 100
            case .width:
                style.width = Float(min(crownMaximum, max(1, value.rounded())))
            case .mode:
                style.eraserMode = value.rounded() < 1 ? .pixels : .objects
            case .direction:
                style.reedAngle = Float(min(90, max(-90, value.rounded())))
            case .color:
                selectColor(min(Int(crownMaximum), max(0, Int(value.rounded()))))
                return
            case .instrument:
                break
            }
            // Fractional Crown events often round to the same setting.
            // Avoid publishing those duplicates to every observing view.
            if style != controller.pencilStyle { controller.pencilStyle = style }
        }
    }

    @ScaledMetric(relativeTo: .caption2) private var previewCaptionHeight: CGFloat = 16
    private let topChromeHeight: CGFloat = 40

    private var pageAnimation: Animation? {
        reduceMotion ? nil : .easeInOut(duration: 0.3)
    }

    var body: some View {
        VStack(spacing: tutorial.isActive ? 0 : 4) {
            VStack(spacing: 0) {
                GeometryReader { settingsGeometry in
                    let angleHeight = settingsGeometry.size.height + (tutorial.isActive ? 40 : 0)
                    let angleScale = tutorial.isActive
                        ? min(1, max(0, angleHeight) / ToolDirectionControl.idealSize.height) : 1
                    let panelWidth = showsColorGrid ? 0 : selection == .direction
                        ? ToolDirectionControl.idealSize.width * angleScale : 40
                    let panelSpacing = showsColorGrid ? 0 : selection == .direction ? 8 * angleScale : 8
                    HStack(spacing: panelSpacing) {
                        ToolPreviewLayout(captionSpace: usesValueControl ? 0 : previewCaptionHeight + 6,
                                          captionHeight: previewCaptionHeight) {
                            ToolStrokePreview(style: controller.pencilStyle,
                                              fillPreviewSize: CGSize(width: settingsGeometry.size.width,
                                                                      height: max(1, settingsGeometry.size.height - 22)),
                                              upcomingTexturedStyles: upcomingTexturedStyles)
                                .overlay {
                                    // The grid's own + cell stands in for the prompt on the strip.
                                    if selection == .color && isAddingColor && !showsColorGrid {
                                        Button {
                                            openPalette()
                                        } label: {
                                            AddColorsPrompt()
                                            .frame(maxWidth: .infinity, maxHeight: .infinity)
                                            .background {
                                                // Overscan the largest viewport throughout page transitions;
                                                // the shared viewport shape clips the excess below.
                                                Color.black.opacity(0.85)
                                                    .frame(width: settingsGeometry.size.width * 2,
                                                           height: settingsGeometry.size.height * 2)
                                            }
                                            .contentShape(Rectangle())
                                        }
                                        .buttonStyle(StaticPalettePromptButtonStyle())
                                        .transition(.opacity)
                                    }
                                }
                                .overlay {
                                    if let direction = tutorialSwipeDirection {
                                        TutorialToolSwipeGuide(direction: direction)
                                            .id(direction)
                                    }
                                }
                                // Composite before clipping so the paper cannot leave
                                // a separately antialiased bright edge under the overlay.
                                .compositingGroup()
                                .clipShape(ToolStrokePreview.viewportShape)
                                .animation(reduceMotion ? nil : .easeInOut(duration: 0.25),
                                           value: selection == .color && isAddingColor && !showsColorGrid)
                                .background {
                                    GeometryReader { previewGeometry in
                                        Color.clear.preference(key: StrokePreviewHeightKey.self,
                                                               value: previewGeometry.size.height)
                                    }
                                }
                            Text(usesValueControl ? "" : valueTitle)
                                .font(.caption2)
                                .monospacedDigit()
                                .lineLimit(1)
                                .minimumScaleFactor(selection == .color && isAddingColor ? 0.5 : 0.7)
                                .frame(maxWidth: .infinity, alignment: .center)
                                .frame(height: previewCaptionHeight)
                                // Keep text replacement and its width out of the layout
                                // animation; only the outer opacity should animate.
                                .contentTransition(.identity)
                                .transaction { transaction in transaction.animation = nil }
                                // Reveal the caption after the viewport has made room.
                                .opacity(usesValueControl ? 0 : 1)
                                .animation(reduceMotion ? nil : .easeOut(duration: 0.10)
                                    .delay(usesValueControl ? 0 : 0.18), value: usesValueControl)
                                .accessibilityHidden(usesValueControl)
                        }
                        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
                        .animation(reduceMotion ? nil : .timingCurve(0.25, 0.1, 0.25, 1, duration: 0.28),
                                   value: usesValueControl)
                        // Keep both panels alive: animate their space and contents together.
                        GeometryReader { pickerGeometry in
                            let selectionOffset = tutorial.isActive && strokePreviewHeight > 0
                                ? (strokePreviewHeight - pickerGeometry.size.height) / 2 : 0
                            ZStack {
                                ToolInstrumentPicker(instruments: instruments, instrumentIndex: instrumentIndex,
                                                     isActive: selection == .instrument,
                                                     isEnabled: tutorial.allowsToolAdjustment(page: ToolSetting.instrument.rawValue),
                                                     extendsBeyondViewport: tutorial.isActive,
                                                     showsNavigationHints: !tutorial.isActive,
                                                     tutorial: tutorial) { instrument in
                                    guard tutorial.allowsToolAdjustment(page: ToolSetting.instrument.rawValue) else { return }
                                    tutorial.activity()
                                    tutorial.record(.browsedTools)
                                    controller.selectInstrument(instrument)
                                    crownFocused = true
                                }
                                .frame(width: 40)
                                .offset(y: selectionOffset)
                                .opacity(selection == .instrument ? 1 : 0)
                                .allowsHitTesting(selection == .instrument)
                                .accessibilityHidden(selection != .instrument)

                                ToolColorPicker(presets: colors, colorIndex: colorIndex, isActive: selection == .color,
                                                isEnabled: tutorial.allowsToolAdjustment(page: ToolSetting.color.rawValue),
                                                extendsBeyondViewport: tutorial.isActive,
                                                showsNavigationHints: !tutorial.isActive,
                                                includesAddButton: includesAddColor,
                                                tutorial: tutorial,
                                                reservedBottomHeight: allowsColorGrid ? colorGridToggleSize + 2 : 0) { index in
                                    guard tutorial.allowsToolAdjustment(page: ToolSetting.color.rawValue) else { return }
                                    tutorial.activity()
                                    selectColor(index)
                                    crownFocused = true
                                }
                                    .frame(width: 40)
                                    .offset(y: selectionOffset)
                                    .opacity(selection == .color && !showsColorGrid ? 1 : 0)
                                    .allowsHitTesting(selection == .color && !showsColorGrid)
                                    .accessibilityHidden(selection != .color || showsColorGrid)

                                ToolEraserModePicker(selectedMode: controller.pencilStyle.eraserMode,
                                                    isEnabled: tutorial.allowsToolAdjustment(page: ToolSetting.mode.rawValue)) { mode in
                                    guard tutorial.allowsToolAdjustment(page: ToolSetting.mode.rawValue) else { return }
                                    controller.pencilStyle.eraserMode = mode
                                    crownFocused = true
                                }
                                    .frame(width: 40)
                                    .opacity(selection == .mode ? 1 : 0)
                                    .scaleEffect(reduceMotion || selection == .mode ? 1 : 0.35)
                                    .allowsHitTesting(selection == .mode)
                                    .accessibilityHidden(selection != .mode)


                                if usesValueControl {
                                    valueControl()
                                        .frame(height: pickerGeometry.size.height)
                                }

                                if !tutorial.isActive && selection == .direction {
                                    ToolDirectionControl(angle: controller.pencilStyle.reedAngle,
                                                         isEnabled: tutorial.allowsToolAdjustment(page: ToolSetting.direction.rawValue),
                                                         onAdjust: { adjustDirection(by: $0) })
                                        .frame(width: 40)
                                        .transition(.opacity)
                                }
                            }
                            .frame(width: pickerGeometry.size.width, height: pickerGeometry.size.height)
                        }
                        .frame(width: panelWidth)
                        .modifier(ToolPickerViewportClip(isEnabled: !tutorial.isActive))
                    }
                    .frame(width: settingsGeometry.size.width, height: settingsGeometry.size.height)
                }
                // The grid replaces the viewport entirely.
                .frame(height: showsColorGrid ? 0 : nil)
                .opacity(showsColorGrid ? 0 : 1)
                .allowsHitTesting(!showsColorGrid)
                .accessibilityHidden(showsColorGrid)

                if showsColorGrid {
                    ToolColorGrid(presets: colors, selectedIndex: colorIndex, title: valueTitle,
                                  topInset: topChromeHeight, bottomInset: colorGridToggleSize + 4,
                                  includesAddButton: includesAddColor,
                                  isEnabled: tutorial.allowsToolAdjustment(page: ToolSetting.color.rawValue)) { index in
                        tutorial.activity()
                        selectColor(index)
                        crownFocused = true
                    } onAdd: {
                        openPalette()
                    }
                    // Scroll under the clock and toolbar, as watch lists do.
                    .padding(.top, -topChromeHeight)
                    .transition(reduceMotion ? .opacity : .move(edge: .bottom).combined(with: .opacity))
                }
            }
            .overlay(alignment: .bottomTrailing) {
                if selection == .color && allowsColorGrid {
                    colorGridToggle
                        .transition(.opacity)
                }
            }
            .animation(pageAnimation, value: selection)
            .animation(gridAnimation, value: showsColorGrid)

            ToolSettingCarousel(availableSettings: availableSettings, selection: selection,
                                isEnabled: { tutorial.allowsToolPage($0.rawValue) }, onSelect: select,
                                tutorial: tutorial,
                                trailingInset: tutorial.isActive && selection == .direction ? 48 : 0)
                .frame(height: 30)
        }
        .overlay(alignment: .trailing) {
            if tutorial.isActive && selection == .direction {
                // Extend 8 pt to the bottom of the clock area and 2 pt to the card.
                // The control shares the remaining height among four equal gaps.
                GeometryReader { geometry in
                    let height = geometry.size.height + 10
                    let scale = min(1, max(0, height) / ToolDirectionControl.idealSize.height)
                    ToolDirectionControl(angle: controller.pencilStyle.reedAngle,
                                         isEnabled: tutorial.allowsToolAdjustment(page: ToolSetting.direction.rawValue),
                                         onAdjust: { adjustDirection(by: $0) },
                                         includesOuterSpacing: true)
                        .frame(width: ToolDirectionControl.idealSize.width,
                               height: max(ToolDirectionControl.idealSize.height,
                                           height / max(scale, 0.001)))
                        .scaleEffect(scale)
                        .frame(width: ToolDirectionControl.idealSize.width * scale,
                               height: height)
                        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topTrailing)
                        .offset(y: -8)
                }
                .transition(.opacity)
            }
        }
        // The tutorial angle panel lives outside the settings GeometryReader;
        // give its insertion/removal the same fade as the other vertical controls.
        .animation(pageAnimation, value: selection)
        .padding(.horizontal, 10)
        // Keep the preview and pickers below the toolbar in both editor and tutorial.
        .padding(.top, topChromeHeight)
        .padding(.bottom, tutorial.isActive ? tutorialHintReservedHeight : 8)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .overlay(alignment: .top) {
            if tutorial.isActive {
                Rectangle()
                    .fill(.regularMaterial)
                    .mask {
                        LinearGradient(stops: [
                            .init(color: .black, location: 0),
                            .init(color: .black, location: 0.65),
                            .init(color: .clear, location: 1)
                        ], startPoint: .top, endPoint: .bottom)
                    }
                    // End above the preview, independent of the system toolbar's fade.
                    .frame(height: topChromeHeight - 2)
                    .clipped()
                    .allowsHitTesting(false)
                    .accessibilityHidden(true)
            }
        }
        // A new lesson changes the card height after measurement. Animate the
        // entire settings layout, including the carousel and angle overlay.
        .animation(tutorial.isActive ? pageAnimation : nil, value: tutorialHintReservedHeight)
        // Picker alignment follows the preview's measured height on a later update.
        .animation(tutorial.isActive ? pageAnimation : nil, value: strokePreviewHeight)
        .onPreferenceChange(StrokePreviewHeightKey.self) { height in
            // Only the tutorial uses this measurement to align its picker.
            guard tutorial.isActive, strokePreviewHeight != height else { return }
            strokePreviewHeight = height
        }
        .environment(\.colorScheme, .dark)
        .contentShape(Rectangle())
        .focusable(!showsInformation && !showsPaletteCover && !tutorial.isPaletteLesson && tutorial.allowsToolAdjustment(page: selection.rawValue))
        .focused($crownFocused)
        .modifier(SteppedCrownModifier(
            value: crownValue,
            range: (selection == .width || selection == .blurRadius ? 1 : selection == .direction ? -90 : 0)...crownMaximum,
            sensitivity: selection == .opacity || selection == .sensitivity || selection == .direction ? .high : .low,
            crownUnitsPerStep: selection == .opacity || selection == .sensitivity || selection == .direction ? 4 : 1,
            context: selectedPage,
            onChange: { [step = tutorial.step] event in
                tutorial.usedCrown(in: step, velocity: event.velocity)
            }
        ))
        .task(id: tutorialCrownFocusRequest) {
            // Keep the regular editor's focus behavior. In the tutorial, both
            // a lesson change and a picker-page change can replace focus peers
            // even though allowsToolAdjustment remains true.
            guard tutorial.isActive else { return }
            crownFocused = false
            guard tutorialCrownFocusRequest.enabled else { return }
            do {
                try await Task.sleep(for: .milliseconds(100))
                try Task.checkCancellation()
                crownFocused = true
            } catch {}
        }
        .simultaneousGesture(
            DragGesture(minimumDistance: 20)
                .onEnded { value in
                    guard !showsInformation, !showsPaletteCover else { return }
                    guard abs(value.translation.width) > abs(value.translation.height) else {
                        // Swiping up on the Color page trades the viewport for every color.
                        if allowsColorGrid, value.translation.height < -30, selection == .color, !colorGridExpanded {
                            setColorGridExpanded(true)
                        }
                        return
                    }
                    guard let current = availableSettings.firstIndex(of: selection) else { return }
                    // Match the carousel’s mirrored order in Arabic and Hebrew.
                    let movesForward = layoutDirection == .rightToLeft
                        ? value.translation.width > 0 : value.translation.width < 0
                    let next = current + (movesForward ? 1 : -1)
                    if availableSettings.indices.contains(next) { select(availableSettings[next]) }
                }
        )
        // The leading corner is installed by the canvas toolbar (`ToolSettingsCornerIcon`)
        // and in the tutorial by the player, outside the fade that opens these settings:
        // inserted from here, the toolbar moved the new item into place from the corner.
        .fullScreenCover(isPresented: $showsPalette, onDismiss: { crownFocused = true }) {
            InkPaletteBrowser(library: paletteLibrary, controller: controller, onSave: savePalettes)
                .environment(\.colorScheme, .dark)
        }
        .fullScreenCover(isPresented: $showsColorEditor, onDismiss: { crownFocused = true }) {
            // Starts from white; saving adds the color to the active palette and picks it.
            InkPaletteBrowser(library: paletteLibrary, controller: controller,
                              initialColor: CustomInkEditor.newColor, closesWithColorEditor: true,
                              onSave: savePalettes)
                .environment(\.colorScheme, .dark)
        }
        .fullScreenCover(isPresented: Binding(get: { showsInformation },
                                              set: { showsInformation = $0 }), onDismiss: {
            tutorial.record(.closedInfo)
            tutorial.changedStyle(from: controller.pencilStyle, to: controller.pencilStyle, page: selection.rawValue)
            if !tutorial.isActive { crownFocused = true }
        }) {
            ToolInformationView(
                title: selection == .mode ? controller.pencilStyle.eraserMode.title
                    : selection == .instrument ? controller.pencilStyle.instrument.title : selection.title,
                description: selection.helpDescription(for: controller.pencilStyle)
            )
            .presentationBackground(.black)
            .environment(\.colorScheme, .dark)
        }
        .onChange(of: tutorial.step) { _, step in
            if step == .openWidth { selectsAddColor = false }
        }
        .onChange(of: palettesData) { _, _ in reloadPaletteLibrary() }
        .onChange(of: paletteData) { _, _ in reloadPaletteLibrary() }
        .onAppear {
            reloadPaletteLibrary()
            if let tool = tutorial.lessonInstrument, controller.pencilStyle.instrument != tool {
                lessonBrush = controller.pencilStyle.instrument
            }
            if tutorial.locksLessonColor {
                lessonColors = [controller.pencilStyle.color]
                    + controller.document.layers.flatMap(\.strokes).map(\.style.color)
            }
            if !didRestorePage {
                selectedPage = tutorial.isActive ? tutorial.initialToolPage : savedPage
                didRestorePage = true
            }
            // Migrate the old eraser page, previously stored in the color slot.
            if isEraser && selectedPage == ToolSetting.color.rawValue { selectedPage = ToolSetting.mode.rawValue }
            else { selectedPage = selection.rawValue }
            // The initial page may equal the default and so never reach onChange below.
            tutorial.showedToolPage(selectedPage)
            if !tutorial.isActive { crownFocused = true }
            corner?.opensPalette = selection == .color
            corner?.onTap = { cornerTapped() }
        }
        .task {
            // The canvas shows its native bars again as these settings open, which rebuilds
            // the focus tree in the same update; watchOS then drops the request above and
            // the Crown no longer scrolls the pickers. Ask again once the tree has settled.
            guard !tutorial.isActive else { return }
            do { try await Task.sleep(for: .milliseconds(150)) } catch { return }
            if !showsInformation && !showsPaletteCover {
                crownFocused = true
            }
        }
        .onDisappear {
            controller.flushStylePreferences()
            corner?.opensPalette = nil
            corner?.onTap = {}
        }
        .onChange(of: selection) { _, setting in corner?.opensPalette = setting == .color }
        .onChange(of: tutorial.showsInstruction) { _, showing in
            if !tutorial.isActive {
                crownFocused = !showing && tutorial.allowsToolAdjustment(page: selection.rawValue)
            }
        }
        .onChange(of: tutorial.allowsToolAdjustment(page: selection.rawValue)) { _, allowed in
            if !tutorial.isActive { crownFocused = !showsInformation && allowed }
        }
        .onChange(of: selectedPage) { _, page in
            if !tutorial.isActive { savedPage = page }
            tutorial.changedPage(page)
            tutorial.changedStyle(from: controller.pencilStyle, to: controller.pencilStyle, page: page)
        }
        .onChange(of: controller.pencilStyle) { old, style in
            tutorial.changedStyle(from: old, to: style, page: selection.rawValue)
        }
        .onChange(of: controller.pencilStyle.instrument) { _, _ in
            withAnimation(pageAnimation) { selectedPage = selection.rawValue }
        }
    }

    /// The canvas's leading corner: the current palette on the Color page, Information elsewhere.
    private func cornerTapped() {
        crownFocused = false
        if selection == .color {
            showsPalette = true
        } else {
            showsInformation = true
        }
    }

    private func select(_ setting: ToolSetting) {
        guard tutorial.allowsToolPage(setting.rawValue) else { return }
        tutorial.activity()
        withAnimation(pageAnimation) {
            selection = setting
        }
        crownFocused = true
    }

    private func adjustDirection(by amount: Float) {
        guard tutorial.allowsToolAdjustment(page: ToolSetting.direction.rawValue) else { return }
        tutorial.activity()
        controller.pencilStyle.reedAngle = min(90, max(-90, controller.pencilStyle.reedAngle + amount))
        crownFocused = true
    }

}

private struct ToolPickerViewportClip: ViewModifier {
    let isEnabled: Bool

    @ViewBuilder
    func body(content: Content) -> some View {
        if isEnabled {
            // Clipping hides overflowing picker rows but does not limit their hit targets.
            content
                .contentShape(Rectangle())
                .clipped()
        } else {
            // Continue above the viewport, but stop before the horizontal settings carousel.
            content.mask {
                Rectangle()
                    .padding(.top, -40)
            }
        }
    }
}

private struct StrokePreviewHeightKey: PreferenceKey {
    static let defaultValue: CGFloat = 0

    static func reduce(value: inout CGFloat, nextValue: () -> CGFloat) {
        value = max(value, nextValue())
    }
}

/// Keep the viewport stationary and fully dimmed while the button is held.
private struct StaticPalettePromptButtonStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
    }
}

/// Match the camera guide while demonstrating only the required horizontal swipe.
struct TutorialToolSwipeGuide: View {
    let direction: CGFloat
    /// The wait before the arrow first appears.
    var delay: Duration = .seconds(1)
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var offset: CGFloat = 0
    @State private var visible = false

    var body: some View {
        Image(systemName: direction < 0 ? "arrow.left" : "arrow.right")
            .font(.title2.bold())
            .foregroundStyle(.white)
            .padding(10)
            .background(.regularMaterial, in: Circle())
            .offset(x: offset)
            .opacity(visible ? 1 : 0)
            .allowsHitTesting(false)
            .accessibilityHidden(true)
            .task(id: reduceMotion) {
                visible = false
                offset = 0
                do {
                    try await Task.sleep(for: delay)
                    try Task.checkCancellation()
                    visible = true
                    guard !reduceMotion else { return }
                    while !Task.isCancelled {
                        offset = -direction * 20
                        withAnimation(.easeInOut(duration: 0.7)) { offset = direction * 20 }
                        try await Task.sleep(for: .milliseconds(800))
                        withAnimation(.easeOut(duration: 0.2)) { visible = false }
                        try await Task.sleep(for: .milliseconds(250))
                        offset = -direction * 20
                        withAnimation(.easeIn(duration: 0.2)) { visible = true }
                        try await Task.sleep(for: .milliseconds(250))
                    }
                } catch {
                    visible = false
                    offset = 0
                }
            }
    }
}

/// Reflow at each shared scale before choosing the largest prompt that fits.
private struct AddColorsPrompt: View {
    var body: some View {
        ViewThatFits(in: .vertical) {
            prompt(scale: 1)
            prompt(scale: 0.9)
            prompt(scale: 0.8)
            prompt(scale: 0.7)
            prompt(scale: 0.6)
            prompt(scale: 0.5)
            prompt(scale: 0.4)
            prompt(scale: 0.3)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .padding(12)
    }

    private func prompt(scale: CGFloat) -> some View {
        ScaledPromptLayout(scale: scale) {
            VStack(spacing: 8) {
                Image(systemName: "plus.circle.fill")
                    .font(.system(size: 30))
                    .accessibilityHidden(true)
                Text(L10n.text("Tap to add more colors"))
                    .font(.headline)
                    .multilineTextAlignment(.center)
                    .lineLimit(nil)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .scaleEffect(scale)
        }
    }
}

/// A smaller visual scale gets a wider typesetting area, keeping the final width constant.
private struct ScaledPromptLayout: Layout {
    let scale: CGFloat

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        guard let content = subviews.first else { return .zero }
        let width = proposal.width.map { max(0, $0) / scale }
        let size = content.sizeThatFits(ProposedViewSize(width: width, height: nil))
        return CGSize(width: size.width * scale, height: size.height * scale)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        subviews.first?.place(
            at: CGPoint(x: bounds.midX, y: bounds.midY),
            anchor: .center,
            proposal: ProposedViewSize(width: bounds.width / scale, height: nil)
        )
    }
}

/// Two monochrome silhouettes communicate edge treatment without a color cue.
private struct FillEdgeIcon: Shape {
    let isSmooth: Bool

    func path(in rect: CGRect) -> Path {
        var path = Path()
        if isSmooth {
            // A gently uneven, closed ink blot with continuous rounded lobes.
            let count = 48
            let points = (0..<count).map { index -> CGPoint in
                let angle = Double(index) * 2 * Double.pi / Double(count)
                let radius = 0.42 + 0.035 * sin(angle * 5) + 0.02 * cos(angle * 3)
                return CGPoint(x: rect.midX + rect.width * radius * cos(angle),
                               y: rect.midY + rect.height * radius * sin(angle))
            }
            func middle(_ a: CGPoint, _ b: CGPoint) -> CGPoint {
                CGPoint(x: (a.x + b.x) / 2, y: (a.y + b.y) / 2)
            }
            path.move(to: middle(points[count - 1], points[0]))
            for index in points.indices {
                path.addQuadCurve(to: middle(points[index], points[(index + 1) % count]),
                                  control: points[index])
            }
            path.closeSubpath()
        } else {
            let grid = 11
            for y in 0..<grid {
                for x in 0..<grid {
                    let dx = Double(x) - 5, dy = Double(y) - 5
                    if dx * dx + dy * dy <= 25 {
                        path.addRect(CGRect(x: rect.minX + CGFloat(x) * rect.width / CGFloat(grid),
                                            y: rect.minY + CGFloat(y) * rect.height / CGFloat(grid),
                                            width: rect.width / CGFloat(grid), height: rect.height / CGFloat(grid)))
                    }
                }
            }
        }
        return path
    }
}

/// Interpolate the proposed viewport height itself, keeping its top edge fixed.
/// The caption always occupies its final position below the smaller viewport.
private struct ToolPreviewLayout: Layout {
    var captionSpace: CGFloat
    let captionHeight: CGFloat

    var animatableData: CGFloat {
        get { captionSpace }
        set { captionSpace = newValue }
    }

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        proposal.replacingUnspecifiedDimensions()
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize,
                       subviews: Subviews, cache: inout ()) {
        guard subviews.count == 2 else { return }
        subviews[0].place(at: bounds.origin, anchor: .topLeading,
                         proposal: ProposedViewSize(width: bounds.width,
                                                    height: max(1, bounds.height - captionSpace)))
        subviews[1].place(at: CGPoint(x: bounds.midX, y: bounds.maxY), anchor: .bottom,
                         proposal: ProposedViewSize(width: bounds.width, height: captionHeight))
    }
}

// MARK: - Leading corner

/// The tool settings' leading corner, shared by the settings and the canvas toolbar.
/// The canvas toolbar installs the button outside the fade that opens the settings, as it
/// does Done: installed by the settings themselves, the new toolbar item was laid out under
/// that fade and moved into place from the screen's corner.
final class ToolSettingsCorner: ObservableObject {
    /// Set by the settings while on screen; `nil` before they restore their page.
    @Published var opensPalette: Bool?
    var onTap: () -> Void = {}
}

/// The corner's label: the current palette on the Color page and Information elsewhere;
/// the icons cross-fade. The canvas toolbar shows it on its own leading button, so the
/// toolbar keeps one button in that corner as the settings open.
struct ToolSettingsCornerIcon: View {
    let opensPalette: Bool
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var isRevealed = false

    var body: some View {
        let swap: Animation? = reduceMotion ? nil : .easeInOut(duration: 0.25)
        ZStack {
            Image(systemName: "info.circle")
                .animation(swap) { icon in
                    icon.opacity(opensPalette ? 0 : 1)
                        .scaleEffect(reduceMotion || !opensPalette ? 1 : 0.6)
                }
            CurrentPaletteIcon()
                .animation(swap) { icon in
                    icon.opacity(opensPalette ? 1 : 0)
                        .scaleEffect(reduceMotion || opensPalette ? 1 : 0.6)
                }
        }
        // The icon appears on its button with the settings, scoped to its opacity.
        .animation(.easeInOut(duration: reduceMotion ? 0.15 : 0.25)) { icons in
            icons.opacity(isRevealed ? 1 : 0)
        }
        .onAppear { isRevealed = true }
    }
}
