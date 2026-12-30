import Foundation
import ImageIO
import UniformTypeIdentifiers

@MainActor
final class DrawingLiveBridge {
    static let shared = DrawingLiveBridge()
    private weak var player: DrawingScriptPlayer?
    private var accepted: [UUID: (DrawingLiveProtocol.Request, DrawingLiveProtocol.Response)] = [:]
    private var activeRequestID: UUID?
    private var rendering = false
    private var cachedImage: (UUID, UInt64, Data)?

    func attach(_ player: DrawingScriptPlayer) {
        guard self.player !== player else { return }
        self.player = player
        player.renewConnection()
        accepted.removeAll()
        activeRequestID = nil
        cachedImage = nil
    }

    func detach(_ player: DrawingScriptPlayer) {
        guard self.player === player else { return }
        player.stop()
        self.player = nil
    }

    func receive(_ data: Data) async -> Data {
        var id = UUID()
        do {
            guard data.count <= DrawingLiveProtocol.maximumMessageBytes else {
                throw DrawingScript.Invalid.message("Live request exceeds 48 KiB.")
            }
            let request = try JSONDecoder().decode(DrawingLiveProtocol.Request.self, from: data)
            id = request.id
            guard let player else {
                throw DrawingScript.Invalid.message("Open Drawing Scripts on Apple Watch and enable Live Connection.")
            }
            if request.action == "status" { return try JSONEncoder().encode(state(id, player)) }
            guard request.sessionID == player.sessionID else {
                throw DrawingScript.Invalid.message("Session changed. Read status before sending commands.")
            }
            if let previous = accepted[id] {
                guard previous.0 == request else { throw DrawingScript.Invalid.message("Request ID was reused with different content.") }
                return try JSONEncoder().encode(previous.1)
            }
            if request.action == "stop" {
                guard accepted.count < 256 else { throw DrawingScript.Invalid.message("Connection request budget reached. Use Stop on the watch.") }
                player.stop()
                let response = state(id, player, status: "stopping")
                accepted[id] = (request, response)
                return try JSONEncoder().encode(response)
            }
            guard !player.isPlaying, !player.session.isSavingDrawing, !rendering else {
                throw DrawingScript.Invalid.message("Canvas is busy. Poll status before continuing.")
            }
            guard request.revision == player.session.canvas.documentRevision else {
                throw DrawingScript.Invalid.message("Canvas revision changed. Read status or get_canvas again.")
            }
            switch request.action {
            case "submit":
                guard accepted.count < 128, let batch = request.batch, batch.commands.count <= 100 else {
                    throw DrawingScript.Invalid.message("Expected a batch of at most 100 commands; at most 128 mutations per connection.")
                }
                // Local geometry preparation and validation happen before acknowledgment.
                try player.execute(batch, replacing: false)
                activeRequestID = id
                let response = state(id, player, status: "accepted")
                accepted[id] = (request, response)
                return try JSONEncoder().encode(response)
            case "undo":
                guard accepted.count < 128, player.session.canvas.canUndo else {
                    throw DrawingScript.Invalid.message("Undo is unavailable.")
                }
                player.undoFromConnection()
                activeRequestID = id
                let response = state(id, player, status: "completed")
                accepted[id] = (request, response)
                return try JSONEncoder().encode(response)
            case "get_canvas":
                var response = state(id, player)
                let sessionID = player.sessionID
                let revision = player.session.canvas.documentRevision
                if let cache = cachedImage, cache.0 == sessionID, cache.1 == revision {
                    response.image = cache.2
                } else {
                    rendering = true
                    defer { rendering = false }
                    let document = player.session.canvas.document
                    let work = Task.detached(priority: .utility) { try Self.snapshot(document) }
                    let image = try await work.value
                    // Response describes the captured revision, even if the UI changed meanwhile.
                    guard self.player === player, player.sessionID == sessionID else {
                        throw DrawingScript.Invalid.message("Live connection closed during snapshot.")
                    }
                    cachedImage = (sessionID, revision, image)
                    response.image = image
                }
                return try JSONEncoder().encode(response)
            default: throw DrawingScript.Invalid.message("Unknown live action.")
            }
        } catch {
            return (try? JSONEncoder().encode(DrawingLiveProtocol.Response(id: id, status: "error", error: error.localizedDescription))) ?? Data()
        }
    }

    private func state(_ id: UUID, _ player: DrawingScriptPlayer, status: String? = nil) -> DrawingLiveProtocol.Response {
        let canvas = player.session.canvas
        let size = canvas.document.size(fallback: CGSize(width: 256, height: 256))
        return DrawingLiveProtocol.Response(id: id, status: status ?? (player.session.isSavingDrawing ? "saving" : player.outcome),
            sessionID: player.sessionID, revision: canvas.documentRevision, completed: player.completed,
            activeRequestID: activeRequestID, layerCount: canvas.document.layers.count,
            selectedLayer: canvas.selectedLayerIndex, width: Int(size.width), height: Int(size.height), error: player.message)
    }

    nonisolated private static func snapshot(_ document: CanvasDocument) throws -> Data {
        let size = document.size(fallback: CGSize(width: 256, height: 256))
        let scale = min(1, 192 / max(size.width, size.height))
        guard let image = WatchBitmapRenderer.render(document: document, size: size, scale: scale, drawsFrame: true) else {
            throw DrawingScript.Invalid.message("Could not render canvas snapshot.")
        }
        let data = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(data, UTType.jpeg.identifier as CFString, 1, nil) else {
            throw DrawingScript.Invalid.message("Could not encode canvas snapshot.")
        }
        CGImageDestinationAddImage(destination, image, [kCGImageDestinationLossyCompressionQuality: 0.65] as CFDictionary)
        guard CGImageDestinationFinalize(destination), data.length <= 32 * 1024 else {
            throw DrawingScript.Invalid.message("Canvas snapshot exceeds the live response budget.")
        }
        return data as Data
    }
}
