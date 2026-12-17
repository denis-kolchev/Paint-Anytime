import Combine
import CoreGraphics
import Foundation
import ImageIO
import UniformTypeIdentifiers

/// The picture shown over the canvas to draw from. It belongs to the app, not to a
/// drawing: documents and the project format never see it. The chosen gallery image is
/// copied downscaled, so a later deletion in the gallery does not take the reference away
/// and the canvas never holds a full-size gallery PNG in memory. A larger copy, in tiles
/// (`ReferenceTiles`), serves only the full-screen view's deep zoom.
@MainActor
final class ReferenceImageStore: ObservableObject {
    static let shared = ReferenceImageStore()
    static let enabledKey = "watch.reference.enabled"
    /// Larger than the biggest watch screen (502 px tall on Ultra), so the canvas thumbnail
    /// and the unzoomed full-screen view stay sharp; at most ~2.3 MB decoded.
    nonisolated static let maximumPixelSide = 768

    @Published var isEnabled: Bool {
        didSet { UserDefaults.standard.set(isEnabled, forKey: Self.enabledKey) }
    }
    @Published private(set) var image: CGImage?
    /// The full-resolution copy for deep zoom; nil while it is written, for an image no
    /// larger than the preview, and for references imported before tiles existed.
    @Published private(set) var tiles: ReferenceTiles?
    @Published private(set) var isImporting = false
    @Published var errorMessage: String?
    /// Where the full-screen view was zoomed and moved, kept between openings. Published:
    /// the canvas thumbnail shows the part of the reference the full-screen view shows.
    @Published var viewerState = ReferenceViewerState()
    /// Bumped by every change, so a slower load never overwrites a newer choice.
    private var generation = 0

    private init() {
        isEnabled = UserDefaults.standard.bool(forKey: Self.enabledKey)
        loadSaved()
    }

    private func loadSaved() {
        guard let url = Self.fileURL else { return }
        let expected = generation
        Task {
            let (loaded, saved) = await Task.detached(priority: .utility) {
                (Self.decode(url), ReferenceTiles.loadCurrent())
            }.value
            guard generation == expected else { return }
            image = loaded
            // Tiles of another picture (an import cut short) would show the wrong one.
            if let loaded, let saved, Self.sameAspect(saved.pixelSize, CGSize(width: loaded.width, height: loaded.height)) {
                tiles = saved
            }
        }
    }

    /// Copies a gallery image as the reference and turns the reference on.
    func setImage(from source: URL) async -> Bool {
        generation += 1
        let expected = generation
        isImporting = true
        defer { if generation == expected { isImporting = false } }
        tiles = nil
        // One decode at the tiles' size: the preview is drawn from it. Peak ~16 MB for a
        // 2048 px picture, the same as the gallery's zoomed original, and only here.
        let imported = await Task.detached(priority: .userInitiated) { () -> (preview: CGImage, full: CGImage)? in
            ReferenceTiles.removeAll()
            guard let full = Self.thumbnail(source, maxPixelSide: ReferenceTiles.maximumPixelSide),
                  let preview = Self.downscaled(full, maxPixelSide: Self.maximumPixelSide),
                  let destination = Self.fileURL, Self.write(preview, to: destination) else { return nil }
            return (preview, full)
        }.value
        guard generation == expected else { return false }
        guard let imported else {
            errorMessage = L10n.text("Could not open the image.")
            return false
        }
        image = imported.preview
        viewerState.reference = ReferenceViewport()
        isEnabled = true
        writeTiles(of: imported.full, generation: expected)
        return true
    }

    func remove() {
        generation += 1
        isImporting = false
        image = nil
        tiles = nil
        viewerState.reference = ReferenceViewport()
        if let url = Self.fileURL { try? FileManager.default.removeItem(at: url) }
        // Here, not later: a removal that ran after the next import's commit would
        // delete that import's tiles.
        ReferenceTiles.removeAll()
    }

    /// Cuts the full picture into tiles after the preview is on screen; the decoded
    /// picture is released when they are written.
    private func writeTiles(of full: CGImage, generation expected: Int) {
        let previewSide = Self.maximumPixelSide
        Task {
            let written = await Task.detached(priority: .utility) {
                ReferenceTiles.write(full, previewSide: previewSide)
            }.value
            guard let written else { return }
            // Committed on the main actor, right after the check: no newer import or
            // removal can come in between and be left with these tiles.
            guard generation == expected, ReferenceTiles.commit(written) else {
                // A newer image or a removal: these tiles belong to nothing.
                Task.detached(priority: .utility) { ReferenceTiles.discard(written) }
                return
            }
            tiles = written
        }
    }

    nonisolated private static func sameAspect(_ a: CGSize, _ b: CGSize) -> Bool {
        guard a.width > 0, a.height > 0, b.width > 0, b.height > 0 else { return false }
        return abs(a.width / a.height - b.width / b.height) < 0.02
    }

    // MARK: - Files

