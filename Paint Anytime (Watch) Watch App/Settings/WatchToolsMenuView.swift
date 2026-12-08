import SwiftUI

/// More → Tools: every drawing tool, whether or not the canvas also has a button for it,
/// most useful while drawing first. The tutorial shows it as its own page with
/// Perspective guides alone.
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
    /// Only the menu offers Timelapse; the tutorial's page leaves it out.
    var showsTimelapse = false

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
            if let onCanvasAction {
                ForEach(Self.assistActions) { action in
                    MenuCanvasActionButton(action: action, controller: controller, perform: onCanvasAction)
                }
            }
            perspectiveRow
            if showsTimelapse {
                timelapseLink
            }
        }
        .labelStyle(CenteredMenuLabelStyle())
        .navigationTitle(L10n.text("Tools"))
        .toolbarTitleDisplayMode(.inline)
    }

    /// The current drawing played back stroke by stroke, from a snapshot taken as it opens.
    /// Nothing is recorded while drawing: the document already holds every stroke in order.
    private var timelapseLink: some View {
        NavigationLink {
            WatchTimelapseView(document: controller.document, viewportSize: viewportSize)
        } label: {
            Label(L10n.text("Timelapse"), systemImage: "timelapse")
        }
        // Only strokes on visible layers can be played.
        .disabled(!controller.document.layers.contains { $0.isVisible && !$0.strokes.isEmpty })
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
    /// Most used while drawing first; Text follows them.
    static let canvasActions: [CanvasQuickAction] = [.brush, .eyedropper, .layers, .lasso]
    /// After Text: Complete strokes needs the iPhone and Image Playground, so it is
    /// reached for less often. Hidden until the release that ships it.
    static var assistActions: [CanvasQuickAction] {
        AppReleaseFeatures.current.showsSketchAssist ? [.sketchAssist] : []
    }
}
