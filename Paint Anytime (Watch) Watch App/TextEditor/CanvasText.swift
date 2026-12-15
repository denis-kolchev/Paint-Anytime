import CoreGraphics
import CoreText
import Foundation

/// The text typed in the text editor and how it looks.
struct CanvasText: Codable, Equatable {
    enum Alignment: String, Codable, CaseIterable {
        case left, center, right

        var title: String {
            switch self {
            case .left: L10n.text("Left")
            case .center: L10n.text("Center")
            case .right: L10n.text("Right")
            }
        }

        var symbol: String {
            switch self {
            case .left: "text.alignleft"
            case .center: "text.aligncenter"
            case .right: "text.alignright"
            }
        }
    }

    static let sizeRange = 8.0...200.0
    static let outlineRange = 0.0...20.0

    var text = ""
    /// One of `TextFont.all`.
    var font = TextFont.systemID
    var color = SIMD4<Float>(0, 0, 0, 1)
    var alignment = Alignment.center
    /// How far the outline reaches outside the letters, in points.
    var outline = 0.0
    var outlineColor = SIMD4<Float>(1, 1, 1, 1)
    /// Font size in points.
    var size = 40.0

    private static let storageKey = "watch.textEditor.v1"

    static func saved() -> CanvasText {
        UserDefaults.standard.data(forKey: storageKey)
            .flatMap { try? JSONDecoder().decode(CanvasText.self, from: $0) } ?? CanvasText()
    }

    func save() {
        if let data = try? JSONEncoder().encode(self) {
            UserDefaults.standard.set(data, forKey: Self.storageKey)
        }
    }

    /// Room around the letters, in screen points, so the preview's rounded corners never cut them.
    private static let margin: CGFloat = 6

    /// The text broken only at its typed line breaks, each line placed by its own metrics.
    private struct Layout {
        var lines: [(fill: CTLine, stroke: CTLine?, origin: CGPoint)]
        /// Everything drawn, the lines' full height and the letters' outlines included, with the
        /// y axis pointing up.
        var bounds: CGRect
    }

    private func layout() -> Layout {
        let font = TextFont.font(self.font, size: size)
        let paragraphs = text.split(omittingEmptySubsequences: false, whereSeparator: \.isNewline).map(String.init)
        let measured = paragraphs.map { paragraph in
            let fill = CTLineCreateWithAttributedString(attributed(paragraph, outlined: false))
            var ascent: CGFloat = 0, descent: CGFloat = 0, leading: CGFloat = 0
            let width = CGFloat(CTLineGetTypographicBounds(fill, &ascent, &descent, &leading))
                - CGFloat(CTLineGetTrailingWhitespaceWidth(fill))
            if paragraph.isEmpty {
                ascent = CTFontGetAscent(font)
                descent = CTFontGetDescent(font)
                leading = CTFontGetLeading(font)
            }
            return (fill: fill, paragraph: paragraph, width: max(0, width), ascent: ascent, descent: descent + leading)
        }
        let width = measured.map(\.width).max() ?? 0
        var lines: [(fill: CTLine, stroke: CTLine?, origin: CGPoint)] = []
        var ink = CGRect.null
        var baseline: CGFloat = 0
        for line in measured {
            baseline -= line.ascent
            let x: CGFloat = switch alignment {
            case .left: 0
            case .center: (width - line.width) / 2
            case .right: width - line.width
            }
            let origin = CGPoint(x: x, y: baseline)
            // Script letters often reach past the line's metrics.
            let glyphs = CTLineGetBoundsWithOptions(line.fill, .useGlyphPathBounds)
            if !glyphs.isEmpty { ink = ink.union(glyphs.offsetBy(dx: x, dy: baseline)) }
            let stroke = outline > 0 ? CTLineCreateWithAttributedString(attributed(line.paragraph, outlined: true)) : nil
            lines.append((line.fill, stroke, origin))
            baseline -= line.descent
        }
        let metrics = CGRect(x: 0, y: baseline, width: width, height: -baseline)
        // Half of the outline's stroke lies outside the letters.
        let outlined = ink.isNull ? metrics : metrics.union(ink.insetBy(dx: -outline, dy: -outline))
        return Layout(lines: lines, bounds: outlined)
    }

