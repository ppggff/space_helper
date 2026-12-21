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
    private var timer: DispatchSourceTimer?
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
            recorder.setEnabled(diagnosticsEnabled)
            let history = VolumeHistory(directory: historyDirectory, retentionDays: retentionDays)
            history.restore(diagnostics: logURLs.reversed())
            self.history = history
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
                    continuation.resume(returning: isCancelled ? nil : history?.trend(in: range))
                }
            }
        } onCancel: {
            cancelled.withLock { $0 = true }
        }
    }

    func historicalReport(from: Date, through: Date?) async -> VolumeCapacityReport? {
        await withCheckedContinuation { continuation in
            queue.async { [self] in
                continuation.resume(returning: history?.historicalReport(from: from, through: through))
            }
        }
    }

    func clear() throws {
        try queue.sync {
            recordingGeneration &+= 1
            reconciliation = CapacityReconciliation()
            try recorder.clear()
        }
    }

    deinit { timer?.cancel() }

    private func sample(uptime: TimeInterval,
                        publish: ([ChangeInterval: VolumeCapacityReport], Date?, Bool) -> Void) {
        guard let capture = VolumeCapacitySample.capture(at: mountPath, volumeUUID: volumeUUID), let history else { return }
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
