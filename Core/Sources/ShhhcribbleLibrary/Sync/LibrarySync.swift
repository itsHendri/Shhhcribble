import Foundation
import CloudKit
import Combine
import os

/// Turns `SyncRow`s into CloudKit records and back.
///
/// Every field of the user's goes through CloudKit's **encrypted values**, so
/// it is encrypted at rest with the account's keys (and end to end when the
/// user has Advanced Data Protection on). The one plain field is `editedAt`,
/// the edit time used to settle conflicts. A value too large for a record
/// field travels as an asset, which CloudKit also encrypts.
public enum SyncRecordCoder {

    /// A record tops out at 1 MB in total. Anything over this goes as a file.
    static let assetThreshold = 100_000
    static let assetSuffix = "Asset"
    static let stringAssetSuffix = "TextAsset"

    public static func record(for row: SyncRow, zoneID: CKRecordZone.ID, systemFields: Data?) -> CKRecord {
        let record = restored(from: systemFields)
            ?? CKRecord(recordType: row.kind.rawValue, recordID: CKRecord.ID(recordName: row.recordName, zoneID: zoneID))
        record["editedAt"] = row.modifiedAt.timeIntervalSince1970 as NSNumber
        for key in row.kind.allFieldKeys {
            // Clear every form the field can take, then set the one in use.
            record.encryptedValues[key] = nil
            record[key + assetSuffix] = nil
            record[key + stringAssetSuffix] = nil
            switch row.fields[key] {
            case .string(let value)?:
                if value.utf8.count > assetThreshold, let asset = asset(Data(value.utf8)) {
                    record[key + stringAssetSuffix] = asset
                } else {
                    record.encryptedValues[key] = value
                }
            case .double(let value)?:
                record.encryptedValues[key] = value as NSNumber
            case .data(let value)?:
                if value.count > assetThreshold, let asset = asset(value) {
                    record[key + assetSuffix] = asset
                } else {
                    record.encryptedValues[key] = value as NSData
                }
            case nil:
                break
            }
        }
        return record
    }

    public static func row(from record: CKRecord) -> SyncRow? {
        guard let kind = SyncKind(rawValue: record.recordType),
              let id = UUID(uuidString: record.recordID.recordName) else { return nil }
        let edited = (record["editedAt"] as? NSNumber)?.doubleValue
        var fields: [String: SyncValue] = [:]
        for key in kind.allFieldKeys {
            if let value = record.encryptedValues[key] as? String {
                fields[key] = .string(value)
            } else if let value = record.encryptedValues[key] as? NSNumber {
                fields[key] = .double(value.doubleValue)
            } else if let value = record.encryptedValues[key] as? Data {
                fields[key] = .data(value)
            } else if let asset = record[key + stringAssetSuffix] as? CKAsset, let data = contents(of: asset) {
                fields[key] = .string(String(decoding: data, as: UTF8.self))
            } else if let asset = record[key + assetSuffix] as? CKAsset, let data = contents(of: asset) {
                fields[key] = .data(data)
            }
        }
        let modified = edited.map { Date(timeIntervalSince1970: $0) } ?? record.modificationDate ?? Date()
        return SyncRow(kind: kind, id: id, modifiedAt: modified, fields: fields)
    }

    /// CloudKit's own metadata for a record, to save over it later.
    public static func systemFields(of record: CKRecord) -> Data {
        let archiver = NSKeyedArchiver(requiringSecureCoding: true)
        record.encodeSystemFields(with: archiver)
        archiver.finishEncoding()
        return archiver.encodedData
    }

    static func restored(from systemFields: Data?) -> CKRecord? {
        guard let systemFields,
              let unarchiver = try? NSKeyedUnarchiver(forReadingFrom: systemFields) else { return nil }
        unarchiver.requiresSecureCoding = true
        let record = CKRecord(coder: unarchiver)
        unarchiver.finishDecoding()
        return record
    }

