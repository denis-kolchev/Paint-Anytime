import Combine
import Foundation
import CoreGraphics

@MainActor
final class TutorialPlayerController: ObservableObject {
    /// Canvas setting pages are the tutorial's own, like the layer pages: the menu's
    /// NavigationStack is nested in the host's, so its links would push over the whole lesson.
    enum Page {
        case canvas, tools, menu, gallery, layers, layerSettings, canvasSettings, canvasSize, perspective
        case drawingSettings, colorBlending, canvasEditor, autosave
        /// More → Tools; `tools` is the brush's own settings.
        case toolsMenu
    }

    let tutorial = TutorialSession()
    let lasso = WatchLassoController()
    let canvas = CanvasController(persistsPreferences: false)
    /// Practice guides in a disposable domain, so the lesson never changes the editor's guides.
    let guides: PerspectiveGuides
    @Published private(set) var page: Page = .canvas
    @Published private(set) var savedDrawing: CanvasExport?
    /// Bumped on every tutorial save so the view can show the saved notice on the canvas.
    @Published private(set) var saveRevision = 0
    @Published var confirmsClear = false
    @Published private(set) var saveError: String?
    @Published private(set) var editedLayerID: UUID?
    /// The layout saved in the tutorial's canvas editor; the user's own layout never changes.
    @Published private(set) var practiceLayout: CanvasControlLayout?
    /// The tour's own autosave switch; the user's setting never changes.
    @Published private(set) var practiceAutosaveEnabled = false
    /// The tour's own Show timer: on by default; turning it off hides the canvas countdown.
    @Published var practiceShowsTimer = true
    /// The lesson draws or erases on the canvas itself; the user's input waits.
    @Published private(set) var isDemonstrating = false
    private var demonstration: Task<Void, Never>?
    /// Identifies the running demonstration, so a cancelled one never unlocks input early.
    private var demonstrationID = UUID()
    private var didConfirmClear = false
    private let folder: URL
    private let chapters: [TutorialChapter]
    private var initialStyle = PencilStyle()
    private var subscriptions: Set<AnyCancellable> = []
    /// The saved place this run continues from, used once when it starts.
    private var resume: TutorialResumeSnapshot?
    private let resumeStore: TutorialResumeStore
    /// Resume writes run in order off the main actor, so an older point never lands last.
    private var resumeWrite: Task<Void, Never>?

    private static let guidesSuite = "PaintAnytimeTutorial.perspectiveGuides"

    init(folder: URL, chapters: [TutorialChapter] = TutorialChapter.allCases,
         resume: TutorialResumeSnapshot? = nil, resumeStore: TutorialResumeStore = TutorialResumeStore()) {
        self.folder = folder
        self.chapters = chapters
        self.resume = resume
        self.resumeStore = resumeStore
        // Never nil: the name is neither the app's bundle identifier nor the global domain.
        let guideDefaults = UserDefaults(suiteName: Self.guidesSuite)!
        guideDefaults.removePersistentDomain(forName: Self.guidesSuite)
        guides = PerspectiveGuides(defaults: guideDefaults)
        // The view observes this controller; nested objects still drive all UI updates.
        tutorial.objectWillChange.sink { [weak self] _ in self?.objectWillChange.send() }
            .store(in: &subscriptions)
        lasso.objectWillChange.sink { [weak self] _ in self?.objectWillChange.send() }
            .store(in: &subscriptions)
        canvas.objectWillChange.sink { [weak self] _ in self?.objectWillChange.send() }
            .store(in: &subscriptions)
        // Read on demand; retaining a copy would make every stroke commit copy the layers.
        tutorial.canvasDocument = { [weak canvas = self.canvas] in canvas?.document }
    }

    func startOrResume() {
        if !tutorial.isActive {
            // Carry the taught color, width, and opacity into the new brush without changing user preferences.
            canvas.setSynchronizeWidth(true)
            canvas.setSynchronizeColor(true)
            canvas.setSynchronizeOpacity(true)
            initialStyle = canvas.pencilStyle
            if let resume, resume.point.chapter == chapters.first?.rawValue, resume.point.isValid {
                tutorial.start(chapters: chapters,
                               resumingAt: (resume.point.lessonIndex, resume.point.stepIndex))
                restore(resume)
            } else {
                tutorial.start(chapters: chapters)
            }
            resume = nil
        } else { tutorial.resumeReminders() }
    }

