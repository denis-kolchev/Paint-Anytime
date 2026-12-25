import Foundation

/// Decodes the stored layout once per distinct value. Views read the layout many
/// times per body evaluation; comparing the small stored Data is far cheaper than
/// JSON decoding. Not observable: it memoizes a value SwiftUI already tracks.
final class CanvasControlLayoutCache {
    private let kind: CanvasLayoutKind
    private var data: Data?
    private var layout: CanvasControlLayout?

    init(kind: CanvasLayoutKind = .canvas) {
        self.kind = kind
    }

    func layout(for data: Data) -> CanvasControlLayout? {
        if data != self.data {
            self.data = data
            layout = CanvasControlLayout.decode(data, kind: kind)
        }
        return layout
    }
}

/// The screens whose controls the canvas editor arranges: the canvas itself and the
/// free camera (Digital Crown zoom, eyedropper). Both use the same six slots.
enum CanvasLayoutKind: String, CaseIterable, Identifiable {
    case canvas, camera

    var id: String { rawValue }

    var title: String {
        switch self {
        case .canvas: "Canvas"
        case .camera: "Free camera"
        }
    }

    /// The built-in controls of this screen, spelled out as a layout.
    var original: CanvasControlLayout {
        switch self {
        case .canvas: .original
        case .camera: .cameraOriginal
        }
    }

    /// Actions whose last copy the editor never lets leave the screen. The canvas keeps
    /// More, Undo and Redo; the free camera keeps its ✓, the only way back to drawing
    /// besides the tools that leave it.
    var requiredActions: [CanvasQuickAction] {
        switch self {
        case .canvas: [.more, .undo, .redo]
        case .camera: [.finishCamera]
        }
    }
}

/// Slots: 0 top right, 1...4 bottom row, 5 top left. Version 1 stored only
/// the first five and kept More fixed at the top left.
struct CanvasControlLayout: Codable, Equatable {
    static let storageKey = "watch.canvasControlLayout.v1"
    static let enabledKey = "watch.canvasControlLayout.enabled"
    /// The free camera's layout. Empty means its built-in eyedropper and ✓; it needs no
    /// enabled flag, since saving the built-in controls stores nothing.
    static let cameraStorageKey = "watch.cameraControlLayout.v1"
    static let topLeadingSlot = 5
    var version = 2
    var slots: [CanvasControlAssignment]

    static let standard = CanvasControlLayout(slots: [
        .single(.brush), .group([.clear, .save, .lasso]),
        .single(.undo), .single(.redo), .single(.layers), .single(.more)
    ])

    /// The built-in canvas: two expandable menus and an empty bottom row.
    /// Saving exactly this restores the built-in controls themselves.
    static let original = CanvasControlLayout(slots: [
        .group([.brush, .undo, .redo, .closeMorph], icon: "paintbrush.pointed"),
        .single(.nothing), .single(.nothing), .single(.nothing), .single(.nothing),
        .group([.more, .save, .lasso, .layers, .clear], icon: "doc.badge.gearshape")
    ])

    /// The free camera's built-in controls: the eyedropper top left, ✓ top right.
    static let cameraOriginal = CanvasControlLayout(slots: [
        .single(.finishCamera), .single(.nothing), .single(.nothing), .single(.nothing), .single(.nothing),
        .single(.eyedropper)
    ])

    /// More is the only way into settings, so at least one slot must offer it.
    var containsMore: Bool { slots.contains { $0.actions.contains(.more) } }

    /// Whether a stored layout of this kind can be shown: the canvas needs More, the free
    /// camera its ✓. Undo and Redo are not enforced, so canvas layouts saved without them load.
    func isUsable(as kind: CanvasLayoutKind) -> Bool {
        switch kind {
        case .canvas: containsMore
        case .camera: actions.contains(.finishCamera)
        }
    }

    /// The custom layout the canvas shows, or nil for the original menus.
    /// A stored layout that no longer decodes also falls back to the menus.
    static func custom(from data: Data, enabled: Bool) -> CanvasControlLayout? {
        // An overload, not a default argument: defaults are evaluated outside the
        // main actor, where the main-actor `decode` cannot be referenced.
        custom(from: data, enabled: enabled) { Self.decode($0) }
    }

    /// The same rule with another decoder, such as the canvas's memoizing cache.
    static func custom(from data: Data, enabled: Bool,
                       decode: (Data) -> CanvasControlLayout?) -> CanvasControlLayout? {
        enabled ? decode(data) : nil
    }

    /// The layout the canvas shows, with the original menus spelled out as a layout.
    static func current(from data: Data, enabled: Bool) -> CanvasControlLayout {
        custom(from: data, enabled: enabled) ?? .original
    }

    /// Every action placed on the canvas, inside groups included.
    var actions: Set<CanvasQuickAction> { Set(slots.flatMap(\.actions)) }

