import Foundation
import os
import WatchConnectivity

final class WatchPhotoTransfer: NSObject, WCSessionDelegate {
    static let shared = WatchPhotoTransfer()

    private override init() { super.init() }

    /// Tiny previews of drawings being sent, by image name, for the iPhone to show before
    /// they arrive. Written on the transfer queue, read when the context is published.
    private nonisolated static let sendingPreviews = OSAllocatedUnfairLock(initialState: [String: Data]())

    func start() {
        guard WCSession.isSupported() else { return }
        let session = WCSession.default
        session.delegate = self
        session.activate()
    }

    /// Sends a gallery drawing and its project to the iPhone. Only the session checks
    /// run here: loading, re-encoding and writing the project held the main thread on
    /// every autosave, so the canvas stopped taking strokes mid-save.
    ///
    /// - Parameter savedDocument: The document just written for `imageURL`, with its canvas
    ///   size. The project then reuses the JSON on disk as it is, instead of loading,
    ///   migrating and re-encoding it: on a large drawing those were several full parses
    ///   of a multi-megabyte JSON, during an autosave that may run in the background.
    @MainActor
    func queue(_ imageURL: URL, replacingPending: Bool = false, savedDocument: CanvasDocument? = nil) -> Bool {
        guard WCSession.isSupported() else { return false }
        let session = WCSession.default
        guard session.activationState == .activated, session.isCompanionAppInstalled else { return false }
        // One at a time and in order, so a newer save still cancels an older one's
        // transfers; shared with widget refreshes so their memory peaks never add up.
        // WCSession is not Sendable: the queue reads the shared default session itself.
        let saved = SavedDocument(value: savedDocument)
        CanvasExportStore.backgroundQueue.async {
            autoreleasepool {
                Self.prepareTransfer(imageURL, replacingPending: replacingPending, savedDocument: saved.value)
            }
        }
        return true
    }

    /// A copy of the value-type document handed to the background queue; nothing else
    /// holds or mutates it. `CanvasDocument` is not `Sendable`.
    private nonisolated struct SavedDocument: @unchecked Sendable {
        let value: CanvasDocument?
    }

    private nonisolated static func prepareTransfer(_ imageURL: URL, replacingPending: Bool,
                                                    savedDocument: CanvasDocument?) {
        let session = WCSession.default
        // Checked here, just before writing: the drawing may have been deleted meanwhile.
        // A project written right after a deletion is removed by the next gallery cleanup.
        do {
            let deleted = try GalleryDeletionStore.names(in: CanvasExportStore.directory())
            guard !deleted.contains(imageURL.deletingPathExtension().appendingPathExtension("png").lastPathComponent),
                  FileManager.default.fileExists(atPath: imageURL.path) else { return }
        } catch { return }
        if replacingPending {
            let stem = imageURL.deletingPathExtension().lastPathComponent
            for transfer in session.outstandingFileTransfers {
                if transfer.file.metadata?[PhotoImportProtocol.overlayForKey] as? String == stem {
                    // Superseded by the overlay of this save; its file is temporary.
                    transfer.cancel()
                    try? FileManager.default.removeItem(at: transfer.file.fileURL)
                    continue
                }
                guard let name = transfer.file.metadata?["drawingName"] as? String,
                      URL(fileURLWithPath: name).deletingPathExtension().lastPathComponent == stem else { continue }
                transfer.cancel()
            }
        }
        guard replacingPending || !session.outstandingFileTransfers.contains(where: { $0.file.metadata?["drawingName"] as? String == imageURL.lastPathComponent }) else { return }
        var photoDocument: CanvasDocument?
        if imageURL.pathExtension == "png" {
            let projectURL = imageURL.deletingPathExtension().appendingPathExtension(PaintProject.fileExtension)
            do {
                MemoryHeadroom.log("transfer-start")
                defer { MemoryHeadroom.log("transfer-end") }
                if let savedDocument {
                    // Written by `CanvasExportStore.write` in the current format, canvas size
                    // included: the project takes these bytes as they are, unparsed.
                    photoDocument = savedDocument
                    let jsonURL = imageURL.deletingPathExtension().appendingPathExtension("json")
                    try autoreleasepool {
                        // Mapped: the file's pages, read as the project streams them, not a copy.
                        try PaintProject(document: Data(contentsOf: jsonURL, options: .mappedIfSafe),
                                         preview: Data(contentsOf: imageURL),
                                         restoresCanvasSize: false)
                            .write(to: projectURL, validating: false)
                    }
                } else {
                    // An older gallery drawing may need migrating. Each step in its own pool,
                    // so a large drawing's parsed JSON is freed before the next one parses it.
                    let document = try autoreleasepool { try CanvasExportStore.loadDocument(at: imageURL) }
                    photoDocument = document
                    try autoreleasepool {
                        try PaintProject(document: document.encodedJSON(), preview: Data(contentsOf: imageURL))
                            .write(to: projectURL)
                    }
                }
                if replacingPending || !session.outstandingFileTransfers.contains(where: { $0.file.fileURL == projectURL }) {
                    session.transferFile(projectURL, metadata: ["drawingName": projectURL.lastPathComponent])
                }
            } catch { NSLog("Project transfer preparation failed: %@", error.localizedDescription) }
        }
        session.transferFile(imageURL, metadata: ["drawingName": imageURL.lastPathComponent])
        let imageName = DrawingSendProtocol.imageName(forTransferName: imageURL.lastPathComponent)
        // Made anew each time: a re-saved drawing must not show its earlier look.
        let preview = DrawingSendProtocol.previewData(of: imageURL)
        sendingPreviews.withLock { $0[imageName] = preview }
        // The iPhone shows the drawing as coming before its first byte arrives.
        Task { @MainActor in WatchPhotoTransfer.shared.publishContext() }
        if let photoDocument {
            // Renders its overlay in the background itself; it reads the device scale.
            Task { @MainActor in
                WatchPhotoOverlay.send(document: photoDocument, imageURL: imageURL, session: .default)
            }
        }
    }

