import Combine
import Foundation

@main
struct ArchitectureChecks {
    @MainActor static func checkClear() {
        let canvas = CanvasController(persistsPreferences: false)
        precondition(!canvas.canClear)
        var original = canvas.document
        let firstID = original.layers[0].id
        original.canvasSize = CGSize(width: 320, height: 240)
        original.resolution = 144
        original.layers[0].name = "Layer 7"
        original.layers[0].opacity = 0.3
        original.layers[0].isVisible = false
        original.layers[0].locksTransparency = true
        original.layers[0].strokes = [Stroke(points: [], style: PencilStyle())]
        original.layers.append(CanvasLayer(name: "Layer 8"))
        original.backgroundColor = SIMD4(1, 0, 0, 1)
        original.backgroundIsVisible = false
        canvas.load(original)
        precondition(canvas.canClear)
        canvas.clear()
        let cleared = canvas.document
        precondition(cleared.layers == [CanvasLayer(id: firstID)])
        precondition(canvas.selectedLayerID == firstID)
        precondition(cleared.backgroundColor == SIMD4(1, 1, 1, 1) && cleared.backgroundIsVisible)
        precondition(cleared.id == original.id && cleared.canvasSize == original.canvasSize
                     && cleared.resolution == original.resolution)
        precondition(!canvas.canClear)
        canvas.undo()
        precondition(canvas.document == original)
        canvas.redo()
        precondition(canvas.document == cleared)
        canvas.addLayer()
        precondition(canvas.selectedLayer.name == "Layer 2")
        canvas.clear()
        precondition(canvas.document.layers == [CanvasLayer(id: firstID)])

        // Each setting alone must enable clearing, even without any strokes.
        let edits: [(inout CanvasDocument) -> Void] = [
            { $0.layers.append(CanvasLayer(name: "Layer 2")) },
            { $0.layers[0].name = "Layer 9" },
            { $0.layers[0].opacity = 0.5 },
            { $0.layers[0].isVisible = false },
            { $0.layers[0].locksTransparency = true },
            { $0.backgroundColor = SIMD4(0, 0, 0, 1) },
            { $0.backgroundIsVisible = false }
        ]
        for edit in edits {
            var document = cleared
            edit(&document)
            canvas.load(document)
            precondition(canvas.canClear)
            canvas.clear()
            precondition(canvas.document == cleared && !canvas.canClear)
        }
    }

    @MainActor static func checkSelectionTransfer() {
        let canvas = CanvasController(persistsPreferences: false)
        let retained = Stroke(points: [], style: PencilStyle())
        let selected = Stroke(points: [], style: PencilStyle())
        let existing = Stroke(points: [], style: PencilStyle())
        var document = canvas.document
        document.layers[0].strokes = [retained, selected]
        document.layers.append(CanvasLayer(name: "Destination"))
        document.layers[1].strokes = [existing]
        canvas.load(document)
        canvas.moveSelection(strokes: [retained, selected], selectedIDs: [selected.id],
                             from: document.layers[0].id, to: document.layers[1].id)
        precondition(canvas.document.layers[0].strokes == [retained])
        precondition(canvas.document.layers[1].strokes == [existing, selected])
        precondition(canvas.selectedLayerID == document.layers[1].id)
        let moved = canvas.document
        canvas.undo()
        precondition(canvas.document == document)
        canvas.redo()
        precondition(canvas.document == moved)
    }

    /// Found by Tests/fuzz-history.sh: Undo must leave an existing layer selected, and an
    /// object eraser interrupted by Undo, Redo or Clear must not leave a half-erased step.
    @MainActor static func checkHistoryEdgeCases() {
        let layers = CanvasController(persistsPreferences: false)
        layers.load(CanvasDocument())
        let first = layers.selectedLayer.id
        layers.addLayer()
        let middle = layers.selectedLayer.id
        layers.addLayer()
        layers.selectLayer(middle)
        layers.addLayer()
        layers.undo()
        precondition(layers.selectedLayerID == middle, "Undo of Add layer selects the layer selected before it")
        layers.duplicateLayers([first])
        layers.undo()
        precondition(layers.selectedLayerID == middle, "Undo of Duplicate selects the layer selected before it")
        layers.redo()
        precondition(layers.document.layers.contains { $0.id == layers.selectedLayerID })

        let canvas = CanvasController(persistsPreferences: false)
        canvas.load(CanvasDocument())
        func sample(_ x: Float, _ y: Float) -> PointerSample {
            PointerSample(position: SIMD2(x, y), pressure: 1, timestamp: 0)
        }
        canvas.tools.pencilStyle = .initial(for: .monoline)
        for y: Float in [20, 60] {
            canvas.beginStroke(at: sample(10, y))
            canvas.continueStroke(at: sample(40, y))
            canvas.endStroke(at: sample(70, y))
        }
        let drawn = canvas.document
        precondition(drawn.strokes.count == 2)
        var objects = PencilStyle.initial(for: .eraser)
        objects.eraserMode = .objects
        objects.width = 8
        canvas.tools.pencilStyle = objects
        func eraseSecondStroke() {
            canvas.beginStroke(at: sample(40, 50))
            for y: Float in [58, 62, 66] { canvas.continueStroke(at: sample(40, y)) }
            precondition(canvas.document.strokes.count == 1, "the object eraser removes the crossed stroke while drawing")
        }
        eraseSecondStroke()
        canvas.undo()
        precondition(canvas.document.strokes.count == 1 && canvas.activeStroke == nil)
        canvas.redo()
        precondition(canvas.document == drawn, "Redo after Undo mid-erase restores the drawing before the eraser")
        eraseSecondStroke()
        canvas.clear()
        canvas.undo()
        precondition(canvas.document == drawn, "Undo of Clear mid-erase restores the drawing before the eraser")
    }

