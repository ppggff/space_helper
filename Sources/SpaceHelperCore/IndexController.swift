import CoreServices
import Darwin
import Foundation
import os

public struct StartupHistoryProgress: Codable, Sendable, Equatable {
    public let startedUptime: TimeInterval
    public internal(set) var primaryDoneUptime: TimeInterval?
    public internal(set) var requiredEventID: UInt64
    public internal(set) var archivedEventID: UInt64?
    public internal(set) var lastPollUptime: TimeInterval?
    public internal(set) var archiveReadyUptime: TimeInterval?
    public internal(set) var replayStartedUptime: TimeInterval?
    public internal(set) var verifiedUptime: TimeInterval?
}

public struct MonitoringStatus: Codable, Sendable, Equatable {
    public var isWatching = false
    public var isCaughtUp = false
    public var eventQueueCaughtUp = false
    public var isWaitingForStartupHistory = false
    public var hasIncompleteSubtrees = false
    public var isSaving = false
    public var isSavePending = false
    public var isRebuilding = false
    public var recoveryCount = 0
    public var recoveryRetryDelay: TimeInterval?
    public var pendingEventCount = 0
    public var recoveryEventCount = 0
    public var deferredEventCount = 0
    public var queuedDeepScanCount = 0
    public var activeDeepScanElapsedMilliseconds: Double = 0
    public var activeDeepScanKnownRecordCount = 0
    public var oldestEventAgeMilliseconds: Double = 0
    public var processedEventID: UInt64 = 0
    public var checkpointEventID: UInt64?
    public var startupHistory: StartupHistoryProgress?
    public var historyPollMaximumDelay: TimeInterval = IndexController.defaultHistoryPollMaximumDelay
    public var overlayMutationCount = 0
    public var mappedByteCount = 0
    public var issues: [ScanIssue] = []
    public var totalIssueCount = 0
    public var issueCounts: [Int32: Int] = [:]
    public var coverageRevision: UInt64 = 0
    public var lastError: String?
    public var lastScanIssue: ScanIssue?
    public var lastCalibrationDate: Date?
    public var lastReadQueueWaitMilliseconds: Double = 0
    public var lastReadDurationMilliseconds: Double = 0
    public var lastSaveWriteMilliseconds: Double = 0
    public var lastSaveMapMilliseconds: Double = 0
    public var lastSavePublishQueueWaitMilliseconds: Double = 0
    public var lastSavePublishDurationMilliseconds: Double = 0
    public var lastRebuildDurationMilliseconds: Double = 0
    public var lastRebuildInstallDurationMilliseconds: Double = 0
    public var lastRebuildDirectoryCount = 0
    public var completedSaveCount = 0

    public init() {}
}

public enum MonitoringError: Error, LocalizedError {
    case watcherStartFailed(String)
    case initialScanFailed(String)

    public var errorDescription: String? {
        switch self {
        case let .initialScanFailed(message): message
        case let .watcherStartFailed(path): "Unable to start FSEvents for \(path)"
        }
    }
}

public struct PersistenceOptions: Sendable {
    public let interval: TimeInterval
    public let overlayLimit: Int
    public let initialSaveDelay: TimeInterval

    public init(interval: TimeInterval = 300, overlayLimit: Int = 100_000, initialSaveDelay: TimeInterval = 0) {
        self.interval = max(0.1, interval)
        self.overlayLimit = max(1, overlayLimit)
        self.initialSaveDelay = max(0, initialSaveDelay)
    }

    public static let `default` = PersistenceOptions()
}

struct UncheckedTransfer<Value>: @unchecked Sendable {
    let value: Value

    init(_ value: Value) {
        self.value = value
    }
}

enum ReconciliationPlanner {
    // For wide bursts, walk a path's ancestors instead of comparing every
    // pair of siblings. Inputs are normalized, absolute index keys.
    static func covers(_ path: String, roots: Set<String>) -> Bool {
        if roots.isEmpty { return false }
        if roots.count == 1, let root = roots.first { return PathRules.contains(path, under: root) }
        var current = path
        while !roots.contains(current) {
            guard let parent = PathRules.parentOfNormalizedPath(current) else { return false }
            current = parent
        }
        return true
    }

    static func shouldRebuildAll(recordCount: Int, directPathCount: Int, deepRootCount: Int, estimatedDeepRecords: Int) -> Bool {
        // Many new directories can be cheap compared with the rest of a startup
        // volume. Count their known minimum cost against the size of the index.
        (deepRootCount >= 32 && deepRootCount >= recordCount / 2)
            || directPathCount + deepRootCount >= 100_000
            || estimatedDeepRecords >= max(100_000, recordCount / 2)
    }
}

typealias WatcherFactory = (String, UInt64, CFTimeInterval, @escaping ([FileSystemEvent]) -> Void) -> FileSystemWatching

public final class IndexController: @unchecked Sendable {
    /// Maximum number of direct children compared for a visible directory.
    public static let maximumBrowsedDirectoryEntries = 32_768
    public static let defaultHistoryPollMaximumDelay: TimeInterval = 3
    private static let largeSubtreeRecordCount = 50_000
    private static let backgroundScanWorkerLimit = 3

    private let queue = DispatchQueue(label: "space-helper.index", qos: .utility)
    private let store: IndexStore
    private let scanner: DirectoryScanner
    private let snapshotStore: SnapshotStore
    private let latency: CFTimeInterval
    private let diagnosticRecorder: DiagnosticsRecorder?
    private var diagnostics: DiagnosticsRecorder? {
        diagnosticRecorder?.isEnabled == true ? diagnosticRecorder : nil
    }
    private let eventClock: () -> UInt64
    private let archivedEventClock: (() -> UInt64)?
    private let historyPollMaximumDelay: TimeInterval
    private var historyTailCursor: UInt64?
    private var historyFence: UInt64?
    private var primaryHistoryDone = false
    private var tailWatcher: FileSystemWatching?
    private var startupHistory: StartupHistoryProgress?
    private var recoveryStartCursor: UInt64 = 0
    private var activityResumeFence: UInt64 = 0
    private var activityDeepSources: [String: ActivitySource] = [:]
    private var awaitingHistory = false
    private var startupReplayCanBridge = false
    private let makeWatcher: WatcherFactory
    private var browsedDirectory: BrowsedDirectoryWatcher?
    private var watcher: FileSystemWatching?
    private var status = MonitoringStatus()
    private let savedFSEventsUUID: String?
    private var snapshotURL: URL?
    private var persistenceOptions = PersistenceOptions.default
    private var lastSavedEventID: UInt64
    private var lastSavedRevision: UInt64
    private var lastSaveTime = Date.distantPast
    private var nextSaveDate = Date.distantPast
    private var compactionRetryDate = Date.distantPast
    private var pendingEvents: EventJournal
    private var incomingEventCount = 0
    private var excludedEventCount = 0
    private var outsideRootEventCount = 0
    private var eventOverflowCount = 0
    private var processingScheduled = false
    private var hasEscalatedCatchupWork = false
    private var deepWorkQueue: [String] = []
    private var deepWorkInProgress = false
    private var deepWorkStarted: Date?
    private var deepWorkKnownRecords = 0
    private var deepWorkCancellation: ScanCancellation?
    private var deepWorkJournal: EventJournal?
    private var deepWorkReadyAt = Date.distantPast
    private var deepWorkStartScheduled = false
    private var workGeneration: UInt64 = 0
    private var streamGeneration: UInt64 = 0
    private let recoveryFinished = DispatchGroup()
    private var activeRecoveryGeneration: UInt64? {
        didSet {
            if oldValue == nil, activeRecoveryGeneration != nil { recoveryFinished.enter() }
            if oldValue != nil, activeRecoveryGeneration == nil { recoveryFinished.leave() }
        }
    }
    private final class InitialPreview {
        let store: IndexStore
        let lock = NSLock()
        let focus = ScanFocus()
        var nextNotification = 0.0
        init(root: String) { store = IndexStore(rootPath: root) }
    }
    private var initialPreview: InitialPreview?
    private var scanCoverageFailure: (issue: ScanIssue, message: String)?
    private var latestCoverageFailure: (issue: ScanIssue, message: String, scanIssue: ScanIssue?)?

    private var progressHandler: (@Sendable () -> Void)?

    public var hasInitialPreview: Bool { queue.sync { initialPreview != nil } }
    public func prioritizeInitialDirectory(_ path: String) {
        queue.async { self.initialPreview?.focus.select(path == self.store.rootPath ? nil : path) }
    }
    public func withPresentationStore<T>(_ body: (IndexStore) -> T) -> T {
        queue.sync {
            if let preview = initialPreview { return preview.lock.withLock { body(preview.store) } }
            return body(store)
        }
    }

    public func releaseNameSearchResources() {
        queue.async { self.store.releaseNameSearchResources() }
    }

    private var recoveryEvents: EventJournal
    private var recoveryPressure = RecoveryPressure()
    private var unverifiedLoss = false
    // Inject a short deterministic policy in transaction tests.
    var recoveryPolicy: RecoveryPressure.Policy {
        get { queue.sync { recoveryPressure.policy } }
        set { queue.sync { recoveryPressure.policy = newValue } }
    }
    private var recoveryNeedsRestart = false
    private var recoveryRequested = false
    private var recoveryReason = "unspecified"
    private var minuteWork: MinuteWork?
    private var minuteFailures = 0
    private var minuteCoverageDenials = 0
    private struct PermissionRetry {
        let ready: DispatchTime
        let identity: FileIdentity?
        var scheduled = false
    }
    private var permissionRetries: [String: PermissionRetry] = [:]
    var permissionRetryDelay: TimeInterval = 30
    private var latestReceivedEventID: UInt64 = 0
    private var recentDirectoryWork: [String: Date] = [:]
    private var lastDirectoryWorkPrune = Date.distantPast
    private var deferredEvents: [String: FileSystemEvent] = [:]
    private var deferredEventDates: [String: Date] = [:]
    private let deferredReadQueue = DispatchQueue(label: "space-helper.deferred-listings", qos: .utility)
    private var deferredWork: ScanCancellation?

    private struct PreparedListing {
        let directory: FileMetadata
        let records: [FileMetadata]
    }

    private var pendingSave = false {
        didSet { status.isSavePending = pendingSave }
    }
    private var saveInProgress = false {
        didSet { status.isSaving = saveInProgress }
    }
    private var saveGeneration: UInt64 = 0
    private var saveTimerScheduled = false
    private let saveGroup = DispatchGroup()
    private var inFlightCheckpoint: InFlightCheckpoint?
    private var isTerminating = false

    private final class InFlightCheckpoint: @unchecked Sendable {
        enum Commit {
            case delta(started: Date)
            case full(SnapshotWriteResult)
        }

        let url: URL
        let generation: UInt64
        let revision: UInt64
        let eventID: UInt64
        let changes: IndexStore.SaveChanges
        let written = DispatchGroup()
        let commit = OSAllocatedUnfairLock<Commit?>(initialState: nil)
        let skipPreparation = ScanCancellation()

        init(url: URL, generation: UInt64, revision: UInt64, eventID: UInt64, changes: IndexStore.SaveChanges) {
            self.url = url
            self.generation = generation
            self.revision = revision
            self.eventID = eventID
            self.changes = changes
            written.enter()
        }
    }
    private var rebuildCancellation: ScanCancellation? {
        didSet { status.isRebuilding = rebuildInProgress }
    }
    private var rebuildInProgress: Bool { rebuildCancellation != nil }

    public convenience init(
        rootPath: String,
        store: IndexStore? = nil,
        savedFSEventsUUID: String? = nil,
        scanner: DirectoryScanner = DirectoryScanner(),
        snapshotStore: SnapshotStore = SnapshotStore(),
        excludedPaths: Set<String> = [],
        latency: CFTimeInterval? = nil,
        diagnostics: DiagnosticsRecorder? = nil,
        historyPollMaximumDelay: TimeInterval = IndexController.defaultHistoryPollMaximumDelay
    ) {
        let startupVolume = PathRules.normalize(rootPath) == "/"
        self.init(
            rootPath: rootPath,
            store: store,
            savedFSEventsUUID: savedFSEventsUUID,
            scanner: scanner,
            snapshotStore: snapshotStore,
            excludedPaths: excludedPaths,
            latency: latency ?? FSEventsWatcher.defaultLatency,
            diagnostics: diagnostics,
            eventClock: { FSEventsWatcher.currentEventID(for: rootPath) },
            archivedEventClock: startupVolume ? { FSEventsWatcher.currentEventID(for: "/") } : nil,
            historyPollMaximumDelay: historyPollMaximumDelay,
            watcherFactory: { rootPath, sinceWhen, latency, handler in
                FSEventsWatcher(paths: [rootPath], sinceWhen: sinceWhen, latency: latency, handler: handler)
            }
        )
    }

    // A late subscriber cannot rewind a shared live stream. Register before
    // scanning and reconcile the saved tree with events buffered during scan.
    package convenience init(rootPath: String, store: IndexStore, excludedPaths: Set<String>,
                             sharedEvents: SharedFSEvents) {
        self.init(rootPath: rootPath, store: store, savedFSEventsUUID: nil,
                  scanner: DirectoryScanner(), snapshotStore: SnapshotStore(),
                  excludedPaths: excludedPaths, latency: FSEventsWatcher.defaultLatency, diagnostics: nil,
                  watcherFactory: { path, _, _, handler in sharedEvents.subscription(path, handler: handler) })
    }

    init(
        rootPath: String,
        store: IndexStore?,
        savedFSEventsUUID: String?,
        scanner: DirectoryScanner,
        snapshotStore: SnapshotStore,
        excludedPaths: Set<String>,
        latency: CFTimeInterval,
        diagnostics: DiagnosticsRecorder?,
        eventClock: @escaping () -> UInt64 = FSEventsWatcher.currentEventID,
        archivedEventClock: (() -> UInt64)? = nil,
        historyPollMaximumDelay: TimeInterval = IndexController.defaultHistoryPollMaximumDelay,
        watcherFactory: @escaping WatcherFactory
    ) {
        let normalized = PathRules.normalize(rootPath)
        let store = store ?? IndexStore(rootPath: normalized)
        self.store = store
        pendingEvents = EventJournal(rootPath: normalized, pathsAreScoped: true)
        recoveryEvents = EventJournal(rootPath: normalized, pathsAreScoped: true)
        self.lastSavedEventID = store.lastEventID
        self.lastSavedRevision = store.revision
        status.lastCalibrationDate = store.lastCalibrationDate
        self.savedFSEventsUUID = savedFSEventsUUID
        var exclusions = Set(scanner.excludedPaths.union(excludedPaths).map {
            PathRules.canonicalEventPath(PathRules.normalize($0), under: normalized)
        })
        if normalized == "/" { exclusions.formUnion(StartupLayout.duplicateRoots) }
        self.scanner = DirectoryScanner(
            excludedPaths: exclusions,
            includedRoots: Set(scanner.includedRoots.map { PathRules.canonicalEventPath($0, under: normalized) }),
            scanStartedObserver: scanner.scanStartedObserver,
            scanFinishedObserver: scanner.scanFinishedObserver,
            deferredReadFinishedObserver: scanner.deferredReadFinishedObserver
        )
        self.snapshotStore = snapshotStore
        self.latency = latency
        diagnosticRecorder = diagnostics
        self.eventClock = eventClock
        self.archivedEventClock = archivedEventClock
        self.historyPollMaximumDelay = historyPollMaximumDelay.isFinite
            ? max(1, historyPollMaximumDelay) : Self.defaultHistoryPollMaximumDelay
        makeWatcher = watcherFactory
    }

    private var activityPersistence: ChangeHistoryStore.IndexHistory?

    public func observeActivity(_ activity: SpaceActivity, indexSavedAt: Date? = nil) {
        observeActivity(activity, indexSavedAt: indexSavedAt, checkpointID: nil, baseCheckpointID: nil, persistence: nil)
    }

    package func observeActivity(_ activity: SpaceActivity, indexSavedAt: Date?, checkpointID: UUID?,
                                 baseCheckpointID: UUID?, persistence: ChangeHistoryStore.IndexHistory?) {
        queue.sync {
            store.activity = activity
            activityPersistence = persistence
            activity.attachIndexCheckpoint(savedAt: indexSavedAt, checkpointID: checkpointID, baseID: baseCheckpointID,
                                           eventID: store.lastEventID, records: store.recordCount,
                                           allocated: store.totals(at: store.rootPath)?.allocatedSize ?? 0)
            activity.setIssues(Set(store.coverage.retryPaths.keys))
        }
    }

