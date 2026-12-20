import Foundation
import ImageIO
import UniformTypeIdentifiers

/// WatchConnectivity contract that lets the iPhone show what the watch is still sending.
/// A large drawing takes a while to arrive, and until its file landed the phone had no
/// sign that anything was coming, so a drawing appeared in its gallery at no foreseeable moment.
///
/// The watch lists its outstanding drawing transfers in its application context, with
/// tiny previews of the first few. While the watch app is reachable the iPhone asks how
/// far each one has got. Older apps ignore the keys they do not know.
nonisolated enum DrawingSendProtocol {
    /// Application context, `[String]`: gallery image names (`.png`) of the drawings whose
    /// project or image is still being sent, in the order the watch queued them.
    static let sendingKey = "sendingDrawings"
    /// Application context, `[String: Data]`: PNG previews of up to `maximumPreviews` of them.
    static let previewsKey = "sendingPreviews"
    /// Application context, `Double`: when the watch wrote the list, as `timeIntervalSince1970`.
    static let stampKey = "sendingStamp"
    /// Message from the iPhone, with a reply handler, while its gallery is in front and
    /// drawings are listed as coming. Asked by the phone rather than pushed by the watch,
    /// so the watch never wakes the iPhone app in the background. Needs a reachable watch app.
    static let progressRequestKey = "sendingProgressRequest"
    /// Reply, `[String: Double]`: the fraction of each drawing's bytes already sent. The reply
    /// also carries `sendingKey` with the current list.
    static let progressKey = "sendingProgress"

    static let maximumPreviews = 4
    /// Small enough that previews keep the application context a few kilobytes each.
    static let previewPixelSide = 64
    /// The watch app may stop before it reports the end of a transfer; a list this old is
    /// not shown.
    static let staleAfter: TimeInterval = 30 * 60

    /// The gallery image a transferred file belongs to: `X.paintanytime` and `X.png` → `X.png`.
    static func imageName(forTransferName name: String) -> String {
        URL(fileURLWithPath: name).deletingPathExtension().appendingPathExtension("png").lastPathComponent
    }

    /// A PNG of the drawing at most `previewPixelSide` on its long side.
    static func previewData(of image: URL) -> Data? {
        autoreleasepool {
            guard let source = CGImageSourceCreateWithURL(image as CFURL, [kCGImageSourceShouldCache: false] as CFDictionary),
                  let thumbnail = CGImageSourceCreateThumbnailAtIndex(source, 0, [
                      kCGImageSourceCreateThumbnailFromImageAlways: true,
                      kCGImageSourceCreateThumbnailWithTransform: true,
                      kCGImageSourceThumbnailMaxPixelSize: previewPixelSide
                  ] as CFDictionary) else { return nil }
            let data = NSMutableData()
            guard let destination = CGImageDestinationCreateWithData(data as CFMutableData, UTType.png.identifier as CFString, 1, nil)
            else { return nil }
            CGImageDestinationAddImage(destination, thumbnail, nil)
            guard CGImageDestinationFinalize(destination) else { return nil }
            return data as Data
        }
    }
}
