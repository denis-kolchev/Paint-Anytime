import Combine
import Foundation

final class ToolSettings: ObservableObject {
    @Published var pencilStyle: PencilStyle {
        didSet {
            let availableStyle = AppReleaseFeatures.current.availableStyle(pencilStyle)
            if pencilStyle != availableStyle { pencilStyle = availableStyle }
            rememberDrawingInstrument()
            rememberInstrumentBeforeFill(previous: oldValue.instrument)
            guard pencilStyle != oldValue else { return }
            savedStyles[pencilStyle.instrument.rawValue] = pencilStyle
            propagateSynchronizedStyle()
            scheduleStylePersistence()
        }
    }
    @Published private(set) var synchronization = ToolSynchronization()

    @Published private(set) var blendingMode: ColorBlendingMode = .hybrid
    private static let blendingKey = "drawing.blending.v1"

    /// The tool the eraser toggle returns to.
    private(set) var lastDrawingInstrument: DrawingInstrument = .monoline
    private static let lastDrawingInstrumentKey = "drawing.lastDrawingInstrument.v1"
    var eraserToggleTarget: DrawingInstrument {
        pencilStyle.instrument == .eraser ? lastDrawingInstrument : .eraser
    }

    func toggleEraser() { selectInstrument(eraserToggleTarget) }

    /// The tool the fill toggle returns to: the one in hand when Fill was picked, the
    /// eraser included. Kept apart from `lastDrawingInstrument`, which Fill itself updates.
    private(set) var instrumentBeforeFill: DrawingInstrument = .monoline
    private static let instrumentBeforeFillKey = "drawing.instrumentBeforeFill.v1"
    var fillToggleTarget: DrawingInstrument {
        pencilStyle.instrument == .fill ? instrumentBeforeFill : .fill
    }

    func toggleFill() { selectInstrument(fillToggleTarget) }

    private func rememberInstrumentBeforeFill(previous: DrawingInstrument) {
        guard pencilStyle.instrument == .fill, previous != .fill, previous != instrumentBeforeFill else { return }
        instrumentBeforeFill = previous
        if persistsPreferences { preferences.defaults.set(previous.rawValue, forKey: Self.instrumentBeforeFillKey) }
    }

    /// The tool a picked color belongs to: the current one, or while the eraser or blur
    /// (which have no color of their own) is selected, the drawing tool used before it.
    private var colorTarget: DrawingInstrument {
        for instrument in [pencilStyle.instrument, lastDrawingInstrument]
            where instrument != .eraser && instrument != .blur { return instrument }
        return .monoline
    }

    /// The color the next stroke of a drawing tool will use.
    var drawingColor: SIMD4<Float> { style(for: colorTarget).color }

    /// Makes `color` the current drawing color even while the eraser or blur is selected,
    /// so switching back to the drawing tool does not bring back an older color.
    func setDrawingColor(_ color: SIMD4<Float>) {
        let target = colorTarget
        guard target != pencilStyle.instrument else {
            pencilStyle.color = color
            return
        }
        var style = savedStyles[target.rawValue] ?? .initial(for: target)
        style.color = color
        savedStyles[target.rawValue] = style
        if synchronization.color { synchronization.sharedColor = color }
        scheduleStylePersistence()
    }

    private func rememberDrawingInstrument() {
        let instrument = pencilStyle.instrument
        guard instrument != .eraser, instrument != lastDrawingInstrument else { return }
        lastDrawingInstrument = instrument
        if persistsPreferences { preferences.defaults.set(instrument.rawValue, forKey: Self.lastDrawingInstrumentKey) }
    }

    func setBlendingMode(_ mode: ColorBlendingMode) {
        guard mode != blendingMode else { return }
        blendingMode = mode
        pencilStyle.blendingMode = mode
        if persistsPreferences { preferences.defaults.set(mode.rawValue, forKey: Self.blendingKey) }
    }

    var maximumWidth: Float { pencilStyle.instrument.maximumWidth }

    func setSynchronizeWidth(_ enabled: Bool) {
        guard synchronization.width != enabled else { return }
        synchronization.width = enabled
        synchronizationChanged()
    }

    func setSynchronizeColor(_ enabled: Bool) {
        guard synchronization.color != enabled else { return }
        synchronization.color = enabled
        synchronizationChanged()
    }

    func setSynchronizeOpacity(_ enabled: Bool) {
        guard synchronization.opacity != enabled else { return }
        synchronization.opacity = enabled
        synchronizationChanged()
    }

    private func synchronizationChanged() {
        // Enabling synchronization uses the current tool as the starting value.
        propagateSynchronizedStyle()
        scheduleStylePersistence()
    }

    private func propagateSynchronizedStyle() {
        guard synchronization.width || synchronization.color || synchronization.opacity else { return }
        var updated = synchronization
        if updated.width { updated.sharedWidth = pencilStyle.width }
        if updated.color && pencilStyle.instrument != .eraser && pencilStyle.instrument != .blur {
            updated.sharedColor = pencilStyle.color
        }
        if updated.opacity && pencilStyle.instrument != .eraser && pencilStyle.instrument != .blur {
            updated.sharedOpacity = pencilStyle.effectiveOpacity
        }
        // Publish once, and only if shared values actually changed.
        if updated != synchronization { synchronization = updated }
        for instrument in DrawingInstrument.allCases {
            var style = savedStyles[instrument.rawValue] ?? .initial(for: instrument)
            if synchronization.width { style.width = synchronization.sharedWidth }
            if synchronization.color && instrument != .eraser && instrument != .blur { style.color = synchronization.sharedColor }
            if synchronization.opacity && instrument != .eraser && instrument != .blur { style.opacity = synchronization.sharedOpacity }
            savedStyles[instrument.rawValue] = style
        }
    }