    /// The canvas, brush and page as they were when the saved exercise began.
    private func restore(_ snapshot: TutorialResumeSnapshot) {
        let point = snapshot.point
        canvas.load(snapshot.document)
        canvas.setBlendingMode(point.style.blendingMode)
        canvas.pencilStyle = point.style
        tutorial.markerLineStrokeID = point.markerLineStrokeID
        practiceAutosaveEnabled = point.autosaveEnabled
        page = point.page == .menu ? .menu : .canvas
    }

    /// Saves the current exercise as the chapter's place to continue, if it is one.
    /// Deferred by a turn: a lesson that starts fresh clears the canvas in the same update
    /// that changes the step, and the saved canvas must be the cleared one.
    func scheduleResumePoint() {
        let step = tutorial.step
        Task { @MainActor [weak self] in
            await Task.yield()
            guard let self, self.tutorial.step == step else { return }
            self.recordResumePoint()
        }
    }

    private func recordResumePoint() {
        guard let chapter = tutorial.chapter, let position = tutorial.resumePosition,
              page == .canvas || page == .menu, !isDemonstrating else { return }
        let point = TutorialResumePoint(chapter: chapter.rawValue, lessonIndex: position.lesson,
                                        stepIndex: position.step, step: tutorial.step.rawValue,
                                        page: page == .menu ? .menu : .canvas, style: canvas.pencilStyle,
                                        markerLineStrokeID: tutorial.markerLineStrokeID,
                                        autosaveEnabled: practiceAutosaveEnabled, savedAt: Date())
        let snapshot = TutorialResumeSnapshot(point: point, document: canvas.document)
        enqueueResumeWrite { store in store.save(snapshot.point, document: snapshot.document) }
    }

    /// A finished chapter has nothing left to continue.
    func clearResumePoint(for chapter: TutorialChapter) {
        let chapter = chapter.rawValue
        enqueueResumeWrite { store in store.clear(chapter) }
    }

    private func enqueueResumeWrite(_ write: @escaping @Sendable (TutorialResumeStore) -> Void) {
        let previous = resumeWrite
        let store = resumeStore
        resumeWrite = Task.detached(priority: .utility) {
            await previous?.value
            write(store)
        }
    }

    func setActive(_ active: Bool) {
        if active { tutorial.resumeReminders() }
        else { tutorial.pauseReminders(); canvas.cancelStroke() }
    }

    /// Chapters stay independent: each one starts on a clean canvas with the default brush.
    /// A lesson that keeps the brush clears only the canvas.
    func beginChapter(keepsBrush: Bool = false) {
        stopDemonstration()
        tutorial.markerLineStrokeID = nil
        canvas.cancelStroke()
        lasso.deactivate()
        canvas.clear()
        // A blending lesson must not carry its mode into later chapters.
        canvas.setBlendingMode(initialStyle.blendingMode)
        if !keepsBrush { canvas.pencilStyle = initialStyle }
        practiceLayout = nil
        page = .canvas
    }

    func openLasso() {
        guard page == .canvas, tutorial.permits([.openLasso]) else { return }
        canvas.cancelStroke()
        lasso.setMode(.area)
        lasso.activate()
        tutorial.record(.openedLasso)
    }

    func finishLasso() {
        guard page == .canvas, tutorial.permits([.finishLasso]) else { return }
        lasso.deactivate()
        tutorial.record(.finishedLasso)
    }

