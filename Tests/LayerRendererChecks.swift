import SwiftUI

@main
struct LayerRenderCheck {
    @MainActor static func main() {
        let point = PointerSample(position: SIMD2<Float>(40, 40), pressure: 1, timestamp: 0)
        var style = PencilStyle()
        style.width = 20
        let ink = Stroke(points: [point], style: style)
        func assertSame(_ cached: CGImage?, _ full: CGImage?, _ message: String) {
            guard let cached, let full else { fatalError("Missing image: \(message)") }
            precondition(cached.width == full.width && cached.height == full.height)
            let lhs = cached.dataProvider!.data! as Data
            let rhs = full.dataProvider!.data! as Data
            precondition(lhs.count == rhs.count)
            precondition(zip(lhs, rhs).allSatisfy { abs(Int($0) - Int($1)) <= 1 }, message)
        }
        for instrument in DrawingInstrument.allCases where instrument != .fill {
            let cache = WatchBitmapRenderer.LayerCache()
            var document = CanvasDocument(strokes: [ink])
            let size = CGSize(width: 100, height: 100)
            _ = WatchBitmapRenderer.render(document: document, size: size, scale: 2, cache: cache)
            var brush = PencilStyle.initial(for: instrument)
            brush.width = 16
            brush.opacity = 0.5
            for offset: Float in [0, 4, 8] {
                let end = PointerSample(position: SIMD2<Float>(65, 45 + offset), pressure: 0.7, timestamp: 1)
                document.layers[0].strokes.append(Stroke(points: [point, end], style: brush))
                assertSame(WatchBitmapRenderer.render(document: document, size: size, scale: 2, cache: cache),
                    WatchBitmapRenderer.render(document: document, size: size, scale: 2),
                    "Incremental layer must match replay for \(instrument)")
            }
            precondition(cache.replayedStrokeCount == 4, "Only new strokes should be rasterized")
        }
        // Layer caching must match a fresh render while avoiding historical replay.
        do {
            let layers = WatchBitmapRenderer.LayerCache()
            var document = CanvasDocument(strokes: [ink])
            document.layers.append(CanvasLayer(strokes: [ink]))
            document.layers.append(CanvasLayer(strokes: [ink]))
            document.layers[0].opacity = 0.4
            document.layers[1].opacity = 0.6
            document.layers[2].opacity = 0.3
            let selected = document.layers[1].id
            let size = CGSize(width: 100, height: 100)
            func check(_ live: Stroke? = nil, scale: CGFloat = 2) {
                assertSame(WatchBitmapRenderer.render(document: document, size: size, scale: scale,
                    activeStroke: live, selectedLayerID: selected, cache: layers),
                    WatchBitmapRenderer.render(document: document, size: size, scale: scale,
                    activeStroke: live, selectedLayerID: selected), "Layer cache must match full replay")
            }
            check(ink)
            let initialReplay = layers.replayedStrokeCount
            let initialComposite = layers.compositeBuildCount
            check(ink)
            precondition(layers.replayedStrokeCount == initialReplay, "Live frames must not replay history")
            precondition(layers.compositeBuildCount == initialComposite, "Unchanged lower layers must reuse composition")
            var eraserStyle = PencilStyle.initial(for: .eraser)
            eraserStyle.width = 10
            let eraser = Stroke(points: [point], style: eraserStyle)
            document.layers[1].strokes.append(eraser)
            check(ink)
            precondition(layers.replayedStrokeCount == initialReplay + 1, "Commit must rasterize only the appended stroke")
            precondition(layers.compositeBuildCount == initialComposite, "Active-layer edits must preserve lower composition")
            check() // Ending/cancelling the live stroke caches the complete frame.
            let idleBuilds = layers.compositeBuildCount
            check()
            precondition(layers.compositeBuildCount == idleBuilds, "Idle frames must reuse the complete composition")
            let replayBeforeUndo = layers.replayedStrokeCount
            document.layers[1].strokes.removeLast()
            check(eraser) // Undo and live erasing remain isolated to their layer.
            // Undo/Redo restore retained snapshots or the patches of the changed area.
            func restored() -> Int { layers.previousInkHits + layers.patchHits }
            precondition(layers.replayedStrokeCount == replayBeforeUndo && restored() == 1,
                         "Drawing after Undo must reuse the retained layer state, not replay the layer")
            document.layers[1].strokes.append(eraser)
            check(ink) // Redo
            precondition(layers.replayedStrokeCount == replayBeforeUndo && restored() == 2,
                         "Redo must reuse the retained layer state")
            document.layers[1].strokes.removeLast()
            check(eraser)
            precondition(restored() == 3)
            document.layers[0].opacity = 0.7
            check(ink)
            document.layers[0].isVisible = false
            check(ink)
            document.layers.swapAt(0, 2)
            check(ink)
            document.backgroundIsVisible = false
            check(ink)
            document.layers[1].strokes = [eraser]
            check(ink)
            check(ink, scale: 1)
            document.layers.removeAll()
            check()
            print("PASS: layer append, composite reuse, undo, visibility, opacity, order, background and scale")
        }
        // Damaged files (found by Tests/fuzz-project.sh): one bad stroke must neither stop the
        // whole drawing from rendering nor make the render endless.
        do {
            let size = CGSize(width: 120, height: 90)
            let marker = Stroke(points: [PointerSample(position: SIMD2(10, 10), pressure: 1, timestamp: 0),
                                         PointerSample(position: SIMD2(100, 80), pressure: 1, timestamp: 0)],
                                style: .initial(for: .monoline))
            var broken = Stroke(points: [], style: .initial(for: .monoline))
            broken.raster = StrokeRaster(png: Data("not a png".utf8), bounds: CGRect(x: 0, y: 0, width: 20, height: 20))
            precondition(WatchBitmapRenderer.render(document: CanvasDocument(strokes: [marker, broken]), size: size, scale: 2) != nil,
                         "An undecodable raster must not stop the drawing from rendering")
            for instrument in [DrawingInstrument.marker, .watercolor, .pencil, .crayon] {
                for far in [Float(1e18), -1e18, .infinity, -.infinity, .nan] {
                    var style = PencilStyle.initial(for: instrument)
                    style.width = 80
                    let stroke = Stroke(points: [PointerSample(position: SIMD2(40, 40), pressure: 1, timestamp: 0),
                                                 PointerSample(position: SIMD2(far, 50), pressure: 1, timestamp: 0),
                                                 PointerSample(position: SIMD2(60, 60), pressure: 1, timestamp: 0)],
                                        style: style)
                    let started = ProcessInfo.processInfo.systemUptime
                    _ = WatchBitmapRenderer.render(document: CanvasDocument(strokes: [stroke]), size: size, scale: 2)
                    let seconds = ProcessInfo.processInfo.systemUptime - started
                    precondition(seconds < 20, "\(instrument) with a point at \(far) rendered for \(Int(seconds)) s")
                }
            }
            print("PASS: undecodable raster, huge and non-finite coordinates")
        }
    }
}
