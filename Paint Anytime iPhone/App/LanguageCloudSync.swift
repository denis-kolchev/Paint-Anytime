import Foundation

/// Carries the in-app language between the user's iPhone and iPad through iCloud
/// key-value storage. The iPad cannot pair with the watch, so the iPhone republishes
/// the watch's language here; a choice made in either app's More menu goes the same way.
@MainActor
final class LanguageCloudSync {
    static let shared = LanguageCloudSync()

    private static let cloudKey = "app.language"
    /// The language the watch shared last, so an unchanged watch context does not
    /// undo a language picked on the iPhone afterwards.
    private static let lastWatchCodeKey = "app.language.lastFromWatch"

    private let store = NSUbiquitousKeyValueStore.default
    private var observer: NSObjectProtocol?

    private init() {}

    func start() {
        guard observer == nil else { return }
        observer = NotificationCenter.default.addObserver(
            forName: NSUbiquitousKeyValueStore.didChangeExternallyNotification,
            object: store, queue: .main
        ) { _ in
            MainActor.assumeIsolated { LanguageCloudSync.shared.adoptCloudLanguage() }
        }
        store.synchronize()
        adoptCloudLanguage()
    }

    /// Asks iCloud for newer values, for example when the app becomes active.
    func refresh() {
        store.synchronize()
        adoptCloudLanguage()
    }

    /// A language picked in this app: applies it here and on the user's other devices.
    func choose(_ code: String) {
        guard AppLanguage.isSupported(code) else { return }
        apply(code)
        store.set(code, forKey: Self.cloudKey)
    }

    /// A language shared by the watch. It wins only when the watch's choice changed.
    func receiveFromWatch(_ code: String) {
        guard AppLanguage.isSupported(code),
              UserDefaults.standard.string(forKey: Self.lastWatchCodeKey) != code else { return }
        UserDefaults.standard.set(code, forKey: Self.lastWatchCodeKey)
        choose(code)
    }

    private func adoptCloudLanguage() {
        guard let code = store.string(forKey: Self.cloudKey), AppLanguage.isSupported(code) else { return }
        apply(code)
    }

    /// The app root observes this default through @AppStorage.
    private func apply(_ code: String) {
        guard UserDefaults.standard.string(forKey: AppLanguage.storageKey) != code else { return }
        UserDefaults.standard.set(code, forKey: AppLanguage.storageKey)
    }
}
