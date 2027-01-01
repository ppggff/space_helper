import Foundation
import os
import SpaceHelperCore

final class VolumeDiagnostics: @unchecked Sendable {
    private let queue = DispatchQueue(label: "com.spacehelper.volume-diagnostics", qos: .utility)
    private let recorder: DiagnosticsRecorder
    private let historyDirectory: URL
    private let mountPath: String
    private let volumeUUID: String?
    private var history: VolumeHistory?
    private var stored: (version: Date?, history: VolumeHistory)?
    private var timer: DispatchSourceTimer?
    private var cadence = CapacityCadence()
    private var external = ExternalCapacitySampling()
    private weak var owner: IndexController?

    static func olderActivity(_ lhs: IndexController, _ rhs: IndexController) -> Bool {
        (lhs.capacityChangeUptime ?? -1) < (rhs.capacityChangeUptime ?? -1)
    }

    /// The session owns the activity signal. Neither a capacity-only disk
    /// nor a newly opened session inherits the previous writer's permission.
    func observeActivity(of controller: IndexController?) {
        queue.async { [weak self, weak controller] in self?.owner = controller }
    }
    private var previousAvailable: Int64?
    private var lastPublishedUptime: TimeInterval?
    private var diagnosticsEnabled = false
    private var reconciliation = CapacityReconciliation()
    private var recordingGeneration = 0
    private var onMinute: (@MainActor @Sendable (CapacityMinute) async -> DiagnosticsEvent?)?

    init(url: URL, historyDirectory: URL, mountPath: String = "/", volumeUUID: String? = nil) {
        recorder = DiagnosticsRecorder(rotatingAt: url, limitBytes: 16 * 1024 * 1024, enabled: false)
        self.historyDirectory = historyDirectory
        self.mountPath = mountPath
        self.volumeUUID = volumeUUID
    }

    var logURLs: [URL] { [recorder.url, recorder.previousURL] }

    func start(retentionDays: Int, diagnosticsEnabled: Bool,
               onMinute: (@MainActor @Sendable (CapacityMinute) async -> DiagnosticsEvent?)? = nil,
               publish: @escaping @Sendable ([ChangeInterval: VolumeCapacityReport], Date?, Bool) -> Void) {
        queue.async { [self] in
            guard timer == nil else { return }
            self.diagnosticsEnabled = diagnosticsEnabled
            self.onMinute = onMinute
            recordingGeneration &+= 1
            reconciliation = CapacityReconciliation()
            lastPublishedUptime = nil
            previousAvailable = nil
            external = ExternalCapacitySampling()
            cadence = CapacityCadence()
            recorder.setEnabled(diagnosticsEnabled)
            let history = VolumeHistory(directory: historyDirectory, retentionDays: retentionDays)
            history.restore(diagnostics: logURLs.reversed())
            self.history = history
            stored = nil
            let timer = DispatchSource.makeTimerSource(queue: queue)
            Self.schedule(timer, diagnostics: diagnosticsEnabled)
            timer.setEventHandler { [weak self] in
                self?.sample(uptime: ProcessInfo.processInfo.systemUptime, publish: publish)
            }
            self.timer = timer
            timer.resume()
        }
    }

    func setEnabled(_ enabled: Bool) {
        queue.async { [self] in
            guard diagnosticsEnabled != enabled else { return }
            diagnosticsEnabled = enabled
            recordingGeneration &+= 1
            reconciliation = CapacityReconciliation()
            recorder.setEnabled(enabled)
            cadence = CapacityCadence()
            if let timer { Self.schedule(timer, diagnostics: enabled) }
        }
    }

    private static func schedule(_ timer: DispatchSourceTimer, diagnostics: Bool) {
        timer.schedule(deadline: .now(), repeating: .seconds(diagnostics ? 2 : 10), leeway: .milliseconds(300))
    }

    func setRetention(_ days: Int) {
        queue.async { [self] in history?.setRetention(days) }
    }

    func stop() {
        queue.async { [self] in
            recordingGeneration &+= 1
            timer?.cancel()
            timer = nil
            owner = nil
            history?.flush()
            recorder.setEnabled(false)
        }
    }

    func commitHistory() throws {
        try queue.sync { try history?.commit() }
    }

    func flushHistory() {
        queue.sync { history?.flush() }
    }

