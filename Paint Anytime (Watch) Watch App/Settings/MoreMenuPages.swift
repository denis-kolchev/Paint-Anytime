import SwiftUI

// Pages of the ⋯ menu below its top level (Gallery, Tools, Canvas, Settings, Help).
// The tutorial keeps its own pages (TutorialCanvasSettingsView, TutorialDrawingSettingsView).

/// The drawing and what surrounds it on the watch screen. Save and Clear are always here,
/// whatever the canvas layout shows; Clear comes last, away from Save.
struct CanvasMenuView: View {
    @AppStorage(AppLanguage.storageKey) private var languageCode = AppLanguage.defaultCode
    @ObservedObject var controller: CanvasController
    let viewportSize: CGSize
    /// Runs Save and Clear and closes the menu; Clear is confirmed over the menu
    /// before it is called. Without it the page offers neither.
    var onCanvasAction: ((CanvasQuickAction) -> Void)? = nil
    @Environment(\.displayScale) private var displayScale
    @State private var showsEditor = false
    @AppStorage(NewFeature.storageKey) private var seenNewFeatures = ""

    var body: some View {
        List {
            if let onCanvasAction {
                MenuCanvasActionButton(action: .save, controller: controller, perform: onCanvasAction)
            }
            NavigationLink {
                ReferenceSettingsView(controller: controller, viewportSize: viewportSize)
            } label: {
                Label(L10n.text("Reference"), systemImage: "photo")
            }
            if AppReleaseFeatures.current.showsCanvasSizeControls {
                NavigationLink {
                    WatchCanvasAdjustmentView(controller: controller, viewportSize: viewportSize,
                                              displayScale: displayScale)
                        .onAppear { controller.cancelStroke() }
                } label: {
                    Label(L10n.text("Canvas size"), systemImage: "arrow.up.left.and.arrow.down.right")
                }
            }
            if AppReleaseFeatures.current.showsCanvasFrame {
                NavigationLink {
                    CanvasFrameEditorView(controller: controller, viewportSize: viewportSize)
                        .onAppear { controller.cancelStroke() }
                } label: {
                    Label(L10n.text("Frame"), systemImage: "app")
                }
            }
            // The arrangement of the buttons over the canvas.
            Button {
                showsEditor = true
            } label: {
                Label {
                    Text(L10n.text("Canvas editor"))
                } icon: {
                    CanvasLayoutIcon()
                }
                // The Free camera card inside is new.
                .newFeatureRow(NewFeature.freeCameraLayout.isNew(in: seenNewFeatures))
            }
            if let onCanvasAction {
                MenuCanvasActionButton(action: .clear, controller: controller, perform: onCanvasAction)
            }
        }
        .labelStyle(CenteredMenuLabelStyle())
        .navigationTitle(L10n.text("Canvas"))
        .toolbarTitleDisplayMode(.inline)
        // Not a sheet: the sheet's clock band would take the taps of the editor's top buttons.
        .fullScreenCover(isPresented: $showsEditor) {
            CanvasEditorBrowser(instrument: controller.pencilStyle.instrument)
        }
    }
}

/// How drawing behaves, set once for the whole app. One plain list, most often changed first:
/// blending alters every stroke, Display matters for pixel work, the rest is set once.
struct SettingsMenuView: View {
    @AppStorage(AppLanguage.storageKey) private var languageCode = AppLanguage.defaultCode
    @ObservedObject var controller: CanvasController

    var body: some View {
        List {
            NavigationLink {
                ColorBlendingSelectionView(controller: controller)
            } label: {
                Label(L10n.text("Color blending"), systemImage: "circle.lefthalf.filled")
            }
            NavigationLink {
                PaletteVisibilitySettingsView(controller: controller)
            } label: {
                Label(L10n.text("Visible palettes"), systemImage: "paintpalette")
            }
            NavigationLink {
                DisplaySettingsView()
            } label: {
                Label(L10n.text("Display"), systemImage: "eye")
            }
            NavigationLink {
                ToolSynchronizationView(controller: controller)
            } label: {
                Label(L10n.text("Tool synchronization"), systemImage: "arrow.triangle.2.circlepath")
            }
            NavigationLink {
                AutosaveSettingsView()
            } label: {
                Label(L10n.text("Autosave"), systemImage: AutosaveSettings.symbolName)
            }
            NavigationLink {
                AppLanguageSelectionView()
            } label: {
                Label(L10n.text("Language"), systemImage: "globe")
            }
        }
        .labelStyle(CenteredMenuLabelStyle())
        .navigationTitle(L10n.text("Settings"))
        .toolbarTitleDisplayMode(.inline)
    }
}
