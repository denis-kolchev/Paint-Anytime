import Combine
import Foundation
import WatchConnectivity

/// Timelapse → iPhone: sends the drawing's document to the iPhone app, which encodes the
/// video and tells the user when it is ready (see `TimelapseProtocol`). Video encoding is
/// not available on watchOS. The transfer is queued, so the iPhone may be away.
@MainActor
final class WatchTimelapseSender: ObservableObject {
    static let shared = WatchTimelapseSender()

    enum Phase: Equatable {
        case idle
        /// The document is written to a temporary file.
        case preparing
        /// The file is on its way; WatchConnectivity delivers it when the iPhone is near.
        case sending
        /// The iPhone has the drawing and encodes the video.
        case delivered
        case failed(String)

        var isBusy: Bool { self == .preparing || self == .sending }
    }

    @Published private(set) var phase = Phase.idle
    private var requestID: String?

    private init() {}

    /// A new Timelapse page starts over unless a drawing is still on its way.
    func pageOpened() {
        guard !phase.isBusy else { return }
        requestID = nil
        phase = .idle
    }

    func clearFailure() {
        if case .failed = phase { phase = .idle }
    }

    /// `canvasSize`: the size the watch plays the drawing at, for a document without one.
    func send(_ document: CanvasDocument, canvasSize: CGSize) {
        guard !phase.isBusy else { return }
        let session = WCSession.default
        guard session.activationState == .activated, session.isCompanionAppInstalled else {
            phase = .failed(L10n.text("Install Paint Anytime on your iPhone."))
            return
        }
        let id = UUID().uuidString
        requestID = id
        phase = .preparing
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("Timelapse-\(id)").appendingPathExtension("json")
        let snapshot = DocumentBox(document: document)
        // The queue that writes gallery projects, so a large drawing's encoded JSON never
        // adds to an autosave's memory peak.
        CanvasExportStore.backgroundQueue.async {
            let written = autoreleasepool { () -> Bool in
                do {
                    try JSONEncoder().encode(snapshot.document).write(to: url, options: .atomic)
                    return true
                } catch {
                    NSLog("Timelapse document was not written: %@", error.localizedDescription)
                    return false
                }
            }
            Task { @MainActor in
                WatchTimelapseSender.shared.transfer(url, written: written, requestID: id, canvasSize: canvasSize)
            }
        }
    }

    private func transfer(_ url: URL, written: Bool, requestID id: String, canvasSize: CGSize) {
        guard requestID == id, written else {
            try? FileManager.default.removeItem(at: url)
            if requestID == id { phase = .failed(L10n.text("Could not send the drawing to your iPhone.")) }
            return
        }
        // WatchPhotoTransfer removes the temporary file when the transfer finishes.
        WCSession.default.transferFile(url, metadata: [
            TimelapseProtocol.kindKey: TimelapseProtocol.requestKind,
            TimelapseProtocol.requestIDKey: id,
            TimelapseProtocol.canvasWidthKey: Double(canvasSize.width),
            TimelapseProtocol.canvasHeightKey: Double(canvasSize.height),
        ])
        phase = .sending
    }

    /// Called by `WatchPhotoTransfer` when the file reached the iPhone or failed to.
    func transferFinished(requestID id: String, failure: String?) {
        guard requestID == id else { return }
        if let failure {
            NSLog("Timelapse transfer failed: %@", failure)
            phase = .failed(L10n.text("Could not send the drawing to your iPhone."))
        } else {
            phase = .delivered
        }
    }

    /// The document goes to the export queue and is only read there.
    private struct DocumentBox: @unchecked Sendable {
        let document: CanvasDocument
    }
}
