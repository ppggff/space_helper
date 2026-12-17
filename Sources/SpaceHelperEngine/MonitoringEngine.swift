import CryptoKit
import Foundation
import SpaceHelperCore
import SpaceHelperProtocol

// All lifecycle operations run on the owning service's serial queue.
// The existing IndexController owns its own index, event and checkpoint queues.
package final class MonitoringEngine {
    package let root: String
    let session = UUID()
    let restoredIndex: Bool
    let controller: IndexController
    let activity: SpaceActivity
    private let history: URL
    private let writer = ChangeHistoryStore.Writer()
    private let journal: [String]
    private let volume: String?
    private var nextSave = Date().addingTimeInterval(300)
    private var nextCalibration = Date().addingTimeInterval(3 * 86400)
    private let calibrationLock = NSLock()
    private var calibrating = false
    private var savedRevision: UInt64?
    private let lock: Int32

    package init(root: String, storage: URL, sharedEvents: SharedFSEvents? = nil) throws {
        let normalized = PathRules.normalize(root)
        guard root.hasPrefix("/"), normalized == root, !root.utf8.contains(0),
              !PathRules.contains(root, under: storage.path),
              try DirectoryScanner().metadata(at: root)?.kind == .directory else { throw ServiceFailure.invalid }
        self.root = root
        let key = SHA256.hash(data: Data(root.utf8)).map { String(format: "%02x", $0) }.joined()
        let snapshot = storage.appendingPathComponent(key + ".shidx")
        let fd = open(snapshot.path + ".lock", O_CREAT | O_RDWR | O_CLOEXEC | O_NOFOLLOW, 0o600)
        guard fd >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        guard flock(fd, LOCK_EX | LOCK_NB) == 0 else { close(fd); throw ServiceFailure.busy }
        lock = fd
        history = ChangeHistoryStore.activityURL(for: snapshot)
        let snapshots = SnapshotStore()
        let saved = try? snapshots.load(from: snapshot, expectedRoot: root)
        restoredIndex = saved != nil
        let exclusions: Set<String> = [storage.path]
        let store = saved.map { snapshots.store(from: $0) } ?? IndexStore(rootPath: root)
        if let sharedEvents {
            controller = IndexController(rootPath: root, store: store, excludedPaths: exclusions,
                                         sharedEvents: sharedEvents)
        } else {
            controller = IndexController(rootPath: root, store: store, savedFSEventsUUID: saved?.fsEventsUUID,
                                         excludedPaths: exclusions)
        }
        activity = SpaceActivity(root: root)
        journal = [FSEventsWatcher.volumeUUID(for: root) ?? "unknown"] + exclusions.sorted()
        volume = try? URL(fileURLWithPath: root).resourceValues(forKeys: [.volumeUUIDStringKey]).volumeUUIDString
        let opened = writer.prepare(history)
        if let archive = opened.history?.activity {
            activity.restore(archive, scope: journal, fileSystemVolumeUUID: volume,
                             eventID: store.lastEventID, records: store.recordCount,
                             allocated: store.totals(at: root)?.allocatedSize ?? 0, indexSavedAt: saved?.savedAt,
                             checkpointID: saved?.checkpointID)
        }
        if opened.issue != nil { activity.markHistoryUnavailable(since: opened.history?.activity?.lastSavedDate) }
        controller.observeActivity(activity, indexSavedAt: saved?.savedAt, checkpointID: saved?.checkpointID,
                                   baseCheckpointID: saved?.baseCheckpointID,
                                   persistence: ChangeHistoryStore.IndexHistory(url: history, writer: writer,
                                                                                scope: journal, volume: volume))
        do { try controller.start() }
        catch { controller.stop(); throw error }
        controller.configurePersistence(at: snapshot, options: PersistenceOptions(initialSaveDelay: 1))
        if let last = controller.currentStatus().lastCalibrationDate {
            nextCalibration = last.addingTimeInterval(3 * 86400)
        }
    }

    deinit { close(lock) }

    func matchesDirectory(_ path: String) -> Bool {
        guard root == path, let entry = try? DirectoryScanner().metadata(at: path),
              entry.kind == .directory else { return false }
        return controller.withStore { $0.record(at: path)?.identity == entry.identity }
    }

    // A checkpoint leaves both the stream and the persisted monitoring intent
    // intact. Only acknowledge it after both writes have succeeded.
    package func checkpoint() throws {
        try controller.flushCheckpoint()
        try saveHistory(periodic: false)
    }

    package func stop() throws {
        try controller.stopForTermination()
        try saveHistory(periodic: false)
    }

    private func saveHistory(periodic: Bool) throws {
        let revision = activity.persistenceRevision
        if periodic && revision == savedRevision { return }
        let archive = controller.withStore { store in
            activity.archive(scope: journal, fileSystemVolumeUUID: volume, eventID: store.lastEventID,
                             records: store.recordCount, allocated: store.totals(at: root)?.allocatedSize ?? 0,
                             stopped: !periodic)
        }
        try writer.save(archive, to: history, periodic: periodic)
        savedRevision = revision
    }

    package func maintain(now: Date = Date()) throws {
        if now >= nextSave {
            nextSave = now.addingTimeInterval(300)
            try saveHistory(periodic: true)
        }
        let due = calibrationLock.withLock { now >= nextCalibration && !calibrating }
        if due, controller.currentStatus().eventQueueCaughtUp { calibrate() }
    }

    // Keep XPC queries and termination responsive while the existing controller
    // builds its replacement. stopForTermination cancels an outstanding rebuild.
    package func calibrate() {
        guard calibrationLock.withLock({
            guard !calibrating else { return false }
            calibrating = true
            return true
        }) else { return }
        DispatchQueue.global(qos: .utility).async { [weak self, controller] in
            let installed = (try? controller.rebuild(directoryDelay: 0.001)) == true
            guard let self else { return }
            self.calibrationLock.withLock {
                self.nextCalibration = Date().addingTimeInterval(installed ? 3 * 86400 : 3600)
                self.calibrating = false
            }
        }
    }

    // Never publish a partial measurement as a replacement for a whole tree.
    package func measurement() -> TreeSize? {
        try? restrictedMeasurement().get()
    }

    // currentStatus also exposes scan coverage failures via lastError. Keep
    // those distinct from a failed stream and never export an internal path.
    static func restrictedFailure(_ status: MonitoringStatus, root: String) -> RestrictedFailure? {
        guard status.isWatching else { return .unavailable }
        guard status.lastError != nil else { return nil }
        guard let issue = status.lastScanIssue else { return .unavailable }
        switch issue.code {
        case EFTYPE, ELOOP, EXDEV: return issue.path == root ? .policy : .subtreePolicy
        case EACCES, EPERM: return issue.path == root ? .unreadable : .incomplete
        default: return .unavailable
        }
    }

    func restrictedMeasurement() -> Result<TreeSize, RestrictedFailure> {
        let status = controller.currentStatus()
        if let failure = Self.restrictedFailure(status, root: root) { return .failure(failure) }
        guard status.eventQueueCaughtUp, !status.isRebuilding else { return .failure(.catchingUp) }
        return controller.withStore { store in
            guard store.uncoveredPaths(under: root).isEmpty, let totals = store.totals(at: root) else {
                return .failure(.incomplete)
            }
            return .success(TreeSize(bytes: totals.allocatedSize, files: totals.fileCount))
        }
    }

    package func candidates() -> Set<SystemTree> {
        controller.withStore { store in
            Set(Overlay.candidates(in: store, excluding: []).compactMap { SystemTree.byPath[$0.path] })
        }
    }
}

package func privateDirectory(_ url: URL) throws -> URL {
    let path = url.path
    guard mkdir(path, 0o700) == 0 || errno == EEXIST else { throw POSIXError(.EACCES) }
    let fd = open(path, O_RDONLY | O_DIRECTORY | O_CLOEXEC | O_NOFOLLOW_ANY)
    guard fd >= 0 else { throw ServiceFailure.invalid }
    defer { close(fd) }
    var st = stat()
    guard fstat(fd, &st) == 0, st.st_uid == geteuid(), st.st_mode & 0o077 == 0 else {
        throw ServiceFailure.invalid
    }
    return url
}
