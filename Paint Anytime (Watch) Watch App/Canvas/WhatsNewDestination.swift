/// What a tap was opening when "What's New" took its place; opened once the screen closes.
enum WhatsNewDestination {
    case menu
    case layers
    case toolSettings
    /// A custom layout's control, run again as if tapped.
    case quickAction(CanvasQuickAction)

    /// The custom-layout controls that open More, Layers or the brush editor.
    static func opens(_ action: CanvasQuickAction) -> Bool {
        switch action {
        case .more, .layers, .brush, .currentColor, .currentWidth, .currentOpacity: true
        default: false
        }
    }
}
