import CoreGraphics
import Foundation
import os

/// The tiles to render above the paper raster at one scale; see `CanvasTileSet.plan`.
struct CanvasTilePlan: Equatable {
    let scale: CGFloat
    /// Cells over the view, nearest to its centre first.
    let view: [RegionTile.ID]
    /// Cells of the margin around the view, rendered at background priority.
    let margin: [RegionTile.ID]
}

/// Tiles of the zoomed canvas at a resolution the whole paper could not afford; see
/// `RegionTiling` and `plan`. Tiles of `tileScale` and, until they are all ready over
/// the view, those of `fallbackScale` (the previous resolution, shown below them).
/// Ordered fallback first: later tiles draw above.
///
/// A value owned by the canvas view's state: every change re-evaluates the canvas, as
/// the separate states it replaces did.
struct CanvasTileSet {
    private(set) var tiles: [RegionTile] = []
    /// Tiles whose first frame is on screen.
    private(set) var readyTiles: Set<RegionTile.ID> = []
    /// Tiles that became ready during the current stroke: hidden until lift, so a tile
    /// never shows a frame without the stroke over ink drawn in another raster.
    private(set) var lateTiles: Set<RegionTile.ID> = []
    /// Debug HUD: tiles whose render returned no frame (never retried).
    private(set) var failedTiles: Set<RegionTile.ID> = []
    private(set) var tileScale: CGFloat?
    /// The scale whose tiles over the view were all ready at once. Tiles of a new scale
    /// stay hidden until then and replace the previous resolution in one frame: shown one
    /// by one, each swap from a stretched old tile (or the paper) to a sharp one looked
    /// like the picture shifting under the zoom. Cells added by a pan at this scale show
    /// as soon as each is ready.
    private(set) var completeScale: CGFloat?
    private(set) var fallbackScale: CGFloat?
    /// Cells of `tileScale` over the view when the plan was applied.
    private(set) var viewTileIDs: [RegionTile.ID] = []
    /// When the view's tiles were requested, for the time-to-ready log.
    private var tilesRequestedAt: UInt64?
    /// Per-layer reach of the strokes, for the tile memory budget.
    private let layerReach = LayerReachMemo()

    private static let regionLogger = Logger(subsystem: Bundle.main.bundleIdentifier ?? "PaintAnytime",
                                             category: "region")
    /// Screen points of canvas rendered around the view, so short pans and the ink of
    /// strokes near the edge stay sharp without new tiles.
    static let regionMargin: CGFloat = 32

    // MARK: Planning

    /// The tiles to render above the paper raster, or nil when the paper raster already
    /// has every pixel the screen shows. The paper keeps all layers at screen resolution
    /// for the whole canvas; zooming in multiplies the pixels needed, which only fit in
    /// memory for the visible part.
    func plan(viewport: CanvasViewport, displayScale: CGFloat, pixelGridScale: CGFloat?,
              document: CanvasDocument, revision: UInt64) -> CanvasTilePlan? {
        let zoom = viewport.zoom, fit = viewport.fit, paper = viewport.paper
        guard zoom > 1, fit.isFinite, fit > 0 else { return nil }
        let layers = document.layers.count
        let screenBase = WatchBitmapRenderer.rasterScale(displayScale: displayScale, zoom: 1, fit: fit,
                                                         canvasSize: paper, layerCount: layers)
        let grid = pixelGridScale
        let base = grid.map { min(screenBase, $0) } ?? screenBase
        // Steps of √2: zooming within a step keeps the tiles, and the step at or above the
        // screen's need keeps them sharp; ×2 steps would cost up to 4× the pixels.
        let shown = displayScale * fit * CGFloat(zoom)
        // Pixel view: never finer than the saved grid; past it the grid's tiles are magnified.
        let needed = min(grid ?? WatchBitmapRenderer.maximumRegionScale,
                         pow(2, (log2(shown) * 2 - 0.001).rounded(.up) / 2))
        guard needed > base + 0.01 else { return nil }
        let bounds = CGRect(origin: .zero, size: paper)
        let visible = viewport.visibleRect.intersection(bounds)
        guard !visible.isNull, !visible.isEmpty else { return nil }
        let margin = Self.regionMargin / (CGFloat(zoom) * fit)
        let rect = visible.insetBy(dx: -margin, dy: -margin).intersection(bounds)
        // Each layer with ink in a tile keeps a float ink of it (the others a 1×1 one).
        // The current and the fallback scale may coexist: each gets half the budget.
        let touched = layerReach.bounds(for: document, revision: revision)
            .filter { $0.intersects(rect) }.count
        let budget = CGFloat(WatchBitmapRenderer.LayerCache.inkByteLimit) / 2 / (16 * CGFloat(max(1, touched)))
        func fits(_ scale: CGFloat) -> Bool {
            RegionTiling.pixels(covering: rect, scale: scale, paper: paper) <= budget
        }
        var scale = RegionTiling.ladderScale(needed)
        // Keep the current scale up to one step above the need: zooming out by a step
        // or panning reuses its tiles and only renders the new cells.
        if let current = tileScale, current >= scale - 0.01,
           current <= scale * 2.squareRoot() + 0.01, fits(current) {
            scale = current
        } else {
            while !fits(scale) {
                scale = RegionTiling.ladderScale(scale / 2.squareRoot())
                guard scale > base + 0.01 else { return nil }
            }
        }
        guard scale > base + 0.01 else { return nil }
        let center = CGPoint(x: visible.midX, y: visible.midY)
        let view = RegionTiling.cells(covering: visible, scale: scale, paper: paper, nearest: center)
        let viewSet = Set(view)
        let around = RegionTiling.cells(covering: rect, scale: scale, paper: paper, nearest: center)
            .filter { !viewSet.contains($0) }
        return CanvasTilePlan(scale: scale, view: view, margin: around)
    }

