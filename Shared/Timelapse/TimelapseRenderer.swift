import CoreGraphics

/// Renders timelapse frames off the main actor. Its own layer cache is kept from frame to
/// frame, so playing forward appends only the strokes new to each frame; going back
/// replays the layers that shrank.
actor TimelapseRenderer {
    private let layers = WatchBitmapRenderer.LayerCache()

    func render(_ sequence: TimelapseSequence, frame: Int, size: CGSize, scale: CGFloat) -> CGImage? {
        let document = sequence.document(atFrame: frame)
        guard !Task.isCancelled,
              let image = WatchBitmapRenderer.render(document: document, size: size, scale: scale,
                                                     cache: layers, checkerboard: true),
              !Task.isCancelled else { return nil }
        // A cached render leaves the frame out; it lies over every layer, as on the canvas.
        guard let frame = document.frame,
              let output = WatchBitmapRenderer.makeDisplayContext(width: image.width, height: image.height)
        else { return image }
        output.draw(image, in: CGRect(x: 0, y: 0, width: image.width, height: image.height))
        WatchBitmapRenderer.drawFrame(frame, in: output, canvas: size, scale: scale, origin: .zero)
        return output.makeImage() ?? image
    }
}