    private var pendingStyleSave: Task<Void, Never>?
    private var stylePreferencesDirty = false

    private func scheduleStylePersistence() {
        guard persistsPreferences else { return }
        stylePreferencesDirty = true
        pendingStyleSave?.cancel()
        pendingStyleSave = Task { @MainActor [weak self] in
            do { try await Task.sleep(for: .milliseconds(250)) }
            catch { return }
            guard !Task.isCancelled else { return }
            self?.flushStylePreferences()
        }
    }

    /// Flush when leaving settings or going inactive, even during a Crown gesture.
    func flushStylePreferences() {
        pendingStyleSave?.cancel()
        pendingStyleSave = nil
        guard stylePreferencesDirty,
              preferences.save(styles: savedStyles, synchronization: synchronization,
                               instrument: pencilStyle.instrument) else { return }
        stylePreferencesDirty = false
    }

    private let preferences: ToolPreferencesStore
    private let persistsPreferences: Bool
    private var savedStyles: [Int: PencilStyle]
    init(defaults: UserDefaults = .standard, persistsPreferences: Bool = true) {
        self.preferences = ToolPreferencesStore(defaults: defaults)
        self.persistsPreferences = persistsPreferences
        if !persistsPreferences {
            savedStyles = [:]
            pencilStyle = .initial(for: .monoline)
            return
        }
        let restoredBlendingMode = defaults.string(forKey: Self.blendingKey).flatMap(ColorBlendingMode.init(rawValue:)) ?? .hybrid
        blendingMode = restoredBlendingMode
        let decoded = preferences.styles
        savedStyles = decoded
        let restoredSynchronization = preferences.synchronization
        let savedInstrument = preferences.instrument
        let instrument = AppReleaseFeatures.current.allows(savedInstrument) ? savedInstrument : .monoline
        if instrument != .eraser {
            lastDrawingInstrument = instrument
        } else if let raw = defaults.object(forKey: Self.lastDrawingInstrumentKey) as? Int,
                  let previous = DrawingInstrument(rawValue: raw), previous != .eraser,
                  AppReleaseFeatures.current.allows(previous) {
            lastDrawingInstrument = previous
        }
        if let raw = defaults.object(forKey: Self.instrumentBeforeFillKey) as? Int,
           let previous = DrawingInstrument(rawValue: raw), previous != .fill,
           AppReleaseFeatures.current.allows(previous) {
            instrumentBeforeFill = previous
        }
        var restored = decoded[instrument.rawValue] ?? .initial(for: instrument)
        restored.blendingMode = restoredBlendingMode
        if !restored.width.isFinite { restored.width = instrument.defaultWidth }
        restored.width = min(instrument.maximumWidth, max(1, restored.width))
        if restoredSynchronization.width { restored.width = restoredSynchronization.sharedWidth }
        if restoredSynchronization.color && instrument != .eraser && instrument != .blur { restored.color = restoredSynchronization.sharedColor }
        if restoredSynchronization.opacity && instrument != .eraser && instrument != .blur { restored.opacity = restoredSynchronization.sharedOpacity }
        synchronization = restoredSynchronization
        pencilStyle = AppReleaseFeatures.current.availableStyle(restored)
    }

    func selectInstrument(_ instrument: DrawingInstrument) {
        guard AppReleaseFeatures.current.allows(instrument), instrument != pencilStyle.instrument else { return }
        pencilStyle = style(for: instrument)
    }

    /// The style `selectInstrument` would apply, for previews prepared ahead of a switch.
    func style(for instrument: DrawingInstrument) -> PencilStyle {
        if instrument == pencilStyle.instrument { return pencilStyle }
        var style = savedStyles[instrument.rawValue] ?? .initial(for: instrument)
        if synchronization.width { style.width = synchronization.sharedWidth }
        else { style.width = min(instrument.maximumWidth, max(1, style.width)) }
        if synchronization.color && instrument != .eraser && instrument != .blur { style.color = synchronization.sharedColor }
        if synchronization.opacity && instrument != .eraser && instrument != .blur { style.opacity = synchronization.sharedOpacity }
        style.blendingMode = blendingMode
        return AppReleaseFeatures.current.availableStyle(style)
    }

}

struct ToolSynchronization: Codable, Equatable {
    var width = true
    var color = true
    var opacity = true
    var sharedOpacity: Float = 1
    var sharedWidth: Float = 4
    var sharedColor = SIMD4<Float>(0, 0, 0, 1)

    init() {}

    private enum CodingKeys: String, CodingKey {
        case width, color, opacity, sharedWidth, sharedColor, sharedOpacity
    }

    init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        width = try values.decodeIfPresent(Bool.self, forKey: .width) ?? true
        color = try values.decodeIfPresent(Bool.self, forKey: .color) ?? true
        opacity = try values.decodeIfPresent(Bool.self, forKey: .opacity) ?? true
        sharedWidth = try values.decodeIfPresent(Float.self, forKey: .sharedWidth) ?? 4
        sharedColor = try values.decodeIfPresent(SIMD4<Float>.self, forKey: .sharedColor) ?? SIMD4(0, 0, 0, 1)
        let decoded = try values.decodeIfPresent(Float.self, forKey: .sharedOpacity) ?? 1
        sharedOpacity = decoded.isFinite ? min(1, max(0, decoded)) : 1
    }
}
