import CloudKit
import Foundation
import UIKit

/// Mirrors the phone gallery in the user's private iCloud database. An iPad cannot pair
/// with Apple Watch, so this is how it gets the drawings, and how its deletions reach
/// the iPhone, which passes them on to the watch as before. The watch ↔ iPhone
/// WatchConnectivity path is unchanged and does not depend on iCloud.
///
/// Zone "Gallery" holds two record types:
/// - `Drawing`, named by the gallery PNG file name: `image` and optional `project`
///   assets, and `modified`, the newest modification date of those files.
/// - `DeletedDrawing`, named "deleted." + PNG name: a permanent tombstone, like
///   deleted-drawings.json, so a device that has not seen a deletion yet cannot
///   bring the drawing back.
///
/// Safety: only tombstones remove local files. A `Drawing` record that disappears
/// (a reset zone, a cleared iCloud) is only forgotten and uploaded again.
@MainActor
final class CloudGallerySync: CKSyncEngineDelegate {
    static let shared = CloudGallerySync()
    static let containerIdentifier = "iCloud.com.deniskolchev.paintanytime"

    private static let zoneID = CKRecordZone.ID(zoneName: "Gallery")
    private static let drawingType = "Drawing"
    private static let tombstoneType = "DeletedDrawing"
    private static let tombstonePrefix = "deleted."
    /// Records per upload batch; drawings carry assets, so keep requests small.
    private static let batchLimit = 20

    private let store = IncomingDrawingStore()
    private var engine: CKSyncEngine?
    private var local = LocalState.load()
    /// Runs after iCloud changed the gallery; the app refreshes it and tells the watch.
    private var onGalleryChange: (@MainActor () -> Void)?

    /// What this device knows the cloud holds, kept beside the engine's own state.
    private struct LocalState: Codable {
        var engineState: CKSyncEngine.State.Serialization?
        /// PNG name → `modified` (ms since 1970) of the version the cloud has.
        var uploaded: [String: Int64] = [:]
        /// PNG names whose tombstones the cloud has.
        var tombstones: Set<String> = []
        /// Record name → encoded system fields, so saves do not conflict with ourselves.
        var systemFields: [String: Data] = [:]

        static var url: URL? {
            try? FileManager.default.url(for: .applicationSupportDirectory, in: .userDomainMask,
                                         appropriateFor: nil, create: true)
                .appendingPathComponent("CloudGallerySync.json")
        }

        static func load() -> LocalState {
            guard let url, let data = try? Data(contentsOf: url),
                  let state = try? JSONDecoder().decode(LocalState.self, from: data) else { return LocalState() }
            return state
        }

        func save() {
            guard let url = Self.url else { return }
            do { try JSONEncoder().encode(self).write(to: url, options: .atomic) }
            catch { NSLog("iCloud gallery state was not saved: %@", error.localizedDescription) }
        }

        /// Forgets the cloud but keeps the engine state; local drawings are never touched.
        mutating func forgetCloud() {
            uploaded = [:]
            tombstones = []
            systemFields = [:]
        }
    }

    // MARK: - App hooks

    func start(onGalleryChange: @escaping @MainActor () -> Void) {
        guard engine == nil else { return }
        self.onGalleryChange = onGalleryChange
        let database = CKContainer(identifier: Self.containerIdentifier).privateCloudDatabase
        let configuration = CKSyncEngine.Configuration(database: database,
                                                       stateSerialization: local.engineState,
                                                       delegate: self)
        let engine = CKSyncEngine(configuration)
        self.engine = engine
        if local.engineState == nil {
            engine.state.add(pendingDatabaseChanges: [.saveZone(CKRecordZone(zoneID: Self.zoneID))])
        }
        // Silent pushes let the engine fetch while the app is open; no permission prompt.
        UIApplication.shared.registerForRemoteNotifications()
        reconcile()
    }

    /// Fetches on returning to the app, in case a push was missed.
    func fetchChanges() {
        guard let engine else { return }
        Task {
            do { try await engine.fetchChanges() }
            catch { NSLog("iCloud gallery fetch failed: %@", error.localizedDescription) }
        }
    }