    private static func asset(_ data: Data) -> CKAsset? {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("shhhcribble-sync-\(UUID().uuidString)")
        do {
            try data.write(to: url, options: .atomic)
            return CKAsset(fileURL: url)
        } catch {
            return nil
        }
    }

    private static func contents(of asset: CKAsset) -> Data? {
        asset.fileURL.flatMap { try? Data(contentsOf: $0) }
    }
}

/// Keeps the library in step with the user's own iCloud, when they turn it on.
///
/// **Off by default, and the user's private database only.** There is no
/// Shhhcribble server; nothing here can reach anyone but the signed-in iCloud
/// account. Audio never syncs, and neither do settings.
///
/// How it stays correct: it never keeps a list of "things to send". After
/// every change, and at every launch, `reconcile()` compares what the library
/// holds with what the server was last known to hold (`SyncPlanner`) and
/// queues the difference. A crash can lose a queue; it cannot lose a
/// comparison.
///
/// **Not yet proven against a real iCloud account** (2026-11-19): the mapping,
/// the conflict rules and the bookkeeping are unit-tested with real `CKRecord`
/// objects, but the engine itself needs a signed build with a provisioning
/// profile to run at all.
@MainActor
public final class LibrarySync: ObservableObject {

    public enum Status: Equatable {
        case off
        /// Sync cannot run here, with the reason in plain words.
        case unavailable(String)
        case syncing
        /// This many rows are gone from this device and would be deleted from
        /// iCloud and from every other device. Held until the user answers:
        /// `confirmHeldDeletes()` or `restoreHeldRows()`.
        case needsConfirmation(deletes: Int)
        case upToDate(Date)
        case failed(String)
    }

    public static let zoneName = "Library"

    @Published public private(set) var status: Status = .off
    /// With this off, dictations stay on the device they were spoken on.
    public var includeDictations: Bool {
        didSet { if engine != nil { reconcile() } }
    }

    private let store: TranscriptStore
    private let containerID: String
    private var engine: CKSyncEngine?
    private var bridge: Bridge?
    private var changes: AnyCancellable?
    private var applyingRemote = false
    private var heldDeletes: [String] = []
    private var deletesConfirmed = false
    private var container: CKContainer?
    /// Called on the main actor with the ids of rows that another device
    /// changed or deleted, after they are written in. The iPhone reschedules
    /// its notifications and reloads its widget from here.
    public var onRemoteChange: ((Set<UUID>) -> Void)?
    private let zoneID = CKRecordZone.ID(zoneName: LibrarySync.zoneName, ownerName: CKCurrentUserDefaultName)
    private let log = Logger(subsystem: "com.shhhcribble.app", category: "sync")

    public init(store: TranscriptStore, containerID: String, includeDictations: Bool = true) {
        self.store = store
        self.containerID = containerID
        self.includeDictations = includeDictations
    }

    /// Whether this build is allowed to use iCloud at all. A build without the
    /// iCloud entitlement (every Debug and CI build, and any release made
    /// without a provisioning profile) must not touch CloudKit: creating a
    /// container without the entitlement raises an exception.
    ///
    /// On the Mac the build is asked directly. iOS has no public way for an
    /// app to read its own entitlements, so there the app says so itself:
    /// set `appDeclaresCloudKit` to true in the build that carries the iCloud
    /// entitlement. It is false by default, so a build that never sets it can
    /// never reach `CKContainer(identifier:)` and crash.
    public static var buildCanUseCloudKit: Bool {
        #if os(macOS)
        guard let task = SecTaskCreateFromSelf(nil) else { return false }
        let value = SecTaskCopyValueForEntitlement(task, "com.apple.developer.icloud-services" as CFString, nil)
        return (value as? [String])?.contains("CloudKit") ?? false
        #else
        return appDeclaresCloudKit
        #endif
    }

    /// iOS only: the app's own word that this build carries the iCloud
    /// entitlement. Ignored on the Mac. See `buildCanUseCloudKit`.
    public static var appDeclaresCloudKit = false