    /// Whether `plan` changes the scale or adds cells that have no tile yet.
    func needsApplying(_ plan: CanvasTilePlan) -> Bool {
        let existing = Set(tiles.map(\.id))
        return plan.scale != tileScale || (plan.view + plan.margin).contains(where: { !existing.contains($0) })
    }

    /// Adds the plan's missing tiles nearest the view's centre first, keeps tiles of the
    /// previous scale over the view as a fallback, and drops everything else.
    mutating func apply(_ plan: CanvasTilePlan, paper: CGSize, visible: CGRect, isStroking: Bool) {
        let wanted = plan.view + plan.margin
        let wantedSet = Set(wanted)
        if plan.scale != tileScale {
            // Only one fallback resolution: the scale on screen until now. A scale that never
            // completed was never shown; the fallback below it stays.
            if let old = tileScale, completeScale == old { fallbackScale = old }
            tileScale = plan.scale
        }
        let fallback = tiles.filter {
            $0.id.scale == fallbackScale && $0.id.scale != plan.scale
                && readyTiles.contains($0.id) && $0.rect.intersects(visible)
        }
        let kept = Dictionary(uniqueKeysWithValues: tiles.filter { wantedSet.contains($0.id) }.map { ($0.id, $0) })
        let current = wanted.compactMap { kept[$0] ?? RegionTiling.tile($0, paper: paper) }
        if current.contains(where: { kept[$0.id] == nil }) {
            tilesRequestedAt = DispatchTime.now().uptimeNanoseconds
        }
        tiles = fallback + current
        let alive = Set(tiles.map(\.id))
        readyTiles = readyTiles.intersection(alive)
        viewTileIDs = plan.view
        if fallback.isEmpty { fallbackScale = nil }
        failedTiles = failedTiles.intersection(alive)
        dropCoveredFallback(isStroking: isStroking)
        report()
    }

    /// Nothing for `clear` to drop.
    var isClear: Bool {
        tiles.isEmpty && readyTiles.isEmpty && tileScale == nil && completeScale == nil
            && fallbackScale == nil && viewTileIDs.isEmpty && failedTiles.isEmpty
    }

    /// Zoomed out to where the paper raster suffices: no tiles at all.
    mutating func clear() {
        tiles = []
        readyTiles = []
        tileScale = nil
        completeScale = nil
        fallbackScale = nil
        viewTileIDs = []
        failedTiles = []
    }

    // MARK: Tile frames

    func contains(_ id: RegionTile.ID) -> Bool {
        tiles.contains(where: { $0.id == id })
    }

    /// Records a tile's first frame. `isStroking`: a stroke is live, so the tile waits
    /// for lift (`lateTiles`); `zoom` only labels the time-to-ready log.
    mutating func markReady(_ id: RegionTile.ID, isStroking: Bool, zoom: Double) {
        guard readyTiles.insert(id).inserted else { return }
        if isStroking { lateTiles.insert(id) }
        if completeScale != tileScale, !viewTileIDs.isEmpty, viewTileIDs.allSatisfy(readyTiles.contains) {
            completeScale = tileScale
        }
        if let start = tilesRequestedAt, !viewTileIDs.isEmpty, viewTileIDs.allSatisfy(readyTiles.contains) {
            let elapsed = Double(DispatchTime.now().uptimeNanoseconds - start) / 1e6
            let count = viewTileIDs.count
            let scale = Double(tileScale ?? 0)
            // Debug builds measuring the timelapse keep the console to that.
            if !TimelapseDebug.isEnabled { Self.regionLogger.notice("""
                view tiles ready \(elapsed, format: .fixed(precision: 0), privacy: .public) ms \
                tiles=\(count, privacy: .public) \
                scale=\(scale, format: .fixed(precision: 2), privacy: .public) \
                zoom=\(zoom, format: .fixed(precision: 2), privacy: .public)
                """) }
            tilesRequestedAt = nil
        }
        failedTiles.remove(id)
        dropCoveredFallback(isStroking: isStroking)
        report()
    }

