import Foundation

protocol IncomingDrawingStoring: Sendable {
    nonisolated func receive(_ temporaryFile: URL) throws
    nonisolated func pendingImages() throws -> [URL]
    nonisolated func remove(_ image: URL) throws
}

/// Moves received files before WatchConnectivity invalidates its temporary URL.
struct IncomingDrawingStore: IncomingDrawingStoring {
    private static let fileLock = NSLock()
    private let folderOverride: URL?

    nonisolated init(folder: URL? = nil) { folderOverride = folder }

    nonisolated private func directory() throws -> URL {
        let folder: URL
        if let folderOverride { folder = folderOverride }
        else {
            folder = try FileManager.default.url(for: .documentDirectory, in: .userDomainMask,
                                                 appropriateFor: nil, create: true)
                .appendingPathComponent("IncomingWatchDrawings", isDirectory: true)
        }
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        return folder
    }

    /// The gallery folder; iCloud sync reads drawings from it to upload them.
    nonisolated func folder() throws -> URL { try directory() }

    nonisolated func receive(_ temporaryFile: URL) throws {
        try receive(temporaryFile, name: UUID().uuidString + ".png")
    }

    /// Parses and writes outside `fileLock`, which is held only to move the finished files
    /// in place: the main actor lists the gallery under the same lock, and a large project
    /// takes seconds to check. The project is checked once, by `read`.
    nonisolated func receive(_ temporaryFile: URL, name: String) throws {
        let safeName = try Self.validatedName(name)
        let folder = try directory()
        let destination = folder.appendingPathComponent(safeName)
        let image = destination.deletingPathExtension().appendingPathExtension("png")
        func isDeleted() throws -> Bool {
            try GalleryDeletionStore.names(in: folder).contains(image.lastPathComponent)
        }
        if try Self.locked(isDeleted) {
            try FileManager.default.removeItem(at: temporaryFile)
            return
        }
        let fileManager = FileManager.default
        if destination.pathExtension == PaintProject.fileExtension {
            let project = try PaintProject.read(temporaryFile)
            let pendingFolder = try fileManager.url(for: .itemReplacementDirectory, in: .userDomainMask,
                                                    appropriateFor: destination, create: true)
            defer { try? fileManager.removeItem(at: pendingFolder) }
            let pendingProject = pendingFolder.appendingPathComponent(safeName)
            let pendingImage = pendingFolder.appendingPathComponent(image.lastPathComponent)
            // `read` has just decoded this document; reading the copy back would parse it twice more.
            try project.write(to: pendingProject, validating: false)
            try project.preview.write(to: pendingImage)
            try Self.locked {
                // Deleted on the watch while this was being written.
                guard try !isDeleted() else { return }
                try Self.place(pendingProject, at: destination)
                try Self.place(pendingImage, at: image)
            }
        } else {
            let data = try Data(contentsOf: temporaryFile)
            try Self.locked {
                guard try !isDeleted() else { return }
                // The watch sends a drawing's project, then its PNG: the project's preview, the
                // same bytes. Leaving the file keeps its date, so the gallery need not reload it.
                if (try? fileManager.attributesOfItem(atPath: destination.path)[.size] as? Int) == data.count,
                   (try? Data(contentsOf: destination)) == data { return }
                try data.write(to: destination, options: .atomic)
            }
        }
        try fileManager.removeItem(at: temporaryFile)
    }

    // MARK: - Staging

    /// WatchConnectivity deletes a received file when its delegate call returns. The receiver
    /// moves it here at once and processes it later, off that queue; files left by a quit
    /// app are processed at the next launch, in the order they came.
    nonisolated private func stagingDirectory() throws -> URL {
        let folder: URL
        if let folderOverride {
            folder = folderOverride.deletingLastPathComponent()
                .appendingPathComponent(folderOverride.lastPathComponent + "-staging", isDirectory: true)
        } else {
            folder = try FileManager.default.url(for: .applicationSupportDirectory, in: .userDomainMask,
                                                 appropriateFor: nil, create: true)
                .appendingPathComponent("IncomingWatchDrawingsStaging", isDirectory: true)
        }
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        return folder
    }

