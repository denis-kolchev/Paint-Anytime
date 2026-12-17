import CoreGraphics
import Observation
import SwiftUI

/// The canvas eyedropper: a flattened render of the document to sample from, and the
/// loupe over the sampled pixel. Only the loupe is observed; the sampler image and its
/// task change without re-evaluating the canvas.
@MainActor @Observable
final class CanvasEyedropper {
    private(set) var loupeImage: CGImage?
    private(set) var loupePoint: CGPoint?
    /// Screen points one sampled pixel covers on the canvas at the current zoom.
    private(set) var loupePixelSide: CGFloat = 0
    /// The sampled colour, shown by the ring loupe.
    private(set) var loupeColor: CGColor?
    @ObservationIgnored private var samplingImage: CGImage?
    /// Pixels per canvas point of `samplingImage`.
    @ObservationIgnored private var samplingScale: CGFloat = 1
    @ObservationIgnored private var samplerTask: Task<Void, Never>?
    /// The last requested sample point, applied once the sampler image is ready.
    @ObservationIgnored private var sampleLocation: CGPoint?

    /// The resolution is what the screen shows at the current zoom, capped at the display
    /// scale: a 1024 pt canvas fitted to the screen needs ~0.5 px per point, not 2
    /// (16 MiB of output and 48–64 MiB float layers).
    static func renderScale(displayScale: CGFloat, fit: CGFloat, zoom: Double) -> CGFloat {
        let shown = displayScale * fit * CGFloat(max(1, zoom))
        return min(displayScale, max(0.25, (shown * 4).rounded(.up) / 4))
    }

    /// Renders the flattened document in the background, so opening the eyedropper never
    /// freezes the canvas: a full replay of a large drawing takes the same work as a save.
    /// `isCurrent` runs after the render and drops a result the document has outdated;
    /// `onReady` then receives the last requested sample point, if any.
    func prepare(document: CanvasDocument, paper: CGSize, scale: CGFloat,
                 isCurrent: @escaping @MainActor () -> Bool,
                 onReady: @escaping @MainActor (CGPoint?) -> Void) {
        samplerTask?.cancel()
        samplerTask = Task { @MainActor in
            let work = Task.detached(priority: .userInitiated) {
                // The frame lies over the canvas, so it can be picked like any paint.
                WatchBitmapRenderer.render(document: document, size: paper, scale: scale, drawsFrame: true)
            }
            let image = await withTaskCancellationHandler { await work.value } onCancel: { work.cancel() }
            guard !Task.isCancelled, isCurrent(), let image else { return }
            samplingImage = image
            samplingScale = scale
            samplerTask = nil
            onReady(sampleLocation)
        }
    }

    /// Stops sampling. The loupe position stays for the next activation.
    func reset() {
        samplerTask?.cancel()
        samplerTask = nil
        samplingImage = nil
        loupeImage = nil
        loupeColor = nil
        sampleLocation = nil
    }