    func openTools() {
        guard page == .canvas, tutorial.permits([.openTools]) else { return }
        canvas.cancelStroke()
        page = .tools
        tutorial.record(.openedTools)
        // The blur lesson starts with a 20 pt brush, so the softened band is easy to see.
        // Width synchronization carries it to the blur tool once the user picks it.
        if tutorial.lessonInstrument == .blur {
            canvas.pencilStyle.width = min(20, DrawingInstrument.blur.maximumWidth)
        }
    }
    func openLayers() {
        guard page == .canvas, tutorial.permits([.openLayers]) else { return }
        canvas.cancelStroke()
        page = .layers
        tutorial.record(.openedLayers)
    }
    func openLayerSettings(_ id: UUID) {
        guard page == .layers, tutorial.permits([.openLayerSettings]) else { return }
        editedLayerID = id
        page = .layerSettings
        tutorial.record(.openedLayerSettings)
    }
    func closeLayerSettings() {
        guard page == .layerSettings, tutorial.permits([.closeLayerSettings]) else { return }
        page = .layers
        tutorial.record(.closedLayerSettings)
    }
    func closeLayers() {
        guard page == .layers, tutorial.permits([.closeLayers]) else { return }
        page = .canvas
        tutorial.record(.closedLayers)
    }
    func closeTools() {
        guard page == .tools, tutorial.permits([.closeTools]) else { return }
        page = .canvas
        tutorial.record(.closedTools)
    }
    func openMenu() {
        guard page == .canvas, tutorial.permitsMenuButton else { return }
        canvas.cancelStroke()
        page = .menu
        tutorial.record(.openedMenu)
    }
    func openCanvasSettings() {
        guard page == .menu, tutorial.permits([.openCanvasSettings]) else { return }
        page = .canvasSettings
        tutorial.record(.openedCanvasSettings)
    }
    func openToolsMenu() {
        guard page == .menu, tutorial.permits([.openToolsMenu]) else { return }
        page = .toolsMenu
        tutorial.record(.openedToolsMenu)
    }
    /// Perspective guides sit on the Tools page, as in More → Tools.
    func openPerspective() {
        guard page == .toolsMenu, tutorial.permits([.openPerspective]) else { return }
        page = .perspective
        tutorial.record(.openedPerspective)
    }
    /// Back from the chosen guides leads to the menu, past Tools, as the lesson card asks.
    func leavePerspective() {
        guard page == .perspective, tutorial.permits([.leavePerspective]) else { return }
        page = .menu
        tutorial.record(.leftPerspective)
    }
    func leaveMenu() {
        guard page == .menu, tutorial.permits([.leaveMenu]) else { return }
        page = .canvas
        tutorial.record(.leftMenu)
    }
    func openCanvasEditor() {
        guard page == .canvasSettings, tutorial.permits([.openCanvasEditor]) else { return }
        practiceLayout = nil
        page = .canvasEditor
        tutorial.record(.openedCanvasEditor)
    }
    /// The checkmark keeps the layout for the tutorial canvas and returns to it.
    func finishCanvasEditor(_ layout: CanvasControlLayout) {
        guard page == .canvasEditor, tutorial.permits([.saveCanvasLayout]) else { return }
        practiceLayout = layout
        page = .canvas
        tutorial.record(.savedCanvasLayout)
    }
    /// The top slot the practice layout gave the group with the eraser toggle, while the
    /// lesson uses it.
    var practiceGroupSlot: Int? {
        guard page == .canvas,
              [.drawPracticeLine, .openPracticeGroup, .toggleEraser, .eraseStroke].contains(tutorial.step) else { return nil }
        return practiceLayout?.slots.indices.first { index in
            guard let slot = practiceLayout?.slots[index] else { return false }
            return CustomCanvasControls.isTop(index) && slot.isMorph && slot.actions.contains(.eraserToggle)
        }
    }
    /// The group's circle opens it; it stays usable while the lesson's eraser steps run.
    func openPracticeGroup() -> Bool {
        guard practiceGroupSlot != nil,
              tutorial.permits([.openPracticeGroup, .toggleEraser, .eraseStroke]) else { return false }
        tutorial.record(.openedPracticeGroup)
        return true
    }
    func toggleEraser() {
        guard practiceGroupSlot != nil, tutorial.permits([.toggleEraser, .eraseStroke]) else { return }
        canvas.cancelStroke()
        canvas.toggleEraser()
        tutorial.record(.toggledEraser)
    }
    func openCanvasSize() {
        guard page == .canvasSettings, tutorial.permits([.openCanvasSize]) else { return }
        page = .canvasSize
        tutorial.record(.openedCanvasSize)
    }
    func openAutosave() {
        guard page == .menu, tutorial.permits([.openAutosave]) else { return }
        page = .autosave
        tutorial.record(.openedAutosave)
    }
    func enableAutosave() {
        guard page == .autosave, tutorial.permits([.enableAutosave]) else { return }
        practiceAutosaveEnabled = true
        tutorial.record(.enabledAutosave)
    }
    /// Back from the switch returns to the menu, where the perspective part goes on.
    func leaveAutosave() {
        guard page == .autosave, tutorial.permits([.leaveAutosave]) else { return }
        page = .menu
        tutorial.record(.leftAutosave)
    }
    /// The tour's practice autosave: a copy of the drawing in the tutorial gallery only, so the
    /// selection lesson shows it. Unlike Save, it never reaches the user's gallery. The whole
    /// document is saved, so a copy after the canvas size lesson keeps the new size.
    /// Returns whether a copy was written. With Render debug → Save tutorial drawings off,
    /// nothing is written but the copy counts as made, so the step still saves only once.
    @discardableResult
    func autosave(size: CGSize, scale: CGFloat) -> Bool {
        guard page == .canvas, canvas.canClear else { return false }
        guard RenderDebugSettings.shared.savesTutorialDrawings else { return true }
        return (try? CanvasExporter.save(document: canvas.document, size: size, scale: scale, in: folder)) != nil
    }

