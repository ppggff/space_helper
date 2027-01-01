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
    public var isCheckingReferences: Bool?
    public var hasIncompleteSubtrees = false
    public var isSaving = false
    public var isSavePending = false
    public var indexWriteIssue: CheckpointIssue?
    public var historyWriteIssue: CheckpointIssue?
    public var calibrationWriteIssue: CheckpointIssue?
    public var isRebuilding = false
    public var recoveryCount = 0
    public var recoveryRetryDelay: TimeInterval?
    /// The disk or the directory is gone, or another one took its place. The
    /// index keeps what was last confirmed.
    public var isRootUnavailable = false
    /// The disk is back under another device number. Only a new session can
    /// continue, as the records of this one name the previous device.
    public var needsReopening = false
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
    /// When the system last lost events that no journal can bring back.
    public var lastLostDeliveryDate: Date?
    /// Event delivery may have caught up before the contents were checked.
    public var pendingVerificationSince: Date?

    public init() {}
}

public enum MonitoringError: Error, LocalizedError {
    case watcherStartFailed(String)
    case initialScanFailed(String)
    case rootUnavailable(String)
    /// The start gave way to a request to eject the disk.
    case ejectRequested(String)

    public var errorDescription: String? {
        switch self {
        case let .initialScanFailed(message): message
        case let .rootUnavailable(path), let .ejectRequested(path): "监控位置不可用 \(path)"
        case let .watcherStartFailed(path): "Unable to start FSEvents for \(path)"
        }
    }
}

public struct PersistenceOptions: Sendable {
    public let interval: TimeInterval
    /// Changes kept in memory before the index is compacted. nil scales with its size.
    public let overlayLimit: Int?
    public let initialSaveDelay: TimeInterval

    public init(interval: TimeInterval = 300, overlayLimit: Int? = nil, initialSaveDelay: TimeInterval = 0) {
        self.interval = max(0.1, interval)
        self.overlayLimit = overlayLimit.map { max(1, $0) }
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

    static func shouldRebuildAll(recordCount: Int, directPathCount: Int, deepRootCount: Int,
                                 estimatedDeepRecords: Int, scopedSubtree: Bool = false) -> Bool {
        // Prefer the existing subtree journal when a single bounded repair
        // spares at least a quarter of the index. Near-total removals are far
        // cheaper to rebuild than to unlink row by row on the live queue.
        let threshold = scopedSubtree ? recordCount - recordCount / 4 : recordCount / 2
        return (deepRootCount >= 32 && deepRootCount >= recordCount / 2)
            || directPathCount + deepRootCount >= 100_000
            || estimatedDeepRecords >= max(100_000, threshold)
    }
}

typealias WatcherFactory = (String, UInt64, CFTimeInterval, @escaping ([FileSystemEvent]) -> Void) -> FileSystemWatching

public final class IndexController: @unchecked Sendable {
    /// Maximum number of direct children compared for a visible directory.
    public static let maximumBrowsedDirectoryEntries = 32_768
    public static let defaultHistoryPollMaximumDelay: TimeInterval = 3
    private static let largeSubtreeRecordCount = 50_000
    private static let backgroundScanWorkerLimit = 3
    /// Smaller calibration segments are compared directly on the index queue.
    var comparedSegmentRecordCount = 10_000
    var calibrationDifferenceLimit = 16_384
    // A hint only for the continuation of the same walk. A restart can
    // resume from the ordinary cursor without this optimization.
    private var reducedCalibration: (target: String, cursor: CalibrationCursor, lastRoot: String)?

    private let queue = IndexQueue(label: "space-helper.index", qos: .utility)
    private let store: IndexStore
    private let scanner: DirectoryScanner
    private let snapshotStore: SnapshotStore
    private let latency: CFTimeInterval
    private let diagnosticRecorder: DiagnosticsRecorder?
    private var diagnostics: DiagnosticsRecorder? {
        diagnosticRecorder?.isEnabled == true ? diagnosticRecorder : nil
    }
    private var eventClock: () -> UInt64
    private var archivedEventClock: (() -> UInt64)?
    private var usesSystemStreams = false
    private var externalStream: Bool { requiredVolume != nil && store.rootPath != "/" && archivedEventClock != nil }
    // A silent external volume need never produce a post-registration event.
    // Check its archive once after settling instead of indefinitely polling it.
    var externalSettleDelay: TimeInterval = 3
    private let historyPollMaximumDelay: TimeInterval
    private var historyTailCursor: UInt64?
    private var quietBoundary: UInt64?
    var externalArchiveWait: TimeInterval = 12
    // Minimum intervals between checks on real changes, never wake-up timers.
    var archiveRetryIntervals: [TimeInterval] = [15, 60, 300]
    var restartActivityWindow: TimeInterval = 30
    private enum ArchiveCheck { case reading, draining, checkpoint }
    private var archiveCheck: ArchiveCheck?
    private var historyFence: UInt64?
    private var primaryHistoryDone = false
    private var tailWatcher: FileSystemWatching?
    private var startupHistory: StartupHistoryProgress?
    private var recoveryStartCursor: UInt64 = 0
    private var activityResumeFence: UInt64 = 0
    private var activityDeepSources: [String: ActivitySource] = [:]
    private var awaitingHistory = false
    // A quiet external stream can resume live delivery before the device
    // journal advances. Only this launch may prove its own restart interval.
    private enum RestartReplay: Equatable {
        case unavailable, primary, quiet, deferred, checkpoint(Date)
    }
    private var restartReplay = RestartReplay.unavailable
    private var makeWatcher: WatcherFactory
    private var browsedDirectory: BrowsedDirectoryWatcher?
    private var watcher: FileSystemWatching?
    private var status = MonitoringStatus()
    /// The device journal that the index cursor belongs to. The system can
    /// replace the journal while the index still has a cursor from the old one.
    private var indexJournal: String?
    private var streamJournal: String?
    var readJournalID: (String) -> String? = FSEventsWatcher.volumeUUID(for:)
    /// Touched to confirm that events still arrive. Set it before `start`.
    package var deliveryFile: URL?
    private var snapshotURL: URL?
    private var persistenceOptions = PersistenceOptions.default
    private var lastSavedEventID: UInt64
    private var lastSavedRevision: UInt64 {
        didSet { clearVerifiedLossIfSaved() }
    }
    private var verificationMarker: URL?
    private var pendingVerification: PendingVerification?
    private var repairHints = LocalRepairHints()
    private var replayHints = LocalRepairHints()
    private var verifiedRevision: UInt64?

    /// Opt in only for writers with durable calibration scheduling. Without
    /// a writable marker the original synchronous recovery remains mandatory.
    package func configureDeferredVerification(at url: URL) {
        queue.sync {
            precondition(watcher == nil)
            verificationMarker = url
            loadVerificationLocked(at: url)
        }
    }

    private func loadVerificationLocked(at url: URL) {
        guard FileManager.default.fileExists(atPath: url.path) else { return }
        pendingVerification = try? JSONDecoder().decode(PendingVerification.self, from: Data(contentsOf: url))
        let date = pendingVerification?.end ?? Date()
        status.pendingVerificationSince = date
        if pendingVerification?.archive == nil { status.lastLostDeliveryDate = date }
    }

    /// Read the local checkpoint's coverage without acquiring marker ownership
    /// or installing a writer. Never probe the original volume for this view.
    package func restoreStoppedCoverage(at url: URL, activity: SpaceActivity) {
        queue.sync {
            precondition(watcher == nil && verificationMarker == nil)
            publishCoverage()
            loadVerificationLocked(at: url)
            for gap in pendingVerification?.gaps ?? [] { activity.recordDeferredGap(gap) }
        }
    }

    package func verifiedFullPass(started: Date, revision: UInt64) {
        queue.sync {
            guard let loss = status.pendingVerificationSince, loss <= started,
                  !unverifiedLoss, !awaitingEvents, suspension == nil else { return }
            if archiveCheck == .checkpoint { archiveCheck = nil }
            verifiedRevision = revision
            clearVerifiedLossIfSaved()
        }
    }

    private func clearVerifiedLossIfSaved() {
        guard let revision = verifiedRevision, lastSavedRevision >= revision, let verificationMarker else { return }
        if let boundary = pendingVerification?.archive, lastSavedEventID < boundary.through {
            if case .checkpoint = restartReplay { return }
            if archiveCheck == .checkpoint { return }
        }
        do { try FileManager.default.removeItem(at: verificationMarker) } catch { return }
        if case .checkpoint(let settled) = restartReplay {
            restartReplay = .unavailable
            if let marker = pendingVerification, let boundary = marker.archive,
               boundary.journal == streamJournal, marker.gaps.count == 1,
               store.activity?.verifyRestartReplay(now: settled, deferred: marker.gaps[0]) == true {
                recordReplayBridge()
            }
        }
        verifiedRevision = nil
        pendingVerification = nil
        retrySchedule = nil
        archiveCheck = nil
        repairHints = LocalRepairHints()
        status.pendingVerificationSince = nil
    }

    /// Only the normal, budgeted calibration worker consumes hints. This
    /// lookup never opens a directory, and a local pass cannot clear the marker.
    package func takeLocalRepair() -> String? {
        queue.sync {
            guard status.pendingVerificationSince != nil, status.isWatching,
                  suspension == nil, !awaitingEvents, !unverifiedLoss, !hasUnsettledEventWork,
                  activeRecoveryGeneration == nil, verifiedRevision == nil else { return nil }
            return repairHints.take(now: ProcessInfo.processInfo.systemUptime) { path in
                guard !scanner.isExcluded(path), let item = store.record(at: path),
                      item.kind == .directory else { return false }
                return item.identity.deviceID == root?.directory.deviceID
            }
        }
    }

    private func deferLiveLoss(_ events: [FileSystemEvent], confirmed: UInt64?) -> Bool {
        let flags = events.reduce(UInt32(0)) { $0 | $1.uncertaintyFlags }
        let allowed = UInt32(kFSEventStreamEventFlagKernelDropped | kFSEventStreamEventFlagUserDropped)
        guard flags != 0, flags & ~allowed == 0, !awaitingHistory, historyTailCursor == nil else { return false }
        let origin = streamTrail.point(beforeLossAt: ProcessInfo.processInfo.systemUptime,
                                       confirmed: confirmed, policy: lossReplayPolicy)
        let since = min(origin.date, lossReplaySince ?? origin.date)
        guard persistVerification(since: since, flags: flags) else { return false }
        if lossReplay != nil { finishDeferredReplay(reason: "liveLossDuringReplay") }
        repairHints.collect(events, root: store.rootPath, now: ProcessInfo.processInfo.systemUptime)
        return true
    }

    private func persistVerification(since start: Date, flags: UInt32?, reason: String? = nil,
                                     archive: PendingVerification.ArchiveBoundary? = nil) -> Bool {
        guard let verificationMarker, status.isWatching, !unverifiedLoss,
              activeRecoveryGeneration == nil, allocationPreparation == nil,
              store.recordCount > 0, let streamJournal, streamJournal == indexJournal,
              readJournalID(store.rootPath) == streamJournal else { return false }
        let date = Date()
        let marker = PendingVerification(previous: pendingVerification, since: start, until: date, archive: archive)
        do { try JSONEncoder().encode(marker).write(to: verificationMarker, options: .atomic) }
        catch { return false }
        pendingVerification = marker
        retrySchedule = archive.map {
            LossReplay.RetrySchedule(observed: $0.observed, saved: date, uptime: ProcessInfo.processInfo.systemUptime)
        }
        if archive == nil { restartReplay = .unavailable }
        store.activity?.recordDeferredGap(MonitoringGap(start: min(start, date), end: max(start, date)))
        if archive == nil { status.lastLostDeliveryDate = date }
        status.pendingVerificationSince = date
        verifiedRevision = nil
        if archive == nil { cancelCalibrationLocked() }
        var diagnostic = DiagnosticsEvent(category: "verification_deferred")
        diagnostic.details["uncertaintyFlags"] = flags.map(String.init)
        diagnostic.details["reason"] = reason
        diagnostic.details["decision"] = archive == nil ? "keepIndexAndScheduleCalibration"
            : (externalStream ? "retryArchiveOnActivity" : "retryArchiveOnMaintenance")
        diagnostic.details["stream"] = archivedEventClock == nil ? "host" : "device"
        diagnostic.durationMilliseconds = max(0, date.timeIntervalSince(start) * 1000)
        diagnostics?.record(diagnostic, preserve: true)
        return true
    }
    private var lastSaveTime = Date.distantPast
    private var nextSaveDate = Date.distantPast
    private var checkpointRetry = CheckpointRetry()
    private var compactionRetryDate = Date.distantPast
    private var pendingEvents: EventJournal
    private var incomingEventCount = 0
    private var excludedEventCount = 0
    private var outsideRootEventCount = 0
    private var eventOverflowCount = 0
    private var processingScheduled = false
    private var coalescing: UUID?
    private var hasEscalatedCatchupWork = false
    private var deepWorkQueue: [String] = []
    private var deepWorkInProgress = false
    private var deepWorkStarted: Date?
    private var deepWorkKnownRecords = 0
    private var deepWorkCancellation: ScanCancellation?
    private var deepWorkJournal: EventJournal?
    private var deepWorkReadyAt = Date.distantPast
    private var deepWorkStartScheduled = false
    private var calibrationWork: CalibrationWork?
    /// Test synchronization point on the worker, after freezing the live index.
    var calibrationComparisonObserver: (() -> Void)?
    /// Uncovered directories whose own listing succeeded in this pass. Their children follow in later segments.
    private var relistedDirectories: Set<String> = []
    private var isClosed = false
    private var workGeneration: UInt64 = 0
    private var streamGeneration: UInt64 = 0
    private var lastSlowCallbackReport: TimeInterval = -.infinity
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
    private var initialPreview: InitialPreview? {
        didSet { showsInitialPreview.withLock { $0 = initialPreview != nil } }
    }
    private let showsInitialPreview = OSAllocatedUnfairLock(initialState: false)
    private var scanCoverageFailure: (issue: ScanIssue, message: String)?
    private var latestCoverageFailure: (issue: ScanIssue, message: String, scanIssue: ScanIssue?)?

    private var progressHandler: (@Sendable () -> Void)?

    /// Never waits for index work, so the main thread may ask.
    public var hasInitialPreview: Bool { showsInitialPreview.withLock { $0 } }
    public func prioritizeInitialDirectory(_ path: String) {
        queue.async { self.initialPreview?.focus.select(path == self.store.rootPath ? nil : path) }
    }
    package func acquireIndexRead(_ work: WorkBudget.Work) async throws -> WorkBudget.Permit {
        try await queue.waitForReadOpportunity()
        return try await workBudget.acquire(work)
    }

    /// Runs alongside index work that is already queued, which may therefore
    /// be missing from what `body` sees. `withStore` waits for that work.
    public func withPresentationStore<T>(_ body: (IndexStore) -> T) -> T {
        queue.read { readPresentationStore(body) }
    }

    // The full walk can visit hundreds of thousands of live directories.
    // Copy-on-write columns and the immutable mapped base give it a single
    // revision without holding up events or unrelated page requests. Keep
    // small queries on the live store so repeated reads reuse its caches.
    package func withRapidStore<T>(window: DirectoryActivityWindow, minimum: UInt64, _ read: (IndexStore) -> T) -> T {
        guard window.needsSnapshot(minimum: minimum) else { return withPresentationStore(read) }
        let frozen = withPresentationStore { $0.copyForSnapshot(includingEstimates: true) }
        return read(frozen)
    }

    /// Both values come from the same moment.
    public func withPresentationStore<T>(_ body: (IndexStore, MonitoringStatus) -> T) -> T {
        queue.read {
            let status = statusLocked()
            return readPresentationStore { body($0, status) }
        }
    }

    private func readPresentationStore<T>(_ body: (IndexStore) -> T) -> T {
        if let preview = initialPreview { return preview.lock.withLock { body(preview.store) } }
        return body(store)
    }

    private var packingIdentity = false

    package func trimIdleIndex(onDeferred: (@Sendable () -> Void)? = nil) {
        queue.async { [weak self] in
            guard let self, !self.isClosed, !self.isTerminating else { return }
            guard !self.hasUnsettledEventWork, self.calibrationWork == nil, !self.saveInProgress else {
                onDeferred?()
                return
            }
            self.store.trimIdleIndex(pack: false)
            // Never keep a frozen index while waiting for capacity. The
            // existing idle tick can retry if another volume owns the budget.
            guard !self.packingIdentity, let permit = self.workBudget.tryBeginPacking() else {
                onDeferred?()
                return
            }
            guard let packing = self.store.idlePacking() else { return }
            self.packingIdentity = true
            let budget = self.workBudget
            DispatchQueue.global(qos: .background).async { [weak self] in
                let prepare = !budget.pausesMaintenance
                if prepare { packing.prepare() }
                self?.queue.async { [weak self] in
                    defer { withExtendedLifetime(permit) {} }
                    guard let self else { return }
                    self.packingIdentity = false
                    guard !self.isClosed, !self.isTerminating else { return }
                    if !prepare || !self.store.installPacking(packing) { onDeferred?() }
                }
            }
        }
    }

    public func releaseNameSearchResources() {
        queue.async { self.store.releaseNameSearchResources() }
    }

    /// The events being applied, which are in no journal any more. A read
    /// between two of them has to report them as pending.
    private var runningBatch: (events: Int, oldest: Date)?
    private var recoveryEvents: EventJournal
    private var recoveryPressure = RecoveryPressure()
    private var unverifiedLoss = false
    private var lossReplay: LossReplay?
    private var lossReplaySince: Date?
    private var lossWatcher: FileSystemWatching?
    private var lossGeneration: UInt64 = 0
    private var streamTrail = LossReplay.Trail(start: 0)
    private var streamCursor: UInt64 = 0
    var lossReplayPolicy = LossReplay.Policy()
    // Only the built-in startup volume opts in to maintenance-driven retries.
    var allowsDeferredReplay = false
    private var retrySchedule: LossReplay.RetrySchedule?
    var lossReplayObserver: (([FileSystemEvent]) -> Void)?
    /// Work that has not reached the index yet and is not in any queue.
    private var awaitingEvents: Bool { awaitingHistory || lossReplay != nil || historyTailCursor != nil }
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
        var rows: IndexStore.ListingRows? = nil
    }

    /// The calibration segment being read. Live events keep updating the index
    /// meanwhile, and those inside the segment run again after its result.
    private final class CalibrationWork: @unchecked Sendable {
        let segment: CalibrationSegment
        let roots: Set<String>
        let baseIdentity: FileIdentity?
        /// A root with another identity at installation belongs to newer events.
        let identities: [String: FileIdentity]
        let cancellation = ScanCancellation()
        var journal: EventJournal
        // Filled by the calibration worker, then by its synchronous install.
        // The event receiver only touches the journal.
        var comparisonMilliseconds = 0.0
        // Process-wide deltas include concurrent activity on other volumes.
        let canGroup: Bool
        var groupedParents = 0
        var matchedSegment = false
        var scanReadBytes: UInt64?
        var comparisonReadBytes: UInt64?
        var retryReadBytes: UInt64?
        var overflowRecords: Int?
        var installRoute = "skipped"
        var replayedEvents = 0
        var replayMilliseconds = 0.0

        init(_ segment: CalibrationSegment, in store: IndexStore) {
            self.segment = segment
            roots = Set(segment.roots)
            canGroup = (4...12).contains(roots.count) && roots.allSatisfy {
                (store.totals(at: $0)?.fileCount ?? 0) >= 1024
            }
            baseIdentity = store.identity(atPath: segment.base)
            var identities: [String: FileIdentity] = [:]
            for path in segment.roots { identities[path] = store.identity(atPath: path) }
            self.identities = identities
            journal = .deepReplay(at: segment.base)
        }
    }

    private enum CalibrationRead {
        case listing(PreparedListing)
        case subtrees(IndexStore, ScanProgress, comparison: (IndexStore.SaveChanges, IndexStore.SaveChanges)?)
        /// The base is gone or no longer a directory that belongs to the index.
        case replaced
    }

    package let workBudget: WorkBudget
    private var saveRequest: WorkBudget.Request?
    private var cloneRequest: WorkBudget.Request?
    private var pendingSave = false {
        didSet {
            status.isSavePending = pendingSave
            if !pendingSave { cancelQueuedSave() }
        }
    }
    private var saveInProgress = false {
        didSet { status.isSaving = saveInProgress }
    }
    private var saveGeneration: UInt64 = 0
    private var saveTimerScheduled = false
    private let saveGroup = DispatchGroup()
    private var inFlightCheckpoint: InFlightCheckpoint?
    private var isTerminating = false

    /// What the index was read from since monitoring started.
    private var root: RootIdentity?
    var readRoot: (String) -> RootIdentity? = RootIdentity.read
    /// Set for a disk other than the startup disk. Another disk mounted at the
    /// path is then never read into the index.
    // Configured once before the session starts. Checking the gate must
    // never wait for a disk queue or read the file system.
    private var externalActivity: VolumeActivity?
    package var requiredVolume: UUID? {
        didSet { externalActivity = requiredVolume == nil ? nil : VolumeActivity() }
    }
    package var allowsAutomaticDiskIO: Bool { externalActivity?.allowsWork() ?? true }
    /// At most one quiet capacity tick (30 seconds plus timer leeway).
    package var capacityChangeUptime: TimeInterval? { externalActivity?.recentChangeUptime(within: 35) }
    // Only the scope of ordinary file notifications depends on this. A removable
    // disk must still pass the identity check before we apply each batch.
    private var monitorsWholeVolume: Bool
    /// Why nothing may be written at the moment.
    private enum Suspension { case rootUnavailable, unmounting }
    private var suspension: Suspension? {
        didSet {
            status.isRootUnavailable = suspension == .rootUnavailable
            status.needsReopening = false
        }
    }
    private var suspensionGeneration: UInt64 = 0
    private var suspendedAt: Date?
    var rootCheckInterval: TimeInterval = 2
    /// Work that may have a file or directory of the disk open.
    private let readers = DispatchGroup()
    private var cloneWork: ScanCancellation?
    private var cloneWorkScheduled = false

    private final class InFlightCheckpoint: @unchecked Sendable {
        enum Commit {
            case delta(PendingDelta, writeMilliseconds: Double)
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

