import Foundation
import SpaceHelperCore
import SpaceHelperEngine
import SpaceHelperProtocol

/// Per-location service state. DailyHost owns scheduling and MonitoringSession
/// owns the writer. A replaced location cannot publish into its successor.
@MainActor final class DailyMonitor {
    private let files: MonitoringFiles
    private let rootPath: String
    private let configuredExcludedPaths: Set<String>
    private let latency: TimeInterval
    private let diagnostics: DiagnosticsRecorder
    private var retention: Int
    private var calibrationInterval: TimeInterval
    private var lowIOCalibration: Bool
    private var journal = CalibrationJournal()
    private var calibrating = false
    private var lastLocalCheck = Date.distantPast
    private var lastPoll = Date.distantPast
    private var polling = false
    private var lastSave = Date.distantPast
    private var savedRevision: UInt64 = 0
    private var saving = false
    private var cache = DirectoryQueryCache()
    private var phase = MonitoringPhase.idle
    private var session: MonitoringSession?
    private var opening: Task<MonitoringSession, Never>?
    private var activation: Task<Void, Error>?
    private var controller: IndexController? { session?.controller }
    private var activity: SpaceActivity? { session?.activity }
    private var baseDays: Int { CalibrationJournal.baseDays(interval: calibrationInterval) }

    var isMonitoring: Bool { phase.isMonitoring }
    var isStarting: Bool { phase == .starting }
    var canStartMonitoring: Bool { phase == .idle }
    var allocationProbeController: IndexController? { phase == .running ? controller : nil }
    var queries: DirectoryQueries {
        DirectoryQueries(rootPath: rootPath, connectedID: nil, controller: controller, activity: activity,
                         stoppedAt: nil, configuredExcludedPaths: configuredExcludedPaths, cache: cache)
    }

    init(root: String, snapshotURL: URL, calibrationInterval: TimeInterval, historyRetentionDays: Int,
         lowIOCalibration: Bool, fseventsLatency: TimeInterval, excludedPaths: Set<String>,
         diagnosticRecorder: DiagnosticsRecorder) {
        rootPath = root
        files = MonitoringFiles(snapshot: snapshotURL)
        self.calibrationInterval = calibrationInterval
        retention = historyRetentionDays
        self.lowIOCalibration = lowIOCalibration
        latency = fseventsLatency
        configuredExcludedPaths = excludedPaths
        diagnostics = diagnosticRecorder
    }

    func updateSettings(calibrationMinutes: Double, historyRetentionDays: Int, lowIOCalibration: Bool) {
        calibrationInterval = max(86_400, calibrationMinutes * 60)
        self.lowIOCalibration = lowIOCalibration
        if retention != historyRetentionDays {
            retention = historyRetentionDays
            activity?.setRetention(days: retention)
        }
    }

    func startMonitoring() {
        guard canStartMonitoring else { return }
        phase = .starting
        let load = Task.detached(priority: .utility) { [rootPath, files, configuredExcludedPaths, diagnostics, latency, retention] in
            let activity = SpaceActivity(root: rootPath)
            activity.setRetention(days: retention)
            let exclusions = files.exclusions(root: rootPath, configured: configuredExcludedPaths, recorder: diagnostics)
            return MonitoringSession(root: rootPath, files: files, activity: activity, writer: .init(),
                exclusions: exclusions, scopeExclusions: configuredExcludedPaths, latency: latency, recorder: diagnostics)
        }
        opening = load
        Task {
            let opened = await load.value
            guard phase == .starting else { return }
            opening = nil
            session = opened
            opened.activity.setRetention(days: retention)
            journal = opened.loadCalibration()
            let start = Task.detached(priority: .utility) { try opened.start() }
            activation = start
            let result = await start.result
            guard phase == .starting else { return }
            activation = nil
            if case .failure(let error) = result {
                var event = DiagnosticsEvent(category: "monitor_start_failed")
                event.details["code"] = String((error as NSError).code)
                diagnostics.record(event, preserve: true)
                session = nil
                phase = .idle
                return
            }
            phase = .running
            maintain(now: Date())
        }
    }

    func close() async throws {
        phase = .terminating
        // Fence registration before waiting for a scan. Retain the same
        // session on a failed close so a subsequent drain can retry it.
        if let opening { session = await opening.value }
        guard let session else { return }
        let journal = journal
        let result = await Task.detached(priority: .utility) {
            Result { try session.close(calibration: journal) }
        }.value
        _ = await activation?.result
        try result.get()
        self.session = nil
        activation = nil
        opening = nil
    }