    /// Removes the projects no transfer still needs, including those earlier versions left
    /// behind. A project only carries a drawing to the iPhone: the gallery keeps the drawing
    /// as JSON and PNG, and `prepareTransfer` writes the project anew each time. Runs on the
    /// same queue, so never between writing a project and queuing its transfer.
    private nonisolated static func removeSentProjects() {
        CanvasExportStore.backgroundQueue.async {
            let pending = Set(WCSession.default.outstandingFileTransfers
                .compactMap { $0.file.metadata?["drawingName"] as? String })
            do {
                let files = try FileManager.default.contentsOfDirectory(at: CanvasExportStore.directory(),
                                                                        includingPropertiesForKeys: nil)
                for project in files where project.pathExtension == PaintProject.fileExtension
                    && !pending.contains(project.lastPathComponent) {
                    // Without its JSON, the project is the only editable copy.
                    let document = project.deletingPathExtension().appendingPathExtension("json")
                    guard FileManager.default.fileExists(atPath: document.path) else { continue }
                    try? FileManager.default.removeItem(at: project)
                }
            } catch { NSLog("Sent project cleanup failed: %@", error.localizedDescription) }
        }
    }

    func session(_ session: WCSession, activationDidCompleteWith activationState: WCSessionActivationState, error: Error?) {
        if activationState == .activated { synchronize(session.receivedApplicationContext) }
        if activationState == .activated && !session.isCompanionAppInstalled {
            Task { @MainActor in WatchSketchAssist.shared.updatePhoneAvailability(false) }
        }
    }

    func sessionCompanionAppInstalledDidChange(_ session: WCSession) {
        // A reinstalled iPhone app reports availability again when it launches.
        guard !session.isCompanionAppInstalled else { return }
        Task { @MainActor in WatchSketchAssist.shared.updatePhoneAvailability(false) }
    }

    func session(_ session: WCSession, didReceiveApplicationContext applicationContext: [String: Any]) {
        synchronize(applicationContext)
    }