    /// What a save worker prepared to take the place of the live index.
    private struct PreparedIndex: @unchecked Sendable {
        /// nil when the checkpoint could not be loaded again.
        let store: IndexStore?
        var prepareMilliseconds = 0.0
        var replay: IndexStore.SaveReplay?
        var replayMilliseconds = 0.0
    }
    /// The next save under overlay pressure has to replace the base.
    private var reloadFailed = false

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
        usesSystemStreams = true
        allowsDeferredReplay = startupVolume
    }

    private func bindExternalStream(to identity: RootIdentity) throws {
        guard usesSystemStreams, requiredVolume != nil, store.rootPath != "/" else { return }
        guard let scope = DeviceEventScope.resolve(root: store.rootPath, identity: identity) else {
            throw MonitoringError.rootUnavailable(store.rootPath)
        }
        eventClock = scope.archivedID
        archivedEventClock = scope.archivedID
        makeWatcher = { root, since, latency, handler in
            FSEventsWatcher(root: root, scope: scope, sinceWhen: since, latency: latency, handler: handler)
        }
    }

    /// A pre-device checkpoint can contain a host-wide watermark beyond
    /// this volume's archive. Replaying an overlap is safe, skipping is not.
    private func prepareDeviceCursor() -> Bool {
        guard externalStream else { return true }
        let archived = eventClock()
        guard archived > 0 else { return false }
        store.limitEventCursor(to: archived)
        return true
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
        workBudget: WorkBudget = .shared,
        watcherFactory: @escaping WatcherFactory
    ) {
        self.workBudget = workBudget
        let normalized = PathRules.normalize(rootPath)
        let store = store ?? IndexStore(rootPath: normalized)
        self.store = store
        monitorsWholeVolume = store.rootPath == "/"
        pendingEvents = EventJournal(rootPath: normalized, pathsAreScoped: true)
        recoveryEvents = EventJournal(rootPath: normalized, pathsAreScoped: true)
        self.lastSavedEventID = store.lastEventID
        self.lastSavedRevision = store.revision
        status.lastCalibrationDate = store.lastCalibrationDate
        indexJournal = savedFSEventsUUID
        var exclusions = Set(scanner.excludedPaths.union(excludedPaths).map {
            PathRules.canonicalEventPath(PathRules.normalize($0), under: normalized)
        })
        if normalized == "/" { exclusions.formUnion(StartupLayout.duplicateRoots) }
        self.scanner = DirectoryScanner(
            excludedPaths: exclusions,
            includedRoots: Set(scanner.includedRoots.map { PathRules.canonicalEventPath($0, under: normalized) }),
            scanStartedObserver: scanner.scanStartedObserver,
            scanFinishedObserver: scanner.scanFinishedObserver,
            inlineReadStartedObserver: scanner.inlineReadStartedObserver,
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
        workBudget.observeLoad(self) { owner in
            owner.queue.async { [weak owner] in
                guard let owner, !owner.isClosed else { return }
                if owner.workBudget.pausesMaintenance {
                    owner.cancelCloneWork()
                } else {
                    owner.scheduleCloneWork()
                    if owner.coalescing != nil { owner.schedulePendingEventsLocked() }
                }
            }
        }
        workBudget.observeLimits(self) { owner in
            if owner.workBudget.limits.decodedBytes <= 8 * 1024 * 1024 { owner.trimIdleIndex() }
        }
    }

    /// Replays the checkpoints saved after the index this controller was opened
    /// with. Reads are admitted between two changes. Call it before `start`.
    package func restore(_ opened: OpenedSnapshot) -> IndexSnapshot {
        queue.sync {
            precondition(opened.store === store && watcher == nil)
            let snapshot = snapshotStore.restore(opened, diagnostics: diagnostics, on: queue)
            lastSavedEventID = store.lastEventID
            lastSavedRevision = store.revision
            status.lastCalibrationDate = store.lastCalibrationDate
            return snapshot
        }
    }

    private var allocationPreparation: SharedAllocationPreparation?

    /// Overlap this work with reading the history archive. No activity is
    /// attached to the immutable copy and no file-system probes are needed.
    package func prepareRestoredActivity(on worker: DispatchQueue = .global(qos: .utility)) {
        queue.sync {
            guard !isTerminating, watcher == nil, allocationPreparation == nil, store.recordCount > 0,
                  store.lastEventID > 0, let indexJournal else { return }
            allocationPreparation = SharedAllocationPreparation(store: store, journal: indexJournal,
                                                                 queue: worker, diagnostics: diagnostics)
        }
    }

    private func cancelAllocationPreparation() {
        allocationPreparation?.cancel()
        allocationPreparation = nil
    }

    private var activityPersistence: ChangeHistoryStore.IndexHistory?

    public func observeActivity(_ activity: SpaceActivity, indexSavedAt: Date? = nil) {
        observeActivity(activity, indexSavedAt: indexSavedAt, checkpointID: nil, baseCheckpointID: nil, persistence: nil)
    }

    package func observeActivity(_ activity: SpaceActivity, indexSavedAt: Date?, checkpointID: UUID?,
                                 baseCheckpointID: UUID?, persistence: ChangeHistoryStore.IndexHistory?) {
        queue.sync {
            if watcher != nil, store.activity !== activity { restartReplay = .unavailable }
            store.activity = activity
            activityPersistence = persistence
            activity.attachIndexCheckpoint(savedAt: indexSavedAt, checkpointID: checkpointID, baseID: baseCheckpointID,
                                           eventID: store.lastEventID, records: store.recordCount,
                                           allocated: store.totals(at: store.rootPath)?.allocatedSize ?? 0)
            activity.setIssues(Set(store.coverage.retryPaths.keys))
            for gap in pendingVerification?.gaps ?? [] { activity.recordDeferredGap(gap) }
        }
    }

    private var overlayLimit: Int {
        persistenceOptions.overlayLimit ?? IndexStore.overlayLimit(records: store.recordCount)
    }

    private var overlayExceedsLimit: Bool { store.overlayMutationCount >= overlayLimit }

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
        var waiting: (SharedAllocationPreparation, UInt64)?
        var didRegister = false
        func recoverLocked(_ reason: String) throws {
            cancelAllocationPreparation()
            store.applyExclusions(scanner.excludedPaths)
            recoveryCountBeforeStart = status.recoveryCount
            try beginRecoveryLocked(reason: reason)
            hasPreviousIndex = store.recordCount > 0
        }
        try queue.sync {
            guard !isTerminating, watcher == nil, activeRecoveryGeneration == nil else { return }
            didRegister = true
            progressHandler = onInitialProgress
            workGeneration &+= 1
            guard let found = readRoot(store.rootPath), requiredVolume == nil || found.volumeUUID == requiredVolume else {
                cancelAllocationPreparation()
                throw MonitoringError.rootUnavailable(store.rootPath)
            }
            try bindExternalStream(to: found)
            monitorsWholeVolume = store.rootPath == "/" ||
                (requiredVolume != nil && RootIdentity.isMountPoint(store.rootPath))
            root = found
            suspension = nil
            suspendedAt = nil
            let currentUUID = readJournalID(store.rootPath)
            let scanReason: String?
            if store.recordCount == 0 { scanReason = "emptyIndex" }
            else if store.lastEventID == 0 { scanReason = "zeroCursor" }
            else if currentUUID == nil { scanReason = "journalUnavailable" }
            else if indexJournal != currentUUID { scanReason = "journalChanged" }
            else if !prepareDeviceCursor() { scanReason = "archiveUnavailable" }
            else { scanReason = nil }
            var event = DiagnosticsEvent(category: "start")
            event.records = store.recordCount
            event.eventID = store.lastEventID
            event.allocatedBytes = store.totals(at: store.rootPath)?.allocatedSize
            if let diagnostics {
                event.details = ["initialScan": String(scanReason != nil), "fseventsLatencyMS": String(latency * 1_000),
                                 "uptime": String(ProcessInfo.processInfo.systemUptime)]
                event.details["initialScanReason"] = scanReason
                event.details["stream"] = externalStream ? "externalDevice" : (archivedEventClock == nil ? "host" : "device")
                diagnostics.record(event, preserve: true)
            }
            if scanReason != nil {
                try recoverLocked("initial")
            } else {
                activityResumeFence = store.activity == nil ? 0 : eventClock()
                do { try startWatcherLocked(sinceWhen: store.lastEventID) }
                catch MonitoringError.watcherStartFailed where externalStream {
                    try recoverLocked("deviceHistoryUnavailable")
                    return
                } catch {
                    cancelAllocationPreparation()
                    throw error
                }
                guard streamJournal == currentUUID else {
                    try recoverLocked("journalChanged")
                    return
                }
                restartReplay = status.pendingVerificationSince == nil ? .primary : .unavailable
                if let preparation = allocationPreparation, store.activity != nil, !preparation.isReady {
                    waiting = (preparation, streamGeneration)
                } else {
                    try finishRestoredStartLocked()
                }
            }
        }
        if let (preparation, generation) = waiting {
            // The watcher is already registered. While this caller waits, the
            // index queue can admit both readers and incoming notifications.
            let began = ProcessInfo.processInfo.systemUptime
            preparation.wait()
            try queue.sync {
                if suspension == .unmounting { throw MonitoringError.ejectRequested(store.rootPath) }
                if suspension != nil { throw MonitoringError.rootUnavailable(store.rootPath) }
                guard allocationPreparation === preparation, streamGeneration == generation,
                      watcher != nil, !isTerminating else { throw CancellationError() }
                diagnostics?.recordStage("shared_allocation_wait", since: began)
                try requireRootLocked()
                if readJournalID(store.rootPath) != preparation.journal || unverifiedLoss {
                    try recoverLocked(unverifiedLoss ? "event-uncertainty" : "journalChanged")
                } else {
                    try finishRestoredStartLocked()
                    schedulePendingEventsLocked()
                }
            }
        }
        if let recoveryCountBeforeStart {
            // The watcher is live and exclusions have been applied. Readers can
            // use the previous index while the scanner builds its replacement.
            if hasPreviousIndex { onSnapshotRescan?() }
            waitForRecovery()
            try queue.sync {
                if suspension == .unmounting { throw MonitoringError.ejectRequested(store.rootPath) }
                if suspension != nil { throw MonitoringError.rootUnavailable(store.rootPath) }
                if status.recoveryCount == recoveryCountBeforeStart || store.recordCount == 0 {
                    throw MonitoringError.initialScanFailed(status.lastError ?? store.rootPath)
                }
            }
        }
        if didRegister { queue.sync { verifyNewRootAfterRegistration() } }
    }

    private func finishRestoredStartLocked() throws {
        if let preparation = allocationPreparation {
            allocationPreparation = nil
            if preparation.journal == indexJournal, preparation.journal == streamJournal {
                store.installSharedAllocation(preparation)
            }
            preparation.cancel()
            scheduleCloneWork()
        }
        store.applyExclusions(scanner.excludedPaths)
        let ownsBatch = store.beginActivityBatch(source: .replay)
        defer { finishObservedBatch(ownsBatch) }
        let unexcluded = store.coverage.excludedPaths.subtracting(scanner.excludedPaths)
        var retry = store.coverage.retryPaths.filter { !scanner.isExcluded($0.key) }
        let vanished = retry.filter { scanner.hasVanished(ScanIssue(path: $0.key, code: $0.value), under: store.rootPath) }
        guard verifyRootLocked() else { throw MonitoringError.rootUnavailable(store.rootPath) }
        for path in vanished.keys {
            store.remove(at: path)
            retry[path] = nil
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
                if !isCoverageDenial(error, under: store.rootPath) { restartReplay = .unavailable }
                recordFailure(error, under: store.rootPath)
            }
        }
        store.finishActivityBatch(ownsBatch)
        let events = retry.keys.map {
            FileSystemEvent(path: $0, flags: UInt32(kFSEventStreamEventFlagMustScanSubDirs), eventID: 0)
        }
        processLocked(events, allowDeferral: false, allowFullRebuild: false)
    }

