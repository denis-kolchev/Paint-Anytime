import Combine
import CoreGraphics
import Foundation
import ImageIO
import UniformTypeIdentifiers

/// One tile of the full-resolution reference: its column and row from the top-left.
nonisolated struct ReferenceTileIndex: Hashable, Sendable {
    let column: Int
    let row: Int
}

/// The reference at up to `maximumPixelSide`, cut into `side`-pixel PNG tiles on disk.
/// The full-screen view decodes only the tiles on screen once the Crown zooms past the
/// 768 px preview's pixels, so deep zoom stays sharp while memory holds a screen's worth
/// of tiles (at most 5 × 5 × 256 KB) instead of the whole decoded picture (up to 16 MB).
/// Each import writes a folder of its own; the manifest names the current one.
nonisolated struct ReferenceTiles: Codable, Equatable, Sendable {
    static let maximumPixelSide = 2048
    static let side = 256

    /// The folder's name: a new one for every import, so a late reader never mixes tiles.
    let id: String
    let width: Int
    let height: Int

    var pixelSize: CGSize { CGSize(width: width, height: height) }
    var columns: Int { (width + Self.side - 1) / Self.side }
    var rows: Int { (height + Self.side - 1) / Self.side }

    /// The tile's pixels in the full picture, origin top-left.
    func rect(_ index: ReferenceTileIndex) -> CGRect {
        let x = index.column * Self.side, y = index.row * Self.side
        return CGRect(x: x, y: y, width: min(Self.side, width - x), height: min(Self.side, height - y))
    }

    /// The tiles under `pixels` (full-picture pixels, origin top-left), nearest to its
    /// center first, so the middle of the screen sharpens first.
    func indices(covering pixels: CGRect) -> [ReferenceTileIndex] {
        let bounds = CGRect(x: 0, y: 0, width: width, height: height)
        let shown = pixels.intersection(bounds)
        guard !shown.isNull, shown.width > 0, shown.height > 0 else { return [] }
        let side = CGFloat(Self.side)
        let firstColumn = max(0, Int(floor(shown.minX / side)))
        let lastColumn = min(columns - 1, Int(ceil(shown.maxX / side)) - 1)
        let firstRow = max(0, Int(floor(shown.minY / side)))
        let lastRow = min(rows - 1, Int(ceil(shown.maxY / side)) - 1)
        guard firstColumn <= lastColumn, firstRow <= lastRow else { return [] }
        var result: [ReferenceTileIndex] = []
        for row in firstRow...lastRow {
            for column in firstColumn...lastColumn { result.append(ReferenceTileIndex(column: column, row: row)) }
        }
        let center = CGPoint(x: shown.midX, y: shown.midY)
        return result.sorted { lhs, rhs in
            let a = rect(lhs), b = rect(rhs)
            return hypot(a.midX - center.x, a.midY - center.y) < hypot(b.midX - center.x, b.midY - center.y)
        }
    }

    func load(_ index: ReferenceTileIndex) -> CGImage? {
        guard let url = Self.folder(id)?.appendingPathComponent("\(index.column)_\(index.row).png"),
              let source = CGImageSourceCreateWithURL(url as CFURL, nil) else { return nil }
        return CGImageSourceCreateImageAtIndex(source, 0, [kCGImageSourceShouldCacheImmediately: true] as CFDictionary)
    }

    // MARK: - Files

    private static var root: URL? { ReferenceImageStore.fileURL?.deletingLastPathComponent() }
    private static var manifestURL: URL? { root?.appendingPathComponent("tiles.json") }
    private static let folderPrefix = "Tiles-"

    private static func folder(_ id: String) -> URL? {
        root?.appendingPathComponent(folderPrefix + id, isDirectory: true)
    }

    /// Cuts `image` into tiles in a new folder. Nil when the preview already holds every
    /// pixel, or a tile could not be written. The manifest is left to `commit`, so an
    /// import that a newer one replaced never becomes current.
    static func write(_ image: CGImage, previewSide: Int) -> ReferenceTiles? {
        let tiles = ReferenceTiles(id: UUID().uuidString, width: image.width, height: image.height)
        guard max(image.width, image.height) > previewSide, let folder = folder(tiles.id) else { return nil }
        do {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        } catch { return nil }
        for row in 0..<tiles.rows {
            for column in 0..<tiles.columns {
                let index = ReferenceTileIndex(column: column, row: row)
                let written: Bool = autoreleasepool {
                    // A crop shares the decoded image's pixels; only the PNG is new.
                    guard let tile = image.cropping(to: tiles.rect(index)),
                          let destination = CGImageDestinationCreateWithURL(
                            folder.appendingPathComponent("\(column)_\(row).png") as CFURL,
                            UTType.png.identifier as CFString, 1, nil) else { return false }
                    CGImageDestinationAddImage(destination, tile, nil)
                    return CGImageDestinationFinalize(destination)
                }
                guard written, !Task.isCancelled else {
                    try? FileManager.default.removeItem(at: folder)
                    return nil
                }
            }
        }
        return tiles
    }

    /// Makes `tiles` the current ones and deletes every other folder.
    static func commit(_ tiles: ReferenceTiles) -> Bool {
        guard let url = manifestURL, let data = try? JSONEncoder().encode(tiles),
              (try? data.write(to: url, options: .atomic)) != nil else { return false }
        removeFolders(keeping: tiles.id)
        return true
    }

    /// The current tiles, if their manifest and folder are there.
    static func loadCurrent() -> ReferenceTiles? {
        guard let url = manifestURL, let data = try? Data(contentsOf: url),
              let tiles = try? JSONDecoder().decode(ReferenceTiles.self, from: data),
              tiles.width > 0, tiles.height > 0,
              let folder = folder(tiles.id), FileManager.default.fileExists(atPath: folder.path)
        else { return nil }
        return tiles
    }

    /// Deletes the folder of tiles that never became current.
    static func discard(_ tiles: ReferenceTiles) {
        guard let folder = folder(tiles.id) else { return }
        try? FileManager.default.removeItem(at: folder)
    }

    /// Deletes the manifest and every tile folder except `id`'s.
    static func removeAll(keeping id: String? = nil) {
        if let url = manifestURL { try? FileManager.default.removeItem(at: url) }
        removeFolders(keeping: id)
    }

    private static func removeFolders(keeping id: String?) {
        guard let root, let names = try? FileManager.default.contentsOfDirectory(atPath: root.path) else { return }
        for name in names where name.hasPrefix(folderPrefix) && name != id.map({ folderPrefix + $0 }) {
            try? FileManager.default.removeItem(at: root.appendingPathComponent(name, isDirectory: true))
        }
    }
}

