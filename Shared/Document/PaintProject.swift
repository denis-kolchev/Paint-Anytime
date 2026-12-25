import Foundation
import ImageIO

/// Portable, versioned JSON envelope. Document JSON is embedded verbatim so the
/// phone can preserve drawing features without needing the watch renderer.
nonisolated struct PaintProject: Codable {
    static let fileExtension = "paintanytime"
    static let typeIdentifier = "com.deniskolchev.paintanytime.project"
    static let maximumBytes = 64 * 1024 * 1024
    let format: String
    let version: Int
    let document: Data
    let preview: Data
    /// 2: documents may store shared erasers once (`erasers` + `erasureRefs`).
    /// Version 1 readers would silently drop those erasers, so they must refuse.
    static let currentVersion = 2
    static let supportedVersions = 1...currentVersion

    /// - Parameter restoresCanvasSize: false for a document known to store its canvas size
    ///   (just encoded by this app): checking parses the whole JSON, tens of MB for a large drawing.
    init(document: Data, preview: Data, restoresCanvasSize: Bool = true) {
        format = "Paint Anytime Project"
        version = Self.currentVersion
        self.document = restoresCanvasSize ? Self.restoringCanvasSize(in: document, preview: preview) : document
        self.preview = preview
    }

    static func read(_ url: URL) throws -> Self {
        let size = try url.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? 0
        guard size <= maximumBytes else { throw ProjectError.tooLarge }
        return try decode(Data(contentsOf: url))
    }

    static func decode(_ data: Data) throws -> Self {
        guard data.count <= maximumBytes else { throw ProjectError.tooLarge }
        let project = try JSONDecoder().decode(Self.self, from: data)
        guard project.format == "Paint Anytime Project", Self.supportedVersions.contains(project.version) else { throw ProjectError.unsupported }
        guard project.preview.starts(with: [137, 80, 78, 71, 13, 10, 26, 10]) else { throw ProjectError.invalid }
        let restored = Self(document: project.document, preview: project.preview)
        // The document must open as the apps open it: a file accepted here but refused by the
        // document decoder sat in the iPhone inbox and failed on the watch (found by
        // Tests/fuzz-project.sh). One decode replaces the earlier `layers` check's parse; the
        // pool frees it here: a large drawing is tens of MB, and several parses held at once
        // crashed the watch on memory.
        do {
            _ = try autoreleasepool { try JSONDecoder().decode(LayeredDocument.self, from: restored.document) }
        } catch {
            throw ProjectError.invalid
        }
        return restored
    }

    /// A document with a `layers` list, as every project stores; the decoder alone also
    /// accepts the older `strokes`-only form, which no project used.
    nonisolated private struct LayeredDocument: Decodable {
        private enum Key: String, CodingKey { case layers }

        init(from decoder: Decoder) throws {
            let values = try decoder.container(keyedBy: Key.self)
            guard values.contains(.layers), try !values.decodeNil(forKey: .layers) else {
                throw DecodingError.keyNotFound(Key.layers, .init(codingPath: [], debugDescription: "No layers"))
            }
            _ = try CanvasDocument(from: decoder)
        }
    }

    /// - Parameter validating: false for a project built from a document this app just
    ///   encoded; reading it back parses the whole document twice more.
    func write(to url: URL, validating: Bool = true) throws {
        // `init` already restored the canvas size and set the current format and version.
        // Written to a temporary file, checked there, then moved in place: as `.atomic` did.
        let fileManager = FileManager.default
        let pendingFolder = try fileManager.url(for: .itemReplacementDirectory, in: .userDomainMask,
                                                appropriateFor: url, create: true)
        defer { try? fileManager.removeItem(at: pendingFolder) }
        let pending = pendingFolder.appendingPathComponent(url.lastPathComponent)
        try writeEncoded(to: pending)
        if validating { _ = try Self.read(pending) }
        if fileManager.fileExists(atPath: url.path) {
            _ = try fileManager.replaceItemAt(url, withItemAt: pending)
        } else {
            try fileManager.moveItem(at: pending, to: url)
        }
    }

    /// The JSON `JSONEncoder().encode(self)` writes (same keys, standard Base64), streamed
    /// to the file. Encoding at once held the document's Base64 string and the whole output
    /// besides the document: ~47 MB more for a 17.5 MB document, on the watch right after
    /// a save. Here: one 192 KB slice at a time. Writers escape `/` in strings or not;
    /// readers take either.
    private func writeEncoded(to url: URL) throws {
        guard FileManager.default.createFile(atPath: url.path, contents: nil) else {
            throw CocoaError(.fileWriteUnknown, userInfo: [NSFilePathErrorKey: url.path])
        }
        let handle = try FileHandle(forWritingTo: url)
        defer { try? handle.close() }
        let encoder = JSONEncoder()
        func text(_ value: String) throws { try handle.write(contentsOf: Data(value.utf8)) }
        func base64(_ data: Data) throws {
            // Whole 3-byte groups per slice, so the slices' Base64 joins without padding.
            let slice = 3 * 65_536
            var start = data.startIndex
            while start < data.endIndex {
                let end = data.index(start, offsetBy: slice, limitedBy: data.endIndex) ?? data.endIndex
                try autoreleasepool { try handle.write(contentsOf: data[start..<end].base64EncodedData()) }
                start = end
            }
        }
        try text(#"{"format":"#)
        try handle.write(contentsOf: encoder.encode(format))
        try text(#","version":"#)
        try handle.write(contentsOf: encoder.encode(version))
        try text(#","document":""#)
        try base64(document)
        try text(#"","preview":""#)
        try base64(preview)
        try text(#""}"#)
    }

    /// Legacy exports omitted the logical canvas size. Recover it from the
    /// original PNG metadata, never from the receiving device's screen or DPI.
    static func restoringCanvasSize(in document: Data, preview: Data) -> Data {
        // Frees the parsed tree on return rather than with the caller's pool; see `decode`.
        autoreleasepool { restoringCanvasSizeInPool(in: document, preview: preview) }
    }

    private static func restoringCanvasSizeInPool(in document: Data, preview: Data) -> Data {
        guard var object = try? JSONSerialization.jsonObject(with: document) as? [String: Any],
              // A damaged size, which the decoder drops, counts as missing: otherwise the first open
              // used the screen size and the reopened copy (saved without it) the preview's size.
              !isValidCanvasSize(object["canvasSize"]),
              let source = CGImageSourceCreateWithData(preview as CFData, nil),
              let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              let png = properties[kCGImagePropertyPNGDictionary] as? [CFString: Any],
              let description = png[kCGImagePropertyPNGDescription] as? String,
              let metadataData = description.data(using: .utf8),
              let metadata = try? JSONSerialization.jsonObject(with: metadataData) as? [String: Any],
              let width = metadata["canvasWidthPoints"] as? Double,
              let height = metadata["canvasHeightPoints"] as? Double,
              width.isFinite, height.isFinite,
              width > 0, height > 0, width <= 2048, height <= 2048 else { return document }
        object["canvasSize"] = [width, height]
        // JSONSerialization reads numbers beyond Double (1e309) as infinity, and writing
        // one back raises an Objective-C exception that ends the app. Such a document
        // cannot decode anyway; leave it to the decoder to refuse.
        guard JSONSerialization.isValidJSONObject(object) else { return document }
        return (try? JSONSerialization.data(withJSONObject: object, options: [.sortedKeys])) ?? document
    }

    /// The sizes `CanvasDocument` keeps when decoding; it drops any other number pair.
    private static func isValidCanvasSize(_ value: Any?) -> Bool {
        guard let size = value as? [Double], size.count == 2 else { return false }
        return size.allSatisfy { $0.isFinite && $0 > 0 && $0 <= 2048 }
    }

    enum ProjectError: LocalizedError {
        case unsupported, invalid, tooLarge
        var errorDescription: String? {
            switch self {
            case .unsupported: "This project requires a different version of Paint Anytime."
            case .invalid: "This is not a valid Paint Anytime project."
            case .tooLarge: "This project exceeds the 64 MB import limit."
            }
        }
    }
}

extension Notification.Name {
    static let paintProjectImported = Notification.Name("PaintAnytimeProjectImported")
}
