import Foundation

/// WatchConnectivity contract for a timelapse video: the watch sends the drawing's
/// document as JSON with `transferFile`, the iPhone turns it into an MP4 in the background
/// and tells the user when it is ready. Video encoding (`AVAssetWriter`) is not available
/// on watchOS, and the iPhone has the same renderer.
///
/// The document is sent rather than a gallery name: the drawing on the canvas may not be
/// saved yet, and a saved one may still be on its way to the phone.
nonisolated enum TimelapseProtocol {
    static let kindKey = SketchAssistProtocol.kindKey
    static let requestKind = "timelapseRequest"
    static let requestIDKey = "timelapseID"
    /// The canvas size on the watch, in points, for a document that does not store one.
    static let canvasWidthKey = "timelapseCanvasWidth"
    static let canvasHeightKey = "timelapseCanvasHeight"
}