    // MARK: Turning it on and off

    public func enable() async {
        guard engine == nil else { return }
        guard Self.buildCanUseCloudKit else {
            status = .unavailable("Sync is not available in this build of Shhhcribble.")
            return
        }
        let container = CKContainer(identifier: containerID)
        self.container = container
        do {
            guard try await container.accountStatus() == .available else {
                status = .unavailable("Sign in to iCloud in System Settings to turn sync on.")
                return
            }
        } catch {
            status = .unavailable("iCloud could not be reached. \(error.localizedDescription)")
            return
        }

        let saved = store.syncEngineState.flatMap {
            try? JSONDecoder().decode(CKSyncEngine.State.Serialization.self, from: $0)
        }
        let bridge = Bridge(owner: self)
        self.bridge = bridge
        var configuration = CKSyncEngine.Configuration(database: container.privateCloudDatabase,
                                                       stateSerialization: saved, delegate: bridge)
        configuration.automaticallySync = true
        let engine = CKSyncEngine(configuration)
        self.engine = engine
        if saved == nil {
            engine.state.add(pendingDatabaseChanges: [.saveZone(CKRecordZone(zoneID: zoneID))])
        }

        // Every change to the library, from any screen, ends up here.
        changes = store.objectWillChange
            .debounce(for: .seconds(1), scheduler: DispatchQueue.main)
            .sink { [weak self] _ in
                Task { @MainActor in self?.reconcile() }
            }
        status = .syncing
        reconcile()
        await syncNow()
    }

    /// Stop syncing and forget what has synced. **The library on this device
    /// is not touched**, and nothing is deleted from iCloud.
    public func disable() {
        changes = nil
        let old = engine
        engine = nil
        bridge = nil
        Task { await old?.cancelOperations() }
        store.clearSyncBookkeeping()
        status = .off
    }

    public func syncNow() async {
        guard let engine else { return }
        status = .syncing
        do {
            try await engine.fetchChanges()
            try await engine.sendChanges()
            if heldDeletes.isEmpty { status = .upToDate(Date()) }
        } catch {
            status = .failed(error.localizedDescription)
            log.error("Sync failed: \(error.localizedDescription, privacy: .public)")
        }
    }

    // MARK: What to send

    /// Queue whatever differs between the library and the server's last known
    /// copy. Safe to call at any time and as often as wanted.
    public func reconcile() {
        guard let engine, !applyingRemote else { return }
        let rows = store.syncRows(includeDictations: includeDictations)
        let book = store.syncBookkeeping()
        let local = Dictionary(uniqueKeysWithValues: rows.map { ($0.recordName, $0.contentHash) })
        let known = book.mapValues { $0.contentHash }
        // Rows still in the library that this device is choosing not to send
        // (dictations, with that switch off) are left alone on the server.
        // The bin counts as still here: a binned dictation must not be read
        // as deleted just because dictations are not being sent.
        let here = Set((store.transcripts + store.trashedTranscripts).map(\.id.uuidString))
        let kept = Set(book.keys.filter { local[$0] == nil && here.contains($0) })
        var plan = SyncPlanner.plan(local: local, known: known, kept: kept)
        if !deletesConfirmed, SyncPlanner.deletesNeedConfirmation(plan, knownCount: known.count) {
            // Too many rows are gone to assume the user meant it. Send the
            // saves, hold the deletes, and ask.
            heldDeletes = plan.deletes
            plan.deletes = []
            status = .needsConfirmation(deletes: heldDeletes.count)
        } else {
            heldDeletes = []
            deletesConfirmed = false
            if case .needsConfirmation = status { status = .syncing }
        }
        guard !plan.saves.isEmpty || !plan.deletes.isEmpty else { return }
        engine.state.add(pendingRecordZoneChanges:
            plan.saves.map { .saveRecord(CKRecord.ID(recordName: $0, zoneID: zoneID)) }
            + plan.deletes.map { .deleteRecord(CKRecord.ID(recordName: $0, zoneID: zoneID)) })
    }

