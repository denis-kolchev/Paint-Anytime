import SwiftUI

/// More → Tools: drawing tools kept off the canvas, then the tools that live only here.
/// The tutorial shows it as its own page with Perspective guides alone.
struct WatchToolsMenuView: View {
    @AppStorage(AppLanguage.storageKey) private var languageCode = AppLanguage.defaultCode
    @ObservedObject var controller: CanvasController
    let viewportSize: CGSize
    /// Tool settings, Layers and Lasso when the canvas editor has removed them from the canvas.
    var canvasActions: [CanvasQuickAction] = []
    /// Runs a canvas action; the caller closes the menu first.
    var onCanvasAction: ((CanvasQuickAction) -> Void)? = nil
    /// Places text on the canvas; without it the page offers no text editor.
    var onInsertText: ((CanvasText, CGFloat) -> Void)? = nil
    /// False while a canvas button opens the guides.
    var showsPerspective = true
    var guides = PerspectiveGuides.shared
    @ObservedObject var tutorial = TutorialSession.inactive
    /// The tutorial opens Perspective guides as its own page instead of pushing it.
    var onOpenPerspective: (() -> Void)? = nil

    /// Whether the page would list anything; More hides its Tools row otherwise.
    static func hasContent(canvasActions: [CanvasQuickAction], offersCanvasActions: Bool,
                           offersText: Bool, showsPerspective: Bool) -> Bool {
        showsPerspective || offersText || (offersCanvasActions && !canvasActions.isEmpty)
    }

    var body: some View {
        List {
            if let onCanvasAction {
                ForEach(canvasActions) { action in
                    MenuCanvasActionButton(action: action, controller: controller, perform: onCanvasAction)
                }
            }
            if let onInsertText {
                NavigationLink {
                    WatchTextEditorView(controller: controller, onInsert: onInsertText)
                } label: {
                    Label(L10n.text("Text"), systemImage: "textformat")
                }
            }
            if showsPerspective {
                perspectiveRow
            }
        }
        .labelStyle(CenteredMenuLabelStyle())
        .navigationTitle(L10n.text("Tools"))
        .toolbarTitleDisplayMode(.inline)
    }

    @ViewBuilder private var perspectiveRow: some View {
        if let onOpenPerspective {
            Button(action: onOpenPerspective) {
                Label(L10n.text("Perspective guides"), systemImage: "perspective")
                    .tutorialHint(tutorial, steps: [.openPerspective])
            }
        } else {
            NavigationLink {
                PerspectiveGuidesSettingsView(controller: controller, viewportSize: viewportSize, guides: guides)
            } label: {
                Label(L10n.text("Perspective guides"), systemImage: "perspective")
            }
        }
    }
}

extension WatchToolsMenuView {
    /// The symbol of More's Tools row, shared by the tutorial's menu.
    static let symbol = "pencil.and.ruler"
}
