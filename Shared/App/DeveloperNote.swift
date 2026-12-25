import Foundation
import StoreKit

/// A few pages from the developer for TestFlight testers: who makes the app, a request to
/// support it on the App Store, and where to send ideas.
///
/// When they are shown:
/// - On the watch, first after the first-launch tour, once at least one lesson was completed
///   in it. Declining the tour, or leaving the first lesson unfinished, shows nothing yet.
/// - Then at launch, after `intervalsInDaysOfUse` days of use since the last showing:
///   3, then 7, then 14, then every 30. A day of use is a calendar day on which the app
///   became active; days away from the app do not count. Pages never shown (no tour,
///   or the iPhone, which has none) follow the first interval from the first day of use.
/// - New builds do not show them again by themselves.
enum DeveloperNote {
    static let supportEmail = "paintanytime.app@gmail.com"
    static let issuesURL = URL(string: "https://github.com/denis-kolchev/Paint-Anytime/issues")!
    static let appStoreURL = URL(string: "https://apps.apple.com/app/id6816100087")!

    /// Development started on 18 September 2026, in the person's own time zone.
    static let startOfDevelopment: Date = {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = .current
        return calendar.date(from: DateComponents(year: 2026, month: 9, day: 18)) ?? .distantPast
    }()

    /// Days of use before the next showing: the first entry after the first showing (or
    /// before any), the last one repeating.
    static let intervalsInDaysOfUse = [3, 7, 14, 30]

    private static let shownCountKey = "developerNote.shownCount"
    private static let usageDaysKey = "developerNote.usageDays"
    private static let lastShownDayKey = "developerNote.lastShownDay"
    /// Earlier builds showed the pages once per build and stored only that build.
    private static let legacyShownBuildKey = "developerNote.shownBuild"
    private static let testFlightKeyPrefix = "developerNote.isTestFlight."

    static var build: String {
        Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? "0"
    }

    static var version: String {
        Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "1.0"
    }

    /// Whether this install came from TestFlight. Debug builds count, so the pages can be
    /// previewed from Xcode. App Review also runs in the sandbox and sees the pages.
    static func isTestFlight(defaults: UserDefaults = .standard) async -> Bool {
        #if DEBUG
        return true
        #else
        // The source of an install does not change within a build; ask StoreKit once.
        let key = testFlightKeyPrefix + build
        if defaults.object(forKey: key) != nil { return defaults.bool(forKey: key) }
        do {
            let transaction: AppTransaction
            switch try await AppTransaction.shared {
            case .verified(let value): transaction = value
            // Only decides whether to show a note; the signature does not matter here.
            case .unverified(let value, _): transaction = value
            }
            let isTestFlight = transaction.environment == .sandbox
            defaults.set(isTestFlight, forKey: key)
            return isTestFlight
        } catch {
            // Offline or unavailable: show nothing and ask again on the next launch.
            return false
        }
        #endif
    }

    /// How many times the pages were read through. Pages read under the old once-per-build
    /// rule count as the first showing.
    static func shownCount(defaults: UserDefaults = .standard) -> Int {
        if defaults.object(forKey: shownCountKey) == nil,
           defaults.string(forKey: legacyShownBuildKey) != nil { return 1 }
        return defaults.integer(forKey: shownCountKey)
    }

    static func requiredDaysOfUse(shownCount: Int) -> Int {
        intervalsInDaysOfUse[min(max(shownCount - 1, 0), intervalsInDaysOfUse.count - 1)]
    }

    /// Counts today as a day of use. The day the pages were shown does not count.
    static func recordActiveDay(now: Date = .now, defaults: UserDefaults = .standard) {
        let day = dayString(now)
        guard defaults.string(forKey: lastShownDayKey) != day else { return }
        var days = defaults.stringArray(forKey: usageDaysKey) ?? []
        guard !days.contains(day) else { return }
        days.append(day)
        defaults.set(days, forKey: usageDaysKey)
    }

    /// True at launch in a TestFlight build once enough days of use have passed.
    static func isDue(defaults: UserDefaults = .standard) async -> Bool {
        let days = (defaults.stringArray(forKey: usageDaysKey) ?? []).count
        guard days >= requiredDaysOfUse(shownCount: shownCount(defaults: defaults)) else { return false }
        return await isTestFlight(defaults: defaults)
    }

    /// True in a TestFlight build whose pages were never shown: the first-launch tour
    /// then ends with them, if a lesson was completed in it.
    static func isDueAfterTutorial(defaults: UserDefaults = .standard) async -> Bool {
        guard shownCount(defaults: defaults) == 0 else { return false }
        return await isTestFlight(defaults: defaults)
    }

    /// Called after the last page, so pages left mid-way are not counted as shown.
    /// Starts counting days of use toward the next showing.
    static func markShown(now: Date = .now, defaults: UserDefaults = .standard) {
        defaults.set(shownCount(defaults: defaults) + 1, forKey: shownCountKey)
        defaults.set([String](), forKey: usageDaysKey)
        defaults.set(dayString(now), forKey: lastShownDayKey)
        defaults.removeObject(forKey: legacyShownBuildKey)
    }

