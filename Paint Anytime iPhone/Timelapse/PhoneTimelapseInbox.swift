import Combine
import Foundation
import UIKit
import UserNotifications

/// Timelapse videos the watch asked for (see `TimelapseProtocol`). Each request is kept on
/// disk until its video is made, so a request that arrives while the app is suspended, or
/// whose background time runs out, is encoded on the next launch or return to the app.
///
/// A finished video waits in Application Support until the app is on screen, where it is
/// offered once: share, save to Photos or discard. When it finishes in the background, a
/// notification says so; it is requested as provisional, so no permission prompt appears
/// and it is delivered quietly unless the user allowed more.
@MainActor
final class PhoneTimelapseInbox: ObservableObject {
    static let shared = PhoneTimelapseInbox()

    struct Video: Identifiable, Equatable {
        let url: URL
        var id: URL { url }
    }

    /// The finished video offered on screen.
    @Published private(set) var offered: Video?
    @Published private(set) var isEncoding = false
    /// "Saved to Photos" or what went wrong, shown after the user picked an action.
    @Published var notice: String?
    @Published var savedToPhotos = false

    private var processing: Task<Void, Never>?
    /// The current encoding, cancelled when the app's background time runs out.
    private var encoding: Task<Void, Error>?
    private let writer = PhotoLibraryWriter()

    private init() {}

    // MARK: - Storage

