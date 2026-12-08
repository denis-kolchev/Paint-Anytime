import SwiftUI

struct PhoneDrawingActions: ToolbarContent {
    let url: URL
    let projectURL: URL
    let hasProject: Bool
    /// The drawing started from a photo whose original this iPhone keeps.
    let hasPhotoOriginal: Bool
    let isSaving: Bool
    /// Shows the Timelapse in place of the picture.
    let playTimelapse: () -> Void
    let share: (PhoneShareRequest) -> Void
    let saveToPhotos: () -> Void
    let saveTimelapse: () -> Void
    let exportImage: () -> Void
    let exportJPEG: () -> Void
    let exportProject: () -> Void
    let exportPhotoshop: () -> Void
    let synchronize: () -> Void
    let sendToWatch: () -> Void
    let delete: () -> Void

    var body: some ToolbarContent {
        ToolbarItem(placement: .bottomBar) {
            // Played from the project, which keeps the strokes in the order they were drawn.
            Button(action: playTimelapse) {
                Label("Timelapse", systemImage: "timelapse")
                    .frame(minWidth: 24, minHeight: 24)
            }
            .disabled(!hasProject)
        }
        if #available(iOS 26.0, *) {
            ToolbarSpacer(.fixed, placement: .bottomBar)
        }
        ToolbarItem(placement: .bottomBar) {
            Menu {
                // Buttons rather than ShareLink: on iPad a ShareLink in a menu opens an
                // empty popover (see PhoneShareRequest).
                Button {
                    // Composed at full resolution only once the share sheet asks for it.
                    share(hasPhotoOriginal
                          ? .exported(DrawingImageExport(url: url), title: L10n.text("Drawing"))
                          : .file(url))
                } label: {
                    Label("Image (.png)", systemImage: "photo")
                }
                Button {
                    // Flattened and encoded only once the share sheet asks for the file.
                    share(.exported(DrawingJPEGExport(url: url), title: L10n.text("Drawing")))
                } label: {
                    Label("Image (.jpg)", systemImage: "photo")
                }
                Button {
                    share(.file(projectURL))
                } label: {
                    Label("Project (.paintanytime)", systemImage: "doc")
                }
                .disabled(!hasProject)
                Button {
                    // Layers exist only in the project; built when the share sheet asks for the file.
                    share(.exported(DrawingPhotoshopExport(projectURL: projectURL), title: L10n.text("Drawing")))
                } label: {
                    Label("Photoshop (.psd)", systemImage: "square.3.layers.3d")
                }
                .disabled(!hasProject)
                Button {
                    // The strokes' order exists only in the project; encoded when the share sheet asks.
                    share(.exported(DrawingTimelapseExport(projectURL: projectURL), title: L10n.text("Timelapse")))
                } label: {
                    Label("Timelapse (.mp4)", systemImage: "timelapse")
                }
                .disabled(!hasProject)
            } label: {
                Label("Share", systemImage: "square.and.arrow.up")
                    .frame(minWidth: 24, minHeight: 24)
            }

        }
        if #available(iOS 26.0, *) {
            ToolbarSpacer(.fixed, placement: .bottomBar)
        }
        ToolbarItem(placement: .bottomBar) {
            Menu {
                Button(action: saveToPhotos) {
                    Label("Photos", systemImage: "photo.badge.plus")
                }
                .disabled(isSaving)
                Button(action: saveTimelapse) {
                    Label("Timelapse to Photos", systemImage: "timelapse")
                }
                .disabled(isSaving || !hasProject)
                Button(action: exportImage) {
                    Label("Image (.png)", systemImage: "folder")
                }
                Button(action: exportJPEG) {
                    Label("Image (.jpg)", systemImage: "folder")
                }
                Button(action: exportProject) {
                    Label("Save Project to Files", systemImage: "doc")
                }
                .disabled(!hasProject)
                Button(action: exportPhotoshop) {
                    Label("Photoshop (.psd)", systemImage: "square.3.layers.3d")
                }
                .disabled(!hasProject)
            } label: {
                Label("Save", systemImage: "square.and.arrow.down")
                    .frame(minWidth: 24, minHeight: 24)
            }

        }
        if #available(iOS 26.0, *) {
            ToolbarSpacer(.fixed, placement: .bottomBar)
        }
        ToolbarItem(placement: .bottomBar) {
            Menu {
                if hasProject {
                    Button(action: sendToWatch) {
                        Label("Send to Apple Watch", systemImage: "applewatch")
                    }
                } else {
                    Button(action: synchronize) {
                        Label("Sync project from Apple Watch", systemImage: "arrow.triangle.2.circlepath")
                    }
                }
                Divider()
                Button(role: .destructive, action: delete) {
                    Label("Delete", systemImage: "trash")
                }
                .disabled(isSaving)
            } label: {
                Label("More", systemImage: "ellipsis")
                    .frame(minWidth: 24, minHeight: 24)
            }
        }
    }
}
