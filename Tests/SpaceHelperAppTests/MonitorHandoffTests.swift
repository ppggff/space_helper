import os
import XCTest
@testable import SpaceHelperApp
@testable import SpaceHelperCore
@testable import SpaceHelperEngine
import SpaceHelperProtocol

@MainActor
final class MonitorHandoffTests: XCTestCase {
    func testHandoff() async throws {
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
        let page = try await headless.queries.readForClient(.init(op: .page), directory: root.path, response: .init())
        guard page.records == 2, page.rows?.first?.metadata.name == "file" else {
            throw Failure("Headless directory read lost the indexed file")
        }
        headless.updateSettings(calibrationMinutes: 2880, historyRetentionDays: 3, lowIOCalibration: false)
        guard headless.maintenance?.calibrationInterval == 172_800, headless.maintenance?.lowIOCalibration == false else {
            throw Failure("The running service kept its old calibration settings")
        }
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
        let shown = visible.nextFullCalibrationDate
        visible.updateSettings(calibrationMinutes: 5760, historyRetentionDays: 3, lowIOCalibration: false)
        guard let journal = visible.maintenance?.journal, let last = journal.lastFullCalibrationDate,
              visible.nextFullCalibrationDate != shown,
              visible.nextFullCalibrationDate == last.addingTimeInterval(345_600) else {
            throw Failure("The window did not show the rescheduled calibration")
        }
        guard visible.maintenance?.calibrationInterval == 345_600, visible.maintenance?.lowIOCalibration == false else {
            throw Failure("The running window kept its old calibration settings")
        }
        visible.stopMonitoring(keepingResults: true)
        let drain = visible.terminationWork()
        try verifyIndependentDrain(drain)
        guard visible.monitoringStatus?.isWatching == false, !visible.canStartMonitoring else {
            throw Failure("Termination raced a pending pause")
        }
        let frozen = try files.readStopped(root: root.path, stoppedAt: visible.stoppedAt, retentionDays: 3, scopeExclusions: [])
        guard frozen.activity.shortHistoryAvailable, !frozen.controller.currentStatus().isWatching,
              frozen.controller.withStore({ $0.recordCount }) == 2 else { throw Failure("Pause lost the frozen session") }
    }

    /// Index work can take minutes. The main thread answers every client of the
    /// service, so nothing that runs on it may wait for the index.
    func testMainThreadDoesNotWaitForTheIndex() async throws {
        let manager = FileManager.default
        let base = manager.temporaryDirectory.resolvingSymlinksInPath().appendingPathComponent(UUID().uuidString)
        let root = base.appendingPathComponent("root"), denied = root.appendingPathComponent("denied")
        try manager.createDirectory(at: denied, withIntermediateDirectories: true)
        try manager.setAttributes([.posixPermissions: 0], ofItemAtPath: denied.path)
        defer {
            try? manager.setAttributes([.posixPermissions: 0o700], ofItemAtPath: denied.path)
            try? manager.removeItem(at: base)
        }
        let monitor = DailyMonitor(root: root.path, snapshotURL: base.appendingPathComponent("index.shidx"), calibrationInterval: 86_400,
                                   historyRetentionDays: 7, lowIOCalibration: true, fseventsLatency: 0.05, excludedPaths: [],
                                   diagnosticRecorder: DiagnosticsRecorder(rotatingAt: base.appendingPathComponent("monitor.jsonl"),
                                                                           limitBytes: 8192, enabled: false))
        monitor.startMonitoring()
        func wait(until condition: () async -> Bool) async throws {
            for _ in 0..<1_000 where await !condition() { try await Task.sleep(for: .milliseconds(10)) }
        }
        try await wait { !monitor.isStarting }
        let controller = try XCTUnwrap(monitor.allocationProbeController)
        try await wait { monitor.refreshRestrictedCandidates(); return !monitor.restrictedCandidates.isEmpty }
        let tree = try XCTUnwrap(monitor.restrictedCandidates.first)
        XCTAssertEqual(tree.path, denied.path)

        func change() async -> Int64? { await monitor.queries.activityReport(directory: root.path, interval: 3600)?.sources["restricted"] }
        monitor.observeRestricted(tree, sample: TreeSize(bytes: 1_000, files: 1))
        // The first sample is only a baseline, which nothing reports.
        try await Task.sleep(for: .milliseconds(200))

        let busy = expectation(description: "The index is busy"), release = DispatchSemaphore(value: 0)
        Thread.detachNewThread { controller.withStore { _ in busy.fulfill(); _ = release.wait(timeout: .now() + 10) } }
        await fulfillment(of: [busy], timeout: 10)
        let started = ProcessInfo.processInfo.systemUptime
        monitor.refreshRestrictedCandidates()
        for bytes in [Int64(1_500), 4_000] { monitor.observeRestricted(tree, sample: TreeSize(bytes: bytes, files: 1)) }
        XCTAssertFalse(controller.hasInitialPreview)
        XCTAssertEqual(monitor.restrictedCandidates, [tree])
        try await Task.sleep(for: .milliseconds(50))
        XCTAssertLessThan(ProcessInfo.processInfo.systemUptime - started, 5)
        release.signal()

        try await wait { await change() == 3_000 }
        let recorded = await change()
        XCTAssertEqual(recorded, 3_000)
        try await monitor.close()
        XCTAssertEqual(monitor.restrictedCandidates, [])
    }

