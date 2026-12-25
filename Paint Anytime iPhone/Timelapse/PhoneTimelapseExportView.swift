import SwiftUI

/// A timelapse the export window has encoded, waiting to be saved to Photos.
struct TimelapseExportedFile {
    let url: URL
    let format: TimelapseExportFormat
}

/// The timelapse export window: format and speed, the length they give, then Share or
/// Save to Photos. The file is encoded here with its progress shown, and only then handed
/// to the share sheet or to Photos; closing the window cancels the encoding.
///
/// Speed is the player's own setting, so the file plays as the player last did. Format
/// and speed are remembered on this iPhone.
struct PhoneTimelapseExportView: View {
    let projectURL: URL
    /// Called just before the window closes; the drawing saves the file once it has,
    /// so its "Saved to Photos" alert is not hidden behind this sheet.
    let saveToPhotos: (TimelapseExportedFile) -> Void

    @AppStorage(TimelapseSpeed.storageKey) private var speed: TimelapseSpeed = .normal
    @AppStorage(TimelapseExportFormat.storageKey) private var format: TimelapseExportFormat = .video
    @Environment(\.dismiss) private var dismiss
    @State private var project: TimelapseVideo.Project?
    /// Strokes in the drawing, for the length shown before encoding.
    @State private var steps: Int?
    @State private var encoding: Task<Void, Never>?
    /// 0…1 while encoding, nil otherwise.
    @State private var progress: Double?
    @State private var failure: String?
    @State private var sharing: PhoneShareRequest?

    private enum Destination {
        case share
        case photos
    }

    private var settings: TimelapseExportSettings { TimelapseExportSettings(format: format, speed: speed) }
    private var isEncoding: Bool { progress != nil }
    private var canExport: Bool { project != nil && (steps ?? 0) > 0 && !isEncoding }

    var body: some View {
        NavigationStack {
            Form {
                formatSection
                speedSection
                actionSection
            }
            .navigationTitle("Export Timelapse")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") {
                        encoding?.cancel()
                        dismiss()
                    }
                }
            }
            .alert("Could not export", isPresented: showingFailure) {
                Button("OK") { failure = nil }
            } message: {
                Text(failure ?? "")
            }
        }
        .activityShare($sharing)
        .task(id: projectURL) { await load() }
        .onDisappear { encoding?.cancel() }
    }

    // MARK: - Sections

    private var formatSection: some View {
        Section {
            Picker("Format", selection: $format) {
                Text("Video (.mp4)").tag(TimelapseExportFormat.video)
                Text("GIF (.gif)").tag(TimelapseExportFormat.gif)
            }
            .pickerStyle(.segmented)
            .disabled(isEncoding)
        } header: {
            Text("Format")
        } footer: {
            switch format {
            case .video:
                Text("Full HD video. Plays in Photos and any app.")
            case .gif:
                Text("Loops on its own in chats. Smaller picture, fewer colors.")
            }
        }
    }

    private var speedSection: some View {
        Section {
            Picker("Speed", selection: $speed) {
                ForEach(TimelapseSpeed.allCases) { speed in
                    Text(speed.title).tag(speed)
                }
            }
            .pickerStyle(.segmented)
            .disabled(isEncoding)
            .accessibilityLabel(Text("Speed"))
            LabeledContent("Length") {
                if let steps {
                    Text(Duration.seconds(TimelapseVideo.duration(steps: steps, settings: settings).rounded(.up)),
                         format: .time(pattern: .minuteSecond))
                        .monospacedDigit()
                } else {
                    ProgressView()
                }
            }
        } header: {
            Text("Speed")
        } footer: {
            Text("Same speed as the player.")
        }
    }

    private var actionSection: some View {
        Section {
            if let progress {
                ProgressView(value: progress) {
                    Text(format == .video ? "Creating video…" : "Creating GIF…")
                } currentValueLabel: {
                    Text(progress, format: .percent.precision(.fractionLength(0)))
                }
            }
            Button {
                export(to: .share)
            } label: {
                Label("Share…", systemImage: "square.and.arrow.up")
            }
            .disabled(!canExport)
            Button {
                export(to: .photos)
            } label: {
                Label("Save to Photos", systemImage: "photo.badge.plus")
            }
            .disabled(!canExport)
        }
    }

    private var showingFailure: Binding<Bool> {
        Binding(get: { failure != nil }, set: { if !$0 { failure = nil } })
    }

    // MARK: - Work

    /// Parses the project off the main actor: a large drawing's document is megabytes of JSON.
    private func load() async {
        let url = projectURL
        do {
            let loaded = try await Task.detached(priority: .userInitiated) {
                let project = try TimelapseVideo.load(projectAt: url)
                return (project, TimelapseSequence(document: project.document, frameLimit: .max).steps.count)
            }.value
            guard !Task.isCancelled else { return }
            project = loaded.0
            steps = loaded.1
            if loaded.1 == 0 { failure = TimelapseVideo.ExportError.empty.localizedDescription }
        } catch {
            guard !Task.isCancelled else { return }
            failure = error.localizedDescription
        }
    }

    private func export(to destination: Destination) {
        guard let project, !isEncoding else { return }
        let settings = settings
        let name = projectURL.deletingPathExtension().lastPathComponent
        progress = 0
        encoding = Task {
            defer {
                progress = nil
                encoding = nil
            }
            do {
                // Off the main actor; progress comes back through the stream, the newest only.
                let (updates, continuation) = AsyncStream.makeStream(of: Double.self,
                                                                     bufferingPolicy: .bufferingNewest(1))
                let work = Task.detached(priority: .userInitiated) {
                    defer { continuation.finish() }
                    return try await TimelapseVideo.write(project, named: name, settings: settings) {
                        _ = continuation.yield($0)
                    }
                }
                let url = try await withTaskCancellationHandler {
                    for await fraction in updates { progress = fraction }
                    return try await work.value
                } onCancel: {
                    work.cancel()
                }
                guard !Task.isCancelled else {
                    try? FileManager.default.removeItem(at: url.deletingLastPathComponent())
                    return
                }
                switch destination {
                case .share:
                    sharing = .file(url)
                case .photos:
                    saveToPhotos(TimelapseExportedFile(url: url, format: settings.format))
                    dismiss()
                }
            } catch is CancellationError {
                return
            } catch {
                guard !Task.isCancelled else { return }
                failure = error.localizedDescription
            }
        }
    }
}