    /// Queues uploads for new or changed drawings and tombstones for new deletions.
    /// Call after every gallery change; it does nothing when the cloud is up to date.
    func reconcile() {
        guard let engine else { return }
        do {
            var changes: [CKSyncEngine.PendingRecordZoneChange] = []
            for image in try store.pendingImages() {
                let name = image.lastPathComponent
                guard let modified = Self.modificationDate(ofImage: image),
                      local.uploaded[name] != Self.stamp(modified) else { continue }
                changes.append(.saveRecord(Self.drawingID(name)))
            }
            for name in Set(try store.deletedNames()).subtracting(local.tombstones) {
                changes.append(.saveRecord(Self.tombstoneID(name)))
                changes.append(.deleteRecord(Self.drawingID(name)))
            }
            let pending = Set(engine.state.pendingRecordZoneChanges)
            let new = changes.filter { !pending.contains($0) }
            if !new.isEmpty { engine.state.add(pendingRecordZoneChanges: new) }
        } catch {
            NSLog("iCloud gallery check failed: %@", error.localizedDescription)
        }
    }

    // MARK: - CKSyncEngineDelegate

    func handleEvent(_ event: CKSyncEngine.Event, syncEngine: CKSyncEngine) async {
        switch event {
        case .stateUpdate(let update):
            local.engineState = update.stateSerialization
            local.save()
        case .accountChange(let change):
            handleAccountChange(change, engine: syncEngine)
        case .fetchedDatabaseChanges(let changes):
            if changes.deletions.contains(where: { $0.zoneID == Self.zoneID }) {
                // The zone is gone (iCloud data cleared or reset): upload everything again.
                local.forgetCloud()
                local.save()
                syncEngine.state.add(pendingDatabaseChanges: [.saveZone(CKRecordZone(zoneID: Self.zoneID))])
                reconcile()
            }
        case .fetchedRecordZoneChanges(let changes):
            for deletion in changes.deletions where deletion.recordID.zoneID == Self.zoneID {
                // A vanished Drawing is only forgotten; tombstones are what delete.
                local.systemFields[deletion.recordID.recordName] = nil
                if deletion.recordType == Self.drawingType {
                    local.uploaded[deletion.recordID.recordName] = nil
                }
            }
            await apply(changes.modifications.map(\.record).filter { $0.recordID.zoneID == Self.zoneID })
            local.save()
            reconcile()
        case .sentRecordZoneChanges(let sent):
            await handleSent(sent, engine: syncEngine)
        case .willFetchChanges:
            CloudGalleryActivity.shared.fetchStarted()
        case .didFetchChanges:
            CloudGalleryActivity.shared.fetchEnded()
        case .sentDatabaseChanges, .willFetchRecordZoneChanges,
             .didFetchRecordZoneChanges, .willSendChanges, .didSendChanges:
            break
        @unknown default:
            break
        }
    }

    func nextRecordZoneChangeBatch(_ context: CKSyncEngine.SendChangesContext,
                                   syncEngine: CKSyncEngine) async -> CKSyncEngine.RecordZoneChangeBatch? {
        let changes = syncEngine.state.pendingRecordZoneChanges.filter { context.options.scope.contains($0) }
        var recordsToSave: [CKRecord] = []
        var recordIDsToDelete: [CKRecord.ID] = []
        for change in changes {
            switch change {
            case .saveRecord(let id):
                if let record = record(for: id) { recordsToSave.append(record) }
                // The drawing is gone meanwhile; its tombstone covers it.
                else { syncEngine.state.remove(pendingRecordZoneChanges: [change]) }
            case .deleteRecord(let id):
                recordIDsToDelete.append(id)
            @unknown default:
                break
            }
            if recordsToSave.count + recordIDsToDelete.count >= Self.batchLimit { break }
        }
        guard !recordsToSave.isEmpty || !recordIDsToDelete.isEmpty else { return nil }
        return CKSyncEngine.RecordZoneChangeBatch(recordsToSave: recordsToSave,
                                                  recordIDsToDelete: recordIDsToDelete)
    }

    // MARK: - Incoming

    private func handleAccountChange(_ change: CKSyncEngine.Event.AccountChange, engine: CKSyncEngine) {
        switch change.changeType {
        case .signIn, .switchAccounts:
            local.forgetCloud()
            local.save()
            engine.state.add(pendingDatabaseChanges: [.saveZone(CKRecordZone(zoneID: Self.zoneID))])
            reconcile()
        case .signOut:
            // Keep every local drawing; only what we knew about that account goes.
            local.forgetCloud()
            local.save()
        @unknown default:
            break
        }
    }

