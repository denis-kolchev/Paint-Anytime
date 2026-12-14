import CoreGraphics
import Foundation
import os

/// Grid thumbnails at the tile's own size, kept in Caches between visits.
///
/// Decoding a tile from the drawing's PNG took 30–370 ms on the watch (the whole canvas
/// is inflated for a 96 px tile) on the serial decoding actor, so one core stayed busy for
/// a whole scroll and the grid waited for images after a zoom. A cached tile is a small
/// LZFSE-compressed bitmap: reading it is a file read and a decompress, no PNG decode.
///
/// Memory: a read holds the compressed file and the tile's pixels (45–180 KB), never the
/// canvas. A heavy drawing open in the editor costs the gallery nothing extra here; its
/// autosave changes the PNG's date, which makes its cached tile stale, and the next visit
/// decodes the PNG once and replaces it.
///
/// Only the gallery reads these files: saved drawings and their format are untouched.
/// Called on the decoding actor (`GalleryImageCache`); the file system orders writers.
nonisolated enum GalleryThumbnailDiskCache {
    /// Larger tiles (1 column, favorites in 3 columns) still decode from the PNG:
    /// each would take 0.3–0.9 MB here, and the zoom asks for them rarely.
    static let maximumSide = 200
    /// Oldest files go first past this; pruned to three quarters.
    static let byteLimit = 24 * 1024 * 1024

    private static let magic: UInt32 = 0x4754_4331 // "GTC1"
    private static let headerSize = 4 + 8 + 8 + 4 * 4 + 8 * 2 + 1
    private static let bitmapInfo = CGImageAlphaInfo.premultipliedFirst.rawValue
        | CGBitmapInfo.byteOrder32Little.rawValue

    nonisolated struct Entry {
        let image: CGImage
        let originalPixels: CGSize
        let originalSize: CGSize
    }

    private static let directory: URL? = {
        guard let caches = try? FileManager.default.url(for: .cachesDirectory, in: .userDomainMask,
                                                       appropriateFor: nil, create: true) else { return nil }
        let folder = caches.appendingPathComponent("GalleryThumbnails-v1", isDirectory: true)
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        return folder
    }()

    private static let pruneState = OSAllocatedUnfairLock(initialState: false)

    static func caches(_ request: GalleryImageRequest) -> Bool {
        guard let side = request.shortSidePixels else { return false }
        return !request.decoratesFavorite && side <= maximumSide
    }

    /// The source's identity: a changed PNG (autosave, transfer) never matches an old tile.
    nonisolated struct Version: Equatable, Sendable {
        let modified: Double
        let bytes: UInt64

        init?(url: URL) {
            guard let attributes = try? FileManager.default.attributesOfItem(atPath: url.path),
                  let date = attributes[.modificationDate] as? Date,
                  let size = attributes[.size] as? NSNumber else { return nil }
            modified = date.timeIntervalSinceReferenceDate
            bytes = size.uint64Value
        }

        init(modified: Double, bytes: UInt64) {
            self.modified = modified
            self.bytes = bytes
        }
    }

    static func read(_ request: GalleryImageRequest, version: Version) -> Entry? {
        guard caches(request), let file = file(for: request),
              let data = try? Data(contentsOf: file), data.count > headerSize else { return nil }
        var reader = Reader(data: data)
        guard reader.uint32() == magic,
              Version(modified: reader.double(), bytes: reader.uint64()) == version else { return nil }
        let width = Int(reader.uint32()), height = Int(reader.uint32())
        let originalWidth = Double(reader.uint32()), originalHeight = Double(reader.uint32())
        let originalSize = CGSize(width: reader.double(), height: reader.double())
        let isDisplayP3 = reader.uint8() == 1
        let bytesPerRow = width * 4
        guard width > 0, height > 0, width <= 4096, height <= 4096,
              let pixels = try? (data.subdata(in: headerSize..<data.count) as NSData)
                .decompressed(using: .lzfse) as Data,
              pixels.count == bytesPerRow * height,
              let space = CGColorSpace(name: isDisplayP3 ? CGColorSpace.displayP3 : CGColorSpace.sRGB),
              let provider = CGDataProvider(data: pixels as CFData),
              let image = CGImage(width: width, height: height, bitsPerComponent: 8, bitsPerPixel: 32,
                                  bytesPerRow: bytesPerRow, space: space,
                                  bitmapInfo: CGBitmapInfo(rawValue: bitmapInfo), provider: provider,
                                  decode: nil, shouldInterpolate: true, intent: .defaultIntent)
        else { return nil }
        return Entry(image: image, originalPixels: CGSize(width: originalWidth, height: originalHeight),
                     originalSize: originalSize)
    }

    /// Redraws `image` into the cache's pixel format, writes it, and returns the redrawn
    /// copy so the caller keeps one image, not two. Nil if it could not be drawn.
    static func write(_ image: CGImage, for request: GalleryImageRequest, version: Version,
                      originalPixels: CGSize, originalSize: CGSize) -> CGImage? {
        guard caches(request), let file = file(for: request) else { return nil }
        let width = image.width, height = image.height
        let isDisplayP3 = image.colorSpace?.name == CGColorSpace.displayP3
        guard width > 0, height > 0,
              let space = CGColorSpace(name: isDisplayP3 ? CGColorSpace.displayP3 : CGColorSpace.sRGB),
              let context = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8,
                                      bytesPerRow: width * 4, space: space, bitmapInfo: bitmapInfo),
              let bytes = context.data else { return nil }
        context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
        guard let copy = context.makeImage() else { return nil }
        let pixels = Data(bytes: bytes, count: width * 4 * height)
        guard let compressed = try? (pixels as NSData).compressed(using: .lzfse) as Data else { return copy }
        var data = Data(capacity: headerSize + compressed.count)
        data.append(magic)
        data.append(version.modified)
        data.append(version.bytes)
        data.append(UInt32(width))
        data.append(UInt32(height))
        data.append(UInt32(originalPixels.width))
        data.append(UInt32(originalPixels.height))
        data.append(Double(originalSize.width))
        data.append(Double(originalSize.height))
        data.append(UInt8(isDisplayP3 ? 1 : 0))
        data.append(compressed)
        try? data.write(to: file, options: .atomic)
        pruneOnce()
        return copy
    }

    /// Container paths change between launches; key by the drawing's stable name.
    private static func file(for request: GalleryImageRequest) -> URL? {
        guard let directory, let side = request.shortSidePixels else { return nil }
        let key = GalleryPreviewDisk.key(for: request.url)
        let scale = Int((request.displayScale * 100).rounded())
        return directory.appendingPathComponent("\(hash(key))-\(side)-\(scale).gtc")
    }

    /// FNV-1a: stable across launches, unlike `Hasher`.
    private static func hash(_ key: String) -> String {
        var value: UInt64 = 0xcbf2_9ce4_8422_2325
        for byte in key.utf8 {
            value ^= UInt64(byte)
            value &*= 0x0000_0100_0000_01b3
        }
        return String(value, radix: 16)
    }

    /// Once per launch, after the first write: drops the oldest tiles (deleted drawings,
    /// replaced versions) past `byteLimit`. Runs at utility priority, off the decoder.
    private static func pruneOnce() {
        let first = pruneState.withLock { (started: inout Bool) -> Bool in
            defer { started = true }
            return !started
        }
        guard first, let directory else { return }
        Task.detached(priority: .utility) {
            let keys: [URLResourceKey] = [.contentModificationDateKey, .fileSizeKey]
            guard let files = try? FileManager.default.contentsOfDirectory(
                at: directory, includingPropertiesForKeys: keys) else { return }
            var entries = files.compactMap { url -> (url: URL, date: Date, bytes: Int)? in
                guard let values = try? url.resourceValues(forKeys: Set(keys)) else { return nil }
                return (url, values.contentModificationDate ?? .distantPast, values.fileSize ?? 0)
            }
            var total = entries.reduce(0) { $0 + $1.bytes }
            let before = total, count = entries.count
            if total > byteLimit {
                entries.sort { $0.date < $1.date }
                for entry in entries where total > byteLimit * 3 / 4 {
                    try? FileManager.default.removeItem(at: entry.url)
                    total -= entry.bytes
                }
            }
            guard GallerySignposts.logsTiming else { return }
            let mb = Double(before) / 1_048_576, kept = Double(total) / 1_048_576
            GallerySignposts.timingLog.notice(
                "GAL thumb cache \(count) files \(mb, format: .fixed(precision: 1))MB, after prune \(kept, format: .fixed(precision: 1))MB")
        }
    }

    nonisolated private struct Reader {
        let data: Data
        var offset = 0

        mutating func value<T: FixedWidthInteger>(_: T.Type) -> T {
            let size = MemoryLayout<T>.size
            guard offset + size <= data.count else { return 0 }
            var result: T = 0
            withUnsafeMutableBytes(of: &result) { buffer in
                _ = data.copyBytes(to: buffer, from: (data.startIndex + offset)..<(data.startIndex + offset + size))
            }
            offset += size
            return T(littleEndian: result)
        }

        mutating func uint8() -> UInt8 { value(UInt8.self) }
        mutating func uint32() -> UInt32 { value(UInt32.self) }
        mutating func uint64() -> UInt64 { value(UInt64.self) }
        mutating func double() -> Double { Double(bitPattern: value(UInt64.self)) }
    }
}

nonisolated private extension Data {
    mutating func append<T: FixedWidthInteger>(_ value: T) {
        Swift.withUnsafeBytes(of: value.littleEndian) { append(contentsOf: $0) }
    }

    mutating func append(_ value: Double) {
        append(value.bitPattern)
    }
}
