import Foundation
import SpaceHelperCore

/// Decides when one writable location saves its history and calibrates. The
/// window and the background service poll at their own pace and share these rules.
@MainActor package final class MonitoringMaintenance {
    package let session: MonitoringSession
    package var calibrationInterval: TimeInterval {
        didSet {
            if !calibrationInterval.isFinite { inspectionTask?.cancel() }
            applyInterval()
        }
    }
    package var lowIOCalibration: Bool
    package private(set) var journal: CalibrationJournal
    package private(set) var isCalibrating = false
    package private(set) var isSavingHistory = false
    private let root: String
    private let sampleSystemLoad: Bool
    private let historyQueue: DispatchQueue
    /// Low IO reads for a quarter of the time, however large the location is.
    private static let lowIORestRatio = 3.0
    var segmentRecordLimit: Int?
    private var finished = false
    private var rest: Task<Void, Never>?
    private var segmentTask: Task<(CalibrationStep, UInt64?), Never>?
    private var historyRequest: WorkBudget.Request?
    /// Journals that wait for the index checkpoint with their corrections.
    private var unsaved: [(revision: UInt64, journal: CalibrationJournal)] = []
    private var observedSaves = 0
    private var isBehind = false
    private var idle = IndexIdlePolicy()
    private var wake = WakeGrace()
    private var lastLocalCheck = Date.distantPast
    private var screened: [FileIdentity: ScreenedDirectory] = [:]
    private static let screenLimit = 96
    private var inspectionTask: Task<DirectoryInspectionResult, Never>?
    private var lastRepairCheck = Date.distantPast
    private var lastHistorySave = Date.distantPast
    private var historyInterval: TimeInterval = 60
    private var savedRevision: UInt64 = 0
    private var historyGeneration: UInt64 = 0

    package init(session: MonitoringSession, root: String, journal: CalibrationJournal,
                 calibrationInterval: TimeInterval, lowIOCalibration: Bool, historyQueue: DispatchQueue,
                 sampleSystemLoad: Bool = false) {
        self.session = session
        self.root = root
        self.journal = journal
        self.calibrationInterval = calibrationInterval
        self.lowIOCalibration = lowIOCalibration
        self.historyQueue = historyQueue
        self.sampleSystemLoad = sampleSystemLoad
        // The setting may have changed while this location was not monitored.
        applyInterval()
        if sampleSystemLoad { session.controller.workBudget.sampleMonitoringLoad() }
    }

    /// Ignore later results and return the journal for the closing checkpoint.
    package func finish() -> CalibrationJournal {
        finished = true
        rest?.cancel()
        inspectionTask?.cancel()
        segmentTask?.cancel()
        cancelPendingHistory()
        return journal
    }

    private func cancelPendingHistory() {
        session.controller.workBudget.cancel(historyRequest)
        historyRequest = nil
        isSavingHistory = false
    }

    package func saveHistoryIfDue(revision: UInt64, now: Date) {
        guard !finished, !isSavingHistory, revision > savedRevision,
              now.timeIntervalSince(lastHistorySave) >= historyInterval else { return }
        let checkpoint = session.historyCheckpoint()
        let generation = historyGeneration
        isSavingHistory = true
        lastHistorySave = now
        // Only the generation is captured while waiting. The potentially
        // large activity archive is frozen on the worker after admission.
        historyRequest = session.controller.workBudget.submit(.historySave) { [weak self, historyQueue] request, permit in
            historyQueue.async { [weak self] in
                defer { withExtendedLifetime(permit) {} }
                let result: Result<Void, Error> = Result { try checkpoint.save(periodic: true) }
                Task { @MainActor in
                    guard let self, self.historyRequest === request else { return }
                    self.historyRequest = nil
                    self.isSavingHistory = false
                    guard self.historyGeneration == generation else { return }
                    switch result {
                    case .success:
                        self.session.controller.reportHistoryWrite(nil)
                        self.savedRevision = revision
                        self.historyInterval = 60
                    case .failure(let error) where error is CancellationError:
                        break
                    case .failure(let error):
                        self.session.controller.reportHistoryWrite(CheckpointIssue(error))
                        self.historyInterval = min(300, self.historyInterval * 2)
                    }
                }
            }
        }
    }

    package func clearHistory(now: Date = Date()) {
        historyGeneration &+= 1
        cancelPendingHistory()
        historyInterval = 60
        session.controller.reportHistoryWrite(nil)
        session.clearHistory(now: now)
        savedRevision = session.activity.persistenceRevision
    }

    package func restoreBaseline(status: MonitoringStatus, allocated: Int64?, now: Date) {
        guard !finished, journal.restoreBaseline(status: status, allocated: allocated,
                                                 interval: calibrationInterval, now: now) else { return }
        saveJournal()
    }

    private func applyInterval() {
        guard !finished, calibrationInterval.isFinite,
              journal.applyBaseDays(CalibrationJournal.baseDays(interval: calibrationInterval)) else { return }
        saveJournal()
    }

    package func dueCalibration(status: MonitoringStatus, allocated: Int64, now: Date) async -> CalibrationScope? {
        guard !finished, !isCalibrating, inspectionTask == nil else { return nil }
        // Restore first, so a recent scan does not count as overdue.
        restoreBaseline(status: status, allocated: allocated, now: now)
        guard !session.controller.workBudget.pausesMaintenance, status.readyForAutomaticCalibration, status.indexWriteIssue == nil, status.historyWriteIssue == nil,
              calibrationInterval.isFinite, session.controller.allowsAutomaticDiskIO,
              !wake.holding(uptime: ProcessInfo.processInfo.systemUptime) else { return nil }
        if journal.fullDue(at: now, interval: calibrationInterval) { return .full }
        // On the existing maintenance tick only. Do not wake a quiet disk
        // much later for a speculative repair, or postpone its full deadline.
        if let loss = status.pendingVerificationSince, now.timeIntervalSince(loss) <= LocalRepairHints.lifetime,
           now.timeIntervalSince(lastRepairCheck) >= LocalRepairHints.minimumInterval {
            lastRepairCheck = now
            let path = await Self.background { [controller = session.controller] in controller.takeLocalRepair() }
            guard !finished, !isCalibrating, calibrationInterval.isFinite else { return nil }
            if let path { return .directory(path) }
        }
        guard journal.shouldCheckLocal(at: now, lastCheck: lastLocalCheck) else { return nil }
        lastLocalCheck = now
        // Never let a hint hide repairs or an incomplete baseline. Bound
        // stale names (moves or deletions) even across long idle periods.
        let healthy = status.isCaughtUp && status.pendingVerificationSince == nil && !status.hasIncompleteSubtrees
        screened = screened.filter { $0.value.revisit + 86_400 > now }
        let candidates = healthy ? screened : [:]
        let directory = await Task.detached(priority: .utility) { [journal, session, root, candidates] in
            journal.nextLocalCandidate(controller: session.controller, root: root, now: now, screened: candidates)
        }.value
        guard let directory, !finished, !isCalibrating, !Task.isCancelled,
              calibrationInterval.isFinite else { return nil }
        guard healthy, screened.count < Self.screenLimit, journal.canInspect(directory, now: now) else {
            return .directory(directory.path)
        }
        let controller = session.controller
        let phase = Int(now.timeIntervalSince1970 / 86_400)
        let task = Task.detached(priority: .utility) { () -> DirectoryInspectionResult in
            guard let permit = controller.workBudget.tryBeginInspection() else { return .interrupted }
            defer { withExtendedLifetime(permit) {} }
            return controller.inspectDirectory(directory, phase: phase)
        }
        inspectionTask = task
        let result = await withTaskCancellationHandler { await task.value } onCancel: { task.cancel() }
        inspectionTask = nil
        guard !finished, !isCalibrating, !task.isCancelled, calibrationInterval.isFinite else { return nil }
        switch result {
        case .needsCalibration: return .directory(directory.path)
        case .interrupted: return nil
        case .unchanged:
            screened[directory.identity] = ScreenedDirectory(
                path: directory.path, revisit: journal.effectiveDate(for: directory) + 2 * 86_400)
            return nil
        }
    }

    /// Compares the target with the disk piece by piece. Monitoring and saves
    /// continue. Returns nil when another calibration is running or monitoring ended.
    package func calibrate(_ scope: CalibrationScope, automatic: Bool = false) async -> CalibrationResult? {
        guard !finished, !isCalibrating, !automatic || (session.controller.allowsAutomaticDiskIO && !session.controller.workBudget.pausesMaintenance) else { return nil }
        inspectionTask?.cancel()
        isCalibrating = true
        defer { isCalibrating = false }
        let controller = session.controller
        let target: String
        var pass = CalibrationPass(started: Date())
        var pacing = CalibrationPacing()
        let isFull: Bool
        switch scope {
        case .full:
            (target, isFull) = (root, true)
            if let unfinished = journal.pass, unfinished.canContinue(at: Date()) { pass = unfinished }
        case .directory(let path): (target, isFull) = (path, false)
        }
        let before = await Self.background { controller.withStore { $0.record(at: target)?.identity } }
        var clock = ContinuousClock.now
        var installed = pass.cursor != nil, isReadable = true, failures = 0
        var error: Error?
        scan: while true {
            let cursor = pass.cursor
            // Rejoin the queue for every segment. Neither low-IO rest nor
            // a retry on a busy volume holds up work on another volume.
            guard !finished, !Task.isCancelled else { return nil }
            // Decide before acquiring the shared disk permit. Other disks and
            // explicit operations can continue even if this one is behind.
            var limit = segmentRecordLimit
            let conserve = automatic && MaintenancePower.current.conserve
            if automatic {
                let status = await Self.background { controller.currentStatus() }
                guard !finished, !Task.isCancelled else { return nil }
                // Yield the pass without advancing its journal or deadline.
                // The next live change may resume a saved full-pass cursor.
                guard !controller.workBudget.pausesMaintenance, controller.allowsAutomaticDiskIO, status.indexWriteIssue == nil, status.historyWriteIssue == nil else { return nil }
                if wake.holding(uptime: ProcessInfo.processInfo.systemUptime) {
                    await pause(2)
                    continue
                }
                let decision = pacing.next(status, constrained: controller.workBudget.constrained || conserve,
                                           uptime: ProcessInfo.processInfo.systemUptime)
                if decision.wait > 0 {
                    await pause(decision.wait)
                    continue
                }
                if let bound = decision.limit { limit = min(limit ?? bound, bound) }
            }
            let task = Task.detached(priority: .utility) { [segmentRecordLimit = limit] () -> (CalibrationStep, UInt64?) in
                guard let permit = try? await controller.workBudget.acquire(automatic ? .automaticCalibration : .calibration) else { return (.stopped, nil) }
                defer { withExtendedLifetime(permit) {} }
                guard !automatic || (controller.allowsAutomaticDiskIO && !controller.workBudget.pausesMaintenance) else { return (.stopped, nil) }
                return (controller.calibrateSegment(under: target, after: cursor, recordLimit: segmentRecordLimit),
                        controller.savedRevision())
            }
            segmentTask = task
            let (step, saved) = await withTaskCancellationHandler { await task.value } onCancel: { task.cancel() }
            segmentTask = nil
            guard !finished else { return nil }
            var rest = 0.2
            switch step {
            case .stopped: return nil
            case .finished: break scan
            case .failed(let failure):
                (error, isReadable) = (failure, false)
                break scan
            case .waiting: break
            case .segment(let segment):
                failures = segment.installed ? 0 : failures + 1
                if lowIOCalibration || conserve { rest = min(60, segment.duration * Self.lowIORestRatio) }
                else if segment.installed { rest = 0 }
                if automatic && pacing.reduced { rest = max(rest, min(5, max(0.2, segment.duration))) }
                // A place that keeps changing must not hold back everything after it.
                if segment.installed || failures >= 5 {
                    failures = 0
                    installed = installed || segment.covered
                    pass.covered = pass.covered && segment.covered
                    pass.cursor = segment.next
                    pass.directories += segment.directories
                    pass.deviationBytes += segment.deviation
                    error = error ?? segment.error
                    if segment.isLast { rest = 0 }
                }
                pass.duration += clock.duration(to: .now) / .seconds(1)
                clock = .now
                if isFull {
                    journal.pass = pass
                    if segment.installed { saveJournal(after: segment.revision, saved: saved) }
                }
            }
            if rest > 0 { await pause(rest) }
            guard !finished else { return nil }
        }
        pass.duration += clock.duration(to: .now) / .seconds(1)
        let (result, revision, saved) = await Self.background { [pass, installed = installed && isReadable, error] in
            let covered = controller.finishCalibration(under: target, covered: installed && pass.covered,
                                                       directories: pass.directories, duration: pass.duration)
            let current = controller.withStore { store in
                store.record(at: target).flatMap { record in store.totals(at: target).map { ($0.allocatedSize, record) } }
            }
            let verified = covered && (isFull || current?.1.identity == before)
            let result = CalibrationResult(status: controller.currentStatus(), installed: installed, calibration: verified ? current : nil,
                                           deviation: pass.deviationBytes, error: error)
            return (result, controller.withStore { $0.revision }, controller.savedRevision())
        }
        guard !finished else { return nil }
        if isFull {
            journal.pass = nil
            if result.calibration != nil {
                controller.verifiedFullPass(started: pass.started, revision: revision)
            }
        }
        if let verified = result.calibration {
            if isFull { screened.removeAll() }
            else { screened.removeValue(forKey: verified.metadata.identity) }
        }
        if journal.apply(result, scope: scope, baseDays: CalibrationJournal.baseDays(interval: calibrationInterval)) {
            // The directories checked before the loss can be outdated again.
            if isFull, let loss = journal.lossDate, loss > pass.started { journal.scheduleRecheck(afterLoss: loss) }
            saveJournal(after: revision, saved: saved)
        }
        return result
    }

    /// The journal says what was checked, so it must not reach the disk before
    /// the index corrections up to `revision`. After a crash the rest is checked again.
    private func saveJournal(after revision: UInt64, saved: UInt64?) {
        // Only the latest cursor for a given checkpoint can be published.
        if unsaved.last?.revision == revision { unsaved.removeLast() }
        unsaved.append((revision, journal))
        writeJournal(saved: saved ?? .max)
    }

    private func saveJournal() {
        if !unsaved.isEmpty { unsaved[unsaved.count - 1].journal = journal }
        else { session.saveCalibration(journal) }
    }

    private func writeJournal(saved: UInt64) {
        let count = unsaved.prefix { $0.revision <= saved }.count
        guard !finished, count > 0 else { return }
        session.saveCalibration(unsaved[count - 1].journal)
        unsaved.removeFirst(count)
    }

    private func pause(_ seconds: TimeInterval) async {
        let task = Task { _ = try? await Task.sleep(for: .seconds(seconds)) }
        rest = task
        await task.value
        rest = nil
    }

    private nonisolated static func background<T: Sendable>(_ work: @escaping @Sendable () -> T) async -> T {
        await Task.detached(priority: .utility, operation: work).value
    }

    /// Follows index saves, and records when processing falls behind for minutes and when it has caught up.
    package func observe(_ status: MonitoringStatus) {
        guard !finished else { return }
        if sampleSystemLoad { session.controller.workBudget.sampleMonitoringLoad(status) }
        let now = Date()
        session.retryCalibration(at: now)
        let uptime = ProcessInfo.processInfo.systemUptime
        wake.observe(wall: now, uptime: uptime, primary: root == "/")
        if status.pendingVerificationSince != nil, !isCalibrating, !wake.holding(uptime: uptime) {
            session.controller.retryDeferredReplay(at: now, calibrationDue: journal.fullDue(at: now, interval: calibrationInterval))
        }
        if !session.controller.workBudget.pausesMaintenance, idle.shouldTrim(status, uptime: uptime) {
            session.controller.trimIdleIndex { [weak self, cursor = status.processedEventID] in
                Task { @MainActor [weak self] in
                    self?.idle.retryAfterDeferral(cursor: cursor, uptime: ProcessInfo.processInfo.systemUptime)
                }
            }
        }
        if status.completedSaveCount != observedSaves {
            observedSaves = status.completedSaveCount
            if !unsaved.isEmpty {
                Task { [controller = session.controller] in
                    writeJournal(saved: await Self.background { controller.savedRevision() ?? .max })
                }
            }
        }
        if let loss = status.lastLostDeliveryDate, loss != journal.lossDate {
            journal.scheduleRecheck(afterLoss: loss)
            saveJournal()
        }
        guard (status.backlogMinutes != nil) != isBehind else { return }
        isBehind.toggle()
        session.recordBacklog(isBehind, status: status)
    }
}

