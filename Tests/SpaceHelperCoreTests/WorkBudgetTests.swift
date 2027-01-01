import XCTest
@testable import SpaceHelperCore

final class WorkBudgetTests: XCTestCase {
    func testOptionalInspectionNeverQueuesBehindWritesOrCriticalPressure() async throws {
        do {
            let writer = try await budget.acquire(.checkpoint)
            withExtendedLifetime(writer) {
                XCTAssertNil(budget.tryBeginInspection())
                XCTAssertEqual(budget.counts.queued, 0)
            }
        }
        XCTAssertEqual(budget.counts.running, 0)
        budget.setPressure(.critical)
        XCTAssertNil(budget.tryBeginInspection())
        budget.setPressure(.normal)
        let inspection = try XCTUnwrap(budget.tryBeginInspection())
        withExtendedLifetime(inspection) {
            XCTAssertNil(budget.tryBeginInspection())
            XCTAssertEqual(budget.counts.running, 1)
        }
        XCTAssertEqual(budget.counts.queued, 0)
    }

    func testRecoveryDoesNotBlockEveryOtherDisk() {
        let lane = RecoveryLane()
        let a = UUID(), b = UUID(), c = UUID()
        let first = lane.tryStart(a, waited: 0)
        XCTAssertNotNil(first)
        XCTAssertNil(lane.tryStart(b, waited: 1))
        let second = lane.tryStart(b, waited: 30)
        XCTAssertNotNil(second)
        withExtendedLifetime((first, second)) {
            XCTAssertNil(lane.tryStart(c, waited: 90))
            lane.cancel(c)
        }
    }

    private let mib = 1024 * 1024
    private let budget = WorkBudget(memory: 16 * 1024 * 1024 * 1024)

    private final class Jobs: @unchecked Sendable {
        private let lock = NSLock()
        private var running = [String: WorkBudget.Permit]()
        var names: Set<String> { lock.withLock { Set(running.keys) } }

        @discardableResult
        func request(_ name: String, _ kind: WorkBudget.Work, on budget: WorkBudget) -> WorkBudget.Request {
            budget.submit(kind) { [weak self] _, permit in
                guard let self else { return }
                self.lock.withLock { self.running[name] = permit }
            }
        }

        func finish(_ name: String) {
            // A release can immediately grant the next request.
            let permit = lock.withLock { running.removeValue(forKey: name) }
            XCTAssertNotNil(permit)
        }
    }

    private func waitUntil(_ condition: () -> Bool) async throws {
        for _ in 0..<500 {
            if condition() { return }
            try await Task.sleep(for: .milliseconds(5))
        }
        XCTFail("Timed out waiting for the budget or index")
    }

    func testPressureRatesAndRecoveryRequireSustainedRelief() {
        typealias Counters = MonitoringLoad.Counters
        let zero = Counters(uptime: 10, runnable: 0, pageWait: 0, bytes: 0)
        let busy = Counters(uptime: 15, runnable: 5_000, pageWait: 1_250, bytes: 640 * 1_048_576)
        let rates = busy.rates(since: zero, secondsPerTick: 0.001)
        XCTAssertEqual(rates.runnable, 1)
        XCTAssertEqual(rates.pageWait, 0.25)
        XCTAssertEqual(rates.ioMiBPerSecond, 128)
        XCTAssertEqual(rates.level, .busy)
        XCTAssertEqual(zero.rates(since: busy, secondsPerTick: 1).level, .normal)
        XCTAssertEqual(MonitoringLoad.Sample(thermal: .critical).level, .overloaded)
        budget.updateLoad(.init(runnable: 4), now: 0)
        budget.updateLoad(.init(), now: 5)
        budget.updateLoad(.init(), now: 120) // Sleep is not evidence of recovery.
        XCTAssertEqual(budget.level, .overloaded)
        budget.updateLoad(.init(), now: 135)
        XCTAssertEqual(budget.level, .busy)
        budget.updateLoad(.init(), now: 140)
        budget.noteBacklog()
        budget.updateLoad(.init(), now: 155)
        budget.updateLoad(.init(), now: 160)
        XCTAssertEqual(budget.level, .busy)
        budget.updateLoad(.init(), now: 175)
        XCTAssertEqual(budget.level, .normal)
    }