    /// A just-created root can still be in the system's coalescing window when a watch starts.
    /// Verify the short registration boundary for small trees without polling in steady state.
    private func verifyNewRootAfterRegistration() {
        let root = store.rootPath
        guard watcher is FSEventsWatcher, store.recordCount <= 256, root != "/" else { return }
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

    var isBrowsing: Bool { queue.sync { browsedDirectory != nil } }

    public func setBrowsedDirectory(_ path: String?, onChange: @escaping @Sendable (UInt64) -> Void) {
        queue.async { [weak self] in
            guard let self, suspension == nil, path != browsedDirectory?.path else { return }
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
            browsedDirectory = BrowsedDirectoryWatcher(path: path, diagnostics: diagnosticRecorder, readers: readers, changed: { [weak self] observation, listing in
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
                    return (compared ? self.store.presentationRevision : nil, ProcessInfo.processInfo.systemUptime - start, cpu)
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
        try? stop(installBase: true)
    }

    package func stopKeepingIndex() throws {
        queue.sync { isClosed = true }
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
            suspensionGeneration &+= 1
            var began = DiagnosticsEvent(category: "stop_begin")
            began.queueWaitMilliseconds = (started - requested) * 1000
            diagnostics?.record(began)
            browsedDirectory?.cancel()
            browsedDirectory = nil
            streamGeneration &+= 1
            resetHistoryTail()
            cancelLossReplay()
            watcher?.stop()
            watcher = nil
            status.isWatching = false
            cancelAllocationPreparation()
            cancelCloneWork()
            workGeneration &+= 1
            initialPreview = nil
            progressHandler = nil
            rebuildCancellation?.cancel()
            rebuildCancellation = nil
            cancelCalibrationLocked()
            activeRecoveryGeneration = nil
            recoveryPressure = RecoveryPressure()
            if unverifiedLoss { store.invalidateEventCursor() }
            recoveryEvents.removeAll()
            recoveryNeedsRestart = false
            recoveryRequested = false
            pendingEvents.removeAll()
            coalescing = nil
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
                adoptWrittenDelta()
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
                diagnostics?.record(event, preserve: true)
            }
            do { try flushCheckpointLocked(installBase: installBase, committedBase: committedBase) }
            catch {
                status.indexWriteIssue = CheckpointIssue(error)
                throw error
            }
        }
    }

    /// Records an append whose worker is about to be cut off, possibly while it
    /// was still loading the log again.
    private func adoptWrittenDelta() {
        guard let checkpoint = inFlightCheckpoint, case .delta = checkpoint.commit.withLock({ $0 }) else { return }
        _ = adoptCheckpointForTermination(checkpoint)
        inFlightCheckpoint = nil
    }

    private func adoptCheckpointForTermination(_ checkpoint: InFlightCheckpoint)
        -> (MappedBinaryBase, IndexStore.SaveChanges)? {
        guard checkpoint.url == snapshotURL, checkpoint.generation == saveGeneration,
              let commit = checkpoint.commit.withLock({ $0 }) else { return nil }
        switch commit {
        case .delta(let pending, let writeMilliseconds):
            completeDeltaSave(pending, revision: checkpoint.revision, writeMilliseconds: writeMilliseconds)
            return nil
        case .full(let result):
            lastSavedEventID = checkpoint.eventID
            lastSavedRevision = checkpoint.revision
            lastSaveTime = Date()
            didSaveCheckpoint()
            recordSaveDiagnostics(writeMilliseconds: result.writeMilliseconds, mapMilliseconds: result.mapMilliseconds,
                                  revision: checkpoint.revision, bytes: result.base.byteCount, installed: false,
                                  installReason: "termination")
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

    // MARK: Calibration

    /// Screen a routine local candidate without publishing rows, touching the
    /// replay fence or changing calibration timestamps. A stale screen is
    /// discarded, never interpreted as evidence for an addition or deletion.
    package func inspectDirectory(_ directory: FileMetadata, phase: Int) -> DirectoryInspectionResult {
        let path = directory.path
        func cancelled() -> Bool { Task.isCancelled || !allowsAutomaticDiskIO }
        func ready() -> Bool {
            status.isWatching && status.eventQueueCaughtUp && suspension == nil &&
            !isClosed && !isTerminating && !unverifiedLoss && !awaitingEvents &&
            !hasUnsettledEventWork && !saveInProgress && calibrationWork == nil
        }
        guard !cancelled() else { return .interrupted }
        let start = queue.sync { () -> (UInt64, MappedBinaryBase?, RootIdentity, UInt64, Bool)? in
            guard ready(), let root, status.pendingVerificationSince == nil,
                  path != store.rootPath, PathRules.contains(path, under: store.rootPath),
                  directory.kind == .directory, directory.identity.deviceID == root.directory.deviceID,
                  !scanner.isExcluded(path), directory.flags & UInt32(SF_DATALESS) == 0,
                  store.identity(atPath: path) == directory.identity, let totals = store.totals(at: path)
            else { return nil }
            return (store.revision, store.base, root, streamGeneration, totals.fileCount >= DirectoryInspection.minimumFiles)
        }
        guard let (revision, base, identity, generation, large) = start else { return .interrupted }
        guard large else { return .needsCalibration }
        func current() -> Bool {
            ready() && generation == streamGeneration && root == identity && store.revision == revision &&
            store.base === base && status.pendingVerificationSince == nil
        }
        guard !cancelled(), readRoot(store.rootPath) == identity else { return .interrupted }
        func fallback() -> DirectoryInspectionResult {
            guard !cancelled(), queue.sync(execute: current) else { return .interrupted }
            return .needsCalibration
        }
        let started = ProcessInfo.processInfo.systemUptime
        let fd = path.withCString { open($0, O_RDONLY | O_DIRECTORY | O_CLOEXEC | O_NOFOLLOW_ANY) }
        guard fd >= 0 else { return errno == ELOOP ? .interrupted : fallback() }
        defer { close(fd) }
        let reader = fcntl(fd, F_DUPFD_CLOEXEC, 0)
        guard reader >= 0 else { return .interrupted }
        var inspection = DirectoryInspection(directory: directory, phase: phase)
        guard inspection.read(reader, scanner: scanner, cancelled: cancelled) else {
            return fallback()
        }
        let count = inspection.entries.count
        repeat {
            guard !cancelled() else { return .interrupted }
            let matched = queue.sync { current() ? store.compareInspection(&inspection) : nil }
            guard let matched else { return .interrupted }
            guard matched else { return fallback() }
        } while (inspection.next ?? -1) >= 0
        guard inspection.verifyFiles(fd, cancelled: cancelled) else {
            return fallback()
        }
        var stamp = stat()
        guard !cancelled(), fstat(fd, &stamp) == 0, inspection.matchesDirectory(stamp),
              readRoot(store.rootPath) == identity,
              let final = try? scanner.metadata(atNormalizedPath: path), directory.isSemanticallyEqual(to: final),
              queue.sync(execute: current) else { return .interrupted }
        if let diagnostics {
            var event = DiagnosticsEvent(category: "directory_inspection")
            event.records = count
            event.details["metadataProbes"] = String(inspection.probeCount)
            event.durationMilliseconds = (ProcessInfo.processInfo.systemUptime - started) * 1000
            diagnostics.record(event)
        }
        return .unchanged
    }

    /// Compares the next piece of the subtree at `path` with the disk and
    /// blocks until the result is installed. Events and saves continue.
    package func calibrateSegment(under path: String? = nil, after cursor: CalibrationCursor? = nil,
                                  recordLimit: Int? = nil) -> CalibrationStep {
        let target = path.map(PathRules.normalize) ?? store.rootPath
        guard PathRules.contains(target, under: store.rootPath), !scanner.isExcluded(target) else { return .finished }
        var limit = recordLimit ?? CalibrationSegment.recordLimit
        var work: CalibrationWork?
        let refused = queue.sync { () -> CalibrationStep? in
            guard !isTerminating, !isClosed else { return .stopped }
            guard suspension == nil, calibrationWork == nil, !saveInProgress, !deepWorkInProgress, deepWorkQueue.isEmpty,
                  activeRecoveryGeneration == nil, !unverifiedLoss, !awaitingEvents else { return .waiting }
            if let hint = reducedCalibration, hint.target == target, hint.cursor == cursor {
                // Reserve headroom for replacements and unindexed additions.
                limit = min(limit, max(1, calibrationDifferenceLimit / 4))
            } else {
                reducedCalibration = nil
            }
            guard let segment = store.nextCalibrationSegment(under: target, after: cursor, limit: limit) else {
                guard cursor == nil else { return .finished }
                return .failed(ScanError.posix(operation: "calibration", path: target, code: ENOENT))
            }
            if cursor == nil { relistedDirectories = [] }
            work = CalibrationWork(segment, in: store)
            calibrationWork = work
            return nil
        }
        guard var work else { return refused ?? .finished }
        let started = ProcessInfo.processInfo.systemUptime
        let lastRoot = work.segment.next.path
        let measure = diagnostics?.isEnabled == true
        let startReads = measure ? ProcessSample().reads : nil
        var read = Result { try readCalibrationSegment(work) }
        let endReads = measure ? ProcessSample().reads : nil
        work.scanReadBytes = ProcessSample.delta(startReads, endReads).flatMap {
            ProcessSample.delta(work.comparisonReadBytes ?? 0, $0)
        }
        if let count = work.overflowRecords {
            // Discard the private comparison before reading again. Never
            // publish a prefix of it or advance over the unchecked siblings.
            let retry: CalibrationWork? = queue.sync {
                guard calibrationWork === work else { return nil }
                store.discardSubtreeComparison()
                let root = work.segment.roots[0]
                let listing = CalibrationSegment(base: root, scope: .listing,
                    next: CalibrationCursor(path: root, includesChildren: false))
                let next = CalibrationWork(listing, in: store)
                next.overflowRecords = count
                next.comparisonMilliseconds = work.comparisonMilliseconds
                calibrationWork = next
                return next
            }
            if let retry {
                retry.groupedParents = work.groupedParents
                retry.scanReadBytes = work.scanReadBytes
                retry.comparisonReadBytes = work.comparisonReadBytes
                work = retry
                read = Result { try readCalibrationSegment(retry) }
                if measure { work.retryReadBytes = ProcessSample.delta(endReads, ProcessSample().reads) }
            }
        }
        let queued = ProcessInfo.processInfo.systemUptime
        return queue.sync {
            let installing = ProcessInfo.processInfo.systemUptime
            if work.segment.base == store.rootPath, case .success(.replaced) = read, calibrationWork === work {
                calibrationWork = nil
                scheduleDeepWork()
                return .failed(ScanError.posix(operation: "calibration", path: store.rootPath, code: ENOENT))
            }
            let installReads = measure ? ProcessSample().reads : nil
            var result = installCalibrationSegment(work, read)
            let following = store.nextCalibrationSegment(under: target, after: result.next, limit: limit)
            result.isLast = following == nil
            if result.installed, work.overflowRecords != nil || reducedCalibration != nil {
                // Return to normal sizing as soon as the walk leaves the
                // original group. Compare components in the planner's order.
                let end = reducedCalibration?.lastRoot ?? lastRoot
                if let first = following?.roots.first,
                   PathRules.contains(first, under: end) ||
                    first.split(separator: "/").lexicographicallyPrecedes(end.split(separator: "/")) {
                    reducedCalibration = (target, result.next, end)
                } else {
                    reducedCalibration = nil
                }
            }
            result.duration = ProcessInfo.processInfo.systemUptime - started
            recordCalibration(work, read: read, result: result, queued: queued, installing: installing,
                              installReads: installReads)
            return .segment(result)
        }
    }

    private func recordCalibration(_ work: CalibrationWork, read: Result<CalibrationRead, Error>,
                                   result: CalibrationSegmentResult, queued: TimeInterval, installing: TimeInterval,
                                   installReads: UInt64?) {
        guard let diagnostics, diagnostics.isEnabled else { return }
        var event = DiagnosticsEvent(category: "calibration_segment")
        if case .success(.subtrees(let index, let progress, let comparison)) = read {
            event.records = index.recordCount
            event.details["scanMilliseconds"] = String(progress.elapsed * 1000)
            event.details["differenceWork"] = comparison.map { String($0.0.work) }
            event.details["concurrentWork"] = comparison.map { String($0.1.work) }
        }
        if let count = work.overflowRecords { event.details["overflowRecords"] = String(count) }
        guard work.overflowRecords != nil || result.duration >= 1 || (event.records ?? 0) >= comparedSegmentRecordCount || !result.installed else { return }
        let install = (ProcessInfo.processInfo.systemUptime - installing) * 1000
        event.durationMilliseconds = result.duration * 1000
        event.queueWaitMilliseconds = (installing - queued) * 1000
        event.directories = result.directories
        event.events = work.replayedEvents
        if work.matchedSegment { event.details["matchedSegment"] = "true" }
        if work.groupedParents > 0 { event.details["groupedParents"] = String(work.groupedParents) }
        event.details["scanProcessReadBytes"] = work.scanReadBytes.map(String.init)
        event.details["comparisonProcessReadBytes"] = work.comparisonReadBytes.map(String.init)
        event.details["retryProcessReadBytes"] = work.retryReadBytes.map(String.init)
        event.details["installProcessReadBytes"] = ProcessSample.delta(installReads, ProcessSample().reads).map(String.init)
        event.details["comparisonMilliseconds"] = String(work.comparisonMilliseconds)
        event.details["installMilliseconds"] = String(install)
        event.details["installRoute"] = work.installRoute
        event.details["replayMilliseconds"] = String(work.replayMilliseconds)
        event.details["installed"] = String(result.installed)
        event.details["covered"] = String(result.covered)
        diagnostics.record(event, preserve: install >= 1000)
    }

    private func readCalibrationSegment(_ work: CalibrationWork) throws -> CalibrationRead {
        readers.enter()
        defer { readers.leave() }
        let segment = work.segment
        var scanner = scanner.limitingWorkers(to: Self.backgroundScanWorkerLimit)
        scanner.cancellation = work.cancellation
        guard let base = try scanner.metadata(at: segment.base), base.kind == .directory,
              scanner.canDescend(into: base, from: store.rootPath) else { return .replaced }
        if segment.scope == .listing {
            return .listing(PreparedListing(directory: base, records: try scanner.prefetchDirectory(
                base, limit: .max, cancellation: work.cancellation)))
        }
        if case .children = segment.scope { scanner.selectedChildren = work.roots }
        scanner.indexRoot = store.rootPath
        scanner.groupCalibrationReads = work.canGroup && workBudget.limits.decodedBytes > 8 * 1024 * 1024
        scanner.groupedReadObserver = { work.groupedParents = $0 }
        let (replacement, progress) = try scanner.buildReplacementIndex(root: segment.base)
        guard replacement.recordCount >= comparedSegmentRecordCount, progress.issues.isEmpty,
              segment.roots.allSatisfy({ replacement.identity(atPath: $0) != nil }),
              let (baseline, concurrent) = queue.sync(execute: {
                  calibrationWork === work ? store.beginSubtreeComparison(covering: work.roots) : nil
              }) else { return .subtrees(replacement, progress, comparison: nil) }
        let comparing = ProcessInfo.processInfo.systemUptime
        let before = diagnostics?.isEnabled == true ? ProcessSample().reads : nil
        defer {
            work.comparisonMilliseconds = (ProcessInfo.processInfo.systemUptime - comparing) * 1000
            if let before { work.comparisonReadBytes = ProcessSample.delta(before, ProcessSample().reads) }
        }
        calibrationComparisonObserver?()
        let differences = baseline.beginSaveChanges(limit: calibrationDifferenceLimit)
        if work.groupedParents > 0, baseline.matchesCalibrationChildren(
            replacement, roots: segment.roots, cancellation: work.cancellation
        ) {
            work.matchedSegment = true
            // Keep concurrent mutations and event replay on the normal install path.
            return .subtrees(replacement, progress, comparison: (differences, concurrent))
        }
        if work.cancellation.isCancelled { throw ScanError.cancelled }
        guard baseline.reconcileSubtrees(from: replacement, at: segment.roots, whileRecording: differences) else {
            if !differences.isValid {
                work.overflowRecords = replacement.recordCount
                // Drop the replacement on the worker before requesting a
                // fresh listing. Cancelled work cannot reach installation.
                throw ScanError.posix(operation: "calibration differences", path: segment.base, code: EOVERFLOW)
            }
            work.installRoute = "comparisonFailed"
            return .subtrees(replacement, progress, comparison: nil)
        }
        return .subtrees(replacement, progress, comparison: (differences, concurrent))
    }

    private func installCalibrationSegment(_ work: CalibrationWork, _ read: Result<CalibrationRead, Error>) -> CalibrationSegmentResult {
        var result = CalibrationSegmentResult(next: work.segment.next)
        guard calibrationWork === work else { return result }
        calibrationWork = nil
        defer {
            store.discardSubtreeComparison()
            scheduleDeepWork()
        }
        let segment = work.segment
        guard !work.cancellation.isCancelled, !unverifiedLoss, !work.journal.didPrune,
              store.identity(atPath: segment.base) == work.baseIdentity else { return result }
        // Live events are already applied. If their comparison journal was
        // invalidated, leave the cursor here for the normal background retry.
        // No part of the stale scan has been published or posted to history.
        if case .success(.subtrees(_, _, let comparison?)) = read, !comparison.1.isValid {
            work.installRoute = "retryInvalidatedComparison"
            return result
        }
        func allocated() -> Int64 { store.totals(at: store.rootPath)?.allocatedSize ?? 0 }
        let before = allocated()
        // Scans that wait for this segment read their directories again anyway.
        let waiting = Set(deepWorkQueue)
        let events = work.journal.drain().events.filter { !ReconciliationPlanner.covers($0.path, roots: waiting) }
        // The replay belongs to the same batch, so a change that the scan
        // missed is not recorded as undone and made again.
        let ownsBatch = store.beginActivityBatch(source: .calibration)
        defer { finishObservedBatch(ownsBatch) }
        var directories = 1
        let (failure, sources) = store.recordingMoveSources { () -> Error? in
            do {
                switch try read.get() {
                case .replaced:
                    work.installRoute = "replaced"
                    try reconcileLocked(path: segment.base, deep: false)
                case .listing(let listing):
                    work.installRoute = work.overflowRecords == nil ? "listing" : "overflowListing"
                    try reconcileLocked(path: segment.base, deep: false, prepared: listing)
                    clearIssues { path in
                        PathRules.parentOfNormalizedPath(path) == segment.base && store.kind(at: path) != .directory
                    }
                    if store.coverage.retryPaths[segment.base] != nil { relistedDirectories.insert(segment.base) }
                case .subtrees(let replacement, let progress, let comparison):
                    directories = progress.directoriesVisited
                    try installCalibratedSubtrees(work, from: replacement, issues: progress.issues, comparison: comparison,
                                                  events: events, waiting: waiting)
                }
                return nil
            } catch { return error }
        }
        if let failure { recordFailure(failure, under: segment.base) }
        guard suspension == nil else { return result }
        let replayStarted = ProcessInfo.processInfo.systemUptime
        let replay = events + movedAgain(sources, outside: work.roots)
        if !replay.isEmpty { processLocked(replay, allowDeferral: false, allowFullRebuild: false) }
        work.replayedEvents = replay.count
        work.replayMilliseconds = (ProcessInfo.processInfo.systemUptime - replayStarted) * 1000
        result.installed = true
        result.covered = failure == nil
        result.error = failure
        result.directories = directories
        result.deviation = abs(allocated() - before)
        result.revision = store.revision
        scheduleSaveLocked()
        return result
    }

    private func installCalibratedSubtrees(_ work: CalibrationWork, from replacement: IndexStore, issues: [ScanIssue],
                                           comparison: (IndexStore.SaveChanges, IndexStore.SaveChanges)?,
                                           events: [FileSystemEvent], waiting: Set<String>) throws {
        if work.segment.scope != .subtree, let issue = issues.first(where: { $0.path == work.segment.base }) {
            throw ScanError.posix(operation: "calibration", path: issue.path, code: issue.code)
        }
        for issue in issues where issue.code != ENOENT && issue.code != ENOTDIR {
            replacement.preserveSubtree(from: store, at: issue.path)
        }
        // A root that changed belongs to newer events, and a waiting scan will read its root itself.
        let current = work.segment.roots.filter {
            store.identity(atPath: $0) == work.identities[$0] && !ReconciliationPlanner.covers($0, roots: waiting)
        }
        let newer = newerDirectories(than: replacement, in: Set(current), events: events, waiting: waiting)
        for path in newer { replacement.adoptSubtree(from: store, at: path) }
        let present = current.filter { replacement.identity(atPath: $0) != nil }
        try requireRootLocked()
        let installed: Bool
        if let (differences, concurrent) = comparison, newer.isEmpty, present.count == work.segment.roots.count {
            work.installRoute = "compared"
            installed = store.installComparedSubtrees(from: replacement, at: present, differences: differences, concurrent: concurrent,
                                                      on: queue, onFallback: { work.installRoute = $0.rawValue })
        } else {
            if work.installRoute == "skipped" { work.installRoute = comparison == nil ? "direct" : "newerDirectories" }
            installed = store.reconcileSubtrees(from: replacement, at: present, pause: queue.pause)
        }
        guard installed else {
            throw ScanError.posix(operation: "install calibration", path: work.segment.base, code: EAGAIN)
        }
        let verified = Set(present)
        clearIssues { ReconciliationPlanner.covers($0, roots: verified) }
        for issue in issues where ReconciliationPlanner.covers(issue.path, roots: verified) { recordIssue(issue) }
        for path in current where replacement.identity(atPath: path) == nil {
            try reconcileLocked(path: path, deep: false)
        }
    }

    /// Directories that arrived during the scan, or that a waiting scan will
    /// read. Installing the older result would drop or misreport their contents.
    private func newerDirectories(than replacement: IndexStore, in roots: Set<String>, events: [FileSystemEvent],
                                  waiting: Set<String>) -> [String] {
        var found = waiting.filter { ReconciliationPlanner.covers($0, roots: roots) }
        func check(_ path: String) {
            if store.identity(atPath: path) != replacement.identity(atPath: path) { found.insert(path) }
        }
        for path in Set(events.map(\.path)) where ReconciliationPlanner.covers(path, roots: roots) {
            guard let children = store.childDirectories(at: path) else { continue }
            if !roots.contains(path) { check(path) }
            for child in children { check(PathRules.join(path, child.name)) }
        }
        return found.sorted { $0.count < $1.count }
    }

    /// An installed scan can take back a file that moved elsewhere after it
    /// was read. Check the places that lost a row together with the events.
    private func movedAgain(_ sources: [String], outside roots: Set<String>) -> [FileSystemEvent] {
        Set(sources).subtracting(sources.filter { ReconciliationPlanner.covers($0, roots: roots) })
            .map { FileSystemEvent(path: $0, flags: 0, eventID: 0) }
    }

    /// Records the end of a pass over the subtree at `path`. `covered` tells whether every
    /// segment was. Returns whether the subtree is now completely verified.
    @discardableResult
    package func finishCalibration(under path: String? = nil, covered: Bool, directories: Int, duration: TimeInterval) -> Bool {
        queue.sync {
            let target = path.map(PathRules.normalize) ?? store.rootPath
            let isFull = target == store.rootPath
            if covered { clearIssues { relistedDirectories.contains($0) } }
            relistedDirectories = []
            let covered = covered && store.uncoveredPaths(under: target).isEmpty
            if isFull {
                if covered { store.setLastCalibrationDate(Date()) }
                store.coverage.excludedPaths = scanner.excludedPaths
            }
            status.lastCalibrationDate = store.lastCalibrationDate
            status.lastRebuildDurationMilliseconds = duration * 1000
            status.lastRebuildDirectoryCount = directories
            if covered { status.lastError = nil }
            status.isCaughtUp = status.eventQueueCaughtUp && !status.hasIncompleteSubtrees
            if let diagnostics {
                var event = DiagnosticsEvent(category: "calibration")
                event.records = store.recordCount
                event.directories = directories
                event.durationMilliseconds = duration * 1000
                event.issueCount = status.totalIssueCount
                event.allocatedBytes = store.totals(at: store.rootPath)?.allocatedSize
                event.details = ["scope": isFull ? "full" : "partial", "covered": String(covered)]
                diagnostics.record(event, preserve: true)
            }
            scheduleSaveLocked()
            return covered
        }
    }

    /// The newest revision that the checkpoint on disk contains.
    package func savedRevision() -> UInt64? {
        queue.sync { snapshotURL == nil ? nil : lastSavedRevision }
    }

    private func cancelCalibrationLocked() {
        calibrationWork?.cancellation.cancel()
        calibrationWork = nil
    }

    private func enqueue(_ delivered: [FileSystemEvent], generation: UInt64, historyTail: Bool = false) {
        let received = diagnostics.map { _ in ProcessInfo.processInfo.systemUptime }
        let stamp = !historyTail && externalActivity != nil ? VolumeInstant.now : nil
        queue.async {
            guard generation == self.streamGeneration else {
                var event = DiagnosticsEvent(category: "stale_events")
                event.events = delivered.count
                event.details = ["generation": String(generation)]
                self.diagnostics?.record(event)
                return
            }
            // The journal timestamps events only after this queue admits the
            // callback. Record long waits even if no directory is being viewed.
            if let received, let diagnostics = self.diagnostics {
                let admitted = ProcessInfo.processInfo.systemUptime
                if admitted - received >= 1, admitted - self.lastSlowCallbackReport >= 5 {
                    self.lastSlowCallbackReport = admitted
                    self.workBudget.noteBacklog()
                    var event = DiagnosticsEvent(category: "slow_event_callback")
                    event.queueWaitMilliseconds = (admitted - received) * 1000
                    event.details["receivedUptime"] = String(received)
                    event.details["admittedUptime"] = String(admitted)
                    event.events = delivered.count
                    diagnostics.record(event, preserve: true)
                }
            }
            // A disk that went away reports lost events. They say nothing about
            // the index, whose cursor has to stay usable until the disk returns.
            let originalRoot = self.root
            guard self.suspension == nil, delivered.allSatisfy({ $0.uncertaintyFlags == 0 }) || self.rootIsReadableLocked()
            else { return }
            // The boundary check has ended, and the main stream covers anything later.
            guard !historyTail || self.tailWatcher != nil else { return }
            var liveActivity = false
            if let stamp {
                let changed = self.externalActivity?.observe(delivered, replaying: self.awaitingHistory && !self.primaryHistoryDone,
                                                              after: self.streamCursor, received: stamp) == true
                liveActivity = changed && self.allowsAutomaticDiskIO &&
                    delivered.allSatisfy { $0.uncertaintyFlags == 0 && !$0.isUnconfirmed }
                if liveActivity { self.scheduleCloneWork() }
                if liveActivity, self.pendingVerification?.archive != nil {
                    self.retryDeferredReplayLocked(.activity, at: Date())
                    guard generation == self.streamGeneration, self.suspension == nil else { return }
                }
            }
            if let since = self.quietBoundary, liveActivity {
                // The disk was quiet at registration. Only its own next event
                // can trigger a second look at that potentially unarchived gap.
                self.quietBoundary = nil
                self.historyTailCursor = since
                self.primaryHistoryDone = true
                self.startupHistory?.primaryDoneUptime = ProcessInfo.processInfo.systemUptime
                self.status.isCaughtUp = false
                self.status.eventQueueCaughtUp = false
                self.scheduleHistoryTail(generation: generation, delay: self.externalSettleDelay)
            }
            if self.externalStream || self.resumingLiveArchive, self.historyTailCursor != nil,
               delivered.contains(where: { $0.flags & Self.historyDoneFlag != 0 }), !self.verifyReplayJournal() { return }
            // A registration tail can be extended over an older pending
            // range. It bypasses LossReplay.receive, but needs the same
            // evidence before HistoryDone may release the checkpoint.
            if historyTail, self.archiveCheck == .reading,
               delivered.allSatisfy({ $0.uncertaintyFlags == 0 }),
               delivered.contains(where: { $0.flags & UInt32(kFSEventStreamEventFlagMustScanSubDirs) != 0 }) {
                if !self.deferReplay(reason: "archiveRequiresRescan") {
                    self.abandonLossReplay(reason: "archiveRequiresRescan")
                }
                return
            }
            var delivered = delivered
            let marker = delivered.first(where: \.isUnconfirmed)
            let confirmed = marker?.eventID
            if let confirmed {
                delivered.removeAll(where: \.isUnconfirmed)
                if delivered.isEmpty {
                    self.noteDeliveryGap(after: confirmed, resumed: (marker?.flags ?? 0) & FileSystemEvent.resumedFlag != 0)
                    return
                }
            }
            // rootIsReadableLocked may adopt a replacement on this mount.
            // The previous directory's stream cannot prove its coverage.
            var incoming = self.root == originalRoot
                ? self.absorbLossLocked(delivered, confirmed: confirmed, historyTail: historyTail, received: received)
                : delivered
            if !historyTail, delivered.contains(where: { $0.uncertaintyFlags != 0 }),
               originalRoot != nil, self.root == originalRoot,
               self.deferLiveLoss(incoming, confirmed: confirmed) {
                // Drop only the uncertainty tokens. Keep ordinary events
                // delivered in the very same callback.
                incoming.removeAll { $0.uncertaintyFlags != 0 }
            }
            let now = ProcessInfo.processInfo.systemUptime
            self.recoveryPressure.receive(incoming.count, now: now)
            if self.activeRecoveryGeneration == generation,
               self.supersedeRecoveryIfNeeded(incoming, confirmed: confirmed, now: now, received: received) {
                if received != nil { self.incomingEventCount += incoming.count }
                return
            }
            let observedPath = received == nil ? nil : self.browsedDirectory?.path
            let indexStarted = observedPath.map { _ in ProcessInfo.processInfo.systemUptime }
            var events = incoming
            if historyTail {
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
                    let checked = self.archiveCheck == .reading
                    self.resetHistoryTail()
                    if checked {
                        self.archiveCheck = .draining
                    } else if self.restartReplay == .quiet {
                        // A real tail reader, never the synthetic quiet completion.
                        self.restartReplay = .primary
                    }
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
                            self.scheduleHistoryTail(generation: generation, delay: self.externalStream ? self.externalSettleDelay : 1)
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
                self.markStreamLoss(confirmed: confirmed)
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
            self.acceptLocked(batch, generation: generation)
        }
    }

    private func acceptLocked(_ batch: EventJournal.Batch, generation: UInt64) {
        if activeRecoveryGeneration == generation {
            bufferRecoveryEventsLocked(batch.events, filteredThrough: batch.filteredThrough)
            return
        }
        if let preparation = allocationPreparation {
            // As with scan recovery, retain the ordered cursor and history
            // fence without applying any changes to the checkpoint yet.
            if unverifiedLoss { preparation.cancel() }
            if pendingEvents.appendDuringStartup(batch) {
                eventOverflowCount += 1
                restartReplay = .unavailable
                if let diagnostics {
                    var event = DiagnosticsEvent(category: "event_overflow")
                    event.details = ["scope": "startup", "action": "compact", "limit": String(EventJournal.deepReplayLimit)]
                    diagnostics.record(event)
                }
            }
            return
        }
        if unverifiedLoss {
            requestRecoveryLocked(reason: "event-uncertainty", buffering: batch.events,
                                  filteredThrough: batch.filteredThrough)
            return
        }
        bufferPendingEventsLocked(batch.events, filteredThrough: batch.filteredThrough)
        schedulePendingEventsLocked(live: batch)
    }

    private func schedulePendingEventsLocked(live: EventJournal.Batch? = nil) {
        guard !pendingEvents.isEmpty, activeRecoveryGeneration == nil, !rebuildInProgress,
              !processingScheduled || coalescing != nil else { return }
        processingScheduled = true
        // One fixed deadline per small live burst. Replay, overflow, sliced
        // continuations and stream boundaries must not inherit the delay.
        let level = workBudget.level
        if level != .normal, let live, let fence = liveSliceFence,
           !pendingEvents.slicingLive, (1..<256).contains(pendingEvents.count),
           !pendingEvents.containsUncertainty, !live.events.isEmpty,
           live.events.allSatisfy({ $0.eventID > fence && !$0.isUnconfirmed && $0.flags & Self.historyDoneFlag == 0 }) {
            guard coalescing == nil else { return }
            let token = UUID()
            coalescing = token
            queue.asyncAfter(deadline: .now() + (level == .overloaded ? 0.25 : 0.04)) { [weak self] in
                guard let self, self.coalescing == token else { return }
                self.coalescing = nil
                self.processPendingLocked()
            }
            return
        }
        coalescing = nil
        queue.async { self.processPendingLocked() }
    }

    // MARK: Lost event replay

    /// Tracks the live cursor and takes over losses that the device journal can
    /// repair. Other losses go through durable deferral or full recovery.
    private func absorbLossLocked(_ events: [FileSystemEvent], confirmed: UInt64? = nil, historyTail: Bool,
                                  received: TimeInterval?) -> [FileSystemEvent] {
        let flags = events.reduce(UInt32(0)) { $0 | $1.uncertaintyFlags }
        let recovering = activeRecoveryGeneration != nil
        guard flags == 0 || (flags == LossReplay.repairable && archivedEventClock != nil
                             && !recoveryPressure.waiting && !recoveryPressure.invalidated
                             && (recovering || !unverifiedLoss)) else { return events }
        let now = ProcessInfo.processInfo.systemUptime
        if flags != 0 {
            var origin = streamTrail.point(beforeLossAt: now, confirmed: confirmed, policy: lossReplayPolicy)
            // During startup the replay also takes over checking the boundary
            // between the archived and the live events.
            if let historyTailCursor, historyTail || historyTailCursor < origin.cursor {
                origin = .init(cursor: historyTailCursor, date: streamTrail.start.date)
            }
            guard openLossReplay(from: origin, received: received) else { return events }
            if verificationMarker != nil, !awaitingHistory {
                replayHints.collect(events, root: store.rootPath, now: now)
            }
            resetHistoryTail()
            if historyTail { return [] }
        }
        guard !historyTail else { return events }
        for event in events where event.flags & Self.historyDoneFlag == 0 {
            streamCursor = max(streamCursor, event.eventID)
        }
        if flags == 0, lossReplay == nil {
            streamTrail.record(streamCursor, now: now, policy: lossReplayPolicy)
        }
        // With no boundary check left, only the replay can end the startup history.
        let replayEndsHistory = archivedEventClock != nil && historyTailCursor == nil
        let ignored = LossReplay.repairable | (replayEndsHistory ? Self.historyDoneFlag : 0)
        guard events.contains(where: { $0.flags & ignored != 0 }) else { return events }
        return events.filter { $0.flags & ignored == 0 }
    }

    /// The probe checks the stream, not individual data changes. Keep both
    /// ends of the gap and the calibration deadline even when delivery resumes.
    private func noteDeliveryGap(after confirmed: UInt64, resumed: Bool) {
        let now = ProcessInfo.processInfo.systemUptime
        let origin = streamTrail.point(beforeLossAt: now, confirmed: confirmed, policy: lossReplayPolicy)
        let date = Date()
        let idle = status.eventQueueCaughtUp && !awaitingEvents && !hasUnsettledEventWork
            && historyTailCursor == nil && !unverifiedLoss
        store.activity?.noteDeliveryGap(since: origin.date, confirmedAt: resumed && idle ? date : nil)
        status.lastLostDeliveryDate = date
        var event = DiagnosticsEvent(category: resumed ? "delivery_resumed" : "delivery_lost")
        event.eventID = confirmed
        event.details = ["since": origin.date.ISO8601Format(),
                         "probe": resumed ? "confirmed" : "missingAfterTwoJournalReads"]
        diagnostics?.record(event, preserve: true)
    }

    private func openLossReplay(from origin: LossReplay.Trail.Point, received: TimeInterval?) -> Bool {
        // A second loss cannot be discharged by verifying the first fence.
        // Let the ordinary hard-loss path retain both intervals.
        guard pendingVerification?.archive == nil else { return false }
        if let replay = lossReplay {
            guard replay.losses < replay.policy.maximumLiveLosses else { return false }
            lossReplay?.lose()
            return true
        }
        guard origin.cursor > 0, let journal = streamJournal else { return false }
        let now = ProcessInfo.processInfo.systemUptime
        lossReplaySince = origin.date
        replayHints = repairHints
        lossReplay = LossReplay(from: origin.cursor, journal: journal, policy: lossReplayPolicy, now: now)
        // The net change will be exact, but not the time of each lost change.
        store.activity?.markHistoryUnavailable(since: origin.date)
        // A checkpoint taken before the replay ends has to resume in front of it.
        store.limitEventCursor(to: origin.cursor)
        restartReplay = .unavailable
        status.isCaughtUp = false
        status.eventQueueCaughtUp = false
        recordLossReplay("loss_replay_start", queueWait: received.map { (now - $0) * 1000 })
        settleLossReplay()
        return true
    }

    private func recordLossReplay(_ category: String, reason: String? = nil, queueWait: Double? = nil) {
        guard let diagnostics, let replay = lossReplay else { return }
        var event = DiagnosticsEvent(category: category)
        event.eventID = replay.from
        event.events = replay.replayed
        event.durationMilliseconds = (ProcessInfo.processInfo.systemUptime - replay.openedAt) * 1000
        event.queueWaitMilliseconds = queueWait
        event.details = ["attempts": String(replay.attempt), "losses": String(replay.losses),
                         "fence": String(replay.fence ?? 0)]
        event.details["reason"] = reason
        if let wait = replay.archiveWait {
            event.details["archiveChecks"] = String(wait.checks)
            event.details["lastArchiveCursor"] = wait.last.map(String.init)
            event.details["archiveRegressed"] = String(wait.regressed)
        }
        diagnostics.record(event, preserve: true)
    }

    private func cancelLossReplay() {
        lossGeneration &+= 1
        lossWatcher?.stop()
        lossWatcher = nil
        lossReplay = nil
        lossReplaySince = nil
        replayHints = LocalRepairHints()
    }

    private func scheduleLossReplay(after delay: TimeInterval, _ body: @escaping (IndexController) -> Void) {
        let generation = lossGeneration
        queue.asyncAfter(deadline: .now() + delay) { [weak self] in
            guard let self, self.lossGeneration == generation, self.lossReplay != nil else { return }
            body(self)
        }
    }

    private func settleLossReplay() {
        scheduleLossReplay(after: lossReplayPolicy.settle) {
            $0.lossReplay?.settle(at: $0.streamCursor)
            $0.readLossReplay()
        }
    }

    private func readLossReplay(continuing: Bool = false) {
        guard let replay = lossReplay, let fence = replay.fence, let archivedEventClock else { return }
        if externalStream, !verifyRootLocked() { return }
        if replay.deferred && workBudget.pausesMaintenance {
            finishDeferredReplay(reason: "retryPaused", waitingForArchive: restartReplay == .deferred)
            return
        }
        let journal = readJournalID(store.rootPath)
        guard journal == nil || journal == replay.journal else {
            abandonLossReplay(reason: "journalChanged")
            return
        }
        let now = ProcessInfo.processInfo.systemUptime
        let archived = journal == nil ? nil : archivedEventClock()
        if replay.deferred {
            guard let archived, archived >= fence else {
                failReplayRead(reason: "archiveRegressed")
                return
            }
            startLossReader(replay)
            return
        }
        var wait = (continuing ? replay.archiveWait : nil) ?? LossReplay.ArchiveWait(started: now)
        let limit = externalStream ? min(externalArchiveWait, replay.policy.maximumWait) : replay.policy.maximumWait
        let canDefer = (allowsDeferredReplay || externalStream) && !awaitingHistory && historyTailCursor == nil
            && verificationMarker != nil && activeRecoveryGeneration == nil && replay.losses == 1
            && replay.attempt == 0 && replay.journal == indexJournal
            && status.pendingVerificationSince == nil && !unverifiedLoss && fence > replay.from
            && archived.map { $0 >= replay.from } == true
        let delay = wait.next(now: now, archived: archived, policy: replay.policy, limit: limit, canDefer: canDefer)
        lossReplay?.archiveWait = wait
        guard let archived, archived >= fence else {
            // After the first valid external sample wait for an actual
            // change, even when the archive is far behind the fence.
            if canDefer, !wait.regressed, let archived, externalStream || delay == nil || workBudget.pausesMaintenance {
                let boundary = PendingVerification.ArchiveBoundary(journal: replay.journal, since: replay.from,
                                                                   through: fence, liveObserved: archived)
                if deferReplay(reason: "liveArchiveLag", archive: boundary) { return }
            }
            guard let delay else {
                failReplayRead(reason: "archiveTimeout")
                return
            }
            scheduleLossReplay(after: delay) { $0.readLossReplay(continuing: true) }
            return
        }
        startLossReader(replay)
    }

    private func startLossReader(_ replay: LossReplay) {
        if replay.deferred && replay.remainingReadTime(at: ProcessInfo.processInfo.systemUptime) <= 0 {
            failReplayRead(reason: "readTimeout")
            return
        }
        lossGeneration &+= 1
        let generation = lossGeneration
        lossReplay?.beginAttempt()
        let reader = makeWatcher(store.rootPath, replay.from, latency) { [weak self] events in
            self?.queue.async { self?.receiveLossReplay(events, generation: generation) }
        }
        lossWatcher = reader
        guard reader.start() else {
            if replay.deferred && externalStream {
                failReplayRead(reason: "externalReaderStartFailed")
                return
            }
            if let outcome = lossReplay?.stall() { continueLossReplay(outcome) }
            return
        }
        if replay.deferred { checkDeferredReader() }
        else { scheduleLossReplay(after: replay.policy.maximumWait) { $0.failReplayRead(reason: "readTimeout") } }
    }

    private func checkDeferredReader() {
        guard let replay = lossReplay else { return }
        let remaining = replay.remainingReadTime(at: ProcessInfo.processInfo.systemUptime)
        guard remaining > 0 else {
            failReplayRead(reason: "readTimeout")
            return
        }
        scheduleLossReplay(after: remaining) { $0.checkDeferredReader() }
    }

    private func receiveLossReplay(_ events: [FileSystemEvent], generation: UInt64) {
        guard generation == lossGeneration, lossReplay != nil else { return }
        if parkInactiveExternalReader() { return }
        let unsafe = UInt32(kFSEventStreamEventFlagRootChanged | kFSEventStreamEventFlagEventIdsWrapped)
        guard !events.contains(where: { $0.flags & unsafe != 0 }) else {
            abandonLossReplay(reason: "invalidReplayIdentity")
            return
        }
        guard let (accepted, outcome) = lossReplay?.receive(events) else { return }
        if outcome != .unusable, !accepted.isEmpty {
            lossReplayObserver?(accepted)
            acceptLocked(prepareEvents(accepted), generation: streamGeneration)
            // Draining an oversized batch can start a full scan.
            guard generation == lossGeneration else { return }
        }
        continueLossReplay(outcome)
    }

    private func continueLossReplay(_ outcome: LossReplay.Outcome) {
        guard outcome != .reading else { return }
        lossGeneration &+= 1
        lossWatcher?.stop()
        lossWatcher = nil
        switch outcome {
        case .reading: break
        case .unusable: failReplayRead(reason: "unreadable")
        case .retry:
            if lossReplay?.deferred == true && (externalStream || workBudget.pausesMaintenance) {
                // The original range remains durable, including any part of
                // this attempt not yet applied to the index.
                finishDeferredReplay(reason: "retryPaused", waitingForArchive: restartReplay == .deferred)
                return
            }
            let delay = lossReplay.map { $0.stalls == 0 ? 0 : min($0.policy.maximumPoll, $0.policy.firstPoll * Double($0.stalls)) } ?? 0
            scheduleLossReplay(after: delay) { $0.readLossReplay() }
        case .complete:
            // A replacement can occur after opening the reader but before
            // HistoryDone. Never commit a cursor for another journal.
            guard let expected = lossReplay?.journal, readJournalID(store.rootPath) == expected else {
                abandonLossReplay(reason: "journalChangedDuringReplay")
                return
            }
            guard verifyRootLocked() else { return }
            if lossReplay?.advance() == true {
                settleLossReplay()
                return
            }
            guard let replay = lossReplay, let fence = replay.fence else { return }
            recordLossReplay("loss_replay_done")
            // Everything up to the fence is now covered.
            if replay.deferred {
                guard let clock = archivedEventClock, clock() >= fence else {
                    failReplayRead(reason: "archiveRegressed")
                    return
                }
                // The live stream has its own later trail. Do not move it
                // back to the old range or treat HistoryDone as a save.
                if archiveCheck == .reading { archiveCheck = .draining }
                latestReceivedEventID = max(latestReceivedEventID, fence)
            } else {
                streamTrail = LossReplay.Trail(start: fence, date: replay.fenceDate)
            }
            lossReplay = nil
            lossReplaySince = nil
            replayHints = LocalRepairHints()
            if awaitingHistory {
                awaitingHistory = false
                hasEscalatedCatchupWork = false
            }
            if allocationPreparation != nil {
                // Even an empty replay must wait for startup coverage before
                // confirming its cursor or closing the restart gap.
                acceptLocked(.init(filteredThrough: replay.from), generation: streamGeneration)
                return
            }
            guard activeRecoveryGeneration == nil, !processingScheduled || pendingEvents.isEmpty else { return }
            // The range can turn out to hold no events for this root.
            latestReceivedEventID = max(latestReceivedEventID, replay.from)
            if finishEventCursorLocked(through: latestReceivedEventID) {
                store.activity?.caughtUp()
                if replay.deferred { verifyStartupReplayIfReady() }
                scheduleSaveLocked()
            }
        }
    }

    /// Neither the watchdog nor a late replay delivery is a live change.
    /// Leave the original marker intact for the next admissible callback.
    private func parkInactiveExternalReader() -> Bool {
        guard lossReplay?.deferred == true, externalStream, !allowsAutomaticDiskIO else { return false }
        recordLossReplay("loss_replay_deferred", reason: "externalIdle")
        cancelLossReplay()
        archiveCheck = nil
        restartReplay = .unavailable
        if finishEventCursorLocked(through: latestReceivedEventID) {
            store.activity?.caughtUp()
            scheduleSaveLocked()
        }
        return true
    }

    private func failReplayRead(reason: String) {
        if parkInactiveExternalReader() { return }
        guard verifyRootLocked() else { return }
        if lossReplay?.deferred == true, readJournalID(store.rootPath) == streamJournal,
           requireCalibrationForArchive(reason: reason) {
            finishDeferredReplay(reason: reason)
            return
        }
        // A failed secondary reader says nothing about the live stream's
        // health. Never relax initial coverage, rebuilds or journal changes.
        if !awaitingHistory, historyTailCursor == nil, let replay = lossReplay,
           replay.journal == streamJournal, deferReplay(reason: reason) { return }
        abandonLossReplay(reason: reason)
    }

    private func abandonLossReplay(reason: String) {
        recordLossReplay("loss_replay_abandoned", reason: reason)
        markStreamLoss()
        if let preparation = allocationPreparation {
            // The waiting start owns the transition to recovery. Replacing
            // its stream here would make it close the new watcher as stale.
            preparation.cancel()
            return
        }
        requestRecoveryLocked(reason: "event-uncertainty", context: ["replayFailure": reason])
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

    private var liveSliceFence: UInt64? {
        guard suspension == nil, !awaitingEvents, restartReplay != .primary, !deepWorkInProgress,
              deepWorkQueue.isEmpty, !unverifiedLoss else { return nil }
        return activityResumeFence
    }

    /// Split file-only bursts by identity, never by the relative order of
    /// rename flags. Keep both ends of each move in one activity transaction.
    /// Empty destinations and vanished sources must agree with the live index.
    private func selectIndependentFiles(_ events: [String: FileSystemEvent], limit: Int) -> [String: FileMetadata?]? {
        let started = diagnostics.map { _ in ProcessInfo.processInfo.systemUptime }
        defer {
            if let started, ProcessInfo.processInfo.systemUptime - started >= 0.05 {
                diagnostics?.recordStage("event_file_selection", since: started)
            }
        }
        let renamed = UInt32(kFSEventStreamEventFlagItemRenamed)
        let removed = UInt32(kFSEventStreamEventFlagItemRemoved)
        guard let device = rootDevice else { return nil }
        var reads: [String: FileMetadata?] = [:]
        var parents = Set<String>()
        func knownParent(_ path: String) -> Bool {
            guard path != store.rootPath, let parent = PathRules.parentOfNormalizedPath(path) else { return false }
            guard parents.insert(parent).inserted else { return true }
            return store.kind(at: parent) == .directory && store.identity(atPath: parent)?.deviceID == device
        }
        // Scattered point lookups across many cold directories can evict
        // each other's compressed blocks. Leave those to the grouped reader.
        if store.base != nil {
            for path in events.keys {
                guard knownParent(path), parents.count <= MappedBinaryBase.cachedBlocksPerColumn else { return nil }
            }
        }
        do {
            for (path, event) in events {
                if reads.count == limit { break }
                // An independent removal might be the source of an
                // unconfirmed move. Like the ordinary batch, resolve all
                // surviving paths first and leave removals in the journal.
                if event.flags & removed != 0 || reads[path] != nil { continue }
                guard knownParent(path) else { return nil }
                if event.flags & renamed != 0 {
                    guard reads.count + 2 <= limit else { break }
                    // An occupied name may be a source or part of a cycle.
                    // Select it only through a verified, new destination.
                    if store.identity(atPath: path) != nil { continue }
                    guard let file = try scanner.metadata(atNormalizedPath: path),
                          file.kind == .file, file.linkCount == 1, file.identity.deviceID == device,
                          let row = store.identityID(for: file.identity), store.isLive(row) else { return nil }
                    let source = store.path(of: row)
                    guard let old = events[source], old.flags & renamed != 0, reads[source] == nil,
                          knownParent(source), store.singleFileIdentity(at: source) == file.identity,
                          try scanner.metadata(atNormalizedPath: source) == nil else { return nil }
                    reads[source] = .some(nil)
                    reads[path] = file
                } else {
                    guard let prior = store.singleFileIdentity(at: path), prior.deviceID == device,
                          let file = try scanner.metadata(atNormalizedPath: path),
                          file.kind == .file, file.linkCount == 1, file.identity == prior else { return nil }
                    reads[path] = file
                }
            }
        } catch {
            // Let the normal planner classify and report errors.
            return nil
        }
        return reads.isEmpty ? nil : reads
    }

    private func processPendingLocked() {
        startDueSaveIfPossible()
        guard activeRecoveryGeneration == nil, !rebuildInProgress else {
            processingScheduled = false
            return
        }
        let pruned = pendingEvents.didPrune
        let continuing = pendingEvents.slicingLive
        if pruned { restartReplay = .unavailable; archiveCheck = nil }
        let batch = pendingEvents.drainLive(liveAfter: liveSliceFence, retryPaths: store.coverage.retryPaths,
                                            selectFiles: selectIndependentFiles)
        beginPendingMinuteSlice()
        // Earlier slices touched these parents themselves. Treating that as
        // a new burst would defer their remaining siblings for a full second.
        processLocked(batch.events, filteredThrough: batch.filteredThrough, earlierSliceFailed: batch.earlierSliceFailed,
                      allowDeferral: !batch.isUpdateSlice, allowFullRebuild: !pruned && !continuing && !pendingEvents.slicingLive,
                      fileReads: batch.fileReads, oldestEventDate: batch.oldestEventDate)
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
            let original = root
            let uncertain = events.contains { $0.uncertaintyFlags != 0 }
            guard suspension == nil, !uncertain || rootIsReadableLocked() else { return }
            var events = events
            if uncertain, original != nil, original == root, deferLiveLoss(events, confirmed: nil) {
                events.removeAll { $0.uncertaintyFlags != 0 }
            }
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
        nextCalibrationCandidates(priority: priority, maximumRecords: .max)
    }

    package func nextCalibrationCandidates(priority: [String], maximumRecords: Int64)
        -> [(metadata: FileMetadata, allocatedSize: Int64)] {
        withStore { store in
            if calibrationCursor >= store.count { calibrationCursor = 0 }
            let end = min(store.count, calibrationCursor + 4096)
            defer { calibrationCursor = end }
            let recent = priority.compactMap { path -> (metadata: FileMetadata, allocatedSize: Int64)? in
                guard let totals = store.totals(at: path),
                      totals.fileCount + totals.directoryCount <= maximumRecords,
                      let metadata = store.record(at: path) else { return nil }
                return (metadata, totals.allocatedSize)
            }
            return recent + store.calibrationCandidates(in: calibrationCursor..<end, maximumRecords: maximumRecords)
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
                  !scanner.isExcluded(expected.path), store.indexedRecord(at: expected.path) == expected else { return false }
            if let observed {
                guard observed.path == expected.path, observed.kind == .file else { return false }
                if observed.identity == expected.identity,
                   observed.allocatedSize == expected.allocatedSize, observed.logicalSize == expected.logicalSize,
                   observed.extendedFlags == expected.extendedFlags, observed.flags == expected.flags,
                   observed.linkCount == expected.linkCount, observed.cloneID == expected.cloneID,
                   observed.cloneReferenceCount == expected.cloneReferenceCount {
                    if observed.mayShareAllocation || expected.cloneID != nil {
                        guard verifyRootLocked() else { return false }
                        store.observeUnchangedReferences(observed)
                    }
                    return true
                }
            }
            guard verifyRootLocked() else { return false }
            let owner = store.beginActivityBatch(source: .allocationProbe)
            defer { store.finishActivityBatch(owner) }
            noteEventsDuringScans([FileSystemEvent(path: expected.path, flags: 0, eventID: 0)])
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
        } else if unverifiedLoss || awaitingEvents || rebuildInProgress || activeRecoveryGeneration != nil || recoveryRequested {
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
        queue.read { (store.presentationRevision, includeStatus ? statusLocked() : nil) }
    }

    private func statusLocked() -> MonitoringStatus {
        updateQueueMetricsLocked()
        var snapshot = status
        if snapshot.pendingVerificationSince != nil { snapshot.isCaughtUp = false }
        if snapshot.isWatching && !rebuildInProgress && cloneWork != nil && store.cloneReferences == nil {
            snapshot.isCheckingReferences = true
        }
        if let runningBatch {
            let age = max(0, Date().timeIntervalSince(runningBatch.oldest) * 1000)
            snapshot.pendingEventCount += runningBatch.events
            snapshot.oldestEventAgeMilliseconds = max(snapshot.oldestEventAgeMilliseconds, age)
            // An ordinary short batch should not make the status flicker.
            if age >= 1000 {
                snapshot.eventQueueCaughtUp = false
                snapshot.isCaughtUp = false
            }
        }
        if recoveryPressure.waiting {
            snapshot.recoveryRetryDelay = recoveryPressure.remaining(at: ProcessInfo.processInfo.systemUptime)
        }
        if suspension != nil { snapshot.recoveryRetryDelay = rootCheckInterval }
        snapshot.checkpointEventID = snapshotURL == nil ? nil : lastSavedEventID
        snapshot.startupHistory = startupHistory
        snapshot.historyPollMaximumDelay = historyPollMaximumDelay
        snapshot.isWaitingForStartupHistory = historyTailCursor != nil && primaryHistoryDone && !hasUnsettledEventWork
        if snapshot.lastError == nil, let issue = snapshot.indexWriteIssue ?? snapshot.historyWriteIssue {
            snapshot.lastError = issue == .lowSpace ? "存储空间不足，尚未保存" : "保存失败，正在等待重试"
        }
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
        queue.read {
            store.coverage.retryPaths.map { ScanIssue(path: $0.key, code: $0.value) }
                .sorted { $0.path < $1.path }
        }
    }

    public func configurePersistence(at url: URL, options: PersistenceOptions = .default) {
        queue.sync {
            guard !isTerminating else { return }
            if snapshotURL != url {
                cancelQueuedSave()
                checkpointRetry = CheckpointRetry()
                status.indexWriteIssue = nil
                nextSaveDate = .distantPast
                saveTimerScheduled = false
            }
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
            do { try saveSnapshotLocked() }
            catch { recordSaveFailure(error); throw error }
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
        do { try saveSnapshotLocked(allowDelta: true, installBase: installBase, committedBase: committedBase) }
        catch { recordSaveFailure(error); throw error }
    }

    private func saveSnapshotLocked(allowDelta: Bool = false, installBase: Bool = true,
                                    committedBase: (MappedBinaryBase, IndexStore.SaveChanges)? = nil) throws {
        guard let snapshotURL else { return }
        cancelQueuedSave()
        if unverifiedLoss { store.invalidateEventCursor() }
        if installBase {
            saveGroup.wait()
            adoptWrittenDelta()
        }
        saveInProgress = false
        saveGeneration &+= 1
        let uuid = indexJournal
        let started = Date()
        let pending: PendingDelta?
        if let (base, changes) = committedBase {
            pending = store.checkpointDelta(after: base, changes: changes, volumeUUID: uuid)
        } else {
            pending = allowDelta ? store.freezeCheckpointDelta(volumeUUID: uuid) : nil
        }
        let snapshot = snapshotStore.makeSnapshot(from: store, fsEventsUUID: uuid)
        if let archive = freezeActivity(for: snapshot, delta: pending?.delta) {
            try activityPersistence?.protect(archive)
        }
        if let pending, try pending.write(beside: snapshotURL, space: self.snapshotStore.space) {
            store.activity?.commitIndexFreeze(pending.delta.checkpointID, base: false)
            completeDeltaSave(pending, revision: store.revision, writeMilliseconds: Date().timeIntervalSince(started) * 1000)
            return
        }
        let result = try snapshotStore.write(snapshot, to: snapshotURL)
        store.activity?.commitIndexFreeze(snapshot.checkpointID, base: true)
        let publishStarted = Date()
        var installReason: String?
        let installed = installBase && store.installSavedBase(IndexStore(mappedBase: result.base)) {
            installReason = $0.rawValue
        }
        if installed { reloadFailed = false }
        lastSavedEventID = store.lastEventID
        lastSavedRevision = store.revision
        lastSaveTime = Date()
        status.lastCalibrationDate = store.lastCalibrationDate
        pendingSave = false
        status.lastSaveWriteMilliseconds = result.writeMilliseconds
        status.lastSaveMapMilliseconds = result.mapMilliseconds
        status.lastSavePublishQueueWaitMilliseconds = 0
        status.lastSavePublishDurationMilliseconds = Date().timeIntervalSince(publishStarted) * 1000
        didSaveCheckpoint()
        recordSaveDiagnostics(writeMilliseconds: result.writeMilliseconds, mapMilliseconds: result.mapMilliseconds,
                              revision: store.revision, bytes: result.base.byteCount, installed: installed,
                              installReason: installBase ? installReason : "termination",
                              fullReason: !allowDelta ? "requested" : pending == nil ? "changeLimit" : "deltaRejected",
                              changes: pending?.delta.mutations.count)
    }

    private func completeDeltaSave(_ pending: PendingDelta, revision: UInt64, writeMilliseconds: Double,
                                   overlay: Int? = nil) {
        store.settleCheckpointDelta()
        lastSavedEventID = pending.delta.eventID
        lastSavedRevision = revision
        lastSaveTime = Date()
        pendingSave = false
        status.lastSaveWriteMilliseconds = writeMilliseconds
        status.lastSaveMapMilliseconds = 0
        status.lastSavePublishQueueWaitMilliseconds = 0
        status.lastSavePublishDurationMilliseconds = 0
        didSaveCheckpoint()
        recordSaveDiagnostics(writeMilliseconds: writeMilliseconds, mapMilliseconds: 0,
                              revision: revision, bytes: pending.byteCount, installed: false, format: "delta",
                              installReason: "delta", changes: pending.delta.mutations.count, overlay: overlay)
    }

    private var hasUnsettledEventWork: Bool {
        activeRecoveryGeneration != nil
            || allocationPreparation != nil
            || rebuildInProgress
            || deepWorkInProgress
            || !deepWorkQueue.isEmpty
            || !deferredEvents.isEmpty
            || processingScheduled
            || !pendingEvents.isEmpty
    }

    package func reportHistoryWrite(_ issue: CheckpointIssue?) {
        queue.async { [weak self] in self?.status.historyWriteIssue = issue }
    }

    package func reportCalibrationWrite(_ issue: CheckpointIssue?) {
        queue.async { [weak self] in self?.status.calibrationWriteIssue = issue }
    }

    private func recordSaveFailure(_ error: Error) {
        status.indexWriteIssue = CheckpointIssue(error)
        checkpointRetry.failed(at: Date())
        // Invalidate any earlier wakeup. The retry must not depend on
        // another file event and a flood must not defeat the backoff.
        saveTimerScheduled = false
        nextSaveDate = checkpointRetry.after
        scheduleSaveLocked()
    }

    private func didSaveCheckpoint() {
        checkpointRetry = CheckpointRetry()
        status.indexWriteIssue = nil
        status.completedSaveCount += 1
    }

    private func scheduleSaveLocked() {
        guard !isTerminating, let snapshotURL, !saveInProgress, !rebuildInProgress else { return }
        let fileMissing = !FileManager.default.fileExists(atPath: snapshotURL.path)
        let overlayExceeded = overlayExceedsLimit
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
        let delay = max(requestedDelay, compactionRetryDate.timeIntervalSinceNow, checkpointRetry.after.timeIntervalSinceNow)
        pendingSave = true
        let deadline = Date().addingTimeInterval(delay)
        // A cursor-only checkpoint must not postpone an urgent overlay flush.
        if saveRequest != nil && !overlayExceeded { return }
        guard !saveTimerScheduled || deadline < nextSaveDate.addingTimeInterval(-0.001) else { return }
        nextSaveDate = deadline
        saveTimerScheduled = true
        queue.asyncAfter(deadline: .now() + delay) { [weak self] in
            guard let self, self.nextSaveDate == deadline else { return }
            self.saveTimerScheduled = false
            self.startDueSaveIfPossible()
        }
    }

    private func cancelQueuedSave() {
        guard let request = saveRequest else { return }
        saveRequest = nil
        workBudget.cancel(request)
    }

    private func startDueSaveIfPossible(permit: WorkBudget.Permit? = nil) {
        guard !isTerminating, !unverifiedLoss, pendingSave, let snapshotURL, !saveInProgress, !rebuildInProgress,
              Date() >= nextSaveDate else { return }
        let overlayExceeded = overlayExceedsLimit
        guard !hasUnsettledEventWork || overlayExceeded else { return }
        let fileMissing = !FileManager.default.fileExists(atPath: snapshotURL.path)
        guard fileMissing || overlayExceeded || store.revision != lastSavedRevision ||
                store.lastEventID != lastSavedEventID else {
            pendingSave = false
            return
        }
        // Wait before freezing anything. A flush, stop or recovery may
        // overtake this request. Overlay pressure must still force a save.
        if permit == nil && !overlayExceeded {
            guard saveRequest == nil else { return }
            saveRequest = workBudget.submit(.checkpoint) { [weak self] request, permit in
                self?.queue.async { [weak self] in
                    guard let self, self.saveRequest === request else { return }
                    self.saveRequest = nil
                    self.startDueSaveIfPossible(permit: permit)
                }
            }
            return
        }
        pendingSave = false
        startAsyncSaveLocked(snapshotURL: snapshotURL, permit: permit)
    }

    private func startAsyncSaveLocked(snapshotURL: URL, permit: WorkBudget.Permit?) {
        let revision = store.revision
        let uuid = indexJournal
        let overlayExceeded = overlayExceedsLimit
        // Reloading frees little once the log itself fills half of the overlay.
        let rewrite = overlayExceeded && (reloadFailed || store.loadedOverlayCount > overlayLimit / 2)
        let pending = rewrite ? nil : store.freezeCheckpointDelta(volumeUUID: uuid)
        // Read only when the save turns out to be a full one.
        let fullReason = pending != nil ? "deltaRejected" : rewrite ? "overlayLimit" : "changeLimit"
        let reloadBase = overlayExceeded ? store.base : nil
        let overlay = store.overlayMutationCount
        let snapshot = snapshotStore.makeFrozenSnapshot(from: store, fsEventsUUID: uuid)
        let activity = store.activity
        let persistence = activityPersistence
        let history = freezeActivity(for: snapshot, delta: pending?.delta)
        let changes = store.beginSaveChanges(limit: IndexStore.checkpointWorkLimit(records: store.recordCount),
                                             coalesceUpdates: true)
        saveGeneration &+= 1
        let saveGeneration = saveGeneration
        let checkpoint = InFlightCheckpoint(url: snapshotURL, generation: saveGeneration, revision: revision,
                                            eventID: snapshot.lastEventID, changes: changes)
        inFlightCheckpoint = checkpoint
        saveInProgress = true
        if let diagnostics {
            var event = DiagnosticsEvent(category: "save_start")
            event.revision = revision
            diagnostics.record(event)
        }
        saveGroup.enter()
        DispatchQueue.global(qos: .utility).async {
            defer { withExtendedLifetime(permit) {} }
            let commit: InFlightCheckpoint.Commit
            do {
                let started = Date()
                if let history { try persistence?.protect(history) }
                if let pending, try pending.write(beside: snapshotURL, space: self.snapshotStore.space) {
                    activity?.commitIndexFreeze(pending.delta.checkpointID, base: false)
                    commit = .delta(pending, writeMilliseconds: Date().timeIntervalSince(started) * 1000)
                } else {
                    let result = try self.snapshotStore.write(snapshot, to: snapshotURL, background: true)
                    activity?.commitIndexFreeze(snapshot.checkpointID, base: true)
                    commit = .full(result)
                }
            } catch {
                checkpoint.written.leave()
                self.saveGroup.leave()
                self.queue.async {
                    guard saveGeneration == self.saveGeneration else { return }
                    defer { self.scheduleDeepWork() }
                    self.inFlightCheckpoint = nil
                    self.saveInProgress = false
                    if error is CancellationError || self.snapshotURL != snapshotURL { self.scheduleSaveLocked() }
                    else { self.recordSaveFailure(error) }
                }
                return
            }
            checkpoint.commit.withLock { $0 = commit }
            checkpoint.written.leave()
            if checkpoint.skipPreparation.isCancelled {
                self.saveGroup.leave()
                return
            }
            let prepareStarted = Date()
            var replacement: PreparedIndex?
            switch commit {
            case .full(let result):
                replacement = PreparedIndex(store: IndexStore(backgroundSave: result))
            case .delta(let pending, _):
                if let reloadBase {
                    do {
                        replacement = PreparedIndex(
                            store: try IndexStore.reload(pending.delta, onto: reloadBase, beside: snapshotURL))
                    } catch {
                        replacement = PreparedIndex(store: nil)
                    }
                }
            }
            replacement?.prepareMilliseconds = Date().timeIntervalSince(prepareStarted) * 1000
            // Stop and rebuild may wait on saveGroup from the index queue.
            // Release it before obtaining the replay prefix. From this point
            // the worker owns only an unpublished index, with no more writes.
            self.saveGroup.leave()
            // One catch-up pass can take a substantial tail off the read
            // queue. Bound the passes so a continuous stream cannot delay
            // publication indefinitely. The queue commits any final tail.
            for _ in 0..<2 {
                guard let prepared = replacement?.store,
                      var next = self.queue.sync(execute: { () -> IndexStore.SaveReplay? in
                    guard saveGeneration == self.saveGeneration, self.snapshotURL == snapshotURL else { return nil }
                    return self.store.prepareSaveReplay(onto: prepared, changes: changes, after: replacement?.replay)
                }) else { break }
                let replayStarted = ProcessInfo.processInfo.systemUptime
                next.run()
                replacement?.replayMilliseconds += (ProcessInfo.processInfo.systemUptime - replayStarted) * 1000
                replacement?.replay = next
                if !next.succeeded { break }
            }
            let publishQueuedAt = Date()
            self.queue.async { [replacement] in
                defer { withExtendedLifetime(permit) {} }
                let publishStarted = Date()
                guard saveGeneration == self.saveGeneration else { return }
                defer { self.scheduleDeepWork() }
                self.inFlightCheckpoint = nil
                self.saveInProgress = false
                let targetChanged = self.snapshotURL != snapshotURL
                if case .delta(let pending, let writeMilliseconds) = commit, !targetChanged {
                    self.completeDeltaSave(pending, revision: revision, writeMilliseconds: writeMilliseconds, overlay: overlay)
                }
                guard let replacement else {
                    self.scheduleSaveLocked()
                    return
                }
                var installed = false
                var installReason: String?
                let remaining = max(0, changes.count - (replacement.replay?.count ?? 0))
                if targetChanged {
                    installReason = "targetChanged"
                } else {
                    let unchanged = self.store.revision == revision
                    if let prepared = replacement.store {
                        installed = self.store.installSavedBase(prepared, changes: changes, replayed: replacement.replay) {
                            installReason = $0.rawValue
                        }
                    } else {
                        installReason = "reloadFailed"
                    }
                    if installed {
                        self.reloadFailed = false
                    } else if case .delta = commit {
                        // Changes that arrived too fast are worth another try.
                        // Anything else means the log does not lead to this index.
                        self.reloadFailed = installReason != IndexStore.SaveInstallFailure.journalOverflow.rawValue
                            && installReason != IndexStore.SaveInstallFailure.journalReplaced.rawValue
                    }
                    self.compactionRetryDate = installed || self.reloadFailed ? .distantPast : Date().addingTimeInterval(30)
                    self.lastSavedEventID = checkpoint.eventID
                    self.lastSavedRevision = unchanged && installed ? self.store.revision : revision
                    self.lastSaveTime = Date()
                    self.status.lastCalibrationDate = self.store.lastCalibrationDate
                }
                self.status.lastSavePublishQueueWaitMilliseconds = publishStarted.timeIntervalSince(publishQueuedAt) * 1000
                self.status.lastSavePublishDurationMilliseconds = Date().timeIntervalSince(publishStarted) * 1000
                var result: SnapshotWriteResult?
                if case .full(let written) = commit {
                    result = written
                    self.status.lastSaveWriteMilliseconds = written.writeMilliseconds
                    self.status.lastSaveMapMilliseconds = written.mapMilliseconds
                    self.didSaveCheckpoint()
                }
                self.recordSaveDiagnostics(
                    category: result == nil ? "overlay_reload" : "save",
                    writeMilliseconds: result?.writeMilliseconds ?? replacement.prepareMilliseconds,
                    mapMilliseconds: result?.mapMilliseconds ?? 0,
                    revision: revision, bytes: result?.base.byteCount ?? 0,
                    prepareMilliseconds: replacement.prepareMilliseconds, installed: installed,
                    format: result == nil ? "delta" : "full",
                    replayCount: replacement.replay?.count ?? 0, replayMilliseconds: replacement.replayMilliseconds,
                    installReason: installReason, journalWork: changes.work, remaining: remaining,
                    fullReason: result == nil ? nil : fullReason, changes: result == nil ? nil : pending?.delta.mutations.count,
                    overlay: overlay)
                self.scheduleSaveLocked()
            }
        }
    }

    private func recordSaveDiagnostics(category: String = "save", writeMilliseconds: Double, mapMilliseconds: Double,
                                       revision: UInt64, bytes: Int, prepareMilliseconds: Double = 0, installed: Bool = true, format: String = "full",
                                       replayCount: Int = 0, replayMilliseconds: Double = 0,
                                       installReason: String? = nil, journalWork: Int = 0, remaining: Int = 0,
                                       fullReason: String? = nil, changes: Int? = nil, overlay: Int? = nil) {
        var event = DiagnosticsEvent(category: category)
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
        event.details["fullReason"] = fullReason
        event.details["bytes"] = String(bytes)
        event.details["changes"] = changes.map(String.init)
        event.details["overlay"] = overlay.map(String.init)
        event.details["loadedOverlay"] = String(store.loadedOverlayCount)
        diagnostics?.record(event, preserve: true)
    }

    private func resetHistoryTail() {
        archiveCheck = nil
        tailWatcher?.stop()
        tailWatcher = nil
        historyTailCursor = nil
        quietBoundary = nil
        historyFence = nil
        primaryHistoryDone = false
    }

    /// A slow archive is not proof that every file needs rereading now.
    /// Retain the gap durably before releasing the checkpoint fence.
    private func deferReplay(reason: String, archive: PendingVerification.ArchiveBoundary? = nil) -> Bool {
        let mayRetry = archive != nil && status.pendingVerificationSince == nil &&
            (restartReplay == .primary || restartReplay == .quiet)
        let since = lossReplaySince ?? streamTrail.start.date
        guard persistVerification(since: since, flags: nil, reason: reason, archive: archive) else { return false }
        finishDeferredReplay(reason: reason, waitingForArchive: mayRetry)
        return true
    }

    private func finishDeferredReplay(reason: String, waitingForArchive: Bool = false) {
        if lossReplay != nil { repairHints = replayHints }
        recordLossReplay("loss_replay_deferred", reason: reason)
        cancelLossReplay()
        resetHistoryTail()
        restartReplay = waitingForArchive ? .deferred : .unavailable
        let done = FileSystemEvent(path: store.rootPath, flags: Self.historyDoneFlag, eventID: store.lastEventID)
        acceptLocked(prepareEvents([done]), generation: streamGeneration)
    }

    private var resumingLiveArchive: Bool {
        allowsDeferredReplay && !externalStream && pendingVerification?.archive?.liveObserved != nil
    }

    // A pending task must not be stranded behind a missing HistoryDone.
    private func boundHistoryRead(generation: UInt64, tail: Bool) {
        guard externalStream || resumingLiveArchive else { return }
        queue.asyncAfter(deadline: .now() + lossReplayPolicy.maximumWait) { [weak self] in
            guard let self, self.streamGeneration == generation, self.historyTailCursor != nil,
                  tail ? self.tailWatcher != nil : !self.primaryHistoryDone,
                  self.verifyReplayJournal() else { return }
            if tail, self.deferReplay(reason: self.externalStream ? "externalTailTimeout" : "restartTailTimeout") { return }
            self.abandonLossReplay(reason: self.externalStream ? "externalHistoryTimeout" : "restartHistoryTimeout")
        }
    }

    private func verifyReplayJournal() -> Bool {
        guard verifyRootLocked() else { return false }
        guard let streamJournal, streamJournal == readJournalID(store.rootPath) else {
            abandonLossReplay(reason: "journalChangedDuringReplay")
            return false
        }
        return true
    }

    /// A maintenance tick alone can only start a system-disk retry. On
    /// external disks it may finish a recent, blocked restart callback.
    package func retryDeferredReplay(at now: Date, calibrationDue: Bool) {
        guard allowsDeferredReplay || requiredVolume != nil else { return }
        queue.async { [weak self] in
            guard let self else { return }
            if self.externalStream {
                guard let stamp = self.retrySchedule?.pendingActivity else { return }
                guard self.externalActivity?.recentChangeUptime(within: self.restartActivityWindow) == stamp else {
                    self.retrySchedule?.pendingActivity = nil
                    self.recordRetryWait("activityExpired")
                    return
                }
                guard !calibrationDue, !self.hasUnsettledEventWork, self.status.eventQueueCaughtUp else {
                    self.recordRetryWait(calibrationDue ? "calibrationDue" : "draining")
                    return
                }
                self.retryDeferredReplayLocked(.activity, at: now, continuingActivity: true)
            } else {
                self.retryDeferredReplayLocked(.maintenance, at: now, calibrationDue: calibrationDue)
            }
        }
    }

    private func recordRetryWait(_ reason: String) {
        guard let diagnostics, let schedule = retrySchedule, schedule.waitReason != reason else { return }
        retrySchedule?.waitReason = reason
        var event = DiagnosticsEvent(category: "archive_retry_wait")
        event.details = ["reason": reason, "attempts": String(schedule.attempts),
                         "pendingActivity": String(schedule.pendingActivity != nil)]
        diagnostics.record(event)
    }

    /// Both triggers own the same range, reader, failure path and save
    /// barrier. Decide eligibility before opening a path or reading a clock.
    private func retryDeferredReplayLocked(_ trigger: LossReplay.RetryTrigger, at now: Date,
                                           calibrationDue: Bool = false, continuingActivity: Bool = false) {
        guard status.isWatching, !isClosed, !isTerminating, suspension == nil,
              let marker = pendingVerification, let boundary = marker.archive,
              verifiedRevision == nil, archiveCheck == nil, !unverifiedLoss, !awaitingEvents,
              quietBoundary == nil, activeRecoveryGeneration == nil, allocationPreparation == nil,
              !rebuildInProgress else { return }
        let age = now.timeIntervalSince(marker.end)
        switch trigger {
        case .maintenance:
            guard resumingLiveArchive else { return }
            guard age >= 0, age < LossReplay.RetrySchedule.lifetime, !calibrationDue else {
                requireCalibrationForArchive(reason: calibrationDue ? "calibrationDue" : "archiveExpired")
                return
            }
        case .activity:
            // Time spent disconnected or asleep does not consume a probe.
            // There may be no second change. Ordinary queued work is
            // protected by the same drain and save barriers as this read.
            guard externalStream, allowsAutomaticDiskIO else { return }
        }
        let uptime = ProcessInfo.processInfo.systemUptime
        var schedule = retrySchedule ?? LossReplay.RetrySchedule(observed: boundary.observed, saved: marker.end)
        if trigger == .activity {
            guard schedule.attempts < archiveRetryIntervals.count else {
                recordRetryWait("attemptsExhausted")
                return
            }
            // Only a real callback can arm this. Never use old live-loss
            // evidence, a timer, or an interrupted reader as fresh activity.
            if !continuingActivity, boundary.liveObserved == nil {
                schedule.pendingActivity = externalActivity?.recentChangeUptime(within: restartActivityWindow)
            }
            retrySchedule = schedule
        }
        guard schedule.isDue(trigger, at: now, uptime: uptime, activityIntervals: archiveRetryIntervals),
              let clock = archivedEventClock else {
            if trigger == .activity { recordRetryWait("backoff") }
            return
        }
        guard !workBudget.pausesMaintenance, calibrationWork == nil else {
            if trigger == .activity { recordRetryWait(calibrationWork == nil ? "load" : "calibration") }
            return
        }
        guard trigger == .activity || (!hasUnsettledEventWork && status.eventQueueCaughtUp) else { return }
        // Spend the opportunity before touching the disk. A failed root or
        // journal check must not cause repeated probes on subsequent ticks.
        schedule.pendingActivity = nil
        retrySchedule?.pendingActivity = nil
        guard boundary.valid, boundary.journal == indexJournal, boundary.journal == streamJournal,
              boundary.liveObserved == nil || marker.gaps.count == 1 else {
            requireCalibrationForArchive(reason: "invalidArchiveBoundary")
            return
        }
        guard verifyRootLocked() else { return }
        guard let journal = readJournalID(store.rootPath) else {
            schedule.postpone(at: now, archived: nil, uptime: uptime)
            retrySchedule = schedule
            if trigger == .activity { recordRetryWait("journalUnavailable") }
            return
        }
        guard journal == boundary.journal else {
            abandonLossReplay(reason: "journalChanged")
            return
        }
        let archived = clock()
        guard archived >= schedule.last else {
            requireCalibrationForArchive(reason: "archiveRegressed")
            return
        }
        schedule.postpone(at: now, archived: archived, uptime: uptime)
        retrySchedule = schedule
        if let diagnostics {
            var event = DiagnosticsEvent(category: "archive_retry")
            event.eventID = archived
            event.details = ["requiredCursor": String(boundary.through), "attempt": String(schedule.attempts),
                             "trigger": continuingActivity ? "resumedActivity" : (trigger == .activity ? "activity" : "maintenance"),
                             "ageSeconds": String(Int(age))]
            diagnostics.record(event)
        }
        guard archived >= boundary.through else { return }
        var replay = LossReplay(from: boundary.since, journal: journal, policy: lossReplayPolicy,
                                now: uptime, deferred: true)
        replay.settle(at: boundary.through)
        lossReplay = replay
        lossReplaySince = marker.start
        beginArchiveCheck(boundary)
        store.limitEventCursor(to: boundary.since)
        status.isCaughtUp = false
        status.eventQueueCaughtUp = false
        recordLossReplay("loss_replay_start", reason: "deferredArchive")
        startLossReader(replay)
    }

    private func beginArchiveCheck(_ boundary: PendingVerification.ArchiveBoundary) {
        archiveCheck = .reading
        // Keep the triggering live change outside the replay accounting.
        activityResumeFence = max(activityResumeFence, boundary.through)
    }

    private func replaceArchiveTask(_ marker: PendingVerification) -> Bool {
        guard let verificationMarker else { return false }
        do { try JSONEncoder().encode(marker).write(to: verificationMarker, options: .atomic) }
        catch { return false }
        pendingVerification = marker
        retrySchedule = nil
        archiveCheck = nil
        return true
    }

    /// A timeout changes the repair plan, never the recorded gap. If the
    /// atomic replacement fails, keep the old durable evidence.
    @discardableResult
    private func requireCalibrationForArchive(reason: String) -> Bool {
        guard var marker = pendingVerification, marker.archive != nil else { return false }
        marker.requireCalibration()
        guard replaceArchiveTask(marker) else { return false }
        status.lastLostDeliveryDate = marker.end
        var event = DiagnosticsEvent(category: "archive_retry_ended")
        event.details["reason"] = reason
        diagnostics?.record(event, preserve: true)
        return true
    }

    // Registration still needs its own HistoryDone. Only extend this
    // mandatory read to a saved range after real activity on that disk.
    private func openHistoryTail(since cursor: UInt64, archived: UInt64, generation: UInt64) -> Bool {
        let retry = pendingVerification?.archive.flatMap { boundary in
            externalStream && historyFence != nil && allowsAutomaticDiskIO && !workBudget.pausesMaintenance
                && boundary.valid && boundary.journal == streamJournal && boundary.journal == indexJournal
                && archived >= boundary.through ? boundary : nil
        }
        let since = min(cursor, retry?.since ?? cursor)
        if startupHistory?.archiveReadyUptime == nil {
            startupHistory?.archiveReadyUptime = ProcessInfo.processInfo.systemUptime
        }
        let tail = makeWatcher(store.rootPath, since, latency) { [weak self] events in
            self?.enqueue(events, generation: generation, historyTail: true)
        }
        let tailStarted = ProcessInfo.processInfo.systemUptime
        if tail.start() {
            if let retry {
                beginArchiveCheck(retry)
                historyTailCursor = since
            }
            tailWatcher = tail
            boundHistoryRead(generation: generation, tail: true)
            startupHistory?.replayStartedUptime = tailStarted
            if let recorder = diagnostics {
                var event = DiagnosticsEvent(category: "history_verification_start")
                event.eventID = since
                event.details = ["archiveCursor": String(archived), "uptime": String(tailStarted)]
                recorder.record(event)
            }
            return true
        }
        return false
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
            if self.externalStream || self.resumingLiveArchive, !self.verifyReplayJournal() { return }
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
            if self.externalStream, archived == since, self.historyFence == nil {
                // No new archived work. Do not manufacture an event to advance
                // the clock, or claim the downtime was continuously observed.
                if self.restartReplay == .primary { self.restartReplay = .quiet }
                self.resetHistoryTail()
                self.quietBoundary = since
                let done = FileSystemEvent(path: self.store.rootPath, flags: Self.historyDoneFlag, eventID: since)
                self.acceptLocked(self.prepareEvents([done]), generation: generation)
                return
            }
            if ready, self.openHistoryTail(since: since, archived: archived, generation: generation) { return }
            let elapsed = started - (self.startupHistory?.primaryDoneUptime ?? started)
            if self.resumingLiveArchive || (self.externalStream && self.pendingVerification?.archive?.liveObserved != nil) {
                // The ordinary startup tail may itself lag the new live
                // stream. Keep both ranges before releasing that barrier.
                let wait = self.externalStream ? self.externalArchiveWait : min(30, self.lossReplayPolicy.maximumWait)
                if !ready, elapsed >= wait,
                   let fence = self.historyFence, fence > since, fence > archived,
                   let journal = self.streamJournal, journal == self.indexJournal,
                   var task = self.pendingVerification,
                   task.includeStartup(since: since, through: fence, archived: archived, journal: journal),
                   self.replaceArchiveTask(task) {
                    self.store.activity?.markHistoryUnavailable(since: self.streamTrail.start.date)
                    self.finishDeferredReplay(reason: "restartArchiveLag")
                    return
                }
                if ready || elapsed >= (self.externalStream ? wait : self.lossReplayPolicy.maximumWait) {
                    if !self.deferReplay(reason: "restartBoundaryUnavailable") {
                        self.abandonLossReplay(reason: "restartBoundaryUnavailable")
                    }
                    return
                }
            }
            if self.externalStream, ready || archived < since || elapsed >= self.externalArchiveWait {
                // Only a monotonic but delayed archive is eligible. A failed
                // reader, wrapped clock or prior hard loss keeps its old policy.
                if !ready, archived >= since, let fence = self.historyFence, fence > archived,
                   let journal = self.streamJournal, self.lossReplay == nil,
                   self.status.pendingVerificationSince == nil || self.pendingVerification?.archive?.journal == journal {
                    let prior = self.pendingVerification?.archive
                    let boundary = PendingVerification.ArchiveBoundary(journal: journal,
                        since: min(prior?.since ?? since, since), through: max(prior?.through ?? fence, fence))
                    if self.deferReplay(reason: "externalArchiveLag", archive: boundary) { return }
                } else if archived >= since, self.deferReplay(reason: "externalBoundaryUnavailable") { return }
                self.abandonLossReplay(reason: "externalBoundaryUnavailable")
                return
            }
            let next = min(self.historyPollMaximumDelay, delay * 2)
            self.scheduleHistoryTail(generation: generation, delay: self.externalStream ? min(next, self.externalArchiveWait - elapsed) : next)
        }
    }

    private func startWatcherLocked(sinceWhen: UInt64) throws {
        externalActivity?.reset()
        retrySchedule?.pendingActivity = nil
        streamGeneration &+= 1
        let generation = streamGeneration
        repairHints = LocalRepairHints()
        resetHistoryTail()
        startupHistory = nil
        restartReplay = .unavailable
        cancelLossReplay()
        // Read the clock before registration so that a loss of the very first
        // notifications is still covered.
        streamCursor = sinceWhen != UInt64(kFSEventStreamEventIdSinceNow) ? sinceWhen
            : (archivedEventClock == nil ? 0 : eventClock())
        streamTrail = LossReplay.Trail(start: streamCursor)
        if sinceWhen != UInt64(kFSEventStreamEventIdSinceNow), let archivedEventClock {
            let archived = archivedEventClock()
            let startCursor = max(sinceWhen, archived)
            historyTailCursor = startCursor
            startupHistory = StartupHistoryProgress(startedUptime: ProcessInfo.processInfo.systemUptime,
                                                     requiredEventID: startCursor, archivedEventID: archived)
        }
        watcher?.stop()
        watcher = nil
        let receive: ([FileSystemEvent]) -> Void = { [weak self] events in
            self?.enqueue(events, generation: generation)
        }
        var nextWatcher = makeWatcher(store.rootPath, sinceWhen, latency, receive)
        if !externalStream, let deliveryFile, !nextWatcher.checkDelivery(with: deliveryFile) {
            diagnostics?.record(DiagnosticsEvent(category: "delivery_check_unavailable"), preserve: true)
        }
        streamJournal = readJournalID(store.rootPath)
        if !nextWatcher.start() {
            status.isWatching = false
            // Only a fresh scan can accompany the live-only fallback. Never
            // attach a device journal UUID to a host-stream checkpoint.
            guard usesSystemStreams, externalStream, sinceWhen == UInt64(kFSEventStreamEventIdSinceNow),
                  verifyRootLocked() else { throw MonitoringError.watcherStartFailed(store.rootPath) }
            nextWatcher = FSEventsWatcher(paths: [store.rootPath], latency: latency, handler: receive)
            streamJournal = nil
            guard nextWatcher.start() else { throw MonitoringError.watcherStartFailed(store.rootPath) }
            diagnostics?.record(DiagnosticsEvent(category: "external_live_only"), preserve: true)
        }
        watcher = nextWatcher
        awaitingHistory = sinceWhen != UInt64(kFSEventStreamEventIdSinceNow)
        if awaitingHistory { boundHistoryRead(generation: generation, tail: false) }
        status.eventQueueCaughtUp = false
        status.isCaughtUp = false
        latestReceivedEventID = 0
        status.isWatching = true
        store.requestReferenceWork = { [weak self] in self?.scheduleCloneWork() }
        scheduleCloneWork()
    }

    private func cancelCloneWork() {
        workBudget.cancel(cloneRequest)
        cloneRequest = nil
        cloneWork?.cancel()
        cloneWork = nil
        store.cloneReferences?.retryInFlight()
    }

    // Old checkpoints and fresh scans both need a consistency pass. Run it
    // once per row layout, off the event queue. In steady state only families
    // that have lost members require I/O. No periodic full-index scans.
    private func scheduleCloneWork(delay: TimeInterval = 0.15) {
        guard status.isWatching, allowsAutomaticDiskIO, !workBudget.pausesMaintenance, suspension == nil, !isTerminating, !rebuildInProgress,
              allocationPreparation == nil, cloneWork == nil, cloneRequest == nil, !cloneWorkScheduled,
              store.cloneReferences?.needsSamples != false else { return }
        cloneWorkScheduled = true
        queue.asyncAfter(deadline: .now() + delay) { [weak self] in
            guard let self else { return }
            self.cloneWorkScheduled = false
            self.startCloneWork()
        }
    }

    private func startCloneWork(permit: WorkBudget.Permit? = nil) {
        guard status.isWatching, allowsAutomaticDiskIO, !workBudget.pausesMaintenance, suspension == nil, !isTerminating, !rebuildInProgress,
              allocationPreparation == nil, cloneWork == nil, cloneRequest == nil, store.recordCount > 0 else { return }
        // Only the initial table construction retains the index. Refreshes
        // of a few changed clone families can proceed immediately.
        if store.cloneReferences == nil && permit == nil {
            cloneRequest = workBudget.submit(.cloneBuild) { [weak self] request, permit in
                self?.queue.async { [weak self] in
                    guard let self, self.cloneRequest === request else { return }
                    self.cloneRequest = nil
                    self.startCloneWork(permit: permit)
                }
            }
            return
        }
        let ticket = ScanCancellation()
        let input: UncheckedTransfer<(IndexStore, IndexStore.SaveChanges)>?
        let requests: [CloneReferences.Request]
        if let references = store.cloneReferences {
            requests = references.requests(in: store, limit: 32)
            guard !requests.isEmpty else { return }
            input = nil
        } else {
            input = UncheckedTransfer(store.beginCloneBuild())
            requests = []
        }
        cloneWork = ticket
        let activity = externalActivity
        let scanner = UncheckedTransfer(scanner)
        let readers = readers
        readers.enter()
        DispatchQueue.global(qos: .utility).async { [weak self] in
            defer { readers.leave() }
            let lookup: CloneReferences.Lookup = { path in
                guard !ticket.isCancelled, activity?.allowsWork() != false, !scanner.value.isExcluded(path) else { return nil }
                return try? scanner.value.metadata(atNormalizedPath: path)
            }
            if let input, !input.value.0.buildCloneReferences(cancellation: ticket, lookup: lookup) { return }
            let samples = requests.map { ($0, $0.read(lookup)) }
            guard !ticket.isCancelled else { return }
            self?.queue.async { [weak self] in
                defer { withExtendedLifetime(permit) {} }
                guard let self, self.cloneWork === ticket else { return }
                self.cloneWork = nil
                guard self.allowsAutomaticDiskIO, !self.workBudget.pausesMaintenance else {
                    self.store.cloneReferences?.retryInFlight()
                    return
                }
                guard self.verifyRootLocked() else { return }
                if let input {
                    let (prepared, changes) = input.value
                    if !self.store.installCloneBuild(from: prepared, changes: changes, queue: self.queue) {
                        self.scheduleCloneWork(delay: 1)
                        return
                    }
                } else {
                    self.store.cloneReferences?.accept(samples, in: self.store)
                }
                self.scheduleCloneWork()
            }
        }
    }

    private func beginPendingMinuteSlice() {
        guard let work = minuteWork, work.pending else { return }
        work.pending = pendingEvents.hasWork(through: work.target)
    }

    private func bufferPendingEventsLocked(_ events: [FileSystemEvent], filteredThrough: UInt64 = 0) {
        guard let liveBatch = pendingEvents.appendLive(contentsOf: events, filteredThrough: filteredThrough,
                                                       liveAfter: liveSliceFence, retryPaths: store.coverage.retryPaths) else { return }
        eventOverflowCount += 1
        workBudget.noteBacklog()
        if let diagnostics {
            var event = DiagnosticsEvent(category: "event_overflow")
            event.events = liveBatch.events.count
            event.eventID = liveBatch.events.lazy.map(\.eventID).max() ?? pendingEvents.latestEventID
            event.details = ["limit": String(EventJournal.defaultLimit), "incoming": String(events.count),
                             "scope": "live", "action": "drain"]
            diagnostics.record(event)
        }
        beginPendingMinuteSlice()
        // Remaining live slices go through the normal pending-work queue.
        processLocked(liveBatch.events, filteredThrough: liveBatch.filteredThrough,
                      earlierSliceFailed: liveBatch.earlierSliceFailed, allowDeferral: !liveBatch.isUpdateSlice,
                      allowFullRebuild: false,
                      oldestEventDate: liveBatch.oldestEventDate,
                      liveOverflow: true)
    }

    /// The journal cannot repair this loss. Only a full scan restores coverage.
    private func markStreamLoss(confirmed: UInt64? = nil) {
        archiveCheck = nil
        verifiedRevision = nil
        cancelLossReplay()
        if !unverifiedLoss {
            let origin = streamTrail.point(beforeLossAt: ProcessInfo.processInfo.systemUptime, confirmed: confirmed,
                                           policy: lossReplayPolicy)
            store.activity?.markHistoryUnavailable(since: origin.date)
            unverifiedLoss = true
            cancelCalibrationLocked()
        }
        status.isCaughtUp = false
        status.eventQueueCaughtUp = false
        restartReplay = .unavailable
    }

    /// Once the stream loses coverage, no subset of this attempt can be
    /// installed. A new watcher and a new scan will cover all intervening
    /// changes, including paths that were never delivered at all.
    private func supersedeRecoveryIfNeeded(_ events: [FileSystemEvent], confirmed: UInt64? = nil, now: TimeInterval,
                                           received: TimeInterval?) -> Bool {
        let flags = events.reduce(UInt32(0)) { $0 | $1.uncertaintyFlags }
        guard flags != 0 || recoveryPressure.invalidated || recoveryPressure.waiting else { return false }
        if flags != 0 && !recoveryPressure.invalidated {
            markStreamLoss(confirmed: confirmed)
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
        do {
            try beginRecoveryLocked(reason: reason, context: context)
        } catch {
            status.lastError = String(describing: error)
            status.isCaughtUp = false
            status.eventQueueCaughtUp = false
        }
    }

    private func beginRecoveryLocked(reason: String, context: [String: String] = [:]) throws {
        guard rootIsReadableLocked() else { return }
        cancelAllocationPreparation()
        let now = ProcessInfo.processInfo.systemUptime
        let loss = reason == "event-uncertainty"
        var pressure = loss && watcher != nil && recoveryPressure.busy(at: now)
        // The scan replaces an unfinished replay, so it must not be abandoned.
        if loss || lossReplay != nil { markStreamLoss() }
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
        cancelCloneWork()
        cancelCalibrationLocked()
        recoveryRequested = false
        recoveryNeedsRestart = false
        recoveryReason = reason
        recoveryEvents.removeAll()
        if coalescing != nil {
            coalescing = nil
            processingScheduled = false
        }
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
        cancelQueuedSave()
        saveGroup.wait()
        adoptWrittenDelta()
        saveGeneration &+= 1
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
        diagnostics?.record(event, preserve: true)
        let progressHandler = self.progressHandler
        let preview = store.recordCount == 0 && progressHandler != nil ? InitialPreview(root: rootPath) : nil
        initialPreview = preview
        preview?.store.beginReplaceAll()
        var recoveryScanner = reason == "initial" && store.recordCount == 0
            ? scanner : scanner.limitingWorkers(to: Self.backgroundScanWorkerLimit)
        recoveryScanner.scanFocus = preview?.focus
        recoveryScanner.cancellation = cancellation
        let throttleRecovery = store.recordCount >= 100_000 && verificationMarker != nil
        readers.enter()
        Task.detached(priority: .utility) {
            let controller = controller.value
            defer { controller.readers.leave() }
            do {
                let ticket = throttleRecovery
                    ? try await RecoveryLane.shared.acquire(untilCancelled: { cancellation.isCancelled }) : nil
                defer { withExtendedLifetime(ticket) {} }
                guard !cancellation.isCancelled else { throw ScanError.cancelled }
                if throttleRecovery {
                    var admission = DiagnosticsEvent(category: "recovery_admitted")
                    admission.queueWaitMilliseconds = Date().timeIntervalSince(started) * 1000
                    admission.details["generation"] = String(generation)
                    controller.diagnostics?.record(admission)
                }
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
        let issues = scanner.retainingScanIssues(progress.issues, in: replacement)
        guard verifyRootLocked() else { return }
        initialPreview = nil
        progressHandler = nil
        for issue in issues where issue.code != ENOENT && issue.code != ENOTDIR {
            replacement.preserveSubtree(from: store, at: issue.path)
        }
        if store.recordCount == 0 { store.activity?.establishBaseline() }
        let previousCalibrationDate = store.lastCalibrationDate
        let peakScanDirectoryPaths = replacement.peakScanDirectoryPaths
        let recoveryBatch = store.beginActivityBatch(source: .recovery)
        store.takeContents(from: replacement, discardingSource: true, comparison: comparison)
        indexJournal = streamJournal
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
        status.eventQueueCaughtUp = !awaitingEvents
        processLocked(buffered.events, filteredThrough: buffered.filteredThrough,
                      allowDeferral: false, allowFullRebuild: false, isRecoveryReplay: true)
        let restart = recoveryNeedsRestart || recoveryRequested
        recoveryNeedsRestart = false
        recoveryRequested = false
        activeRecoveryGeneration = nil
        rebuildCancellation = nil
        if !restart {
            if let loss = status.pendingVerificationSince, loss <= started, issues.isEmpty {
                verifiedRevision = store.revision
            }
            scheduleCloneWork()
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
        diagnostics?.record(event, preserve: true)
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
        guard activeRecoveryGeneration == generation, streamGeneration == generation, verifyRootLocked() else { return }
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

    // MARK: Root availability

    /// Call this after reading the file system and before writing the result to
    /// the index. The other order would miss a disk that is unplugged between.
    /// A false result has already stopped all work of the current batch.
    private func verifyRootLocked() -> Bool {
        guard suspension == nil else { return false }
        // The running system's own root cannot be unplugged or replaced.
        guard store.rootPath != "/" else { return true }
        let current = readRoot(store.rootPath)
        guard let expected = root else {
            // Nothing has been read from the disk in this session yet.
            root = current
            return true
        }
        guard current != expected else { return true }
        suspendLocked(.rootUnavailable, found: current)
        return false
    }

    private func requireRootLocked() throws {
        guard verifyRootLocked() else { throw MonitoringError.rootUnavailable(store.rootPath) }
    }

    /// For work that starts over. It may adopt a new directory at the path, as
    /// long as that is on the same disk.
    private func rootIsReadableLocked() -> Bool {
        guard suspension == nil else { return false }
        let current = readRoot(store.rootPath)
        guard let current, root?.isOnSameMount(as: current) != false else {
            guard root != nil else { return true }
            suspendLocked(.rootUnavailable, found: current)
            return false
        }
        root = current
        return true
    }

    /// The flag alone stops the running batch. The queues are cleared after it,
    /// as its callers still use them.
    private func suspendLocked(_ reason: Suspension, found: RootIdentity?) {
        suspension = reason
        suspensionGeneration &+= 1
        let generation = suspensionGeneration
        status.isCaughtUp = false
        status.eventQueueCaughtUp = false
        restartReplay = .unavailable
        let since = suspendedAt ?? Date()
        suspendedAt = since
        if reason == .rootUnavailable {
            // Nobody knows what happens to the disk until it returns.
            store.activity?.markHistoryUnavailable(since: since)
            status.lastError = MonitoringError.rootUnavailable(store.rootPath).localizedDescription
        }
        var event = DiagnosticsEvent(category: "root_suspended")
        event.eventID = store.lastEventID
        event.records = store.recordCount
        event.details = ["reason": reason == .unmounting ? "unmounting" : found == nil ? "missing"
            : found?.volumeUUID != root?.volumeUUID ? "otherVolume"
            : found?.directory.deviceID != root?.directory.deviceID ? "otherMount" : "otherDirectory"]
        diagnostics?.record(event, preserve: true)
        queue.async {
            guard self.suspensionGeneration == generation else { return }
            self.discardWorkLocked()
            self.scheduleSaveLocked()
            if reason == .rootUnavailable { self.resumeIfPossibleLocked(generation: generation) }
        }
    }

    private func discardWorkLocked() {
        cancelAllocationPreparation()
        cancelCloneWork()
        streamGeneration &+= 1
        workGeneration &+= 1
        resetHistoryTail()
        cancelLossReplay()
        browsedDirectory?.cancel()
        browsedDirectory = nil
        initialPreview = nil
        rebuildCancellation?.cancel()
        rebuildCancellation = nil
        cancelCalibrationLocked()
        // Released last, as `start` and `process` wait for it.
        defer { activeRecoveryGeneration = nil }
        recoveryPressure.completed()
        recoveryEvents.removeAll()
        recoveryNeedsRestart = false
        recoveryRequested = false
        pendingEvents.removeAll()
        coalescing = nil
        processingScheduled = false
        activityDeepSources.removeAll()
        deepWorkQueue.removeAll()
        deepWorkCancellation?.cancel()
        deepWorkCancellation = nil
        deepWorkInProgress = false
        deepWorkStarted = nil
        deepWorkKnownRecords = 0
        deepWorkJournal = nil
        deepWorkReadyAt = .distantPast
        deepWorkStartScheduled = false
        deferredEvents.removeAll()
        deferredEventDates.removeAll()
        cancelDeferredWork()
        recentDirectoryWork.removeAll()
    }

    private func resumeIfPossibleLocked(generation: UInt64) {
        guard suspensionGeneration == generation, let reason = suspension, !isTerminating, watcher != nil else { return }
        let found = readRoot(store.rootPath)
        guard let current = found, root?.isOnSameMount(as: current) != false else {
            if reason == .unmounting {
                suspendLocked(.rootUnavailable, found: found)
                return
            }
            status.needsReopening = found?.volumeUUID != nil && found?.volumeUUID == root?.volumeUUID
            queue.asyncAfter(deadline: .now() + rootCheckInterval) { [weak self] in
                self?.resumeIfPossibleLocked(generation: generation)
            }
            return
        }
        let sameDirectory = root == current
        root = current
        suspension = nil
        suspendedAt = nil
        status.lastError = nil
        diagnostics?.record(DiagnosticsEvent(category: "root_resumed"), preserve: true)
        do {
            if sameDirectory, !unverifiedLoss, store.recordCount > 0, store.lastEventID > 0,
               let journal = readJournalID(store.rootPath), journal == indexJournal, prepareDeviceCursor() {
                // The cursor never passed the discarded work, so the journal repeats it.
                activityResumeFence = store.activity == nil ? 0 : eventClock()
                do { try startWatcherLocked(sinceWhen: store.lastEventID) }
                catch MonitoringError.watcherStartFailed where externalStream {
                    try beginRecoveryLocked(reason: "deviceHistoryUnavailable")
                    return
                }
                guard streamJournal == journal else {
                    try beginRecoveryLocked(reason: "journalChanged")
                    return
                }
                // Retries that were waiting ended with the discarded work.
                enqueueDeepWorkLocked(Set(store.coverage.retryPaths.keys), delayable: [])
                scheduleDeepWork()
            } else {
                markStreamLoss()
                try beginRecoveryLocked(reason: "root-returned")
            }
        } catch {
            suspendLocked(.rootUnavailable, found: current)
        }
    }

    /// How long a disk stays untouched after a request to eject it.
    package static let unmountWait: TimeInterval = 10

    /// Ends all reading so that the disk can be ejected, and waits until nothing
    /// is open any more. Monitoring resumes when the disk is still there later:
    /// another program can refuse the request, and nobody reports that. Each
    /// request starts the wait again.
    @discardableResult
    package func prepareForUnmount(timeout: TimeInterval = 5, resumeAfter: TimeInterval = unmountWait) -> Bool {
        let deadline = DispatchTime.now() + timeout
        let stopped = DispatchSemaphore(value: 0)
        queue.async { [self] in
            defer { stopped.signal() }
            guard suspension != .rootUnavailable, watcher != nil, !isTerminating else { return }
            suspendLocked(.unmounting, found: root)
            let generation = suspensionGeneration
            discardWorkLocked()
            queue.asyncAfter(deadline: .now() + resumeAfter) { [weak self] in
                self?.resumeIfPossibleLocked(generation: generation)
            }
        }
        return stopped.wait(timeout: deadline) == .success && readers.wait(timeout: deadline) == .success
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

    private func clearIssues(where isVerified: (String) -> Bool) {
        let remaining = store.coverage.retryPaths.filter { !isVerified($0.key) }
        guard remaining.count != store.coverage.retryPaths.count else { return }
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
        guard verifyRootLocked() else { return }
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
        relistedDirectories.remove(issue.path)
        guard store.coverage.retryPaths[issue.path] != issue.code else { return }
        store.coverage.retryPaths[issue.path] = issue.code
        publishCoverage()
    }

    private func finishObservedBatch(_ owner: Bool, timing: EventTailTiming? = nil) {
        store.finishActivityBatch(owner, timing: timing)
        timing?.historyFinished = DispatchTime.now().uptimeNanoseconds
        if owner, status.eventQueueCaughtUp, !awaitingEvents, !deepWorkInProgress, deepWorkQueue.isEmpty,
           deferredEvents.isEmpty, pendingEvents.isEmpty {
            store.activity?.caughtUp()
            verifyStartupReplayIfReady()
        }
    }

    private func verifyStartupReplayIfReady() {
        if archiveCheck == .draining, let boundary = pendingVerification?.archive,
           !awaitingEvents, !hasUnsettledEventWork, !unverifiedLoss, suspension == nil,
           status.eventQueueCaughtUp, !status.hasIncompleteSubtrees, store.lastEventID >= boundary.through {
            archiveCheck = .checkpoint
            if restartReplay == .deferred, boundary.liveObserved == nil, boundary.journal == streamJournal {
                restartReplay = .checkpoint(Date())
            }
            verifiedRevision = store.revision
            clearVerifiedLossIfSaved()
        }
        guard restartReplay == .primary, !awaitingEvents,
              status.eventQueueCaughtUp, !hasUnsettledEventWork,
              store.lastEventID > 0,
              store.lastEventID >= (startupHistory?.requiredEventID ?? 0) else { return }
        restartReplay = .unavailable
        if store.activity?.verifyRestartReplay() == true { recordReplayBridge() }
    }

    private func recordReplayBridge() {
        var event = DiagnosticsEvent(category: "history_replay_bridge")
        event.eventID = store.lastEventID
        diagnostics?.record(event)
    }

    @discardableResult
    private func finishEventCursorLocked(through received: UInt64, processingFailed: Bool = false) -> Bool {
        if processingFailed { restartReplay = .unavailable; archiveCheck = nil }
        guard suspension == nil else { return false }
        let hasFollowup = deepWorkInProgress || !deepWorkQueue.isEmpty || !deferredEvents.isEmpty || !pendingEvents.isEmpty
        if received > 0, !awaitingEvents, !processingFailed, !hasFollowup {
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

    private struct ProcessSample {
        let thread = clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID)
        let process = clock_gettime_nsec_np(CLOCK_PROCESS_CPUTIME_ID)
        let reads: UInt64?
        let pageIns: UInt64?
        let runnableTicks: UInt64?
        let pageWaitTicks: UInt64?

        init() {
            var usage = rusage_info_v6()
            let result = withUnsafeMutablePointer(to: &usage) { pointer in
                pointer.withMemoryRebound(to: rusage_info_t?.self, capacity: 1) {
                    proc_pid_rusage(getpid(), RUSAGE_INFO_V6, $0)
                }
            }
            reads = result == 0 ? usage.ri_diskio_bytesread : nil
            pageIns = result == 0 ? usage.ri_pageins : nil
            runnableTicks = result == 0 ? usage.ri_runnable_time : nil
            pageWaitTicks = result == 0 ? usage.ri_page_wait_time_mach : nil
        }

        static func delta(_ first: UInt64?, _ last: UInt64?) -> UInt64? {
            guard let first, let last, last >= first else { return nil }
            return last - first
        }

        static func milliseconds(from first: UInt64?, to last: UInt64?) -> String? {
            guard let first, let last, last >= first else { return nil }
            var scale = mach_timebase_info_data_t()
            guard mach_timebase_info(&scale) == KERN_SUCCESS, scale.denom > 0 else { return nil }
            return String(Double(last - first) * Double(scale.numer) / Double(scale.denom) / 1e6)
        }
    }

    /// Phase timestamps for diagnostics. All zero when nothing records them.
    private struct BatchClock {
        let enabled: Bool
        let cpuStart: UInt64
        let start: UInt64
        var beforePreload: ProcessSample?
        var afterPreload: ProcessSample?
        var readersAtClose = 0
        var lookup = IndexStore.NameLookupWork()
        var allocationReady: UInt64 = 0, namesReady: UInt64 = 0, rowsReady: UInt64 = 0
        var preload: UInt64 = 0, apply: UInt64 = 0, removal: UInt64 = 0
        var parents: UInt64 = 0, enqueue: UInt64 = 0, shallow: UInt64 = 0

        init(enabled: Bool) {
            self.enabled = enabled
            cpuStart = enabled ? clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID) : 0
            start = enabled ? DispatchTime.now().uptimeNanoseconds : 0
        }

        func now() -> UInt64 { enabled ? DispatchTime.now().uptimeNanoseconds : 0 }
    }

    /// One pass over a batch of file events. Planning fills in the paths to
    /// install or scan and leaves the index rows alone; applying consumes them.
    private struct EventBatch {
        typealias Failure = (error: Error, path: String, stage: String, tracked: Bool)

        let events: [FileSystemEvent]
        let filteredThrough: UInt64
        let source: ActivitySource
        let allowDeferral: Bool
        let isRecoveryReplay: Bool
        let comparedDirectoryListing: Bool
        let allocatedBefore: Int64?
        var clock: BatchClock

        var maximumEventID: UInt64
        var uncertaintyFlags: UInt32 = 0
        var directMetadata: [String: FileMetadata?] = [:]
        var deepPaths = Set<String>()
        var delayableDeepPaths = Set<String>()
        var shallowPaths = Set<String>()
        // Successful ancestor lookups shared among siblings. Only valid until
        // this batch starts mutating the store.
        var knownDirectories = Set<String>()
        var fileReads: [String: FileMetadata?]?
        var plannedDirectPathCount = 0
        var plannedDeepRootCount = 0
        var estimatedDeepRecordCount = 0

        var processingFailed: Bool
        var firstFailure: Failure?
        var firstDenial: Failure?

        // Paths the minute observation waits for.
        let rootPath: String
        let rootDevice: Int32?
        let minuteTarget: UInt64?
        let fromTrackedScan: Bool
        let trackedDeferredPaths: Set<String>
        var trackedPaths = Set<String>()
        var trackedAncestors = Set<String>()

        func belongsToMinute(_ event: FileSystemEvent) -> Bool {
            guard let minuteTarget else { return false }
            return fromTrackedScan || trackedDeferredPaths.contains(event.path) ||
                (event.firstEventID != 0 && event.firstEventID <= minuteTarget)
        }

        mutating func trackMinutePaths() {
            guard minuteTarget != nil else { return }
            trackedPaths = Set(events.lazy.filter(belongsToMinute).map(\.path))
            for path in trackedPaths {
                var parent = PathRules.parentOfNormalizedPath(path)
                while let key = parent, trackedAncestors.insert(key).inserted, key != rootPath {
                    parent = PathRules.parentOfNormalizedPath(key)
                }
            }
        }

        func trackedScope(_ path: String) -> Bool {
            guard !trackedPaths.isEmpty else { return false }
            if trackedAncestors.contains(path) { return true }
            var candidate: String? = path
            while let key = candidate {
                if trackedPaths.contains(key) { return true }
                candidate = key == rootPath ? nil : PathRules.parentOfNormalizedPath(key)
            }
            return false
        }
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
        fromTrackedScan: Bool = false,
        fileReads: [String: FileMetadata?]? = nil,
        oldestEventDate: Date? = nil,
        liveOverflow: Bool = false
    ) {
        guard suspension == nil else { return }
        latestReceivedEventID = max(latestReceivedEventID, filteredThrough)
        guard !events.isEmpty else {
            if filteredThrough > 0, finishEventCursorLocked(through: filteredThrough, processingFailed: earlierSliceFailed) {
                store.activity?.caughtUp()
                verifyStartupReplayIfReady()
                scheduleSaveLocked()
            }
            return
        }
        let outerBatch = runningBatch
        runningBatch = (events.count, oldestEventDate ?? Date())
        defer { runningBatch = outerBatch }
        let repairingCoverage = events.contains { event in
            store.coverage.retryPaths[event.path] != nil
        }
        let replay = awaitingHistory || events.contains { $0.eventID != 0 && $0.eventID <= activityResumeFence }
        let source: ActivitySource = repairingCoverage ? .coverage : (isRecoveryReplay ? .recovery : (replay ? .replay : .live))
        let recorder = diagnostics
        let allocatedBefore = recorder.flatMap { _ in store.totals(at: store.rootPath)?.allocatedSize }
        let ownsBatch = store.beginActivityBatch(source: source)
        var tail: EventTailTiming?
        defer {
            tail?.accountingStarted = DispatchTime.now().uptimeNanoseconds
            finishObservedBatch(ownsBatch, timing: tail)
            if let tail, let recorder {
                tail.finish(to: recorder, count: events.count, cursor: store.lastEventID, source: source)
            }
        }
        noteEventsDuringScans(events)
        var batch = EventBatch(
            events: events, filteredThrough: filteredThrough, source: source, allowDeferral: allowDeferral,
            isRecoveryReplay: isRecoveryReplay, comparedDirectoryListing: comparedDirectoryListing,
            allocatedBefore: allocatedBefore, clock: BatchClock(enabled: recorder != nil),
            maximumEventID: filteredThrough, processingFailed: earlierSliceFailed, rootPath: store.rootPath,
            rootDevice: rootDevice,
            minuteTarget: minuteWork?.target, fromTrackedScan: fromTrackedScan, trackedDeferredPaths: trackedDeferredPaths
        )
        batch.fileReads = fileReads
        pruneRecentDirectoryWork()
        batch.trackMinutePaths()
        defer { reportFailures(of: batch) }

        for event in events {
            planEventLocked(event, in: &batch)
            queue.pause()
        }
        if requestRecoveryIfNeededLocked(for: &batch, allowFullRebuild: allowFullRebuild) { return }
        guard verifyRootLocked() else { return }
        applyDirectChangesLocked(&batch)
        guard suspension == nil else { return }
        reconcilePlannedDirectoriesLocked(&batch, preparedListings: preparedListings)
        if let recorder {
            if recorder.isEnabled { tail = EventTailTiming() }
            recordEventBatchLocked(batch, to: recorder, liveOverflow: liveOverflow)
            tail?.recorded = DispatchTime.now().uptimeNanoseconds
        }
        scheduleSaveLocked()
        tail?.scheduled = DispatchTime.now().uptimeNanoseconds
    }

    /// Keep events that arrive during a background scan, and stop the scan when
    /// its root or an ancestor was removed or renamed.
    private func noteEventsDuringScans(_ events: [FileSystemEvent]) {
        if let work = calibrationWork {
            work.journal.append(contentsOf: events.filter { work.segment.covers($0.path, roots: work.roots) })
        }
        guard deepWorkInProgress else { return }
        deepWorkJournal?.append(contentsOf: events)
        guard let activePath = deepWorkQueue.first else { return }
        let invalidating = UInt32(kFSEventStreamEventFlagItemRemoved | kFSEventStreamEventFlagItemRenamed)
        if events.contains(where: { $0.flags & invalidating != 0 && PathRules.contains(activePath, under: $0.path) }) {
            deepWorkCancellation?.cancel()
        }
    }

    private func pruneRecentDirectoryWork() {
        let started = Date()
        if started.timeIntervalSince(lastDirectoryWorkPrune) >= 1 {
            recentDirectoryWork = recentDirectoryWork.filter { started.timeIntervalSince($0.value) < 1 }
            lastDirectoryWorkPrune = started
        }
    }

    private func noteFailure(_ error: Error, path: String, stage: String, tracked: Bool, in batch: inout EventBatch) {
        recordFailure(error, under: path)
        let failure = (error, path, stage, tracked)
        if isCoverageDenial(error, under: path) {
            if batch.firstDenial == nil || (tracked && batch.firstDenial?.tracked == false) { batch.firstDenial = failure }
        } else {
            batch.processingFailed = true
            if batch.firstFailure == nil || (tracked && batch.firstFailure?.tracked == false) { batch.firstFailure = failure }
        }
    }

    private func reportFailures(of batch: EventBatch) {
        for failure in [batch.firstFailure, batch.firstDenial].compactMap({ $0 }) {
            recordMinuteFailure(failure.error, under: failure.path, stage: failure.stage,
                                source: batch.source, cursor: batch.maximumEventID, tracked: failure.tracked)
        }
    }

    // MARK: Planning

    private var rootDevice: Int32? { store.identity(atPath: store.rootPath)?.deviceID }

    /// The stream also reports files of disks mounted below the root. Only their
    /// mount points belong to this index, as in a scan.
    private func isInsideOtherVolume(_ item: FileMetadata, rootDevice: Int32?) -> Bool {
        guard item.identity.deviceID != rootDevice, item.path != store.rootPath,
              let parent = PathRules.parentOfNormalizedPath(item.path) else { return false }
        return !scanner.isSameVolume(parent, as: store.rootPath)
    }

    private func planEventLocked(_ event: FileSystemEvent, in batch: inout EventBatch) {
        batch.maximumEventID = max(batch.maximumEventID, event.eventID)
        latestReceivedEventID = max(latestReceivedEventID, event.eventID)
        if event.uncertaintyFlags != 0 {
            batch.uncertaintyFlags |= event.uncertaintyFlags
            return
        }
        if event.flags & Self.historyDoneFlag != 0 {
            guard suspension == nil else { return }
            awaitingHistory = false
            status.eventQueueCaughtUp = !awaitingEvents
            status.isCaughtUp = status.eventQueueCaughtUp && !status.hasIncompleteSubtrees
            hasEscalatedCatchupWork = false
            return
        }
        let path = event.path
        if !store.cleanDeferredDirectories.isEmpty {
            // A repeated hint can cover a silent sibling even when it
            // produces no store mutation. A replaced ancestor covers its subtree.
            let subtreeFlags = UInt32(kFSEventStreamEventFlagItemRemoved | kFSEventStreamEventFlagItemRenamed
                | kFSEventStreamEventFlagItemCreated | kFSEventStreamEventFlagMustScanSubDirs)
            store.noteDeferredDirectoryChange(at: path, includingDescendants: event.flags & subtreeFlags != 0)
        }
        guard planMissingAncestorsLocked(of: event, in: &batch) else { return }
        if event.flags & UInt32(kFSEventStreamEventFlagMustScanSubDirs) != 0 {
            do {
                let metadata = try scanner.metadata(atNormalizedPath: path)
                if let metadata, isInsideOtherVolume(metadata, rootDevice: batch.rootDevice) { return }
                batch.directMetadata[path] = .some(metadata)
                if metadata?.kind == .directory {
                    batch.deepPaths.insert(path)
                }
            } catch {
                noteFailure(error, path: path, stage: "deep_root_metadata", tracked: batch.belongsToMinute(event), in: &batch)
            }
            return
        }
        planReportedPathLocked(event, in: &batch)
    }

    /// Returns false when the reported path cannot attach to the index.
    private func planMissingAncestorsLocked(of event: FileSystemEvent, in batch: inout EventBatch) -> Bool {
        let path = event.path
        // A descendant may be the only event for a newly moved directory tree.
        // Start at the first missing component so that the replacement can attach.
        var missingAncestors: [String] = []
        var child = path
        while child != store.rootPath, let parent = PathRules.parentOfNormalizedPath(child), parent != store.rootPath,
              PathRules.contains(parent, under: store.rootPath), !batch.knownDirectories.contains(parent) {
            if store.kind(at: parent) == .directory {
                if batch.events.count > 1 { batch.knownDirectories.insert(parent) }
                break
            }
            missingAncestors.append(parent)
            child = parent
        }
        if let highest = missingAncestors.last {
            do {
                for ancestor in missingAncestors.reversed() {
                    let metadata = try scanner.metadata(atNormalizedPath: ancestor)
                    if let metadata, isInsideOtherVolume(metadata, rootDevice: batch.rootDevice) { return false }
                    batch.directMetadata[ancestor] = .some(metadata)
                    guard let metadata, metadata.kind == .directory,
                          scanner.canDescend(into: metadata, from: store.rootPath) else { return false }
                    batch.deepPaths.insert(highest)
                }
            } catch {
                noteFailure(error, path: highest, stage: "ancestor_metadata", tracked: batch.belongsToMinute(event), in: &batch)
                return false
            }
        }
        return true
    }

    private func planReportedPathLocked(_ event: FileSystemEvent, in batch: inout EventBatch) {
        let path = event.path
        let structural = UInt32(kFSEventStreamEventFlagItemCreated | kFSEventStreamEventFlagItemRemoved | kFSEventStreamEventFlagItemRenamed)
        if batch.allowDeferral, batch.fileReads == nil, event.flags & structural == 0,
           let parent = PathRules.parentOfNormalizedPath(path),
           let last = recentDirectoryWork[parent],
           Date().timeIntervalSince(last) < 1 {
            deferEventLocked(event, at: path, tracked: batch.belongsToMinute(event))
            scheduleDeferredEvents()
            return
        }
        do {
            let metadata = try batch.fileReads?[path] ?? scanner.metadata(atNormalizedPath: path)
            if let metadata, isInsideOtherVolume(metadata, rootDevice: batch.rootDevice) { return }
            batch.directMetadata[path] = .some(metadata)
            // A folder stream can miss siblings during a rename/delete burst.
            // Whole volumes follow the reported files. Explicit directory and
            // MustScanSubDirs hints still reconcile the requested scope.
            if !batch.comparedDirectoryListing, !monitorsWholeVolume, path != store.rootPath, event.flags & structural != 0,
               event.flags & UInt32(kFSEventStreamEventFlagItemIsDir) == 0,
               (metadata?.kind ?? store.kind(at: path)) != .directory,
               let parent = PathRules.parentOfNormalizedPath(path) {
                if batch.allowDeferral {
                    if deferredEvents[parent] == nil {
                        deferEventLocked(FileSystemEvent(path: parent, flags: 0, eventID: event.eventID,
                                                         firstEventID: event.firstEventID), at: parent,
                                         tracked: batch.belongsToMinute(event))
                    } else if batch.belongsToMinute(event) {
                        minuteWork?.deferredPaths.insert(parent)
                    }
                    scheduleDeferredEvents()
                } else {
                    batch.shallowPaths.insert(parent)
                }
            }
            if let metadata, metadata.kind == .directory {
                let isNew = store.identity(atPath: path) != metadata.identity
                if store.coverage.retryPaths[path] != nil {
                    batch.deepPaths.insert(path)
                } else if isNew {
                    batch.deepPaths.insert(path)
                    batch.delayableDeepPaths.insert(path)
                } else if batch.allowDeferral, let last = recentDirectoryWork[path], Date().timeIntervalSince(last) < 1 {
                    batch.directMetadata.removeValue(forKey: path)
                    deferEventLocked(event, at: path, tracked: batch.belongsToMinute(event))
                    scheduleDeferredEvents()
                } else if batch.allowDeferral, batch.source == .live, watcher != nil, deferredEvents.count < 64,
                          store.hasWideMappedDirectory(at: path, minimum: 4096) {
                    // The first hint for a wide directory can itself be slow.
                    // Start the existing bounded reader now. The same journal
                    // still fences the cursor and owns retries and cancellation.
                    batch.directMetadata.removeValue(forKey: path)
                    deferEventLocked(event, at: path, tracked: batch.belongsToMinute(event))
                    scheduleDeferredEvents(delay: 0)
                } else {
                    batch.shallowPaths.insert(path)
                }
            }
        } catch {
            noteFailure(error, path: path, stage: "event_metadata", tracked: batch.belongsToMinute(event), in: &batch)
        }
    }

    /// Drop scans nested under another planned scan and estimate the rest.
    private func finishPlanning(_ batch: inout EventBatch) {
        batch.plannedDirectPathCount = batch.directMetadata.count
        if !batch.deepPaths.isEmpty {
            if batch.deepPaths.count > 1 {
                let roots = batch.deepPaths
                batch.deepPaths = roots.filter { path in
                    guard let parent = PathRules.parentOfNormalizedPath(path) else { return true }
                    return !ReconciliationPlanner.covers(parent, roots: roots)
                }
            }
            batch.plannedDeepRootCount = batch.deepPaths.count
            batch.estimatedDeepRecordCount = batch.deepPaths.reduce(0) { result, path in
                let totals = store.totals(at: path)
                return result + Int(totals?.fileCount ?? 0) + Int(totals?.directoryCount ?? 0)
            }
        }
    }

    /// Hands the whole batch to recovery when events were lost, or when a full
    /// rebuild costs less than the planned work. Otherwise the plan is final.
    private func requestRecoveryIfNeededLocked(for batch: inout EventBatch, allowFullRebuild: Bool) -> Bool {
        if batch.uncertaintyFlags != 0 {
            if batch.isRecoveryReplay {
                recoveryNeedsRestart = true
            } else {
                requestRecoveryLocked(reason: "event-uncertainty", buffering: batch.events, filteredThrough: batch.filteredThrough,
                                      context: ["uncertaintyFlags": String(batch.uncertaintyFlags)])
            }
            return true
        }
        finishPlanning(&batch)
        if allowFullRebuild, !deepWorkInProgress, deepWorkQueue.isEmpty, ReconciliationPlanner.shouldRebuildAll(
            recordCount: store.recordCount,
            directPathCount: hasEscalatedCatchupWork ? 0 : batch.plannedDirectPathCount,
            deepRootCount: batch.plannedDeepRootCount,
            estimatedDeepRecords: batch.estimatedDeepRecordCount,
            scopedSubtree: batch.deepPaths.count == 1 && !batch.deepPaths.contains(store.rootPath)
        ) {
            hasEscalatedCatchupWork = true
            requestRecoveryLocked(
                reason: "reconciliation-escalation",
                buffering: batch.events,
                filteredThrough: batch.filteredThrough,
                context: [
                    "plannedDirectPaths": String(batch.plannedDirectPathCount),
                    "plannedDeepRoots": String(batch.plannedDeepRootCount),
                    "estimatedDeepRecords": String(batch.estimatedDeepRecordCount),
                    "recordCount": String(store.recordCount)
                ]
            )
            return true
        }
        return false
    }

    // MARK: Applying

    private func applyDirectChangesLocked(_ batch: inout EventBatch) {
        var parentPaths = Set<String>()
        var removedPaths: [String] = []
        // Install reported descendants even when their larger background scope
        // is waiting or has inaccessible siblings. Parents must attach first.
        let ordered = batch.directMetadata.map { (path: $0.key, metadata: $0.value, length: $0.key.utf8.count) }
            .sorted { $0.length < $1.length }
        // Even a small external batch can span several wide directories.
        if batch.clock.enabled && (ordered.count >= 32 || (externalStream && ordered.count > 1)) {
            batch.clock.beforePreload = ProcessSample()
        }
        batch.clock.preload = batch.clock.now()
        let (previous, readers) = queue.readableCountingDrain {
            store.prepareSharedAllocation()
            batch.clock.allocationReady = batch.clock.now()
            batch.clock.lookup = store.findNamedChildren(ordered.map(\.path))
            batch.clock.namesReady = batch.clock.now()
            let movingFiles = batch.events.contains { $0.flags & UInt32(kFSEventStreamEventFlagItemRenamed) != 0 }
            let result = store.prepareUpdates(ordered, movingFiles: movingFiles) { $0.metadata }
            batch.clock.rowsReady = batch.clock.now()
            return result
        }
        defer { store.forgetNamedChildren() }
        batch.clock.apply = batch.clock.now()
        batch.clock.readersAtClose = readers
        if batch.clock.beforePreload != nil { batch.clock.afterPreload = ProcessSample() }
        let installedAt = Date()
        var siblings: IndexStore.EventParent?
        let moves = previous?.moveHints()
        for (path, metadata, _) in ordered {
            let parent = PathRules.parentOfNormalizedPath(path)
            if let parent {
                parentPaths.insert(parent)
                recentDirectoryWork[parent] = installedAt
            }
            if let metadata {
                if !store.applyEvent(metadata, parentPath: parent, siblings: &siblings, previous: previous, moves: moves) {
                    batch.deepPaths.insert(parent ?? store.rootPath)
                } else if metadata.kind != .directory, store.coverage.retryPaths[path] != nil {
                    replaceIssues(under: path)
                }
            } else {
                removedPaths.append(path)
            }
            queue.pause()
        }
        if recentDirectoryWork.count > 4_096 {
            let oldest = recentDirectoryWork.sorted { $0.value < $1.value }.prefix(recentDirectoryWork.count - 4_096)
            for (path, _) in oldest {
                recentDirectoryWork.removeValue(forKey: path)
            }
        }
        batch.clock.removal = batch.clock.now()
        store.removeBatch(removedPaths, afterEach: queue.pause)
        clearIssuesForRemovals(removedPaths)
        batch.clock.parents = batch.clock.now()
        if batch.deepPaths.isEmpty { queue.readable { store.prepareParentComparisons(parentPaths) } }
        var parents: [FileMetadata] = []
        for path in parentPaths where !ReconciliationPlanner.covers(path, roots: batch.deepPaths) {
            if let metadata = try? scanner.metadata(atNormalizedPath: path),
               !isInsideOtherVolume(metadata, rootDevice: batch.rootDevice) { parents.append(metadata) }
            queue.pause()
        }
        guard parents.isEmpty || verifyRootLocked() else { return }
        for metadata in parents {
            _ = store.apply(metadata)
            queue.pause()
        }
    }

    /// Queue subtree scans, compare the planned folders one level deep, then
    /// advance the event cursor.
    private func reconcilePlannedDirectoriesLocked(_ batch: inout EventBatch, preparedListings: [String: PreparedListing]) {
        if store.activity != nil, batch.source != .live {
            for path in batch.deepPaths { activityDeepSources[path] = batch.source }
        }
        batch.clock.enqueue = batch.clock.now()
        enqueueDeepWorkLocked(batch.deepPaths, delayable: batch.delayableDeepPaths,
                              tracked: Set(batch.deepPaths.filter(batch.trackedScope)))
        scheduleDeepWork()
        batch.clock.shallow = batch.clock.now()
        for path in batch.shallowPaths where !ReconciliationPlanner.covers(path, roots: batch.deepPaths) {
            do {
                try reconcileLocked(path: path, deep: false, prepared: preparedListings[path], allowPresentation: true)
                recentDirectoryWork[path] = Date()
            } catch {
                noteFailure(error, path: path, stage: "shallow_reconcile", tracked: batch.trackedScope(path), in: &batch)
            }
            guard suspension == nil else { return }
            queue.pause()
        }
        scheduleDeepWork()
        if batch.processingFailed && pendingEvents.slicingLive { pendingEvents.earlierSliceFailed = true }
        finishEventCursorLocked(through: batch.maximumEventID, processingFailed: batch.processingFailed)
    }

    /// Phase costs are only added for slow or large batches. Never record paths or names.
    private func recordEventBatchLocked(_ batch: EventBatch, to recorder: DiagnosticsRecorder, liveOverflow: Bool) {
        let clock = batch.clock
        updateQueueMetricsLocked()
        var event = DiagnosticsEvent(category: "events")
        event.events = batch.events.count
        event.eventID = store.lastEventID
        event.revision = store.revision
        event.records = store.recordCount
        let end = clock.now()
        let elapsed = Double(end - clock.start) / 1e6
        event.durationMilliseconds = elapsed
        event.issueCount = status.totalIssueCount
        event.allocatedBytes = store.totals(at: store.rootPath)?.allocatedSize
        event.details = [
            "receivedThroughEventID": String(batch.maximumEventID),
            "source": batch.source.rawValue,
            "deepPaths": String(batch.deepPaths.count),
            "shallowPaths": String(batch.shallowPaths.count),
            "caughtUp": String(status.isCaughtUp),
            "failed": String(batch.processingFailed),
            "fullRebuild": "false",
            "plannedDeepRoots": String(batch.plannedDeepRootCount),
            "estimatedDeepRecords": String(batch.estimatedDeepRecordCount),
            "plannedDirectPaths": String(batch.plannedDirectPathCount),
            "catchupEscalated": String(hasEscalatedCatchupWork),
            "eventQueueCaughtUp": String(status.eventQueueCaughtUp),
            "hasIncompleteSubtrees": String(status.hasIncompleteSubtrees),
            "recoveryReplay": String(batch.isRecoveryReplay),
            "pendingEvents": String(status.pendingEventCount),
            "recoveryEvents": String(status.recoveryEventCount),
            "deferredEvents": String(status.deferredEventCount),
            "deepQueue": String(status.queuedDeepScanCount),
            "oldestEventMilliseconds": String(status.oldestEventAgeMilliseconds)
        ]
        if let before = batch.allocatedBefore, let after = event.allocatedBytes {
            event.details["allocatedDeltaBytes"] = String(after - before)
        }
        if liveOverflow { event.details["liveOverflow"] = "true" }
        if elapsed >= 50 || batch.events.count >= 256 {
            func ms(_ a: UInt64, _ b: UInt64) -> String { String(Double(b - a) / 1e6) }
            event.details["threadCPUMilliseconds"] = ms(clock.cpuStart, clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID))
            event.details["planMilliseconds"] = ms(clock.start, clock.preload)
            event.details["preloadMilliseconds"] = ms(clock.preload, clock.apply)
            event.details["allocationReadyMilliseconds"] = ms(clock.preload, clock.allocationReady)
            event.details["nameLookupMilliseconds"] = ms(clock.allocationReady, clock.namesReady)
            event.details["coldLookupDirectories"] = String(clock.lookup.coldDirectories)
            event.details["coldLookupRows"] = String(clock.lookup.coldRows)
            event.details["compactLookupDirectories"] = String(clock.lookup.compactDirectories)
            event.details["prepareRowsMilliseconds"] = ms(clock.namesReady, clock.rowsReady)
            event.details["readerDrainMilliseconds"] = ms(clock.rowsReady, clock.apply)
            event.details["readersAtClose"] = String(clock.readersAtClose)
            // Process counters include parallel decoders and unrelated requests.
            if let a = clock.beforePreload, let b = clock.afterPreload {
                if b.thread >= a.thread { event.details["preloadThreadCPUMilliseconds"] = ms(a.thread, b.thread) }
                if b.process >= a.process { event.details["preloadProcessCPUMilliseconds"] = ms(a.process, b.process) }
                if let first = a.reads, let last = b.reads, last >= first {
                    event.details["preloadProcessReadBytes"] = String(last - first)
                }
                if let first = a.pageIns, let last = b.pageIns, last >= first {
                    event.details["preloadProcessPageIns"] = String(last - first)
                }
                event.details["preloadProcessRunnableMilliseconds"] =
                    ProcessSample.milliseconds(from: a.runnableTicks, to: b.runnableTicks)
                event.details["preloadProcessPageWaitMilliseconds"] =
                    ProcessSample.milliseconds(from: a.pageWaitTicks, to: b.pageWaitTicks)
            }
            event.details["applyMilliseconds"] = ms(clock.apply, clock.removal)
            event.details["removalMilliseconds"] = ms(clock.removal, clock.parents)
            event.details["parentMilliseconds"] = ms(clock.parents, clock.enqueue)
            event.details["enqueueDeepMilliseconds"] = ms(clock.enqueue, clock.shallow)
            event.details["shallowMilliseconds"] = ms(clock.shallow, end)
        }
        addEventCounts(to: &event)
        // Keep the work that occupied this queue next to the slow callback
        // even after routine traffic rotates out of the detailed log.
        if elapsed >= 1000 {
            event.details["startUptime"] = String(Double(clock.start) / 1e9)
            event.details["endUptime"] = String(Double(end) / 1e9)
        }
        recorder.record(event, preserve: elapsed >= 1000)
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

    private func scheduleDeferredEvents(delay: TimeInterval = 1) {
        guard deferredWork == nil, !deferredEvents.isEmpty else { return }
        let ticket = ScanCancellation()
        deferredWork = ticket
        queue.asyncAfter(deadline: .now() + delay) {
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
        // Limit decoded old rows across all directories and the one retry,
        // independently of the record limit on file-system listings.
        var rowBudget = Self.maximumBrowsedDirectoryEntries / 2 - retained.values.reduce(0) { $0 + ($1.rows?.count ?? 0) }
        let targets = directories.filter { retained[$0.path] == nil }.map { directory in
            let input = store.listingInput(at: directory.path, limit: rowBudget)
            rowBudget -= input?.count ?? 0
            return (directory, input)
        }
        store.trackDeferredDirectories(paths)
        let scanner = scanner, diagnostics = diagnostics
        let readers = readers
        readers.enter()
        deferredReadQueue.async { [weak self] in
            defer { readers.leave() }
            var listings = retained
            var capacity = limit - retained.values.reduce(0) { $0 + $1.records.count }
            for (directory, input) in targets {
                guard !ticket.isCancelled else { return }
                let started = diagnostics.map { _ in ProcessInfo.processInfo.systemUptime }
                guard let records = try? scanner.prefetchDirectory(directory, limit: capacity, cancellation: ticket) else { continue }
                let rows = input?.prepare(cancellation: ticket)
                guard !ticket.isCancelled else { return }
                listings[directory.path] = PreparedListing(directory: directory, records: records, rows: rows)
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
        // A delayed parent listing can be the last replay work. Controllers
        // without an activity ledger do not finish an observed batch.
        verifyStartupReplayIfReady()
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
        guard suspension == nil, !deepWorkInProgress, calibrationWork == nil, let path = deepWorkQueue.first else { return }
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
            if pendingSave && overlayExceedsLimit {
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
        let indexRoot = store.rootPath
        readers.enter()
        Task.detached(priority: .utility) {
            let controller = controller.value
            defer { controller.readers.leave() }
            do {
                var scanner = controller.scanner.limitingWorkers(to: Self.backgroundScanWorkerLimit)
                scanner.cancellation = cancellation
                scanner.indexRoot = indexRoot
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
        guard verifyRootLocked() else { return }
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
        var installRoute = unreadable.isEmpty ? "direct" : "preserveUnreadable"
        let (installed, sources) = store.recordingMoveSources {
            guard let (differences, concurrent) = comparison else {
                return store.reconcileSubtree(from: replacement, at: path, pause: queue.pause)
            }
            installRoute = "compared"
            return store.installComparedSubtrees(from: replacement, at: [path], differences: differences, concurrent: concurrent,
                                                 on: queue, onFallback: { installRoute = $0.rawValue })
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
        let relevantEvents = buffered.filter { PathRules.contains($0.path, under: path) } + movedAgain(sources, outside: [path])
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
        guard generation == workGeneration, verifyRootLocked() else { return }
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
            restartReplay = .unavailable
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
        } else if suspension != nil {
            return
        } else {
            recordFailure(error, under: path)
            guard suspension == nil else { return }
            recordMinuteFailure(error, under: path, stage: "deep_reconcile", source: activityDeepSources[path],
                                cursor: nil, tracked: tracked)
            if isCoverageDenial(error, under: path) {
                let identity = (try? scanner.metadata(at: path))?.identity
                permissionRetries[path] = PermissionRetry(ready: .now() + permissionRetryDelay, identity: identity)
            } else {
                restartReplay = .unavailable
                status.isCaughtUp = false
                status.eventQueueCaughtUp = false
                scheduleSaveLocked()
                scheduleDeepWork()
                return
            }
        }
        if !awaitingEvents, deepWorkQueue.isEmpty, pendingEvents.isEmpty, deferredEvents.isEmpty, !processingScheduled, latestReceivedEventID > 0 {
            store.setLastEventID(latestReceivedEventID)
            status.eventQueueCaughtUp = true
            status.isCaughtUp = status.eventQueueCaughtUp && !status.hasIncompleteSubtrees
            store.activity?.caughtUp()
        }
        verifyStartupReplayIfReady()
        scheduleSaveLocked()
        scheduleDeepWork()
    }

    private func reconcileVanishedDeepRoot(_ error: Error, at path: String) -> Bool {
        guard case let ScanError.posix(_, failedPath, code) = error, failedPath == path,
              code == ENOENT || code == ENOTDIR else { return false }
        do {
            let current = try scanner.metadata(at: path)
            guard verifyRootLocked() else { return false }
            if let current { return current.kind != .directory && store.apply(current) }
            store.remove(at: path)
            return true
        } catch {
            return false
        }
    }

    private func reconcileLocked(path: String, deep: Bool, prepared: PreparedListing? = nil,
                                 allowPresentation: Bool = false) throws {
        guard PathRules.contains(path, under: store.rootPath) else { return }
        guard let directory = try scanner.metadata(at: path) else {
            try requireRootLocked()
            store.remove(at: path)
            if path != store.rootPath { replaceIssues(under: path) }
            return
        }
        guard directory.kind == .directory else {
            try requireRootLocked()
            if !store.apply(directory), let parent = PathRules.parent(of: path) {
                try reconcileLocked(path: parent, deep: false)
            }
            return
        }
        guard scanner.canDescend(into: directory, from: store.rootPath) else {
            try requireRootLocked()
            if isInsideOtherVolume(directory, rootDevice: rootDevice) {
                store.remove(at: path)
            } else {
                _ = store.apply(directory)
                // Both must agree, so that a failed read removes nothing.
                if directory.identity.deviceID != rootDevice, !scanner.isSameVolume(path, as: store.rootPath) {
                    store.removeBatch(Array(store.childPaths(at: path)))
                }
            }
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
            try requireRootLocked()
            guard store.reconcileSubtree(from: replacement, at: path, pause: queue.pause) else {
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

        let readStart = diagnostics.map { _ in ProcessInfo.processInfo.systemUptime }
        let revisionBefore = store.revision
        let reuse = prepared.map { directory.isSemanticallyEqual(to: $0.directory) && hasBrowsableAncestors(path) } ?? false
        // A slow directory enumeration reads only the filesystem. Keep the
        // last complete index readable until the listing can be applied.
        let listing = Result {
            if reuse { return prepared?.records ?? [] }
            guard allowPresentation else { return try scanner.readDirectory(at: path) }
            return try queue.readable { try scanner.readDirectory(at: path) }
        }
        try requireRootLocked()
        guard store.apply(directory) || store.identity(atPath: path) != nil else {
            throw ScanError.posix(operation: "insert directory", path: path, code: ENOENT)
        }
        let current: [FileMetadata]
        do {
            current = try listing.get()
        } catch {
            guard path != store.rootPath, reconcileVanishedDeepRoot(error, at: path) else { throw error }
            replaceIssues(under: path)
            return
        }
        let diffStart = diagnostics.map { _ in ProcessInfo.processInfo.systemUptime }
        // A single parent hint can uncover thousands of removed children.
        // Keep coverage consistent even if a later insertion fails.
        do {
            var removed: [String] = []
            defer { clearIssuesForRemovals(removed) }
            try store.reconcileChildren(of: path, with: current, prepared: prepared?.rows,
                                        didRemove: { removed.append($0) },
                                        needsDeepScan: { enqueueDeepWorkLocked($0) })
        }
        if let diagnostics, let readStart, let diffStart {
            let end = ProcessInfo.processInfo.systemUptime
            var event = DiagnosticsEvent(category: "shallow_reconcile")
            event.records = current.count
            event.revision = store.revision - revisionBefore
            event.durationMilliseconds = (end - readStart) * 1000
            event.details = ["uptime": String(end), "prepared": String(reuse), "readMilliseconds": String((diffStart - readStart) * 1000),
                             "diffMilliseconds": String((end - diffStart) * 1000)]
            diagnostics.record(event)
        }
    }
}