    func session(_ session: WCSession, didReceive file: WCSessionFile) {
        if file.metadata?[DrawingScript.transferKey] as? Bool == true {
            // WCSession removes the incoming URL when this callback returns.
            let result = Result<Data, Error> {
                let script = try DrawingScript.read(file.fileURL)
                return try JSONEncoder().encode(script)
            }
            Task { @MainActor in DrawingScriptInbox.shared.receive(result) }
            return
        }
        if file.metadata?[SketchAssistProtocol.kindKey] as? String == SketchAssistProtocol.resultKind {
            // Read now: the system deletes the file after this delegate call returns.
            let imageData = try? Data(contentsOf: file.fileURL)
            let label = file.metadata?[SketchAssistProtocol.labelKey] as? String
            let requestID = file.metadata?[SketchAssistProtocol.requestIDKey] as? String ?? ""
            Task { @MainActor in
                WatchSketchAssist.shared.receive(imageData: imageData, label: label, requestID: requestID)
            }
            return
        }
        if file.metadata?[PhotoImportProtocol.kindKey] as? String == PhotoImportProtocol.kind {
            let imageData = try? Data(contentsOf: file.fileURL)
            let fitsWatch = file.metadata?[PhotoImportProtocol.fitsWatchKey] as? Bool ?? true
            let name = (file.metadata?[PhotoImportProtocol.nameKey] as? String)
                .flatMap { PhotoImportProtocol.isValidDrawingName($0) ? $0 : nil }
            let photoID = (file.metadata?[PhotoImportProtocol.photoIDKey] as? String)
                .flatMap(UUID.init(uuidString:)).flatMap { PhotoImportProtocol.isPhotoID($0) ? $0 : nil }
            Task { @MainActor in
                do {
                    guard let drawing = try WatchPhotoImport.save(imageData: imageData, fitsWatch: fitsWatch,
                                                                  name: name, photoID: photoID) else { return }
                    NotificationCenter.default.post(name: .paintProjectImported, object: nil)
                    // The phone holds only a preview; send the drawing with its project.
                    _ = WatchPhotoTransfer.shared.queue(drawing.url)
                } catch { session.transferUserInfo(["projectImportError": error.localizedDescription]) }
            }
            return
        }
        do {
            let project = try PaintProject.read(file.fileURL)
            var document = try JSONDecoder().decode(CanvasDocument.self, from: project.document)
            document.id = UUID() // Imported projects are independent copies.
            let imported = document
            Task { @MainActor in
                do {
                    _ = try CanvasExportStore.save(document: imported, imageData: project.preview,
                                                   name: "Imported_" + UUID().uuidString)
                    NotificationCenter.default.post(name: .paintProjectImported, object: nil)
                } catch { session.transferUserInfo(["projectImportError": error.localizedDescription]) }
            }
        } catch { session.transferUserInfo(["projectImportError": error.localizedDescription]) }
    }

    func session(_ session: WCSession, didReceiveMessage message: [String: Any]) {
        receiveSketchAssistStage(message)
    }

    /// The iPhone asks how far the drawings being sent have got while its gallery is in
    /// front; the reply also lists them, in case the application context lags behind.
    func session(_ session: WCSession, didReceiveMessage message: [String: Any],
                 replyHandler: @escaping ([String: Any]) -> Void) {
        if let data = message[DrawingLiveProtocol.key] as? Data {
            Task { @MainActor in
                let response = await DrawingLiveBridge.shared.receive(data)
                replyHandler([DrawingLiveProtocol.key: response])
            }
            return
        }
        guard message[DrawingSendProtocol.progressRequestKey] != nil else {
            receiveSketchAssistStage(message)
            replyHandler([:])
            return
        }
        var bytes: [String: (sent: Int64, total: Int64)] = [:]
        var names: [String] = []
        for transfer in session.outstandingFileTransfers {
            guard let name = transfer.file.metadata?["drawingName"] as? String else { continue }
            let imageName = DrawingSendProtocol.imageName(forTransferName: name)
            if bytes[imageName] == nil { names.append(imageName) }
            let progress = transfer.progress
            bytes[imageName, default: (0, 0)].sent += max(0, progress.completedUnitCount)
            bytes[imageName, default: (0, 0)].total += max(0, progress.totalUnitCount)
        }
        replyHandler([
            DrawingSendProtocol.sendingKey: names,
            DrawingSendProtocol.progressKey: bytes.mapValues { $0.total > 0 ? min(1, Double($0.sent) / Double($0.total)) : 0 }
        ])
    }

    /// True when `info` carried a sketch assist stage.
    @discardableResult
    private func receiveSketchAssistStage(_ info: [String: Any]) -> Bool {
        guard let raw = info[SketchAssistProtocol.stageKey] as? String,
              let stage = SketchAssistProtocol.Stage(rawValue: raw) else { return false }
        let requestID = info[SketchAssistProtocol.requestIDKey] as? String ?? ""
        Task { @MainActor in WatchSketchAssist.shared.receive(stage: stage, requestID: requestID) }
        return true
    }

    func session(_ session: WCSession, didReceiveUserInfo userInfo: [String: Any]) {
        if receiveSketchAssistStage(userInfo) { return }
        if let available = userInfo[SketchAssistProtocol.availabilityKey] as? Bool {
            Task { @MainActor in WatchSketchAssist.shared.updatePhoneAvailability(available) }
            return
        }
        guard let failure = userInfo[SketchAssistProtocol.failureKey] as? String else { return }
        let requestID = userInfo[SketchAssistProtocol.requestIDKey] as? String ?? ""
        let detail = userInfo[SketchAssistProtocol.detailKey] as? String
        Task { @MainActor in WatchSketchAssist.shared.receive(failure: failure, detail: detail, requestID: requestID) }
    }

