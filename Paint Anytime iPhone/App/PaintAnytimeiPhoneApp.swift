import SwiftUI

@main
struct PaintAnytimeiPhoneApp: App {
    @StateObject private var photoInbox = WatchPhotoInbox.shared
    @Environment(\.scenePhase) private var scenePhase
    /// Written when the watch shares its language; until then the system language applies.
    @AppStorage(AppLanguage.storageKey) private var languageCode = AppLanguage.defaultCode

    init() {
        // WatchConnectivity launches the app in the background to deliver a file, such as a
        // timelapse request, and no scene connects then: the session starts here too, not
        // only from the window's task. Starting twice is ignored.
        WatchPhotoInbox.shared.start()
    }

    var body: some Scene {
        let code = AppLanguage.resolvedSavedCode(languageCode, preferences: Locale.preferredLanguages)
        let language = Locale.Language(identifier: code)
        return WindowGroup {
            PhoneHomeView(photoInbox: photoInbox)
                .modifier(SketchAssistSheet(assist: PhoneSketchAssist.shared))
                .modifier(PhoneTimelapseOffer(inbox: PhoneTimelapseInbox.shared))
                .environment(\.locale, Locale(identifier: code))
                .typesettingLanguage(.explicit(language))
                .environment(\.layoutDirection, language.characterDirection == .rightToLeft ? .rightToLeft : .leftToRight)
                .task { photoInbox.start() }
                .onChange(of: scenePhase) { _, phase in
                    if phase == .active {
                        photoInbox.refresh(); photoInbox.synchronize()
                        PhoneSketchAssist.shared.publishAvailability()
                        PhoneSketchAssist.shared.reportProgressIfOnScreen()
                        // Requests left by a launch whose background time ran out, then any finished video.
                        PhoneTimelapseInbox.shared.processPending()
                        PhoneTimelapseInbox.shared.offerNext()
                    }
                }
        }
    }
}