    /// Everything at hand was retired in 1.2. Keep its always-visible buttons
    /// for people who had it on by turning them into the same custom layout.
    static func migrateEverythingAtHand(_ defaults: UserDefaults = .standard) {
        let key = "experimental.morphToolbar"
        guard let prefersMenus = defaults.object(forKey: key) as? Bool else { return }
        if !prefersMenus && !defaults.bool(forKey: enabledKey),
           let data = try? JSONEncoder().encode(standard) {
            defaults.set(data, forKey: storageKey)
            defaults.set(true, forKey: enabledKey)
        }
        defaults.removeObject(forKey: key)
    }

    static func decode(_ data: Data, kind: CanvasLayoutKind = .canvas) -> CanvasControlLayout? {
        guard !data.isEmpty, var layout = try? JSONDecoder().decode(Self.self, from: data) else { return nil }
        // Version 1 predates the free camera's layout, which is always stored as version 2.
        if kind == .canvas, layout.version == 1, layout.slots.count == 5 {
            layout.version = 2
            layout.slots.append(.single(.more))
        }
        guard layout.version == 2, layout.slots.count == 6,
              layout.slots.allSatisfy({ $0.isValid }), layout.isUsable(as: kind) else { return nil }
        return layout
    }
}

struct CanvasControlAssignment: Codable, Equatable {
    var isMorph: Bool
    var actions: [CanvasQuickAction]
    /// Optional so layouts saved before morph icons existed still decode.
    var icon: String? = nil

    static func single(_ action: CanvasQuickAction) -> Self {
        Self(isMorph: false, actions: [action])
    }

    static func group(_ actions: [CanvasQuickAction], icon: String? = nil) -> Self {
        Self(isMorph: true, actions: actions, icon: icon)
    }

    /// An empty slot shows no circle on the canvas.
    var isEmpty: Bool { !isMorph && actions == [.nothing] }

    /// Five matches the built-in canvas actions menu.
    static let maxMorphActions = 5

    var isValid: Bool {
        (isMorph ? (1...Self.maxMorphActions).contains(actions.count) && !actions.contains(.nothing) : actions.count == 1)
            && Set(actions).count == actions.count
    }
}

/// Symbols offered for a morph circle. The list is closed so a stored layout
/// can never reference a symbol missing from the watchOS 10 SDK. Symbols of
/// actions a morph can hold are left out, such as the ellipsis of More, the
/// palette, the sparkles of Complete strokes and the pen tip of a tool. Twenty
/// fill the picker's four columns evenly.
enum CanvasMorphIcon {
    static let standard = "square.grid.2x2"
    static let symbols = [
        standard, "paintbrush.pointed", "doc.badge.gearshape", "circle.grid.cross", "plus", "star", "heart",
        "bolt", "wand.and.stars", "scribble", "slider.horizontal.3", "gearshape", "folder", "square.stack",
        "list.bullet", "tray", "wrench.and.screwdriver", "archivebox", "square.on.circle", "bookmark.fill"
    ]

    /// Unknown or retired symbols fall back instead of invalidating the layout.
    static func resolve(_ icon: String?) -> String {
        icon.flatMap { symbols.contains($0) ? $0 : nil } ?? standard
    }
}

/// Stable identifiers are independent of translated display names.
enum CanvasQuickAction: String, Codable, CaseIterable, Identifiable, Hashable {
    case brush, clear, save, lasso, undo, redo, layers, gallery, language, tutorial
    case canvasSize, toolSynchronization, visiblePalettes, blending, reportBug
    case eyedropper, camera, palettes, perspectiveGuides, canvasEditor, autosave, sketchAssist
    case eraserToggle, share, reference, display, closeMorph, more, nothing
    /// The free camera's ✓: back to drawing, opening the color editor after an eyedropper pick.
    case finishCamera
    case currentColor, currentWidth, currentOpacity
    /// Text opens the text editor; Fill ↔ tool switches to Fill and back to the tool before it.
    case text, fillToggle

    var id: String { rawValue }
    var title: String {
        switch self {
        case .brush: "Tool settings"
        case .clear: "Clear canvas"
        case .save: "Save drawing"
        case .lasso: "Lasso"
        case .undo: "Undo"
        case .redo: "Redo"
        case .layers: "Layers"
        case .gallery: "Gallery"
        case .language: "Language"
        case .tutorial: "Tutorial"
        case .canvasSize: "Canvas size"
        case .toolSynchronization: "Tool synchronization"
        case .visiblePalettes: "Visible palettes"
        case .blending: "Color blending"
        case .reportBug: "Report a bug"
        case .eyedropper: "Eyedropper"
        case .camera: "Free camera"
        // The raw value stays "palettes" so saved layouts keep the action.
        case .palettes: "Current palette"
        case .perspectiveGuides: "Perspective guides"
        case .canvasEditor: "Canvas editor"
        case .autosave: "Autosave"
        case .sketchAssist: "Complete strokes"
        case .eraserToggle: "Eraser ↔ tool"
        case .fillToggle: "Fill ↔ tool"
        case .text: "Text"
        case .currentColor: "Current color"
        case .currentWidth: "Current width"
        case .currentOpacity: "Current opacity"
        case .share: "Share"
        case .reference: "Reference"
        case .display: "Display"
        case .closeMorph: "Close"
        case .more: "More"
        case .nothing: "Nothing"
        case .finishCamera: "Leave free camera"
        }
    }