    private func freezeActivity(for snapshot: IndexSnapshot, delta: SnapshotDelta?) -> ActivityArchive? {
        guard let activity = store.activity else { return nil }
        // The base timestamp is stored as whole Unix seconds. New files use
        // a unique ID so equal timestamps, cursors and totals cannot alias.
        let fullDate = Date(timeIntervalSince1970: snapshot.savedAt.timeIntervalSince1970.rounded(.down))
        let alternate: (Date, UUID)? = delta == nil ? nil : snapshot.checkpointID.map { (fullDate, $0) }
        let total = store.totals(at: store.rootPath)?.allocatedSize ?? 0
        activity.markIndexFreeze(savedAt: delta?.savedAt ?? fullDate, eventID: store.lastEventID,
                                 records: store.recordCount, allocated: total,
                                 checkpointID: delta?.checkpointID ?? snapshot.checkpointID, alternate: alternate)
        guard let persistence = activityPersistence else { return nil }
        return activity.archive(scope: persistence.scope, fileSystemVolumeUUID: persistence.volume,
                                eventID: store.lastEventID, records: store.recordCount, allocated: total)
    }

    public func start(onSnapshotRescan: (@Sendable () -> Void)? = nil) throws {
        try start(onInitialProgress: nil, onSnapshotRescan: onSnapshotRescan)
    }

    public func start(onInitialProgress: (@Sendable () -> Void)?, onSnapshotRescan: (@Sendable () -> Void)?) throws {
        var recoveryCountBeforeStart: Int?
        var hasPreviousIndex = false
        var didRegister = false
        try queue.sync {
            guard !isTerminating, watcher == nil, activeRecoveryGeneration == nil else { return }
            didRegister = true
            progressHandler = onInitialProgress
            workGeneration &+= 1
            for excludedPath in scanner.excludedPaths {
                store.remove(at: excludedPath)
            }
            let currentUUID = FSEventsWatcher.volumeUUID(for: store.rootPath)
            let scanReason: String?
            if store.recordCount == 0 { scanReason = "emptyIndex" }
            else if store.lastEventID == 0 { scanReason = "zeroCursor" }
            else if currentUUID == nil { scanReason = "journalUnavailable" }
            else if savedFSEventsUUID != currentUUID { scanReason = "journalChanged" }
            else { scanReason = nil }
            var event = DiagnosticsEvent(category: "start")
            event.records = store.recordCount
            event.eventID = store.lastEventID
            event.allocatedBytes = store.totals(at: store.rootPath)?.allocatedSize
            if let diagnostics {
                event.details = ["initialScan": String(scanReason != nil), "fseventsLatencyMS": String(latency * 1_000),
                                 "uptime": String(ProcessInfo.processInfo.systemUptime)]
                event.details["initialScanReason"] = scanReason
                diagnostics.record(event)
            }
            if scanReason != nil {
                try beginRecoveryLocked(reason: "initial")
                recoveryCountBeforeStart = status.recoveryCount
                hasPreviousIndex = store.recordCount > 0
            } else {
                activityResumeFence = store.activity == nil ? 0 : eventClock()
                let ownsBatch = store.beginActivityBatch(source: .replay)
                defer { finishObservedBatch(ownsBatch) }
                try startWatcherLocked(sinceWhen: store.lastEventID)
                startupReplayCanBridge = true
                let unexcluded = store.coverage.excludedPaths.subtracting(scanner.excludedPaths)
                var retry = store.coverage.retryPaths.filter { path, code in
                    guard !scanner.isExcluded(path) else { return false }
                    guard scanner.hasVanished(ScanIssue(path: path, code: code), under: store.rootPath) else { return true }
                    store.remove(at: path)
                    return false
                }
                for path in unexcluded where PathRules.contains(path, under: store.rootPath) && !scanner.isExcluded(path) {
                    retry[path] = EAGAIN
                }
                store.coverage = SnapshotCoverage(excludedPaths: scanner.excludedPaths, retryPaths: retry)
                publishCoverage()
                if store.rootPath != "/", !scanner.isExcluded(store.rootPath),
                   let saved = store.record(at: store.rootPath) {
                    // A new child can predate registration but still be absent
                    // from the archived history when HistoryDone arrives.
                    do {
                        if let current = try scanner.metadata(at: store.rootPath),
                           current.identity != saved.identity || current.modificationSeconds != saved.modificationSeconds
                            || current.modificationNanoseconds != saved.modificationNanoseconds {
                            try reconcileLocked(path: store.rootPath, deep: false)
                            scheduleDeepWork()
                        }
                    } catch {
                        if !isCoverageDenial(error, under: store.rootPath) { startupReplayCanBridge = false }
                        recordFailure(error, under: store.rootPath)
                    }
                }
                store.finishActivityBatch(ownsBatch)
                let events = retry.keys.map {
                    FileSystemEvent(path: $0, flags: UInt32(kFSEventStreamEventFlagMustScanSubDirs), eventID: 0)
                }
                processLocked(events, allowDeferral: false, allowFullRebuild: false)
            }
        }
        if let recoveryCountBeforeStart {
            // The watcher is live and exclusions have been applied. Readers can
            // use the previous index while the scanner builds its replacement.
            if hasPreviousIndex { onSnapshotRescan?() }
            waitForRecovery()
            try queue.sync {
                if status.recoveryCount == recoveryCountBeforeStart || store.recordCount == 0 {
                    throw MonitoringError.initialScanFailed(status.lastError ?? store.rootPath)
                }
            }
        }
        if didRegister { queue.sync { verifyNewRootAfterRegistration() } }
    }

    /// A just-created root can still be in the system's coalescing window when a watch starts.
    /// Verify the short registration boundary for small trees without polling in steady state.
    private func verifyNewRootAfterRegistration() {
        let root = store.rootPath
        guard watcher is FSEventsWatcher || watcher is SharedFSEvents.Subscription,
              store.recordCount <= 256, root != "/" else { return }
        var info = stat()
        guard lstat(root, &info) == 0,
              Date().timeIntervalSince1970 - Double(info.st_birthtimespec.tv_sec) < 30 else { return }
        let generation = streamGeneration
        for delay in [1.0, 5.0] {
            queue.asyncAfter(deadline: .now() + delay) { [weak self] in
                guard let self, self.streamGeneration == generation, self.status.isWatching,
                      !self.rebuildInProgress, self.store.recordCount <= 256 else { return }
                let records = Array(self.store.records.values)
                let scanner = self.scanner
                self.watcher?.flushPendingEvents()
                DispatchQueue.global(qos: .utility).async {
                    let hints = records.compactMap { old -> FileSystemEvent? in
                        do {
                            if let current = try scanner.metadata(at: old.path), current.isSemanticallyEqual(to: old) { return nil }
                            return FileSystemEvent(path: old.path, flags: 0, eventID: 0)
                        } catch { return nil }
                    }
                    guard !hints.isEmpty else { return }
                    self.enqueue(hints, generation: generation)
                }
            }
        }
    }