    func trend(in range: ClosedRange<Date>) async -> VolumeCapacityTrend? {
        let cancelled = OSAllocatedUnfairLock(initialState: false)
        return await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                queue.async { [self] in
                    let isCancelled = cancelled.withLock { $0 }
                    continuation.resume(returning: isCancelled ? nil : readableHistory()?.trend(in: range))
                }
            }
        } onCancel: {
            cancelled.withLock { $0 = true }
        }
    }

    func historicalReport(from: Date, through: Date?) async -> VolumeCapacityReport? {
        await withCheckedContinuation { continuation in
            queue.async { [self] in
                continuation.resume(returning: readableHistory()?.historicalReport(from: from, through: through))
            }
        }
    }

    /// The reports up to the last sample that was stored.
    func storedReports() async -> (reports: [ChangeInterval: VolumeCapacityReport], start: Date?)? {
        await withCheckedContinuation { continuation in
            queue.async { [self] in
                let history = readableHistory()
                continuation.resume(returning: history.flatMap { history in
                    history.newestSample.map { (history.reports(at: $0), history.oldestSample) }
                })
            }
        }
    }

    /// Nothing records a disk that is away. Another process can have recorded it before.
    private func readableHistory() -> VolumeHistory? {
        if let history { return history }
        let version = VolumeHistory.version(of: historyDirectory)
        if let stored, stored.version == version { return stored.history }
        let history = VolumeHistory(reading: historyDirectory)
        stored = (version, history)
        return history
    }

    func clear() throws {
        try queue.sync {
            recordingGeneration &+= 1
            reconciliation = CapacityReconciliation()
            try recorder.clear()
        }
    }

    deinit { timer?.cancel() }

    /// Repeating the same cached statfs value would invent observations
    /// throughout a sleep interval. Do not extend the history with them.
    static func passiveSample(_ disk: MountedDisk, previous: PassiveMounts.Space?, now: Date = Date())
        -> (sample: VolumeCapacitySample, startupDevice: String)? {
        guard let space = disk.space, space != previous else { return nil }
        return (VolumeCapacitySample(date: now, available: space.available, used: [:], capacity: space.capacity),
                disk.attachment?.source ?? "")
    }

    private func sample(uptime: TimeInterval,
                        publish: ([ChangeInterval: VolumeCapacityReport], Date?, Bool) -> Void) {
        guard timer != nil, let history else { return }
        // A passive sample may not change for hours. Finish pending local
        // writes even when the external drive supplies no new observation.
        history.retryPending(at: Date())
        let capture: (sample: VolumeCapacitySample, startupDevice: String)?
        if mountPath == "/" {
            capture = VolumeCapacitySample.capture()
        } else {
            guard let volumeUUID, let disk = PassiveMounts.snapshot(only: mountPath)?.first(where: {
                $0.path == mountPath && $0.volumeUUID == volumeUUID
            }) else { return }
            let change = owner.flatMap { $0.requiredVolume == UUID(uuidString: volumeUUID) ? $0.capacityChangeUptime : nil }
            capture = external.sample(disk, change: change, uptime: uptime) {
                VolumeCapacitySample.refresh(disk)
            }
        }
        if mountPath != "/", !diagnosticsEnabled, let timer,
           let interval = cadence.changedInterval(unchanged: capture == nil || previousAvailable == capture?.sample.available) {
            timer.schedule(deadline: .now() + .seconds(interval), repeating: .seconds(interval),
                           leeway: .seconds(interval == 10 ? 1 : 3))
        }
        guard let capture else { return }
        let sample = capture.sample
        let delta = previousAvailable.map { sample.available - $0 }
        previousAvailable = sample.available
        let threshold: Int64 = 256 * 1024 * 1024
        let jump = delta.map { $0 <= -threshold || $0 >= threshold } ?? false
        if diagnosticsEnabled {
            var event = DiagnosticsEvent(category: jump ? "volume_capacity_jump" : "volume_capacity")
            event.details["availableBytes"] = String(sample.available)
            if let capacity = sample.capacity { event.details["capacityBytes"] = String(capacity) }
            if let delta { event.details["deltaBytes"] = String(delta) }
            event.details["uptime"] = String(uptime)
            event.details["startupDevice"] = capture.startupDevice
            for (path, bytes) in sample.used { event.details["usedBytes " + path] = String(bytes) }
            recorder.record(event)
            if let onMinute, let minute = reconciliation.observe(sample) {
                // Keep these sparse rows with the long-lived capacity samples,
                // separate from the high-volume per-location event logs.
                let generation = recordingGeneration
                Task { @MainActor [weak self] in
                    guard let event = await onMinute(minute) else { return }
                    self?.queue.async { [weak self] in
                        guard let self, recordingGeneration == generation else { return }
                        recorder.record(event)
                    }
                }
            }
        }
        history.record(sample)
        let drop = (delta ?? 0) <= -threshold
        if drop || lastPublishedUptime.map({ uptime - $0 >= 9.5 }) != false {
            lastPublishedUptime = uptime
            publish(history.reports(at: sample), history.oldestSample, drop)
        }
    }
}

/// The mount table can lag a whole burst of writes. Only a new live event
/// can justify checking an unchanged cache, never the passage of time alone.
struct ExternalCapacitySampling {
    typealias Capture = (sample: VolumeCapacitySample, startupDevice: String)
    private var previous: PassiveMounts.Space?
    private var lastSample: VolumeCapacitySample?
    private var handledChange: TimeInterval?
    private var lastRefresh: TimeInterval?

    mutating func sample(_ disk: MountedDisk, change: TimeInterval?, uptime: TimeInterval,
                         refresh: () -> Capture?) -> Capture? {
        let pending = change.flatMap { stamp -> TimeInterval? in
            handledChange.map { stamp <= $0 } == true ? nil : stamp
        }
        let cached = VolumeDiagnostics.passiveSample(disk, previous: previous)
        if let space = disk.space { previous = space }
        // statfs can update the mount table itself. Its echo is neither a
        // new observation nor evidence that a later event was accounted for.
        if let cached, cached.sample.available != lastSample?.available || cached.sample.capacity != lastSample?.capacity {
            // The first cache value is a baseline, not proof of a change.
            if lastSample != nil, let pending { handledChange = pending }
            lastSample = cached.sample
            return cached
        }
        // Coalesce sustained writes on the existing 10 s / 30 s timer.
        // Keep the latest event pending while throttled, but do not retry
        // a failed lookup without another event.
        guard let pending, lastRefresh.map({ uptime - $0 >= 25 }) != false else { return nil }
        handledChange = pending
        lastRefresh = uptime
        guard let fresh = refresh() else { return nil }
        lastSample = fresh.sample
        return fresh
    }
}

/// Capacity is sampled independently of file events. Equal byte counts
/// justify a less frequent refresh but do not establish hardware sleep.
struct CapacityCadence {
    private var equalSamples = 0
    mutating func changedInterval(unchanged: Bool) -> Int? {
        let wasQuiet = equalSamples >= 6
        equalSamples = unchanged ? min(6, equalSamples + 1) : 0
        guard wasQuiet != (equalSamples >= 6) else { return nil }
        return wasQuiet ? 10 : 30
    }
}