    /// The user meant it: delete the held rows from iCloud and everywhere.
    public func confirmHeldDeletes() {
        guard !heldDeletes.isEmpty else { return }
        deletesConfirmed = true
        reconcile()
    }

    /// The user did not mean it: bring the held rows back from iCloud. Their
    /// bookkeeping is dropped first, so nothing can read them as deletes
    /// while the fetch runs, and each row that comes back is written in.
    public func restoreHeldRows() async {
        guard let container, !heldDeletes.isEmpty else { return }
        let names = heldDeletes
        heldDeletes = []
        for name in names { store.removeSyncBookkeeping(name) }
        status = .syncing
        let ids = names.map { CKRecord.ID(recordName: $0, zoneID: zoneID) }
        applyingRemote = true
        defer { applyingRemote = false }
        do {
            // CloudKit takes a few hundred ids at a time.
            for start in stride(from: 0, to: ids.count, by: 200) {
                let batch = Array(ids[start..<min(start + 200, ids.count)])
                for (_, result) in try await container.privateCloudDatabase.records(for: batch) {
                    if case .success(let record) = result, let row = SyncRecordCoder.row(from: record) {
                        store.applyRemote(row, systemFields: SyncRecordCoder.systemFields(of: record))
                    }
                }
            }
            status = .upToDate(Date())
        } catch {
            status = .failed(error.localizedDescription)
        }
    }

    fileprivate func record(for id: CKRecord.ID) -> CKRecord? {
        guard let row = store.syncRow(named: id.recordName, includeDictations: includeDictations) else {
            engine?.state.remove(pendingRecordZoneChanges: [.saveRecord(id)])
            return nil
        }
        let systemFields = store.syncBookkeeping()[id.recordName]?.systemFields
        return SyncRecordCoder.record(for: row, zoneID: zoneID, systemFields: systemFields)
    }

    fileprivate func nextBatch(_ context: CKSyncEngine.SendChangesContext) async -> CKSyncEngine.RecordZoneChangeBatch? {
        guard let engine else { return nil }
        let scope = context.options.scope
        let pending = engine.state.pendingRecordZoneChanges.filter { scope.contains($0) }
        return await CKSyncEngine.RecordZoneChangeBatch(pendingChanges: pending) { [weak self] id in
            await self?.record(for: id)
        }
    }

    // MARK: What came back

    fileprivate func handle(_ event: CKSyncEngine.Event) {
        switch event {
        case .stateUpdate(let update):
            store.syncEngineState = try? JSONEncoder().encode(update.stateSerialization)

        case .accountChange(let change):
            switch change.changeType {
            case .signIn:
                reconcile()
            case .signOut, .switchAccounts:
                // A different account, or none: what synced before says
                // nothing about this one. The library itself stays.
                disable()
                status = .unavailable("The iCloud account changed. Turn sync on again to use the new one.")
            @unknown default:
                break
            }

        case .fetchedRecordZoneChanges(let changes):
            applyingRemote = true
            for modification in changes.modifications { receive(modification.record) }
            for deletion in changes.deletions { store.applyRemoteDeletion(recordName: deletion.recordID.recordName) }
            applyingRemote = false
            let names = changes.modifications.map(\.record.recordID.recordName) + changes.deletions.map(\.recordID.recordName)
            let ids = Set(names.compactMap(UUID.init(uuidString:)))
            if !ids.isEmpty { onRemoteChange?(ids) }
            // What arrived may differ from what is now here (a device keeps
            // facts a record left out), so look again and send any difference.
            if !ids.isEmpty { reconcile() }

        case .sentRecordZoneChanges(let sent):
            applyingRemote = true
            for record in sent.savedRecords {
                if let row = SyncRecordCoder.row(from: record) {
                    store.recordSynced(row, systemFields: SyncRecordCoder.systemFields(of: record))
                }
            }
            for id in sent.deletedRecordIDs { store.removeSyncBookkeeping(id.recordName) }
            for failure in sent.failedRecordSaves { resolve(failure) }
            applyingRemote = false
            reconcile()

        case .fetchedDatabaseChanges(let changes):
            // The zone was deleted elsewhere (the user removed the app's
            // iCloud data). Forget the bookkeeping; the library stays, and
            // the next reconcile sends it again into a new zone.
            if changes.deletions.contains(where: { $0.zoneID == zoneID }) {
                store.clearSyncBookkeeping()
                engine?.state.add(pendingDatabaseChanges: [.saveZone(CKRecordZone(zoneID: zoneID))])
                reconcile()
            }

        case .didFetchChanges, .didSendChanges:
            if case .syncing = status, heldDeletes.isEmpty { status = .upToDate(Date()) }

        case .sentDatabaseChanges, .willFetchChanges, .willFetchRecordZoneChanges,
             .didFetchRecordZoneChanges, .willSendChanges:
            break

        @unknown default:
            break
        }
    }