    func openDrawingSettings() {
        guard page == .menu, tutorial.permits([.openDrawingSettings]) else { return }
        page = .drawingSettings
        tutorial.record(.openedDrawingSettings)
    }
    func openColorBlending() {
        guard page == .drawingSettings, tutorial.permits([.openColorBlending]) else { return }
        page = .colorBlending
        tutorial.record(.openedColorBlending)
    }

    /// Back from Color blending shows the list of drawing settings again.
    func leaveColorBlending() {
        guard page == .colorBlending, tutorial.permits([.leaveColorBlending]) else { return }
        page = .drawingSettings
        tutorial.record(.leftColorBlending)
    }
    /// Back from the drawing settings returns to the open menu.
    func leaveDrawingSettings() {
        guard page == .drawingSettings, tutorial.permits([.leaveDrawingSettings]) else { return }
        page = .menu
        tutorial.record(.leftDrawingSettings)
    }

    /// The canvas size lesson leaves its page once ✓ applies the size: the next lesson's •••
    /// begins on the resized canvas. The other lessons return through Back instead.
    func returnToCanvasAfterSetting() {
        guard [.menu, .canvasSettings, .canvasSize].contains(page),
              tutorial.step == .openMenu else { return }
        page = .canvas
    }

    /// Clears the canvas, draws a yellow marker line as if by hand, then hands the
    /// user a light blue marker that builds up color over it.
    func demonstrateMarkerLine(viewportSize: CGSize, reduceMotion: Bool) {
        stopDemonstration()
        isDemonstrating = true
        canvas.cancelStroke()
        lasso.deactivate()
        canvas.clear()
        canvas.setBlendingMode(.hybrid)
        var yellow = PencilStyle.initial(for: .marker)
        yellow.width = 20
        yellow.opacity = 1
        yellow.blendingMode = .hybrid
        canvas.pencilStyle = yellow
        let lineStyle = yellow
        let id = demonstrationID
        demonstration = Task { [weak self] in
            guard let self else { return }
            defer { if demonstrationID == id { isDemonstrating = false } }
            do {
                // Let the cleared paper settle before the line appears.
                try await Task.sleep(for: .milliseconds(reduceMotion ? 200 : 600))
                let paper = canvas.document.size(fallback: viewportSize)
                let steps = 36
                var time = Date().timeIntervalSinceReferenceDate
                for index in 0...steps {
                    try Task.checkCancellation()
                    let t = Float(index) / Float(steps)
                    // A gentle wave above the lesson card, wide enough to cross easily.
                    let position = SIMD2(Float(paper.width) * (0.14 + 0.72 * t),
                                         Float(paper.height) * (0.36 + 0.04 * sin(t * 2 * .pi)))
                    let sample = PointerSample(position: position, pressure: 1, timestamp: time)
                    switch index {
                    case 0: canvas.beginStroke(at: sample)
                    case steps: canvas.endStroke(at: sample)
                    default: canvas.continueStroke(at: sample)
                    }
                    time += 1.0 / 30
                    if !reduceMotion && index < steps { try await Task.sleep(for: .milliseconds(33)) }
                }
            } catch {
                if demonstrationID == id { canvas.cancelStroke() }
                return
            }
            tutorial.markerLineStrokeID = canvas.selectedLayer.strokes.last?.id
            var blue = lineStyle
            blue.color = InkPreset.all.first { $0.nameKey == "Light blue" }?.rgba ?? SIMD4(0.15, 0.7, 0.9, 1)
            canvas.pencilStyle = blue
        }
    }

