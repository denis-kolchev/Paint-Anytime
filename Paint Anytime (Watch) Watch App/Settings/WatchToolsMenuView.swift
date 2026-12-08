import SwiftUI

/// More → Tools: every drawing tool, whether or not the canvas also has a button for it.
/// The tutorial shows it as its own page with Perspective guides alone.
struct WatchToolsMenuView: View {
    @AppStorage(AppLanguage.storageKey) private var languageCode = AppLanguage.defaultCode
    @ObservedObject var controller: CanvasController
    let viewportSize: CGSize
    /// Runs a canvas action; the caller closes the menu first. Without it the page
    /// offers no canvas actions.
    var onCanvasAction: ((CanvasQuickAction) -> Void)? = nil
    /// Places text on the canvas; without it the page offers no text editor.
    var onInsertText: ((CanvasText, CGFloat) -> Void)? = nil
    var guides = PerspectiveGuides.shared
    @ObservedObject var tutorial = TutorialSession.inactive
    /// The tutorial opens Perspective guides as its own page instead of pushing it.
    var onOpenPerspective: (() -> Void)? = nil

    var body: some View {
        List {
            if let onCanvasAction {
                ForEach(Self.canvasActions) { action in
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
            perspectiveRow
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
    /// Listed even when the canvas has them too: the page is the one place for every tool.
    static let canvasActions: [CanvasQuickAction] = [.brush, .layers, .lasso]
}
