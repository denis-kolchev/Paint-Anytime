import Foundation
import os
import UIKit
import WatchConnectivity

@MainActor
final class WatchDrawingReceiver: NSObject, WatchDrawingReceiving, WCSessionDelegate {
    nonisolated private let store: any IncomingDrawingStoring
    private var onReceive: (@MainActor (Result<Void, Error>) -> Void)?
    private var onReceivingChange: (@MainActor (Bool) -> Void)?
    /// Received drawings are parsed and written here, one at a time and in arrival order,
    /// so the WatchConnectivity queue only moves files and stays free for the next one.
    nonisolated private let processing = DispatchQueue(label: "PaintAnytime.watchDrawingProcessing",
                                                       qos: .userInitiated)
    /// Staged drawings not yet in the gallery; the gallery shows that it is receiving.
    nonisolated private let stagedCount = OSAllocatedUnfairLock(initialState: 0)
    private var sending = IncomingDrawingsState()
    private var onSendingChange: (@MainActor (IncomingDrawingsState) -> Void)?
    private var progressPolling: Task<Void, Never>?

    init(store: any IncomingDrawingStoring) {
        self.store = store
        super.init()
    }

    func start(onReceive: @escaping @MainActor (Result<Void, Error>) -> Void) {
        self.onReceive = onReceive
        // Drawings staged before the app quit go first, ahead of anything new.
        if let gallery = store as? IncomingDrawingStore {
            do {
                for staged in try gallery.stagedFiles() { process(staged, in: gallery) }
            } catch { onReceive(.failure(error)) }
        }
        guard WCSession.isSupported() else { return }
        let session = WCSession.default
        session.delegate = self
        session.activate()
    }

    func observeReceiving(_ onChange: @escaping @MainActor (Bool) -> Void) {
        onReceivingChange = onChange
        onChange(stagedCount.withLock { $0 } > 0)
    }

    func observeSending(_ onChange: @escaping @MainActor (IncomingDrawingsState) -> Void) {
        onSendingChange = onChange
        onChange(sending)
    }

    /// The watch's list of drawings it is sending. A watch app without it sends no key.
    private func receiveSending(_ context: [String: Any]) {
        guard let names = context[DrawingSendProtocol.sendingKey] as? [String] else { return }
        let stamp = context[DrawingSendProtocol.stampKey] as? Double ?? 0
        let isFresh = Date().timeIntervalSince1970 - stamp < DrawingSendProtocol.staleAfter
        var state = sending
        state.names = isFresh ? names.filter(Self.isGalleryImageName) : []
        state.previews = (context[DrawingSendProtocol.previewsKey] as? [String: Data] ?? [:])
            .filter { state.names.contains($0.key) }
        state.progress = state.progress.filter { state.names.contains($0.key) }
        updateSending(state)
    }

    /// The watch's reply to a progress request: its current list and how far each has got.
    private func receiveProgress(names: [String]?, progress: [String: Double]?) {
        var state = sending
        if let names {
            state.names = names.filter(Self.isGalleryImageName)
            state.previews = state.previews.filter { state.names.contains($0.key) }
        }
        if let progress { state.progress = progress.filter { state.names.contains($0.key) } }
        else { state.progress = state.progress.filter { state.names.contains($0.key) } }
        updateSending(state)
    }

    /// The drawing's image is in the gallery: the watch sends it last, so nothing of it is left.
    private func arrived(_ imageName: String) {
        guard sending.names.contains(imageName) else { return }
        var state = sending
        state.names.removeAll { $0 == imageName }
        state.previews[imageName] = nil
        state.progress[imageName] = nil
        updateSending(state)
    }

    private func updateSending(_ state: IncomingDrawingsState) {
        guard state != sending else { return }
        sending = state
        onSendingChange?(state)
        pollProgressIfNeeded()
    }

    /// Asks the watch twice a second while drawings are coming and the app is in front. The
    /// watch app must be reachable; otherwise the gallery shows them as waiting.
    private func pollProgressIfNeeded() {
        guard !sending.isEmpty, progressPolling == nil else { return }
        progressPolling = Task { [weak self] in
            while !Task.isCancelled {
                guard let self, !self.sending.isEmpty else { break }
                let session = WCSession.default
                if session.activationState == .activated, session.isReachable,
                   UIApplication.shared.applicationState == .active {
                    session.sendMessage([DrawingSendProtocol.progressRequestKey: true], replyHandler: { [weak self] reply in
                        let names = reply[DrawingSendProtocol.sendingKey] as? [String]
                        let progress = reply[DrawingSendProtocol.progressKey] as? [String: Double]
                        Task { @MainActor in self?.receiveProgress(names: names, progress: progress) }
                    }, errorHandler: nil)
                }
                try? await Task.sleep(for: .milliseconds(500))
            }
            self?.progressPolling = nil
        }
    }

