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

        var coreText: CTTextAlignment {
            switch self {
            case .left: .left
            case .center: .center
            case .right: .right
            }
        }
    }

    static let sizeRange = 8.0...200.0
    static let outlineRange = 0.0...20.0

    var text = ""
    /// A `TextFont` identifier.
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

    /// Draws the text wrapped to `canvas`, vertically centered, in a context whose origin is
    /// the top-left corner. Core Text takes letters missing from the font from other fonts.
    func draw(in context: CGContext, canvas: CGSize) {
        guard !text.isEmpty else { return }
        // Room for the outline of letters at the edges.
        let inset = CGFloat(6 + outline)
        let width = max(1, canvas.width - 2 * inset)
        let fill = CTFramesetterCreateWithAttributedString(attributed(outlined: false))
        let height = CTFramesetterSuggestFrameSizeWithConstraints(
            fill, CFRange(), nil, CGSize(width: width, height: .greatestFiniteMagnitude), nil).height
        // Text taller than the canvas keeps its beginning visible.
        let top = max(inset, (canvas.height - height) / 2)
        // Spare room below, so rounding never drops the last line.
        let spare = CGFloat(size)
        let frame = CGPath(rect: CGRect(x: inset, y: canvas.height - top - height - spare,
                                        width: width, height: height + spare), transform: nil)

        context.saveGState()
        defer { context.restoreGState() }
        context.textMatrix = .identity
        context.translateBy(x: 0, y: canvas.height)
        context.scaleBy(x: 1, y: -1)
        if outline > 0 {
            // Below the letters, so only the half of the stroke outside them shows.
            context.setLineJoin(.round)
            let stroke = CTFramesetterCreateWithAttributedString(attributed(outlined: true))
            CTFrameDraw(CTFramesetterCreateFrame(stroke, CFRange(), frame, nil), context)
        }
        CTFrameDraw(CTFramesetterCreateFrame(fill, CFRange(), frame, nil), context)
    }

    /// The text as one object centered in `area`, broken into the same lines and as large on
    /// screen as in an editor preview of `width`, but never larger than `area`.
    /// `zoomScale` is the number of screen points per canvas point.
    func object(previewWidth width: CGFloat, in area: CGRect, zoomScale: CGFloat, displayScale: CGFloat) -> Stroke? {
        let inset = CGFloat(6 + outline)
        let lineWidth = max(1, width - 2 * inset)
        let measured = CTFramesetterSuggestFrameSizeWithConstraints(
            CTFramesetterCreateWithAttributedString(attributed(outlined: false)), CFRange(), nil,
            CGSize(width: lineWidth, height: .greatestFiniteMagnitude), nil)
        // Trimmed to the longest line, so the selection frame hugs the text.
        let box = CGSize(width: min(lineWidth, ceil(measured.width) + 1) + 2 * inset,
                         height: ceil(measured.height) + 2 * inset)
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
        draw(in: context, canvas: box)
        guard let image = context.makeImage(), let png = WatchPhotoImport.png(image) else { return nil }
        let size = CGSize(width: box.width * fit, height: box.height * fit)
        return WatchSketchAssist.rasterStroke(png: png, imageSize: size, in: CGRect(
            x: area.midX - size.width / 2, y: area.midY - size.height / 2, width: size.width, height: size.height))
    }

    private func attributed(outlined: Bool) -> CFAttributedString {
        var alignment = alignment.coreText
        let paragraph = withUnsafePointer(to: &alignment) { pointer in
            var setting = CTParagraphStyleSetting(spec: .alignment, valueSize: MemoryLayout<CTTextAlignment>.size,
                                                  value: pointer)
            return CTParagraphStyleCreate(&setting, 1)
        }
        var attributes: [CFString: Any] = [
            kCTFontAttributeName: TextFont.font(font, size: size),
            kCTParagraphStyleAttributeName: paragraph,
            kCTForegroundColorAttributeName: Self.cgColor(color)
        ]
        if outlined {
            attributes[kCTStrokeColorAttributeName] = Self.cgColor(outlineColor)
            // A percentage of the font size; a positive value draws the stroke alone.
            attributes[kCTStrokeWidthAttributeName] = 2 * outline / size * 100
        }
        return CFAttributedStringCreate(nil, text as CFString, attributes as CFDictionary)
    }

    private static func cgColor(_ rgba: SIMD4<Float>) -> CGColor {
        CGColor(srgbRed: CGFloat(rgba.x), green: CGFloat(rgba.y), blue: CGFloat(rgba.z), alpha: CGFloat(rgba.w))
    }
}
