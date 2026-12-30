import SwiftUI

struct DrawingScriptView: View {
    @ObservedObject private var inbox = DrawingScriptInbox.shared
    @StateObject private var player = DrawingScriptPlayer()
    @Environment(\.scenePhase) private var scenePhase
    @State private var confirmsReplay = false
    @State private var liveConnection = false
    @State private var confirmsNewCanvas = false

    var body: some View {
        ScrollView {
            VStack(spacing: 10) {
                Toggle(L10n.text("Live Connection"), isOn: $liveConnection)
                DrawingScriptCanvasView(session: player.session, isPlaying: player.isPlaying)
                if player.isPlaying {
                    Text("\(player.completed)").font(.caption).monospacedDigit()
                    Button(L10n.text("Stop"), systemImage: "stop.fill") { player.stop() }
                } else {
                    if !liveConnection, let script = inbox.script {
                        Text(script.title).font(.headline)
                        Button(L10n.text("Play"), systemImage: "play.fill") {
                            if player.session.canvas.hasUnsavedChanges { confirmsReplay = true }
                            else { player.play(script) }
                        }
                        .disabled(player.session.isSavingDrawing)
                    }
                    Button(L10n.text("New Canvas"), systemImage: "plus") {
                        if player.session.canvas.hasUnsavedChanges { confirmsNewCanvas = true }
                        else { player.reset() }
                    }
                    .disabled(player.session.isSavingDrawing)
                }
                Text(L10n.text(liveConnection
                    ? "Ready for commands from your iPhone. Keep this screen open."
                    : "Import a drawing script JSON file on your iPhone. It will appear here after transfer."))
                    .font(.caption)
                if let error = inbox.error { Text(error).foregroundStyle(.red) }
                if let message = player.message { Text(message).foregroundStyle(.red) }
            }
            .padding(.horizontal, 6)
        }
        .navigationTitle(L10n.text("Drawing Scripts"))
        .confirmationDialog(L10n.text("Replace this unsaved script drawing?"), isPresented: $confirmsReplay) {
            Button(L10n.text("Replace"), role: .destructive) {
                if let script = inbox.script { player.play(script) }
            }
        }
        .confirmationDialog(L10n.text("Replace this unsaved script drawing?"), isPresented: $confirmsNewCanvas) {
            Button(L10n.text("Replace"), role: .destructive) { player.reset() }
        }
        .onAppear { updateConnection() }
        .onDisappear { DrawingLiveBridge.shared.detach(player); player.stop() }
        .onChange(of: liveConnection) { _, _ in updateConnection() }
        .onChange(of: scenePhase) { _, _ in updateConnection() }
    }

    private func updateConnection() {
        if liveConnection && scenePhase == .active { DrawingLiveBridge.shared.attach(player) }
        else { DrawingLiveBridge.shared.detach(player); player.stop() }
    }
}

private struct DrawingScriptCanvasView: View {
    @ObservedObject var session: DrawingSessionController
    let isPlaying: Bool

    var body: some View {
        VStack(spacing: 8) {
            WatchCanvasView(controller: session.canvas, acceptsInput: false,
                            isMovingCanvas: .constant(false))
                .frame(height: 150)
                .allowsHitTesting(false)
            if !isPlaying {
                HStack {
                    Button(L10n.text("Undo"), systemImage: "arrow.uturn.backward") { session.canvas.undo() }
                        .disabled(!session.canvas.canUndo || session.isSavingDrawing)
                    Button(L10n.text("Redo"), systemImage: "arrow.uturn.forward") { session.canvas.redo() }
                        .disabled(!session.canvas.canRedo || session.isSavingDrawing)
                }
                .labelStyle(.iconOnly)
                Button(L10n.text("Save"), systemImage: "square.and.arrow.down") {
                    guard session.beginSavingDrawing() else { return }
                    session.completeSavingDrawing(size: session.canvas.document.size(fallback: CGSize(width: 256, height: 256)), scale: 1)
                }
                .disabled(!session.canvas.hasUnsavedChanges || session.isSavingDrawing)
                if session.isSavingDrawing { ProgressView() }
                if session.savedDrawing != nil && !session.canvas.hasUnsavedChanges { Text(L10n.text("Saved to gallery")) }
                Text(L10n.text("Save before leaving this screen.")).font(.caption2)
                if let error = session.exportError { Text(error).foregroundStyle(.red) }
            }
        }
    }
}
