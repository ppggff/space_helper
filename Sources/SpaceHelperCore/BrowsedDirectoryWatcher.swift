import Darwin
import Foundation
import os

// Charge enumeration and comparison to a rolling time budget. A short burst
// can borrow 400 ms of scheduling time. Continuous writes repay it before
// another read.
struct BrowseReadBudget {
    private let allowance: TimeInterval = 0.4
    private var availableAt: TimeInterval = 0
    private var settledAvailableAt: TimeInterval?
    var fullCooldownDeadline: TimeInterval { availableAt - allowance }
    private var lastNotice: TimeInterval?
    private var busy = false
    private var consecutiveNotices = 0
    private let quietInterval: TimeInterval = 0.12

    mutating func noteChange(at time: TimeInterval) {
        let gap = lastNotice.map { time - $0 } ?? .infinity
        // A new edit after the quiet interval is a separate interaction. In that
        // case charge its measured CPU instead of multiplying time spent off CPU.
        if gap < quietInterval { busy = true }
        consecutiveNotices = gap < quietInterval ? min(consecutiveNotices + 1, 3) : 1
        lastNotice = time
    }

    var burstQuietDeadline: TimeInterval? {
        guard consecutiveNotices >= 3, let lastNotice else { return nil }
        return lastNotice + quietInterval
    }

    func isQuiet(at time: TimeInterval) -> Bool {
        lastNotice.map { time >= $0 + quietInterval } ?? false
    }

    // After three closely spaced notifications, prefer a settled listing.
    // Continuous writes still get a comparison at least once per coalescing
    // window, subject to the existing work budget and queue availability.
    mutating func coalescingDelay(requested: TimeInterval, now: TimeInterval) -> TimeInterval {
        if let settledAvailableAt {
            // An early timer only checks for quiet. Ongoing writes keep the
            // original elapsed-work deadline, even beyond the one-second window.
            if now < fullCooldownDeadline, let lastNotice {
                let wait = min(fullCooldownDeadline, lastNotice + quietInterval) - now
                if wait > 0 { return wait }
                availableAt = settledAvailableAt
            }
            self.settledAvailableAt = nil
        }
        guard let burstQuietDeadline else { return 0 }
        return max(0, min(burstQuietDeadline, requested + 1) - now)
    }

    mutating func cooldown(start: TimeInterval, end: TimeInterval, work: TimeInterval,
                           cpu: TimeInterval, compared: Bool, coalesced: Bool = false) -> TimeInterval {
        let base = max(availableAt, start)
        let active = min(work, cpu)
        availableAt = base + (busy ? 9 * work : work + 4 * active)
        let minimum: TimeInterval = compared ? 0.08 : 2
        let fullDelay = max(minimum, fullCooldownDeadline - end)
        defer { busy = false }
        settledAvailableAt = nil
        if busy, coalesced, compared {
            // Count blocked time once for the final settled read. Keep both
            // budgets until the timer observes a full quiet interval.
            let settled = base + work + 8 * active
            let earlyDelay = max(minimum, settled - allowance - end)
            if earlyDelay < fullDelay {
                settledAvailableAt = settled
                return earlyDelay
            }
        }
        return fullDelay
    }
}

/// A directory vnode signals membership changes without supplying filenames.
/// Read at most one directory and keep one outstanding comparison per view.
final class BrowsedDirectoryWatcher {
    let path: String
    let identity: FileIdentity
    private let queue = DispatchQueue(label: "space-helper.browsed-directory", qos: .utility)
    private let diagnosticRecorder: DiagnosticsRecorder?
    private var diagnostics: DiagnosticsRecorder? {
        diagnosticRecorder?.isEnabled == true ? diagnosticRecorder : nil
    }
    private let source: DispatchSourceFileSystemObject
    private let readers: DispatchGroup
    private var scheduled = false
    private var previousNameCount = 0
    // The index queue can sample the burst deadline while this watcher's
    // queue is waiting for an index comparison. Only budget math takes the lock.
    private let budget = OSAllocatedUnfairLock(initialState: BrowseReadBudget())
    typealias Comparison = (compared: Bool, work: TimeInterval, cpu: TimeInterval)
    private var nextRead = DispatchTime.now()

