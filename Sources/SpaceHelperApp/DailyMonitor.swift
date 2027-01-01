import Foundation
import SpaceHelperCore
import SpaceHelperEngine
import SpaceHelperProtocol

/// Per-location service state. DailyHost owns the timer, MonitoringMaintenance
/// the save and calibration rules, and MonitoringSession the writer.
/// A replaced location cannot publish into its successor.
@MainActor final class DailyMonitor {
    private let files: MonitoringFiles
    private let rootPath: String
    private let volumeUUID: String?
    private let configuredExcludedPaths: Set<String>
    private let latency: TimeInterval
    private let diagnostics: DiagnosticsRecorder
    private var retention: Int
    private var calibrationInterval: TimeInterval
    private var lowIOCalibration: Bool
    private var lastPoll = Date.distantPast
    private var polling = false
    private(set) var maintenance: MonitoringMaintenance?
    private var cache = DirectoryQueryCache()
    private var phase = MonitoringPhase.idle
    private var session: MonitoringSession?
    private var opening: Task<MonitoringSession, Error>?
    /// The saved index while the session still restores what came after it.
    private var openedController: IndexController?
    private var activation: Task<Void, Error>?
    private var controller: IndexController? { session?.controller ?? openedController }
    private var activity: SpaceActivity? { session?.activity }
    private var restrictedRoots = Set<RestrictedRoot>()
    private var refreshingRestricted = false
    private var unobservedSamples: [RestrictedRoot: TreeSize] = [:]
    private var observingSamples = false
    private var restrictedResets = 0

    var isMonitoring: Bool { phase.isMonitoring }
    var isStarting: Bool { phase == .starting }
    /// The disk came back in a way that only a new session can follow.
    private(set) var needsReopening = false
    /// Set when the start gave way to an eject request or lost its disk.
    private(set) var retryTime: Date?
    /// A saved index can be read before monitoring has started.
    var canRead: Bool { phase == .running || phase == .starting && (session?.restoredIndex ?? (openedController != nil)) }
    var canStartMonitoring: Bool { phase == .idle }
    var allocationProbeController: IndexController? { phase == .running ? controller : nil }
    var queries: LocalDirectoryQueries {
        LocalDirectoryQueries(rootPath: rootPath, controller: controller, activity: activity,
                              stoppedAt: nil, configuredExcludedPaths: configuredExcludedPaths, cache: cache)
    }

    init(root: String, volumeUUID: String? = nil, snapshotURL: URL, calibrationInterval: TimeInterval, historyRetentionDays: Int,
         lowIOCalibration: Bool, fseventsLatency: TimeInterval, excludedPaths: Set<String>,
         diagnosticRecorder: DiagnosticsRecorder) {
        rootPath = root
        self.volumeUUID = volumeUUID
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
        maintenance?.calibrationInterval = calibrationInterval
        maintenance?.lowIOCalibration = lowIOCalibration
        if retention != historyRetentionDays {
            retention = historyRetentionDays
            activity?.setRetention(days: retention)
        }
    }

    func startMonitoring() {
        guard canStartMonitoring else { return }
        phase = .starting
        retryTime = nil
        let publish: @Sendable (IndexController) -> Void = { [weak self] controller in
            Task { @MainActor in
                guard let self, self.phase == .starting, self.session == nil else { return }
                self.openedController = controller
            }
        }
        let load = Task.detached(priority: .utility) { [rootPath, volumeUUID, files, configuredExcludedPaths, diagnostics, latency, retention] in
            let activity = SpaceActivity(root: rootPath)
            activity.setRetention(days: retention)
            let exclusions = files.exclusions(root: rootPath, configured: configuredExcludedPaths, recorder: diagnostics)
            return try DatasetOwner.shared.open(root: rootPath, volumeUUID: volumeUUID, files: files, activity: activity, writer: .init(),
                exclusions: exclusions, scopeExclusions: configuredExcludedPaths, latency: latency, recorder: diagnostics,
                onOpened: publish)
        }
        opening = load
        Task {
            let loaded = await load.result
            guard phase == .starting else { return }
            opening = nil
            let opened: MonitoringSession
            switch loaded {
            case .success(let value): opened = value
            case .failure(let error): return failStart(error)
            }
            session = opened
            openedController = nil
            opened.activity.setRetention(days: retention)
            maintenance = MonitoringMaintenance(session: opened, root: rootPath, journal: opened.loadCalibration(),
                calibrationInterval: calibrationInterval, lowIOCalibration: lowIOCalibration,
                historyQueue: DispatchQueue(label: "com.spacehelper.location-history", qos: .utility), sampleSystemLoad: true)
            let start = Task.detached(priority: .utility) { try opened.start() }
            activation = start
            let result = await start.result
            guard phase == .starting else { return }
            activation = nil
            if case .failure(let error) = result { return failStart(error) }
            phase = .running
            maintain(now: Date())
        }
    }