    private func stopDemonstration() {
        demonstration?.cancel()
        demonstration = nil
        demonstrationID = UUID()
        isDemonstrating = false
    }
    func openGallery() { page = .gallery; tutorial.galleryIsOpen = true; tutorial.record(.openedGallery) }
    func closeGallery() {
        tutorial.galleryIsOpen = false
        tutorial.galleryIsFullscreen = false
        if tutorial.step == .returnToCanvas {
            page = .canvas
            tutorial.record(.returnedToCanvas)
        } else {
            page = .menu
        }
    }
    func undo() {
        guard page == .canvas, tutorial.permits([.history, .undoMarkerLine]), canvas.canUndo else { return }
        canvas.undo()
        guard tutorial.step == .undoMarkerLine else { return tutorial.record(.history) }
        // Each tap removes one of the user's strokes; the lesson goes on once only the
        // demonstrated yellow line is left, so Undo never reaches the line itself.
        let lineID = tutorial.markerLineStrokeID
        if canvas.selectedLayer.strokes.allSatisfy({ $0.id == lineID }) {
            tutorial.record(.undidMarkerLine)
        }
    }

    func redo() {
        guard page == .canvas, tutorial.permits([.history]), canvas.canRedo else { return }
        canvas.redo()
        tutorial.record(.history)
    }

    func requestClear() {
        guard page == .canvas, tutorial.permits([.clearCanvas]) else { return }
        tutorial.pauseReminders()
        confirmsClear = true
    }

    func confirmClear() {
        didConfirmClear = true
        confirmsClear = false
    }

    func didDismissClearConfirmation() {
        tutorial.resumeReminders()
        guard didConfirmClear else { return }
        didConfirmClear = false
        guard preserveDrawing() else { return }
        canvas.clear()
        tutorial.record(.cleared)
    }

    func save(size: CGSize, scale: CGFloat) {
        guard page == .canvas, tutorial.permits([.saveDrawing]) else { return }
        do {
            // Debug builds can skip the file: the lesson still plays the save, but the drawing
            // reaches neither the tutorial gallery nor, through `preserveDrawing`, the user's.
            if RenderDebugSettings.shared.savesTutorialDrawings {
                savedDrawing = try CanvasExporter.save(strokes: canvas.document.strokes,
                                                      size: size, scale: scale, in: folder)
            } else {
                savedDrawing = nil
            }
            canvas.markSaved()
            // Training never queues files to the real iPhone photo library.
            saveRevision += 1
            tutorial.record(.saved)
        } catch {
            tutorial.pauseReminders()
            saveError = error.localizedDescription
        }
    }

    /// Keep only the user's saved artwork; deleted work and bundled practice pictures stay out.
    @discardableResult
    func preserveDrawing() -> Bool {
        guard let drawing = savedDrawing,
              FileManager.default.fileExists(atPath: drawing.url.path) else { return true }
        do {
            let document = try CanvasExportStore.loadDocument(for: drawing)
            let image = try Data(contentsOf: drawing.url)
            _ = try CanvasExportStore.save(document: document, imageData: image,
                                           name: drawing.url.deletingPathExtension().lastPathComponent)
            return true
        } catch {
            tutorial.pauseReminders()
            saveError = error.localizedDescription
            return false
        }
    }

    func dismissSaveError() {
        saveError = nil
        tutorial.resumeReminders()
    }
}