    var symbol: String {
        switch self {
        case .brush: "paintbrush.pointed"
        case .clear: "eraser"
        case .save: "square.and.arrow.down"
        case .lasso: "lasso"
        case .undo: "arrow.uturn.backward"
        case .redo: "arrow.uturn.forward"
        case .layers: "square.3.layers.3d"
        case .gallery: "photo.on.rectangle"
        case .language: "globe"
        case .tutorial: "graduationcap"
        case .canvasSize: "arrow.up.left.and.arrow.down.right"
        case .toolSynchronization: "arrow.triangle.2.circlepath"
        case .visiblePalettes: "paintpalette"
        // Swatches in rows, like the palette's color grid it opens.
        case .palettes: "circle.grid.3x3.fill"
        case .blending: "circle.lefthalf.filled"
        case .reportBug: "envelope"
        case .eyedropper: "eyedropper"
        case .camera: "hand.draw"
        case .perspectiveGuides: "perspective"
        case .canvasEditor: "pencil.and.ellipsis.rectangle"
        case .autosave: AutosaveSettings.symbolName
        case .sketchAssist: "sparkles"
        case .eraserToggle: "eraser"
        // Drawn as the Fill tool (ToolIcon); the symbol is a fallback.
        case .fillToggle: "drop.fill"
        case .text: "textformat"
        // Drawn from the brush itself (BrushSummaryIcon); the symbols are fallbacks.
        case .currentColor: "circle.inset.filled"
        case .currentWidth: "lineweight"
        case .currentOpacity: "drop.halffull"
        case .share: "square.and.arrow.up"
        case .reference: "photo"
        case .display: "eye"
        case .closeMorph: "xmark"
        case .more: "ellipsis"
        case .nothing: "circle.dashed"
        case .finishCamera: "checkmark"
        }
    }

    /// Expected use while drawing, most frequent first: drawing tools, then canvas
    /// and file actions, then settings opened once in a while. An estimate, not
    /// measured usage: the app collects no analytics.
    private static let usageOrder: [CanvasQuickAction] = [
        .brush, .undo, .redo, .eraserToggle, .fillToggle, .currentColor, .currentWidth, .currentOpacity, .eyedropper, .palettes,
        .layers, .lasso, .text, .save, .clear, .gallery, .reference, .share, .sketchAssist, .more, .closeMorph,
        .perspectiveGuides, .canvasSize, .display, .visiblePalettes, .blending, .toolSynchronization,
        .canvasEditor, .autosave, .language, .tutorial, .reportBug
    ]

    /// Actions the editor offers: Nothing first for a single circle, then by expected use.
    /// Close only collapses a morph, so a single circle never offers it. The free camera
    /// offers the canvas's actions too, with its own ✓ first.
    static func menuOrder(inMorph: Bool, kind: CanvasLayoutKind = .canvas) -> [CanvasQuickAction] {
        // Actions missing from the list still appear, at the end, so none gets lost.
        let ordered = (kind == .camera ? [.finishCamera] : []) + usageOrder
            + allCases.filter { !usageOrder.contains($0) && $0 != .nothing && $0 != .finishCamera }
        let offered = ordered.filter { action in
            switch action {
            case .closeMorph: inMorph
            case .sketchAssist: AppReleaseFeatures.current.showsSketchAssist
            // No longer offered; a layout that already holds it keeps working.
            case .camera: false
            default: true
            }
        }
        return (inMorph ? [] : [.nothing]) + offered
    }
}

extension CanvasQuickAction {
    /// Retired actions, such as the Privacy Policy, decode as Nothing so
    /// layouts saved before their removal stay usable.
    init(from decoder: Decoder) throws {
        let rawValue = try decoder.singleValueContainer().decode(String.self)
        self = Self(rawValue: rawValue) ?? .nothing
    }
}

extension CanvasControlAssignment {
    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let isMorph = try container.decode(Bool.self, forKey: .isMorph)
        var actions = try container.decode([CanvasQuickAction].self, forKey: .actions)
        let icon = try container.decodeIfPresent(String.self, forKey: .icon)
        if isMorph {
            // A morph drops retired actions; one left with none becomes an empty slot.
            actions.removeAll { $0 == .nothing }
            self = actions.isEmpty ? .single(.nothing) : .group(actions, icon: icon)
        } else {
            self = Self(isMorph: false, actions: actions, icon: icon)
        }
    }
}
