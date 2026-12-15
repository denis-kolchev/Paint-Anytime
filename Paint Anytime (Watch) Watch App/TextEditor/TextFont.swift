import CoreText
import Foundation
import UIKit

/// The fonts of the text editor, the same for every language. Letters a font lacks are drawn
/// by the system font.
enum TextFont {
    static let systemID = "SF Compact"

    /// The names shown in the editor, which are also saved with the text: everyday fonts first,
    /// then handwriting, then artistic ones.
    static let all = [
        systemID, "DIN Alternate", "SF Compact Rounded", "Montserrat", "Oswald",
        "Times New Roman", "Courier New",
        "Comic Relief", "Marck Script", "Pacifico", "Great Vibes", "Amatic SC",
        "Handjet"
    ]

    /// The fonts in the `Fonts` folder, whose files are named as the fonts without spaces.
    private static let bundled: [String: CTFontDescriptor] = all.reduce(into: [:]) { result, id in
        guard let url = Bundle.main.url(forResource: id.replacingOccurrences(of: " ", with: ""), withExtension: "ttf"),
              let faces = CTFontManagerCreateFontDescriptorsFromURL(url as CFURL) as? [CTFontDescriptor] else { return }
        // A variable font lists its thinnest face first.
        result[id] = faces.first {
            CTFontDescriptorCopyAttribute($0, kCTFontStyleNameAttribute) as? String == "Regular"
        } ?? faces.first
    }

    static func font(_ id: String, size: CGFloat) -> CTFont {
        if let descriptor = bundled[id] { return CTFontCreateWithFontDescriptor(descriptor, size, nil) }
        return switch id {
        case "DIN Alternate": CTFontCreateWithName("DINAlternate-Bold" as CFString, size, nil)
        case "Times New Roman": CTFontCreateWithName("TimesNewRomanPSMT" as CFString, size, nil)
        case "Courier New": CTFontCreateWithName("CourierNewPSMT" as CFString, size, nil)
        // Heavy, as its regular weight looks almost like SF Compact.
        case "SF Compact Rounded": system(.rounded, weight: .heavy, size: size)
        default: system(.default, size: size)
        }
    }

    private static func system(_ design: UIFontDescriptor.SystemDesign, weight: UIFont.Weight = .regular,
                               size: CGFloat) -> CTFont {
        let descriptor = UIFont.systemFont(ofSize: size, weight: weight).fontDescriptor
        return UIFont(descriptor: descriptor.withDesign(design) ?? descriptor, size: size) as CTFont
    }
}
