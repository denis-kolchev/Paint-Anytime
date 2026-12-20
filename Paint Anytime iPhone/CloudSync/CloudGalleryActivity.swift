import Foundation
import Observation

/// What iCloud is bringing into the gallery right now, for the gallery's indicator.
/// An iPad gets every drawing this way, and in the background nothing showed whether
/// anything was coming at all.
@MainActor
@Observable
final class CloudGalleryActivity {
    static let shared = CloudGalleryActivity()

    /// A fetch has run long enough to say so; most fetches find nothing and end at once.
    private(set) var isChecking = false
    /// Drawings fetched from iCloud and being added to the gallery, with their progress.
    private(set) var incoming = IncomingDrawingsState()

    var isActive: Bool { isChecking || !incoming.isEmpty }

    @ObservationIgnored private var checkingDelay: Task<Void, Never>?
    @ObservationIgnored private var fetches = 0

    private init() {}

    func fetchStarted() {
        fetches += 1
        guard fetches == 1 else { return }
        checkingDelay?.cancel()
        checkingDelay = Task { [weak self] in
            // A fetch with new drawings downloads their assets first, which takes a while;
            // one that finds nothing is over before this and shows nothing.
            try? await Task.sleep(for: .seconds(1.5))
            guard !Task.isCancelled, let self, self.fetches > 0 else { return }
            self.isChecking = true
        }
    }

    func fetchEnded() {
        fetches = max(0, fetches - 1)
        guard fetches == 0 else { return }
        checkingDelay?.cancel()
        checkingDelay = nil
        if isChecking { isChecking = false }
    }

    /// Drawings already downloaded are being written; each starts at no progress.
    func beginAdding(_ names: [String]) {
        var state = incoming
        for name in names where !state.names.contains(name) {
            state.names.append(name)
            state.progress[name] = 0
        }
        incoming = state
    }

    func setPreview(_ data: Data, for name: String) {
        guard incoming.names.contains(name) else { return }
        incoming.previews[name] = data
    }

    func added(_ name: String) {
        guard incoming.names.contains(name) else { return }
        incoming.progress[name] = 1
    }

    /// The batch is in the gallery; its drawings now show as tiles.
    func finishAdding(_ names: [String]) {
        var state = incoming
        state.names.removeAll { names.contains($0) }
        for name in names {
            state.previews[name] = nil
            state.progress[name] = nil
        }
        incoming = state
    }
}