    nonisolated private static func isGalleryImageName(_ name: String) -> Bool {
        URL(fileURLWithPath: name).lastPathComponent == name && name.lowercased().hasSuffix(".png")
    }

    nonisolated private func process(_ staged: URL, in gallery: IncomingDrawingStore) {
        let first = stagedCount.withLock { count -> Bool in
            count += 1
            return count == 1
        }
        if first { Task { @MainActor in reportReceiving() } }
        processing.async { [self] in
            let result = Result { try autoreleasepool { try gallery.receiveStaged(staged) } }
            stagedCount.withLock { $0 -= 1 }
            let name = staged.lastPathComponent
            Task { @MainActor in
                onReceive?(result)
                if case .success = result, Self.isGalleryImageName(name) { arrived(name) }
                reportReceiving()
            }
        }
    }

    /// Reads the live count, so reports that arrive out of order still end correct.
    private func reportReceiving() {
        onReceivingChange?(stagedCount.withLock { $0 } > 0)
    }

    func requestSync() {
        let session = WCSession.default
        guard session.activationState == .activated else { return }
        do {
            let names = try store.pendingImages().flatMap { image -> [String] in
                let project = image.deletingPathExtension().appendingPathExtension(PaintProject.fileExtension)
                return [image.lastPathComponent] + (FileManager.default.fileExists(atPath: project.path) ? [project.lastPathComponent] : [])
            }
            let deleted = try (store as? IncomingDrawingStore)?.deletedNames() ?? []
            try session.updateApplicationContext(["galleryRequest": UUID().uuidString, "knownDrawings": names,
                                                  GalleryDeletionStore.contextKey: deleted])
            PhotoOriginalStore().prune(galleryImages: try store.pendingImages(), deleted: deleted)
        } catch { onReceive?(.failure(error)) }
    }

    nonisolated func session(_ session: WCSession, activationDidCompleteWith activationState: WCSessionActivationState, error: Error?) {
        Task { @MainActor in
            if let error { onReceive?(.failure(error)) }
            else {
                receiveLanguage(session.receivedApplicationContext)
                receiveDeletions(session.receivedApplicationContext)
                receiveFavorites(session.receivedApplicationContext)
                receiveSending(session.receivedApplicationContext)
                requestSync()
                // Once per launch, in case the watch app was reinstalled meanwhile.
                PhoneSketchAssist.shared.publishAvailability(force: true)
            }
        }
    }
    /// Adopts the language chosen on the watch and passes it on to the iPad through iCloud.
    private func receiveLanguage(_ context: [String: Any]) {
        guard let code = context[AppLanguage.contextKey] as? String else { return }
        LanguageCloudSync.shared.receiveFromWatch(code)
    }

    private func receiveDeletions(_ context: [String: Any]) {
        guard let names = context[GalleryDeletionStore.contextKey] as? [String],
              let gallery = store as? IncomingDrawingStore else { return }
        do {
            try gallery.applyDeletions(names)
            PhotoOriginalStore().prune(galleryImages: try gallery.pendingImages(), deleted: try gallery.deletedNames())
            onReceive?(.success(()))
        } catch { onReceive?(.failure(error)) }
    }

    /// The watch keeps the favorites; a watch app without them sends no key.
    private func receiveFavorites(_ context: [String: Any]) {
        guard let names = context[GalleryWidgetStore.favoritesContextKey] as? [String],
              let gallery = store as? IncomingDrawingStore else { return }
        do {
            if try gallery.setFavoriteNames(Set(names)) { PhoneGalleryWidgets.refresh() }
        } catch { NSLog("Favorites were not kept: %@", error.localizedDescription) }
    }

    nonisolated func session(_ session: WCSession, didReceiveApplicationContext applicationContext: [String: Any]) {
        Task { @MainActor in
            receiveLanguage(applicationContext)
            receiveDeletions(applicationContext)
            receiveFavorites(applicationContext)
            receiveSending(applicationContext)
        }
    }

    nonisolated func sessionDidBecomeInactive(_ session: WCSession) {}
    nonisolated func sessionDidDeactivate(_ session: WCSession) { session.activate() }