    /// Debug Start over: as on a new install, the pages wait for a lesson in the tour.
    static func reset(defaults: UserDefaults = .standard) {
        for key in [shownCountKey, usageDaysKey, lastShownDayKey, legacyShownBuildKey] {
            defaults.removeObject(forKey: key)
        }
    }

    #if DEBUG
    /// Debug builds: days of use counted toward the next showing, and how many it needs.
    static func debugProgress(defaults: UserDefaults = .standard) -> (days: Int, required: Int) {
        ((defaults.stringArray(forKey: usageDaysKey) ?? []).count,
         requiredDaysOfUse(shownCount: shownCount(defaults: defaults)))
    }

    /// Debug builds: counts one more day of use without waiting a day. The next launch
    /// shows the pages once enough days have been added.
    static func debugAddDayOfUse(defaults: UserDefaults = .standard) {
        var days = defaults.stringArray(forKey: usageDaysKey) ?? []
        days.append("debug-\(UUID().uuidString)")
        defaults.set(days, forKey: usageDaysKey)
    }
    #endif

    private static func dayString(_ date: Date) -> String {
        let parts = Calendar.current.dateComponents([.year, .month, .day], from: date)
        return "\(parts.year ?? 0)-\(parts.month ?? 0)-\(parts.day ?? 0)"
    }

    static func hello(in code: String = AppLanguage.currentCode) -> String {
        L10n.text("Hi! I'm Denis Kolchev.", in: code)
    }

    /// "I've been making Paint Anytime for 3.5 months.", counted to `now`.
    static func developmentTime(now: Date = Date(), in code: String = AppLanguage.currentCode) -> String {
        let duration = DevelopmentDuration(from: startOfDevelopment, to: now)
        return L10n.format(in: code, "I've been making Paint Anytime for %@.", duration.text(in: code))
    }

    /// Why the time matters: the work behind the app, before the request to support it.
    static func effort(in code: String = AppLanguage.currentCode) -> String {
        L10n.text("Every brush, tool and lesson in it took many hours of work.", in: code)
    }

    static func supportRequest(in code: String = AppLanguage.currentCode) -> String {
        L10n.text("This is a free TestFlight beta. If you enjoy Paint Anytime, please buy it on the App Store: that lets me keep working on it.", in: code)
    }

    static func feedbackRequest(in code: String = AppLanguage.currentCode) -> String {
        L10n.text("Want something added or fixed? Email me or open an issue on GitHub.", in: code)
    }

    /// A draft addressed to the developer; the subject names the build being tested.
    static var mailURL: URL? {
        var components = URLComponents()
        components.scheme = "mailto"
        components.path = supportEmail
        components.queryItems = [
            URLQueryItem(name: "subject", value: "Paint Anytime \(version) (\(build)) — TestFlight")
        ]
        return components.url
    }
}

/// Time since the start of development, rounded to the nearest half month.
struct DevelopmentDuration: Equatable {
    /// At least one: the shortest duration reads as half a month.
    let halfMonths: Int

    init(halfMonths: Int) {
        self.halfMonths = max(1, halfMonths)
    }

    /// Whole calendar months, then the part of the next month already passed.
    init(from start: Date, to end: Date, calendar: Calendar = .current) {
        let months = max(0, calendar.dateComponents([.month], from: start, to: end).month ?? 0)
        var fraction = 0.0
        if let monthStart = calendar.date(byAdding: .month, value: months, to: start),
           let monthEnd = calendar.date(byAdding: .month, value: months + 1, to: start) {
            let length = monthEnd.timeIntervalSince(monthStart)
            if length > 0 { fraction = min(1, max(0, end.timeIntervalSince(monthStart) / length)) }
        }
        self.init(halfMonths: Int(((Double(months) + fraction) * 2).rounded()))
    }

    var years: Int { halfMonths / 24 }
    /// Months after the whole years, in halves: 7 is 3.5 months.
    var remainingHalfMonths: Int { halfMonths % 24 }

    /// "3.5 months", "1 year and 2 months", in the language `code`.
    func text(in code: String) -> String {
        let locale = Locale(identifier: code)
        var parts: [String] = []
        if years > 0 {
            parts.append(L10n.counted("\(years) years", in: code))
        }
        let halves = remainingHalfMonths
        if halves == 1 {
            parts.append(L10n.text("half a month", in: code))
        } else if halves % 2 == 1 {
            let number = (Double(halves) / 2).formatted(.number.precision(.fractionLength(1)).locale(locale))
            parts.append(L10n.format(in: code, "%@ months (fraction)", number))
        } else if halves > 0 {
            parts.append(L10n.counted("\(halves / 2) months", in: code))
        }
        return parts.formatted(.list(type: .and).locale(locale))
    }
}