    @MainActor static func main() throws {
        checkSelectionTransfer()
        checkClear()
        checkHistoryEdgeCases()
        let fillCanvas = CanvasController(persistsPreferences: false)
        var fill = Stroke(points: [PointerSample(position: SIMD2(10, 10), pressure: 1, timestamp: 0)],
                          style: .initial(for: .fill))
        fill.fillRects = [SIMD4(0, 0, 50, 50)]
        fillCanvas.commitFill(fill)
        precondition(fillCanvas.document.strokes.count == 1 && fillCanvas.canUndo)
        fillCanvas.undo()
        precondition(fillCanvas.document.strokes.isEmpty)
        fillCanvas.redo()
        precondition(fillCanvas.document.strokes == [fill])
        precondition(BrushGeometry.touches(fill, from: SIMD2(40, 40), to: SIMD2(42, 42), radius: 1))
        precondition(!BrushGeometry.touches(fill, from: SIMD2(70, 70), to: SIMD2(80, 80), radius: 1))
        let order = DrawingInstrument.displayOrder
        precondition(order.last == .fill)
        precondition(DrawingInstrument.eraser.rawValue == 8)
        try checkOpacity()
        try checkShapeHistory()
        let white = SIMD4<Float>(1, 1, 1, 1)
        var whiteStyle = PencilStyle()
        whiteStyle.color = white
        for version in ["1.0", "1.1.0", "2.0"] {
            precondition(AppReleaseFeatures(version: version).availableStyle(whiteStyle).color == white,
                         "White must remain selectable regardless of tool release restrictions")
        }
        for (version, enabled) in [("1", false), ("1.0", false), ("1.0.9", false),
                                   ("1.1", true), ("1.1.0", true), ("1.1.9", true), ("1.2", true),
                                   ("1.2.0", true),
                                   ("1.10", true), ("2.0", true), ("0.9", false)] {
            let features = AppReleaseFeatures(version: version)
            precondition(features.showsPhotoTransferControls == enabled, "Photo transfer threshold: \(version)")
            precondition(features.allows(.watercolor) == enabled, "Watercolor threshold: \(version)")
            let dryToolsEnabled = ["1.2", "1.2.0", "1.10", "2.0"].contains(version)
            for tool in [DrawingInstrument.pencil, .crayon] {
                precondition(features.allows(tool) == dryToolsEnabled, "Tool threshold: \(version), \(tool)")
                let restored = features.availableStyle(PencilStyle.initial(for: tool))
                precondition(restored.instrument == (dryToolsEnabled ? tool : .monoline),
                             "Saved tool must respect release availability: \(version), \(tool)")
            }
            precondition(features.allows(.monoline) && features.allows(.eraser))
        }
        // TEMPORARY 1.2 threshold, matching AppReleaseFeatures.showsSketchAssist.
        for (version, enabled) in [("1.1", false), ("1.1.9", false), ("1.2", true), ("1.2.9", true), ("1.3", true), ("1.3.0", true),
                                   ("1.10", true), ("2.0", true), ("0.9", false)] {
            precondition(AppReleaseFeatures(version: version).showsSketchAssist == enabled,
                         "Sketch assist threshold: \(version)")
        }
        let suite = "PaintArchitectureChecks.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        let canvas = CanvasController(defaults: defaults)
        var notifications = 0
        let subscription = canvas.objectWillChange.sink { notifications += 1 }
        canvas.pencilStyle.color = white
        canvas.setSynchronizeColor(true)
        canvas.pencilStyle.width = 17
        canvas.setSynchronizeWidth(true)
        canvas.selectInstrument(.eraser)
        precondition(canvas.pencilStyle.width == 17)
        precondition(notifications > 0, "Tool changes must reach canvas observers")
        canvas.flushStylePreferences()
        let restored = CanvasController(defaults: defaults)
        precondition(restored.pencilStyle == canvas.pencilStyle)
        precondition(restored.synchronization == canvas.synchronization)
        let tutorial = CanvasController(defaults: defaults, persistsPreferences: false)
        tutorial.pencilStyle.width = 23
        tutorial.flushStylePreferences()
        precondition(CanvasController(defaults: defaults).pencilStyle == canvas.pencilStyle)
        canvas.selectInstrument(.monoline)
        precondition(canvas.pencilStyle.color == white, "White must survive tool switching and synchronization")
        let start = PointerSample(position: SIMD2(10, 10), pressure: 1, timestamp: 0)
        let end = PointerSample(position: SIMD2(30, 30), pressure: 1, timestamp: 1)
        canvas.beginStroke(at: start)
        let strokeID = canvas.activeStroke!.id
        canvas.endStroke(at: end)
        precondition(canvas.document.strokes.first?.id == strokeID)
        precondition(canvas.document.strokes.count == 1 && canvas.canUndo)
        precondition(canvas.document.strokes.first?.style.color == white)
        // Legacy documents migrate IDs once; subsequent saves retain them.
        struct LegacyStroke: Encodable { let points: [PointerSample]; let style: PencilStyle }
        struct LegacyDocument: Encodable { let strokes: [LegacyStroke] }
        let legacy = LegacyDocument(strokes: [LegacyStroke(points: [start, end], style: whiteStyle),
                                              LegacyStroke(points: [start], style: whiteStyle)])
        let migrated = try JSONDecoder().decode(CanvasDocument.self, from: JSONEncoder().encode(legacy))
        precondition(Set(migrated.strokes.map(\.id)).count == 2)
        let roundTrip = try JSONDecoder().decode(CanvasDocument.self, from: JSONEncoder().encode(migrated))
        precondition(roundTrip == migrated)
        precondition(roundTrip.strokes.map(\.id) == migrated.strokes.map(\.id))
        let document = canvas.document
        canvas.undo()
        precondition(canvas.document.strokes.isEmpty && canvas.canRedo)
        canvas.redo()
        precondition(canvas.document == document)
        let revisions = CanvasController(defaults: defaults, persistsPreferences: false)
        revisions.selectInstrument(.monoline)
        let initialRevision = revisions.documentRevision
        let initialActive = revisions.activeStrokeRevision
        let initialGesture = revisions.activeStrokeID
        revisions.beginStroke(at: start)
        let firstGesture = revisions.activeStrokeID
        var structuralChanges = 0
        var liveChanges = 0
        let structuralSubscription = revisions.objectWillChange.sink { structuralChanges += 1 }
        let liveSubscription = revisions.liveStroke.objectWillChange.sink { liveChanges += 1 }
        revisions.continueStroke(at: end)
        precondition(structuralChanges == 0 && liveChanges == 1,
                     "Live samples must not invalidate every canvas observer")
        structuralSubscription.cancel()
        liveSubscription.cancel()
        precondition(firstGesture != initialGesture && revisions.activeStrokeID == firstGesture,
                     "Gesture identity must remain stable while appending")
        precondition(revisions.documentRevision == initialRevision,
                     "Active drawing must not invalidate committed artwork")
        precondition(revisions.activeStrokeRevision > initialActive)
        revisions.endStroke(at: end)
        precondition(revisions.documentRevision > initialRevision)
        func checkDocumentRevision(_ action: () -> Void) {
            let before = revisions.documentRevision
            action()
            precondition(revisions.documentRevision > before, "Committed mutation must invalidate cache")
        }
        checkDocumentRevision { revisions.undo() }
        checkDocumentRevision { revisions.redo() }
        let unchanged = revisions.documentRevision
        revisions.markSaved()
        revisions.pencilStyle.width = 20
        revisions.beginStroke(at: start)
        precondition(revisions.activeStrokeID != firstGesture, "A new gesture needs a new coverage cache")
        let activeBeforeCancel = revisions.activeStrokeRevision
        revisions.cancelStroke()
        precondition(revisions.documentRevision == unchanged)
        precondition(revisions.activeStrokeRevision > activeBeforeCancel)
        checkDocumentRevision { revisions.load(document) }
        revisions.selectInstrument(.eraser)
        revisions.pencilStyle.eraserMode = .objects
        let far = PointerSample(position: SIMD2(500, 500), pressure: 1, timestamp: 2)
        let beforeMiss = revisions.documentRevision
        revisions.beginStroke(at: far)
        revisions.continueStroke(at: far)
        precondition(revisions.documentRevision == beforeMiss, "Object eraser misses must reuse the cache")
        checkDocumentRevision { revisions.continueStroke(at: start) }
        checkDocumentRevision { revisions.cancelStroke() }
        precondition(revisions.document == document, "Cancel object erasing must restore the document")
        checkDocumentRevision { revisions.clear() }
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let drawing = try CanvasExportStore.save(document: document, imageData: Data([1, 2, 3]),
                                                name: "Paint-Anytime_2026-09-28", in: folder)
        var loaded = try CanvasExportStore.loadDocument(for: drawing)
        // A file without metadata gets an estimate in memory; this name carries no time, so no start.
        precondition(document.metadata == nil && loaded.metadata != nil && loaded.metadata?.createdAt == nil)
        loaded.metadata = nil
        precondition(loaded == document)
        let all = try CanvasExportStore.all(in: folder)
        precondition(all.map { $0.id.resolvingSymlinksInPath() } == [drawing.id.resolvingSymlinksInPath()])
        try CanvasExportStore.delete(drawing, in: folder)
        let remaining = try FileManager.default.contentsOfDirectory(atPath: folder.path)
        precondition(remaining == ["favorites.json"])
        let favoritesData = try Data(contentsOf: folder.appendingPathComponent("favorites.json"))
        let favorites = try JSONDecoder().decode([String].self, from: favoritesData)
        precondition(favorites.isEmpty)
        let blendSuite = "BlendChecks.\(UUID().uuidString)"
        let blendDefaults = UserDefaults(suiteName: blendSuite)!
        defer { blendDefaults.removePersistentDomain(forName: blendSuite) }
        let blending = CanvasController(defaults: blendDefaults)
        precondition(blending.blendingMode == .hybrid)
        blending.selectInstrument(.marker)
        blending.beginStroke(at: start)
        blending.endStroke(at: end)
        blending.setBlendingMode(.multiply)
        precondition(blending.document.strokes[0].style.blendingMode == .hybrid)
        blending.beginStroke(at: start)
        blending.endStroke(at: end)
        precondition(blending.document.strokes[1].style.blendingMode == .multiply)
        blending.selectInstrument(.watercolor)
        precondition(blending.pencilStyle.blendingMode == .multiply)
        precondition(CanvasController(defaults: blendDefaults).blendingMode == .multiply)
        precondition(CanvasController(defaults: blendDefaults, persistsPreferences: false).blendingMode == .hybrid)
        let blendData = try JSONEncoder().encode(blending.document)
        let blendRoundTrip = try JSONDecoder().decode(CanvasDocument.self, from: blendData)
        precondition(blendRoundTrip == blending.document)
        let legacyStyle = try JSONDecoder().decode(PencilStyle.self, from: Data("{}".utf8))
        precondition(legacyStyle.blendingMode == .hybrid)
        withExtendedLifetime(subscription) {}
        print("Architecture checks passed: observation, preferences, tutorial isolation, undo/redo, document storage.")
    }
    @MainActor static func checkOpacity() throws {
        let suite = "OpacityChecks.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        let tools = CanvasController(defaults: defaults)
        precondition(tools.synchronization.opacity && tools.pencilStyle.opacity == 1)
        tools.pencilStyle.opacity = 0.35
        tools.selectInstrument(.marker)
        precondition(tools.pencilStyle.opacity == 0.35)
        tools.pencilStyle.color = SIMD4(1, 0, 0, 1)
        precondition(tools.pencilStyle.opacity == 0.35, "Color changes must preserve opacity")
        tools.selectInstrument(.eraser)
        precondition(tools.pencilStyle.effectiveOpacity == 1)
        tools.pencilStyle.width = 16
        tools.selectInstrument(.pen)
        precondition(tools.pencilStyle.opacity == 0.35, "Eraser must not overwrite shared opacity")
        tools.setSynchronizeOpacity(false)
        tools.pencilStyle.opacity = 0.8
        tools.selectInstrument(.marker)
        precondition(tools.pencilStyle.opacity == 0.35)
        tools.pencilStyle.opacity = 0.2
        tools.selectInstrument(.pen)
        precondition(tools.pencilStyle.opacity == 0.8, "Each tool must retain its own opacity")
        tools.flushStylePreferences()
        let restored = CanvasController(defaults: defaults)
        precondition(!restored.synchronization.opacity && restored.pencilStyle.opacity == 0.8)
        restored.selectInstrument(.marker)
        precondition(restored.pencilStyle.opacity == 0.2)
        restored.setSynchronizeOpacity(true)
        restored.selectInstrument(.pen)
        precondition(restored.pencilStyle.opacity == 0.2)
        restored.flushStylePreferences()
        precondition(CanvasController(defaults: defaults).synchronization.sharedOpacity == 0.2)
        let tutorial = CanvasController(defaults: defaults, persistsPreferences: false)
        tutorial.pencilStyle.opacity = 0.7
        tutorial.flushStylePreferences()
        precondition(CanvasController(defaults: defaults).pencilStyle.opacity == 0.2)
        let point = PointerSample(position: SIMD2(20, 20), pressure: 1, timestamp: 0)
        restored.beginStroke(at: point)
        restored.endStroke(at: point)
        restored.pencilStyle.opacity = 0.9
        precondition(restored.document.strokes[0].style.opacity == 0.2)
        let data = try JSONEncoder().encode(restored.document)
        let document = try JSONDecoder().decode(CanvasDocument.self, from: data)
        precondition(document == restored.document)
        let legacyStyle = try JSONDecoder().decode(PencilStyle.self, from: Data("{}".utf8))
        precondition(legacyStyle.opacity == 1)
        let legacyJSON = #"{"width":false,"color":false,"sharedWidth":17,"sharedColor":[1,0,0,1]}"#
        defaults.set(Data(legacyJSON.utf8), forKey: "drawing.synchronization.v1")
        let migrated = CanvasController(defaults: defaults).synchronization
        precondition(!migrated.width && !migrated.color && migrated.sharedWidth == 17)
        precondition(migrated.sharedColor == SIMD4(1, 0, 0, 1))
        precondition(migrated.opacity && migrated.sharedOpacity == 1,
                     "New opacity preference must not reset existing width/color preferences")
        for (raw, expected): (Float, Float) in [(-1, 0), (2, 1), (0.5, 0.5)] {
            let decoded = try JSONDecoder().decode(PencilStyle.self,
                from: Data("{\"opacity\":\(raw)}".utf8))
            precondition(decoded.opacity == expected)
        }
    }

