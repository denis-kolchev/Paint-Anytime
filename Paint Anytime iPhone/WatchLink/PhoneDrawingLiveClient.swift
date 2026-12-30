import Foundation
import WatchConnectivity

/// Callable by any model/tool adapter. No dependency on an AI vendor or manual file import.
@MainActor
final class PhoneDrawingLiveClient {
    private var pending = false

    func call(_ request: DrawingLiveProtocol.Request) async throws -> DrawingLiveProtocol.Response {
        guard !pending else { throw DrawingScript.Invalid.message("A live request is already in flight.") }
        try Task.checkCancellation()
        let data = try JSONEncoder().encode(request)
        guard data.count <= DrawingLiveProtocol.maximumMessageBytes, WCSession.isSupported() else {
            throw DrawingScript.Invalid.message("Live request is too large or WatchConnectivity is unavailable.")
        }
        let session = WCSession.default
        guard session.activationState == .activated, session.isReachable else {
            throw DrawingScript.Invalid.message("Keep Drawing Scripts open on the paired Apple Watch.")
        }
        pending = true
        defer { pending = false }
        let reply: Data = try await withCheckedThrowingContinuation { continuation in
            session.sendMessage([DrawingLiveProtocol.key: data], replyHandler: { reply in
                guard let response = reply[DrawingLiveProtocol.key] as? Data,
                      response.count <= DrawingLiveProtocol.maximumMessageBytes else {
                    continuation.resume(throwing: DrawingScript.Invalid.message("Invalid live reply."))
                    return
                }
                continuation.resume(returning: response)
            }, errorHandler: { error in continuation.resume(throwing: error) })
        }
        // Cancellation cannot retract a message that the watch may already have accepted.
        try Task.checkCancellation()
        let result = try JSONDecoder().decode(DrawingLiveProtocol.Response.self, from: reply)
        guard result.id == request.id else { throw DrawingScript.Invalid.message("Mismatched live reply ID.") }
        return result
    }
}
