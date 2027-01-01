import Foundation

/// Shared by all volumes in this process. Only discretionary work waits for
/// admission. Event delivery, recovery, explicit flushes and shutdown must
/// never depend on a permit held by a reader of the same index.
package final class WorkBudget: @unchecked Sendable {
    package static let shared = WorkBudget(observePressure: true)

    package enum Work: Sendable {
        case page, smallHistory, history, calibration, automaticCalibration, checkpoint, historySave, cloneBuild

        fileprivate var interactive: Bool { self == .page || self == .smallHistory }

        // Estimates of temporary storage, not an upper bound on a response
        // or on the size of the resident index. Pages have separate capacity.
        fileprivate var megabytes: Int {
            switch self {
            case .page, .smallHistory: return 0
            case .history: return 256
            case .checkpoint: return 192
            case .calibration, .automaticCalibration, .cloneBuild: return 96
            case .historySave: return 32
            }
        }

        fileprivate var isSave: Bool { self == .checkpoint || self == .historySave }
        fileprivate var scan: Bool { self == .calibration || self == .automaticCalibration }
        fileprivate var usesDisk: Bool { scan || isSave }
    }

    enum Pressure { case normal, warning, critical }

    package struct Limits: Sendable {
        let workingMB: Int
        let pageCount: Int
        let decodedBytes: Int
        let resultBytes: Int
        let expireIdleResults: Bool
        package let historyPageBytes: Int
        let logBufferBytes: Int

        fileprivate init(pressure: Pressure, small: Bool) {
            let mib = 1024 * 1024
            expireIdleResults = pressure == .critical
            switch pressure {
            case .normal:
                workingMB = small ? 256 : 384
                pageCount = 2
                decodedBytes = (small ? 24 : 48) * mib
                resultBytes = (small ? 40 : 80) * mib
                historyPageBytes = (small ? 64 : 128) * mib
                logBufferBytes = 64 * 1024
            case .warning:
                workingMB = 160
                pageCount = 1
                // Prefer a small finished outline over decoded inputs. A
                // refresh can otherwise rebuild an entire week to show it.
                decodedBytes = 8 * mib
                resultBytes = 32 * mib
                historyPageBytes = 24 * mib
                logBufferBytes = 16 * 1024
            case .critical:
                workingMB = 64
                pageCount = 1
                decodedBytes = 0
                // Keep only recently used answers for a short quiet period.
                // Rebuilding a visible report can cost much more than the
                // compact result and recur on each automatic refresh.
                resultBytes = 32 * mib
                historyPageBytes = 0
                logBufferBytes = 0
            }
        }
    }

    /// A worker owns its permit through the last use of its frozen view.
    /// All exit paths, including a discarded callback, return capacity.
    package final class Permit: @unchecked Sendable {
        private let budget: WorkBudget
        private let work: Work

        fileprivate init(_ budget: WorkBudget, _ work: Work) {
            self.budget = budget
            self.work = work
        }
        deinit { budget.finish(work) }
    }

    /// The lock below protects a request from registration through handoff.
    /// No index queue, actor or cooperative thread waits inside the lock.
    package final class Request: @unchecked Sendable {
        fileprivate let work: Work
        fileprivate var cancelled = false
        fileprivate var eligibleDuringScan = DispatchTime.distantFuture
        fileprivate var deliver: (@Sendable (Permit?) -> Void)?
        fileprivate init(_ work: Work) { self.work = work }
    }

    private struct Observer {
        weak var owner: AnyObject?
        let trim: @Sendable () -> Void
    }

    private let lock = NSLock()
    private let small: Bool
    private let saveGrace: TimeInterval
    private var current: Limits
    private var active = [Work]()
    private var waiting = [Request]()
    private var observers = [Observer]()
    private var loadObservers = [Observer]()
    private var load = MonitoringLoad()
    private var backlog = false
    @MainActor private var previous: MonitoringLoad.Counters?
    @MainActor private var sampledAt = -Double.infinity
    private var source: DispatchSourceMemoryPressure?

    // Routine diagnostic writes use a single low-priority target. They
    // cannot wait on database work, which itself emits diagnostic records.
    let logWriter = DispatchQueue(label: "space-helper.diagnostic-writes", qos: .utility)
    private var bufferedBytes = 0

    func reserveLogBytes(_ bytes: Int) -> Bool {
        lock.withLock {
            guard bytes <= current.logBufferBytes - bufferedBytes else { return false }
            bufferedBytes += bytes
            return true
        }
    }

    func returnLogBytes(_ bytes: Int) {
        lock.withLock { bufferedBytes -= bytes }
    }

    init(memory: UInt64 = ProcessInfo.processInfo.physicalMemory, observePressure: Bool = false,
         saveGrace: TimeInterval = 5) {
        self.saveGrace = saveGrace
        small = memory <= 8 * 1024 * 1024 * 1024
        current = Limits(pressure: .normal, small: small)
        if observePressure {
            let source = DispatchSource.makeMemoryPressureSource(eventMask: [.normal, .warning, .critical],
                                                                  queue: .global(qos: .utility))
            self.source = source
            source.setEventHandler { [weak self] in
                guard let self, let event = self.source?.data else { return }
                self.setPressure(event.contains(.critical) ? .critical : event.contains(.warning) ? .warning : .normal)
            }
            source.activate()
        }
    }

    deinit { source?.cancel() }

    private var levelLocked: MonitoringLoad.Level {
        max(load.level, current.workingMB <= 160 ? .busy : .normal)
    }
    var level: MonitoringLoad.Level { lock.withLock { levelLocked } }
    package var pausesMaintenance: Bool { level != .normal }

    // Multiple disks report independently. Retain even a transient stall
    // until the shared sample consumes it, regardless of tick order.
    func noteBacklog() { lock.withLock { backlog = true } }

    @MainActor package func sampleMonitoringLoad(_ status: MonitoringStatus? = nil) {
        if let status, status.pendingEventCount >= 256 || status.oldestEventAgeMilliseconds >= 500 {
            noteBacklog()
        }
        let now = ProcessInfo.processInfo.systemUptime
        guard now - sampledAt >= 5 else { return }
        let (sample, counters) = MonitoringLoad.read(at: now, previous: previous)
        sampledAt = now
        previous = counters
        updateLoad(sample, now: now)
    }

    func observeLoad<Owner: AnyObject>(_ owner: Owner, change: @escaping @Sendable (Owner) -> Void) {
        lock.withLock {
            loadObservers.removeAll { $0.owner == nil }
            loadObservers.append(Observer(owner: owner) { [weak owner] in
                if let owner { change(owner) }
            })
        }
    }

    func updateLoad(_ sample: MonitoringLoad.Sample, now: TimeInterval) {
        changeConditions(memory: false) {
            load.observe(sample, backlog: backlog, now: now)
            backlog = false
        }
    }

    package var constrained: Bool { lock.withLock { current.workingMB <= 160 } }

    package var limits: Limits { lock.withLock { current } }
    var counts: (running: Int, queued: Int) { lock.withLock { (active.count, waiting.count) } }

    package func observeLimits<Owner: AnyObject>(_ owner: Owner, trim: @escaping @Sendable (Owner) -> Void) {
        lock.withLock {
            observers.removeAll { $0.owner == nil }
            observers.append(Observer(owner: owner) { [weak owner] in
                if let owner { trim(owner) }
            })
        }
    }

    func setPressure(_ pressure: Pressure) {
        changeConditions(memory: true) { current = Limits(pressure: pressure, small: small) }
    }

    private func changeConditions(memory: Bool, _ change: () -> Void) {
        let (listeners, ready) = lock.withLock { () -> ([Observer], [() -> Void]) in
            let before = levelLocked
            change()
            guard memory || before != levelLocked else { return ([], []) }
            observers.removeAll { $0.owner == nil }
            loadObservers.removeAll { $0.owner == nil }
            return ((memory ? observers : []) + (before == levelLocked ? [] : loadObservers), admitLocked())
        }
        for observer in listeners { observer.trim() }
        for start in ready { start() }
    }

    /// Pages always have room to make progress while a multi-day report
    /// or a slow drive is busy. A single oversized job can run alone.
    private func fits(_ work: Work, bypassScan: Bool) -> Bool {
        let pages = active.filter(\.interactive).count
        if work.interactive {
            // Keep a place for directory navigation while a small history
            // read is running. A quiet disk can have a very small week.
            return pages < (levelLocked == .normal ? current.pageCount : 1) && (work == .page || !active.contains(.smallHistory))
        }
        let others = active.count - pages
        guard others > 0 else { return true }
        return others < 2 && (bypassScan || !(work.usesDisk && active.contains(where: \.usesDisk)))
            && active.reduce(work.megabytes) { $0 + $1.megabytes } <= current.workingMB
    }

    /// Keep FIFO order for expensive jobs. In particular, a stream of tiny
    /// jobs must not indefinitely displace a checkpoint that needs more room.
    private func admitLocked() -> [() -> Void] {
        var ready = [() -> Void]()
        var blocked = false
        let now = DispatchTime.now()
        waiting.removeAll { request in
            if levelLocked != .normal {
                // A deferred scan must recheck activity and journal state on
                // the next tick. Never leave a writer behind a paused job.
                if request.work == .automaticCalibration {
                    let deliver = request.deliver
                    request.deliver = nil
                    ready.append { deliver?(nil) }
                    return true
                }
                if request.work == .cloneBuild { return false }
            }
            let page = request.work.interactive
            // A stalled drive must not indefinitely defer a checkpoint on
            // another volume. Keep both the memory and concurrency limits.
            let bypass = request.eligibleDuringScan <= now && request.work.isSave && active.contains(where: \.scan)
            guard (page || !blocked || bypass) && fits(request.work, bypassScan: bypass) else {
                if !page { blocked = true }
                return false
            }
            let deliver = request.deliver
            request.deliver = nil
            active.append(request.work)
            ready.append { deliver?(Permit(self, request.work)) }
            return true
        }
        return ready
    }

    private func finish(_ work: Work) {
        let ready = lock.withLock {
            active.remove(at: active.firstIndex(of: work)!)
            return admitLocked()
        }
        for start in ready { start() }
    }

    private func enqueue(_ request: Request, deliver: @escaping @Sendable (Permit?) -> Void) {
        let ready: [() -> Void] = lock.withLock {
            if request.cancelled { return [{ deliver(nil) }] }
            request.deliver = deliver
            waiting.append(request)
            let ready = admitLocked()
            if request.work.isSave, request.deliver != nil {
                request.eligibleDuringScan = .now() + saveGrace
                DispatchQueue.global(qos: .utility).asyncAfter(deadline: request.eligibleDuringScan) { [weak self, weak request] in
                    guard let self, let request else { return }
                    let starts: [() -> Void] = self.lock.withLock {
                        guard request.deliver != nil else { return [] }
                        return self.admitLocked()
                    }
                    for start in starts { start() }
                }
            }
            return ready
        }
        for start in ready { start() }
    }

    /// A speculative check must not hold up a maintenance tick behind
    /// another drive or start later when the drive may have gone idle.
    package func tryBeginInspection() -> Permit? {
        tryBegin(.automaticCalibration)
    }

    func tryBeginPacking() -> Permit? { tryBegin(.cloneBuild) }

    private func tryBegin(_ work: Work) -> Permit? {
        lock.withLock {
            guard levelLocked == .normal, waiting.isEmpty, current.workingMB >= work.megabytes,
                  fits(work, bypassScan: false) else { return nil }
            active.append(work)
            return Permit(self, work)
        }
    }

    /// A callback for serial owners. The owner rechecks its generation and
    /// current work before taking a snapshot, even if already granted.
    package func submit(_ work: Work, _ start: @escaping @Sendable (Request, Permit) -> Void) -> Request {
        let request = Request(work)
        enqueue(request) { [weak request] permit in
            if let request, let permit { start(request, permit) }
        }
        return request
    }

    package func cancel(_ request: Request?) {
        guard let request else { return }
        let (deliver, ready) = lock.withLock {
            request.cancelled = true
            let deliver = request.deliver
            request.deliver = nil
            waiting.removeAll { $0 === request }
            return (deliver, admitLocked())
        }
        deliver?(nil)
        for start in ready { start() }
    }

    package func acquire(_ work: Work) async throws -> Permit {
        let request = Request(work)
        let permit: Permit? = await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                enqueue(request) { continuation.resume(returning: $0) }
            }
        } onCancel: { self.cancel(request) }
        try Task.checkCancellation()
        guard let permit else { throw CancellationError() }
        return permit
    }
}