    func testPausedWorkDoesNotHoldWritersOrManualOperations() async throws {
        let jobs = Jobs()
        jobs.request("writer", .checkpoint, on: budget)
        let auto = Task { try await budget.acquire(.automaticCalibration) }
        try await waitUntil { self.budget.counts.queued == 1 }
        budget.updateLoad(.init(loadPerCPU: 2), now: 0)
        do { _ = try await auto.value; XCTFail("Scheduled during pressure") }
        catch is CancellationError {}
        jobs.finish("writer")
        XCTAssertNil(budget.tryBeginInspection())
        XCTAssertNil(budget.tryBeginPacking())
        jobs.request("clone", .cloneBuild, on: budget)
        jobs.request("save", .historySave, on: budget)
        jobs.request("page", .page, on: budget)
        jobs.request("chart", .smallHistory, on: budget)
        XCTAssertEqual(jobs.names, ["save", "page"])
        jobs.finish("save")
        jobs.request("manual", .calibration, on: budget)
        XCTAssertEqual(jobs.names, ["manual", "page"])
        jobs.finish("manual")
        budget.setPressure(.warning)
        budget.updateLoad(.init(), now: 5)
        budget.updateLoad(.init(), now: 20)
        XCTAssertEqual(jobs.names, ["page"])
        budget.setPressure(.normal)
        XCTAssertEqual(jobs.names, ["clone", "page", "chart"])
        for name in jobs.names { jobs.finish(name) }
        XCTAssertEqual(budget.counts.running, 0)
    }

    func testWaitingCheckpointGetsItsTurnWhilePagesStayResponsive() {
        let jobs = Jobs()
        jobs.request("history", .history, on: budget)
        jobs.request("scan", .calibration, on: budget)
        jobs.request("save", .checkpoint, on: budget)
        jobs.request("clone", .cloneBuild, on: budget)
        jobs.request("page", .page, on: budget)
        jobs.request("chart", .page, on: budget)
        jobs.request("next", .page, on: budget)
        XCTAssertEqual(jobs.names, ["history", "scan", "page", "chart"])
        jobs.finish("scan")
        XCTAssertFalse(jobs.names.contains("clone"), "A stream of small tasks could starve the save")
        jobs.finish("chart")
        XCTAssertTrue(jobs.names.contains("next"))
        jobs.finish("history")
        XCTAssertEqual(jobs.names, ["save", "clone", "page", "next"])
        XCTAssertEqual(budget.counts.queued, 0)
        for name in jobs.names { jobs.finish(name) }
        XCTAssertEqual(budget.counts.running, 0)
    }

    func testCancelWaitingWriterAndDoNotBlockOtherDisks() {
        let jobs = Jobs()
        jobs.request("scan", .calibration, on: budget)
        let waiting = jobs.request("archive", .historySave, on: budget)
        jobs.request("build", .cloneBuild, on: budget)
        XCTAssertEqual(jobs.names, ["scan"])
        budget.cancel(waiting)
        budget.cancel(waiting)
        XCTAssertEqual(jobs.names, ["scan", "build"])
        jobs.finish("scan")
        jobs.finish("build")
        XCTAssertEqual(budget.counts.queued, 0)
    }

    func testQuietVolumeAndPageCanPassWaitingHeavyWork() {
        let jobs = Jobs()
        jobs.request("long", .history, on: budget)
        jobs.request("next", .history, on: budget)
        jobs.request("quiet", .smallHistory, on: budget)
        jobs.request("another", .smallHistory, on: budget)
        jobs.request("directory", .page, on: budget)
        XCTAssertEqual(jobs.names, ["long", "quiet", "directory"])
        jobs.finish("quiet")
        XCTAssertTrue(jobs.names.contains("another"))
        jobs.finish("long")
        XCTAssertTrue(jobs.names.contains("next"))
        for name in jobs.names { jobs.finish(name) }
        XCTAssertEqual(budget.counts.queued, 0)
    }