    /// The window follows a service that opens its index, replays it and then starts monitoring.
    private enum ServiceStage { case closed, counting, saved, running }

    /// A window on a service whose saved index lacks the folder `new`.
    @MainActor private func startingService(_ stage: OSAllocatedUnfairLock<ServiceStage>) throws
        -> (model: IndexViewModel, root: String, saved: IndexController) {
        let base = FileManager.default.temporaryDirectory.resolvingSymlinksInPath().appendingPathComponent(UUID().uuidString)
        let root = base.appendingPathComponent("root").path
        addTeardownBlock { try? FileManager.default.removeItem(at: base) }
        for name in ["old", "new"] {
            try FileManager.default.createDirectory(atPath: root + "/" + name, withIntermediateDirectories: true)
            try Data(count: 1).write(to: URL(fileURLWithPath: root + "/" + name + "/file"))
        }
        let all = try DirectoryScanner().scan(root: root).records
        let saved = IndexController(rootPath: root, store: IndexStore(rootPath: root, records: all.filter { !$0.path.hasPrefix(root + "/new") }))
        let current = IndexController(rootPath: root, store: IndexStore(rootPath: root, records: all))
        let activity = SpaceActivity(root: root), session = UUID()

        let model = IndexViewModel(snapshotURL: base.appendingPathComponent("index.shidx"))
        model.rootPath = root
        model.backgroundID = UUID()
        model.confirmLargeDirectory = { _, _ in true }
        model.send = { request in
            let stage = stage.withLock { $0 }
            var response = DailyResponse()
            response.warming = stage != .running
            guard stage != .closed, stage != .counting || request.op != .page else { return response }
            response.session = session
            response.root = root
            let queries = await LocalDirectoryQueries(rootPath: root, controller: stage == .running ? current : saved,
                                                      activity: stage == .running ? activity : nil, stoppedAt: nil,
                                                      configuredExcludedPaths: [], cache: DirectoryQueryCache())
            let path = request.directory ?? root
            if request.op == .directoryCount {
                response.directEntryCount = try await queries.directEntryCount(at: path)
                return response
            }
            return try await queries.readForClient(request, directory: path, response: response)
        }
        return (model, root, saved)
    }

    func testAFolderChosenDuringTheStartOpensWhenTheIndexHasIt() async throws {
        let stage = OSAllocatedUnfairLock(initialState: ServiceStage.closed)
        let (model, root, saved) = try startingService(stage)
        defer { model.prepareForTermination() }
        model.setWindowVisible(true)
        model.startMonitoring()
        model.openDirectory(root + "/old")
        try await Task.sleep(for: .milliseconds(700))
        XCTAssertTrue(model.checkingDirectory)
        XCTAssertFalse(model.directoryOpenFailed)
        XCTAssertEqual(model.currentDirectoryPath, root)

        stage.withLock { $0 = .saved }
        var ready = await eventually { model.currentDirectoryPath == root + "/old" && model.results.count == 1 }
        XCTAssertTrue(ready)
        XCTAssertFalse(model.checkingDirectory)
        XCTAssertTrue(model.isStarting)
        XCTAssertTrue(model.isShowingSavedIndex)
        XCTAssertTrue(model.isRestoringHistory)
        XCTAssertFalse(model.intervalAvailable, "Unknown changes were shown as zero")

        model.openDirectory(root + "/new")
        try await Task.sleep(for: .milliseconds(700))
        XCTAssertEqual(model.openingDirectory, root + "/new")
        XCTAssertEqual(model.currentDirectoryPath, root + "/old")
        XCTAssertFalse(model.directoryOpenFailed)
        // Other requests neither drop the chosen folder nor wait for it.
        try FileManager.default.createDirectory(atPath: root + "/old/later", withIntermediateDirectories: true)
        let later = try XCTUnwrap(try DirectoryScanner().metadata(at: root + "/old/later"))
        saved.withStore { _ = $0.insert(later) }
        model.changeInterval = .hour
        ready = await eventually { model.results.count == 2 }
        XCTAssertTrue(ready)
        XCTAssertEqual(model.openingDirectory, root + "/new")

        stage.withLock { $0 = .running }
        ready = await eventually { model.currentDirectoryPath == root + "/new" && !model.isStarting }
        XCTAssertTrue(ready)
        XCTAssertEqual(model.results.map(\.metadata.name), ["file"])
        XCTAssertNil(model.openingDirectory)
        XCTAssertFalse(model.isRestoringHistory)
        XCTAssertTrue(model.canGoBack)

        model.openDirectory(root + "/missing")
        ready = await eventually { model.directoryOpenFailed }
        XCTAssertTrue(ready, "A folder missing from a complete index kept waiting")

        stage.withLock { $0 = .saved }
        ready = await eventually { model.isRestoringHistory }
        XCTAssertTrue(ready)
        model.stopMonitoring(keepingResults: true)
        XCTAssertFalse(model.isRestoringHistory)
        XCTAssertFalse(model.isShowingSavedIndex)
    }

