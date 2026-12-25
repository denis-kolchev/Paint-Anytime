import Foundation

@main
struct PaintProjectChecks {
    static func main() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        var style = PencilStyle.initial(for: .watercolor)
        style.opacity = 0.37
        style.blendingMode = .multiply
        var stroke = Stroke(points: [PointerSample(position: SIMD2(12, 23), pressure: 0.8, timestamp: 1)], style: style)
        stroke.fillRects = [SIMD4(1, 2, 3, 4)]
        stroke.transform = StrokeTransform(CGAffineTransform(translationX: 42, y: 17))
        stroke.excludedAreas = [[SIMD2(1, 2), SIMD2(3, 4), SIMD2(5, 6)]]
        stroke.erasures = [Stroke(points: [], style: .initial(for: .eraser))]
        let png = Data(base64Encoded: "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mP8/x8AAwMCAO+aX1sAAAAASUVORK5CYII=")!
        stroke.raster = StrokeRaster(png: png, bounds: CGRect(x: 1, y: 2, width: 3, height: 4))
        var document = CanvasDocument(strokes: [stroke])
        document.layers.append(CanvasLayer(name: "Hidden", isVisible: false, opacity: 0.4, locksTransparency: true))
        document.canvasSize = CGSize(width: 300, height: 250)
        document.resolution = 144
        document.backgroundIsVisible = false
        let project = PaintProject(document: try JSONEncoder().encode(document), preview: png)
        let url = folder.appendingPathComponent("Drawing.paintanytime")
        try project.write(to: url)
        let read = try PaintProject.read(url)
        let restored = try JSONDecoder().decode(CanvasDocument.self, from: read.document)
        precondition(restored == document, "All editable drawing properties must survive export/import")
        // Lasso attaches a copy of one eraser to every stroke it touched. Documents store it once.
        do {
            var eraserStyle = PencilStyle.initial(for: .eraser)
            eraserStyle.eraserMode = .pixels
            let eraser = Stroke(points: (0..<50).map { PointerSample(position: SIMD2(Float($0), 3), pressure: 1, timestamp: 0) },
                                style: eraserStyle)
            var first = Stroke(points: [PointerSample(position: SIMD2(1, 1), pressure: 1, timestamp: 0)], style: .initial(for: .monoline))
            var second = Stroke(points: first.points, style: first.style)
            var placement = StrokeTransform()
            placement.tx = -4
            placement.ty = 2.5
            var shifted = eraser
            shifted.transform = placement
            first.erasures = [eraser]
            second.erasures = [shifted, eraser]
            let shared = CanvasDocument(strokes: [first, second])
            let data = try JSONEncoder().encode(shared)
            let json = try JSONSerialization.jsonObject(with: data) as! [String: Any]
            precondition((json["erasers"] as? [Any])?.count == 1, "A shared eraser must be stored once")
            let strokes = ((json["layers"] as! [[String: Any]])[0]["strokes"] as! [[String: Any]])
            precondition(strokes.allSatisfy { $0["erasures"] == nil }, "Shared erasers must not be copied inline")
            precondition((strokes[1]["erasureRefs"] as? [Any])?.count == 2)
            let decoded = try JSONDecoder().decode(CanvasDocument.self, from: data)
            precondition(decoded == shared, "Shared erasers must restore every placement and transform")
            // Earlier documents stored every copy inline and must still open.
            var legacy = json
            var legacyLayers = json["layers"] as! [[String: Any]]
            legacyLayers[0]["strokes"] = try [first, second].map {
                try JSONSerialization.jsonObject(with: JSONEncoder().encode($0))
            }
            legacy["layers"] = legacyLayers
            legacy.removeValue(forKey: "erasers")
            let inline = try JSONDecoder().decode(CanvasDocument.self, from: JSONSerialization.data(withJSONObject: legacy))
            precondition(inline == shared, "Inline erasers from earlier documents must decode unchanged")
            var missing = json
            missing.removeValue(forKey: "erasers")
            do {
                _ = try JSONDecoder().decode(CanvasDocument.self, from: JSONSerialization.data(withJSONObject: missing))
                preconditionFailure("A reference to a missing shared eraser must fail, not drop erasing")
            } catch is DecodingError {}
        }
        let inbox = IncomingDrawingStore(folder: folder.appendingPathComponent("Inbox"))
        try inbox.receive(url, name: "Copy.paintanytime")
        let images = try inbox.pendingImages()
        precondition(images.count == 1)
        let imported = try PaintProject.read(images[0].deletingPathExtension().appendingPathExtension("paintanytime"))
        precondition(imported.document == project.document && imported.preview == png)
        var future = try JSONSerialization.jsonObject(with: JSONEncoder().encode(project)) as! [String: Any]
        future["version"] = 99
        do {
            _ = try PaintProject.decode(JSONSerialization.data(withJSONObject: future))
            preconditionFailure("Future versions must not silently lose data")
        } catch PaintProject.ProjectError.unsupported {}
        do {
            _ = try PaintProject.decode(Data("{}".utf8))
            preconditionFailure("Invalid files must be rejected")
        } catch {}
        let legacyURL = URL(fileURLWithPath: "Paint Anytime (Watch) Watch App/SimulatorGallerySample.paintanytime")
        let legacy = try PaintProject.read(legacyURL)
        let migrated = try JSONDecoder().decode(CanvasDocument.self, from: legacy.document)
        precondition(migrated.canvasSize == CGSize(width: 205, height: 251), "Legacy canvas size must come from PNG metadata")
        let migratedURL = folder.appendingPathComponent("Migrated.paintanytime")
        try legacy.write(to: migratedURL)
        let reopened = try PaintProject.read(migratedURL)
        let reopenedDocument = try JSONDecoder().decode(CanvasDocument.self, from: reopened.document)
        precondition(reopenedDocument == migrated, "Recovered size must persist")
        var resized = migrated
        resized.canvasSize = CGSize(width: 100, height: 120)
        let explicitSize = PaintProject(document: try JSONEncoder().encode(resized), preview: legacy.preview)
        let explicitDocument = try JSONDecoder().decode(CanvasDocument.self, from: explicitSize.document)
        precondition(explicitDocument == resized, "Existing canvas size must take precedence over preview metadata")
        let rawLegacy = try JSONDecoder().decode(PaintProject.self, from: Data(contentsOf: legacyURL))
        precondition(PaintProject.restoringCanvasSize(in: rawLegacy.document, preview: png) == rawLegacy.document,
                     "Missing metadata must not invent a canvas size")
        // JSONSerialization reads 1e309 as infinity; writing it back with the restored size raised an
        // Objective-C exception and ended the app (found by Tests/fuzz-project.sh).
        let overflowing = Data(("{\"canvasSize\":null,\"layers\":[{\"id\":\"\(UUID().uuidString)\",\"name\":\"L\",\"strokes\":[],"
            + "\"isVisible\":true,\"opacity\":-1e309,\"locksTransparency\":false}]}").utf8)
        precondition(PaintProject.restoringCanvasSize(in: overflowing, preview: legacy.preview) == overflowing,
                     "A number beyond Double must leave the document unchanged")
        let overflowingProject = try JSONEncoder().encode(PaintProject(document: overflowing, preview: legacy.preview,
                                                                       restoresCanvasSize: false))
        do {
            _ = try JSONDecoder().decode(CanvasDocument.self, from: PaintProject.decode(overflowingProject).document)
            preconditionFailure("A number beyond Double must not open")
        } catch {}
        // A damaged canvas size, which the decoder drops, is restored from the preview at once,
        // so the first open and a reopened copy agree.
        var damagedSize = try JSONSerialization.jsonObject(with: JSONEncoder().encode(resized)) as! [String: Any]
        damagedSize["canvasSize"] = [205, 1e18]
        let restoredSize = PaintProject.restoringCanvasSize(in: try JSONSerialization.data(withJSONObject: damagedSize),
                                                            preview: legacy.preview)
        let restoredCanvas = try JSONDecoder().decode(CanvasDocument.self, from: restoredSize).canvasSize
        precondition(restoredCanvas == CGSize(width: 205, height: 251), "A damaged canvas size must come from the preview metadata")
        // The project reader refuses what the document decoder refuses, and eraser references
        // outside layer strokes (never written by the encoder) are damage, not silently dropped.
        do {
            var eraserStyle = PencilStyle.initial(for: .eraser)
            eraserStyle.eraserMode = .pixels
            let eraser = Stroke(points: [PointerSample(position: SIMD2(1, 1), pressure: 1, timestamp: 0)], style: eraserStyle)
            var first = Stroke(points: eraser.points, style: .initial(for: .monoline))
            var second = Stroke(points: eraser.points, style: .initial(for: .monoline))
            first.erasures = [eraser]
            second.erasures = [eraser]
            var json = try JSONSerialization.jsonObject(with: JSONEncoder().encode(CanvasDocument(strokes: [first, second])))
                as! [String: Any]
            var table = json["erasers"] as! [[String: Any]]
            table[0]["erasureRefs"] = [["id": table[0]["id"]!, "transform": ["a": 1, "b": 0, "c": 0, "d": 1, "tx": 0, "ty": 0]]]
            json["erasers"] = table
            let nested = try JSONSerialization.data(withJSONObject: json)
            do {
                _ = try JSONDecoder().decode(CanvasDocument.self, from: nested)
                preconditionFailure("Eraser references in the eraser table must not decode")
            } catch is DecodingError {}
            do {
                _ = try PaintProject.decode(JSONEncoder().encode(PaintProject(document: nested, preview: legacy.preview,
                                                                              restoresCanvasSize: false)))
                preconditionFailure("A project whose document does not decode must be refused")
            } catch PaintProject.ProjectError.invalid {}
        }
        print("PASS: canvas size recovery, persistence, explicit size precedence, missing metadata, out-of-range numbers;")
        print("PASS: damaged canvas size, nested eraser references, unreadable documents refused;")
        print("PASS: editable project round trip, phone import, preview, invalid and future version rejection")
    }
}
