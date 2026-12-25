import AVFoundation
import CoreGraphics
import CoreVideo
import Foundation
import ImageIO
import UniformTypeIdentifiers

/// What the timelapse export makes. The choice is remembered on this iPhone.
nonisolated enum TimelapseExportFormat: String, CaseIterable, Identifiable {
    /// H.264 at 30 frames a second, 1080 pixels along the longer side: every player,
    /// Photos and social app takes it.
    case video = "mp4"
    /// A looping animation for messages and the web: smaller picture, fewer frames.
    case gif

    static let storageKey = "timelapseExportFormat"

    var id: String { rawValue }
    var fileExtension: String { rawValue }
    var isVideo: Bool { self == .video }

    var framesPerSecond: Int { self == .video ? 30 : 15 }

    /// Pixels along the longer side; the canvas is at most 2048 points, the watch's ~400.
    var longSide: CGFloat { self == .video ? 1080 : 480 }

    /// Video frames are written as they are made. A GIF keeps every frame until it is
    /// finished, so a long one shows each frame longer instead of keeping more of them.
    var maximumDrawingFrames: Int { self == .video ? .max : 120 }
}

/// How the timelapse file is made: the format and the speed, which means the same as the
/// player's.
nonisolated struct TimelapseExportSettings: Equatable {
    var format: TimelapseExportFormat
    var speed: TimelapseSpeed
}