    @MainActor private static func checkShapeHistory() throws {
        let suite = "PaintShapeHistoryChecks.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        let canvas = CanvasController(defaults: defaults, persistsPreferences: false)
        canvas.selectInstrument(.monoline)
        let points = (0...30).map { index in
            PointerSample(position: SIMD2<Float>(10 + Float(index) * 2, 40 + Float(index % 2) * 0.4),
                          pressure: 1, timestamp: Double(index) / 60)
        }
        canvas.beginStroke(at: points[0])
        points.dropFirst().forEach { canvas.continueStroke(at: $0) }
        let original = canvas.activeStroke!
        let oldRevision = canvas.activeStrokeRevision
        precondition(canvas.recognizeActiveShape())
        precondition(canvas.isShapeSnapped && canvas.activeStrokeRevision > oldRevision)
        precondition(canvas.document.strokes.isEmpty, "Recognition must not commit the gesture early")
        canvas.endStroke(at: points.last!)
        let completed = canvas.document
        precondition(completed.strokes.count == 1 && canvas.canUndo)
        let encoded = try JSONEncoder().encode(completed)
        let decoded = try JSONDecoder().decode(CanvasDocument.self, from: encoded)
        precondition(decoded == completed)
        canvas.undo()
        precondition(canvas.document.strokes == [original] && canvas.canUndo,
                     "First undo must restore the exact freehand stroke")
        canvas.undo()
        precondition(canvas.document.strokes.isEmpty && !canvas.canUndo)
        canvas.redo()
        precondition(canvas.document.strokes == [original], "First redo restores freehand")
        canvas.redo()
        precondition(canvas.document == completed, "Second redo restores the corrected shape")
        canvas.beginStroke(at: points[0])
        points.dropFirst().forEach { canvas.continueStroke(at: $0) }
        precondition(canvas.recognizeActiveShape())
        canvas.cancelStroke()
        precondition(canvas.document == completed && !canvas.isShapeSnapped)
        canvas.undo()
        precondition(canvas.document.strokes == [original], "Cancelled recognition must not add history")
        canvas.redo()
        canvas.beginStroke(at: points[0])
        points.dropFirst().forEach { canvas.continueStroke(at: $0) }
        canvas.endStroke(at: points.last!)
        canvas.undo()
        precondition(canvas.document == completed, "Ordinary strokes still need only one undo")
    }

}
