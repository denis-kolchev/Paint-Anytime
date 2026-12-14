import SwiftUI
import Dispatch
import ImageIO
import os
import WatchKit

// These values cross from the decoding actor to the UI. CGImage is immutable.
nonisolated struct GalleryImageRequest: Hashable, Sendable {
    let url: URL
    /// Grid thumbnails: the short side for an aspect-fill square tile.
    let shortSidePixels: Int?
    let displayScale: CGFloat
    /// 1:1 pages: the longest side that still covers the screen when fitted.
    /// Nil with nil `shortSidePixels` decodes the full original.
    var fitPixels: Int? = nil
    /// A favorite grid tile: the thumbnail with the heart and corner shade baked in.
    var decoratesFavorite = false

    /// The decorated favorite tile of this thumbnail request.
    var favoriteTile: GalleryImageRequest {
        var request = self
        request.decoratesFavorite = true
        return request
    }

    /// The plain thumbnail under a decorated favorite tile.
    var undecorated: GalleryImageRequest {
        var request = self
        request.decoratesFavorite = false
        return request
    }

    /// A grid tile's request. Favorites decode at twice the size, so their heart and
    /// artwork stay sharp when the zoom enlarges a 5-column tile.
    static func tile(_ request: GalleryImageRequest, isFavorite: Bool) -> GalleryImageRequest {
        guard isFavorite, let pixels = request.shortSidePixels else { return request }
        return GalleryImageRequest(url: request.url, shortSidePixels: pixels * 2,
                                   displayScale: request.displayScale * 2).favoriteTile
    }

    /// The screen-sized image a 1:1 page shows before any crown zoom.
    static func page(url: URL, viewport: CGSize, displayScale: CGFloat) -> GalleryImageRequest {
        // A fitted image is never wider or taller than the viewport, so its
        // longest side never needs more pixels than the viewport's longest side.
        let longest = max(viewport.width, viewport.height) * max(1, displayScale)
        return GalleryImageRequest(url: url, shortSidePixels: nil, displayScale: displayScale,
                                   fitPixels: max(1, Int(ceil(longest))))
    }
}

nonisolated final class GalleryBitmap: @unchecked Sendable {
    let request: GalleryImageRequest
    let image: CGImage
    let originalSize: CGSize
    /// The image holds every pixel of the file, so crown zoom needs no original.
    let isFullResolution: Bool
    var url: URL { request.url }
    var memoryCost: Int { image.bytesPerRow * image.height }

    init(request: GalleryImageRequest, image: CGImage, originalSize: CGSize, isFullResolution: Bool = false) {
        self.request = request
        self.image = image
        self.originalSize = originalSize
        self.isFullResolution = isFullResolution
    }
}

/// Screen-sized 1:1 page images, readable synchronously from the main actor so
/// a page that comes back on screen shows its sharp image in its first frame
/// instead of the 32 px preview, a hop through the decoding actor and a fade.
/// NSCache is thread-safe; the actor is the only writer.
nonisolated final class GalleryPageImageCache: @unchecked Sendable {
    static let shared = GalleryPageImageCache()
    private let cache = NSCache<NSURL, GalleryBitmap>()

    private init() {
        // About 0.8 MB per page on a 45 mm watch: the current page, both
        // neighbors and the pages just left.
        cache.totalCostLimit = 6 * 1024 * 1024
        cache.countLimit = 5
    }

    func bitmap(for request: GalleryImageRequest) -> GalleryBitmap? {
        guard let cached = cache.object(forKey: request.url as NSURL), cached.request == request else { return nil }
        return cached
    }

    func store(_ bitmap: GalleryBitmap) {
        cache.setObject(bitmap, forKey: bitmap.url as NSURL, cost: bitmap.memoryCost)
    }

    func remove(_ url: URL) {
        cache.removeObject(forKey: url as NSURL)
    }

    func removeAll() {
        cache.removeAllObjects()
    }
}