    func testSlowCalibrationLetsOneOverdueWriterThroughWithinBudget() async throws {
        let budget = WorkBudget(memory: 16 * 1024 * 1024 * 1024, saveGrace: 0.05)
        let jobs = Jobs()
        jobs.request("slow", .calibration, on: budget)
        jobs.request("another", .calibration, on: budget)
        jobs.request("checkpoint", .checkpoint, on: budget)
        jobs.request("archive", .historySave, on: budget)
        XCTAssertEqual(jobs.names, ["slow"])
        try await waitUntil { jobs.names.contains("checkpoint") }
        XCTAssertEqual(jobs.names, ["slow", "checkpoint"])
        budget.setPressure(.critical)
        jobs.finish("checkpoint")
        XCTAssertEqual(jobs.names, ["slow"])
        budget.setPressure(.normal)
        try await waitUntil { jobs.names.contains("archive") }
        XCTAssertEqual(jobs.names, ["slow", "archive"])
        jobs.finish("archive")
        jobs.finish("slow")
        XCTAssertEqual(jobs.names, ["another"])
        jobs.finish("another")
    }

    func testCancelledWaitersLeaveNoReservations() async throws {
        let jobs = Jobs()
        jobs.request("history", .history, on: budget)
        let task = Task { try await budget.acquire(.history) }
        try await waitUntil { self.budget.counts.queued == 1 }
        task.cancel()
        do { _ = try await task.value; XCTFail("Cancelled read started") } catch is CancellationError {}
        for _ in 0..<100 {
            let next = Task { try await budget.acquire(.history) }
            next.cancel()
            do { _ = try await next.value; XCTFail("Cancelled read started") } catch is CancellationError {}
        }
        XCTAssertEqual(budget.counts.queued, 0)
        jobs.finish("history")
        XCTAssertEqual(budget.counts.running, 0)
    }

    func testPressureTakesEffectOnTheNextJobWithoutAbortingCurrentWork() {
        let jobs = Jobs()
        jobs.request("save", .checkpoint, on: budget)
        jobs.request("clone", .cloneBuild, on: budget)
        budget.setPressure(.critical)
        jobs.request("report", .history, on: budget)
        jobs.request("directory", .page, on: budget)
        jobs.request("queued-page", .page, on: budget)
        XCTAssertEqual(jobs.names, ["save", "clone", "directory"])
        jobs.finish("save")
        XCTAssertEqual(jobs.names, ["clone", "directory"])
        jobs.finish("clone")
        XCTAssertEqual(jobs.names, ["report", "directory"])
        budget.setPressure(.normal)
        XCTAssertTrue(jobs.names.contains("queued-page"))
        for name in jobs.names { jobs.finish(name) }
    }

    func testCrossVolumeCacheEvictionAndLateExpiry() throws {
        let pool = QueryResultCache(budget: budget)
        let first = QueryResultCache.Slot<String>(in: pool)
        let second = QueryResultCache.Slot<Int>(in: pool)
        let third = QueryResultCache.Slot<[Int]>(in: pool)
        let token = try XCTUnwrap(first.store("old", cost: 30 * mib))
        second.store(5, cost: 30 * mib)
        XCTAssertEqual(first.value, "old")
        third.store([1], cost: 30 * mib)
        XCTAssertNil(second.value)
        XCTAssertEqual(pool.usage, 60 * mib)
        let held = third.value
        first.store("current", cost: 8 * mib)
        first.clear(ifCurrent: token)
        XCTAssertEqual(first.value, "current")
        budget.setPressure(.warning)
        XCTAssertEqual(pool.usage, 8 * mib)
        XCTAssertEqual(held, [1])
        XCTAssertNil(third.value)
        XCTAssertNil(first.store("too large", cost: 33 * mib))
        XCTAssertNil(first.value)
        XCTAssertEqual(pool.usage, 0)
        budget.setPressure(.critical)
        XCTAssertNil(second.store(1, cost: 33 * mib))
        budget.setPressure(.normal)
        do {
            let temporary = QueryResultCache.Slot<Int>(in: pool)
            temporary.store(4, cost: 4096)
            XCTAssertEqual(temporary.value, 4)
        }
        XCTAssertEqual(pool.usage, 0)
    }

