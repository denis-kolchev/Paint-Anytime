import SwiftUI

/// A small connection panel; model adapters use PhoneDrawingLiveClient directly.
struct PhoneDrawingLiveView: View {
    @State private var client = PhoneDrawingLiveClient()
    @State private var response: DrawingLiveProtocol.Response?
    @State private var preview: UIImage?
    @State private var error: String?
    @State private var working = false
    @State private var actionTask: Task<Void, Never>?

    var body: some View {
        Form {
            Section {
                Text(L10n.text("On Apple Watch, open More → Drawing Scripts and enable Live Connection."))
                if let response {
                    LabeledContent(L10n.text("Status"), value: statusTitle(response.status))
                    LabeledContent(L10n.text("Layers"), value: String(response.layerCount))
                }
                if let preview {
                    Image(uiImage: preview).resizable().scaledToFit()
                        .accessibilityLabel(L10n.text("Canvas preview"))
                }
                if let error { Text(error).foregroundStyle(.red) }
                if working { ProgressView() }
            }
            Section {
                Button(L10n.text("Refresh Canvas")) { perform("get_canvas") }
                Button(L10n.text("Draw Example Curve")) { perform("submit") }
                Button(L10n.text("Undo")) { perform("undo") }
                Button(L10n.text("Stop")) { perform("stop") }
            }
            .disabled(working)
        }
        .navigationTitle(L10n.text("Live Drawing"))
        .onDisappear { actionTask?.cancel() }
    }

    private func statusTitle(_ status: String) -> String {
        switch status {
        case "accepted", "running": return L10n.text("Drawing")
        case "completed": return L10n.text("Completed")
        case "stopping": return L10n.text("Stopping")
        case "cancelled": return L10n.text("Stopped")
        case "saving": return L10n.text("Saving")
        case "error", "failed": return L10n.text("Error")
        default: return L10n.text("Ready")
        }
    }

    private func perform(_ action: String) {
        guard !working else { return }
        working = true
        error = nil
        actionTask = Task {
            defer { working = false; actionTask = nil }
            do {
                let state = try await client.call(.init(action: "status"))
                response = state
                guard state.status != "error" else {
                    error = state.error
                    return
                }
                var request = DrawingLiveProtocol.Request(action: action, sessionID: state.sessionID, revision: state.revision)
                if action == "submit" {
                    request.batch = DrawingScript(version: 2, title: "Curve", width: state.width, height: state.height, commands: [
                        .init(op: "set_brush", brush: "monoline", color: [0.15, 0.4, 0.85], width: 5, opacity: 1),
                        .init(op: "draw_path", duration: 2, start: [0.15, 0.75, 1],
                              curves: [[0.15, 0.1, 0.85, 0.1, 0.85, 0.75, 1]])
                    ])
                }
                let result = try await client.call(request)
                response = result
                error = result.error
                if let data = result.image { preview = UIImage(data: data) }
            } catch is CancellationError {
                // A delivered command may still be executing on the watch; no automatic retry.
            } catch { self.error = error.localizedDescription }
        }
    }
}