/// Grid thumbnails and decorated favorite tiles, readable synchronously from the main
/// actor: a tile whose image was decoded before shows it sharp in its first frame,
/// without a hop through the decoding actor and a fade from the low-res preview.
/// That matters most when a zoom hands the grid back. Entries are immutable and
/// replaced whole; NSCache is thread-safe and the lock orders the writers.
nonisolated final class GalleryThumbnailMemoryCache: @unchecked Sendable {
    static let shared = GalleryThumbnailMemoryCache()

    nonisolated private final class Variants {
        let images: [GalleryImageRequest: GalleryBitmap]
        let cost: Int

        init(images: [GalleryImageRequest: GalleryBitmap]) {
            self.images = images
            cost = images.values.reduce(0) { $0 + $1.memoryCost }
        }
    }

    private let cache = NSCache<NSURL, Variants>()
    private let writeLock = NSLock()

    private init() {
        // The former thumbnail (6 MiB) and favorite (3 MiB) budgets together.
        cache.totalCostLimit = 9 * 1024 * 1024
        cache.countLimit = 100
    }

    func bitmap(for request: GalleryImageRequest) -> GalleryBitmap? {
        cache.object(forKey: request.url as NSURL)?.images[request]
    }

    func store(_ bitmap: GalleryBitmap) {
        writeLock.lock()
        defer { writeLock.unlock() }
        let key = bitmap.url as NSURL
        var images = cache.object(forKey: key)?.images ?? [:]
        images[bitmap.request] = bitmap
        let variants = Variants(images: images)
        cache.setObject(variants, forKey: key, cost: variants.cost)
    }

    func remove(_ url: URL) {
        writeLock.lock()
        defer { writeLock.unlock() }
        cache.removeObject(forKey: url as NSURL)
    }

    func removeAll() {
        writeLock.lock()
        defer { writeLock.unlock() }
        cache.removeAllObjects()
    }
}

/// A favorite grid tile: the plain thumbnail (for previews and the 1:1 transition)
/// and the decorated image the grid and the zoom compositor draw.
nonisolated struct GalleryFavoriteTile: Sendable {
    let base: GalleryBitmap
    let decorated: GalleryBitmap
}

