import AVFoundation
import CoreGraphics
import CoreTransferable
import CoreVideo
import Foundation
import ImageIO
import UniformTypeIdentifiers

/// Turns a drawing into an MP4 of its timelapse, the same playback as the watch's
/// More → Timelapse page and the drawing's Timelapse view: `TimelapseSequence` orders the
/// strokes and the watch's renderer, compiled into this target, draws every frame. The
/// video is made only when it is shared or saved; nothing keeps it. Video encoding is not
/// available on watchOS.
///
/// The video plays at a constant 30 frames a second, which every player and social app
/// accepts: half a second of empty paper, the drawing in 3 to 12 seconds depending on its
/// strokes, then two seconds of the finished drawing.
nonisolated enum TimelapseVideo {
    static let fileExtension = "mp4"
    static let framesPerSecond = 30
    /// Pixels along the longer side; the canvas is at most 2048 points, the watch's ~400.
    static let longSide: CGFloat = 1080
    static let openingSeconds = 0.5
    static let closingSeconds = 2.0

    /// Seconds over which the strokes appear: a quick sketch still plays for three
    /// seconds, a long drawing stays short enough to share.
    static func drawingSeconds(steps: Int) -> Double {
        min(12, max(3, Double(steps) * 0.12))
    }

    // MARK: - Files

    /// Writes the timelapse of a gallery drawing's project to a temporary file named after
    /// the drawing and returns it.
    static func write(projectAt projectURL: URL) async throws -> URL {
        let project = try load(projectAt: projectURL)
        let url = try temporaryURL(named: projectURL.deletingPathExtension().lastPathComponent)
        try await write(document: project.document, canvasSize: project.canvasSize, to: url)
        return url
    }

    /// A new file in its own temporary folder, so a share sheet and a save running
    /// together never overwrite each other's file. Folders older than an hour go.
    static func temporaryURL(named name: String) throws -> URL {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("Timelapse", isDirectory: true)
        removeStaleExports(in: root)
        let folder = root.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        return folder.appendingPathComponent(name).appendingPathExtension(fileExtension)
    }

    /// A gallery drawing's document with the size to play it at. It is only read once
    /// loaded, so it may be handed from the loading task to the player.
    struct Project: @unchecked Sendable {
        let document: CanvasDocument
        let canvasSize: CGSize
    }

    /// The project's document and canvas size; an older document without a stored size
    /// takes its preview's, as the Photoshop export does. Parses the whole document: call
    /// it off the main actor.
    static func load(projectAt url: URL) throws -> Project {
        do {
            let project = try PaintProject.read(url)
            let document = try autoreleasepool { try JSONDecoder().decode(CanvasDocument.self, from: project.document) }
            if let size = document.canvasSize { return Project(document: document, canvasSize: size) }
            guard let source = CGImageSourceCreateWithData(project.preview as CFData, nil),
                  let preview = CGImageSourceCreateImageAtIndex(source, 0, nil),
                  preview.width > 0, preview.height > 0 else { throw ExportError.failed }
            return Project(document: document, canvasSize: CGSize(width: preview.width, height: preview.height))
        } catch let error as PaintProject.ProjectError {
            throw error
        } catch let error as ExportError {
            throw error
        } catch {
            NSLog("Timelapse project could not be read: %@", String(describing: error))
            throw ExportError.failed
        }
    }

    private static func removeStaleExports(in root: URL) {
        guard let folders = try? FileManager.default.contentsOfDirectory(
            at: root, includingPropertiesForKeys: [.creationDateKey]) else { return }
        let limit = Date().addingTimeInterval(-3600)
        for folder in folders {
            let created = (try? folder.resourceValues(forKeys: [.creationDateKey]))?.creationDate ?? .distantPast
            if created < limit { try? FileManager.default.removeItem(at: folder) }
        }
    }

    // MARK: - Encoding

    /// Encodes the timelapse of `document` to `url`, replacing a file there. Cancelling the
    /// task stops the encoding and removes the partial file.
    static func write(document: CanvasDocument, canvasSize: CGSize, to url: URL) async throws {
        guard canvasSize.width > 0, canvasSize.height > 0 else { throw ExportError.failed }
        let sequence = TimelapseSequence(document: document, frameLimit: .max)
        guard !sequence.steps.isEmpty else { throw ExportError.empty }

        // Even pixel sizes: H.264 works on 2 × 2 chroma blocks.
        let scale = longSide / max(canvasSize.width, canvasSize.height)
        let width = max(2, Int((canvasSize.width * scale / 2).rounded()) * 2)
        let height = max(2, Int((canvasSize.height * scale / 2).rounded()) * 2)

        let drawing = drawingSeconds(steps: sequence.steps.count)
        let drawingFrames = Int((drawing * Double(framesPerSecond)).rounded())
        // Every stroke frame is on screen for at least one video frame.
        let timelapse = TimelapseSequence(document: document, frameLimit: drawingFrames)
        let openingFrames = Int((openingSeconds * Double(framesPerSecond)).rounded())
        let closingFrames = Int((closingSeconds * Double(framesPerSecond)).rounded())
        let totalFrames = openingFrames + drawingFrames + closingFrames

        try? FileManager.default.removeItem(at: url)
        let writer = try AVAssetWriter(outputURL: url, fileType: .mp4)
        let input = AVAssetWriterInput(mediaType: .video, outputSettings: [
            AVVideoCodecKey: AVVideoCodecType.h264,
            AVVideoWidthKey: width,
            AVVideoHeightKey: height,
            AVVideoColorPropertiesKey: [
                AVVideoColorPrimariesKey: AVVideoColorPrimaries_ITU_R_709_2,
                AVVideoTransferFunctionKey: AVVideoTransferFunction_ITU_R_709_2,
                AVVideoYCbCrMatrixKey: AVVideoYCbCrMatrix_ITU_R_709_2,
            ],
            AVVideoCompressionPropertiesKey: [
                // Grainy brushes need the bits; still frames cost almost nothing.
                AVVideoAverageBitRateKey: width * height * 6,
                AVVideoProfileLevelKey: AVVideoProfileLevelH264HighAutoLevel,
                AVVideoMaxKeyFrameIntervalKey: framesPerSecond * 2,
            ],
        ])
        input.expectsMediaDataInRealTime = false
        let adaptor = AVAssetWriterInputPixelBufferAdaptor(assetWriterInput: input, sourcePixelBufferAttributes: [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
            kCVPixelBufferWidthKey as String: width,
            kCVPixelBufferHeightKey as String: height,
            kCVPixelBufferCGImageCompatibilityKey as String: true,
            kCVPixelBufferCGBitmapContextCompatibilityKey as String: true,
        ])
        guard writer.canAdd(input) else { throw ExportError.failed }
        writer.add(input)
        guard writer.startWriting() else { throw writerError(writer) }
        writer.startSession(atSourceTime: .zero)

        do {
            let renderer = TimelapseRenderer()
            var shownFrame: Int?
            var buffer: CVPixelBuffer?
            for videoFrame in 0..<totalFrames {
                try Task.checkCancellation()
                let frame = timelapseFrame(at: videoFrame, opening: openingFrames,
                                           drawing: drawingFrames, last: timelapse.frameCount)
                if frame != shownFrame || buffer == nil {
                    guard let image = await renderer.render(timelapse, frame: frame, size: canvasSize, scale: scale)
                    else {
                        try Task.checkCancellation()
                        throw ExportError.failed
                    }
                    // A new buffer per picture: the encoder may still hold the previous one.
                    buffer = try pixelBuffer(from: adaptor, drawing: image, width: width, height: height)
                    shownFrame = frame
                }
                while !input.isReadyForMoreMediaData {
                    try Task.checkCancellation()
                    try await Task.sleep(for: .milliseconds(5))
                }
                guard let buffer,
                      adaptor.append(buffer, withPresentationTime: CMTime(value: CMTimeValue(videoFrame),
                                                                           timescale: CMTimeScale(framesPerSecond)))
                else { throw writerError(writer) }
            }
            input.markAsFinished()
            writer.endSession(atSourceTime: CMTime(value: CMTimeValue(totalFrames), timescale: CMTimeScale(framesPerSecond)))
            await writer.finishWriting()
            guard writer.status == .completed else { throw writerError(writer) }
        } catch {
            writer.cancelWriting()
            try? FileManager.default.removeItem(at: url)
            throw error
        }
    }

    /// The timelapse frame shown at `videoFrame`: the empty paper first, the strokes over
    /// `drawing` video frames, then the whole drawing.
    static func timelapseFrame(at videoFrame: Int, opening: Int, drawing: Int, last: Int) -> Int {
        guard videoFrame >= opening else { return 0 }
        let elapsed = videoFrame - opening
        guard elapsed < drawing, drawing > 0 else { return last }
        // The first drawing frame already shows a stroke; the last one the whole drawing.
        return min(last, max(1, Int((Double(elapsed + 1) * Double(last) / Double(drawing)).rounded(.up))))
    }

    private static func pixelBuffer(from adaptor: AVAssetWriterInputPixelBufferAdaptor, drawing image: CGImage,
                                    width: Int, height: Int) throws -> CVPixelBuffer {
        var created: CVPixelBuffer?
        if let pool = adaptor.pixelBufferPool {
            CVPixelBufferPoolCreatePixelBuffer(nil, pool, &created)
        }
        guard let buffer = created else { throw ExportError.failed }
        CVPixelBufferLockBaseAddress(buffer, [])
        defer { CVPixelBufferUnlockBaseAddress(buffer, []) }
        guard let space = CGColorSpace(name: CGColorSpace.sRGB),
              let context = CGContext(
                data: CVPixelBufferGetBaseAddress(buffer), width: width, height: height,
                bitsPerComponent: 8, bytesPerRow: CVPixelBufferGetBytesPerRow(buffer), space: space,
                bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue)
        else { throw ExportError.failed }
        let bounds = CGRect(x: 0, y: 0, width: width, height: height)
        // The renderer fills paper or a checkerboard; white only shows through a stray edge pixel.
        context.setFillColor(CGColor(gray: 1, alpha: 1))
        context.fill(bounds)
        context.interpolationQuality = .high
        context.draw(image, in: bounds)
        return buffer
    }

    private static func writerError(_ writer: AVAssetWriter) -> Error {
        if let error = writer.error {
            NSLog("Timelapse encoding failed: %@", String(describing: error))
        }
        return ExportError.failed
    }

    enum ExportError: LocalizedError {
        case failed
        case empty
        var errorDescription: String? {
            switch self {
            case .failed: L10n.text("Could not create the timelapse video.")
            case .empty: L10n.text("This drawing has no strokes to play.")
            }
        }
    }
}

/// Shares a drawing's timelapse as an MP4, built when the share sheet asks for the file
/// rather than when the menu appears.
struct DrawingTimelapseExport: Transferable {
    let projectURL: URL

    static var transferRepresentation: some TransferRepresentation {
        FileRepresentation(exportedContentType: .mpeg4Movie) { item in
            SentTransferredFile(try await TimelapseVideo.write(projectAt: item.projectURL))
        }
    }
}