    /// Moves a received file into its own staging folder, named so folders sort by arrival.
    nonisolated func stage(_ temporaryFile: URL, name: String) throws -> URL {
        let safeName = try Self.validatedName(name)
        let stamp = String(format: "%017.6f", Date().timeIntervalSince1970)
        let item = try stagingDirectory().appendingPathComponent(stamp + "-" + UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: item, withIntermediateDirectories: true)
        let staged = item.appendingPathComponent(safeName)
        try FileManager.default.moveItem(at: temporaryFile, to: staged)
        return staged
    }

    /// Files staged but not yet processed, oldest first.
    nonisolated func stagedFiles() throws -> [URL] {
        let fileManager = FileManager.default
        return try fileManager.contentsOfDirectory(at: stagingDirectory(), includingPropertiesForKeys: nil)
            .sorted { $0.lastPathComponent < $1.lastPathComponent }
            .flatMap { item -> [URL] in
                let files = (try? fileManager.contentsOfDirectory(at: item, includingPropertiesForKeys: nil)) ?? []
                if files.isEmpty { try? fileManager.removeItem(at: item) }
                return files
            }
    }

    /// Adds a staged file to the gallery. Its staging folder goes either way, so a file
    /// that cannot be read is not retried at every launch.
    nonisolated func receiveStaged(_ staged: URL) throws {
        defer { try? FileManager.default.removeItem(at: staged.deletingLastPathComponent()) }
        try receive(staged, name: staged.lastPathComponent)
    }

    nonisolated private static func validatedName(_ name: String) throws -> String {
        let safeName = URL(fileURLWithPath: name).lastPathComponent
        guard safeName == name, ["png", PaintProject.fileExtension].contains(URL(fileURLWithPath: safeName).pathExtension.lowercased()) else {
            throw CocoaError(.fileReadInvalidFileName)
        }
        return safeName
    }

    nonisolated private static func locked<T>(_ body: () throws -> T) rethrows -> T {
        fileLock.lock()
        defer { fileLock.unlock() }
        return try body()
    }

    nonisolated private static func place(_ file: URL, at destination: URL) throws {
        let fileManager = FileManager.default
        if fileManager.fileExists(atPath: destination.path) {
            _ = try fileManager.replaceItemAt(destination, withItemAt: file)
        } else {
            try fileManager.moveItem(at: file, to: destination)
        }
    }

    nonisolated func pendingImages() throws -> [URL] {
        Self.fileLock.lock()
        defer { Self.fileLock.unlock() }
        let deleted = try GalleryDeletionStore.names(in: directory())
        return try FileManager.default.contentsOfDirectory(at: directory(), includingPropertiesForKeys: nil)
            .filter { $0.pathExtension.lowercased() == "png" && !deleted.contains($0.lastPathComponent) }
            .sorted { $0.lastPathComponent < $1.lastPathComponent }
    }

    nonisolated func remove(_ image: URL) throws {
        guard image.deletingLastPathComponent().standardizedFileURL == (try directory()).standardizedFileURL else {
            throw CocoaError(.fileWriteNoPermission)
        }
        try applyDeletions([image.lastPathComponent])
    }
    nonisolated func deletedNames() throws -> [String] {
        Self.fileLock.lock()
        defer { Self.fileLock.unlock() }
        return try GalleryDeletionStore.names(in: directory()).sorted()
    }

    /// The watch's favorites as image filenames; the phone shows them in its widgets.
    nonisolated func favoriteNames() throws -> Set<String> {
        Self.fileLock.lock()
        defer { Self.fileLock.unlock() }
        let url = try directory().appendingPathComponent("favorites.json")
        guard FileManager.default.fileExists(atPath: url.path) else { return [] }
        return Set(try JSONDecoder().decode([String].self, from: Data(contentsOf: url)))
    }

    /// Replaces the favorites; returns false when they were already these.
    @discardableResult
    nonisolated func setFavoriteNames(_ names: Set<String>) throws -> Bool {
        guard try favoriteNames() != names else { return false }
        Self.fileLock.lock()
        defer { Self.fileLock.unlock() }
        let data = try JSONEncoder().encode(names.sorted())
        try data.write(to: directory().appendingPathComponent("favorites.json"), options: .atomic)
        return true
    }

    nonisolated func applyDeletions(_ names: [String]) throws {
        Self.fileLock.lock()
        defer { Self.fileLock.unlock() }
        let folder = try directory()
        try GalleryDeletionStore.merge(names, in: folder)
        for name in try GalleryDeletionStore.names(in: folder) {
            try GalleryDeletionStore.removeFiles(for: name, in: folder)
        }
    }

}