    private func failStart(_ error: Error) {
        var event = DiagnosticsEvent(category: "monitor_start_failed")
        event.details["code"] = String((error as NSError).code)
        diagnostics.record(event, preserve: true)
        retryTime = DatasetOwner.retryDelay(after: error).map { Date().addingTimeInterval($0) }
        openedController = nil
        session = nil
        maintenance = nil
        phase = .idle
    }

    func close() async throws {
        phase = .terminating
        // Fence registration before waiting for a scan. Retain the same
        // session on a failed close so a subsequent drain can retry it.
        if let opening { session = try? await opening.value }
        guard let session else { return }
        let journal = maintenance?.finish()
        let result = await Task.detached(priority: .utility) {
            Result { try session.close(calibration: journal) }
        }.value
        _ = await activation?.result
        try result.get()
        self.session = nil
        openedController = nil
        maintenance = nil
        activation = nil
        opening = nil
    }

    func clearChangeHistory() {
        guard phase == .running, let maintenance else { return }
        cache = DirectoryQueryCache()
        maintenance.clearHistory()
    }

    func maintain(now: Date) {
        guard phase == .running, let session, let maintenance, !polling, now.timeIntervalSince(lastPoll) >= 5 else { return }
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
            maintenance.saveHistoryIfDue(revision: revision, now: now)
            needsReopening = status.needsReopening
            maintenance.observe(status)
            if let scope = await maintenance.dueCalibration(status: status, allocated: allocated, now: now) {
                calibrate(scope, automatic: true)
            }
        }
    }

    func calibrateFromClient(at path: String?) {
        calibrate(path.map(CalibrationScope.directory) ?? .full)
    }

    private func calibrate(_ scope: CalibrationScope, automatic: Bool = false) {
        guard phase == .running, let maintenance else { return }
        Task { _ = await maintenance.calibrate(scope, automatic: automatic) }
    }

    func reconcileCapacity(_ minute: CapacityMinute) async -> DiagnosticsEvent? {
        guard rootPath == "/", phase == .running, let session else { return nil }
        let progress = await session.controller.minuteProgress()
        guard phase == .running else { return nil }
        return minute.event(activity: session.activity, progress: progress)
    }

    /// As of the last completed refresh.
    var restrictedCandidates: Set<RestrictedRoot> { phase == .running ? restrictedRoots : [] }

    /// Index reads can wait for minutes under load, and the main thread answers
    /// every client, so both functions below read the index in the background.
    func refreshRestrictedCandidates() {
        guard phase == .running, !refreshingRestricted, let controller else { return }
        refreshingRestricted = true
        let resets = restrictedResets
        Task {
            defer { refreshingRestricted = false }
            let found = await Task.detached(priority: .utility) { [configuredExcludedPaths] in
                controller.withPresentationStore { Overlay.candidates(in: $0, excluding: configuredExcludedPaths) }
            }.value
            guard phase == .running, resets == restrictedResets else { return }
            restrictedRoots = found
            activity?.retainRestrictedBaselines(Set(found.map(\.path)))
        }
    }

    func resetRestrictedBaselines() {
        restrictedResets += 1
        restrictedRoots = []
        unobservedSamples = [:]
        activity?.retainRestrictedBaselines([])
    }

    /// Samples are recorded in order. A newer one replaces one that still waits.
    func observeRestricted(_ tree: RestrictedRoot, sample: TreeSize) {
        guard phase == .running, let controller, let activity else { return }
        unobservedSamples[tree] = sample
        guard !observingSamples else { return }
        observingSamples = true
        Task {
            defer { observingSamples = false }
            while phase == .running, !unobservedSamples.isEmpty {
                let samples = unobservedSamples, resets = restrictedResets
                unobservedSamples = [:]
                await Task.detached(priority: .utility) { [configuredExcludedPaths] in
                    // Between two pieces of index work, as an unfinished scan has only part of a tree.
                    controller.withStore { store in
                        for (tree, sample) in samples
                        where Overlay.candidate(at: tree.path, in: store, excluding: configuredExcludedPaths) == tree {
                            activity.observeRestricted(path: tree.path, measured: sample.bytes,
                                                       indexed: store.deniedDirectory(at: tree.path)?.totals.allocatedSize ?? 0,
                                                       inode: tree.inode, partialGeneration: sample.partialGeneration)
                        }
                    }
                }.value
                if resets != restrictedResets { activity.retainRestrictedBaselines([]) }
            }
        }
    }
}