    /// A record arrived from the server. If this device has an edit of the
    /// same row that has not been sent yet, the conflict rule decides;
    /// otherwise the server's copy is simply written in.
    private func receive(_ record: CKRecord) {
        guard let remote = SyncRecordCoder.row(from: record) else { return }
        let systemFields = SyncRecordCoder.systemFields(of: record)
        let book = store.syncBookkeeping()[remote.recordName]
        guard let local = store.syncRow(named: remote.recordName, includeDictations: true),
              local.contentHash != book?.contentHash,
              local.contentHash != remote.contentHash else {
            store.applyRemote(remote, systemFields: systemFields)
            return
        }
        let (row, winner) = SyncConflict.merged(local: local, remote: remote)
        if winner == .remote, row == remote {
            store.applyRemote(remote, systemFields: systemFields)
        } else {
            // This device's edit stands (or the two were merged). Write the
            // merged row in, remember the server's change tag, and send it.
            store.applyRemote(row, systemFields: systemFields)
            var entry = store.syncBookkeeping()[row.recordName] ?? SyncBookkeeping(kind: row.kind)
            entry.contentHash = remote.contentHash
            store.setSyncBookkeeping(row.recordName, entry)
            engine?.state.add(pendingRecordZoneChanges: [.saveRecord(record.recordID)])
        }
    }

    private func resolve(_ failure: CKSyncEngine.Event.SentRecordZoneChanges.FailedRecordSave) {
        let id = failure.record.recordID
        switch failure.error.code {
        case .serverRecordChanged:
            if let server = failure.error.serverRecord { receive(server) }
        case .zoneNotFound, .userDeletedZone:
            engine?.state.add(pendingDatabaseChanges: [.saveZone(CKRecordZone(zoneID: zoneID))])
            engine?.state.add(pendingRecordZoneChanges: [.saveRecord(id)])
        case .unknownItem:
            // The record is gone from the server: it was deleted elsewhere.
            // Delete beats edit.
            store.applyRemoteDeletion(recordName: id.recordName)
        default:
            // Network and rate-limit errors are retried by the engine itself.
            log.error("Could not save \(id.recordName, privacy: .public): \(failure.error.localizedDescription, privacy: .public)")
        }
    }

    /// CloudKit calls its delegate from its own queue; this hops to the main
    /// actor, where the store lives.
    private final class Bridge: CKSyncEngineDelegate, @unchecked Sendable {
        weak var owner: LibrarySync?
        init(owner: LibrarySync) { self.owner = owner }

        func handleEvent(_ event: CKSyncEngine.Event, syncEngine: CKSyncEngine) async {
            await owner?.handle(event)
        }

        func nextRecordZoneChangeBatch(_ context: CKSyncEngine.SendChangesContext,
                                       syncEngine: CKSyncEngine) async -> CKSyncEngine.RecordZoneChangeBatch? {
            await owner?.nextBatch(context)
        }
    }
}
