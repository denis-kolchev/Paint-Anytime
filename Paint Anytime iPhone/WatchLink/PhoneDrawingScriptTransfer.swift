import Foundation
import WatchConnectivity

@MainActor
enum PhoneDrawingScriptTransfer {
    static func send(_ url: URL) throws {
        let access = url.startAccessingSecurityScopedResource()
        defer { if access { url.stopAccessingSecurityScopedResource() } }
        let script = try DrawingScript.read(url)
        guard WCSession.isSupported() else {
            throw DrawingScript.Invalid.message("Apple Watch transfer is unavailable on this device.")
        }
        let session = WCSession.default
        guard session.activationState == .activated, session.isPaired, session.isWatchAppInstalled else {
            throw DrawingScript.Invalid.message("Connect your Apple Watch and install Paint Anytime before importing a drawing script.")
        }
        let folder = try FileManager.default.url(for: .applicationSupportDirectory,
            in: .userDomainMask, appropriateFor: nil, create: true)
            .appendingPathComponent("OutgoingDrawingScripts", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let copy = folder.appendingPathComponent(UUID().uuidString).appendingPathExtension("json")
        try JSONEncoder().encode(script).write(to: copy, options: .atomic)
        session.transferFile(copy, metadata: [DrawingScript.transferKey: true])
    }
}
