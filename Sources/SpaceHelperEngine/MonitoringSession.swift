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

    package init(snapshot: URL) {
        self.snapshot = snapshot
        history = ChangeHistoryStore.activityURL(for: snapshot)
        legacy = ChangeHistoryStore.legacyURL(for: snapshot)
        calibration = snapshot.deletingPathExtension().appendingPathExtension("calibration.json")
    }

    package func exclusions(root: String, configured: Set<String>, recorder: DiagnosticsRecorder?) -> Set<String> {
        var result = configured.union([snapshot, SnapshotStore.deltaURL(for: snapshot), history,
            ChangeHistoryStore.recentURL(for: history), ChangeHistoryStore.segmentURL(for: history),
            ChangeHistoryStore.recoveryURL(for: history), legacy, calibration].map(\.path))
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
    package func readStopped(root: String, stoppedAt: Date?, retentionDays: Int, scopeExclusions: Set<String>,
                             diagnostics: DiagnosticsRecorder? = nil) throws
        -> (controller: IndexController, activity: SpaceActivity, date: Date?) {
        let snapshots = SnapshotStore()
        let saved = try snapshots.load(from: snapshot, expectedRoot: root, diagnostics: diagnostics)
        try Task.checkCancellation()
        let store = snapshots.store(from: saved)
        let controller = IndexController(rootPath: root, store: store, savedFSEventsUUID: saved.fsEventsUUID)
        let date = stoppedAt ?? (try? snapshot.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate)
        let activity = SpaceActivity(root: root, now: date ?? Date(), stopped: true)
        activity.setRetention(days: retentionDays)
        let previous = ChangeHistoryStore.load(from: history) ?? ChangeHistoryStore.load(from: legacy)
        _ = Self.restore(previous, into: activity, store: store, saved: saved,
                         scope: [saved.fsEventsUUID ?? "unknown"] + scopeExclusions.sorted(),
                         volume: Self.volumeID(root), stopped: true)
        return (controller, activity, date)
    }

    fileprivate static func volumeID(_ root: String) -> String? {
        try? URL(fileURLWithPath: root).resourceValues(forKeys: [.volumeUUIDStringKey]).volumeUUIDString
    }

    fileprivate static func restore(_ previous: StoredChangeHistory?, into activity: SpaceActivity, store: IndexStore,
                                    saved: IndexSnapshot?, scope: [String], volume: String?, stopped: Bool,
                                    migrateLegacy: Bool = true) -> SpaceActivity.Restoration? {
        guard let previous else { return nil }
        guard let archive = previous.activity else {
            if migrateLegacy { ChangeHistoryStore.migrate(previous, into: activity, root: store.rootPath) }
            return nil
        }
        return activity.restore(archive, scope: scope, fileSystemVolumeUUID: volume,
            eventID: store.lastEventID, records: store.recordCount, allocated: store.totals(at: store.rootPath)?.allocatedSize ?? 0,
            stopped: stopped, indexSavedAt: saved?.savedAt, checkpointID: saved?.checkpointID)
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
    private let state = NSCondition()
    private enum Stage { case ready, starting, running, closing, closed, retryClose }
    private var stage = Stage.ready
    private var saveOnClose = false
    private var historyWrites = 0

    package init(root: String, files: MonitoringFiles, activity: SpaceActivity,
                 writer: ChangeHistoryStore.Writer, exclusions: Set<String>, scopeExclusions: Set<String>,
                 reuseSnapshotExclusions: Bool = false, migrateLegacy: Bool = true,
                 latency: TimeInterval? = nil,
                 historyPollMaximumDelay: TimeInterval = IndexController.defaultHistoryPollMaximumDelay,
                 recorder: DiagnosticsRecorder? = nil, sharedEvents: SharedFSEvents? = nil) {
        self.files = files
        self.activity = activity
        self.writer = writer
        self.recorder = recorder
        let snapshots = SnapshotStore()
        let saved = try? snapshots.load(from: files.snapshot, expectedRoot: root,
                                        diagnostics: recorder?.isEnabled == true ? recorder : nil)
        restoredIndex = saved != nil
        var inherited = reuseSnapshotExclusions ? saved?.excludedPaths ?? [] : []
        if root == "/" {
            inherited.remove(StartupLayout.data)
            inherited.subtract(StartupLayout.duplicateRoots)
        }
        let store = saved.map { snapshots.store(from: $0) } ?? IndexStore(rootPath: root)
        if let sharedEvents {
            // Shared streams begin at "now", so retain their mandatory recovery scan.
            controller = IndexController(rootPath: root, store: store, excludedPaths: exclusions.union(inherited),
                                         sharedEvents: sharedEvents)
        } else {
            controller = IndexController(rootPath: root, store: store, savedFSEventsUUID: saved?.fsEventsUUID,
                                         excludedPaths: exclusions.union(inherited), latency: latency,
                                         diagnostics: recorder, historyPollMaximumDelay: historyPollMaximumDelay)
        }
        journalID = FSEventsWatcher.volumeUUID(for: root)
        scope = [journalID ?? "unknown"] + scopeExclusions.union(inherited).sorted()
        volume = MonitoringFiles.volumeID(root)
        let opened = writer.prepare(files.history)
        let previous = opened.history ?? (migrateLegacy && opened.issue == nil ? ChangeHistoryStore.load(from: files.legacy) : nil)
        restoration = MonitoringFiles.restore(previous, into: activity, store: store, saved: saved,
                                              scope: scope, volume: volume, stopped: false, migrateLegacy: migrateLegacy)
        if let mode = restoration {
            var event = DiagnosticsEvent(category: "activity_restore")
            event.details["mode"] = mode.rawValue
            recorder?.record(event)
        }
        if let issue = opened.issue {
            activity.markHistoryUnavailable(since: opened.history?.activity?.lastSavedDate)
            var event = DiagnosticsEvent(category: "activity_history_recovery")
            event.details = ["reason": issue.rawValue, "writes": "separate"]
            recorder?.record(event)
        }
        controller.observeActivity(activity, indexSavedAt: saved?.savedAt, checkpointID: saved?.checkpointID,
            baseCheckpointID: saved?.baseCheckpointID,
            persistence: ChangeHistoryStore.IndexHistory(url: files.history, writer: writer, scope: scope, volume: volume))
    }

    package func loadCalibration() -> CalibrationJournal {
        CalibrationStore.load(from: files.calibration, expectedVolumeUUID: journalID)
    }

    package func saveCalibration(_ journal: CalibrationJournal) {
        state.withLock {
            guard stage == .running else { return }
            CalibrationStore.saveAsync(journal, to: files.calibration)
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

    /// Stop may race initial registration. A terminal stop fences a late
    /// start in IndexController itself. Never wait for startup on its queue.
    package func close(keepingIndex: Bool = false, stoppedAt: Date? = nil,
                       calibration: CalibrationJournal? = nil) throws {
        state.lock()
        while stage == .closing { state.wait() }
        if stage == .closed { state.unlock(); return }
        if stage != .retryClose { saveOnClose = stage == .running }
        let save = saveOnClose
        stage = .closing
        // Fence work already handed to a history queue before another owner
        // can open the same checkpoint. Do not hold this lock during IO.
        while historyWrites != 0 { state.wait() }
        state.unlock()
        var finished = false
        defer {
            state.lock()
            stage = finished ? .closed : .retryClose
            state.broadcast()
            state.unlock()
        }
        if keepingIndex && save { try controller.stopKeepingIndex() }
        else { try controller.stopForTermination() }
        if save {
            try writeHistory(generation: writer.currentGeneration, stoppedAt: stoppedAt, periodic: false)
            if let calibration { try CalibrationStore.saveSync(calibration, to: files.calibration) }
        }
        finished = true
    }
}