    mutating func markFailed(_ id: RegionTile.ID) {
        failedTiles.insert(id)
        report()
    }

    /// The stroke lifted: tiles that became ready under it may show now.
    mutating func strokeEnded() {
        lateTiles = []
        dropCoveredFallback(isStroking: false)
    }

    /// Hides every tile until it has rendered the current revision; the paper holds the
    /// picture meanwhile.
    mutating func hideUntilRerendered() {
        readyTiles = []
        completeScale = nil
    }

    /// The previous resolution leaves once every tile over the view is ready, and never
    /// under a stroke: it may be drawing the stroke where the new tiles still hide.
    private mutating func dropCoveredFallback(isStroking: Bool) {
        guard !isStroking, fallbackScale != nil, completeScale == tileScale,
              viewTileIDs.allSatisfy(readyTiles.contains) else { return }
        tiles.removeAll { $0.id.scale != tileScale }
        readyTiles = readyTiles.filter { $0.scale == tileScale }
        fallbackScale = nil
    }

    // MARK: Display

    /// Ready tiles that may be on screen: not waiting for a lift, and of a scale shown in full.
    func shownTiles() -> [RegionTile] {
        tiles.filter {
            readyTiles.contains($0.id) && !lateTiles.contains($0.id)
                && ($0.id.scale != tileScale || completeScale == tileScale)
        }
    }

    /// Whether shown tiles of the current scale cover all of `visibleRect`.
    func coversView(_ visibleRect: CGRect, paper: CGSize, shownIDs: Set<RegionTile.ID>) -> Bool {
        tileScale.map { scale in
            RegionTiling.cells(covering: visibleRect, scale: scale, paper: paper, nearest: .zero)
                .allSatisfy { shownIDs.contains($0) }
        } == true
    }

    /// Tiles exist but the current scale is not on screen in full yet.
    var isCompleting: Bool { !tiles.isEmpty && completeScale != tileScale }

    /// Lasso textures cover the view and a margin at exactly the resolution shown before
    /// the grab: the zoom tiles' scale (same pixel grid), else the paper's. A finer one
    /// made the moving picture sharper than the resting one; a coarser one, softer.
    func selectionViewport(viewport: CanvasViewport, displayScale: CGFloat, pixelGridScale: CGFloat?,
                           layerCount: Int) -> WatchBitmapRenderer.SelectionViewport? {
        let zoom = viewport.zoom, fit = viewport.fit, paper = viewport.paper
        guard fit.isFinite, fit > 0, zoom > 0 else { return nil }
        let bounds = CGRect(origin: .zero, size: paper)
        let margin = Self.regionMargin / (CGFloat(zoom) * fit)
        let rect = viewport.visibleRect.insetBy(dx: -margin, dy: -margin).intersection(bounds)
        guard !rect.isNull, !rect.isEmpty else { return nil }
        let paperScale = WatchBitmapRenderer.rasterScale(displayScale: displayScale, zoom: 1, fit: fit,
            canvasSize: paper, layerCount: layerCount)
        let base = pixelGridScale.map { min(paperScale, $0) } ?? paperScale
        let scale = tileScale.map { max($0, base) } ?? base
        return WatchBitmapRenderer.SelectionViewport(rect: rect, scale: scale)
    }

    // MARK: Debug HUD

    /// Debug HUD line `zt`: scale on the ladder, view tiles ready/planned, the scale shown
    /// in full (`ok`), the fallback, failed renders, and `none` when zoomed without a plan.
    func report(planless: Bool = false) {
        guard RenderDebug.isEnabled else { return }
        func f(_ v: CGFloat?) -> String { v.map { String(format: "%.0f", Double($0)) } ?? "—" }
        if planless { RenderDiagnostics.setZoomTiles("none (paper only)"); return }
        guard let tileScale else { RenderDiagnostics.setZoomTiles(""); return }
        let ready = viewTileIDs.filter(readyTiles.contains).count
        RenderDiagnostics.setZoomTiles("s\(f(tileScale)) \(ready)/\(viewTileIDs.count) ok \(f(completeScale))"
            + " fb \(f(fallbackScale)) fail \(failedTiles.count) late \(lateTiles.count)")
    }
}