    func clearChangeHistory() {
        guard phase == .running, let session else { return }
        cache = DirectoryQueryCache()
        session.clearHistory()
        savedRevision = 0
        lastSave = .distantPast
    }

    func maintain(now: Date) {
        guard phase == .running, let session, !polling, now.timeIntervalSince(lastPoll) >= 5 else { return }
        lastPoll = now
        polling = true
        Task {
            defer { polling = false }
            let (status, allocated, revision) = await Task.detached(priority: .utility) { [rootPath] in
                let status = session.controller.currentStatus()
                let size = session.controller.withStore { $0.totals(at: rootPath)?.allocatedSize ?? 0 }
                return (status, size, session.activity.persistenceRevision)
            }.value
            guard phase == .running else { return }
            if !saving, revision != savedRevision, now.timeIntervalSince(lastSave) >= 60 {
                let checkpoint = session.historyCheckpoint()
                let prior = cache
                saving = true
                lastSave = now
                Task {
                    let ok = await Task.detached(priority: .utility) { (try? checkpoint.save(periodic: true)) != nil }.value
                    if ok && prior === cache { savedRevision = revision }
                    saving = false
                }
            }
            guard !calibrating else { return }
            if journal.restoreBaseline(status: status, allocated: allocated, interval: calibrationInterval, now: now) {
                session.saveCalibration(journal)
            }
            guard status.readyForAutomaticCalibration else { return }
            if journal.fullDue(at: now, interval: calibrationInterval) {
                calibrateFromClient(at: nil)
            } else if journal.shouldCheckLocal(at: now, lastCheck: lastLocalCheck) {
                lastLocalCheck = now
                let path = await Task.detached(priority: .utility) { [journal, rootPath] in
                    journal.nextLocalPath(controller: session.controller, root: rootPath, now: now)
                }.value
                if let path { calibrateFromClient(at: path) }
            }
        }
    }

    func calibrateFromClient(at path: String?) {
        guard phase == .running, !calibrating, let session else { return }
        calibrating = true
        let scope = path.map(CalibrationScope.directory) ?? .full
        Task {
            defer { calibrating = false }
            let result = await Task.detached(priority: .utility) { [lowIOCalibration, rootPath] in
                CalibrationResult.run(controller: session.controller, scope: scope, root: rootPath,
                                      delay: lowIOCalibration ? 0.005 : 0)
            }.value
            guard phase == .running else { return }
            if journal.apply(result, scope: scope, baseDays: baseDays) { session.saveCalibration(journal) }
        }
    }

    func readForClient(_ request: DailyRequest, directory: String, response: DailyResponse,
                       samples: [RestrictedRoot: TreeSize]?, failures: [RestrictedRoot: RestrictedFailure]) async throws -> DailyResponse {
        try await queries.readForClient(request, directory: directory, response: response,
            nextFullCalibrationDate: journal.nextFullCalibrationDate,
            lastLocalCalibrationDate: journal.localRecords.values.map(\.date).max(),
            diagnostics: diagnostics, samples: samples, failures: failures)
    }

    func reconcileCapacity(_ minute: CapacityMinute) async -> DiagnosticsEvent? {
        guard rootPath == "/", phase == .running, let session else { return nil }
        let progress = await session.controller.minuteProgress()
        guard phase == .running else { return nil }
        return minute.event(activity: session.activity, progress: progress)
    }

    func restrictedCandidates() -> Set<RestrictedRoot> {
        guard phase == .running, let controller else { return [] }
        let candidates = controller.withPresentationStore { Overlay.candidates(in: $0, excluding: configuredExcludedPaths) }
        activity?.retainRestrictedBaselines(Set(candidates.map(\.path)))
        return candidates
    }

    func resetRestrictedBaselines() {
        activity?.retainRestrictedBaselines([])
    }

    func observeRestricted(_ tree: RestrictedRoot, sample: TreeSize) {
        guard phase == .running, let controller, let activity else { return }
        controller.withStore { store in
            guard Overlay.candidate(at: tree.path, in: store, excluding: configuredExcludedPaths) == tree else { return }
            activity.observeRestricted(path: tree.path, measured: sample.bytes,
                                       indexed: store.deniedDirectory(at: tree.path)?.totals.allocatedSize ?? 0,
                                       inode: tree.inode, partialGeneration: sample.partialGeneration)
        }
    }
}