    /// Moves the loupe to the pixel under `location` (view points) and returns its colour,
    /// or nil before the sampler image is ready.
    func sample(at location: CGPoint, viewport: CanvasViewport) -> SIMD4<Float>? {
        sampleLocation = location
        guard let image = samplingImage else { return nil }
        let scale = samplingScale
        let point = viewport.canvasPoint(location)
        let x = min(image.width - 1, max(0, Int(floor(point.x * scale))))
        let y = min(image.height - 1, max(0, Int(floor(point.y * scale))))
        // Place the lens over the actual pixel, including when dragging beyond the paper.
        let paper = viewport.paper, size = viewport.viewSize, offset = viewport.offset
        let zoom = viewport.zoom, fit = viewport.fit
        loupePixelSide = zoom * fit / scale
        loupePoint = CGPoint(x: ((CGFloat(x) + 0.5) / scale - paper.width / 2) * zoom * fit + size.width / 2 + offset.width,
                             y: ((CGFloat(y) + 0.5) / scale - paper.height / 2) * zoom * fit + size.height / 2 + offset.height)
        guard let pixel = image.cropping(to: CGRect(x: CGFloat(x), y: CGFloat(y), width: 1, height: 1)) else { return nil }
        var rgba = [UInt8](repeating: 0, count: 4)
        let sampled = rgba.withUnsafeMutableBytes { bytes -> Bool in
            guard let context = CGContext(data: bytes.baseAddress, width: 1, height: 1,
                bitsPerComponent: 8, bytesPerRow: 4, space: CGColorSpace(name: CGColorSpace.sRGB)!,
                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue) else { return false }
            context.draw(pixel, in: CGRect(x: 0, y: 0, width: 1, height: 1))
            return true
        }
        // A fixed 11 × 11 crop keeps the selected pixel exactly in the lens center.
        if let context = CGContext(data: nil, width: 11, height: 11, bitsPerComponent: 8,
            bytesPerRow: 44, space: CGColorSpace(name: CGColorSpace.sRGB)!,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) {
            context.setFillColor(CGColor(gray: 0.16, alpha: 1))
            context.fill(CGRect(x: 0, y: 0, width: 11, height: 11))
            context.interpolationQuality = .none
            context.draw(image, in: CGRect(x: CGFloat(5 - x), y: CGFloat(5 - (image.height - 1 - y)), width: CGFloat(image.width), height: CGFloat(image.height)))
            loupeImage = context.makeImage()
        }
        guard sampled else { return nil }
        let color = SIMD4(Float(rgba[0]) / 255, Float(rgba[1]) / 255, Float(rgba[2]) / 255, 1)
        loupeColor = CGColor(srgbRed: CGFloat(color.x), green: CGFloat(color.y), blue: CGFloat(color.z), alpha: 1)
        return color
    }
}

/// The magnified pixels around the sampled one, with the sampled pixel framed. Once the
/// canvas shows pixels at least as large as the lens cells, magnifying no longer helps:
/// the lens becomes a ring of the sampled colour, its open centre showing the canvas and
/// the sampled pixel framed at its true on-screen size.
struct EyedropperLoupe: View {
    let image: CGImage
    /// Screen points one sampled pixel covers on the canvas.
    let pixelSide: CGFloat
    let color: CGColor?

    static let diameter: CGFloat = 88
    /// Lens points per sampled pixel: the 11-pixel crop across `diameter`.
    static let cellSide: CGFloat = diameter / 11
    static let ringWidth: CGFloat = 14

    static func showsRing(pixelSide: CGFloat) -> Bool { pixelSide >= cellSide }

    var body: some View {
        Group {
            if Self.showsRing(pixelSide: pixelSide), let color {
                ring(color)
            } else {
                lens
            }
        }
        .allowsHitTesting(false)
    }

    private var lens: some View {
        Image(decorative: image, scale: 1)
            .resizable().interpolation(.none)
            .frame(width: Self.diameter, height: Self.diameter)
            .clipShape(Circle())
            .overlay { Circle().strokeBorder(.white, lineWidth: 3) }
            .compositingGroup()
            .shadow(color: .black.opacity(0.4), radius: 3, x: 0, y: 0)
            .overlay { pixelFrame(side: Self.cellSide) }
    }

    private func ring(_ color: CGColor) -> some View {
        ZStack {
            Circle().strokeBorder(Color(cgColor: color), lineWidth: Self.ringWidth)
            Circle().strokeBorder(.white, lineWidth: 3)
            Circle().inset(by: Self.ringWidth - 1).strokeBorder(.white, lineWidth: 1.5)
        }
        .frame(width: Self.diameter, height: Self.diameter)
        .compositingGroup()
        .shadow(color: .black.opacity(0.4), radius: 3, x: 0, y: 0)
        // Above the ring, so a pixel wider than the opening stays outlined.
        .overlay { pixelFrame(side: pixelSide).allowsHitTesting(false) }
    }

    private func pixelFrame(side: CGFloat) -> some View {
        Rectangle().stroke(.black, lineWidth: 3).frame(width: side, height: side)
            .overlay { Rectangle().stroke(.white, lineWidth: 1).frame(width: side, height: side) }
    }
}
