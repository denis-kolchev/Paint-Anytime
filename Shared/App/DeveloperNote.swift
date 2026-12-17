import Foundation
import StoreKit

/// A few pages from the developer for TestFlight testers: who makes the app, a request to
/// support it on the App Store, and where to send ideas. Shown once per build, before the app.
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

    private static let shownBuildKey = "developerNote.shownBuild"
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

    /// True for a TestFlight build whose pages have not been read through yet.
    static func isDue(defaults: UserDefaults = .standard) async -> Bool {
        guard defaults.string(forKey: shownBuildKey) != build else { return false }
        return await isTestFlight(defaults: defaults)
    }

    /// Called after the last page, so a launch interrupted mid-way shows the pages again.
    static func markShown(defaults: UserDefaults = .standard) {
        defaults.set(build, forKey: shownBuildKey)
    }

    /// Debug Start over: the pages open the first-launch questions again.
    static func reset(defaults: UserDefaults = .standard) {
        defaults.removeObject(forKey: shownBuildKey)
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
