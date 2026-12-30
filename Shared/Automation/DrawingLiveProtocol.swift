import Foundation

/// Small interactive messages; images are requested explicitly, not returned per stroke.
nonisolated enum DrawingLiveProtocol {
    static let key = "drawingLiveV1"
    static let maximumMessageBytes = 48 * 1024

    struct Request: Codable, Sendable, Equatable {
        var id: UUID = UUID()
        var action: String
        var sessionID: UUID?
        var revision: UInt64?
        var batch: DrawingScript?
    }

    struct Response: Codable, Sendable {
        var id: UUID
        var status: String
        var sessionID: UUID?
        var revision: UInt64?
        var completed: Int = 0
        var activeRequestID: UUID?
        var layerCount: Int = 0
        var selectedLayer: Int = 0
        var width: Int = 256
        var height: Int = 256
        var error: String?
        /// JPEG, at most 192 px on its longest side; nil for status/submit responses.
        var image: Data?
    }
}
