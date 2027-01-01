import Foundation
import SpaceHelperCore

/// Shared by the local dashboard and the background writer. A remote
/// dashboard follows these phases without opening an index of its own.
package enum MonitoringPhase: Sendable {
    case idle, starting, running, stopping, terminating

    package var isMonitoring: Bool { self == .starting || self == .running }
    package static func startupSlots(inUse: Int) -> Int { max(0, 2 - inUse) }
}

/// Keep the on-disk naming and the activity scope independent. App-owned
/// files are scanner exclusions, never additional archive scope entries.
package struct MonitoringFiles: Sendable {
    package let snapshot: URL
    package let history: URL
    package let legacy: URL
    package let calibration: URL
    /// Named files only. The history writer owns segment and recovery
    /// directories and must be drained before deleting the last reference.
    package var removalFiles: [URL] {
        [snapshot, SnapshotStore.deltaURL(for: snapshot), history,
         ChangeHistoryStore.recentURL(for: history), legacy, calibration, delivery, verification]
    }
    package let delivery: URL
    var verification: URL { snapshot.appendingPathExtension("pending-check") }

    package init(snapshot: URL) {
        self.snapshot = snapshot
        history = ChangeHistoryStore.activityURL(for: snapshot)
        legacy = ChangeHistoryStore.legacyURL(for: snapshot)
        calibration = snapshot.deletingPathExtension().appendingPathExtension("calibration.json")
        delivery = snapshot.deletingLastPathComponent().appendingPathComponent("Delivery/"
            + snapshot.deletingPathExtension().lastPathComponent)
    }

    package func exclusions(root: String, configured: Set<String>, recorder: DiagnosticsRecorder?) -> Set<String> {
        var result = configured.union([snapshot, SnapshotStore.deltaURL(for: snapshot), history,
            ChangeHistoryStore.recentURL(for: history), ChangeHistoryStore.segmentURL(for: history),
            ChangeHistoryStore.recoveryURL(for: history), legacy, calibration, delivery, verification].map(\.path))
        if let recorder {
            let folder = recorder.url.deletingLastPathComponent().path
            if folder == root {
                result.formUnion([recorder.url.path, recorder.previousURL.path])
            } else if PathRules.contains(folder, under: root),
                      !configured.contains(where: { PathRules.contains(folder, under: $0) }) {
                result.insert(folder)
            }
        }
        return result
    }

    /// Frozen browsing never creates a writer, attaches activity to the index,
    /// registers a watcher or changes the stored session's time boundary.
    /// `volumeUUID` names the disk of the index if that is not the startup disk.
    /// The disk need not be connected.
    package func readStopped(root: String, stoppedAt: Date?, retentionDays: Int, scopeExclusions: Set<String>,
                             volumeUUID: String? = nil, diagnostics: DiagnosticsRecorder? = nil) throws
        -> (controller: IndexController, activity: SpaceActivity, date: Date?) {
        let snapshots = SnapshotStore()
        // The disk of the index can be mounted elsewhere since it was saved.
        let saved = volumeUUID == nil ? try snapshots.load(from: snapshot, expectedRoot: root, diagnostics: diagnostics)
            : try snapshots.load(from: snapshot, movedTo: root, diagnostics: diagnostics)
        try Task.checkCancellation()
        let store = snapshots.store(from: saved)
        try store.prepareStoredAllocationEstimates()
        let controller = IndexController(rootPath: root, store: store, savedFSEventsUUID: saved.fsEventsUUID)
        let date = stoppedAt ?? (try? snapshot.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate)
        let activity = SpaceActivity(root: root, now: date ?? Date(), stopped: true)
        activity.setRetention(days: retentionDays)
        let previous = ChangeHistoryStore.load(from: history) ?? ChangeHistoryStore.load(from: legacy)
        _ = Self.restore(previous, into: activity, controller: controller, saved: saved,
                         scope: [saved.fsEventsUUID ?? "unknown"] + scopeExclusions.sorted(),
                         volume: volumeUUID ?? Self.volumeID(root), follows: volumeUUID != nil, stopped: true)
        controller.restoreStoppedCoverage(at: verification, activity: activity)
        return (controller, activity, date)
    }

    fileprivate static func volumeID(_ root: String) -> String? {
        try? URL(fileURLWithPath: root).resourceValues(forKeys: [.volumeUUIDStringKey]).volumeUUIDString
    }

    fileprivate static func restore(_ previous: StoredChangeHistory?, into activity: SpaceActivity, controller: IndexController,
                                    saved: IndexSnapshot?, scope: [String], volume: String?, follows: Bool, stopped: Bool) -> SpaceActivity.Restoration? {
        guard let previous else { return nil }
        let (root, eventID, records, allocated) = controller.withStore {
            ($0.rootPath, $0.lastEventID, $0.recordCount, $0.totals(at: $0.rootPath)?.allocatedSize ?? 0)
        }
        guard let archive = previous.activity else {
            ChangeHistoryStore.migrate(previous, into: activity, root: root)
            return nil
        }
        return activity.restore(follows ? archive.moved(to: root) : archive, scope: scope, fileSystemVolumeUUID: volume,
            eventID: eventID, records: records, allocated: allocated,
            stopped: stopped, indexSavedAt: saved?.savedAt, checkpointID: saved?.checkpointID,
            preserveScopeHistory: true)
    }
}