/// Turns a drawing into a video or GIF of its timelapse, the same playback as the watch's
/// More → Timelapse page and the drawing's Timelapse view: `TimelapseSequence` orders the
/// strokes and the watch's renderer, compiled into this target, draws every frame. The
/// file is made only when it is shared or saved; nothing keeps it. Video encoding is not
/// available on watchOS.
///
/// Half a second of empty paper, the drawing over `TimelapseSpeed.drawingSeconds`, then
/// two seconds of the finished drawing.
nonisolated enum TimelapseVideo {
    static let openingSeconds = 0.5
    static let closingSeconds = 2.0

    /// The length of the file `settings` make from a drawing of `steps` strokes.
    static func duration(steps: Int, settings: TimelapseExportSettings) -> Double {
        openingSeconds + settings.speed.drawingSeconds(steps: steps) + closingSeconds
    }

    // MARK: - Files

    /// A new file in its own temporary folder, so a share sheet and a save running
    /// together never overwrite each other's file. Folders older than an hour go.
    static func temporaryURL(named name: String, fileExtension: String) throws -> URL {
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

    /// Encodes the timelapse of a loaded project to a temporary file named after the
    /// drawing and returns it. `progress` gets 0…1 as frames are written, off the main
    /// actor. Cancelling the task stops the encoding and removes the partial file.
    static func write(_ project: Project, named name: String, settings: TimelapseExportSettings,
                      progress: @escaping @Sendable (Double) -> Void = { _ in }) async throws -> URL {
        let url = try temporaryURL(named: name, fileExtension: settings.format.fileExtension)
        do {
            try await write(document: project.document, canvasSize: project.canvasSize,
                            settings: settings, to: url, progress: progress)
        } catch {
            try? FileManager.default.removeItem(at: url.deletingLastPathComponent())
            throw error
        }
        return url
    }

    /// Which timelapse frame each output frame shows, and at what size.
    private struct Plan {
        let timelapse: TimelapseSequence
        let framesPerSecond: Int
        let opening: Int
        let drawing: Int
        let closing: Int
        /// Seconds each drawing frame stays: 1 / fps, longer when a GIF has a frame limit.
        let drawingFrameSeconds: Double
        let scale: CGFloat
        let width: Int
        let height: Int

        var total: Int { opening + drawing + closing }

        init(document: CanvasDocument, canvasSize: CGSize, settings: TimelapseExportSettings) throws {
            guard canvasSize.width > 0, canvasSize.height > 0 else { throw ExportError.failed }
            let steps = TimelapseSequence(document: document, frameLimit: .max).steps.count
            guard steps > 0 else { throw ExportError.empty }
            let format = settings.format
            framesPerSecond = format.framesPerSecond
            let fps = Double(framesPerSecond)

            // Even pixel sizes: H.264 works on 2 × 2 chroma blocks.
            scale = format.longSide / max(canvasSize.width, canvasSize.height)
            width = max(2, Int((canvasSize.width * scale / 2).rounded()) * 2)
            height = max(2, Int((canvasSize.height * scale / 2).rounded()) * 2)

            let seconds = settings.speed.drawingSeconds(steps: steps)
            drawing = min(format.maximumDrawingFrames, max(1, Int((seconds * fps).rounded())))
            drawingFrameSeconds = seconds / Double(drawing)
            // Every stroke frame is on screen for at least one output frame.
            timelapse = TimelapseSequence(document: document, frameLimit: drawing)
            opening = Int((openingSeconds * fps).rounded())
            closing = Int((closingSeconds * fps).rounded())
        }

        /// The timelapse frame shown at output frame `index`.
        func timelapseFrame(at index: Int) -> Int {
            TimelapseVideo.timelapseFrame(at: index, opening: opening, drawing: drawing, last: timelapse.frameCount)
        }
    }

    /// Encodes the timelapse of `document` to `url`, replacing a file there. Cancelling the
    /// task stops the encoding and removes the partial file.
    static func write(document: CanvasDocument, canvasSize: CGSize, settings: TimelapseExportSettings,
                      to url: URL, progress: @escaping @Sendable (Double) -> Void = { _ in }) async throws {
        let plan = try Plan(document: document, canvasSize: canvasSize, settings: settings)
        try? FileManager.default.removeItem(at: url)
        let reporter = ProgressReporter(total: plan.total, report: progress)
        switch settings.format {
        case .video:
            try await writeVideo(plan, canvasSize: canvasSize, to: url, progress: reporter)
        case .gif:
            try await writeGIF(plan, canvasSize: canvasSize, to: url, progress: reporter)
        }
        progress(1)
    }

    /// Reports whole percents only, so the UI is not flooded with updates.
    private final class ProgressReporter {
        private let total: Int
        private let report: @Sendable (Double) -> Void
        private var lastPercent = -1

        init(total: Int, report: @escaping @Sendable (Double) -> Void) {
            self.total = max(1, total)
            self.report = report
        }

        /// `done` frames of `total`; the last few percent are left for finishing the file.
        func framesDone(_ done: Int) {
            let fraction = 0.97 * Double(done) / Double(total)
            let percent = Int(fraction * 100)
            guard percent != lastPercent else { return }
            lastPercent = percent
            report(fraction)
        }
    }

    private static func writeVideo(_ plan: Plan, canvasSize: CGSize, to url: URL,
                                   progress: ProgressReporter) async throws {
        let (width, height, fps) = (plan.width, plan.height, plan.framesPerSecond)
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
                AVVideoMaxKeyFrameIntervalKey: fps * 2,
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
            for videoFrame in 0..<plan.total {
                try Task.checkCancellation()
                let frame = plan.timelapseFrame(at: videoFrame)
                if frame != shownFrame || buffer == nil {
                    let image = try await render(plan, frame: frame, canvasSize: canvasSize, with: renderer)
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
                                                                           timescale: CMTimeScale(fps)))
                else { throw writerError(writer) }
                progress.framesDone(videoFrame + 1)
            }
            input.markAsFinished()
            writer.endSession(atSourceTime: CMTime(value: CMTimeValue(plan.total), timescale: CMTimeScale(fps)))
            await writer.finishWriting()
            guard writer.status == .completed else { throw writerError(writer) }
        } catch {
            writer.cancelWriting()
            try? FileManager.default.removeItem(at: url)
            throw error
        }
    }

    /// A looping GIF. A picture that stays, such as the empty paper or the finished
    /// drawing, is one frame shown longer rather than many copies.
    private static func writeGIF(_ plan: Plan, canvasSize: CGSize, to url: URL,
                                 progress: ProgressReporter) async throws {
        // ImageIO wants the exact number of images: one per run of the same picture.
        var pictures = 0
        var previous: Int?
        for index in 0..<plan.total {
            let frame = plan.timelapseFrame(at: index)
            if frame != previous { pictures += 1 }
            previous = frame
        }
        guard let destination = CGImageDestinationCreateWithURL(
            url as CFURL, UTType.gif.identifier as CFString, pictures, nil) else { throw ExportError.failed }
        CGImageDestinationSetProperties(destination, [
            kCGImagePropertyGIFDictionary: [kCGImagePropertyGIFLoopCount: 0],
        ] as CFDictionary)

        let outputFrameSeconds = 1 / Double(plan.framesPerSecond)
        var pending: (image: CGImage, frame: Int, seconds: Double)?
        func flush() {
            guard let pending else { return }
            CGImageDestinationAddImage(destination, pending.image, [
                kCGImagePropertyGIFDictionary: [
                    kCGImagePropertyGIFDelayTime: pending.seconds,
                    kCGImagePropertyGIFUnclampedDelayTime: pending.seconds,
                ],
            ] as CFDictionary)
        }

        do {
            let renderer = TimelapseRenderer()
            for index in 0..<plan.total {
                try Task.checkCancellation()
                let frame = plan.timelapseFrame(at: index)
                let isDrawing = index >= plan.opening && index < plan.opening + plan.drawing
                let seconds = isDrawing ? plan.drawingFrameSeconds : outputFrameSeconds
                if pending?.frame == frame {
                    pending?.seconds += seconds
                } else {
                    flush()
                    let image = try await render(plan, frame: frame, canvasSize: canvasSize, with: renderer)
                    pending = (image, frame, seconds)
                }
                progress.framesDone(index + 1)
            }
            flush()
            try Task.checkCancellation()
            guard CGImageDestinationFinalize(destination) else { throw ExportError.failed }
        } catch {
            try? FileManager.default.removeItem(at: url)
            throw error
        }
    }

    private static func render(_ plan: Plan, frame: Int, canvasSize: CGSize,
                               with renderer: TimelapseRenderer) async throws -> CGImage {
        guard let image = await renderer.render(plan.timelapse, frame: frame, size: canvasSize, scale: plan.scale)
        else {
            try Task.checkCancellation()
            throw ExportError.failed
        }
        return image
    }

    /// The timelapse frame shown at `videoFrame`: the empty paper first, the strokes over
    /// `drawing` output frames, then the whole drawing.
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