    func testCriticalPressureRetainsRecentAnswersOnlyUntilIdle() async throws {
        let pool = QueryResultCache(budget: budget, idleLimit: 0.1)
        let current = QueryResultCache.Slot<String>(in: pool)
        let other = QueryResultCache.Slot<Int>(in: pool)
        current.store("visible", cost: 20 * mib)
        other.store(7, cost: 20 * mib)
        XCTAssertEqual(current.value, "visible")
        budget.setPressure(.critical)
        XCTAssertNil(other.value)
        XCTAssertEqual(current.value, "visible")
        XCTAssertEqual(pool.usage, 20 * mib)
        let held = current.value
        try await waitUntil { pool.usage == 0 }
        XCTAssertNil(current.value)
        XCTAssertEqual(held, "visible")
        current.store("new", cost: 4096)
        budget.setPressure(.normal)
        try await Task.sleep(for: .milliseconds(200))
        XCTAssertEqual(current.value, "new")
    }

    func testSmallMachinesHaveLessCacheAndCanStillFinishALargeReport() {
        let small = WorkBudget(memory: 8 * 1024 * 1024 * 1024)
        let limits = small.limits
        XCTAssertEqual(limits.decodedBytes + limits.resultBytes + limits.historyPageBytes, 128 * mib)
        let jobs = Jobs()
        jobs.request("report", .history, on: small)
        jobs.request("clone", .cloneBuild, on: small)
        jobs.request("page", .page, on: small)
        XCTAssertEqual(jobs.names, ["report", "page"])
        jobs.finish("report")
        XCTAssertEqual(jobs.names, ["clone", "page"])
        jobs.finish("clone")
        jobs.finish("page")
    }

    func testDecodedTreesAndLogBuffersRespondToPressure() throws {
        let cache = ActivitySegment.Cache(resources: budget)
        let bucket = ActivityBucket(paths: ["/r": 10, "/r/a": 10], owners: [], folded: [], sources: [:])
        let tree = try ActivitySegment(bucket: bucket).tree()
        cache.insert(tree, key: "large", cost: 30 * mib)
        cache.insert(tree, key: "small", cost: 8 * mib)
        XCTAssertEqual(cache.usage, 38 * mib)
        XCTAssertTrue(budget.reserveLogBytes(48 * 1024))
        XCTAssertFalse(budget.reserveLogBytes(32 * 1024))
        budget.setPressure(.warning)
        XCTAssertNil(cache.find("large"))
        XCTAssertNotNil(cache.find("small"))
        XCTAssertFalse(budget.reserveLogBytes(1))
        budget.returnLogBytes(48 * 1024)
        budget.setPressure(.critical)
        XCTAssertEqual(cache.usage, 0)
        cache.insert(tree, key: "again", cost: 1)
        XCTAssertNil(cache.find("again"))
        XCTAssertFalse(budget.reserveLogBytes(1))
    }

    private func controller(at path: String, loaded: IndexStore? = nil) -> IndexController {
        let root = FileMetadata(path: path, identity: FileIdentity(deviceID: 1, fileID: 1), physicalDeviceID: 1,
                                kind: .directory, logicalSize: 0, allocatedSize: 0, dataAllocatedSize: 0,
                                linkCount: 1, cloneID: nil, cloneReferenceCount: 1, flags: 0, extendedFlags: 0,
                                modificationSeconds: 1, modificationNanoseconds: 0)
        let store = loaded ?? IndexStore(rootPath: path, records: [root], lastEventID: 42)
        return IndexController(rootPath: path, store: store, savedFSEventsUUID: "test", scanner: DirectoryScanner(),
                               snapshotStore: SnapshotStore(), excludedPaths: [], latency: 0.1, diagnostics: nil,
                               workBudget: budget, watcherFactory: { _, _, _, _ in fatalError("Unexpected subscription") })
    }