/// One owner per writable index. Opening and starting are separate so the
/// caller can publish a preview and fence a history clear before replay.
/// The controller owns scan cancellation and the writer serializes archive IO.
package final class MonitoringSession: @unchecked Sendable {
    package let controller: IndexController
    package let activity: SpaceActivity
    package let restoredIndex: Bool
    private let journalID: String?
    package let restoration: SpaceActivity.Restoration?
    private let files: MonitoringFiles
    private let writer: ChangeHistoryStore.Writer
    private let scope: [String]
    private let volume: String?
    private let recorder: DiagnosticsRecorder?
    private var unmountRequests: UnmountRequests?
    private let state = NSCondition()
    private enum Stage { case ready, starting, running, closing, closed, retryClose }
    private var stage = Stage.ready
    // A new owner or an application quit can retry a failed stop. Neither
    // knows the original stop time or the journal captured by the caller.
    private struct CloseRequest {
        let save: Bool
        let keepingIndex: Bool
        let stoppedAt: Date?
        let calibration: CalibrationJournal?
        var indexSaved = false
        var historySaved = false
    }
    private var pendingClose: CloseRequest?
    private var historyWrites = 0
    private var journalGeneration: UInt64 = 0
    private var failedJournal: (value: CalibrationJournal, retry: Date)?

    /// `onOpened` receives the controller of a saved index as soon as it can be
    /// read. The later checkpoints and the change history are restored after that.
    /// Only `DatasetOwner` calls this. It has checked `volumeUUID`. Throws if
    /// the index of a disk that is mounted elsewhere now cannot be rewritten.
    init(root: String, volumeUUID: String? = nil, files: MonitoringFiles, activity: SpaceActivity,
         writer: ChangeHistoryStore.Writer, exclusions: Set<String>, scopeExclusions: Set<String>,
         reuseSnapshotExclusions: Bool = false, latency: TimeInterval? = nil,
         historyPollMaximumDelay: TimeInterval = IndexController.defaultHistoryPollMaximumDelay,
         recorder: DiagnosticsRecorder? = nil, onOpened: (IndexController) -> Void = { _ in }) throws {
        self.files = files
        self.activity = activity
        self.writer = writer
        self.recorder = recorder
        let snapshots = SnapshotStore()
        let stages = recorder?.isEnabled == true ? recorder : nil
        var opened = try? snapshots.open(files.snapshot, expectedRoot: volumeUUID == nil ? root : nil, diagnostics: stages)
        if volumeUUID != nil, let saved = opened {
            do {
                if let current = try snapshots.relocating(saved, to: root, at: files.snapshot, diagnostics: stages) { opened = current }
                else if saved.store.rootPath != root { throw MonitoringError.rootUnavailable(root) }
            } catch {
                // The file is unchanged. The disk is only read again as a whole.
                var event = DiagnosticsEvent(category: "snapshot_relocate_failed")
                event.details["code"] = String((error as NSError).code)
                recorder?.record(event, preserve: true)
                guard saved.store.rootPath == root else { throw DatasetOwner.NotRelocated() }
                opened = try? snapshots.open(files.snapshot, expectedRoot: root, diagnostics: stages)
            }
        }
        restoredIndex = opened != nil
        var inherited = reuseSnapshotExclusions ? opened?.excludedPaths ?? [] : []
        if root == "/" {
            inherited.remove(StartupLayout.data)
            inherited.subtract(StartupLayout.duplicateRoots)
        }
        let controller = IndexController(rootPath: root, store: opened?.store, savedFSEventsUUID: opened?.fsEventsUUID,
                                     excludedPaths: exclusions.union(inherited), latency: latency,
                                     diagnostics: recorder, historyPollMaximumDelay: historyPollMaximumDelay)
        controller.deliveryFile = files.delivery
        controller.configureDeferredVerification(at: files.verification)
        controller.requiredVolume = volumeUUID.flatMap(UUID.init(uuidString:))
        self.controller = controller
        if opened != nil { onOpened(controller) }
        let saved = opened.map(controller.restore)
        if saved != nil { controller.prepareRestoredActivity() }
        journalID = FSEventsWatcher.volumeUUID(for: root)
        scope = [journalID ?? "unknown"] + scopeExclusions.union(inherited).sorted()
        volume = volumeUUID ?? MonitoringFiles.volumeID(root)
        let archive = writer.prepare(files.history)
        let previous = archive.history ?? (archive.issue == nil ? ChangeHistoryStore.load(from: files.legacy) : nil)
        restoration = MonitoringFiles.restore(previous, into: activity, controller: controller, saved: saved,
                                              scope: scope, volume: volume, follows: volumeUUID != nil, stopped: false)
        if let mode = restoration {
            var event = DiagnosticsEvent(category: "activity_restore")
            event.details["mode"] = mode.rawValue
            recorder?.record(event)
        }
        if let issue = archive.issue {
            activity.markHistoryUnavailable(since: archive.history?.activity?.lastSavedDate)
            var event = DiagnosticsEvent(category: "activity_history_recovery")
            event.details = ["reason": issue.rawValue, "writes": "separate"]
            recorder?.record(event)
        }
        controller.observeActivity(activity, indexSavedAt: saved?.savedAt, checkpointID: saved?.checkpointID,
            baseCheckpointID: saved?.baseCheckpointID,
            persistence: ChangeHistoryStore.IndexHistory(url: files.history, writer: writer, scope: scope, volume: volume))
    }

    package func loadCalibration() -> CalibrationJournal {
        var journal = CalibrationStore.load(from: files.calibration, expectedVolumeUUID: journalID)
        journal.adopt(root: controller.withStore { $0.rootPath })
        return journal
    }

    package func recordBacklog(_ isBehind: Bool, status: MonitoringStatus) {
        var event = DiagnosticsEvent(category: isBehind ? "event_backlog" : "event_backlog_cleared")
        event.eventID = status.processedEventID
        event.details = ["oldestEventMilliseconds": String(status.oldestEventAgeMilliseconds),
                         "pendingEvents": String(status.pendingEventCount), "recoveryEvents": String(status.recoveryEventCount),
                         "deferredEvents": String(status.deferredEventCount), "deepQueue": String(status.queuedDeepScanCount)]
        recorder?.record(event, preserve: true)
    }

    package func saveCalibration(_ journal: CalibrationJournal) {
        state.withLock {
            guard stage == .running else { return }
            if let failedJournal {
                self.failedJournal = (journal, failedJournal.retry)
            } else {
                enqueueCalibration(journal)
            }
        }
    }

    /// Only a journal already eligible for publication can enter this
    /// slot. Never retry a newer cursor still waiting for its index.
    func retryCalibration(at now: Date) {
        state.withLock {
            guard stage == .running, let failedJournal, now >= failedJournal.retry else { return }
            self.failedJournal = nil
            enqueueCalibration(failedJournal.value)
        }
    }

    private func enqueueCalibration(_ journal: CalibrationJournal) {
        journalGeneration &+= 1
        let generation = journalGeneration
        CalibrationStore.saveAsync(journal, to: files.calibration) { [weak self] issue in
            guard let self else { return }
            self.state.withLock {
                guard self.stage == .running, generation == self.journalGeneration else { return }
                if issue != nil { self.failedJournal = (journal, Date() + 60) }
                self.controller.reportCalibrationWrite(issue)
            }
        }
    }

    package func start(onInitialProgress: (@Sendable () -> Void)? = nil,
                       onSnapshotRescan: (@Sendable () -> Void)? = nil) throws {
        try state.withLock {
            guard stage == .ready else { throw CancellationError() }
            stage = .starting
        }
        let started = ProcessInfo.processInfo.systemUptime
        defer {
            if let recorder {
                var event = DiagnosticsEvent(category: "monitor_start")
                event.durationMilliseconds = (ProcessInfo.processInfo.systemUptime - started) * 1000
                recorder.record(event)
            }
        }
        do {
            // The startup disk cannot be ejected.
            let root = controller.withStore { $0.rootPath }
            if root != "/" {
                let requests = UnmountRequests(root: root) { [controller] in
                    controller.prepareForUnmount()
                }
                try state.withLock {
                    guard stage == .starting else {
                        requests?.stop()
                        throw CancellationError()
                    }
                    unmountRequests = requests
                }
            }
            try? FileManager.default.createDirectory(at: files.delivery.deletingLastPathComponent(), withIntermediateDirectories: true)
            try controller.start(onInitialProgress: onInitialProgress, onSnapshotRescan: onSnapshotRescan)
            controller.configurePersistence(at: files.snapshot, options: PersistenceOptions(initialSaveDelay: 1))
            try state.withLock {
                guard stage == .starting else { throw CancellationError() }
                stage = .running
            }
        } catch {
            try? close()
            throw error
        }
    }

    package struct HistoryCheckpoint: Sendable {
        fileprivate let session: MonitoringSession
        fileprivate let generation: UInt64

        package func save(stoppedAt: Date? = nil, periodic: Bool = false) throws {
            try session.state.withLock {
                guard session.stage == .running else { throw CancellationError() }
                session.historyWrites += 1
            }
            defer {
                session.state.withLock {
                    session.historyWrites -= 1
                    session.state.broadcast()
                }
            }
            try session.writeHistory(generation: generation, stoppedAt: stoppedAt, periodic: periodic)
        }
    }

    package func clearHistory(now: Date = Date()) {
        writer.clear(files.history, starting: now, legacy: files.legacy)
        activity.clear(now: now)
    }

    package func historyCheckpoint() -> HistoryCheckpoint {
        HistoryCheckpoint(session: self, generation: writer.currentGeneration)
    }

    private func writeHistory(generation: UInt64, stoppedAt: Date?, periodic: Bool) throws {
        let archive = controller.withStore { store in
            activity.archive(scope: scope, fileSystemVolumeUUID: volume, eventID: store.lastEventID,
                             records: store.recordCount, allocated: store.totals(at: store.rootPath)?.allocatedSize ?? 0,
                             now: stoppedAt ?? Date(), stopped: stoppedAt != nil)
        }
        try writer.save(archive, to: files.history, periodic: periodic, expectedGeneration: generation)
    }

    var answersUnmountRequests: Bool { state.withLock { unmountRequests != nil } }

    /// Returns false for a session that nobody has closed yet.
    func finishClosing() throws -> Bool {
        let closing = state.withLock { stage == .closing || stage == .closed || stage == .retryClose }
        if closing { try close() }
        return closing
    }

    /// Stop may race initial registration. A terminal stop fences a late
    /// start in IndexController itself. Never wait for startup on its queue.
    package func close(keepingIndex: Bool = false, stoppedAt: Date? = nil,
                       calibration: CalibrationJournal? = nil) throws {
        state.lock()
        while stage == .closing { state.wait() }
        if stage == .closed { state.unlock(); return }
        var request = pendingClose ?? CloseRequest(save: stage == .running, keepingIndex: keepingIndex,
                                                   stoppedAt: stoppedAt, calibration: calibration)
        stage = .closing
        // Fence work already handed to a history queue before another owner
        // can open the same checkpoint. Do not hold this lock during IO.
        while historyWrites != 0 { state.wait() }
        let requests = unmountRequests
        unmountRequests = nil
        state.unlock()
        requests?.stop()
        var finished = false
        defer {
            state.lock()
            stage = finished ? .closed : .retryClose
            pendingClose = finished ? nil : request
            state.broadcast()
            state.unlock()
        }
        // A blocked calibration file must not keep rewriting a large, already
        // committed history. No other writer can advance these stages.
        if !request.indexSaved {
            if request.keepingIndex && request.save { try controller.stopKeepingIndex() }
            else { try controller.stopForTermination() }
            request.indexSaved = true
        }
        if request.save {
            if !request.historySaved {
                try writeHistory(generation: writer.currentGeneration, stoppedAt: request.stoppedAt, periodic: false)
                request.historySaved = true
            }
            if let calibration = request.calibration { try CalibrationStore.saveSync(calibration, to: files.calibration) }
        }
        finished = true
    }
}
