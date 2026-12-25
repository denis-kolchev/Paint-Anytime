import Combine
import Foundation

/// Drawings on their way to the gallery, from the watch or iCloud, so it can show them as coming.
nonisolated struct IncomingDrawingsState: Equatable, Sendable {
    /// Gallery image names, in the order the watch sends them.
    var names: [String] = []
    /// Tiny PNG previews of the first few, by name.
    var previews: [String: Data] = [:]
    /// Fraction of each drawing's bytes sent; known only while the watch app is reachable.
    var progress: [String: Double] = [:]

    var isEmpty: Bool { names.isEmpty }

    /// The share of all listed drawings sent, or nil when the watch has not said.
    var fraction: Double? {
        guard !names.isEmpty, !progress.isEmpty else { return nil }
        return names.reduce(0) { $0 + (progress[$1] ?? 0) } / Double(names.count)
    }
}

@MainActor
protocol WatchDrawingReceiving {
    func start(onReceive: @escaping @MainActor (Result<Void, Error>) -> Void)
    func requestSync()
    /// Reports whether drawings from the watch are still being added to the gallery.
    func observeReceiving(_ onChange: @escaping @MainActor (Bool) -> Void)
    /// Reports what the watch is still sending.
    func observeSending(_ onChange: @escaping @MainActor (IncomingDrawingsState) -> Void)
}

extension WatchDrawingReceiving {
    func requestSync() {}
    func observeReceiving(_ onChange: @escaping @MainActor (Bool) -> Void) {}
    func observeSending(_ onChange: @escaping @MainActor (IncomingDrawingsState) -> Void) {}
}

@MainActor
final class WatchPhotoInbox: ObservableObject {
    @Published private(set) var images: [URL] = []
    /// False until the gallery is first listed, so an empty list then means "not read yet".
    @Published private(set) var hasLoaded = false
    /// Drawings from the watch are arriving and not all in the gallery yet.
    @Published private(set) var isReceiving = false
    /// Drawings the watch has queued and not finished sending.
    @Published private(set) var sending = IncomingDrawingsState()
    @Published private(set) var isSaving = false
    @Published private(set) var errorMessage: String?
    @Published private(set) var savedToPhotos = false
    @Published private(set) var photoPermissionRequiresSettings = false

    private var hasStarted = false
    private var receivingEnd: Task<Void, Never>?

    private let store: any IncomingDrawingStoring
    private let writer: any PhotoLibraryWriting
    private let receiver: any WatchDrawingReceiving
    /// The file to save for a gallery image; the app composes imported photos at their
    /// original resolution here. May take a while, so it runs off the main actor.
    private let imageOutput: @Sendable (URL) throws -> URL
    /// Runs after each gallery refresh; the app updates its Home Screen widgets here.
    private let onRefresh: @MainActor () -> Void

    init(store: any IncomingDrawingStoring, writer: any PhotoLibraryWriting,
         receiver: any WatchDrawingReceiving,
         imageOutput: @escaping @Sendable (URL) throws -> URL = { $0 },
         onRefresh: @escaping @MainActor () -> Void = {}) {
        self.store = store
        self.writer = writer
        self.receiver = receiver
        self.imageOutput = imageOutput
        self.onRefresh = onRefresh
    }

    func start() {
        guard !hasStarted else { return }
        hasStarted = true
        refresh()
        receiver.observeReceiving { [weak self] receiving in self?.receivingChanged(receiving) }
        receiver.observeSending { [weak self] sending in
            guard let self, self.sending != sending else { return }
            self.sending = sending
        }
        receiver.start { [weak self] result in
            switch result {
            case .success: self?.refresh()
            case .failure(let error): self?.errorMessage = error.localizedDescription
            }
        }
    }

    /// The watch sends drawings one after another, so the indicator waits a moment before
    /// hiding: the next file usually arrives within it.
    private func receivingChanged(_ receiving: Bool) {
        receivingEnd?.cancel()
        receivingEnd = nil
        if receiving {
            if !isReceiving { isReceiving = true }
            return
        }
        guard isReceiving else { return }
        receivingEnd = Task { [weak self] in
            try? await Task.sleep(for: .seconds(1.5))
            guard !Task.isCancelled, let self else { return }
            self.isReceiving = false
            self.receivingEnd = nil
        }
    }

    @discardableResult
    func delete(_ image: URL) -> Bool {
        do {
            if DebugGallerySamples.contains(image) {
                try DebugGallerySamples.remove(image)
                refresh()
                return true
            }
            try store.remove(image)
            refresh()
            receiver.requestSync()
            return true
        } catch {
            errorMessage = error.localizedDescription
            refresh()
            receiver.requestSync()
            return false
        }
    }

    func synchronize() { receiver.requestSync() }
    func clearError() {
        guard errorMessage != nil else { return }
        errorMessage = nil
    }
    func clearConfirmation() {
        guard savedToPhotos else { return }
        savedToPhotos = false
    }

    func refresh() {
        do {
            let received = try store.pendingImages()
            images = received.sorted { $0.lastPathComponent > $1.lastPathComponent }
            // Debug builds: the bundled tutorial drawings head the gallery, as on the watch.
            // Release builds get none.
            let samples = try DebugGallerySamples.images(includingTutorial: true)
            images = (received + samples).sorted(by: DebugGallerySamples.orderedBefore)
        }
        catch { errorMessage = error.localizedDescription }
        if !hasLoaded { hasLoaded = true }
        photoPermissionRequiresSettings = writer.permissionRequiresSettings
        onRefresh()
    }

    func saveToPhotos(_ image: URL) {
        let output = imageOutput
        save(make: { try await Task.detached(priority: .userInitiated) { try output(image) }.value },
             store: { [writer] in try await writer.save($0) })
    }

    /// Saves a timelapse the export sheet has already encoded: a video, or a GIF kept
    /// animated. Its temporary folder is removed once Photos has its copy.
    func saveTimelapseToPhotos(_ file: URL, isVideo: Bool) {
        save(make: { file },
             store: { [writer] file in
                 defer { try? FileManager.default.removeItem(at: file.deletingLastPathComponent()) }
                 if isVideo {
                     try await writer.saveVideo(file)
                 } else {
                     try await writer.saveAnimatedImage(file)
                 }
             })
    }

    private func save(make: @escaping () async throws -> URL, store: @escaping (URL) async throws -> Void) {
        guard !isSaving else { return }
        isSaving = true
        Task {
            defer { isSaving = false }
            if !writer.canSave { await writer.requestPermission() }
            photoPermissionRequiresSettings = writer.permissionRequiresSettings
            guard writer.canSave else {
                errorMessage = L10n.text("Allow access in Settings to save drawings to Photos.")
                return
            }
            do {
                let file = try await make()
                try await store(file)
                savedToPhotos = true
            } catch { errorMessage = error.localizedDescription }
        }
    }
}