    /// Applies tombstones, then downloads drawings newer than the local copies.
    private func apply(_ records: [CKRecord]) async {
        var deletedNames: [String] = []
        var downloads: [Download] = []
        let locallyDeleted = Set((try? store.deletedNames()) ?? [])
        let folder = try? store.folder()

        for record in records {
            remember(record)
            let recordName = record.recordID.recordName
            if record.recordType == Self.tombstoneType {
                let name = String(recordName.dropFirst(Self.tombstonePrefix.count))
                guard recordName.hasPrefix(Self.tombstonePrefix), Self.isGalleryImageName(name) else { continue }
                local.tombstones.insert(name)
                if !locallyDeleted.contains(name) { deletedNames.append(name) }
            } else if record.recordType == Self.drawingType {
                guard Self.isGalleryImageName(recordName), !locallyDeleted.contains(recordName),
                      let modified = record["modified"] as? Date, let folder else { continue }
                let localImage = folder.appendingPathComponent(recordName)
                let localStamp = Self.modificationDate(ofImage: localImage).map(Self.stamp)
                if let localStamp, localStamp >= Self.stamp(modified) {
                    // Ours is the same or newer; reconcile uploads it if newer.
                    if localStamp == Self.stamp(modified) { local.uploaded[recordName] = localStamp }
                    continue
                }
                downloads.append(Download(name: recordName,
                                          image: (record["image"] as? CKAsset)?.fileURL,
                                          project: (record["project"] as? CKAsset)?.fileURL,
                                          modified: modified))
            }
        }

        var changed = false
        if !deletedNames.isEmpty {
            do {
                try store.applyDeletions(deletedNames)
                changed = true
            } catch {
                NSLog("iCloud deletions were not applied: %@", error.localizedDescription)
            }
        }
        if changed { onGalleryChange?() }
        if !downloads.isEmpty, let folder {
            let store = self.store
            let activity = CloudGalleryActivity.shared
            let names = downloads.map(\.name)
            activity.beginAdding(names)
            defer { activity.finishAdding(names) }
            // The asset files are already here: show what is coming before writing it.
            for download in downloads.prefix(DrawingSendProtocol.maximumPreviews) {
                guard let image = download.image else { continue }
                let preview = await Task.detached(priority: .utility) {
                    DrawingSendProtocol.previewData(of: image)
                }.value
                if let preview { activity.setPreview(preview, for: download.name) }
            }
            // One at a time, each shown as soon as it is written: project files can be large,
            // so they are decoded and written off the main actor.
            for download in downloads {
                let written = await Task.detached(priority: .utility) { () -> Bool in
                    do {
                        try Self.write(download, to: store, folder: folder)
                        return true
                    } catch {
                        NSLog("iCloud drawing %@ was not saved: %@", download.name, error.localizedDescription)
                        return false
                    }
                }.value
                activity.added(download.name)
                if written {
                    local.uploaded[download.name] = Self.stamp(download.modified)
                    onGalleryChange?()
                }
            }
        }
    }

    private func handleSent(_ sent: CKSyncEngine.Event.SentRecordZoneChanges, engine: CKSyncEngine) async {
        for record in sent.savedRecords {
            remember(record)
            noteInCloud(record)
        }
        for id in sent.deletedRecordIDs {
            local.systemFields[id.recordName] = nil
            local.uploaded[id.recordName] = nil
        }
        var newer: [CKRecord] = []
        for failure in sent.failedRecordSaves {
            let id = failure.record.recordID
            switch failure.error.code {
            case .serverRecordChanged:
                guard let server = failure.error.serverRecord else { break }
                remember(server)
                if server.recordType == Self.tombstoneType {
                    noteInCloud(server)
                } else if isLocalCopyNewer(than: server) {
                    // Another device saved an older version; save ours on top of it.
                    engine.state.add(pendingRecordZoneChanges: [.saveRecord(id)])
                } else {
                    newer.append(server)
                }
            case .zoneNotFound:
                engine.state.add(pendingDatabaseChanges: [.saveZone(CKRecordZone(zoneID: Self.zoneID))])
                local.systemFields[id.recordName] = nil
                engine.state.add(pendingRecordZoneChanges: [.saveRecord(id)])
            case .unknownItem:
                local.systemFields[id.recordName] = nil
                engine.state.add(pendingRecordZoneChanges: [.saveRecord(id)])
            default:
                // Network and quota errors: the next reconcile queues it again.
                NSLog("iCloud save of %@ failed: %@", id.recordName, failure.error.localizedDescription)
            }
        }
        for (id, error) in sent.failedRecordDeletes where error.code == .unknownItem {
            local.systemFields[id.recordName] = nil
            local.uploaded[id.recordName] = nil
        }
        if !newer.isEmpty { await apply(newer) }
        local.save()
    }

    private func isLocalCopyNewer(than server: CKRecord) -> Bool {
        guard let folder = try? store.folder(),
              let local = Self.modificationDate(ofImage: folder.appendingPathComponent(server.recordID.recordName))
        else { return false }
        guard let modified = server["modified"] as? Date else { return true }
        return Self.stamp(local) > Self.stamp(modified)
    }