// File access, metadata parsing, and decompression run off the main actor.
// A serial actor also coalesces requests: the next caller finds the cached result.
actor GalleryImageCache {
    static let shared = GalleryImageCache()
    private let thumbnails = GalleryThumbnailMemoryCache.shared
    private let originals = NSCache<NSURL, GalleryBitmap>()
    private var fileVersions: [URL: GalleryThumbnailDiskCache.Version] = [:]
    /// Heart glyphs by pixel size; only a few tile sizes exist.
    private var hearts: [Int: GalleryHeartGlyph] = [:]
    /// A heavy drawing open under the gallery leaves little room: on the system's warning
    /// the gallery gives back what only saves work later (`relieveMemoryPressure`).
    private let memoryPressure: DispatchSourceMemoryPressure
    #if DEBUG
    private var debugMetrics = GalleryDecodeDiagnostics()
    func debugSnapshot() -> GalleryDecodeDiagnostics { debugMetrics }
    #endif

    init() {
        // Only a crown-zoomed page loads an original, and only when the
        // screen-sized page image holds fewer pixels than the file.
        originals.totalCostLimit = 8 * 1024 * 1024
        originals.countLimit = 2
        let source = DispatchSource.makeMemoryPressureSource(eventMask: [.warning, .critical],
                                                             queue: .global(qos: .userInitiated))
        memoryPressure = source
        source.setEventHandler { [weak source] in
            guard let event = source?.data else { return }
            let critical = event.contains(.critical)
            Task { await GalleryImageCache.shared.relieveMemoryPressure(critical: critical) }
        }
        source.resume()
    }

    /// Warning: drop originals and page images (crown zoom and the pager decode them
    /// again). Critical: grid thumbnails too; tiles on screen keep their own images,
    /// and the disk cache brings the rest back without a PNG decode.
    func relieveMemoryPressure(critical: Bool) {
        let before = MemoryHeadroom.summary()
        originals.removeAllObjects()
        GalleryPageImageCache.shared.removeAll()
        if critical { thumbnails.removeAll() }
        MemoryHeadroom.log(critical ? "gallery-pressure-critical" : "gallery-pressure-warning")
        guard GallerySignposts.logsTiming else { return }
        let level = critical ? "critical" : "warning"
        let after = MemoryHeadroom.summary()
        GallerySignposts.timingLog.notice(
            "GAL memory \(level, privacy: .public): before \(before, privacy: .public) → after \(after, privacy: .public)")
    }

    func load(_ request: GalleryImageRequest) -> GalleryBitmap? {
        guard !Task.isCancelled else { return nil }
        // Decorated favorites are composited by `loadFavoriteTile`, never decoded.
        guard !request.decoratesFavorite else { return thumbnails.bitmap(for: request) }
        // Autosave replaces the image at the same URL. Check the file itself rather
        // than depending on a fire-and-forget invalidation task winning the race.
        let version = GalleryThumbnailDiskCache.Version(url: request.url)
        if version == nil || fileVersions[request.url] != version {
            remove(request.url)
            fileVersions[request.url] = version
        }
        #if DEBUG
        let debugStarted = GalleryDebug.isEnabled ? ProcessInfo.processInfo.systemUptime : 0
        var debugHit = false
        var debugDecoded = false
        defer {
            if GalleryDebug.isEnabled {
                debugMetrics.requests += 1
                if debugHit {
                    debugMetrics.cacheHits += 1
                } else if debugDecoded {
                    let elapsed = (ProcessInfo.processInfo.systemUptime - debugStarted) * 1000
                    debugMetrics.decodes += 1
                    debugMetrics.decodeMS += elapsed
                    debugMetrics.maximumDecodeMS = max(debugMetrics.maximumDecodeMS, elapsed)
                } else if !Task.isCancelled {
                    debugMetrics.failures += 1
                }
            }
        }
        #endif
        let key = request.url as NSURL
        if request.shortSidePixels != nil {
            if let cached = thumbnails.bitmap(for: request) {
                #if DEBUG
                debugHit = true
                #endif
                return cached
            }
        } else if request.fitPixels != nil {
            if let cached = GalleryPageImageCache.shared.bitmap(for: request) {
                #if DEBUG
                debugHit = true
                #endif
                return cached
            }
        } else if let cached = originals.object(forKey: key), cached.request == request {
            #if DEBUG
            debugHit = true
            #endif
            return cached
        }

        // A tile decoded on an earlier visit: a file read and a decompress, no PNG decode.
        if let version, GalleryThumbnailDiskCache.caches(request) {
            let started = ProcessInfo.processInfo.systemUptime
            if let entry = GalleryThumbnailDiskCache.read(request, version: version) {
                let bitmap = GalleryBitmap(request: request, image: entry.image, originalSize: entry.originalSize,
                    isFullResolution: max(entry.image.width, entry.image.height)
                        >= Int(max(entry.originalPixels.width, entry.originalPixels.height)))
                thumbnails.store(bitmap)
                GallerySignposts.thumbStats.record(.disk, ms: (ProcessInfo.processInfo.systemUptime - started) * 1000)
                #if DEBUG
                debugHit = true
                #endif
                return bitmap
            }
        }

        let decodeStarted = ProcessInfo.processInfo.systemUptime
        let decodeSignpost = GallerySignposts.beginDecode(
            kind: request.shortSidePixels != nil ? "thumb" : request.fitPixels != nil ? "page" : "original",
            pixels: request.shortSidePixels ?? request.fitPixels ?? 0)
        defer { decodeSignpost.end() }
        guard let source = CGImageSourceCreateWithURL(request.url as CFURL,
            [kCGImageSourceShouldCache: false] as CFDictionary),
              let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              let width = properties[kCGImagePropertyPixelWidth] as? NSNumber,
              let height = properties[kCGImagePropertyPixelHeight] as? NSNumber,
              width.doubleValue > 0, height.doubleValue > 0 else { return nil }

        let image: CGImage?
        let longestPixels = max(width.doubleValue, height.doubleValue)
        if let fit = request.fitPixels, Double(fit) < longestPixels {
            // Downsample during decode; full-size pixels would only be scaled down on screen.
            image = CGImageSourceCreateThumbnailAtIndex(source, 0, [
                kCGImageSourceCreateThumbnailFromImageAlways: true,
                kCGImageSourceCreateThumbnailWithTransform: true,
                kCGImageSourceThumbnailMaxPixelSize: fit,
                kCGImageSourceShouldCacheImmediately: true
            ] as CFDictionary)
        } else if let side = request.shortSidePixels {
            let longest = max(width.doubleValue, height.doubleValue)
            let shortest = min(width.doubleValue, height.doubleValue)
            // Preserve enough pixels for a square tile using aspect-fill, without upscaling.
            let maximum = Int(min(longest, ceil(Double(max(1, side)) * longest / shortest)))
            image = CGImageSourceCreateThumbnailAtIndex(source, 0, [
                kCGImageSourceCreateThumbnailFromImageAlways: true,
                kCGImageSourceCreateThumbnailWithTransform: true,
                kCGImageSourceThumbnailMaxPixelSize: maximum,
                kCGImageSourceShouldCacheImmediately: true
            ] as CFDictionary)
        } else {
            image = CGImageSourceCreateImageAtIndex(source, 0,
                [kCGImageSourceShouldCache: true, kCGImageSourceShouldCacheImmediately: true] as CFDictionary)
        }
        guard let image, !Task.isCancelled else { return nil }
        let size = GalleryImageMetadata.originalSize(properties: properties, pixelWidth: width.doubleValue,
                                pixelHeight: height.doubleValue, scale: request.displayScale)
        // Kept on disk at the tile's size, so the next visit skips this decode.
        let stored = version.flatMap {
            GalleryThumbnailDiskCache.write(image, for: request, version: $0,
                originalPixels: CGSize(width: width.doubleValue, height: height.doubleValue), originalSize: size)
        }
        if request.shortSidePixels != nil {
            GallerySignposts.thumbStats.record(.png, ms: (ProcessInfo.processInfo.systemUptime - decodeStarted) * 1000)
        }
        let bitmap = GalleryBitmap(request: request, image: stored ?? image, originalSize: size,
            isFullResolution: Double(max(image.width, image.height)) >= longestPixels)
        if request.shortSidePixels != nil {
            thumbnails.store(bitmap)
        } else if request.fitPixels != nil {
            GalleryPageImageCache.shared.store(bitmap)
        } else {
            originals.setObject(bitmap, forKey: key, cost: bitmap.memoryCost)
        }
        #if DEBUG
        debugDecoded = true
        #endif
        return bitmap
    }

    func remove(_ url: URL) {
        fileVersions.removeValue(forKey: url)
        thumbnails.remove(url)
        originals.removeObject(forKey: url as NSURL)
        GalleryPageImageCache.shared.remove(url)
    }

    /// A favorite tile: its plain thumbnail and the decorated image, composited here,
    /// off the main actor. The former ImageRenderer pass (artwork, blur, heart) ran on
    /// the main actor for every favorite entering the grid's prefetch area or the zoom.
    func loadFavoriteTile(_ request: GalleryImageRequest) async -> GalleryFavoriteTile? {
        let decoratedRequest = request.favoriteTile
        // Revalidates the file first, so a changed drawing also drops its old decoration.
        guard let base = load(request.undecorated) else { return nil }
        if let cached = thumbnails.bitmap(for: decoratedRequest) {
            return GalleryFavoriteTile(base: base, decorated: cached)
        }
        guard let pixels = request.shortSidePixels else { return GalleryFavoriteTile(base: base, decorated: base) }
        let scale = max(1, request.displayScale)
        let geometry = GalleryFavoriteTileRenderer.Geometry(pixels: pixels, scale: scale)
        let heart = await heartGlyph(pointSize: geometry.heartPointSize, scale: scale)
        guard !Task.isCancelled else { return nil }
        // A newer request may have finished this one while the glyph was rendered.
        if let cached = thumbnails.bitmap(for: decoratedRequest) {
            return GalleryFavoriteTile(base: base, decorated: cached)
        }
        guard let heart, let image = GalleryFavoriteTileRenderer.render(base.image, geometry: geometry, heart: heart.image) else {
            return GalleryFavoriteTile(base: base, decorated: base)
        }
        let decorated = GalleryBitmap(request: decoratedRequest, image: image, originalSize: base.originalSize)
        thumbnails.store(decorated)
        return GalleryFavoriteTile(base: base, decorated: decorated)
    }

    private func heartGlyph(pointSize: CGFloat, scale: CGFloat) async -> GalleryHeartGlyph? {
        let key = Int((pointSize * scale * 10).rounded())
        if let cached = hearts[key] { return cached }
        // SF Symbols render through SwiftUI, which needs the main actor. A tiny image,
        // once per tile size.
        let glyph = await MainActor.run { GalleryFavoriteHeart.render(pointSize: pointSize, scale: scale) }
        if let glyph { hearts[key] = glyph }
        return glyph
    }
}