    nonisolated private static var root: URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Timelapse", isDirectory: true)
    }
    nonisolated private static var requests: URL { root.appendingPathComponent("Requests", isDirectory: true) }
    /// One folder per video, so the file keeps a readable name for the share sheet.
    nonisolated private static var videos: URL { root.appendingPathComponent("Videos", isDirectory: true) }
    /// Videos being written; a folder moves to `videos` only once its file is complete.
    nonisolated private static var staging: URL { root.appendingPathComponent("Encoding", isDirectory: true) }

    private struct Request: Sendable {
        let document: URL
        let info: URL
        var canvasSize: CGSize?
    }

    /// Keeps a request the watch sent. Runs inside the WatchConnectivity delegate call:
    /// the system deletes the received file once that call returns.
    nonisolated static func keep(_ file: URL, metadata: [String: Any]) throws {
        try FileManager.default.createDirectory(at: requests, withIntermediateDirectories: true)
        let id = (metadata[TimelapseProtocol.requestIDKey] as? String).flatMap(UUID.init(uuidString:)) ?? UUID()
        let document = requests.appendingPathComponent(id.uuidString).appendingPathExtension("json")
        let info = requests.appendingPathComponent(id.uuidString).appendingPathExtension("plist")
        var size: [String: Double] = [:]
        if let width = metadata[TimelapseProtocol.canvasWidthKey] as? Double,
           let height = metadata[TimelapseProtocol.canvasHeightKey] as? Double {
            size = ["width": width, "height": height]
        }
        try? FileManager.default.removeItem(at: document)
        try FileManager.default.moveItem(at: file, to: document)
        try PropertyListSerialization.data(fromPropertyList: size, format: .binary, options: 0)
            .write(to: info, options: .atomic)
    }

    /// The oldest request first: the watch's order.
    nonisolated private static func pendingRequests() -> [Request] {
        let files = (try? FileManager.default.contentsOfDirectory(
            at: requests, includingPropertiesForKeys: [.creationDateKey])) ?? []
        return files.filter { $0.pathExtension == "json" }
            .sorted { creation($0) < creation($1) }
            .map { document in
                let info = document.deletingPathExtension().appendingPathExtension("plist")
                var request = Request(document: document, info: info)
                if let data = try? Data(contentsOf: info),
                   let size = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Double],
                   let width = size["width"], let height = size["height"], width > 0, height > 0 {
                    request.canvasSize = CGSize(width: width, height: height)
                }
                return request
            }
    }

    nonisolated private static func remove(_ request: Request) {
        try? FileManager.default.removeItem(at: request.document)
        try? FileManager.default.removeItem(at: request.info)
    }

    nonisolated private static func readyVideos() -> [URL] {
        let folders = (try? FileManager.default.contentsOfDirectory(
            at: videos, includingPropertiesForKeys: [.creationDateKey])) ?? []
        return folders.sorted { creation($0) < creation($1) }.compactMap { folder in
            let files = (try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)) ?? []
            guard let video = files.first(where: { $0.pathExtension == TimelapseVideo.fileExtension }) else {
                // A folder without its video has nothing to offer.
                try? FileManager.default.removeItem(at: folder)
                return nil
            }
            return video
        }
    }

    nonisolated private static func creation(_ url: URL) -> Date {
        (try? url.resourceValues(forKeys: [.creationDateKey]))?.creationDate ?? .distantPast
    }

    /// Decodes the watch's document and writes its video into a new folder of `videos`.
    nonisolated private static func encode(_ request: Request) async throws {
        let document = try autoreleasepool {
            try JSONDecoder().decode(CanvasDocument.self, from: Data(contentsOf: request.document))
        }
        guard let size = document.canvasSize ?? request.canvasSize else { throw TimelapseVideo.ExportError.failed }
        let id = UUID().uuidString
        let folder = staging.appendingPathComponent(id, isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyy-MM-dd HH.mm.ss"
        let name = L10n.text("Timelapse") + " " + formatter.string(from: Date())
        let url = folder.appendingPathComponent(name).appendingPathExtension(TimelapseVideo.fileExtension)
        do {
            try await TimelapseVideo.write(document: document, canvasSize: size, to: url)
            try FileManager.default.createDirectory(at: videos, withIntermediateDirectories: true)
            try FileManager.default.moveItem(at: folder, to: videos.appendingPathComponent(id, isDirectory: true))
        } catch {
            try? FileManager.default.removeItem(at: folder)
            throw error
        }
    }

    // MARK: - Processing

    /// Encodes every waiting request, then offers the first video if the app is on screen.
    func processPending() {
        guard processing == nil else { return }
        processing = Task {
            let finished = await run()
            processing = nil
            // A request that arrived while the last notification was being posted.
            if finished, !Self.pendingRequests().isEmpty {
                processPending()
            } else {
                offerNext()
            }
        }
    }

    /// False when the background time ran out; the rest waits for the next launch.
    private func run() async -> Bool {
        var finished = true
        var notifies = false
        // Left by an encoding the system ended; its request is still waiting.
        try? FileManager.default.removeItem(at: Self.staging)
        while let request = Self.pendingRequests().first {
            isEncoding = true
            let job = Task.detached(priority: .userInitiated) { try await Self.encode(request) }
            encoding = job
            let time = BackgroundTime { [weak self] in self?.encoding?.cancel() }
            defer {
                time.end()
                encoding = nil
            }
            do {
                try await job.value
                Self.remove(request)
                notifies = true
            } catch is CancellationError {
                finished = false
                break
            } catch {
                // A document this version cannot read or draw: retrying will not help.
                NSLog("Timelapse request failed: %@", String(describing: error))
                Self.remove(request)
                notice = error.localizedDescription
            }
        }
        isEncoding = false
        if notifies, UIApplication.shared.applicationState != .active { await postNotification() }
        return finished
    }

    // MARK: - Offering

    /// Shows the oldest finished video, once the app is on screen and nothing else is offered.
    func offerNext() {
        guard offered == nil, UIApplication.shared.applicationState == .active,
              let video = Self.readyVideos().first else { return }
        offered = Video(url: video)
    }

    /// Moves the offered video to a temporary file for the share sheet; the temporary
    /// folder is cleared after an hour.
    func takeForSharing() -> URL? {
        guard let video = take() else { return nil }
        do {
            let url = try TimelapseVideo.temporaryURL(named: video.deletingPathExtension().lastPathComponent)
            try FileManager.default.moveItem(at: video, to: url)
            try? FileManager.default.removeItem(at: video.deletingLastPathComponent())
            return url
        } catch {
            notice = error.localizedDescription
            return nil
        }
    }

    func saveToPhotos() {
        guard let video = take() else { return }
        Task {
            defer {
                try? FileManager.default.removeItem(at: video.deletingLastPathComponent())
                offerNext()
            }
            if !writer.canSave { await writer.requestPermission() }
            guard writer.canSave else {
                notice = L10n.text("Allow access in Settings to save drawings to Photos.")
                return
            }
            do {
                try await writer.saveVideo(video)
                savedToPhotos = true
            } catch { notice = error.localizedDescription }
        }
    }

    func discard() {
        guard let video = take() else { return }
        try? FileManager.default.removeItem(at: video.deletingLastPathComponent())
        offerNext()
    }

    private func take() -> URL? {
        defer { offered = nil }
        return offered?.url
    }

    // MARK: - Notification

    private func postNotification() async {
        let center = UNUserNotificationCenter.current()
        _ = try? await center.requestAuthorization(options: [.alert, .sound, .provisional])
        let content = UNMutableNotificationContent()
        content.title = L10n.text("Timelapse is ready")
        content.body = L10n.text("Open Paint Anytime to share the video or save it to Photos.")
        content.sound = .default
        // Opening the app offers every waiting video; the notification needs no payload.
        try? await center.add(UNNotificationRequest(identifier: "timelapse-ready", content: content, trigger: nil))
    }
}

/// Background time for one encoding: the app may have been launched in the background to
/// receive the watch's file. `expired` runs when the time is up, then the time is ended.
@MainActor
private final class BackgroundTime {
    private var identifier = UIBackgroundTaskIdentifier.invalid

    init(expired: @escaping @MainActor @Sendable () -> Void) {
        identifier = UIApplication.shared.beginBackgroundTask(withName: "Timelapse video") { [weak self] in
            MainActor.assumeIsolated {
                expired()
                self?.end()
            }
        }
    }

    func end() {
        guard identifier != .invalid else { return }
        UIApplication.shared.endBackgroundTask(identifier)
        identifier = .invalid
    }
}