/// Use the existing observation tick. A quiet volume pays no additional timer.
struct IndexIdlePolicy {
    private var cursor: UInt64?
    private var since: TimeInterval = 0
    private var trimmed = false

    // An abandoned attempt is not a successful trim. Only retry in
    // the same quiet period, after another full interval without activity.
    mutating func retryAfterDeferral(cursor: UInt64, uptime: TimeInterval) {
        guard self.cursor == cursor, trimmed else { return }
        trimmed = false
        since = uptime
    }

    mutating func shouldTrim(_ status: MonitoringStatus, uptime: TimeInterval) -> Bool {
        guard status.readyForAutomaticCalibration, cursor == status.processedEventID else {
            cursor = status.processedEventID
            since = uptime
            trimmed = false
            return false
        }
        guard !trimmed, uptime - since >= 120 else { return false }
        trimmed = true
        return true
    }
}

/// Hysteresis avoids switching between a full and tiny batch on every tick.
/// After a bounded wait try one smaller piece, even on continuously busy disks.
struct CalibrationPacing {
    private var waitingSince: TimeInterval?
    private var reducedUntil = -Double.infinity
    private(set) var reduced = false

    mutating func next(_ status: MonitoringStatus, constrained: Bool, uptime: TimeInterval)
        -> (wait: TimeInterval, limit: Int?) {
        let behind = status.pendingEventCount >= 256 || status.oldestEventAgeMilliseconds >= 500
            || status.deferredEventCount > 0 || status.queuedDeepScanCount > 0
        if behind || constrained { reducedUntil = uptime + 30 }
        reduced = uptime < reducedUntil
        if behind {
            let start = waitingSince ?? uptime
            waitingSince = start
            if uptime - start < 15 { return (1, nil) }
        }
        waitingSince = nil
        return (0, reduced ? 10_000 : nil)
    }
}

/// A long interruption in the maintenance ticks can indicate sleep or a
/// suspended service. Settle event delivery before new discretionary scans.
struct WakeGrace {
    private var last: Date?
    private var until: TimeInterval = 0
    mutating func observe(wall: Date, uptime: TimeInterval, primary: Bool) {
        if let last, wall.timeIntervalSince(last) > 90 {
            until = uptime + (primary ? 10 : 30)
        }
        last = wall
    }
    func holding(uptime: TimeInterval) -> Bool { uptime < until }
}