nonisolated struct GalleryHeartGlyph: @unchecked Sendable {
    let image: CGImage
}

@MainActor
enum GalleryFavoriteHeart {
    static func render(pointSize: CGFloat, scale: CGFloat) -> GalleryHeartGlyph? {
        let renderer = ImageRenderer(content: Image(systemName: "heart.fill")
            .font(.system(size: pointSize, weight: .semibold))
            .foregroundStyle(.white)
            .environment(\.displayScale, scale))
        renderer.scale = scale
        return renderer.cgImage.map(GalleryHeartGlyph.init)
    }
}

/// Only grid thumbnails receive this decoration; originals and exported files stay untouched.
/// Compositing the artwork, shade and heart into one image gives zoom a single image to
/// animate. Core Graphics only, so it runs on the decoding actor. Matches the layout of
/// `GalleryFavoriteBadge`, plus a faint blurred copy of the artwork under the shade.
nonisolated enum GalleryFavoriteTileRenderer {
    nonisolated struct Geometry: Sendable {
        let pixels: Int
        let scale: CGFloat
        var side: CGFloat { CGFloat(pixels) / scale }
        var heartPointSize: CGFloat { side * 0.18 }
        var inset: CGFloat { side * 0.075 }
        var cornerSize: CGFloat { side * 0.9 }
    }

    static func render(_ artwork: CGImage, geometry: Geometry, heart: CGImage) -> CGImage? {
        let size = geometry.pixels
        guard size > 0, artwork.width > 0, artwork.height > 0 else { return nil }
        let bounds = CGRect(x: 0, y: 0, width: size, height: size)
        let fill = aspectFill(artwork, in: bounds)
        // Bottom-left origin: the shade's center and the heart sit at the origin corner.
        guard let context = makeContext(size: size, like: artwork) else { return nil }
        context.draw(artwork, in: fill)

        // Shade: the artwork blurred (radius 3 pt) at 25 %, black at 22 % over it,
        // masked by the radial gradient from the bottom-left corner.
        guard let shade = makeContext(size: size, like: artwork) else { return nil }
        if let blurred = blurredCopy(artwork, size: size, radiusPixels: 3 * geometry.scale) {
            shade.setAlpha(0.25)
            shade.draw(blurred, in: bounds)
            shade.setAlpha(1)
        }
        shade.setFillColor(CGColor(gray: 0, alpha: 0.22))
        shade.fill(bounds)
        if let mask = CGGradient(colorsSpace: CGColorSpaceCreateDeviceGray(),
                                 colors: [CGColor(gray: 0, alpha: 1), CGColor(gray: 0, alpha: 0.65),
                                          CGColor(gray: 0, alpha: 0.2), CGColor(gray: 0, alpha: 0)] as CFArray,
                                 locations: [0, 0.3, 0.65, 1]) {
            shade.setBlendMode(.destinationIn)
            // Past its end the gradient is clear, which removes the shade there too.
            shade.drawRadialGradient(mask, startCenter: .zero, startRadius: 0, endCenter: .zero,
                                     endRadius: geometry.cornerSize * geometry.scale,
                                     options: [.drawsAfterEndLocation])
        }
        if let shadeImage = shade.makeImage() { context.draw(shadeImage, in: bounds) }

        // Heart: leading-bottom with the inset, its shadow 1 pt below (y grows upward here).
        let scale = geometry.scale
        context.setShadow(offset: CGSize(width: 0, height: -scale), blur: 2 * scale,
                          color: CGColor(gray: 0, alpha: 0.2))
        context.draw(heart, in: CGRect(x: geometry.inset * scale, y: geometry.inset * scale,
                                       width: CGFloat(heart.width), height: CGFloat(heart.height)))
        return context.makeImage()
    }

    private static func makeContext(size: Int, like image: CGImage) -> CGContext? {
        let space = image.colorSpace.flatMap { $0.model == .rgb ? $0 : nil }
            ?? CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()
        let context = CGContext(data: nil, width: size, height: size, bitsPerComponent: 8, bytesPerRow: 0,
                                space: space, bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue
                                    | CGBitmapInfo.byteOrder32Little.rawValue)
        context?.interpolationQuality = .high
        return context
    }

    private static func aspectFill(_ image: CGImage, in bounds: CGRect) -> CGRect {
        let scale = max(bounds.width / CGFloat(image.width), bounds.height / CGFloat(image.height))
        let width = CGFloat(image.width) * scale, height = CGFloat(image.height) * scale
        return CGRect(x: bounds.midX - width / 2, y: bounds.midY - height / 2, width: width, height: height)
    }

    /// A cheap blur: the tile drawn into a few pixels and scaled back up. The shade shows
    /// it at 25 % under a dark gradient, where it reads the same as a Gaussian blur.
    private static func blurredCopy(_ artwork: CGImage, size: Int, radiusPixels: CGFloat) -> CGImage? {
        let small = max(2, Int((CGFloat(size) / max(1, radiusPixels * 2)).rounded()))
        guard let context = makeContext(size: small, like: artwork) else { return nil }
        context.interpolationQuality = .medium
        context.draw(artwork, in: aspectFill(artwork, in: CGRect(x: 0, y: 0, width: small, height: small)))
        return context.makeImage()
    }
}

