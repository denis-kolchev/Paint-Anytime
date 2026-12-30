import Combine
import Foundation

@MainActor
final class DrawingScriptInbox: ObservableObject {
    static let shared = DrawingScriptInbox()
    @Published private(set) var script: DrawingScript?
    @Published private(set) var error: String?

    private static func location() throws -> URL {
        let directory = try FileManager.default.url(for: .applicationSupportDirectory,
            in: .userDomainMask, appropriateFor: nil, create: true)
        return directory.appendingPathComponent("DrawingScript.json")
    }

    private init() {
        do {
            let url = try Self.location()
            if FileManager.default.fileExists(atPath: url.path) { script = try DrawingScript.read(url) }
        } catch { self.error = error.localizedDescription }
    }

    func receive(_ result: Result<Data, Error>) {
        do {
            let data = try result.get()
            let incoming = try DrawingScript.decode(data)
            try data.write(to: Self.location(), options: .atomic)
            script = incoming
            error = nil
        } catch { self.error = error.localizedDescription }
    }
}