    func session(_ session: WCSession, didFinish fileTransfer: WCSessionFileTransfer, error: Error?) {
        if fileTransfer.file.metadata?[PhotoImportProtocol.kindKey] as? String == PhotoImportProtocol.overlayKind {
            // A lost overlay only means the phone uses this save's watch image.
            try? FileManager.default.removeItem(at: fileTransfer.file.fileURL)
            return
        }
        if fileTransfer.file.metadata?["drawingName"] != nil {
            if error == nil { Self.removeSentProjects() }
            // The finished transfer may still be listed as outstanding during this call.
            let finished = fileTransfer.file.fileURL
            Task { @MainActor in WatchPhotoTransfer.shared.publishContext(excluding: finished) }
            return
        }
        guard fileTransfer.file.metadata?[SketchAssistProtocol.kindKey] as? String == SketchAssistProtocol.requestKind
        else { return }
        try? FileManager.default.removeItem(at: fileTransfer.file.fileURL)
        let requestID = fileTransfer.file.metadata?[SketchAssistProtocol.requestIDKey] as? String ?? ""
        guard error != nil else {
            Task { @MainActor in WatchSketchAssist.shared.receive(stage: .delivered, requestID: requestID) }
            return
        }
        Task { @MainActor in
            WatchSketchAssist.shared.receive(failure: SketchAssistProtocol.Failure.failed.rawValue,
                                             detail: error?.localizedDescription, requestID: requestID)
        }
    }

    /// Sends gallery deletions, favorites, the drawings still being sent and the chosen app language. Each update replaces the whole
    /// application context, so every entry the iPhone relies on is rebuilt here together.
    @MainActor
    func publishContext(excluding finished: URL? = nil) {
        let session = WCSession.default
        guard session.activationState == .activated else { return }
        var context: [String: Any] = [:]
        var sending: [String] = []
        for transfer in session.outstandingFileTransfers where transfer.file.fileURL != finished {
            guard let name = transfer.file.metadata?["drawingName"] as? String else { continue }
            let imageName = DrawingSendProtocol.imageName(forTransferName: name)
            if !sending.contains(imageName) { sending.append(imageName) }
        }
        let previews = Self.sendingPreviews.withLock { stored -> [String: Data] in
            stored = stored.filter { sending.contains($0.key) }
            var shown: [String: Data] = [:]
            for name in sending.prefix(DrawingSendProtocol.maximumPreviews) { shown[name] = stored[name] }
            return shown
        }
        context[DrawingSendProtocol.sendingKey] = sending
        context[DrawingSendProtocol.previewsKey] = previews
        context[DrawingSendProtocol.stampKey] = Date().timeIntervalSince1970
        // Only an explicit choice: otherwise the iPhone keeps its own system language.
        if let language = AppLanguage.explicitCode { context[AppLanguage.contextKey] = language }
        do {
            let names = try GalleryDeletionStore.names(in: CanvasExportStore.directory())
            for transfer in session.outstandingFileTransfers {
                guard let name = transfer.file.metadata?["drawingName"] as? String else { continue }
                let imageName = URL(fileURLWithPath: name).deletingPathExtension().appendingPathExtension("png").lastPathComponent
                if names.contains(imageName) { transfer.cancel() }
            }
            context[GalleryDeletionStore.contextKey] = names.sorted()
            context[GalleryWidgetStore.favoritesContextKey] = try CanvasExportStore.favoriteNames().sorted()
            try session.updateApplicationContext(context)
        } catch { NSLog("Watch context sync failed: %@", error.localizedDescription) }
    }

    private func synchronize(_ context: [String: Any]) {
        let known = Set(context["knownDrawings"] as? [String] ?? [])
        // Serialize deletions and transfers with watch gallery saves.
        Task { @MainActor in
            do {
                let folder = try CanvasExportStore.directory()
                try GalleryDeletionStore.merge(context[GalleryDeletionStore.contextKey] as? [String] ?? [], in: folder)
                let deleted = try GalleryDeletionStore.names(in: folder)
                for name in deleted {
                    let url = folder.appendingPathComponent(name)
                    try CanvasExportStore.delete(CanvasExport(url: url), in: folder)
                    await GalleryImageCache.shared.remove(url)
                    GalleryPreviewStore.shared.remove(url)
                }
                if !deleted.isEmpty {
                    CanvasExportStore.refreshWidgets()
                    NotificationCenter.default.post(name: .galleryDrawingsDeleted, object: nil)
                }
                publishContext()
                guard context["galleryRequest"] != nil else { return }
                for drawing in try CanvasExportStore.all() where !known.contains(drawing.url.deletingPathExtension().appendingPathExtension(PaintProject.fileExtension).lastPathComponent) {
                    _ = queue(drawing.url)
                }
            } catch { NSLog("Gallery synchronization failed: %@", error.localizedDescription) }
        }
    }
}

extension Notification.Name {
    static let galleryDrawingsDeleted = Notification.Name("galleryDrawingsDeleted")
}