/// The favorite decoration drawn over a low-resolution preview tile (a Canvas symbol in
/// `GalleryGridCanvas`).
/// Matches the geometry `GalleryFavoriteTileRenderer` composites.
struct GalleryFavoriteBadge: View {
    let side: CGFloat

    var body: some View {
        Color.black.opacity(0.28)
            .mask {
                RadialGradient(stops: [
                    .init(color: .black, location: 0),
                    .init(color: .black.opacity(0.65), location: 0.3),
                    .init(color: .black.opacity(0.2), location: 0.65),
                    .init(color: .clear, location: 1)
                ], center: .bottomLeading, startRadius: 0, endRadius: side * 0.9)
            }
            .overlay(alignment: .bottomLeading) {
                Image(systemName: "heart.fill")
                    .font(.system(size: side * 0.18, weight: .semibold))
                    .foregroundStyle(.white)
                    .shadow(color: .black.opacity(0.2), radius: 1, y: 1)
                    .padding(side * 0.075)
            }
            .frame(width: side, height: side)
            .allowsHitTesting(false)
    }
}

struct GalleryFullscreenPage: View {
    let url: URL
    let size: CGSize
    let canvasOriginY: CGFloat
    let displayScale: CGFloat
    /// The selected page or a neighbor: decode its screen-sized image.
    let isNearby: Bool
    let fallback: GalleryBitmap?
    var respectsSafeArea = false
    var fitsViewport = true
    var isSelected = false
    /// Crown zoom of the settled photo; identity for other pages.
    var zoom = GalleryPhotoZoom()
    var onDisplayedBitmap: (GalleryBitmap) -> Void = { _ in }
    /// While a zoom hands over to this page: report when its image was actually drawn.
    var reportsDraw = false
    /// The selected page's image went into a rendered frame (the main-queue turn after it).
    /// `onDisplayedBitmap` comes earlier, from the update that built the page: inside
    /// `TabView` the page then had not appeared yet, and removing the zoom overlay on it
    /// showed the black backdrop for ~100 ms (device log 2026-12-14).
    var onDrawnBitmap: (GalleryBitmap) -> Void = { _ in }
    @State private var page: GalleryBitmap?
    @State private var original: GalleryBitmap?