    init?(path: String, diagnostics: DiagnosticsRecorder?, readers: DispatchGroup, changed: @escaping (BrowsedDirectoryWatcher, [String: UInt64]) -> Comparison,
          detached: @escaping (BrowsedDirectoryWatcher) -> Void) {
        let fd = open(path, O_EVTONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard fd >= 0 else { return nil }
        var info = stat()
        guard fstat(fd, &info) == 0 else { close(fd); return nil }
        identity = FileIdentity(deviceID: info.st_dev, fileID: info.st_ino)
        diagnosticRecorder = diagnostics
        self.readers = readers
        self.path = path
        source = DispatchSource.makeFileSystemObjectSource(fileDescriptor: fd,
            eventMask: [.write, .rename, .delete, .revoke], queue: queue)
        source.setCancelHandler { close(fd) }
        source.setEventHandler { [weak self] in
            guard let self, !source.isCancelled else { return }
            if !source.data.intersection([.rename, .delete, .revoke]).isEmpty {
                cancel()
                detached(self)
                return
            }
            budget.withLock { $0.noteChange(at: ProcessInfo.processInfo.systemUptime) }
            scheduleRead(fd: fd, changed: changed)
        }
        source.setRegistrationHandler { [weak self] in self?.scheduleRead(fd: fd, changed: changed) }
        source.activate()
    }

    func cancel() { source.cancel() }
    deinit { source.cancel() }

    var isReceivingBurst: Bool {
        budget.withLock { ($0.burstQuietDeadline ?? 0) > ProcessInfo.processInfo.systemUptime }
    }

    private func scheduleRead(fd: Int32, changed: @escaping (BrowsedDirectoryWatcher, [String: UInt64]) -> Comparison) {
        guard !scheduled, !source.isCancelled else { return }
        let requested = ProcessInfo.processInfo.systemUptime
        scheduled = true
        let now = DispatchTime.now()
        let deadline = max(nextRead, now + .milliseconds(15))
        let plannedDelay = Double(deadline.uptimeNanoseconds - now.uptimeNanoseconds) / 1e9
        queue.asyncAfter(deadline: deadline) { [weak self] in
            self?.readWhenReady(fd: fd, requested: requested, plannedDelay: plannedDelay,
                                deadline: deadline, changed: changed)
        }
    }

    private func readWhenReady(fd: Int32, requested: TimeInterval, plannedDelay: TimeInterval,
                               deadline: DispatchTime, coalesced: Bool = false,
                               changed: @escaping (BrowsedDirectoryWatcher, [String: UInt64]) -> Comparison) {
        guard !source.isCancelled else { return }
        let start = ProcessInfo.processInfo.systemUptime
        let delay = budget.withLock { $0.coalescingDelay(requested: requested, now: start) }
        if delay > 0 {
            let quietDeadline = DispatchTime.now() + delay
            queue.asyncAfter(deadline: quietDeadline) { [weak self] in
                self?.readWhenReady(fd: fd, requested: requested, plannedDelay: plannedDelay,
                                    deadline: quietDeadline, coalesced: true, changed: changed)
            }
            return
        }
        scheduled = false
        if let diagnostics {
            let lateness = Double(Int64(DispatchTime.now().uptimeNanoseconds) - Int64(deadline.uptimeNanoseconds)) / 1e6
            var event = DiagnosticsEvent(category: "browse_notification_wait")
            event.durationMilliseconds = (start - requested) * 1000
            event.details = ["uptime": String(start), "coalesced": String(coalesced),
                             "plannedDelayMs": String(plannedDelay * 1000), "timerLatenessMs": String(lateness)]
            diagnostics.record(event)
        }
        // This watcher serves the browsed directory. Once writes have settled,
        // the window is waiting for this pass. Keep its enumeration and
        // synchronous index comparison on the same serial execution path.
        let read = { [self] in
            readAndCompare(fd: fd, start: start, coalesced: coalesced, changed: changed)
        }
        if budget.withLock({ $0.isQuiet(at: start) }) {
            DispatchWorkItem(qos: .userInitiated, flags: .enforceQoS, block: read).perform()
        } else {
            read()
        }
    }

    private func readAndCompare(fd: Int32, start: TimeInterval, coalesced: Bool,
                                changed: (BrowsedDirectoryWatcher, [String: UInt64]) -> Comparison) {
        let readStart = ProcessInfo.processInfo.systemUptime
        let cpuStart = clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID)
        let names = readNames(fd: fd)
        let readCPU = Double(clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID) - cpuStart) / 1e9
        let readTime = ProcessInfo.processInfo.systemUptime - readStart
        diagnostics?.recordStage("browse_read_names", since: readStart)
        let comparison = names.map { changed(self, $0) } ?? (compared: false, work: 0, cpu: 0)
        let end = ProcessInfo.processInfo.systemUptime
        let (cooldown, fullCooldown) = budget.withLock {
            let initial = $0.cooldown(start: start, end: end, work: readTime + comparison.work,
                                      cpu: readCPU + comparison.cpu, compared: comparison.compared, coalesced: coalesced)
            return (initial, max(initial, $0.fullCooldownDeadline - end))
        }
        nextRead = .now() + cooldown
        if let diagnostics {
            var event = DiagnosticsEvent(category: "browse_read_budget")
            event.details = ["uptime": String(end), "readMs": String(readTime * 1000), "readCpuMs": String(readCPU * 1000),
                             "compareMs": String(comparison.work * 1000), "compareCpuMs": String(comparison.cpu * 1000),
                             "cooldownMs": String(cooldown * 1000), "compared": String(comparison.compared)]
            if fullCooldown > cooldown {
                event.details["activeBurstCooldownMs"] = String(fullCooldown * 1000)
            }
            diagnostics.record(event)
        }
    }

    private func readNames(fd: Int32) -> [String: UInt64]? {
        readers.enter()
        defer { readers.leave() }
        guard !source.isCancelled else { return nil }
        // A fresh open file description starts at offset zero on every read.
        let reader = openat(fd, ".", O_RDONLY | O_DIRECTORY | O_CLOEXEC)
        guard reader >= 0 else { return nil }
        guard let dir = fdopendir(reader) else { close(reader); return nil }
        defer { closedir(dir) }
        var names: [String: UInt64] = [:]
        names.reserveCapacity(previousNameCount)
        while !source.isCancelled {
            errno = 0
            guard let row = readdir(dir) else {
                guard errno == 0 else { return nil }
                previousNameCount = names.count
                return names
            }
            let name = withUnsafeBytes(of: &row.pointee.d_name) { bytes in
                String(validatingUTF8: bytes.baseAddress!.assumingMemoryBound(to: CChar.self))
            }
            guard let name else { return nil }
            if name == "." || name == ".." { continue }
            guard names.count < IndexController.maximumBrowsedDirectoryEntries else {
                // Keep a cancelled observation as a marker until the view changes.
                // A busy, over-limit directory should not be re-enumerated on every write.
                cancel()
                return nil
            }
            guard names.updateValue(row.pointee.d_ino, forKey: name) == nil else { return nil }
        }
        return nil
    }
}
