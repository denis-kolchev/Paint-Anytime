import CoreGraphics
import Foundation
import ImageIO
import UniformTypeIdentifiers

/// Merges layers so the result looks as they did together.
///
/// Each layer's ink is composited on the layers below with plain source-over at the
/// layer's opacity (`WatchLayerCompositor.render`), so merged strokes cannot simply be
/// concatenated: a stroke's blend mode, eraser or blur would then act on the layers
/// below it. The lowest layer keeps its strokes when it is visible and fully opaque;
/// the layers above it are baked into one image (with their opacities and blends) that
/// is drawn over those strokes with normal blending, which source-over makes equal to
/// the separate layers. Otherwise every visible layer is baked.
/// Hidden layers are dropped, as in other editors; Undo restores them.
nonisolated enum LayerMerge {
    nonisolated struct Plan {
        let ids: Set<UUID>
        /// The merged layer before the baked image is appended.
        let base: CanvasLayer
        /// The layers to bake, alone on transparent paper; nil when nothing is visible above `base`.
        let baked: CanvasDocument?
    }

    static func plan(_ ids: Set<UUID>, in document: CanvasDocument) -> Plan? {
        let indices = document.layers.indices.filter { ids.contains(document.layers[$0].id) }
        var layers = indices.map { document.layers[$0] }
        guard layers.count >= 2, let bottom = layers.first, let top = layers.last else { return nil }
        // Clipping masks: a layer keeps its mask in the baked image when its base is merged
        // too, and loses it otherwise. Their strokes cannot simply follow the lowest
        // layer's, so then every layer is baked.
        for (position, index) in indices.enumerated() {
            let base = document.clippingBaseIndex(of: index)
            layers[position].clipsToLayerBelow = base.map { ids.contains(document.layers[$0].id) } ?? false
        }
        let clipsInside = layers.dropFirst().contains(where: \.clipsToLayerBelow)
        let keepsBottom = bottom.isVisible && bottom.opacity >= 1 && !clipsInside
        // Keeping the lowest layer's ID lets the canvas reuse its cached ink.
        // The result takes the lowest layer's place in a clipping group.
        let base = CanvasLayer(id: keepsBottom ? bottom.id : UUID(), name: top.name,
                               strokes: keepsBottom ? bottom.strokes : [],
                               clipsToLayerBelow: indices.first.map { document.isClipped(at: $0) } ?? false)
        // Hidden bases stay in the baked document: they hide the layers clipped to them.
        let rest = layers.dropFirst(keepsBottom ? 1 : 0)
            .filter { ($0.isVisible && $0.opacity > 0 && !$0.strokes.isEmpty) || clipsInside }
        var baked: CanvasDocument?
        if !rest.isEmpty {
            var single = document
            single.layers = Array(rest)
            single.backgroundIsVisible = false
            single.metadata = nil
            baked = single
        }
        return Plan(ids: Set(layers.map(\.id)), base: base, baked: baked)
    }

    nonisolated enum Baked {
        /// Nothing visible: the merged layer is `base` alone.
        case empty
        case stroke(Stroke)
    }

    /// Renders `document` at the save resolution and crops it to its visible pixels.
    /// Nil when rendering or encoding fails. Runs off the main actor.
    static func bake(_ document: CanvasDocument, size: CGSize, scale: CGFloat) -> Baked? {
        guard let image = WatchBitmapRenderer.render(document: document, size: size, scale: scale) else { return nil }
        let full = CGRect(x: 0, y: 0, width: image.width, height: image.height)
        let pixels: CGRect
        switch visiblePixels(of: image) {
        case .none: return .empty
        case .some(let rect): pixels = rect
        }
        guard let crop = pixels == full ? image : image.cropping(to: pixels),
              let png = png(crop) else { return nil }
        let rect = CGRect(x: pixels.minX / scale, y: pixels.minY / scale,
                          width: pixels.width / scale, height: pixels.height / scale)
        // Like other raster strokes (lasso cuts, Complete strokes): normal blending.
        var style = PencilStyle()
        style.blendingMode = .normal
        var stroke = Stroke(points: [], style: style)
        stroke.raster = StrokeRaster(png: png, bounds: rect)
        return .stroke(stroke)
    }

    /// Pixel bounds of nonzero alpha; nil when the image is fully transparent. Images in
    /// another layout than the renderer's RGBA output keep their full bounds.
    private static func visiblePixels(of image: CGImage) -> CGRect? {
        let full = CGRect(x: 0, y: 0, width: image.width, height: image.height)
        guard image.bitsPerPixel == 32, image.bitsPerComponent == 8,
              image.alphaInfo == .premultipliedLast,
              let data = image.dataProvider?.data, let bytes = CFDataGetBytePtr(data) else { return full }
        let width = image.width, height = image.height, stride = image.bytesPerRow
        guard CFDataGetLength(data) >= stride * height else { return full }
        var minX = width, minY = height, maxX = -1, maxY = -1
        for y in 0..<height {
            let row = bytes + y * stride
            var x = 0
            while x < width, row[x * 4 + 3] == 0 { x += 1 }
            guard x < width else { continue }
            var last = width - 1
            while row[last * 4 + 3] == 0 { last -= 1 }
            minX = min(minX, x)
            maxX = max(maxX, last)
            if minY == height { minY = y }
            maxY = y
        }
        guard maxY >= 0 else { return nil }
        return CGRect(x: minX, y: minY, width: maxX - minX + 1, height: maxY - minY + 1)
    }

    private static func png(_ image: CGImage) -> Data? {
        let data = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(data, UTType.png.identifier as CFString, 1, nil)
        else { return nil }
        CGImageDestinationAddImage(destination, image, nil)
        return CGImageDestinationFinalize(destination) ? data as Data : nil
    }
}