    nonisolated static var fileURL: URL? {
        guard let support = try? FileManager.default.url(for: .applicationSupportDirectory, in: .userDomainMask,
                                                         appropriateFor: nil, create: true) else { return nil }
        return support.appendingPathComponent("Reference", isDirectory: true)
            .appendingPathComponent("reference.png")
    }

    nonisolated private static func decode(_ url: URL) -> CGImage? {
        guard let source = CGImageSourceCreateWithURL(url as CFURL, nil) else { return nil }
        return CGImageSourceCreateImageAtIndex(source, 0, [kCGImageSourceShouldCacheImmediately: true] as CFDictionary)
    }

    /// A decoded copy no larger than `maxPixelSide`, upright and never enlarged.
    nonisolated static func thumbnail(_ url: URL, maxPixelSide: Int) -> CGImage? {
        guard let source = CGImageSourceCreateWithURL(url as CFURL, nil) else { return nil }
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceShouldCacheImmediately: true,
            kCGImageSourceThumbnailMaxPixelSize: max(1, maxPixelSide)
        ]
        return CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary)
    }

    /// `image` drawn no larger than `maxPixelSide`; itself when it already fits.
    nonisolated private static func downscaled(_ image: CGImage, maxPixelSide: Int) -> CGImage? {
        let longest = max(image.width, image.height)
        guard longest > maxPixelSide else { return image }
        let ratio = Double(maxPixelSide) / Double(longest)
        let width = max(1, Int((Double(image.width) * ratio).rounded()))
        let height = max(1, Int((Double(image.height) * ratio).rounded()))
        guard let space = CGColorSpace(name: CGColorSpace.sRGB),
              let context = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8,
                                      bytesPerRow: 0, space: space,
                                      bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return nil }
        context.interpolationQuality = .high
        context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
        return context.makeImage()
    }

    nonisolated private static func write(_ image: CGImage, to url: URL) -> Bool {
        do {
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(),
                                                    withIntermediateDirectories: true)
        } catch { return false }
        guard let destination = CGImageDestinationCreateWithURL(url as CFURL, UTType.png.identifier as CFString, 1, nil)
        else { return false }
        CGImageDestinationAddImage(destination, image, nil)
        return CGImageDestinationFinalize(destination)
    }
}

/// One picture's Crown zoom and screen offset in the full-screen view.
struct ReferenceViewport: Equatable {
    /// The Crown's stop: one of `CanvasZoomStops.all`, from 100% up, as on the canvas.
    var crownZoom = 1.0
    var offset = CGSize.zero
    /// The Crown's stop with the canvas's 100% snap applied.
    var zoom: Double { CanvasZoomStops.shown(crownZoom) }

    /// The part of a picture of `imageSize` pixels this viewport shows on a `screen` of
    /// points, as a rectangle in unit picture coordinates (origin top-left). The whole
    /// picture when nothing of it is on screen, or the screen is not known yet.
    func visibleRegion(imageSize: CGSize, screen: CGSize?) -> CGRect {
        visiblePart(imageSize: imageSize, screen: screen) ?? CGRect(x: 0, y: 0, width: 1, height: 1)
    }

    /// As `visibleRegion`, but nil when nothing of the picture is on screen.
    func visiblePart(imageSize: CGSize, screen: CGSize?) -> CGRect? {
        guard let screen, screen.width > 0, screen.height > 0,
              imageSize.width > 0, imageSize.height > 0, zoom > 0 else { return nil }
        // The picture scaled to fit and centered, as the full-screen view lays it out.
        let picture = GalleryArtworkLayout.frame(imageSize: imageSize, viewport: screen, fitsViewport: true)
        // The screen in that unzoomed frame: zoom about the screen center, then the offset.
        let visibleSize = CGSize(width: screen.width / zoom, height: screen.height / zoom)
        let center = CGPoint(x: screen.width / 2 - offset.width / zoom,
                             y: screen.height / 2 - offset.height / zoom)
        let visible = CGRect(x: center.x - visibleSize.width / 2, y: center.y - visibleSize.height / 2,
                             width: visibleSize.width, height: visibleSize.height)
        let shown = visible.intersection(picture)
        guard !shown.isNull, shown.width > 0.5 / zoom, shown.height > 0.5 / zoom else { return nil }
        return CGRect(x: (shown.minX - picture.minX) / picture.width,
                      y: (shown.minY - picture.minY) / picture.height,
                      width: shown.width / picture.width, height: shown.height / picture.height)
    }
}

/// The full-screen view's zoom and position for the reference and for the canvas
/// shown in its place: each picture keeps its own, and both outlive the cover.
struct ReferenceViewerState {
    var reference = ReferenceViewport()
    var canvas = ReferenceViewport()
    /// The full-screen view's size the offsets are in, once it has been opened.
    var screenSize: CGSize?
    /// The drawing size the canvas viewport belongs to; another size starts it over.
    var canvasSize: CGSize?
}