    /// Draws the text centered in `canvas`, in a context whose origin is the top-left corner.
    /// Text larger than `canvas` is shrunk to fit it whole, so enlarging it further keeps it as
    /// large on screen. Core Text takes letters missing from the font from other fonts.
    func draw(in context: CGContext, canvas: CGSize) {
        guard !text.isEmpty else { return }
        draw(layout(), in: context, canvas: canvas)
    }

    private func draw(_ layout: Layout, in context: CGContext, canvas: CGSize) {
        let box = layout.bounds
        let scale = min(1, (canvas.width - 2 * Self.margin) / box.width, (canvas.height - 2 * Self.margin) / box.height)
        guard scale.isFinite, scale > 0 else { return }

        context.saveGState()
        defer { context.restoreGState() }
        context.textMatrix = .identity
        // The bottom-left corner of the drawing, with the y axis pointing up as Core Text expects.
        context.translateBy(x: (canvas.width - box.width * scale) / 2, y: (canvas.height + box.height * scale) / 2)
        context.scaleBy(x: scale, y: -scale)
        context.translateBy(x: -box.minX, y: -box.minY)
        if outline > 0 {
            // Below the letters, so only the half of the stroke outside them shows.
            context.setLineJoin(.round)
            for line in layout.lines {
                guard let stroke = line.stroke else { continue }
                context.textPosition = line.origin
                CTLineDraw(stroke, context)
            }
        }
        for line in layout.lines {
            context.textPosition = line.origin
            CTLineDraw(line.fill, context)
        }
    }

    /// The text as one object centered in `area`, as large on screen as its size, but never
    /// larger than `area`. `zoomScale` is the number of screen points per canvas point.
    func object(in area: CGRect, zoomScale: CGFloat, displayScale: CGFloat) -> Stroke? {
        guard !text.isEmpty else { return nil }
        let layout = layout()
        // Hugs the text, so the selection frame does too.
        let box = CGSize(width: layout.bounds.width + 2 * Self.margin, height: layout.bounds.height + 2 * Self.margin)
        // Canvas points per point of the text.
        let fit = min(1 / zoomScale, area.width / box.width, area.height / box.height)
        // Twice the screen's pixels, so the text can be enlarged afterwards.
        let pixelScale = fit * zoomScale * displayScale * 2
        guard pixelScale.isFinite, pixelScale > 0,
              let space = CGColorSpace(name: CGColorSpace.sRGB),
              let context = CGContext(data: nil, width: max(1, Int(ceil(box.width * pixelScale))),
                                      height: max(1, Int(ceil(box.height * pixelScale))),
                                      bitsPerComponent: 8, bytesPerRow: 0, space: space,
                                      bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return nil }
        // `draw` expects the origin at the top.
        context.translateBy(x: 0, y: CGFloat(context.height))
        context.scaleBy(x: CGFloat(context.width) / box.width, y: -CGFloat(context.height) / box.height)
        draw(layout, in: context, canvas: box)
        guard let image = context.makeImage(), let png = WatchPhotoImport.png(image) else { return nil }
        let size = CGSize(width: box.width * fit, height: box.height * fit)
        return WatchSketchAssist.rasterStroke(png: png, imageSize: size, in: CGRect(
            x: area.midX - size.width / 2, y: area.midY - size.height / 2, width: size.width, height: size.height))
    }

    private func attributed(_ string: String, outlined: Bool) -> CFAttributedString {
        var attributes: [CFString: Any] = [
            kCTFontAttributeName: TextFont.font(font, size: size),
            kCTForegroundColorAttributeName: Self.cgColor(color)
        ]
        if outlined {
            attributes[kCTStrokeColorAttributeName] = Self.cgColor(outlineColor)
            // A percentage of the font size; a positive value draws the stroke alone.
            attributes[kCTStrokeWidthAttributeName] = 2 * outline / size * 100
        }
        return CFAttributedStringCreate(nil, string as CFString, attributes as CFDictionary)
    }

    private static func cgColor(_ rgba: SIMD4<Float>) -> CGColor {
        CGColor(srgbRed: CGFloat(rgba.x), green: CGFloat(rgba.y), blue: CGFloat(rgba.z), alpha: CGFloat(rgba.w))
    }
}
