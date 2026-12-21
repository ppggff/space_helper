import Foundation
import SpaceHelperCore
import SpaceHelperEngine

extension SelfTest {
    static func verifyMonitorHandoff() async throws {
        let manager = FileManager.default
        let base = manager.temporaryDirectory.resolvingSymlinksInPath().appendingPathComponent("session-check-\(UUID())")
        let root = base.appendingPathComponent("input")
        try manager.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? manager.removeItem(at: base) }
        let files = MonitoringFiles(snapshot: base.appendingPathComponent("location.shidx"))
        try Data(repeating: 1, count: 4096).write(to: root.appendingPathComponent("file"))
        func owner(visible: Bool) -> IndexViewModel {
            let model = IndexViewModel(snapshotURL: files.snapshot, calibrationInterval: .infinity)
            model.rootPath = root.path
            model.setWindowVisible(visible)
            return model
        }

        let cancelled = owner(visible: false)
        cancelled.startMonitoring()
        let cancel = cancelled.terminationWork()
        try verifyIndependentDrain(cancel)
        guard !cancelled.canStartMonitoring, cancelled.monitoringStatus?.isWatching != true,
              !manager.fileExists(atPath: files.snapshot.path) else { throw Failure("Cancelled open published an index") }

        func service() -> DailyMonitor {
            DailyMonitor(root: root.path, snapshotURL: files.snapshot, calibrationInterval: 86_400,
                         historyRetentionDays: 7, lowIOCalibration: true, fseventsLatency: 0.05,
                         excludedPaths: [], diagnosticRecorder: DiagnosticsRecorder(
                            rotatingAt: base.appendingPathComponent("monitor.jsonl"), limitBytes: 8192, enabled: false))
        }
        let aborted = service()
        aborted.startMonitoring()
        try await aborted.close()
        guard !aborted.isMonitoring, !manager.fileExists(atPath: files.snapshot.path) else {
            throw Failure("Service registered a cancelled open")
        }
        let headless = service()
        headless.startMonitoring()
        for _ in 0..<500 where headless.isStarting { try await Task.sleep(for: .milliseconds(10)) }
        guard let controller = headless.allocationProbeController, controller.currentStatus().isWatching,
              try await headless.queries.directEntryCount(at: root.path) == 1 else {
            throw Failure("Headless monitoring did not start")
        }
        let page = try await headless.readForClient(.init(op: .page), directory: root.path,
                                                    response: .init(), samples: nil, failures: [:])
        guard page.records == 2, page.rows?.first?.metadata.name == "file" else {
            throw Failure("Headless directory read lost the indexed file")
        }
        headless.updateSettings(calibrationMinutes: 1440, historyRetentionDays: 3, lowIOCalibration: true)
        let old = headless.queries.cache
        headless.clearChangeHistory()
        guard headless.queries.cache !== old else { throw Failure("Clear reused a stale page token") }
        try await headless.close()
        try await headless.close()
        guard !controller.currentStatus().isWatching, !headless.canStartMonitoring,
              ChangeHistoryStore.load(from: files.history)?.activity != nil else { throw Failure("Writer failed to drain") }

        let visible = owner(visible: true)
        visible.startMonitoring()
        await visible.waitForContent()
        guard visible.monitoringStatus?.isWatching == true, visible.recordsCount == 2,
              visible.results.map(\.metadata.name) == ["file"] else { throw Failure("Could not reopen headless checkpoint") }
        visible.stopMonitoring(keepingResults: true)
        let drain = visible.terminationWork()
        try verifyIndependentDrain(drain)
        guard visible.monitoringStatus?.isWatching == false, !visible.canStartMonitoring else {
            throw Failure("Termination raced a pending pause")
        }
        let frozen = try files.readStopped(root: root.path, stoppedAt: visible.stoppedAt, retentionDays: 3, scopeExclusions: [])
        guard frozen.activity.shortHistoryAvailable, !frozen.controller.currentStatus().isWatching,
              frozen.controller.withStore({ $0.recordCount }) == 2 else { throw Failure("Pause lost the frozen session") }
        print("MONITOR_HANDOFF PASS (cancel open, headless writer, clear, retention, repeated drain, foreground, pause)")
    }

    // Model a termination reply while the main queue is unavailable.
    private static func verifyIndependentDrain(_ finish: @escaping @Sendable () async throws -> Void) throws {
        let done = DispatchSemaphore(value: 0)
        Task.detached {
            do { try await finish(); done.signal() }
            catch { print("MONITOR_DRAIN failed: \(error)") }
        }
        guard done.wait(timeout: .now() + 5) == .success else {
            throw Failure("Termination required the main actor to finish a pending transition")
        }
    }
}