    var body: some View {
        let _ = MenuGalleryTransitionDiagnostics.shared.count("page")
        let pageRequest = GalleryImageRequest.page(url: url, viewport: size, displayScale: displayScale)
        // A page the pager already decoded shows sharp in its first frame, with no fade.
        let cachedPage = page ?? GalleryPageImageCache.shared.bitmap(for: pageRequest)
        let sharpBitmap = original ?? cachedPage ?? fallback
        // The persistent low-resolution preview keeps a page from ever showing black.
        let lowResBitmap = GalleryPreviewStore.shared.slot(for: url).bitmap(for: url)
        let displayedBitmap = sharpBitmap ?? lowResBitmap
        // Black-flash probe: which image the selected page shows in this update.
        let _ = isSelected && GalleryHandOffProbe.shared.isRecording ? GalleryHandOffProbe.shared.page(
            source: original != nil ? "original" : page != nil ? "page" : cachedPage != nil ? "cache"
                : fallback != nil ? "transition" : lowResBitmap != nil ? "lowres" : "none",
            pixels: GalleryHandOffProbe.pixels(displayedBitmap)) : ()
        // Crown zoom past the screen needs the file's own pixels, unless the
        // screen-sized image already holds all of them.
        let needsOriginal = isSelected && zoom.isZoomed && cachedPage?.isFullResolution != true
        let originalRequest = needsOriginal
            ? GalleryImageRequest(url: url, shortSidePixels: nil, displayScale: displayScale) : nil
        GeometryReader { pageGeometry in
            let _ = isSelected && GalleryHandOffProbe.shared.isRecording
                ? GalleryHandOffProbe.shared.page(yFix: canvasOriginY - pageGeometry.frame(in: .global).minY) : ()
            ZStack(alignment: .topLeading) {
                Color.black
                // The sharp image fades in over the low-resolution preview.
                GalleryLowResCrossfade(showsSharp: sharpBitmap != nil) {
                    if let sharpBitmap { pageImage(sharpBitmap) }
                } lowRes: {
                    if let lowResBitmap { pageImage(lowResBitmap) }
                }
                .frame(width: size.width, height: size.height, alignment: .topLeading)
                .scaleEffect(zoom.scale)
                .offset(zoom.offset)
                if isSelected, reportsDraw, let displayedBitmap {
                    // Its renderer runs when this page's content is drawn into a frame.
                    Canvas { _, _ in
                        DispatchQueue.main.async { onDrawnBitmap(displayedBitmap) }
                    }
                    .frame(width: 1, height: 1)
                    .allowsHitTesting(false)
                    .accessibilityHidden(true)
                }
            }
            .frame(width: size.width, height: size.height, alignment: .topLeading)
            .clipped()
            // TabView can inset its pages independently of the outer safe area.
            // Correct the measured vertical origin, retaining horizontal paging motion.
            .offset(y: canvasOriginY - pageGeometry.frame(in: .global).minY)
        }
        .frame(width: size.width, height: size.height, alignment: .topLeading)
        .ignoresSafeArea(.container, edges: respectsSafeArea ? [] : .all)
        .onChange(of: displayedBitmap.map { ObjectIdentifier($0) }, initial: true) { _, _ in
            if isSelected, let displayedBitmap { onDisplayedBitmap(displayedBitmap) }
        }
        .onChange(of: isSelected) { _, selected in
            if selected, let displayedBitmap { onDisplayedBitmap(displayedBitmap) }
        }
        .task(id: isNearby ? pageRequest : nil) {
            guard isNearby else { page = nil; return }
            // Also revalidates a synchronously shown image against autosave.
            let loaded = await GalleryImageCache.shared.load(pageRequest)
            guard !Task.isCancelled else { return }
            page = loaded
        }
        .task(id: originalRequest) {
            guard let originalRequest else { original = nil; return }
            let loaded = await GalleryImageCache.shared.load(originalRequest)
            guard !Task.isCancelled else { return }
            original = loaded
        }
        .onAppear { if isSelected { GalleryHandOffProbe.shared.page(appeared: true) } }
        .onDisappear {
            if isSelected { GalleryHandOffProbe.shared.page(appeared: false) }
            page = nil; original = nil
        }
    }

    private func pageImage(_ bitmap: GalleryBitmap) -> some View {
        let frame = GalleryArtworkLayout.frame(imageSize: bitmap.originalSize,
                                               viewport: size, fitsViewport: fitsViewport)
        return Image(decorative: bitmap.image, scale: 1)
            .resizable()
            .frame(width: frame.width, height: frame.height)
            .position(x: frame.midX, y: frame.midY)
    }
}
