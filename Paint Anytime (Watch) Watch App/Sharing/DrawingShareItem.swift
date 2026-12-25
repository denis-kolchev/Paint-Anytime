import CoreTransferable
import Foundation
import UniformTypeIdentifiers

/// A single representation for both the shared drawing and its preview.
/// The watchOS 10 crash report shows concurrent registration crashing in
/// CoreTransferable's tuple-description cache. Avoid the built-in URL/Image
/// representations here, which can expand into tuples during ShareLink setup.
nonisolated struct DrawingShareItem: Transferable, Sendable {
    let url: URL
    /// The user's name for the drawing; the shared file carries it.
    var title: String? = nil

    static var transferRepresentation: some TransferRepresentation {
        FileRepresentation(exportedContentType: .png) { item in
            SentTransferredFile(item.namedFile() ?? item.url)
        }
    }

    /// A link to the image named after the drawing, or nil when it has no name or cannot be linked.
    private func namedFile() -> URL? {
        guard let title else { return nil }
        var name = title.components(separatedBy: CharacterSet(charactersIn: "/:\\").union(.controlCharacters).union(.newlines))
            .joined(separator: "-")
            .trimmingCharacters(in: CharacterSet(charactersIn: ".").union(.whitespaces))
        // File names are limited to 255 bytes, not characters.
        while name.utf8.count > 200 { name.removeLast() }
        guard !name.isEmpty else { return nil }
        // One folder per drawing: two drawings may share a name.
        let folder = FileManager.default.temporaryDirectory
            .appendingPathComponent("NamedDrawings", isDirectory: true)
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        let link = folder.appendingPathComponent(name).appendingPathExtension("png")
        do {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            try FileManager.default.linkItem(at: url, to: link)
            return link
        } catch { return nil }
    }
}