    nonisolated func session(_ session: WCSession, didFinish fileTransfer: WCSessionFileTransfer, error: Error?) {
        if fileTransfer.file.metadata?[DrawingScript.transferKey] as? Bool == true {
            try? FileManager.default.removeItem(at: fileTransfer.file.fileURL)
        }
        if fileTransfer.file.metadata?[SketchAssistProtocol.kindKey] as? String == SketchAssistProtocol.resultKind {
            try? FileManager.default.removeItem(at: fileTransfer.file.fileURL)
            return
        }
        if fileTransfer.file.metadata?[PhotoImportProtocol.kindKey] as? String == PhotoImportProtocol.kind {
            // Still report a failed photo transfer below.
            try? FileManager.default.removeItem(at: fileTransfer.file.fileURL)
        }
        guard let error else { return }
        Task { @MainActor in onReceive?(.failure(error)) }
    }

    nonisolated func session(_ session: WCSession, didReceiveMessage message: [String: Any]) {
        receiveSketchAssistCancel(message)
    }

    /// The user tapped ✕ on the watch; true when `info` was that request.
    @discardableResult
    nonisolated private func receiveSketchAssistCancel(_ info: [String: Any]) -> Bool {
        guard let requestID = info[SketchAssistProtocol.cancelKey] as? String else { return false }
        Task { @MainActor in PhoneSketchAssist.shared.cancelFromWatch(requestID: requestID) }
        return true
    }

    nonisolated func session(_ session: WCSession, didReceiveUserInfo userInfo: [String: Any]) {
        if receiveSketchAssistCancel(userInfo) { return }
        guard let message = userInfo["projectImportError"] as? String else { return }
        let error = NSError(domain: "PaintAnytime.ProjectImport", code: 1,
                            userInfo: [NSLocalizedDescriptionKey: message])
        Task { @MainActor in onReceive?(.failure(error)) }
    }

    nonisolated func session(_ session: WCSession, didReceive file: WCSessionFile) {
        // Capture the file synchronously: the system deletes it after this delegate call returns.
        if file.metadata?[SketchAssistProtocol.kindKey] as? String == SketchAssistProtocol.requestKind {
            let requestID = file.metadata?[SketchAssistProtocol.requestIDKey] as? String ?? ""
            let maximumPixels = file.metadata?[SketchAssistProtocol.maximumPixelsKey] as? Int ?? 512
            let imageData = (try? Data(contentsOf: file.fileURL)) ?? Data()
            Task { @MainActor in
                PhoneSketchAssist.shared.handle(imageData: imageData, requestID: requestID, maximumPixels: maximumPixels)
            }
            return
        }
        if file.metadata?[PhotoImportProtocol.kindKey] as? String == PhotoImportProtocol.overlayKind {
            let metadata = file.metadata ?? [:]
            let stem = metadata[PhotoImportProtocol.overlayForKey] as? String ?? ""
            do {
                // A deleted drawing must not keep its photo; prune removes the rest.
                let deleted = try (store as? IncomingDrawingStore)?.deletedNames() ?? []
                guard !deleted.contains(stem + ".png") else { return }
                try PhotoOriginalStore().receiveOverlay(file.fileURL, metadata: metadata)
            } catch {
                // Saving and sharing then use the watch's image of this drawing.
                NSLog("Photo overlay was not kept: %@", error.localizedDescription)
            }
            return
        }
        if let gallery = store as? IncomingDrawingStore, let name = file.metadata?["drawingName"] as? String {
            // Only a move here; parsing a large project takes seconds and runs on `processing`.
            do { process(try gallery.stage(file.fileURL, name: name), in: gallery) }
            catch { Task { @MainActor in onReceive?(.failure(error)) } }
            return
        }
        let result = Result { try store.receive(file.fileURL) }
        Task { @MainActor in onReceive?(result) }
    }
}

extension WatchPhotoInbox {
    static let shared: WatchPhotoInbox = {
        let store = IncomingDrawingStore()
        return WatchPhotoInbox(store: store, writer: PhotoLibraryWriter(),
                               receiver: WatchDrawingReceiver(store: store),
                               imageOutput: { try PhotoOriginalStore().outputImage(for: $0) },
                               onRefresh: {
                                   PhoneGalleryWidgets.refresh()
                                   // Queues uploads and tombstones for whatever changed.
                                   CloudGallerySync.shared.reconcile()
                               })
    }()
}
