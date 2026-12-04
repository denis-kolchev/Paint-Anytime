import CoreText
import Foundation
import UIKit

/// A font installed on the watch.
nonisolated struct TextFont: Identifiable, Sendable {
    /// The family name, saved with the text.
    let id: String
    private let characters: CharacterSet

    static let systemID = "SF Compact"

    /// The system's own designs are hidden from the list of families.
    private static let systemDesigns = [systemID, "SF Compact Rounded", "New York", "SF Mono"]

    private static func systemDesign(_ id: String) -> UIFontDescriptor.SystemDesign? {
        switch id {
        case systemID: .default
        case "SF Compact Rounded": .rounded
        case "New York": .serif
        case "SF Mono": .monospaced
        default: nil
        }
    }

    private static let all: [TextFont] = {
        let families = (CTFontManagerCopyAvailableFontFamilyNames() as? [String] ?? [])
            .filter { !$0.hasPrefix(".") && !systemDesigns.contains($0) }
        return (systemDesigns + families).map { id in
            TextFont(id: id, characters: CTFontCopyCharacterSet(font(id, size: 16)) as CharacterSet)
        }
    }()

    /// Fonts that have at least one letter of `text`. Any other font would look the same as
    /// the system font, which draws the letters a font lacks.
    static func available(for text: String) -> [TextFont] {
        let letters = text.unicodeScalars.filter(\.properties.isAlphabetic)
        guard !letters.isEmpty else { return all }
        return all.filter { font in
            font.id == systemID || letters.contains { font.characters.contains($0) }
        }
    }

    static func font(_ id: String, size: CGFloat) -> CTFont {
        if let design = systemDesign(id) {
            let descriptor = UIFont.systemFont(ofSize: size).fontDescriptor
            return UIFont(descriptor: descriptor.withDesign(design) ?? descriptor, size: size) as CTFont
        }
        let descriptor = CTFontDescriptorCreateWithAttributes([kCTFontFamilyNameAttribute: id] as CFDictionary)
        return CTFontCreateWithFontDescriptor(descriptor, size, nil)
    }
}
