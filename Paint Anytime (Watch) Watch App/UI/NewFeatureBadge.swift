import SwiftUI

/// Features of the current release, drawn in gold with a "New" capsule until first used.
/// A fresh install, an update from an earlier release and debug Start over all begin with
/// every feature new: only using one marks it seen. For the next release replace the cases,
/// `release` and the storage key; a build of any other version shows no badges at all.
enum NewFeature: String, CaseIterable {
    /// More → Tools → Text.
    case text
    /// More → Canvas → Canvas editor → the Free camera card.
    case freeCameraLayout
    /// Layers → ⋯ → Select: picking several layers. Its panel's buttons are features of
    /// their own, so they stay gold after selection mode is first opened; Delete is not new.
    case layerSelection
    /// Layers → ⋯ → Select → the eye: hide or show the selected layers.
    case layerGroupVisibility
    /// Layers → ⋯ → Select → Duplicate.
    case layerDuplicate
    /// Layers → ⋯ → Select → Merge.
    case layerMerge
    /// Layers → ⋯ → Rename.
    case layerRename
    /// Layers → swipe a card sideways, or ⋯ → Select → the mask button: clipping mask.
    case clippingMask
    /// Gallery → photo → bottom ⋯ → Timelapse.
    case galleryTimelapse
    /// Gallery → photo → top ✎ → Rename.
    case photoRename
    /// Palettes → ⓘ → the name row.
    case paletteRename

    static let release = "1.3"
    static let storageKey = "newFeatures.seen.1.3"

    /// Only the release that ships these features marks them.
    static let isReleaseCurrent: Bool = {
        let version = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? ""
        return version.split(separator: ".").prefix(2).joined(separator: ".") == release
    }()

    /// `seen` is the stored value, read through `@AppStorage(NewFeature.storageKey)`
    /// so the badge disappears everywhere as soon as the feature is used.
    func isNew(in seen: String) -> Bool {
        Self.isReleaseCurrent && !seen.split(separator: ",").contains { $0 == rawValue }
    }

    /// Layers → ⋯ → Select and the new buttons of its panel.
    static let layerSelectionPanel: [NewFeature] = [
        .layerSelection, .layerGroupVisibility, .clippingMask, .layerDuplicate, .layerMerge,
    ]

    static func anyNew(_ features: [NewFeature], in seen: String) -> Bool {
        features.contains { $0.isNew(in: seen) }
    }

    func markSeen(defaults: UserDefaults = .standard) {
        let stored = defaults.string(forKey: Self.storageKey) ?? ""
        guard isNew(in: stored) else { return }
        defaults.set(stored.isEmpty ? rawValue : stored + "," + rawValue, forKey: Self.storageKey)
    }

    /// Start over shows every feature as new again, as on a new install.
    static func resetAll(defaults: UserDefaults = .standard) {
        defaults.removeObject(forKey: storageKey)
    }
}

extension Color {
    /// The gold of new features.
    static let newFeatureGold = Color(red: 1.0, green: 0.79, blue: 0.24)
}

/// The "New" capsule at the end of a menu row.
struct NewFeatureBadge: View {
    @AppStorage(AppLanguage.storageKey) private var languageCode = AppLanguage.defaultCode

    var body: some View {
        Text(L10n.text("New").uppercased(with: Locale(identifier: AppLanguage.currentCode)))
            .font(.system(size: 10, weight: .heavy))
            .lineLimit(1)
            .fixedSize()
            .foregroundStyle(.black)
            .padding(.horizontal, 5)
            .padding(.vertical, 2)
            .background(Capsule().fill(Color.newFeatureGold))
            .accessibilityHidden(true)
    }
}

/// A menu row of a new feature, or of a page that holds one: gold, with "New" at its end.
/// Without a new feature the row is left exactly as it was.
struct NewFeatureRow: ViewModifier {
    let isNew: Bool

    @ViewBuilder
    func body(content: Content) -> some View {
        if isNew {
            HStack(spacing: 4) {
                content
                    .foregroundStyle(Color.newFeatureGold)
                Spacer(minLength: 0)
                NewFeatureBadge()
            }
            .accessibilityElement(children: .combine)
            .accessibilityValue(L10n.text("New"))
        } else {
            content
        }
    }
}

/// An icon-only control of a new feature, or a collapsed panel that holds one:
/// gold, with a gold dot at its top-trailing corner. Icons have no room for the word.
struct NewFeatureMark: ViewModifier {
    let isNew: Bool
    /// The dot's offset in from the icon's corner.
    var inset: CGFloat = 7

    @ViewBuilder
    func body(content: Content) -> some View {
        if isNew {
            content
                .foregroundStyle(Color.newFeatureGold)
                .overlay(alignment: .topTrailing) {
                    Circle()
                        .fill(Color.newFeatureGold)
                        .frame(width: 6, height: 6)
                        .padding(inset)
                        .allowsHitTesting(false)
                        .accessibilityHidden(true)
                }
        } else {
            content
        }
    }
}

extension View {
    func newFeatureRow(_ isNew: Bool) -> some View {
        modifier(NewFeatureRow(isNew: isNew))
    }

    func newFeatureMark(_ isNew: Bool, inset: CGFloat = 7) -> some View {
        modifier(NewFeatureMark(isNew: isNew, inset: inset))
    }

    /// Marks the feature seen as soon as its control is tapped, alongside the control's
    /// own action. For a `TextFieldLink` this is the moment its input opens: a name the
    /// person then cancels still counts as having tried the feature.
    func marksNewFeatureSeen(_ feature: NewFeature) -> some View {
        simultaneousGesture(TapGesture().onEnded { feature.markSeen() })
    }
}