    private func noteInCloud(_ record: CKRecord) {
        let recordName = record.recordID.recordName
        if record.recordType == Self.drawingType, let modified = record["modified"] as? Date {
            local.uploaded[recordName] = Self.stamp(modified)
        } else if record.recordType == Self.tombstoneType, recordName.hasPrefix(Self.tombstonePrefix) {
            local.tombstones.insert(String(recordName.dropFirst(Self.tombstonePrefix.count)))
        }
    }

    // MARK: - Records

    private func record(for id: CKRecord.ID) -> CKRecord? {
        let recordName = id.recordName
        if recordName.hasPrefix(Self.tombstonePrefix) {
            return makeRecord(type: Self.tombstoneType, id: id)
        }
        guard let folder = try? store.folder(),
              !((try? store.deletedNames()) ?? []).contains(recordName) else { return nil }
        let image = folder.appendingPathComponent(recordName)
        guard FileManager.default.fileExists(atPath: image.path),
              let modified = Self.modificationDate(ofImage: image) else { return nil }
        let record = makeRecord(type: Self.drawingType, id: id)
        record["image"] = CKAsset(fileURL: image)
        let project = image.deletingPathExtension().appendingPathExtension(PaintProject.fileExtension)
        record["project"] = FileManager.default.fileExists(atPath: project.path) ? CKAsset(fileURL: project) : nil
        record["modified"] = modified
        return record
    }

    private func makeRecord(type: CKRecord.RecordType, id: CKRecord.ID) -> CKRecord {
        if let data = local.systemFields[id.recordName],
           let coder = try? NSKeyedUnarchiver(forReadingFrom: data) {
            coder.requiresSecureCoding = true
            let record = CKRecord(coder: coder)
            coder.finishDecoding()
            if let record, record.recordType == type { return record }
        }
        return CKRecord(recordType: type, recordID: id)
    }

    private func remember(_ record: CKRecord) {
        let coder = NSKeyedArchiver(requiringSecureCoding: true)
        record.encodeSystemFields(with: coder)
        coder.finishEncoding()
        local.systemFields[record.recordID.recordName] = coder.encodedData
    }

    private static func drawingID(_ name: String) -> CKRecord.ID {
        CKRecord.ID(recordName: name, zoneID: zoneID)
    }

    private static func tombstoneID(_ name: String) -> CKRecord.ID {
        CKRecord.ID(recordName: tombstonePrefix + name, zoneID: zoneID)
    }

    // MARK: - Files

    nonisolated private struct Download: Sendable {
        let name: String
        let image: URL?
        let project: URL?
        let modified: Date
    }

    /// Same rule as GalleryDeletionStore: a plain PNG file name.
    nonisolated private static func isGalleryImageName(_ name: String) -> Bool {
        !name.isEmpty && URL(fileURLWithPath: name).lastPathComponent == name
            && URL(fileURLWithPath: name).pathExtension == "png"
    }

    /// Milliseconds, so dates survive the round trip through file attributes.
    nonisolated private static func stamp(_ date: Date) -> Int64 {
        Int64((date.timeIntervalSince1970 * 1000).rounded())
    }

    /// The newer of the PNG's and its project's modification dates.
    nonisolated private static func modificationDate(ofImage image: URL) -> Date? {
        let project = image.deletingPathExtension().appendingPathExtension(PaintProject.fileExtension)
        return [image, project]
            .compactMap { try? FileManager.default.attributesOfItem(atPath: $0.path)[.modificationDate] as? Date }
            .max()
    }

    /// Writes through the gallery store, which validates names and honours tombstones,
    /// then stamps the files with the cloud date so the next check sees no change.
    nonisolated private static func write(_ download: Download, to store: IncomingDrawingStore, folder: URL) throws {
        let stem = URL(fileURLWithPath: download.name).deletingPathExtension().lastPathComponent
        let projectName = stem + "." + PaintProject.fileExtension
        if let project = download.project {
            try store.receive(try temporaryCopy(of: project), name: projectName)
        }
        if let image = download.image {
            try store.receive(try temporaryCopy(of: image), name: download.name)
        }
        for url in [folder.appendingPathComponent(download.name), folder.appendingPathComponent(projectName)]
        where FileManager.default.fileExists(atPath: url.path) {
            try FileManager.default.setAttributes([.modificationDate: download.modified], ofItemAtPath: url.path)
        }
    }

    /// The store moves its input away; CloudKit's asset files must stay where they are.
    nonisolated private static func temporaryCopy(of url: URL) throws -> URL {
        let copy = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.copyItem(at: url, to: copy)
        return copy
    }
}