    func testIdlePackingReportsDeferralInsteadOfHoldingASnapshot() async throws {
        let index = controller(at: "/test")
        let jobs = Jobs()
        jobs.request("history", .history, on: budget)
        jobs.request("scan", .calibration, on: budget)
        let busy = expectation(description: "no capacity")
        index.trimIdleIndex { busy.fulfill() }
        await fulfillment(of: [busy], timeout: 3)
        XCTAssertEqual(budget.counts.queued, 0)
        jobs.finish("scan")
        jobs.finish("history")
        budget.updateLoad(.init(loadPerCPU: 4), now: 0)
        let pressure = expectation(description: "transient load")
        index.trimIdleIndex { pressure.fulfill() }
        await fulfillment(of: [pressure], timeout: 3)
        for time: Double in [5, 20, 25, 40] { budget.updateLoad(.init(), now: time) }
        index.trimIdleIndex { XCTFail("A quiet index with capacity can trim") }
        _ = index.currentStatus()
        XCTAssertEqual(budget.counts.queued, 0)
    }

    func testOverlayLimitCanOvertakeAQueuedPeriodicSave() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let file = folder.appendingPathComponent("base.shidx")
        let source = controller(at: folder.path)
        try source.saveSnapshot(to: file)
        let store = try SnapshotStore().load(from: file).store
        let index = controller(at: folder.path, loaded: store)
        let jobs = Jobs()
        jobs.request("calibrating", .calibration, on: budget)
        defer { jobs.finish("calibrating") }
        index.withStore { $0.setLastEventID(43) }
        index.configurePersistence(at: file, options: .init(interval: 0.1, overlayLimit: 1))
        try await waitUntil { self.budget.counts.queued == 1 }
        let row = FileMetadata(path: folder.path + "/file", identity: .init(deviceID: 1, fileID: 2), physicalDeviceID: 1,
                               kind: .file, logicalSize: 4096, allocatedSize: 4096, dataAllocatedSize: 4096,
                               linkCount: 1, cloneID: nil, cloneReferenceCount: 1, flags: 0, extendedFlags: 0,
                               modificationSeconds: 2, modificationNanoseconds: 0)
        index.withStore {
            XCTAssertTrue($0.insert(row))
            $0.setLastEventID(44)
        }
        index.configurePersistence(at: file, options: .init(interval: 0.1, overlayLimit: 1))
        try await waitUntil { index.currentStatus().completedSaveCount == 1 }
        XCTAssertEqual(budget.counts.queued, 0)
        try index.stopForTermination()
        let disk = try SnapshotStore().load(from: file).store
        XCTAssertEqual(disk.lastEventID, 44)
        XCTAssertEqual(disk.record(at: row.path)?.allocatedSize, 4096)
    }

    func testQueuedCheckpointFreezesAtAdmissionAndStopCanOvertakeIt() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let jobs = Jobs()
        for stopFirst in [false, true] {
            jobs.request("disk", .calibration, on: budget)
            let index = controller(at: folder.path)
            let file = folder.appendingPathComponent(stopFirst ? "stop.shidx" : "timer.shidx")
            index.configurePersistence(at: file)
            try await waitUntil { self.budget.counts.queued == 1 }
            XCTAssertTrue(index.currentStatus().isSavePending)
            XCTAssertFalse(index.currentStatus().isSaving)
            XCTAssertFalse(FileManager.default.fileExists(atPath: file.path))
            index.withStore { $0.setLastEventID(49) }
            if stopFirst {
                try index.stopForTermination()
                XCTAssertEqual(budget.counts.queued, 0)
                jobs.finish("disk")
            } else {
                jobs.finish("disk")
                try await waitUntil { index.currentStatus().completedSaveCount == 1 }
                try index.stopForTermination()
            }
            let restored = try SnapshotStore().load(from: file).store
            XCTAssertEqual(restored.lastEventID, 49)
            XCTAssertEqual(restored.recordCount, 1)
            XCTAssertEqual(index.currentStatus().completedSaveCount, 1)
            try await waitUntil { self.budget.counts.running == 0 }
        }
    }
}
