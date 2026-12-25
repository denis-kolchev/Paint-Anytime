import Foundation

/// The "What's New" screen, shown once per release. People who update from an earlier
/// release see it at launch, before the editor. A fresh install goes through the welcome
/// flow first; leaving it (tour finished or not) defers the screen to the first tap on More,
/// Layers or the brush editor, so the canvas the iris opens onto stays the person's own.
/// Help keeps it for a second look. For the next release replace `release`, both keys and
/// `items`; a build of any other version shows nothing on its own.
enum WhatsNew {
    static let release = NewFeature.release
    static let storageKey = "whatsNew.shown.1.3"
    /// Set when the welcome flow ends in an app installed with this release.
    static let firstTapKey = "whatsNew.onFirstTap.1.3"

    struct Item: Identifiable {
        let symbol: String
        /// Localization keys.
        let title: String
        let detail: String
        var id: String { title }
    }

    static let items: [Item] = [
        Item(symbol: "textformat", title: "Text",
             detail: "Add words to your drawing, on several lines if you like."),
        Item(symbol: "square.3.layers.3d", title: "Layer groups",
             detail: "Select several layers to hide, duplicate or merge them at once."),
        Item(symbol: "arrow.turn.left.down", title: "Clipping mask",
             detail: "Swipe a layer sideways to draw only inside the layer below."),
        Item(symbol: "film", title: "Timelapse",
             detail: "Replay how a drawing was made right in the gallery, and save it as a video on iPhone."),
        Item(symbol: "character.cursor.ibeam", title: "Rename",
             detail: "Give your own names to layers, photos and palettes."),
        Item(symbol: "camera.viewfinder", title: "Free camera",
             detail: "Arrange the controls of the free camera your way in the canvas editor."),
        Item(symbol: "bolt", title: "Faster and smoother",
             detail: "The gallery, textured brushes and references respond more quickly."),
    ]

    /// Due at a launch of this release in an app that was already set up before it
    /// (the welcome flag survives the update from 1.2.x), until it has been shown once.
    /// A fresh install waits for its first tap instead. Read synchronously at launch,
    /// so the editor never shows for a frame before it.
    static func isDue(defaults: UserDefaults = .standard) -> Bool {
        NewFeature.isReleaseCurrent
            && defaults.bool(forKey: OnboardingController.completionKey)
            && !defaults.bool(forKey: firstTapKey)
            && !defaults.bool(forKey: storageKey)
    }

    /// Due at the first tap on More, Layers or the brush editor after the welcome flow
    /// of a fresh install, until it has been shown once.
    static func isDueOnFirstTap(defaults: UserDefaults = .standard) -> Bool {
        NewFeature.isReleaseCurrent
            && defaults.bool(forKey: firstTapKey)
            && !defaults.bool(forKey: storageKey)
    }

    /// The welcome flow has ended: a screen not yet shown waits for the first tap.
    static func deferToFirstTap(defaults: UserDefaults = .standard) {
        guard !defaults.bool(forKey: storageKey) else { return }
        defaults.set(true, forKey: firstTapKey)
    }

    static func markShown(defaults: UserDefaults = .standard) {
        defaults.set(true, forKey: storageKey)
    }

    /// Debug Start over: the screen is due again as on a new install.
    static func resetForNewInstall(defaults: UserDefaults = .standard) {
        defaults.removeObject(forKey: storageKey)
        defaults.removeObject(forKey: firstTapKey)
    }

    #if DEBUG
    /// Debug builds: the next launch shows the screen again, as after an update.
    static func debugReset(defaults: UserDefaults = .standard) {
        resetForNewInstall(defaults: defaults)
    }

    /// Debug builds: the next tap on More, Layers or the brush editor shows the screen,
    /// as after the welcome flow of a new install.
    static func debugResetToFirstTap(defaults: UserDefaults = .standard) {
        defaults.removeObject(forKey: storageKey)
        defaults.set(true, forKey: firstTapKey)
    }
    #endif
}