/// A decoded tile for the full-screen view.
struct ReferenceTileImage: Identifiable {
    let index: ReferenceTileIndex
    let image: CGImage
    var id: ReferenceTileIndex { index }
}

/// The decoded tiles on screen in the full-screen view. Tiles that leave the screen are
/// dropped at once, so memory follows what is shown.
///
/// Called on every frame of a pan: the same set of tiles changes nothing, and a tile
/// still on screen keeps its decode. (Cancelling one load task for the whole set on every
/// call restarted the same tile's decode each frame and threw the finished ones away, so
/// tiles appeared only once the finger stopped.)
@MainActor
final class ReferenceTileCache: ObservableObject {
    @Published private(set) var images: [ReferenceTileIndex: CGImage] = [:]
    private var tilesID: String?
    /// The tiles on screen, as the last `show` asked for them.
    private var wanted: Set<ReferenceTileIndex> = []
    /// One decode per tile that is wanted and not decoded yet.
    private var loads: [ReferenceTileIndex: Task<Void, Never>] = [:]

    /// Nonisolated so a view can hold it in `@State` without observing it.
    nonisolated init() {}

    /// The decoded tiles of `tiles`, none from an earlier import.
    func images(of tiles: ReferenceTiles) -> [ReferenceTileImage] {
        guard tilesID == tiles.id else { return [] }
        return images.map { ReferenceTileImage(index: $0.key, image: $0.value) }
    }

    /// Keeps exactly `wanted` of `tiles`, decoding the missing ones off the main actor,
    /// nearest to the screen's center first.
    func show(_ wantedTiles: [ReferenceTileIndex], of tiles: ReferenceTiles?) {
        guard let tiles, !wantedTiles.isEmpty else {
            removeAll()
            return
        }
        if tilesID != tiles.id {
            removeAll()
            tilesID = tiles.id
        }
        let next = Set(wantedTiles)
        guard next != wanted else { return }
        wanted = next
        for (index, load) in loads where !next.contains(index) {
            load.cancel()
            loads[index] = nil
        }
        let kept = images.filter { next.contains($0.key) }
        if kept.count != images.count { images = kept }
        for index in wantedTiles where images[index] == nil && loads[index] == nil {
            loads[index] = Task(priority: .userInitiated) { [weak self] in
                let image = await Task.detached(priority: .userInitiated) { tiles.load(index) }.value
                // A cancelled load was already removed; a newer one may hold its slot.
                guard !Task.isCancelled, let self, self.tilesID == tiles.id else { return }
                self.loads[index] = nil
                if let image, self.wanted.contains(index) { self.images[index] = image }
            }
        }
    }

    func removeAll() {
        for load in loads.values { load.cancel() }
        loads = [:]
        wanted = []
        if !images.isEmpty { images = [:] }
    }
}