    public func setBrowsedDirectory(_ path: String?, onChange: @escaping @Sendable (UInt64) -> Void) {
        queue.async { [weak self] in
            guard let self, path != browsedDirectory?.path else { return }
            browsedDirectory?.cancel()
            browsedDirectory = nil
            guard let path, status.isWatching, PathRules.contains(path, under: store.rootPath),
                  !scanner.isExcluded(path), !rebuildInProgress else { return }
            guard hasBrowsableAncestors(path) else { return }
            let directory: FileMetadata?
            do { directory = try scanner.metadata(at: path) } catch { return }
            if store.identity(atPath: path) != directory?.identity {
                // The observed vnode may have been moved and replaced at the same path.
                // A monitored root has its own recovery protocol on the primary stream.
                guard path != store.rootPath else { return }
                reconcileBrowsedNames([path])
            }
            guard let directory, directory.kind == .directory,
                  scanner.canDescend(into: directory, from: store.rootPath) else { return }
            browsedDirectory = BrowsedDirectoryWatcher(path: path, diagnostics: diagnosticRecorder, changed: { [weak self] observation, listing in
                guard let self else { return (false, 0, 0) }
                // Back-pressure the observation until its diff is consumed. All metadata
                // is reread from the current path on the index queue, as with FSEvents.
                let queued = diagnostics.map { _ in ProcessInfo.processInfo.systemUptime }
                let (revision, work, cpu): (UInt64?, TimeInterval, TimeInterval) = queue.sync { [self] in
                    if let queued { self.diagnostics?.recordStage("browse_index_queue", since: queued) }
                    let start = ProcessInfo.processInfo.systemUptime
                    let cpuStart = clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID)
                    let compared = self.compareBrowsedDirectory(observation, listing: listing)
                    let cpu = Double(clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID) - cpuStart) / 1e9
                    return (compared ? self.store.revision : nil, ProcessInfo.processInfo.systemUptime - start, cpu)
                }
                if let diagnostics {
                    var event = DiagnosticsEvent(category: "browse_compared")
                    event.revision = revision
                    event.details["uptime"] = String(ProcessInfo.processInfo.systemUptime)
                    diagnostics.record(event)
                }
                if let revision { onChange(revision) }
                return (revision != nil, work, cpu)
            }, detached: { [weak self] observation in
                guard let self else { return }
                queue.async { [weak self] in
                    guard let self, self.browsedDirectory === observation else { return }
                    self.browsedDirectory = nil
                }
            })
        }
    }

    // A browsed location can outlive its ancestors after an external move.
    // Avoid following a new symlink or mount when looking up changed names.
    private func hasBrowsableAncestors(_ path: String) -> Bool {
        var child = path
        while child != store.rootPath {
            guard let parent = PathRules.parent(of: child),
                  let current = try? scanner.metadata(at: parent), current.kind == .directory,
                  current.identity == store.identity(atPath: parent),
                  scanner.canDescend(into: current, from: store.rootPath) else { return false }
            child = parent
        }
        return true
    }

    private func compareBrowsedDirectory(_ observation: BrowsedDirectoryWatcher, listing: [String: UInt64]) -> Bool {
        let path = observation.path
        guard browsedDirectory === observation, !rebuildInProgress,
              let current = try? scanner.metadata(at: path), current.kind == .directory,
              current.identity == observation.identity, current.identity == store.identity(atPath: path),
              let names = store.changedChildNames(at: path, listing: listing, limit: 128) else { return false }
        guard names.isEmpty || hasBrowsableAncestors(path) else { return false }
        let paths = names.compactMap { name -> String? in
            let child = PathRules.join(path, name)
            guard !scanner.isExcluded(child) else { return nil }
            // At mount points and firmlinks readdir may report the parent
            // filesystem inode while the index stores the target identity.
            if let known = store.identity(atPath: child),
               let current = try? scanner.metadata(at: child),
               current.identity == known { return nil }
            return child
        }
        reconcileBrowsedNames(paths)
        return true
    }

    private func reconcileBrowsedNames(_ paths: [String]) {
        guard !paths.isEmpty else { return }
        let hints = paths.map {
            FileSystemEvent(path: $0, flags: UInt32(kFSEventStreamEventFlagItemRenamed), eventID: 0)
        }
        processLocked(hints, allowDeferral: false, allowFullRebuild: false, comparedDirectoryListing: true)
        scheduleSaveLocked()
    }

    public func stop() {
        try? stopKeepingIndex()
    }

    package func stopKeepingIndex() throws {
        try stop(installBase: true)
    }

    /// The caller is discarding this controller. Commit a restartable checkpoint
    /// without preparing another live index for this process.
    public func stopForTermination() throws {
        try stop(installBase: false)
    }

    private func stop(installBase: Bool) throws {
        let requested = ProcessInfo.processInfo.systemUptime
        try queue.sync {
            let started = ProcessInfo.processInfo.systemUptime
            if !installBase { isTerminating = true }
            var began = DiagnosticsEvent(category: "stop_begin")
            began.queueWaitMilliseconds = (started - requested) * 1000
            diagnostics?.record(began)
            browsedDirectory?.cancel()
            browsedDirectory = nil
            streamGeneration &+= 1
            resetHistoryTail()
            watcher?.stop()
            watcher = nil
            status.isWatching = false
            workGeneration &+= 1
            initialPreview = nil
            progressHandler = nil
            rebuildCancellation?.cancel()
            rebuildCancellation = nil
            activeRecoveryGeneration = nil
            recoveryPressure = RecoveryPressure()
            if unverifiedLoss { store.invalidateEventCursor() }
            recoveryEvents.removeAll()
            recoveryNeedsRestart = false
            recoveryRequested = false
            pendingEvents.removeAll()
            processingScheduled = false
            activityDeepSources.removeAll()
            deepWorkQueue.removeAll()
            deepWorkCancellation?.cancel()
            deepWorkInProgress = false
            deepWorkStarted = nil
            deepWorkKnownRecords = 0
            deepWorkCancellation = nil
            deepWorkJournal = nil
            deepWorkReadyAt = .distantPast
            deepWorkStartScheduled = false
            deferredEvents.removeAll()
            deferredEventDates.removeAll()
            cancelDeferredWork()
            recentDirectoryWork.removeAll()
            let checkpoint = installBase ? nil : inFlightCheckpoint
            if let checkpoint {
                checkpoint.skipPreparation.cancel()
                checkpoint.written.wait()
            } else {
                saveGroup.wait()
            }
            let committedBase = checkpoint.flatMap(adoptCheckpointForTermination)
            saveInProgress = false
            saveGeneration &+= 1
            inFlightCheckpoint = nil
            defer {
                pendingSave = false
                var event = DiagnosticsEvent(category: "stop")
                event.records = store.recordCount
                event.eventID = store.lastEventID
                event.issueCount = status.totalIssueCount
                addEventCounts(to: &event)
                event.durationMilliseconds = (ProcessInfo.processInfo.systemUptime - started) * 1000
                event.queueWaitMilliseconds = (started - requested) * 1000
                diagnostics?.record(event)
            }
            do { try flushCheckpointLocked(installBase: installBase, committedBase: committedBase) }
            catch {
                status.lastError = String(describing: error)
                throw error
            }
        }
    }

    private func adoptCheckpointForTermination(_ checkpoint: InFlightCheckpoint)
        -> (MappedBinaryBase, IndexStore.SaveChanges)? {
        guard checkpoint.url == snapshotURL, checkpoint.generation == saveGeneration,
              let commit = checkpoint.commit.withLock({ $0 }) else { return nil }
        switch commit {
        case .delta(let started):
            completeDeltaSave(revision: checkpoint.revision, eventID: checkpoint.eventID, started: started)
            return nil
        case .full(let result):
            lastSavedRevision = checkpoint.revision
            lastSavedEventID = checkpoint.eventID
            lastSaveTime = Date()
            status.completedSaveCount += 1
            recordSaveDiagnostics(writeMilliseconds: result.writeMilliseconds, mapMilliseconds: result.mapMilliseconds,
                                  revision: checkpoint.revision, installed: false, installReason: "termination")
            return (result.base, checkpoint.changes)
        }
    }

    // Run the full comparison on the scan worker. Installation checks both
    // revisions again after preserving any unreadable subtrees.
    private func compareReplacement(
        _ replacement: IndexStore, cancellation: ScanCancellation
    ) -> IndexStore.ReplacementComparison? {
        let compare = queue.sync {
            rebuildCancellation === cancellation
                ? store.prepareComparison(with: replacement, cancellation: cancellation) : nil
        }
        return compare?()
    }

    @discardableResult
    public func rebuild(at path: String? = nil, directoryDelay: TimeInterval = 0) throws -> Bool {
        let rebuildStarted = Date()
        let targetPath = path.map(PathRules.normalize) ?? store.rootPath
        guard PathRules.contains(targetPath, under: store.rootPath), !scanner.isExcluded(targetPath) else { return false }
        let cancellation = ScanCancellation()
        var revisionAtStart: UInt64 = 0
        let didStart = queue.sync { () -> Bool in
            guard !isTerminating, !rebuildInProgress, !unverifiedLoss else { return false }
            revisionAtStart = store.revision
            rebuildCancellation = cancellation
            saveGeneration &+= 1
            saveGroup.wait()
            saveInProgress = false
            return true
        }
        guard didStart else { return false }
        do {
            var calibrationScanner = scanner
            calibrationScanner.cancellation = cancellation
            let (replacement, progress) = try calibrationScanner.buildReplacementIndex(
                root: targetPath, directoryDelay: directoryDelay
            )
            let issues = progress.issues
            let comparison = targetPath == store.rootPath
                ? compareReplacement(replacement, cancellation: cancellation) : nil
            let installStarted = Date()
            return try queue.sync {
                guard rebuildCancellation === cancellation else { return false }
                if unverifiedLoss {
                    rebuildCancellation = nil
                    requestRecoveryLocked(reason: "event-uncertainty")
                    return false
                }
                let activityBatch = store.beginActivityBatch(source: .calibration)
                defer { store.finishActivityBatch(activityBatch) }
                for issue in issues where issue.code != ENOENT && issue.code != ENOTDIR {
                    replacement.preserveSubtree(from: store, at: issue.path)
                }
                var didReconcile = false
                if targetPath == store.rootPath {
                    let previousCalibrationDate = store.lastCalibrationDate
                    store.takeContents(from: replacement, discardingSource: true, comparison: comparison)
                    if !issues.isEmpty {
                        store.setLastCalibrationDate(previousCalibrationDate)
                    }
                } else {
                    let needsReconcile = store.revision != revisionAtStart
                    store.replaceSubtree(from: replacement, at: targetPath)
                    if needsReconcile {
                        try reconcileLocked(path: targetPath, deep: true)
                        didReconcile = true
                    }
                }
                // The watcher's received cursor can include callbacks still queued for processing.
                if targetPath == store.rootPath {
                    store.coverage.excludedPaths = scanner.excludedPaths
                }
                replaceIssues(under: targetPath, with: issues)
                status.lastCalibrationDate = store.lastCalibrationDate
                status.lastRebuildDurationMilliseconds = Date().timeIntervalSince(rebuildStarted) * 1000
                status.lastRebuildInstallDurationMilliseconds = Date().timeIntervalSince(installStarted) * 1000
                status.lastRebuildDirectoryCount = progress.directoriesVisited
                status.recoveryCount += 1
                status.lastError = nil
                status.isCaughtUp = !status.hasIncompleteSubtrees && !awaitingHistory
                rebuildCancellation = nil
                store.finishActivityBatch(activityBatch)
                if !recoveryRequested, !pendingEvents.isEmpty {
                    let pruned = pendingEvents.didPrune
                    let batch = pendingEvents.drain()
                    beginPendingMinuteSlice()
                    processLocked(batch.events, filteredThrough: batch.filteredThrough, earlierSliceFailed: batch.earlierSliceFailed,
                                  allowFullRebuild: !pruned)
                    didReconcile = true
                }
                var event = DiagnosticsEvent(category: "calibration")
                event.records = store.recordCount
                event.directories = progress.directoriesVisited
                event.durationMilliseconds = status.lastRebuildDurationMilliseconds
                event.queueWaitMilliseconds = status.lastRebuildInstallDurationMilliseconds
                event.issueCount = progress.issues.count
                event.allocatedBytes = store.totals(at: store.rootPath)?.allocatedSize
                event.details = [
                    "scope": targetPath == store.rootPath ? "full" : "partial",
                    "reconciled": String(didReconcile),
                    "directoryDelayMilliseconds": String(directoryDelay * 1000)
                ]
                diagnostics?.record(event)
                scheduleSaveLocked()
                if recoveryRequested {
                    recoveryRequested = false
                    do {
                        try beginRecoveryLocked(reason: recoveryReason)
                    } catch {
                        status.lastError = String(describing: error)
                    }
                } else if !pendingEvents.isEmpty, !processingScheduled {
                    processingScheduled = true
                    queue.async { self.processPendingLocked() }
                }
                return true
            }
        } catch {
            return try queue.sync {
                guard rebuildCancellation === cancellation else { return false }
                if unverifiedLoss {
                    rebuildCancellation = nil
                    requestRecoveryLocked(reason: "event-uncertainty")
                    return false
                }
                rebuildCancellation = nil
                throw error
            }
        }
    }

    private func enqueue(_ incoming: [FileSystemEvent], generation: UInt64, historyTail: Bool = false) {
        let received = diagnostics.map { _ in ProcessInfo.processInfo.systemUptime }
        queue.async {
            guard generation == self.streamGeneration else {
                var event = DiagnosticsEvent(category: "stale_events")
                event.events = incoming.count
                event.details = ["generation": String(generation)]
                self.diagnostics?.record(event)
                return
            }
            let now = ProcessInfo.processInfo.systemUptime
            self.recoveryPressure.receive(incoming.count, now: now)
            if self.activeRecoveryGeneration == generation,
               self.supersedeRecoveryIfNeeded(incoming, now: now, received: received) {
                if received != nil { self.incomingEventCount += incoming.count }
                return
            }
            let observedPath = received == nil ? nil : self.browsedDirectory?.path
            let indexStarted = observedPath.map { _ in ProcessInfo.processInfo.systemUptime }
            var events = incoming
            if historyTail {
                guard self.tailWatcher != nil else { return }
                if events.contains(where: { $0.flags & Self.historyDoneFlag != 0 }) {
                    let now = ProcessInfo.processInfo.systemUptime
                    self.startupHistory?.verifiedUptime = now
                    if let recorder = self.diagnostics {
                        var event = DiagnosticsEvent(category: "history_verified")
                        event.durationMilliseconds = self.startupHistory?.replayStartedUptime.map { (now - $0) * 1000 }
                        event.queueWaitMilliseconds = received.map { (now - $0) * 1000 }
                        event.details["uptime"] = String(now)
                        recorder.record(event)
                    }
                    self.resetHistoryTail()
                }
            } else if self.historyTailCursor != nil {
                events = incoming.filter { event in
                    if event.flags & Self.historyDoneFlag != 0, event.uncertaintyFlags == 0 {
                        if !self.primaryHistoryDone {
                            self.primaryHistoryDone = true
                            let now = ProcessInfo.processInfo.systemUptime
                            self.startupHistory?.primaryDoneUptime = now
                            if let recorder = self.diagnostics {
                                var finished = DiagnosticsEvent(category: "history_primary_done")
                                finished.eventID = event.eventID
                                finished.queueWaitMilliseconds = received.map { (now - $0) * 1000 }
                                finished.details["uptime"] = String(now)
                                finished.details["pollMaximumSeconds"] = String(self.historyPollMaximumDelay)
                                recorder.record(finished)
                            }
                            self.scheduleHistoryTail(generation: generation, delay: 1)
                        }
                        return false
                    }
                    if self.primaryHistoryDone, self.historyFence == nil, event.eventID > 0 {
                        self.historyFence = event.eventID
                        self.startupHistory?.requiredEventID = event.eventID
                    }
                    return true
                }
            }
            if events.contains(where: { $0.uncertaintyFlags != 0 }) {
                self.markStreamLoss()
            }
            guard !events.isEmpty else {
                self.verifyStartupReplayIfReady()
                return
            }
            let batch = self.prepareEvents(events, countForDiagnostics: received != nil)
            if let received, let indexStarted, let observedPath, batch.events.contains(where: { event in
                event.uncertaintyFlags == 0 && event.flags & Self.historyDoneFlag == 0
                    && (event.path == observedPath || PathRules.parent(of: event.path) == observedPath)
            }) {
                self.diagnostics?.recordStage("fsevents_index_queue", since: received, until: indexStarted)
            }
            if self.activeRecoveryGeneration == generation {
                self.bufferRecoveryEventsLocked(batch.events, filteredThrough: batch.filteredThrough)
                return
            }
            if self.unverifiedLoss && !self.rebuildInProgress {
                self.requestRecoveryLocked(reason: "event-uncertainty", buffering: batch.events,
                                           filteredThrough: batch.filteredThrough)
                return
            }
            self.bufferPendingEventsLocked(batch.events, filteredThrough: batch.filteredThrough)
            guard !self.rebuildInProgress, !self.processingScheduled, !self.pendingEvents.isEmpty else { return }
            self.processingScheduled = true
            self.queue.async {
                self.processPendingLocked()
            }
        }
    }

    private static let historyDoneFlag = UInt32(kFSEventStreamEventFlagHistoryDone)

    private func prepareEvents(_ events: [FileSystemEvent], countForDiagnostics: Bool = false) -> EventJournal.Batch {
        var batch = EventJournal.Batch()
        batch.events.reserveCapacity(events.count)
        var excluded = 0
        var outsideRoot = 0
        let root = store.rootPath
        let rootPrefix = root + "/"
        for event in events {
            if event.uncertaintyFlags != 0 || event.flags & Self.historyDoneFlag != 0 {
                batch.events.append(event)
                continue
            }
            var path = PathRules.normalize(event.path)
            if root == "/" {
                path = PathRules.canonicalEventPath(path, under: root)
            } else if path != root, !path.hasPrefix(rootPrefix) {
                path = PathRules.canonicalEventPath(path, under: root)
                guard path == root || path.hasPrefix(rootPrefix) else {
                    outsideRoot += 1
                    batch.filteredThrough = max(batch.filteredThrough, event.eventID)
                    continue
                }
            }
            if scanner.isExcluded(path) {
                excluded += 1
                batch.filteredThrough = max(batch.filteredThrough, event.eventID)
            } else {
                batch.events.append(FileSystemEvent(path: path, flags: event.flags, eventID: event.eventID, firstEventID: event.firstEventID))
            }
        }
        if countForDiagnostics {
            incomingEventCount += events.count
            excludedEventCount += excluded
            outsideRootEventCount += outsideRoot
        }
        return batch
    }

    private func addEventCounts(to event: inout DiagnosticsEvent) {
        event.details["incomingEventCount"] = String(incomingEventCount)
        event.details["excludedEventCount"] = String(excludedEventCount)
        event.details["outsideRootEventCount"] = String(outsideRootEventCount)
        event.details["eventOverflowCount"] = String(eventOverflowCount)
    }

    private func processPendingLocked() {
        startDueSaveIfPossible()
        guard activeRecoveryGeneration == nil, !rebuildInProgress else {
            processingScheduled = false
            return
        }
        let pruned = pendingEvents.didPrune || pendingEvents.slicingRemovals
        if pruned { startupReplayCanBridge = false }
        let batch = pendingEvents.drainLive()
        beginPendingMinuteSlice()
        processLocked(batch.events, filteredThrough: batch.filteredThrough, earlierSliceFailed: batch.earlierSliceFailed,
                      allowFullRebuild: !pruned)
        processingScheduled = false
        if !pendingEvents.isEmpty, activeRecoveryGeneration == nil, !rebuildInProgress {
            processingScheduled = true
            queue.async {
                self.processPendingLocked()
            }
        }
        verifyStartupReplayIfReady()
        scheduleSaveLocked()
    }

    public func process(_ events: [FileSystemEvent]) {
        queue.sync {
            let now = ProcessInfo.processInfo.systemUptime
            recoveryPressure.receive(events.count, now: now)
            if activeRecoveryGeneration != nil,
               supersedeRecoveryIfNeeded(events, now: now, received: nil) { return }
            let batch = prepareEvents(events)
            if activeRecoveryGeneration != nil {
                bufferRecoveryEventsLocked(batch.events, filteredThrough: batch.filteredThrough)
            } else if unverifiedLoss || events.contains(where: { $0.uncertaintyFlags != 0 }) {
                markStreamLoss()
                requestRecoveryLocked(reason: "event-uncertainty", buffering: batch.events, filteredThrough: batch.filteredThrough)
            } else if rebuildInProgress {
                bufferPendingEventsLocked(batch.events, filteredThrough: batch.filteredThrough)
            } else {
                processLocked(batch.events, filteredThrough: batch.filteredThrough)
            }
        }
        waitForRecovery()
        queue.sync {
            guard activeRecoveryGeneration == nil, !deferredEvents.isEmpty else { return }
            cancelDeferredWork()
            drainDeferredEvents()
        }
        while queue.sync(execute: { activeRecoveryGeneration != nil || deepWorkInProgress || !deepWorkQueue.isEmpty }) {
            Thread.sleep(forTimeInterval: 0.001)
        }
    }

    public func withStore<T>(_ body: (IndexStore) -> T) -> T {
        let queuedAt = Date()
        return queue.sync {
            let startedAt = Date()
            status.lastReadQueueWaitMilliseconds = startedAt.timeIntervalSince(queuedAt) * 1000
            let result = body(store)
            status.lastReadDurationMilliseconds = Date().timeIntervalSince(startedAt) * 1000
            return result
        }
    }

    public func calibrationCandidates() -> [(metadata: FileMetadata, allocatedSize: Int64)] {
        withStore { $0.calibrationCandidates(in: 0..<$0.count) }
    }

    // Do not enumerate millions of mapped records on the serial queue every 15 minutes.
    private var calibrationCursor = 0
    public func nextCalibrationCandidates(priority: [String]) -> [(metadata: FileMetadata, allocatedSize: Int64)] {
        withStore { store in
            if calibrationCursor >= store.count { calibrationCursor = 0 }
            let end = min(store.count, calibrationCursor + 4096)
            defer { calibrationCursor = end }
            let recent = priority.compactMap { path -> (metadata: FileMetadata, allocatedSize: Int64)? in
                guard let totals = store.totals(at: path), let metadata = store.record(at: path) else { return nil }
                return (metadata, totals.allocatedSize)
            }
            return recent + store.calibrationCandidates(in: calibrationCursor..<end)
        }
    }

    public func discoverAllocationProbeRows() -> Bool {
        queue.sync {
            !status.isWatching || rebuildInProgress || store.discoverAllocationProbeRows()
        }
    }

    public func allocationProbeCandidates() -> [FileMetadata] {
        queue.sync {
            guard status.isWatching, !rebuildInProgress else { return [] }
            return store.allocationProbeCandidates()
        }
    }

    /// Commit a metadata read performed outside the index queue. A newer
    /// event, move or replacement in the index wins over the sampled value.
    @discardableResult
    public func applyAllocationProbe(expected: FileMetadata, observed: FileMetadata?) -> Bool {
        queue.sync {
            guard status.isWatching, !rebuildInProgress, !isTerminating,
                  !scanner.isExcluded(expected.path), store.record(at: expected.path) == expected else { return false }
            if let observed {
                guard observed.path == expected.path, observed.kind == .file else { return false }
                if observed.identity == expected.identity,
                   observed.allocatedSize == expected.allocatedSize, observed.logicalSize == expected.logicalSize,
                   observed.extendedFlags == expected.extendedFlags, observed.flags == expected.flags { return true }
            }
            let owner = store.beginActivityBatch(source: .allocationProbe)
            defer { store.finishActivityBatch(owner) }
            if let observed {
                guard store.apply(observed) else { return false }
            } else {
                guard store.remove(at: expected.path) else { return false }
            }
            scheduleSaveLocked()
            return true
        }
    }

    private func updateQueueMetricsLocked() {
        status.pendingEventCount = pendingEvents.count
        status.recoveryEventCount = recoveryEvents.count
        status.deferredEventCount = deferredEvents.count
        status.queuedDeepScanCount = deepWorkQueue.count
        status.activeDeepScanElapsedMilliseconds = deepWorkStarted.map { Date().timeIntervalSince($0) * 1000 } ?? 0
        status.activeDeepScanKnownRecordCount = deepWorkKnownRecords
        status.oldestEventAgeMilliseconds = [
            pendingEvents.oldestEventAgeMilliseconds,
            recoveryEvents.oldestEventAgeMilliseconds,
            deepWorkJournal?.oldestEventAgeMilliseconds ?? 0,
            deferredEventDates.values.map { max(0, Date().timeIntervalSince($0) * 1000) }.max() ?? 0
        ].max() ?? 0
        status.processedEventID = store.lastEventID
        status.overlayMutationCount = store.overlayMutationCount
        status.mappedByteCount = store.mappedByteCount
    }

    /// Capture work already received, including journal entries that haven't
    /// reached processLocked yet. New independent callbacks do not extend it.
    package func minuteProgress(timeout: TimeInterval = 10) async -> [String: String] {
        await withCheckedContinuation { continuation in
            observeMinute(timeout: timeout) { continuation.resume(returning: $0) }
        }
    }

    func observeMinute(timeout: TimeInterval, reply: @escaping @Sendable ([String: String]) -> Void) {
        let start = ProcessInfo.processInfo.systemUptime
        queue.async { [self] in
            guard minuteWork == nil else {
                reply(["boundaryStatus": "busy"])
                return
            }
            updateQueueMetricsLocked()
            let target = max(latestReceivedEventID, pendingEvents.receivedThrough, store.lastEventID)
            let work = MinuteWork(target: target, generation: workGeneration, stream: streamGeneration,
                                  pending: pendingEvents.hasWork(through: target),
                                  deferredPaths: Set(deferredEvents.keys), roots: deepWorkQueue)
            work.failures = minuteFailures
            work.coverageDenials = minuteCoverageDenials
            let details = [
                "boundaryEventID": String(work.target),
                "queueEmptyAtSample": String(status.eventQueueCaughtUp && work.finished),
                "pendingEvents": String(status.pendingEventCount),
                "deferredEvents": String(status.deferredEventCount),
                "deepQueue": String(status.queuedDeepScanCount),
                "oldestEventMilliseconds": String(status.oldestEventAgeMilliseconds),
                "activeDeepScanMilliseconds": String(status.activeDeepScanElapsedMilliseconds),
                "processingFailuresAtSample": String(minuteFailures),
                "coverageDenialsAtSample": String(minuteCoverageDenials)
            ]
            minuteFailures = 0
            minuteCoverageDenials = 0
            minuteWork = work
            checkMinute(work, start: start, timeout: timeout, details: details, reply: reply)
        }
    }

    private func checkMinute(_ work: MinuteWork, start: TimeInterval, timeout: TimeInterval,
                             details: [String: String], reply: @escaping @Sendable ([String: String]) -> Void) {
        let elapsed = ProcessInfo.processInfo.systemUptime - start
        let outcome: String
        if !status.isWatching || work.generation != workGeneration || work.stream != streamGeneration {
            outcome = "interrupted"
        } else if unverifiedLoss || awaitingHistory || historyTailCursor != nil || rebuildInProgress || activeRecoveryGeneration != nil || recoveryRequested {
            outcome = "recovering"
        } else if work.failures > 0 {
            outcome = "failed"
        } else if elapsed >= timeout {
            outcome = "timeout"
        } else if work.finished {
            // An empty work set alone is insufficient after an aborted batch.
            outcome = max(latestReceivedEventID, store.lastEventID) >= work.target ? "complete" : "incomplete"
        } else {
            queue.asyncAfter(deadline: .now() + 0.1) { [self] in
                checkMinute(work, start: start, timeout: timeout, details: details, reply: reply)
            }
            return
        }
        minuteWork = nil
        var result = details
        result["processingFailures"] = String(work.failures)
        result["coverageDenials"] = String(work.coverageDenials)
        result["boundaryStatus"] = outcome
        result["boundaryWaitMilliseconds"] = String(elapsed * 1000)
        result["queueEmptyAtCompletion"] = String(status.eventQueueCaughtUp)
        reply(result)
    }

    public func currentStatus() -> MonitoringStatus {
        queue.sync { statusLocked() }
    }

    public func presentationState(includeStatus: Bool) -> (revision: UInt64, status: MonitoringStatus?) {
        queue.sync { (store.revision, includeStatus ? statusLocked() : nil) }
    }

    private func statusLocked() -> MonitoringStatus {
        updateQueueMetricsLocked()
        var snapshot = status
        if recoveryPressure.waiting {
            snapshot.recoveryRetryDelay = recoveryPressure.remaining(at: ProcessInfo.processInfo.systemUptime)
        }
        snapshot.checkpointEventID = snapshotURL == nil ? nil : lastSavedEventID
        snapshot.startupHistory = startupHistory
        snapshot.historyPollMaximumDelay = historyPollMaximumDelay
        snapshot.isWaitingForStartupHistory = historyTailCursor != nil && primaryHistoryDone && !hasUnsettledEventWork
        if snapshot.lastError == nil {
            if let failure = latestCoverageFailure {
                snapshot.lastError = failure.message
                snapshot.lastScanIssue = failure.scanIssue
            } else if let failure = scanCoverageFailure {
                snapshot.lastError = failure.message
                snapshot.lastScanIssue = failure.issue
            }
        }
        return snapshot
    }

    public func coverageIssues() -> [ScanIssue] {
        queue.sync {
            store.coverage.retryPaths.map { ScanIssue(path: $0.key, code: $0.value) }
                .sorted { $0.path < $1.path }
        }
    }

    public func configurePersistence(at url: URL, options: PersistenceOptions = .default) {
        queue.sync {
            guard !isTerminating else { return }
            snapshotURL = url
            persistenceOptions = options
            if lastSaveTime == .distantPast,
               let modificationDate = try? FileManager.default.attributesOfItem(atPath: url.path)[.modificationDate] as? Date {
                let deltaDate = try? FileManager.default.attributesOfItem(atPath: SnapshotStore.deltaURL(for: url).path)[.modificationDate] as? Date
                lastSaveTime = max(modificationDate, deltaDate ?? modificationDate)
            }
            scheduleSaveLocked()
        }
    }

    public func saveSnapshot(to url: URL) throws {
        try queue.sync {
            snapshotURL = url
            try saveSnapshotLocked()
        }
    }

    public func flushCheckpoint() throws {
        try queue.sync { try flushCheckpointLocked() }
    }

    private func flushCheckpointLocked(installBase: Bool = true,
                                       committedBase: (MappedBinaryBase, IndexStore.SaveChanges)? = nil) throws {
        if unverifiedLoss { store.invalidateEventCursor() }
        guard let snapshotURL, store.revision != lastSavedRevision || store.lastEventID != lastSavedEventID
                || !FileManager.default.fileExists(atPath: snapshotURL.path) else { return }
        try saveSnapshotLocked(allowDelta: true, installBase: installBase, committedBase: committedBase)
    }

    private func saveSnapshotLocked(allowDelta: Bool = false, installBase: Bool = true,
                                    committedBase: (MappedBinaryBase, IndexStore.SaveChanges)? = nil) throws {
        guard let snapshotURL else { return }
        if unverifiedLoss { store.invalidateEventCursor() }
        if installBase { saveGroup.wait() }
        saveInProgress = false
        saveGeneration &+= 1
        let uuid = FSEventsWatcher.volumeUUID(for: store.rootPath)
        let started = Date()
        let delta: SnapshotDelta?
        if let (base, changes) = committedBase {
            delta = store.checkpointDelta(after: base, changes: changes, volumeUUID: uuid)
        } else {
            delta = allowDelta ? deltaForSave(volumeUUID: uuid) : nil
        }
        let snapshot = snapshotStore.makeSnapshot(from: store, fsEventsUUID: uuid)
        if let archive = freezeActivity(for: snapshot, delta: delta) {
            try activityPersistence?.protect(archive)
        }
        if let delta, try delta.write(beside: snapshotURL) {
            store.activity?.commitIndexFreeze(delta.checkpointID, base: false)
            completeDeltaSave(revision: store.revision, eventID: delta.eventID, started: started)
            return
        }
        let result = try snapshotStore.write(snapshot, to: snapshotURL)
        store.activity?.commitIndexFreeze(snapshot.checkpointID, base: true)
        let publishStarted = Date()
        var installReason: String?
        let installed = installBase && store.installSavedBase(IndexStore(mappedBase: result.base)) {
            installReason = $0.rawValue
        }
        lastSavedRevision = store.revision
        lastSavedEventID = store.lastEventID
        lastSaveTime = Date()
        status.lastCalibrationDate = store.lastCalibrationDate
        pendingSave = false
        status.lastSaveWriteMilliseconds = result.writeMilliseconds
        status.lastSaveMapMilliseconds = result.mapMilliseconds
        status.lastSavePublishQueueWaitMilliseconds = 0
        status.lastSavePublishDurationMilliseconds = Date().timeIntervalSince(publishStarted) * 1000
        status.completedSaveCount += 1
        recordSaveDiagnostics(writeMilliseconds: result.writeMilliseconds, mapMilliseconds: result.mapMilliseconds,
                              revision: store.revision, installed: installed,
                              installReason: installBase ? installReason : "termination")
    }

    private func deltaForSave(volumeUUID: String?) -> SnapshotDelta? {
        guard store.overlayMutationCount < persistenceOptions.overlayLimit else { return nil }
        return store.checkpointDelta(volumeUUID: volumeUUID)
    }

    private func completeDeltaSave(revision: UInt64, eventID: UInt64, started: Date) {
        lastSavedRevision = revision
        lastSavedEventID = eventID
        lastSaveTime = Date()
        pendingSave = false
        status.lastSaveWriteMilliseconds = Date().timeIntervalSince(started) * 1000
        status.lastSaveMapMilliseconds = 0
        status.lastSavePublishQueueWaitMilliseconds = 0
        status.lastSavePublishDurationMilliseconds = 0
        status.completedSaveCount += 1
        recordSaveDiagnostics(writeMilliseconds: status.lastSaveWriteMilliseconds, mapMilliseconds: 0,
                              revision: revision, installed: false, format: "delta", installReason: "delta")
    }

    private var hasUnsettledEventWork: Bool {
        activeRecoveryGeneration != nil
            || rebuildInProgress
            || deepWorkInProgress
            || !deepWorkQueue.isEmpty
            || !deferredEvents.isEmpty
            || processingScheduled
            || !pendingEvents.isEmpty
    }

    private func scheduleSaveLocked() {
        guard !isTerminating, let snapshotURL, !saveInProgress, !rebuildInProgress else { return }
        let fileMissing = !FileManager.default.fileExists(atPath: snapshotURL.path)
        let overlayExceeded = store.overlayMutationCount >= persistenceOptions.overlayLimit
        guard fileMissing || overlayExceeded || store.revision != lastSavedRevision ||
                store.lastEventID != lastSavedEventID else {
            pendingSave = false
            return
        }
        guard !hasUnsettledEventWork || overlayExceeded else {
            pendingSave = true
            return
        }
        let requestedDelay = fileMissing
            ? persistenceOptions.initialSaveDelay
            : overlayExceeded
                ? 0
                : max(0, lastSaveTime.addingTimeInterval(persistenceOptions.interval).timeIntervalSinceNow)
        let delay = max(requestedDelay, compactionRetryDate.timeIntervalSinceNow)
        pendingSave = true
        let deadline = Date().addingTimeInterval(delay)
        // A cursor-only checkpoint must not postpone an urgent overlay flush.
        guard !saveTimerScheduled || deadline < nextSaveDate.addingTimeInterval(-0.001) else { return }
        nextSaveDate = deadline
        saveTimerScheduled = true
        queue.asyncAfter(deadline: .now() + delay) { [weak self] in
            guard let self, self.nextSaveDate == deadline else { return }
            self.saveTimerScheduled = false
            self.startDueSaveIfPossible()
        }
    }

    private func startDueSaveIfPossible() {
        guard !isTerminating, !unverifiedLoss, pendingSave, let snapshotURL, !saveInProgress, !rebuildInProgress,
              Date() >= nextSaveDate else { return }
        let overlayExceeded = store.overlayMutationCount >= persistenceOptions.overlayLimit
        guard !hasUnsettledEventWork || overlayExceeded else { return }
        let fileMissing = !FileManager.default.fileExists(atPath: snapshotURL.path)
        guard fileMissing || overlayExceeded || store.revision != lastSavedRevision ||
                store.lastEventID != lastSavedEventID else {
            pendingSave = false
            return
        }
        pendingSave = false
        startAsyncSaveLocked(snapshotURL: snapshotURL)
    }

    private func startAsyncSaveLocked(snapshotURL: URL) {
        let revision = store.revision
        let uuid = FSEventsWatcher.volumeUUID(for: store.rootPath)
        let delta = deltaForSave(volumeUUID: uuid)
        let snapshot = snapshotStore.makeFrozenSnapshot(from: store, fsEventsUUID: uuid)
        let activity = store.activity
        let persistence = activityPersistence
        let history = freezeActivity(for: snapshot, delta: delta)
        let savedEventID = snapshot.lastEventID
        let changes = store.beginSaveChanges(coalesceUpdates: true)
        saveGeneration &+= 1
        let saveGeneration = saveGeneration
        let checkpoint = InFlightCheckpoint(url: snapshotURL, generation: saveGeneration, revision: revision,
                                            eventID: savedEventID, changes: changes)
        inFlightCheckpoint = checkpoint
        saveInProgress = true
        if let diagnostics {
            var event = DiagnosticsEvent(category: "save_start")
            event.revision = revision
            diagnostics.record(event)
        }
        saveGroup.enter()
        DispatchQueue.global(qos: .utility).async {
            do {
                let started = Date()
                if let history { try persistence?.protect(history) }
                if let delta, try delta.write(beside: snapshotURL) {
                    activity?.commitIndexFreeze(delta.checkpointID, base: false)
                    checkpoint.commit.withLock { $0 = .delta(started: started) }
                    checkpoint.written.leave()
                    self.saveGroup.leave()
                    self.queue.async {
                        guard saveGeneration == self.saveGeneration else { return }
                        defer { self.scheduleDeepWork() }
                        self.inFlightCheckpoint = nil
                        self.saveInProgress = false
                        if self.snapshotURL == snapshotURL {
                            self.completeDeltaSave(revision: revision, eventID: delta.eventID, started: started)
                        }
                        self.scheduleSaveLocked()
                    }
                    return
                }
                let result = try self.snapshotStore.write(snapshot, to: snapshotURL, background: true)
                activity?.commitIndexFreeze(snapshot.checkpointID, base: true)
                checkpoint.commit.withLock { $0 = .full(result) }
                checkpoint.written.leave()
                if checkpoint.skipPreparation.isCancelled {
                    self.saveGroup.leave()
                    return
                }
                let prepareStarted = Date()
                let prepared = IndexStore(backgroundSave: result)
                let prepareMilliseconds = Date().timeIntervalSince(prepareStarted) * 1000
                // Stop and rebuild may wait on saveGroup from the index queue.
                // Release it before obtaining the replay prefix. From this point
                // the worker owns only an unpublished index, with no more writes.
                self.saveGroup.leave()
                var replay: IndexStore.SaveReplay?
                var replayMilliseconds = 0.0
                // One catch-up pass can take a substantial tail off the read
                // queue. Bound the passes so a continuous stream cannot delay
                // publication indefinitely. The queue commits any final tail.
                for _ in 0..<2 {
                    guard var next = self.queue.sync(execute: { () -> IndexStore.SaveReplay? in
                        guard saveGeneration == self.saveGeneration, self.snapshotURL == snapshotURL else { return nil }
                        return self.store.prepareSaveReplay(onto: prepared, changes: changes, after: replay)
                    }) else { break }
                    let replayStarted = ProcessInfo.processInfo.systemUptime
                    next.run()
                    replayMilliseconds += (ProcessInfo.processInfo.systemUptime - replayStarted) * 1000
                    replay = next
                    if !next.succeeded { break }
                }
                let publishQueuedAt = Date()
                self.queue.async { [replay, replayMilliseconds] in
                    let publishStarted = Date()
                    guard saveGeneration == self.saveGeneration else { return }
                    defer { self.scheduleDeepWork() }
                    self.inFlightCheckpoint = nil
                    self.saveInProgress = false
                    var installed = false
                    var installReason: String?
                    let remaining = max(0, changes.count - (replay?.count ?? 0))
                    if self.snapshotURL == snapshotURL {
                        let unchanged = self.store.revision == revision
                        installed = self.store.installSavedBase(prepared, changes: changes, replayed: replay) {
                            installReason = $0.rawValue
                        }
                        self.compactionRetryDate = installed ? .distantPast : Date().addingTimeInterval(30)
                        self.lastSavedEventID = savedEventID
                        self.lastSavedRevision = unchanged && installed ? self.store.revision : revision
                        self.lastSaveTime = Date()
                        self.status.lastCalibrationDate = self.store.lastCalibrationDate
                    } else {
                        installReason = "targetChanged"
                    }
                    self.status.lastSaveWriteMilliseconds = result.writeMilliseconds
                    self.status.lastSaveMapMilliseconds = result.mapMilliseconds
                    self.status.lastSavePublishQueueWaitMilliseconds = publishStarted.timeIntervalSince(publishQueuedAt) * 1000
                    self.status.completedSaveCount += 1
                    self.status.lastSavePublishDurationMilliseconds = Date().timeIntervalSince(publishStarted) * 1000
                    self.recordSaveDiagnostics(writeMilliseconds: result.writeMilliseconds, mapMilliseconds: result.mapMilliseconds,
                                               revision: revision, prepareMilliseconds: prepareMilliseconds, installed: installed,
                                               replayCount: replay?.count ?? 0, replayMilliseconds: replayMilliseconds,
                                               installReason: installReason, journalWork: changes.work, remaining: remaining)
                    self.scheduleSaveLocked()
                }
            } catch {
                checkpoint.written.leave()
                self.saveGroup.leave()
                self.queue.async {
                    guard saveGeneration == self.saveGeneration else { return }
                    defer { self.scheduleDeepWork() }
                    self.inFlightCheckpoint = nil
                    self.saveInProgress = false
                    if error is CancellationError { self.scheduleSaveLocked() }
                    else { self.status.lastError = String(describing: error) }
                }
            }
        }
    }

    private func recordSaveDiagnostics(writeMilliseconds: Double, mapMilliseconds: Double, revision: UInt64,
                                       prepareMilliseconds: Double = 0, installed: Bool = true, format: String = "full",
                                       replayCount: Int = 0, replayMilliseconds: Double = 0,
                                       installReason: String? = nil, journalWork: Int = 0, remaining: Int = 0) {
        var event = DiagnosticsEvent(category: "save")
        event.records = store.recordCount
        event.revision = revision
        event.durationMilliseconds = writeMilliseconds
        event.queueWaitMilliseconds = mapMilliseconds
        event.details = ["format": format, "completedSaves": String(status.completedSaveCount), "installed": String(installed),
                         "installReason": installReason ?? "installed", "journalWork": String(journalWork),
                         "publishReplayCount": String(remaining),
                         "prepareMilliseconds": String(prepareMilliseconds),
                         "backgroundReplayCount": String(replayCount), "backgroundReplayMilliseconds": String(replayMilliseconds),
                         "publishWaitMilliseconds": String(status.lastSavePublishQueueWaitMilliseconds),
                         "publishMilliseconds": String(status.lastSavePublishDurationMilliseconds)]
        diagnostics?.record(event, preserve: format == "full" || writeMilliseconds >= 500)
    }

    private func resetHistoryTail() {
        tailWatcher?.stop()
        tailWatcher = nil
        historyTailCursor = nil
        historyFence = nil
        primaryHistoryDone = false
    }

    private func scheduleHistoryTail(generation: UInt64, delay: TimeInterval) {
        let deadline = DispatchTime.now() + delay
        queue.asyncAfter(deadline: deadline) { [weak self] in
            guard let self, generation == self.streamGeneration, let since = self.historyTailCursor,
                  let clock = self.archivedEventClock, self.tailWatcher == nil else { return }
            // A stream can report HistoryDone before changes just before launch
            // reach the device journal. Keep the live stream open and reread its
            // boundary once the journal covers an event seen after registration.
            let recorder = self.diagnostics
            let timerFired = recorder.map { _ in DispatchTime.now().uptimeNanoseconds }
            let started = ProcessInfo.processInfo.systemUptime
            let archived = clock()
            let ready = archived > since && archived >= (self.historyFence ?? since)
            self.startupHistory?.lastPollUptime = started
            self.startupHistory?.archivedEventID = archived
            if let recorder, let timerFired {
                var event = DiagnosticsEvent(category: "history_archive_poll")
                event.eventID = archived
                event.durationMilliseconds = (ProcessInfo.processInfo.systemUptime - started) * 1000
                event.queueWaitMilliseconds = Double(timerFired - min(timerFired, deadline.uptimeNanoseconds)) / 1e6
                event.details = ["uptime": String(started), "scheduledDelaySeconds": String(delay),
                                 "tailStartCursor": String(since), "requiredCursor": String(self.historyFence ?? since),
                                 "ready": String(ready)]
                recorder.record(event)
            }
            if ready {
                if self.startupHistory?.archiveReadyUptime == nil {
                    self.startupHistory?.archiveReadyUptime = ProcessInfo.processInfo.systemUptime
                }
                let tail = self.makeWatcher(self.store.rootPath, since, self.latency) { [weak self] events in
                    self?.enqueue(events, generation: generation, historyTail: true)
                }
                let tailStarted = ProcessInfo.processInfo.systemUptime
                if tail.start() {
                    self.tailWatcher = tail
                    self.startupHistory?.replayStartedUptime = tailStarted
                    if let recorder {
                        var event = DiagnosticsEvent(category: "history_verification_start")
                        event.eventID = since
                        event.details = ["archiveCursor": String(archived), "uptime": String(tailStarted)]
                        recorder.record(event)
                    }
                    return
                }
            }
            self.scheduleHistoryTail(generation: generation, delay: min(self.historyPollMaximumDelay, delay * 2))
        }
    }

    private func startWatcherLocked(sinceWhen: UInt64) throws {
        streamGeneration &+= 1
        let generation = streamGeneration
        resetHistoryTail()
        startupHistory = nil
        startupReplayCanBridge = false
        if sinceWhen != UInt64(kFSEventStreamEventIdSinceNow), let archivedEventClock {
            let archived = archivedEventClock()
            let startCursor = max(sinceWhen, archived)
            historyTailCursor = startCursor
            startupHistory = StartupHistoryProgress(startedUptime: ProcessInfo.processInfo.systemUptime,
                                                     requiredEventID: startCursor, archivedEventID: archived)
        }
        watcher?.stop()
        watcher = nil
        let nextWatcher = makeWatcher(store.rootPath, sinceWhen, latency) { [weak self] events in
            self?.enqueue(events, generation: generation)
        }
        guard nextWatcher.start() else {
            status.isWatching = false
            throw MonitoringError.watcherStartFailed(store.rootPath)
        }
        watcher = nextWatcher
        awaitingHistory = sinceWhen != UInt64(kFSEventStreamEventIdSinceNow)
        status.eventQueueCaughtUp = false
        status.isCaughtUp = false
        latestReceivedEventID = 0
        status.isWatching = true
    }

    private func beginPendingMinuteSlice() {
        guard let work = minuteWork, work.pending else { return }
        work.pending = pendingEvents.hasWork(through: work.target)
    }

    private func bufferPendingEventsLocked(_ events: [FileSystemEvent], filteredThrough: UInt64 = 0) {
        let liveBatch: EventJournal.Batch?
        if rebuildInProgress {
            guard pendingEvents.append(contentsOf: events, filteredThrough: filteredThrough) else { return }
            liveBatch = nil
        } else {
            guard let batch = pendingEvents.appendLive(contentsOf: events, filteredThrough: filteredThrough,
                                                        allowRemovalSlices: !awaitingHistory && !deepWorkInProgress) else { return }
            liveBatch = batch
        }
        eventOverflowCount += 1
        if let diagnostics {
            var event = DiagnosticsEvent(category: "event_overflow")
            event.events = liveBatch?.events.count ?? pendingEvents.count
            event.eventID = liveBatch?.events.lazy.map(\.eventID).max() ?? pendingEvents.latestEventID
            event.details = ["limit": String(EventJournal.defaultLimit), "incoming": String(events.count),
                             "scope": "live", "action": liveBatch == nil ? "compact" : "drain"]
            diagnostics.record(event)
        }
        if let liveBatch {
            beginPendingMinuteSlice()
            // Remaining removal slices go through the normal pending-work queue.
            processLocked(liveBatch.events, filteredThrough: liveBatch.filteredThrough,
                          earlierSliceFailed: liveBatch.earlierSliceFailed, allowFullRebuild: false)
        }
    }

    private func markStreamLoss() {
        if !unverifiedLoss {
            store.activity?.markHistoryUnavailable(since: Date())
            unverifiedLoss = true
            if activeRecoveryGeneration == nil { rebuildCancellation?.cancel() }
        }
        status.isCaughtUp = false
        status.eventQueueCaughtUp = false
        startupReplayCanBridge = false
    }

    /// Once the stream loses coverage, no subset of this attempt can be
    /// installed. A new watcher and a new scan will cover all intervening
    /// changes, including paths that were never delivered at all.
    private func supersedeRecoveryIfNeeded(_ events: [FileSystemEvent], now: TimeInterval,
                                           received: TimeInterval?) -> Bool {
        let flags = events.reduce(UInt32(0)) { $0 | $1.uncertaintyFlags }
        guard flags != 0 || recoveryPressure.invalidated || recoveryPressure.waiting else { return false }
        if flags != 0 && !recoveryPressure.invalidated {
            markStreamLoss()
            rebuildCancellation?.cancel()
            initialPreview = nil
            if let recorder = diagnostics {
                var event = DiagnosticsEvent(category: "recovery_stream_loss")
                event.eventID = events.first { $0.uncertaintyFlags != 0 }?.eventID
                event.queueWaitMilliseconds = received.map { (now - $0) * 1000 }
                event.details = ["generation": String(streamGeneration), "uncertaintyFlags": String(flags),
                                 "bufferedEvents": String(recoveryEvents.count)]
                recorder.record(event, preserve: true)
            }
            recoveryEvents.removeAll()
        }
        recoveryPressure.invalidate(flags: flags, count: events.count, now: now)
        return true
    }

    /// Keep the recovery group entered, writes fenced and the old stream
    /// observing pressure until the next attempt. Only one timer is outstanding.
    private func deferRecoveryLocked(generation: UInt64) {
        let now = ProcessInfo.processInfo.systemUptime
        recoveryPressure.deferScan(now: now)
        let delay = recoveryPressure.remaining(at: now)
        var event = DiagnosticsEvent(category: "recovery_deferred")
        event.details = ["generation": String(generation), "delaySeconds": String(delay),
                         "uncertaintyFlags": String(recoveryPressure.lossFlags)]
        diagnostics?.record(event)
        scheduleRecoveryRetry(generation: generation, delay: delay)
    }

    private func scheduleRecoveryRetry(generation: UInt64, delay: TimeInterval) {
        queue.asyncAfter(deadline: .now() + delay) { [weak self] in
            guard let self, self.activeRecoveryGeneration == generation,
                  self.streamGeneration == generation, self.recoveryPressure.waiting else { return }
            let remaining = self.recoveryPressure.remaining(at: ProcessInfo.processInfo.systemUptime)
            if remaining > 0 {
                self.scheduleRecoveryRetry(generation: generation, delay: remaining)
                return
            }
            let context = ["uncertaintyFlags": String(self.recoveryPressure.lossFlags),
                           "supersededEvents": String(self.recoveryPressure.supersededEvents)]
            do {
                try self.beginRecoveryLocked(reason: "recovery-buffer-uncertainty", context: context)
            } catch {
                self.initialPreview = nil
                self.progressHandler = nil
                self.rebuildCancellation = nil
                self.activeRecoveryGeneration = nil
                self.recoveryPressure.completed()
                self.status.lastError = error.localizedDescription
            }
        }
    }

    private func bufferRecoveryEventsLocked(_ events: [FileSystemEvent], filteredThrough: UInt64 = 0) {
        if recoveryEvents.append(contentsOf: events, filteredThrough: filteredThrough) {
            recoveryNeedsRestart = recoveryNeedsRestart || recoveryEvents.containsUncertainty
            eventOverflowCount += 1
            guard let diagnostics else { return }
            var event = DiagnosticsEvent(category: "event_overflow")
            event.events = recoveryEvents.count
            event.eventID = recoveryEvents.latestEventID
            event.details = [
                "limit": String(EventJournal.defaultLimit),
                "incoming": String(events.count),
                "scope": "recovery",
                "generation": String(activeRecoveryGeneration ?? 0)
            ]
            diagnostics.record(event)
        }
    }

    private func requestRecoveryLocked(
        reason: String,
        buffering events: [FileSystemEvent] = [],
        filteredThrough: UInt64 = 0,
        context: [String: String] = [:]
    ) {
        recoveryReason = reason
        if activeRecoveryGeneration != nil {
            bufferRecoveryEventsLocked(events, filteredThrough: filteredThrough)
            recoveryRequested = true
            return
        }
        // Recovery will consume the journal. Draining a live overflow here would
        // re-enter processLocked with the same loss flag and start recovery twice.
        pendingEvents.append(contentsOf: events, filteredThrough: filteredThrough)
        if rebuildInProgress {
            recoveryRequested = true
            return
        }
        do {
            try beginRecoveryLocked(reason: reason, context: context)
        } catch {
            status.lastError = String(describing: error)
            status.isCaughtUp = false
            status.eventQueueCaughtUp = false
        }
    }

    private func beginRecoveryLocked(reason: String, context: [String: String] = [:]) throws {
        let now = ProcessInfo.processInfo.systemUptime
        let loss = reason == "event-uncertainty"
        var pressure = loss && watcher != nil && recoveryPressure.busy(at: now)
        if loss { markStreamLoss() }
        if !pressure {
            let scanCursor = eventClock()
            do {
                try startWatcherLocked(sinceWhen: UInt64(kFSEventStreamEventIdSinceNow))
                recoveryStartCursor = scanCursor
                recoveryPressure.beginScan()
            } catch {
                // A failed replacement leaves no callback to wake us. Keep
                // the retry timer alive even if the volume is now quiet.
                guard unverifiedLoss else { throw error }
                status.lastError = error.localizedDescription
                pressure = true
            }
        }
        let generation = streamGeneration
        activeRecoveryGeneration = generation
        let cancellation = ScanCancellation()
        rebuildCancellation = cancellation
        recoveryRequested = false
        recoveryNeedsRestart = false
        recoveryReason = reason
        recoveryEvents.removeAll()
        let pending = pendingEvents.drain()
        let buffered = (pending.events + Array(deferredEvents.values)).filter {
            $0.uncertaintyFlags == 0 && $0.flags & Self.historyDoneFlag == 0
        }
        deferredEvents.removeAll()
        deferredEventDates.removeAll()
        cancelDeferredWork()
        if !pressure { bufferRecoveryEventsLocked(buffered, filteredThrough: pending.filteredThrough) }
        workGeneration &+= 1
        deepWorkQueue.removeAll()
        deepWorkCancellation?.cancel()
        deepWorkInProgress = false
        deepWorkStarted = nil
        deepWorkKnownRecords = 0
        deepWorkCancellation = nil
        deepWorkJournal = nil
        deepWorkReadyAt = .distantPast
        deepWorkStartScheduled = false
        saveGeneration &+= 1
        saveGroup.wait()
        saveInProgress = false
        status.isCaughtUp = false
        status.eventQueueCaughtUp = false
        if pressure {
            resetHistoryTail()
            recoveryPressure.invalidate(flags: pending.events.reduce(UInt32(0)) { $0 | $1.uncertaintyFlags },
                                        count: pending.events.count, now: now)
            deferRecoveryLocked(generation: generation)
            return
        }
        let started = Date()
        let rootPath = store.rootPath
        let controller = UncheckedTransfer(self)
        var event = DiagnosticsEvent(category: "recovery_start")
        event.eventID = store.lastEventID
        event.details = ["generation": String(generation), "reason": reason].merging(context) { _, new in new }
        if loss {
            event.details["uncertaintyFlags"] = String(pending.events.reduce(UInt32(0)) { $0 | $1.uncertaintyFlags })
        }
        diagnostics?.record(event)
        let progressHandler = self.progressHandler
        let preview = store.recordCount == 0 && progressHandler != nil ? InitialPreview(root: rootPath) : nil
        initialPreview = preview
        preview?.store.beginReplaceAll()
        var recoveryScanner = reason == "initial" && store.recordCount == 0
            ? scanner : scanner.limitingWorkers(to: Self.backgroundScanWorkerLimit)
        recoveryScanner.scanFocus = preview?.focus
        recoveryScanner.cancellation = cancellation
        Task.detached(priority: .utility) {
            let controller = controller.value
            do {
                let replacement: IndexStore
                let progress: ScanProgress
                if let preview {
                    replacement = preview.store
                    progress = try recoveryScanner.scanIndexed(root: rootPath, onRoot: { metadata, estimatedRows in
                        preview.lock.withLock { replacement.appendInitialScanRoot(metadata, estimatedRows: estimatedRows) }
                    }) { batch, parent in
                        let (firstRow, notify) = preview.lock.withLock {
                            let firstRow = replacement.appendInitialIndexedBatch(batch, parent: parent)
                            let now = ProcessInfo.processInfo.systemUptime
                            guard now >= preview.nextNotification else { return (firstRow, false) }
                            preview.nextNotification = now + 0.3
                            return (firstRow, true)
                        }
                        if notify { progressHandler?() }
                        return firstRow
                    }
                    preview.lock.withLock { replacement.finishReplaceAll() }
                } else {
                    (replacement, progress) = try recoveryScanner.buildReplacementIndex(root: rootPath)
                }
                guard !cancellation.isCancelled else { throw ScanError.cancelled }
                let comparison = preview == nil
                    ? controller.compareReplacement(replacement, cancellation: cancellation) : nil
                guard !cancellation.isCancelled else { throw ScanError.cancelled }
                let replacementTransfer = UncheckedTransfer(replacement)
                controller.queue.async {
                    controller.finishRecovery(
                        replacement: replacementTransfer.value,
                        comparison: comparison,
                        progress: progress,
                        generation: generation,
                        started: started
                    )
                }
            } catch {
                controller.queue.async {
                    controller.failRecovery(error: error, generation: generation)
                }
            }
        }
    }

    private func finishRecovery(replacement: IndexStore, comparison: IndexStore.ReplacementComparison?,
                                progress: ScanProgress, generation: UInt64, started: Date) {
        guard activeRecoveryGeneration == generation, streamGeneration == generation else { return }
        if recoveryPressure.invalidated {
            deferRecoveryLocked(generation: generation)
            return
        }
        initialPreview = nil
        progressHandler = nil
        let issues = scanner.retainingScanIssues(progress.issues, in: replacement)
        for issue in issues where issue.code != ENOENT && issue.code != ENOTDIR {
            replacement.preserveSubtree(from: store, at: issue.path)
        }
        if store.recordCount == 0 { store.activity?.establishBaseline() }
        let previousCalibrationDate = store.lastCalibrationDate
        let peakScanDirectoryPaths = replacement.peakScanDirectoryPaths
        let recoveryBatch = store.beginActivityBatch(source: .recovery)
        store.takeContents(from: replacement, discardingSource: true, comparison: comparison)
        if !issues.isEmpty {
            store.setLastCalibrationDate(previousCalibrationDate)
        }
        status.lastCalibrationDate = store.lastCalibrationDate
        status.lastRebuildDurationMilliseconds = Date().timeIntervalSince(started) * 1000
        status.lastRebuildDirectoryCount = progress.directoriesVisited
        status.recoveryCount += 1
        store.recordScanCoverage(excludedPaths: scanner.excludedPaths, issues: issues, since: recoveryStartCursor)
        store.finishActivityBatch(recoveryBatch)
        publishCoverage()
        status.lastError = nil

        let buffered = recoveryEvents.drain()
        let replayLoss = buffered.events.reduce(UInt32(0)) { $0 | $1.uncertaintyFlags }
        status.eventQueueCaughtUp = !awaitingHistory
        processLocked(buffered.events, filteredThrough: buffered.filteredThrough,
                      allowDeferral: false, allowFullRebuild: false, isRecoveryReplay: true)
        let restart = recoveryNeedsRestart || recoveryRequested
        recoveryNeedsRestart = false
        recoveryRequested = false
        activeRecoveryGeneration = nil
        rebuildCancellation = nil
        if !restart {
            recoveryPressure.completed()
            unverifiedLoss = false
            status.eventQueueCaughtUp = status.eventQueueCaughtUp && pendingEvents.isEmpty && deferredEvents.isEmpty && deepWorkQueue.isEmpty && !deepWorkInProgress
            status.isCaughtUp = !status.hasIncompleteSubtrees && status.eventQueueCaughtUp
        }
        if status.eventQueueCaughtUp && !restart { store.activity?.caughtUp() }
        var event = DiagnosticsEvent(category: "initial_scan")
        event.records = store.recordCount
        event.directories = progress.directoriesVisited
        event.eventID = store.lastEventID
        event.durationMilliseconds = status.lastRebuildDurationMilliseconds
        event.issueCount = progress.issues.count
        event.allocatedBytes = store.totals(at: store.rootPath)?.allocatedSize
        event.details = [
            "generation": String(generation),
            "reason": recoveryReason,
            "bufferedEvents": String(buffered.events.count),
            "peakScanDirectoryPaths": String(peakScanDirectoryPaths),
            "restartRequired": String(restart)
        ]
        addEventCounts(to: &event)
        diagnostics?.record(event)
        scheduleSaveLocked()
        if restart {
            do {
                let context = replayLoss == 0 ? [:] : ["uncertaintyFlags": String(replayLoss)]
                try beginRecoveryLocked(reason: "recovery-buffer-uncertainty", context: context)
            } catch {
                status.lastError = String(describing: error)
            }
        } else if !pendingEvents.isEmpty, !processingScheduled {
            processingScheduled = true
            queue.async { self.processPendingLocked() }
        }
    }

    private func failRecovery(error: Error, generation: UInt64) {
        guard activeRecoveryGeneration == generation, streamGeneration == generation else { return }
        if recoveryPressure.invalidated || unverifiedLoss {
            if !recoveryPressure.invalidated { status.lastError = error.localizedDescription }
            initialPreview = nil
            recoveryEvents.removeAll()
            deferRecoveryLocked(generation: generation)
            return
        }
        initialPreview = nil
        progressHandler = nil
        activeRecoveryGeneration = nil
        rebuildCancellation = nil
        recordFailure(error, under: store.rootPath)
        recoveryNeedsRestart = false
        recoveryRequested = false
        let buffered = recoveryEvents.drain()
        bufferPendingEventsLocked(buffered.events, filteredThrough: buffered.filteredThrough)
        status.lastError = error.localizedDescription
        status.isCaughtUp = false
        status.eventQueueCaughtUp = false
        if !pendingEvents.isEmpty, !processingScheduled {
            processingScheduled = true
            queue.async { self.processPendingLocked() }
        }
    }

    private func waitForRecovery() {
        while queue.sync(execute: { activeRecoveryGeneration != nil }) {
            recoveryFinished.wait()
        }
    }

    private func publishCoverage() {
        status.coverageRevision &+= 1
        let retry = store.coverage.retryPaths
        status.issues = retry.prefix(32).map { ScanIssue(path: $0.key, code: $0.value) }
        status.hasIncompleteSubtrees = !retry.isEmpty
        permissionRetries = permissionRetries.filter { store.accessDenied(at: $0.key) }
        status.totalIssueCount = retry.count
        status.issueCounts = retry.values.reduce(into: [:]) { $0[$1, default: 0] += 1 }
        if let issue = latestCoverageFailure?.issue, retry[issue.path] != issue.code {
            latestCoverageFailure = nil
        }
        scanCoverageFailure = retry.lazy.compactMap { path, code -> (ScanIssue, String)? in
            let issue = ScanIssue(path: path, code: code)
            return self.scanErrorMessage(for: issue).map { (issue, $0) }
        }.first
    }

    private func clearIssuesForRemovals(_ paths: [String]) {
        guard !paths.isEmpty, !store.coverage.retryPaths.isEmpty else { return }
        let deleted = Set(paths)
        let cleared = store.coverage.retryPaths.keys.filter { ReconciliationPlanner.covers($0, roots: deleted) }
        guard !cleared.isEmpty else { return }
        var remaining = store.coverage.retryPaths
        for path in cleared { remaining.removeValue(forKey: path) }
        store.coverage.retryPaths = remaining
        publishCoverage()
    }

    private func replaceIssues(under path: String, with issues: [ScanIssue] = []) {
        guard !store.coverage.retryPaths.isEmpty || !issues.isEmpty else { return }
        var remaining = store.coverage.retryPaths.filter { !PathRules.contains($0.key, under: path) }
        for issue in issues { remaining[issue.path] = issue.code }
        if remaining != store.coverage.retryPaths {
            store.coverage.retryPaths = remaining
            publishCoverage()
        }
    }

    private func scanErrorMessage(for issue: ScanIssue) -> String? {
        if issue.code == EACCES || issue.code == EPERM {
            guard issue.path == store.rootPath else { return nil }
            return "无权读取监控位置 \(issue.path)（\(issue.code)）"
        }
        return "扫描失败 \(issue.path)（\(String(cString: strerror(issue.code)))，\(issue.code)）"
    }

    private func recordFailure(_ error: Error, under path: String) {
        if case let ScanError.posix(_, failedPath, code) = error {
            let issue = ScanIssue(path: path, code: code)
            recordIssue(issue)
            let scanIssue = ScanIssue(path: failedPath, code: code)
            if let message = scanErrorMessage(for: scanIssue) {
                latestCoverageFailure = (issue, message, scanIssue)
            }
        } else {
            let issue = ScanIssue(path: path, code: EIO)
            recordIssue(issue)
            latestCoverageFailure = (issue, error.localizedDescription, nil)
        }
    }

    private func isCoverageDenial(_ error: Error, under path: String) -> Bool {
        guard path != store.rootPath, case let ScanError.posix(_, failedPath, code) = error,
              failedPath != store.rootPath else { return false }
        return code == EACCES || code == EPERM
    }

    /// A tracked outcome belongs to the observation waiting for its work.
    /// Keep inaccessible descendants distinct from event-processing errors.
    private func recordMinuteFailure(_ error: Error, under path: String, stage: String,
                                     source: ActivitySource?, cursor: UInt64?, tracked: Bool) {
        let observation = tracked ? minuteWork : nil
        let coverageDenial = isCoverageDenial(error, under: path)
        if coverageDenial {
            if let observation { observation.coverageDenials += 1 }
            else { minuteCoverageDenials += 1 }
        } else if let observation { observation.failures += 1 }
        else { minuteFailures += 1 }

        guard let diagnostics, diagnostics.isEnabled else { return }
        var event = DiagnosticsEvent(category: "minute_processing_failure")
        event.eventID = cursor
        event.details = ["stage": stage, "scopeID": String(path.hashValue),
                         "source": source?.rawValue ?? "unknown",
                         "ownership": observation == nil ? "next" : "active",
                         "outcome": coverageDenial ? "coverageDenied" : "processingFailed"]
        if let observation { event.details["boundaryEventID"] = String(observation.target) }
        if case let ScanError.posix(operation, _, code) = error {
            event.details["operation"] = operation
            event.details["errno"] = String(code)
        } else if case ScanError.cancelled = error {
            event.details["reason"] = "cancelled"
        } else {
            event.details["reason"] = String(describing: type(of: error))
        }
        diagnostics.record(event, preserve: !coverageDenial)
    }

    private func recordIssue(_ issue: ScanIssue) {
        guard store.coverage.retryPaths[issue.path] != issue.code else { return }
        store.coverage.retryPaths[issue.path] = issue.code
        publishCoverage()
    }

    private func finishObservedBatch(_ owner: Bool) {
        store.finishActivityBatch(owner)
        if owner, status.eventQueueCaughtUp, !awaitingHistory, !deepWorkInProgress, deepWorkQueue.isEmpty,
           deferredEvents.isEmpty, pendingEvents.isEmpty {
            store.activity?.caughtUp()
            verifyStartupReplayIfReady()
        }
    }

    private func verifyStartupReplayIfReady() {
        guard startupReplayCanBridge, !awaitingHistory, historyTailCursor == nil,
              status.eventQueueCaughtUp, !hasUnsettledEventWork,
              store.lastEventID > 0,
              store.lastEventID >= (startupHistory?.requiredEventID ?? 0) else { return }
        startupReplayCanBridge = false
        if store.activity?.verifyRestartReplay() == true {
            var event = DiagnosticsEvent(category: "history_replay_bridge")
            event.eventID = store.lastEventID
            diagnostics?.record(event)
        }
    }

    @discardableResult
    private func finishEventCursorLocked(through received: UInt64, processingFailed: Bool = false) -> Bool {
        if processingFailed { startupReplayCanBridge = false }
        let hasFollowup = deepWorkInProgress || !deepWorkQueue.isEmpty || !deferredEvents.isEmpty || !pendingEvents.isEmpty
        if received > 0, !awaitingHistory, !processingFailed, !hasFollowup {
            store.setLastEventID(latestReceivedEventID)
            status.eventQueueCaughtUp = true
            status.isCaughtUp = !status.hasIncompleteSubtrees
            return true
        }
        if processingFailed || hasFollowup {
            status.isCaughtUp = false
            status.eventQueueCaughtUp = false
        }
        return false
    }

    private func processLocked(
        _ events: [FileSystemEvent],
        filteredThrough: UInt64 = 0,
        earlierSliceFailed: Bool = false,
        allowDeferral: Bool = true,
        allowFullRebuild: Bool = true,
        isRecoveryReplay: Bool = false,
        comparedDirectoryListing: Bool = false,
        preparedListings: [String: PreparedListing] = [:],
        trackedDeferredPaths: Set<String> = [],
        fromTrackedScan: Bool = false
    ) {
        latestReceivedEventID = max(latestReceivedEventID, filteredThrough)
        guard !events.isEmpty else {
            if filteredThrough > 0, finishEventCursorLocked(through: filteredThrough, processingFailed: earlierSliceFailed) {
                store.activity?.caughtUp()
                verifyStartupReplayIfReady()
                scheduleSaveLocked()
            }
            return
        }
        let repairingCoverage = events.contains { event in
            store.coverage.retryPaths[event.path] != nil
        }
        let replay = awaitingHistory || events.contains { $0.eventID != 0 && $0.eventID <= activityResumeFence }
        let source: ActivitySource = repairingCoverage ? .coverage : (isRecoveryReplay ? .recovery : (replay ? .replay : .live))
        let recorder = diagnostics
        let allocatedBefore = recorder.flatMap { _ in store.totals(at: store.rootPath)?.allocatedSize }
        let ownsBatch = store.beginActivityBatch(source: source)
        defer { finishObservedBatch(ownsBatch) }
        if deepWorkInProgress {
            deepWorkJournal?.append(contentsOf: events)
            if let activePath = deepWorkQueue.first {
                let invalidating = UInt32(kFSEventStreamEventFlagItemRemoved | kFSEventStreamEventFlagItemRenamed)
                for event in events where event.flags & invalidating != 0 {
                    if PathRules.contains(activePath, under: event.path) {
                        deepWorkCancellation?.cancel()
                        break
                    }
                }
            }
        }
        // Only emit phase costs for slow or large batches. No paths or names.
        func mark() -> UInt64 { recorder == nil ? 0 : DispatchTime.now().uptimeNanoseconds }
        let cpuStart = recorder == nil ? 0 : clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID)
        let batchStart = mark()
        let started = Date()
        if started.timeIntervalSince(lastDirectoryWorkPrune) >= 1 {
            recentDirectoryWork = recentDirectoryWork.filter { started.timeIntervalSince($0.value) < 1 }
            lastDirectoryWorkPrune = started
        }
        var maximumEventID = filteredThrough
        var deepPaths = Set<String>()
        var delayableDeepPaths = Set<String>()
        var shallowPaths = Set<String>()
        var directMetadata: [String: FileMetadata?] = [:]
        var processingFailed = earlierSliceFailed
        func belongsToMinute(_ event: FileSystemEvent) -> Bool {
            guard let work = minuteWork else { return false }
            return fromTrackedScan || trackedDeferredPaths.contains(event.path) ||
                (event.firstEventID != 0 && event.firstEventID <= work.target)
        }
        let trackedPaths = minuteWork == nil ? [] : Set(events.lazy.filter(belongsToMinute).map(\.path))
        var trackedAncestors = Set<String>()
        for path in trackedPaths {
            var parent = PathRules.parentOfNormalizedPath(path)
            while let key = parent, trackedAncestors.insert(key).inserted, key != store.rootPath {
                parent = PathRules.parentOfNormalizedPath(key)
            }
        }
        func trackedScope(_ path: String) -> Bool {
            guard !trackedPaths.isEmpty else { return false }
            if trackedAncestors.contains(path) { return true }
            var candidate: String? = path
            while let key = candidate {
                if trackedPaths.contains(key) { return true }
                candidate = key == store.rootPath ? nil : PathRules.parentOfNormalizedPath(key)
            }
            return false
        }

        typealias Failure = (error: Error, path: String, stage: String, tracked: Bool)
        var firstFailure: Failure?
        var firstDenial: Failure?
        func noteFailure(_ error: Error, path: String, stage: String, tracked: Bool) {
            recordFailure(error, under: path)
            let failure = (error, path, stage, tracked)
            if isCoverageDenial(error, under: path) {
                if firstDenial == nil || (tracked && firstDenial?.tracked == false) { firstDenial = failure }
            } else {
                processingFailed = true
                if firstFailure == nil || (tracked && firstFailure?.tracked == false) { firstFailure = failure }
            }
        }
        defer {
            for failure in [firstFailure, firstDenial].compactMap({ $0 }) {
                recordMinuteFailure(failure.error, under: failure.path, stage: failure.stage,
                                    source: source, cursor: maximumEventID, tracked: failure.tracked)
            }
        }
        var uncertaintyFlags: UInt32 = 0
        var plannedDeepRootCount = 0
        var estimatedDeepRecordCount = 0
        var plannedDirectPathCount = 0

        // The planning pass does not install rows. Share successful ancestor
        // lookups among siblings only until this batch starts mutating the store.
        var knownDirectories = Set<String>()
        eventLoop: for event in events {
            maximumEventID = max(maximumEventID, event.eventID)
            latestReceivedEventID = max(latestReceivedEventID, event.eventID)
            if event.uncertaintyFlags != 0 {
                uncertaintyFlags |= event.uncertaintyFlags
                continue
            }
            if event.flags & Self.historyDoneFlag != 0 {
                awaitingHistory = false
                status.isCaughtUp = !status.hasIncompleteSubtrees
                status.eventQueueCaughtUp = true
                hasEscalatedCatchupWork = false
                continue
            }
            let path = event.path
            if !store.cleanDeferredDirectories.isEmpty {
                // A repeated hint can cover a silent sibling even when it
                // produces no store mutation. A replaced ancestor covers its subtree.
                let subtreeFlags = UInt32(kFSEventStreamEventFlagItemRemoved | kFSEventStreamEventFlagItemRenamed
                    | kFSEventStreamEventFlagItemCreated | kFSEventStreamEventFlagMustScanSubDirs)
                store.noteDeferredDirectoryChange(at: path, includingDescendants: event.flags & subtreeFlags != 0)
            }
            // A descendant may be the only event for a newly moved directory tree.
            // Start at the first missing component so that the replacement can attach.
            var missingAncestors: [String] = []
            var child = path
            while child != store.rootPath, let parent = PathRules.parentOfNormalizedPath(child), parent != store.rootPath,
                  PathRules.contains(parent, under: store.rootPath), !knownDirectories.contains(parent) {
                if store.kind(at: parent) == .directory {
                    if events.count > 1 { knownDirectories.insert(parent) }
                    break
                }
                missingAncestors.append(parent)
                child = parent
            }
            if let highest = missingAncestors.last {
                do {
                    for ancestor in missingAncestors.reversed() {
                        let metadata = try scanner.metadata(atNormalizedPath: ancestor)
                        directMetadata[ancestor] = .some(metadata)
                        guard let metadata, metadata.kind == .directory,
                              scanner.canDescend(into: metadata, from: store.rootPath) else { continue eventLoop }
                        deepPaths.insert(highest)
                    }
                } catch {
                    noteFailure(error, path: highest, stage: "ancestor_metadata", tracked: belongsToMinute(event))
                    continue
                }
            }
            if event.flags & UInt32(kFSEventStreamEventFlagMustScanSubDirs) != 0 {
                do {
                    let metadata = try scanner.metadata(atNormalizedPath: path)
                    directMetadata[path] = .some(metadata)
                    if metadata?.kind == .directory {
                        deepPaths.insert(path)
                    }
                } catch {
                    noteFailure(error, path: path, stage: "deep_root_metadata", tracked: belongsToMinute(event))
                }
                continue
            }
            let structural = UInt32(kFSEventStreamEventFlagItemCreated | kFSEventStreamEventFlagItemRemoved | kFSEventStreamEventFlagItemRenamed)
            if allowDeferral, event.flags & structural == 0,
               let parent = PathRules.parentOfNormalizedPath(path),
               let last = recentDirectoryWork[parent],
               Date().timeIntervalSince(last) < 1 {
                deferEventLocked(event, at: path, tracked: belongsToMinute(event))
                scheduleDeferredEvents()
                continue
            }
            do {
                let metadata = try scanner.metadata(atNormalizedPath: path)
                directMetadata[path] = .some(metadata)
                // A file-event batch can report only some of the children changed by
                // a rename/delete burst. Re-read the affected custom directory once
                // after the burst so unreported siblings cannot stay in its results.
                if !comparedDirectoryListing, store.rootPath != "/", path != store.rootPath, event.flags & structural != 0,
                   event.flags & UInt32(kFSEventStreamEventFlagItemIsDir) == 0,
                   (metadata?.kind ?? store.kind(at: path)) != .directory,
                   let parent = PathRules.parentOfNormalizedPath(path) {
                    if allowDeferral {
                        if deferredEvents[parent] == nil {
                            deferEventLocked(FileSystemEvent(path: parent, flags: 0, eventID: event.eventID,
                                                             firstEventID: event.firstEventID), at: parent,
                                             tracked: belongsToMinute(event))
                        } else if belongsToMinute(event) {
                            minuteWork?.deferredPaths.insert(parent)
                        }
                        scheduleDeferredEvents()
                    } else {
                        shallowPaths.insert(parent)
                    }
                }
                if let metadata, metadata.kind == .directory {
                    let isNew = store.identity(atPath: path) != metadata.identity
                    if store.coverage.retryPaths[path] != nil {
                        deepPaths.insert(path)
                    } else if isNew {
                        deepPaths.insert(path)
                        delayableDeepPaths.insert(path)
                    } else if allowDeferral, let last = recentDirectoryWork[path], Date().timeIntervalSince(last) < 1 {
                        directMetadata.removeValue(forKey: path)
                        deferEventLocked(event, at: path, tracked: belongsToMinute(event))
                        scheduleDeferredEvents()
                    } else {
                        shallowPaths.insert(path)
                    }
                }
            } catch {
                noteFailure(error, path: path, stage: "event_metadata", tracked: belongsToMinute(event))
            }
        }

        if uncertaintyFlags != 0 {
            if isRecoveryReplay {
                recoveryNeedsRestart = true
            } else {
                requestRecoveryLocked(reason: "event-uncertainty", buffering: events, filteredThrough: filteredThrough,
                                      context: ["uncertaintyFlags": String(uncertaintyFlags)])
            }
            return
        }
        plannedDirectPathCount = directMetadata.count
        if !deepPaths.isEmpty {
            if deepPaths.count > 1 {
                let roots = deepPaths
                deepPaths = roots.filter { path in
                    guard let parent = PathRules.parentOfNormalizedPath(path) else { return true }
                    return !ReconciliationPlanner.covers(parent, roots: roots)
                }
            }
            plannedDeepRootCount = deepPaths.count
            estimatedDeepRecordCount = deepPaths.reduce(0) { result, path in
                let totals = store.totals(at: path)
                return result + Int(totals?.fileCount ?? 0) + Int(totals?.directoryCount ?? 0)
            }
        }
        if allowFullRebuild, !deepWorkInProgress, deepWorkQueue.isEmpty, ReconciliationPlanner.shouldRebuildAll(
            recordCount: store.recordCount,
            directPathCount: hasEscalatedCatchupWork ? 0 : plannedDirectPathCount,
            deepRootCount: plannedDeepRootCount,
            estimatedDeepRecords: estimatedDeepRecordCount
        ) {
            hasEscalatedCatchupWork = true
            requestRecoveryLocked(
                reason: "reconciliation-escalation",
                buffering: events,
                filteredThrough: filteredThrough,
                context: [
                    "plannedDirectPaths": String(plannedDirectPathCount),
                    "plannedDeepRoots": String(plannedDeepRootCount),
                    "estimatedDeepRecords": String(estimatedDeepRecordCount),
                    "recordCount": String(store.recordCount)
                ]
            )
            return
        }
        var parentPaths = Set<String>()
        var removedPaths: [String] = []
        // Install reported descendants even when their larger background scope
        // is waiting or has inaccessible siblings. Parents must attach first.
        let ordered = directMetadata.map { (path: $0.key, metadata: $0.value, length: $0.key.utf8.count) }
            .sorted { $0.length < $1.length }
        let preloadStart = mark()
        let previous = store.prepareUpdates(ordered) { $0.metadata }
        let applyStart = mark()
        let installedAt = Date()
        var siblings: IndexStore.EventParent?
        for (path, metadata, _) in ordered {
            let parent = PathRules.parentOfNormalizedPath(path)
            if let parent {
                parentPaths.insert(parent)
                recentDirectoryWork[parent] = installedAt
            }
            if let metadata {
                if !store.applyEvent(metadata, parentPath: parent, siblings: &siblings, previous: previous) {
                    deepPaths.insert(parent ?? store.rootPath)
                } else if metadata.kind != .directory, store.coverage.retryPaths[path] != nil {
                    replaceIssues(under: path)
                }
            } else {
                removedPaths.append(path)
            }
        }
        if recentDirectoryWork.count > 4_096 {
            let oldest = recentDirectoryWork.sorted { $0.value < $1.value }.prefix(recentDirectoryWork.count - 4_096)
            for (path, _) in oldest {
                recentDirectoryWork.removeValue(forKey: path)
            }
        }
        let removalStart = mark()
        store.removeBatch(removedPaths)
        clearIssuesForRemovals(removedPaths)
        let parentStart = mark()
        if deepPaths.isEmpty { store.prepareParentComparisons(parentPaths) }
        for path in parentPaths where !ReconciliationPlanner.covers(path, roots: deepPaths) {
            if let metadata = try? scanner.metadata(atNormalizedPath: path) {
                _ = store.apply(metadata)
            }
        }

        if store.activity != nil, source != .live {
            for path in deepPaths { activityDeepSources[path] = source }
        }
        let enqueueStart = mark()
        enqueueDeepWorkLocked(deepPaths, delayable: delayableDeepPaths, tracked: Set(deepPaths.filter(trackedScope)))
        scheduleDeepWork()
        let shallowStart = mark()
        for path in shallowPaths where !ReconciliationPlanner.covers(path, roots: deepPaths) {
            do {
                try reconcileLocked(path: path, deep: false, prepared: preparedListings[path])
                recentDirectoryWork[path] = Date()
            } catch {
                noteFailure(error, path: path, stage: "shallow_reconcile", tracked: trackedScope(path))
            }
        }
        scheduleDeepWork()
        if processingFailed && pendingEvents.slicingRemovals { pendingEvents.earlierSliceFailed = true }
        finishEventCursorLocked(through: maximumEventID, processingFailed: processingFailed)
        if let recorder {
            updateQueueMetricsLocked()
            var event = DiagnosticsEvent(category: "events")
            event.events = events.count
            event.eventID = store.lastEventID
            event.revision = store.revision
            event.records = store.recordCount
            let end = mark()
            let elapsed = Double(end - batchStart) / 1e6
            event.durationMilliseconds = elapsed
            event.issueCount = status.totalIssueCount
            event.allocatedBytes = store.totals(at: store.rootPath)?.allocatedSize
            event.details = [
                "receivedThroughEventID": String(maximumEventID),
                "source": source.rawValue,
                "deepPaths": String(deepPaths.count),
                "shallowPaths": String(shallowPaths.count),
                "caughtUp": String(status.isCaughtUp),
                "failed": String(processingFailed),
                "fullRebuild": "false",
                "plannedDeepRoots": String(plannedDeepRootCount),
                "estimatedDeepRecords": String(estimatedDeepRecordCount),
                "plannedDirectPaths": String(plannedDirectPathCount),
                "catchupEscalated": String(hasEscalatedCatchupWork),
                "eventQueueCaughtUp": String(status.eventQueueCaughtUp),
                "hasIncompleteSubtrees": String(status.hasIncompleteSubtrees),
                "recoveryReplay": String(isRecoveryReplay),
                "pendingEvents": String(status.pendingEventCount),
                "recoveryEvents": String(status.recoveryEventCount),
                "deferredEvents": String(status.deferredEventCount),
                "deepQueue": String(status.queuedDeepScanCount),
                "oldestEventMilliseconds": String(status.oldestEventAgeMilliseconds)
            ]
            if let before = allocatedBefore, let after = event.allocatedBytes {
                event.details["allocatedDeltaBytes"] = String(after - before)
            }
            if elapsed >= 50 || events.count >= 256 {
                func ms(_ a: UInt64, _ b: UInt64) -> String { String(Double(b - a) / 1e6) }
                event.details["threadCPUMilliseconds"] = ms(cpuStart, clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID))
                event.details["planMilliseconds"] = ms(batchStart, preloadStart)
                event.details["preloadMilliseconds"] = ms(preloadStart, applyStart)
                event.details["applyMilliseconds"] = ms(applyStart, removalStart)
                event.details["removalMilliseconds"] = ms(removalStart, parentStart)
                event.details["parentMilliseconds"] = ms(parentStart, enqueueStart)
                event.details["enqueueDeepMilliseconds"] = ms(enqueueStart, shallowStart)
                event.details["shallowMilliseconds"] = ms(shallowStart, end)
            }
            addEventCounts(to: &event)
            recorder.record(event)
        }
        scheduleSaveLocked()
    }

    private func deferEventLocked(_ event: FileSystemEvent, at path: String, tracked: Bool) {
        if tracked { minuteWork?.deferredPaths.insert(path) }
        if let previous = deferredEvents[path] {
            deferredEvents[path] = FileSystemEvent(path: path, flags: previous.flags | event.flags,
                                                   eventID: max(previous.eventID, event.eventID),
                                                   firstEventID: min(previous.firstEventID, event.firstEventID))
        } else {
            deferredEventDates[path] = Date()
            deferredEvents[path] = event
        }
    }

    private func cancelDeferredWork() {
        deferredWork?.cancel()
        deferredWork = nil
        store.trackDeferredDirectories([])
    }

    private func scheduleDeferredEvents() {
        guard deferredWork == nil, !deferredEvents.isEmpty else { return }
        let ticket = ScanCancellation()
        deferredWork = ticket
        queue.asyncAfter(deadline: .now() + 1) {
            guard self.deferredWork === ticket else { return }
            self.prepareDeferredListings(ticket)
        }
    }

    private func hasNestedDeferredInput(at path: String) -> Bool {
        deferredEvents.keys.contains {
            $0 != path && (PathRules.contains($0, under: path) || PathRules.contains(path, under: $0))
        }
    }

    private func prepareDeferredListings(_ ticket: ScanCancellation, keeping: [String: PreparedListing] = [:],
                                         mayRetry: Bool = true) {
        if rebuildInProgress {
            cancelDeferredWork()
            scheduleDeferredEvents()
            return
        }
        guard deferredEvents.count <= 64 else { drainDeferredEvents(); return }
        // Limit the number of retained records. The subtree total is a cheap
        // upper bound on direct children. Small directories keep the inline path.
        let limit = 2 * Self.maximumBrowsedDirectoryEntries
        var remaining = limit
        var directories: [FileMetadata] = []
        for (path, event) in deferredEvents {
            guard event.path == path, let totals = store.totals(at: path) else { continue }
            let estimate = totals.fileCount + totals.directoryCount
            guard estimate >= 4096, estimate <= remaining,
                  !scanner.isExcluded(path), hasBrowsableAncestors(path),
                  let info = try? scanner.metadata(at: path), info.kind == .directory,
                  info.identity == store.identity(atPath: path),
                  scanner.canDescend(into: info, from: store.rootPath) else { continue }
            // Nested inputs can update a listed child inside this same batch.
            guard !hasNestedDeferredInput(at: path) else { continue }
            // An active rename burst can invalidate both speculative reads.
            // Reconcile that directory once at drain, still preparing quiet siblings.
            if keeping[path] == nil, let watcher = browsedDirectory,
               watcher.path == path, watcher.isReceivingBurst {
                diagnostics?.record(DiagnosticsEvent(category: "deferred_listing_busy"))
                continue
            }
            directories.append(info)
            remaining -= Int(estimate)
        }
        guard !directories.isEmpty else { drainDeferredEvents(); return }
        let paths = Set(directories.map(\.path))
        let retained = keeping.filter { paths.contains($0.key) }
        let targets = directories.filter { retained[$0.path] == nil }
        store.trackDeferredDirectories(paths)
        let scanner = scanner, diagnostics = diagnostics
        deferredReadQueue.async { [weak self] in
            var listings = retained
            var capacity = limit - retained.values.reduce(0) { $0 + $1.records.count }
            for directory in targets {
                guard !ticket.isCancelled else { return }
                let started = diagnostics.map { _ in ProcessInfo.processInfo.systemUptime }
                guard let records = try? scanner.prefetchDirectory(directory, limit: capacity, cancellation: ticket) else { continue }
                listings[directory.path] = PreparedListing(directory: directory, records: records)
                capacity -= records.count
                if let started { diagnostics?.recordStage("deferred_listing_read", since: started) }
            }
            let ready = listings
            self?.queue.async { [weak self] in
                guard let self, self.deferredWork === ticket else { return }
                // Deferred entries stay pending (including the cursor fence)
                // until the original batch can be applied on the index queue.
                if self.rebuildInProgress {
                    self.cancelDeferredWork()
                    self.scheduleDeferredEvents()
                    return
                }
                guard self.deferredEvents.count <= 64 else { self.drainDeferredEvents(); return }
                let valid = ready.filter { path, listing in
                    guard self.store.cleanDeferredDirectories.contains(path), !self.hasNestedDeferredInput(at: path),
                          let current = try? scanner.metadata(at: path) else { return false }
                    return current.isSemanticallyEqual(to: listing.directory)
                }
                if valid.count < ready.count, mayRetry {
                    // Keep unaffected siblings. Bound retries so continuous
                    // changes cannot postpone the event cursor indefinitely.
                    self.diagnostics?.record(DiagnosticsEvent(category: "deferred_listing_retry"))
                    self.prepareDeferredListings(ticket, keeping: valid, mayRetry: false)
                } else {
                    self.drainDeferredEvents(prepared: valid)
                }
            }
        }
    }

    private func drainDeferredEvents(prepared: [String: PreparedListing] = [:]) {
        let tracked = minuteWork?.deferredPaths ?? []
        minuteWork?.deferredPaths.removeAll()
        let events = Array(deferredEvents.values)
        store.trackDeferredDirectories([])
        deferredWork = nil
        deferredEvents.removeAll()
        deferredEventDates.removeAll()
        let started = diagnostics.map { _ in ProcessInfo.processInfo.systemUptime }
        processLocked(events, allowDeferral: false, preparedListings: prepared, trackedDeferredPaths: tracked)
        if let started { diagnostics?.recordStage("deferred_batch", since: started) }
    }

    private func deferPermissionRetry(_ path: String, directory: FileMetadata?) -> Bool {
        guard var retry = permissionRetries[path], store.accessDenied(at: path),
              directory?.identity == retry.identity, DispatchTime.now() < retry.ready else { return false }
        activityDeepSources[path] = nil
        if !retry.scheduled {
            retry.scheduled = true
            permissionRetries[path] = retry
            let generation = workGeneration
            let deadline = retry.ready
            queue.asyncAfter(deadline: deadline) { [weak self] in
                guard let self, permissionRetries[path]?.ready == deadline else { return }
                permissionRetries[path] = nil
                guard generation == workGeneration, status.isWatching, store.accessDenied(at: path) else { return }
                if store.activity != nil { activityDeepSources[path] = .coverage }
                enqueueDeepWorkLocked(path)
                scheduleDeepWork()
            }
        }
        return true
    }

    private func enqueueDeepWorkLocked(_ path: String) {
        enqueueDeepWorkLocked([path], delayable: [])
    }

    private func enqueueDeepWorkLocked(_ paths: Set<String>, delayable: Set<String>, tracked: Set<String> = []) {
        guard !paths.isEmpty else { return }
        let queued = Set(deepWorkQueue)
        minuteWork?.includeExisting(tracked, queued: queued)
        var additions = Set<String>()
        // Applying metadata can add new ancestors after the first planning pass.
        let ordered = paths.map { (path: $0, length: $0.count) }.sorted { $0.length < $1.length }
        for (path, _) in ordered {
            guard !ReconciliationPlanner.covers(path, roots: queued),
                  !ReconciliationPlanner.covers(path, roots: additions) else { continue }
            let directory = try? scanner.metadata(at: path)
            if let directory, directory.kind == .directory,
               !scanner.canDescend(into: directory, from: store.rootPath) { continue }
            if deferPermissionRetry(path, directory: directory) { continue }
            additions.insert(path)
        }
        guard !additions.isEmpty else { return }
        if !additions.isSubset(of: delayable) {
            deepWorkReadyAt = .distantPast
        } else if !deepWorkInProgress, deepWorkReadyAt == .distantPast {
            deepWorkReadyAt = Date().addingTimeInterval(0.2)
        }
        let activeCount = deepWorkInProgress ? 1 : 0
        if deepWorkInProgress, let activePath = deepWorkQueue.first,
           ReconciliationPlanner.covers(activePath, roots: additions) {
            deepWorkCancellation?.cancel()
        }
        let active = deepWorkQueue.prefix(activeCount)
        let waiting = deepWorkQueue.dropFirst(activeCount).filter { !ReconciliationPlanner.covers($0, roots: additions) }
        if let work = minuteWork {
            work.enqueue(additions, active: deepWorkInProgress ? deepWorkQueue.first : nil, tracked: tracked)
        }
        deepWorkQueue = Array(active) + waiting
        for (path, _) in ordered where additions.contains(path) { deepWorkQueue.append(path) }
    }

    private func scheduleDeepWork() {
        guard !deepWorkInProgress, let path = deepWorkQueue.first else { return }
        let delay = deepWorkReadyAt.timeIntervalSinceNow
        if delay > 0 {
            guard !deepWorkStartScheduled else { return }
            deepWorkStartScheduled = true
            let generation = workGeneration
            queue.asyncAfter(deadline: .now() + delay) {
                guard generation == self.workGeneration else { return }
                self.deepWorkStartScheduled = false
                self.scheduleDeepWork()
            }
            return
        }
        let knownTotals = store.totals(at: path)
        let knownRecords = Int(knownTotals?.fileCount ?? 0) + Int(knownTotals?.directoryCount ?? 0)
        // A large replacement and a checkpoint each retain a frozen view of
        // the live index. Let the in-flight save finish before creating another.
        // A save forced by overlay pressure can still take priority.
        if knownRecords >= Self.largeSubtreeRecordCount {
            if pendingSave && store.overlayMutationCount >= persistenceOptions.overlayLimit {
                startDueSaveIfPossible()
            }
            guard !saveInProgress else { return }
        }
        deepWorkReadyAt = .distantPast
        deepWorkStartScheduled = false
        deepWorkInProgress = true
        deepWorkJournal = EventJournal.deepReplay(at: path)
        status.isCaughtUp = false
        status.eventQueueCaughtUp = false
        let generation = workGeneration
        let started = Date()
        deepWorkStarted = started
        deepWorkKnownRecords = knownRecords
        let cancellation = ScanCancellation()
        deepWorkCancellation = cancellation
        if diagnostics != nil {
            var event = DiagnosticsEvent(category: "deep_start")
            event.records = knownRecords
            event.eventID = store.lastEventID
            event.details = ["queue": String(deepWorkQueue.count)]
            diagnostics?.record(event, preserve: knownRecords >= Self.largeSubtreeRecordCount)
        }
        let controller = UncheckedTransfer(self)
        Task.detached(priority: .utility) {
            let controller = controller.value
            do {
                var scanner = controller.scanner.limitingWorkers(to: Self.backgroundScanWorkerLimit)
                scanner.cancellation = cancellation
                let (replacement, progress) = try scanner.buildReplacementIndex(root: path)
                var unreadable: [ScanIssue] = []
                for issue in progress.issues {
                    if controller.scanner.hasVanished(issue, under: path) {
                        replacement.remove(at: issue.path)
                    } else if issue.path != path, issue.code == EACCES || issue.code == EPERM {
                        unreadable.append(issue)
                    } else {
                        throw ScanError.posix(operation: "deep reconcile", path: issue.path, code: issue.code)
                    }
                }
                var comparison: (IndexStore.SaveChanges, IndexStore.SaveChanges)?
                let compareStart = ProcessInfo.processInfo.systemUptime
                if replacement.recordCount >= Self.largeSubtreeRecordCount, unreadable.isEmpty,
                   let (baseline, concurrent) = controller.queue.sync(execute: { () -> (IndexStore, IndexStore.SaveChanges)? in
                       guard generation == controller.workGeneration, !cancellation.isCancelled else { return nil }
                       return controller.store.beginSubtreeComparison()
                   }) {
                    let differences = baseline.beginSaveChanges()
                    // If the bounded journal fills up, discard the partial
                    // comparison and do one full reconcile on the live store.
                    if baseline.reconcileSubtree(from: replacement, at: path, whileRecording: differences)
                        || !differences.isValid {
                        comparison = (differences, concurrent)
                    }
                }
                let compared = UncheckedTransfer(comparison)
                let compareMilliseconds = (ProcessInfo.processInfo.systemUptime - compareStart) * 1000
                let replacementTransfer = UncheckedTransfer(replacement)
                let issues = unreadable
                let queuedAt = ProcessInfo.processInfo.systemUptime
                controller.queue.async {
                    controller.installDeepWork(
                        path: path,
                        replacement: replacementTransfer.value,
                        progress: progress,
                        unreadable: issues,
                        comparison: compared.value,
                        compareMilliseconds: compareMilliseconds,
                        generation: generation,
                        knownRecords: knownRecords,
                        started: started,
                        queuedAt: queuedAt
                    )
                }
            } catch {
                controller.queue.async {
                    controller.failDeepWork(error: error, path: path, generation: generation)
                }
            }
        }
    }

    private func installDeepWork(
        path: String,
        replacement: IndexStore,
        progress: ScanProgress,
        unreadable: [ScanIssue],
        comparison: (IndexStore.SaveChanges, IndexStore.SaveChanges)?,
        compareMilliseconds: Double,
        generation: UInt64,
        knownRecords: Int,
        started: Date,
        queuedAt: TimeInterval
    ) {
        guard generation == workGeneration else { return }
        if deepWorkCancellation?.isCancelled == true {
            failDeepWork(error: ScanError.cancelled, path: path, generation: generation)
            return
        }
        let installStarted = ProcessInfo.processInfo.systemUptime
        let repairing = store.coverage.retryPaths.keys.contains {
            PathRules.contains($0, under: path) || PathRules.contains(path, under: $0)
        }
        let matched = activityDeepSources.filter { PathRules.contains($0.key, under: path) }
        for key in matched.keys { activityDeepSources.removeValue(forKey: key) }
        let reason: ActivitySource = repairing ? .coverage : (matched.values.first ?? (awaitingHistory ? .replay : .live))
        let ownsBatch = store.beginActivityBatch(source: reason)
        defer { finishObservedBatch(ownsBatch) }
        let revisionBefore = store.revision
        let preserveStarted = ProcessInfo.processInfo.systemUptime
        for issue in unreadable {
            replacement.preserveSubtree(from: store, at: issue.path)
        }
        let applyStarted = ProcessInfo.processInfo.systemUptime
        let installed: Bool
        var installRoute = unreadable.isEmpty ? "direct" : "preserveUnreadable"
        if let (differences, concurrent) = comparison {
            installRoute = "compared"
            installed = store.installComparedSubtree(from: replacement, at: path, differences: differences, concurrent: concurrent) {
                installRoute = $0.rawValue
            }
        } else {
            installed = store.reconcileSubtree(from: replacement, at: path)
        }
        let appliedAt = ProcessInfo.processInfo.systemUptime
        guard installed else {
            failDeepWork(error: ScanError.posix(operation: "install subtree", path: path, code: EAGAIN),
                         path: path, generation: generation)
            return
        }
        deepWorkInProgress = false
        deepWorkStarted = nil
        deepWorkKnownRecords = 0
        deepWorkCancellation = nil
        if !deepWorkQueue.isEmpty {
            deepWorkQueue.removeFirst()
        }
        let tracked = minuteWork?.complete(path) == true
        var journal = deepWorkJournal
        deepWorkJournal = nil
        let replayPeakPaths = journal?.peakPathCount ?? 0
        let compactedReplay = journal?.didPrune == true
        let receivedRootScanHint = journal?.receivedRootScanHint == true
        let promotedRootToDeepScan = journal?.promotedRootToDeepScan == true
        let buffered = journal?.drain().events ?? []
        replaceIssues(under: path, with: unreadable)
        store.finishActivityBatch(ownsBatch)
        let relevantEvents = buffered.filter { PathRules.contains($0.path, under: path) }
        let replayStarted = ProcessInfo.processInfo.systemUptime
        if !relevantEvents.isEmpty {
            // The replay owns cursor advancement. Its metadata failures and
            // follow-up work must still hold the fence after the scan installs.
            processLocked(relevantEvents, filteredThrough: latestReceivedEventID, allowDeferral: false,
                          allowFullRebuild: false, fromTrackedScan: tracked)
        } else if !processingScheduled {
            finishEventCursorLocked(through: latestReceivedEventID)
        }
        let replayedAt = ProcessInfo.processInfo.systemUptime
        // The journal only covers callbacks already delivered. Ask the stream
        // for events still pending after a large scan, without advancing its cursor.
        if replacement.recordCount >= Self.largeSubtreeRecordCount {
            watcher?.flushPendingEvents()
        }
        status.lastRebuildDurationMilliseconds = Date().timeIntervalSince(started) * 1000
        status.lastRebuildInstallDurationMilliseconds = (ProcessInfo.processInfo.systemUptime - installStarted) * 1000
        status.lastRebuildDirectoryCount = progress.directoriesVisited
        if diagnostics != nil {
            var event = DiagnosticsEvent(category: "deep_reconcile")
            event.records = replacement.recordCount
            event.directories = progress.directoriesVisited
            event.revision = store.revision - revisionBefore
            event.durationMilliseconds = status.lastRebuildDurationMilliseconds
            event.details = [
                "knownRecords": String(knownRecords),
                "backgroundRead": "true",
                "scanMilliseconds": String(progress.elapsed * 1000),
                "comparisonMilliseconds": String(compareMilliseconds),
                "installStartUptime": String(installStarted),
                "installWaitMilliseconds": String((installStarted - queuedAt) * 1000),
                "installMilliseconds": String(status.lastRebuildInstallDurationMilliseconds),
                "installRoute": installRoute,
                "unreadableBranches": String(unreadable.count),
                "preserveUnreadableMilliseconds": String((applyStarted - preserveStarted) * 1000),
                "applySubtreeMilliseconds": String((appliedAt - applyStarted) * 1000),
                "replayMilliseconds": String((replayedAt - replayStarted) * 1000),
                "replayedEvents": String(relevantEvents.count),
                "replayPeakPaths": String(replayPeakPaths),
                "compactedReplay": String(compactedReplay),
                "receivedRootScanHint": String(receivedRootScanHint),
                "promotedRootToDeepScan": String(promotedRootToDeepScan)
            ]
            diagnostics?.record(event, preserve: max(knownRecords, replacement.recordCount) >= Self.largeSubtreeRecordCount
                                || status.lastRebuildDurationMilliseconds >= 1000)
        }
        scheduleSaveLocked()
        scheduleDeepWork()
    }

    private func failDeepWork(error: Error, path: String, generation: UInt64) {
        guard generation == workGeneration else { return }
        deepWorkInProgress = false
        deepWorkStarted = nil
        deepWorkKnownRecords = 0
        deepWorkCancellation = nil
        if !deepWorkQueue.isEmpty {
            deepWorkQueue.removeFirst()
        }
        deepWorkJournal = nil
        let tracked = minuteWork?.complete(path) == true
        if case ScanError.cancelled = error {
            startupReplayCanBridge = false
            if tracked, let work = minuteWork, !ReconciliationPlanner.covers(path, roots: work.roots) {
                recordMinuteFailure(error, under: path, stage: "deep_reconcile", source: activityDeepSources[path],
                                    cursor: nil, tracked: true)
            }
            if diagnostics != nil {
                var event = DiagnosticsEvent(category: "deep_cancelled")
                event.eventID = store.lastEventID
                event.details = ["queue": String(deepWorkQueue.count)]
                diagnostics?.record(event)
            }
        } else if reconcileVanishedDeepRoot(error, at: path) {
            replaceIssues(under: path)
        } else {
            recordFailure(error, under: path)
            recordMinuteFailure(error, under: path, stage: "deep_reconcile", source: activityDeepSources[path],
                                cursor: nil, tracked: tracked)
            if isCoverageDenial(error, under: path) {
                let identity = (try? scanner.metadata(at: path))?.identity
                permissionRetries[path] = PermissionRetry(ready: .now() + permissionRetryDelay, identity: identity)
            } else {
                startupReplayCanBridge = false
                status.isCaughtUp = false
                status.eventQueueCaughtUp = false
                scheduleSaveLocked()
                scheduleDeepWork()
                return
            }
        }
        if !awaitingHistory, deepWorkQueue.isEmpty, pendingEvents.isEmpty, deferredEvents.isEmpty, !processingScheduled, latestReceivedEventID > 0 {
            store.setLastEventID(latestReceivedEventID)
            status.eventQueueCaughtUp = !awaitingHistory
            status.isCaughtUp = status.eventQueueCaughtUp && !status.hasIncompleteSubtrees
        }
        verifyStartupReplayIfReady()
        scheduleSaveLocked()
        scheduleDeepWork()
    }

    private func reconcileVanishedDeepRoot(_ error: Error, at path: String) -> Bool {
        guard case let ScanError.posix(_, failedPath, code) = error, failedPath == path,
              code == ENOENT || code == ENOTDIR else { return false }
        do {
            if let current = try scanner.metadata(at: path) {
                return current.kind != .directory && store.apply(current)
            }
            store.remove(at: path)
            return true
        } catch {
            return false
        }
    }

    private func reconcileLocked(path: String, deep: Bool, prepared: PreparedListing? = nil) throws {
        guard PathRules.contains(path, under: store.rootPath) else { return }
        guard let directory = try scanner.metadata(at: path) else {
            store.remove(at: path)
            if path != store.rootPath { replaceIssues(under: path) }
            return
        }
        guard directory.kind == .directory else {
            if !store.apply(directory), let parent = PathRules.parent(of: path) {
                try reconcileLocked(path: parent, deep: false)
            }
            return
        }
        guard scanner.canDescend(into: directory, from: store.rootPath) else {
            _ = store.apply(directory)
            return
        }
        let previous = store.identity(atPath: path)
        if !deep, let previous, previous != directory.identity {
            enqueueDeepWorkLocked(path)
            return
        }
        if previous == nil, path != store.rootPath {
            if let parent = PathRules.parent(of: path), store.identity(atPath: parent) == nil {
                try reconcileLocked(path: parent, deep: false)
            }
        }
        if deep {
            let started = Date()
            let revisionBefore = store.revision
            let knownTotals = store.totals(at: path)
            let knownRecords = Int(knownTotals?.fileCount ?? 0) + Int(knownTotals?.directoryCount ?? 0)
            let replacement = IndexStore(rootPath: path)
            replacement.beginReplaceAll(publishingPartialTotals: false)
            let progress = try scanner.scan(into: replacement)
            replacement.finishReplaceAll()
            if let issue = scanner.retainingScanIssues(progress.issues, in: replacement).first {
                throw ScanError.posix(operation: "deep reconcile", path: issue.path, code: issue.code)
            }
            guard store.reconcileSubtree(from: replacement, at: path) else {
                throw ScanError.posix(operation: "install subtree", path: path, code: EAGAIN)
            }
            var event = DiagnosticsEvent(category: "deep_reconcile")
            event.records = replacement.recordCount
            event.directories = progress.directoriesVisited
            event.revision = store.revision - revisionBefore
            event.durationMilliseconds = Date().timeIntervalSince(started) * 1000
            event.details = ["knownRecords": String(knownRecords)]
            diagnostics?.record(event)
            return
        }

        guard store.apply(directory) || store.identity(atPath: path) != nil else {
            throw ScanError.posix(operation: "insert directory", path: path, code: ENOENT)
        }
        let readStart = diagnostics.map { _ in ProcessInfo.processInfo.systemUptime }
        let reuse = prepared.map { directory.isSemanticallyEqual(to: $0.directory) && hasBrowsableAncestors(path) } ?? false
        let current: [FileMetadata]
        if reuse, let prepared {
            current = prepared.records
        } else {
            do {
                current = try scanner.readDirectory(at: path)
            } catch {
                guard path != store.rootPath, reconcileVanishedDeepRoot(error, at: path) else { throw error }
                replaceIssues(under: path)
                return
            }
        }
        let diffStart = diagnostics.map { _ in ProcessInfo.processInfo.systemUptime }
        // A single parent hint can uncover thousands of removed children.
        // Keep coverage consistent even if a later insertion fails.
        do {
            var removed: [String] = []
            defer { clearIssuesForRemovals(removed) }
            try store.reconcileChildren(of: path, with: current,
                                        didRemove: { removed.append($0) },
                                        needsDeepScan: { enqueueDeepWorkLocked($0) })
        }
        if let diagnostics, let readStart, let diffStart {
            let end = ProcessInfo.processInfo.systemUptime
            var event = DiagnosticsEvent(category: "shallow_reconcile")
            event.records = current.count
            event.durationMilliseconds = (end - readStart) * 1000
            event.details = ["uptime": String(end), "prepared": String(reuse), "readMilliseconds": String((diffStart - readStart) * 1000),
                             "diffMilliseconds": String((end - diffStart) * 1000)]
            diagnostics.record(event)
        }
    }
}