    @MainActor func testGoingBackBeforeTheFirstPageWaitsForTheFolder() async throws {
        let stage = OSAllocatedUnfairLock(initialState: ServiceStage.counting)
        let (model, root, _) = try startingService(stage)
        defer { model.prepareForTermination() }
        model.setWindowVisible(true)
        model.startMonitoring()
        model.directoryHistory.back = [root + "/new"]
        model.goBack()
        try await Task.sleep(for: .milliseconds(300))
        XCTAssertFalse(model.directoryOpenFailed)

        stage.withLock { $0 = .saved }
        var ready = await eventually { model.openingDirectory == root + "/new" }
        XCTAssertTrue(ready)
        XCTAssertFalse(model.directoryOpenFailed)
        stage.withLock { $0 = .running }
        ready = await eventually { model.currentDirectoryPath == root + "/new" }
        XCTAssertTrue(ready)
    }

    func testHistoryCheckpoints() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("history-checkpoints-\(UUID())")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let url = folder.appendingPathComponent("history.activity.json")
        let recent = ChangeHistoryStore.recentURL(for: url)
        let writer = ChangeHistoryStore.Writer()
        let now = Date(timeIntervalSince1970: 360_030)
        let activity = SpaceActivity(root: "/r", now: now)
        for i in 1...24 {
            activity.importLegacy(path: "/r", delta: 10, date: now - Double(i * 3600))
        }
        let revision = activity.persistenceRevision
        func archive(_ time: Date) -> ActivityArchive {
            activity.archive(scope: ["volume"], eventID: 1, records: 1, allocated: 240, now: time)
        }
        try writer.save(archive(now), to: url, periodic: true)
        let original = try Data(contentsOf: url)
        _ = activity.report(directory: "/r", interval: 60, now: now)
        guard activity.persistenceRevision == revision else { throw Failure("Browsing dirtied activity") }
        activity.importLegacy(path: "/r", delta: 5, date: now)
        try writer.save(archive(now + 1), to: url, periodic: true)
        let tail = try Data(contentsOf: recent)
        guard try Data(contentsOf: url) == original, tail.count < original.count,
              let combined = ChangeHistoryStore.load(from: url)?.activity else { throw Failure("Activity checkpoint rewrote closed hours") }
        func total(_ saved: ActivityArchive) -> Int64 {
            let copy = SpaceActivity(root: "/r", now: now + 10)
            copy.restore(saved, scope: ["volume"], eventID: 1, records: 1, allocated: 240)
            return copy.report(directory: "/r", interval: 172800, now: now + 10).net
        }
        guard total(combined) == 245 else { throw Failure("Activity lost sealed hours") }
        try Data("invalid".utf8).write(to: recent)
        guard let fallback = ChangeHistoryStore.load(from: url)?.activity, total(fallback) == 240 else {
            throw Failure("Bad activity tail corrupted the base")
        }
        try writer.save(archive(now + 3600), to: url, periodic: true)
        guard !FileManager.default.fileExists(atPath: recent.path) else { throw Failure("Hour rollover retained the old tail") }
        try writer.save(archive(now + 3601), to: url, periodic: false)
        try tail.write(to: recent)
        guard let final = ChangeHistoryStore.load(from: url)?.activity, final.hour == archive(now + 3601).hour else {
            throw Failure("Stale tail shadowed final history")
        }
        ChangeHistoryStore.delete(at: url)
        guard !FileManager.default.fileExists(atPath: recent.path) else { throw Failure("Activity tail not cleared") }
    }

    // Model a termination reply while the main queue is unavailable.
    private func verifyIndependentDrain(_ finish: @escaping @Sendable () async throws -> Void) throws {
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
