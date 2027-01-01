import CoreServices
import Darwin
import XCTest
@testable import SpaceHelperCore

private final class FakeWatcher: FileSystemWatching {
    let sinceWhen: UInt64
    private let handler: ([FileSystemEvent]) -> Void
    private let history: [FileSystemEvent]
    private let lock = NSLock()
    private var latest = UInt64(0)
    private var running = false
    var failStart = false

    init(sinceWhen: UInt64, history: [FileSystemEvent] = [], handler: @escaping ([FileSystemEvent]) -> Void) {
        self.sinceWhen = sinceWhen
        self.history = history
        self.handler = handler
        latest = sinceWhen == UInt64(kFSEventStreamEventIdSinceNow) ? 0 : sinceWhen
    }

    func start() -> Bool {
        lock.lock()
        defer { lock.unlock() }
        guard !failStart else { return false }
        running = true
        if sinceWhen != UInt64(kFSEventStreamEventIdSinceNow) {
            handler(history + [FileSystemEvent(path: "/", flags: UInt32(kFSEventStreamEventFlagHistoryDone), eventID: sinceWhen)])
        }
        return true
    }

    func flushPendingEvents() {}

    func stop() {
        lock.lock()
        running = false
        lock.unlock()
    }

    var latestEventID: UInt64 {
        lock.lock()
        defer { lock.unlock() }
        return latest
    }

    func emit(_ events: [FileSystemEvent]) {
        lock.lock()
        for event in events {
            latest = max(latest, event.eventID)
        }
        lock.unlock()
        handler(events)
    }
}

private final class FakeWatcherFactory {
    private let lock = NSLock()
    private var created: [FakeWatcher] = []
    var failingAttempt: Int?

    var watchers: [FakeWatcher] {
        lock.lock()
        defer { lock.unlock() }
        return created
    }

    func make(rootPath: String, sinceWhen: UInt64, latency: CFTimeInterval, handler: @escaping ([FileSystemEvent]) -> Void) -> FileSystemWatching {
        let watcher = FakeWatcher(sinceWhen: sinceWhen, handler: handler)
        lock.lock()
        watcher.failStart = failingAttempt == created.count + 1
        created.append(watcher)
        lock.unlock()
        return watcher
    }
}

final class RecoveryTransactionTests: XCTestCase {
    private var temporaryDirectory: URL!

    override func setUpWithError() throws {
        temporaryDirectory = FileManager.default.temporaryDirectory
            .appendingPathComponent("space-helper-recovery-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: temporaryDirectory, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        if let temporaryDirectory {
            try? FileManager.default.removeItem(at: temporaryDirectory)
        }
    }

    func testScanDropsAChildThatDisappearsAfterItsParentWasListed() throws {
        let gone = temporaryDirectory.appendingPathComponent("go-build-vanished")
        let protected = temporaryDirectory.appendingPathComponent("protected")
        try FileManager.default.createDirectory(at: gone, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: protected, withIntermediateDirectories: true)
        let index = IndexStore(rootPath: temporaryDirectory.path)
        index.beginReplaceAll(publishingPartialTotals: false)
        var scanner = DirectoryScanner()
        scanner.workers = 1
        var removed = false
        let progress = try scanner.scanIndexed(root: index.rootPath, onRoot: { record, estimatedRows in
            index.appendInitialScanRoot(record, estimatedRows: estimatedRows, indexIdentities: false)
        }) { batch, parent in
            let first = index.appendInitialIndexedBatch(batch, parent: parent, indexIdentities: false)
            if parent == 0, !removed {
                removed = true
                do {
                    try FileManager.default.removeItem(at: gone)
                } catch {
                    XCTFail("Could not remove the temporary scan fixture: \(error)")
                }
            }
            return first
        }
        index.finishScanRebuildingIdentities()
        let vanished = ScanIssue(path: gone.path, code: ENOENT)
        let denied = ScanIssue(path: protected.path, code: EACCES)
        let stillExists = ScanIssue(path: protected.path, code: ENOENT)
        let rootError = ScanIssue(path: index.rootPath, code: ENOTDIR)
        XCTAssertTrue(progress.issues.contains(vanished))
        XCTAssertNotNil(index.record(at: gone.path))
        XCTAssertEqual(scanner.retainingScanIssues(progress.issues + [denied, stillExists, rootError], in: index),
                       [denied, stillExists, rootError])
        XCTAssertNil(index.record(at: gone.path))
        XCTAssertNotNil(index.record(at: protected.path))
        XCTAssertThrowsError(try scanner.scan(root: gone.path)) { error in
            guard case let ScanError.posix(_, path, code) = error else { return XCTFail("Expected a missing-root error") }
            XCTAssertEqual(path, gone.path)
            XCTAssertEqual(code, ENOENT)
        }
    }

    func testResumeClearsPersistedMissingChildrenAndPreservesUnresolvedIssues() throws {
        let gone = temporaryDirectory.appendingPathComponent("go-build-vanished")
        let protected = temporaryDirectory.appendingPathComponent("protected")
        defer { chmod(protected.path, 0o700) }
        for directory in [gone, protected] {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        }
        let scanner = DirectoryScanner()
        let store = IndexStore(rootPath: temporaryDirectory.path, records: try scanner.scan(root: temporaryDirectory.path).records)
        try FileManager.default.removeItem(at: gone)
        guard chmod(protected.path, 0) == 0 else { throw XCTSkip("Unable to restrict the permission fixture") }
        let updatedRoot = try XCTUnwrap(scanner.metadata(at: temporaryDirectory.path))
        XCTAssertTrue(store.apply(updatedRoot))
        let denied = ScanIssue(path: protected.path, code: EACCES)
        store.recordScanCoverage(excludedPaths: [], issues: [
            ScanIssue(path: gone.path, code: ENOENT), denied
        ], since: 1)

        let controller = makeController(scanner: scanner, factory: FakeWatcherFactory(), store: store)
        try controller.start()
        defer { controller.stop() }
        XCTAssertEqual(controller.coverageIssues(), [denied])
        XCTAssertNil(controller.withStore { $0.record(at: gone.path) })
        XCTAssertNotNil(controller.withStore { $0.record(at: protected.path) })
        let status = controller.currentStatus()
        XCTAssertEqual(status.totalIssueCount, 1)
        XCTAssertEqual(status.issueCounts[EACCES], 1)
        XCTAssertNil(status.issueCounts[ENOENT])
        XCTAssertNil(status.lastError)
    }

    private func makeController(
        scanner: DirectoryScanner,
        factory: FakeWatcherFactory,
        store: IndexStore? = nil,
        diagnostics: DiagnosticsRecorder? = nil
    ) -> IndexController {
        let store = store ?? IndexStore(rootPath: temporaryDirectory.path, records: try! DirectoryScanner().scan(root: temporaryDirectory.path).records)
        store.setLastEventID(1)
        return IndexController(
            rootPath: temporaryDirectory.path,
            store: store,
            savedFSEventsUUID: FSEventsWatcher.volumeUUID(for: temporaryDirectory.path),
            scanner: scanner,
            snapshotStore: SnapshotStore(),
            excludedPaths: [],
            latency: 0.01,
            diagnostics: diagnostics,
            eventClock: { 1 },
            watcherFactory: factory.make
        )
    }

    func testAllocationProbeUpdatesSilentSparseWritesAndRejectsStaleSamples() throws {
        let disk = temporaryDirectory.appendingPathComponent("disk")
        try Data().write(to: disk)
        let handle = try FileHandle(forWritingTo: disk)
        defer { try? handle.close() }
        try handle.truncate(atOffset: 2 * 1024 * 1024 * 1024)
        let scanner = DirectoryScanner()
        let controller = makeController(scanner: scanner, factory: FakeWatcherFactory())
        let history = SpaceActivity(root: temporaryDirectory.path)
        controller.observeActivity(history)
        try controller.start()
        defer { controller.stop() }

        let before = try XCTUnwrap(controller.allocationProbeCandidates().first)
        XCTAssertEqual(before.path, disk.path)
        try handle.seek(toOffset: 1_048_576)
        try handle.write(contentsOf: Data(repeating: 1, count: 16_384))
        try handle.synchronize()
        let after = try XCTUnwrap(scanner.metadata(at: disk.path))
        let growth = Int64(after.allocatedSize) - Int64(before.allocatedSize)
        XCTAssertGreaterThan(growth, 0)
        XCTAssertTrue(controller.applyAllocationProbe(expected: before, observed: after))
        XCTAssertFalse(controller.applyAllocationProbe(expected: before, observed: before))
        XCTAssertEqual(controller.allocationProbeCandidates().first?.allocatedSize, after.allocatedSize)
        let report = history.report(directory: temporaryDirectory.path, interval: 3_600)
        XCTAssertEqual(report.children[disk.path], growth)
        XCTAssertEqual(report.sources[ActivitySource.allocationProbe.rawValue], growth)

        try FileManager.default.removeItem(at: disk)
        XCTAssertTrue(controller.applyAllocationProbe(expected: after, observed: nil))
        XCTAssertTrue(controller.allocationProbeCandidates().isEmpty)
    }

    func testSnapshotSearchDuringStartupRescanSwitchesAfterInstallation() throws {
        let root = temporaryDirectory.path
        let old = temporaryDirectory.appendingPathComponent("match-old")
        let new = temporaryDirectory.appendingPathComponent("match-new")
        let excluded = temporaryDirectory.appendingPathComponent("match-excluded")
        try Data([1]).write(to: old)
        try Data([2]).write(to: excluded)
        let saved = IndexStore(rootPath: root, records: try DirectoryScanner().scan(root: root).records, lastEventID: 15)
        try FileManager.default.moveItem(at: old, to: new)

        let allowScan = DispatchSemaphore(value: 0)
        var scanner = DirectoryScanner()
        scanner.scanStartedObserver = { XCTAssertEqual(allowScan.wait(timeout: .now() + 5), .success) }
        let controller = IndexController(rootPath: root, store: saved, savedFSEventsUUID: "old-journal",
            scanner: scanner, snapshotStore: SnapshotStore(), excludedPaths: [excluded.path], latency: 0.01,
            diagnostics: nil, eventClock: { 30 }, watcherFactory: FakeWatcherFactory().make)
        defer { controller.stop() }
        try controller.start {
            defer { allowScan.signal() }
            XCTAssertTrue(controller.currentStatus().isRebuilding)
            XCTAssertFalse(controller.currentStatus().eventQueueCaughtUp)
            XCTAssertEqual(controller.withStore { $0.activeNameSearch("match-").results.map(\.id) }, [old.path])
        }
        XCTAssertEqual(controller.withStore { $0.activeNameSearch("match-").results.map(\.id) }, [new.path])
        XCTAssertFalse(controller.currentStatus().isRebuilding)
        XCTAssertEqual(controller.currentStatus().recoveryCount, 1)
    }

    func testFailedStartupRescanCannotReportThePreviousIndexAsRecovered() throws {
        let root = temporaryDirectory.appendingPathComponent("removed")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let saved = IndexStore(rootPath: root.path, records: try DirectoryScanner().scan(root: root.path).records)
        try FileManager.default.removeItem(at: root)
        let controller = IndexController(rootPath: root.path, store: saved, savedFSEventsUUID: "old-journal",
            scanner: DirectoryScanner(), snapshotStore: SnapshotStore(), excludedPaths: [], latency: 0.01,
            diagnostics: nil, watcherFactory: FakeWatcherFactory().make)
        defer { controller.stop() }
        XCTAssertThrowsError(try controller.start())
        XCTAssertEqual(controller.currentStatus().recoveryCount, 0)
    }

    func testBrowseReadBudgetAllowsBriefBurstsAndBoundsSustainedWork() {
        var budget = BrowseReadBudget()
        var start = 10.0
        var finish = start
        var delays: [TimeInterval] = []
        for _ in 0..<20 {
            budget.noteChange(at: start - 0.025)
            budget.noteChange(at: start)
            finish = start + 0.05
            let delay = budget.cooldown(start: start, end: finish, work: 0.05, cpu: 0.05, compared: true)
            delays.append(delay)
            start = finish + delay
        }
        XCTAssertEqual(delays[0], 0.08, accuracy: 0.001)
        XCTAssertEqual(delays.last!, 0.4, accuracy: 0.001)
        XCTAssertGreaterThanOrEqual(start - 10, 9 * 20 * 0.05 - 0.401)
        var sparse = BrowseReadBudget()
        var sparseStart = 10.0
        for _ in 0..<20 {
            sparse.noteChange(at: sparseStart)
            let delay = sparse.cooldown(start: sparseStart, end: sparseStart + 0.06, work: 0.06, cpu: 0.06, compared: true)
            XCTAssertLessThanOrEqual(delay, 0.08)
            sparseStart += 0.32
        }
        // A pause waiting for the index queue earns time back.
        XCTAssertEqual(budget.cooldown(start: start, end: start + 1, work: 0.05, cpu: 0.05, compared: true), 0.08, accuracy: 0.001)
        XCTAssertGreaterThanOrEqual(budget.cooldown(start: start + 2, end: start + 2.05, work: 0.05, cpu: 0.05, compared: false), 2)
    }

    func testSettledEditsUseTheIsolatedReadBudget() {
        var budget = BrowseReadBudget()
        budget.noteChange(at: 10)
        budget.noteChange(at: 10.19)
        XCTAssertEqual(budget.cooldown(start: 10.19, end: 10.51, work: 0.32,
                                       cpu: 0.04, compared: true), 0.08, accuracy: 0.001)
    }

    func testIsolatedReadStallDoesNotMultiplyTheNextNotificationDelay() {
        var isolated = BrowseReadBudget()
        isolated.noteChange(at: 10)
        // The read and comparison take 320 ms, including 280 ms off CPU
        // inside enumeration. A later, isolated rename can run promptly.
        XCTAssertEqual(isolated.cooldown(start: 10, end: 10.32, work: 0.32,
                                         cpu: 0.04, compared: true), 0.08, accuracy: 0.001)
        var busy = BrowseReadBudget()
        busy.noteChange(at: 10)
        busy.noteChange(at: 10.025)
        XCTAssertEqual(busy.cooldown(start: 10.025, end: 10.345, work: 0.32,
                                     cpu: 0.04, compared: true), 2.16, accuracy: 0.001)
        var cpuBound = BrowseReadBudget()
        XCTAssertEqual(cpuBound.cooldown(start: 10, end: 10.32, work: 0.32,
                                         cpu: 0.32, compared: true), 0.88, accuracy: 0.001)
    }

    func testCoalescedRenameBurstChargesCPUAfterAnOffCPURead() {
        var budget = BrowseReadBudget()
        for notice in [9.95, 9.975, 10.0] { budget.noteChange(at: notice) }
        // The 32k listing and comparison took 175.57 ms of wall time and
        // 40.49 ms on their threads. The former busy charge gave a 1 s delay.
        let work = 0.159613 + 0.015955
        let cpu = 0.029318 + 0.011170
        var cpuBound = budget, failed = budget
        XCTAssertEqual(budget.cooldown(start: 10, end: 10.176030, work: work, cpu: cpu,
                                       compared: true, coalesced: true), 0.08, accuracy: 0.001)
        XCTAssertEqual(cpuBound.cooldown(start: 10, end: 10.176030, work: work, cpu: work,
                                         compared: true, coalesced: true), 1.004082, accuracy: 0.001)
        XCTAssertEqual(failed.cooldown(start: 10, end: 10.4, work: 0.4, cpu: cpu,
                                       compared: false, coalesced: true), 2.8, accuracy: 0.001)
    }

    func testEarlyBurstTimerPreservesTheFullBudgetUntilWritingStops() {
        var initial = BrowseReadBudget()
        for t in [9.95, 9.975, 10.0] { initial.noteChange(at: t) }
        // A slow coalesced read starts at 10 and finishes at 10.25. Its
        // elapsed-work deadline is 11.85, beyond the one-second coalescing cap.
        XCTAssertEqual(initial.cooldown(start: 10, end: 10.25, work: 0.25, cpu: 0.04,
                                        compared: true, coalesced: true), 0.08, accuracy: 0.001)
        XCTAssertEqual(initial.fullCooldownDeadline, 11.85, accuracy: 0.001)

        var writing = initial
        for tick in 0...64 {
            let notice = 10.25 + Double(tick) * 0.025
            writing.noteChange(at: notice)
            let wait = writing.coalescingDelay(requested: 10.25, now: notice)
            XCTAssertEqual(wait, min(0.12, 11.85 - notice), accuracy: 0.001)
        }
        XCTAssertEqual(writing.fullCooldownDeadline, 11.85, accuracy: 0.001)

        var stopped = initial
        stopped.noteChange(at: 10.65)
        XCTAssertEqual(stopped.coalescingDelay(requested: 10.25, now: 10.70), 0.07, accuracy: 0.001)
        XCTAssertEqual(stopped.coalescingDelay(requested: 10.25, now: 10.78), 0)
        XCTAssertEqual(stopped.cooldown(start: 10.78, end: 10.80, work: 0.02, cpu: 0.01,
                                        compared: true), 0.08, accuracy: 0.001)
    }

    func testOffCPUComparisonDoesNotChargeTheNextIsolatedRename() {
        var budget = BrowseReadBudget()
        budget.noteChange(at: 10)
        // Measured on a 32k-entry directory. The comparison occupied its
        // queue for 375 ms, of which the index thread ran for 9 ms.
        let work = 0.021 + 0.375
        let cpu = 0.020 + 0.009
        let finished = 10 + work
        let delay = budget.cooldown(start: 10, end: finished, work: work, cpu: cpu, compared: true)
        XCTAssertEqual(delay, 0.08, accuracy: 0.001)
        let nextNotice = finished + 0.37
        budget.noteChange(at: nextNotice)
        XCTAssertLessThan(finished + delay, nextNotice)
        XCTAssertEqual(budget.cooldown(start: nextNotice, end: nextNotice + 0.04, work: 0.04,
                                       cpu: 0.03, compared: true), 0.08, accuracy: 0.001)
    }

    func testBrowseReadsCoalesceUntilQuietWithABoundedWait() {
        var budget = BrowseReadBudget()
        XCTAssertFalse(budget.isQuiet(at: 10))
        budget.noteChange(at: 10)
        budget.noteChange(at: 10.025)
        XCTAssertEqual(budget.coalescingDelay(requested: 10, now: 10.04), 0)
        XCTAssertNil(budget.burstQuietDeadline)
        budget.noteChange(at: 10.05)
        XCTAssertFalse(budget.isQuiet(at: 10.16))
        XCTAssertTrue(budget.isQuiet(at: 10.18))
        XCTAssertEqual(budget.burstQuietDeadline ?? 0, 10.17, accuracy: 0.001)
        XCTAssertEqual(budget.coalescingDelay(requested: 10, now: 10.08), 0.09, accuracy: 0.001)
        XCTAssertEqual(budget.coalescingDelay(requested: 10, now: 10.18), 0)
        for tick in 3...40 { budget.noteChange(at: 10 + Double(tick) * 0.025) }
        XCTAssertEqual(budget.coalescingDelay(requested: 10, now: 11), 0)
        // The bounded vnode read can run even while a speculative full
        // metadata listing would still collide with the active burst.
        XCTAssertEqual(budget.burstQuietDeadline ?? 0, 11.12, accuracy: 0.001)
        budget.noteChange(at: 11.3)
        XCTAssertFalse(budget.isQuiet(at: 11.315))
        XCTAssertNil(budget.burstQuietDeadline)
        XCTAssertEqual(budget.coalescingDelay(requested: 11.3, now: 11.315), 0)
    }

    func testBrowsedDirectoryTracksMembershipWithoutAdvancingPrimaryCursor() throws {
        let dir = temporaryDirectory.appendingPathComponent("view")
        let old = dir.appendingPathComponent("old"), new = dir.appendingPathComponent("new")
        let excluded = dir.appendingPathComponent("excluded")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let factory = FakeWatcherFactory()
        let controller = makeController(scanner: DirectoryScanner(excludedPaths: [excluded.path]), factory: factory)
        try controller.start()
        defer { controller.stop() }
        controller.setBrowsedDirectory(dir.path) { _ in }
        try Data([1, 2]).write(to: old)
        try Data([3]).write(to: excluded)
        XCTAssertTrue(waitUntil { controller.withStore { $0.record(at: old.path) != nil } })
        try FileManager.default.moveItem(at: old, to: new)
        XCTAssertTrue(waitUntil { controller.withStore { $0.record(at: old.path) == nil && $0.record(at: new.path) != nil } })
        controller.withStore {
            XCTAssertEqual($0.totals(at: dir.path)?.logicalSize, 2)
            XCTAssertNil($0.record(at: excluded.path))
            XCTAssertEqual($0.lastEventID, 1)
        }
        let checkpoint = temporaryDirectory.appendingPathComponent("view.shidx")
        try controller.saveSnapshot(to: checkpoint)
        let snapshots = SnapshotStore()
        let restored = try snapshots.store(from: snapshots.load(from: checkpoint))
        XCTAssertEqual(restored.lastEventID, 1)
        XCTAssertNotNil(restored.record(at: new.path))
        XCTAssertNil(restored.record(at: old.path))
        controller.setBrowsedDirectory(nil) { _ in }
        _ = controller.currentStatus() // Drain the stop request before the file operation.
        try FileManager.default.removeItem(at: new)
        let stillIndexed = controller.withStore { $0.record(at: new.path) != nil }
        XCTAssertTrue(stillIndexed)
        controller.setBrowsedDirectory(dir.path) { _ in }
        XCTAssertTrue(waitUntil { controller.withStore { $0.record(at: new.path) == nil } })
        factory.watchers.first?.emit([FileSystemEvent(path: new.path, flags: UInt32(kFSEventStreamEventFlagItemRemoved), eventID: 80)])
        XCTAssertTrue(waitUntil { controller.withStore { $0.lastEventID == 80 } })
    }

    func testBrowsedDirectoryPicksUpFinalRenameAfterWriteBurstWithoutPrimaryEvents() throws {
        let directory = temporaryDirectory.appendingPathComponent("view")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let first = directory.appendingPathComponent("first")
        let second = directory.appendingPathComponent("second")
        let settled = directory.appendingPathComponent("settled")
        try Data([1, 2, 3]).write(to: first)
        let controller = makeController(scanner: DirectoryScanner(), factory: FakeWatcherFactory())
        try controller.start()
        defer { controller.stop() }

        let registered = expectation(description: "initial directory comparison")
        registered.assertForOverFulfill = false
        controller.setBrowsedDirectory(directory.path) { _ in registered.fulfill() }
        wait(for: [registered], timeout: 5)
        for _ in 0..<10 {
            try FileManager.default.moveItem(at: first, to: second)
            Thread.sleep(forTimeInterval: 0.02)
            try FileManager.default.moveItem(at: second, to: first)
            Thread.sleep(forTimeInterval: 0.02)
        }
        try FileManager.default.moveItem(at: first, to: settled)
        XCTAssertTrue(waitUntil {
            controller.withStore { $0.childPaths(at: directory.path) == [settled.path] }
        })
        controller.withStore {
            XCTAssertEqual($0.totals(at: directory.path)?.logicalSize, 3)
            XCTAssertEqual($0.lastEventID, 1)
        }
    }

    func testBrowsedDirectoryRebindsAfterRenameAndReplacement() throws {
        let dir = temporaryDirectory.appendingPathComponent("view")
        let moved = temporaryDirectory.appendingPathComponent("moved")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        try Data([1]).write(to: dir.appendingPathComponent("original"))
        let controller = makeController(scanner: DirectoryScanner(), factory: FakeWatcherFactory())
        try controller.start()
        defer { controller.stop() }
        controller.setBrowsedDirectory(dir.path) { _ in }
        _ = controller.currentStatus()
        try FileManager.default.moveItem(at: dir, to: moved)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let child = dir.appendingPathComponent("replacement")
        try Data([1, 2, 3]).write(to: child)
        XCTAssertTrue(waitUntil {
            controller.setBrowsedDirectory(dir.path) { _ in }
            return controller.withStore { $0.record(at: child.path) != nil && $0.record(at: dir.path + "/original") == nil }
        })
        try Data([1]).write(to: dir.appendingPathComponent("after"))
        XCTAssertTrue(waitUntil { controller.withStore { $0.record(at: dir.path + "/after") != nil } })
        XCTAssertEqual(controller.withStore { $0.lastEventID }, 1)
    }

    func testDescendantEventAttachesNewAncestorsAndIndexesTheirSiblings() throws {
        let controller = makeController(scanner: DirectoryScanner(), factory: FakeWatcherFactory())
        try controller.start()
        defer { controller.stop() }
        let moved = temporaryDirectory.appendingPathComponent("incoming")
        let nested = moved.appendingPathComponent("child/grandchild")
        try FileManager.default.createDirectory(at: nested, withIntermediateDirectories: true)
        let first = nested.appendingPathComponent("reported")
        let sibling = moved.appendingPathComponent("unreported")
        try Data([1]).write(to: first)
        try Data([2]).write(to: sibling)
        controller.process([FileSystemEvent(path: first.path, flags: UInt32(kFSEventStreamEventFlagItemCreated), eventID: 50)])
        controller.withStore {
            XCTAssertNotNil($0.record(at: first.path))
            XCTAssertNotNil($0.record(at: sibling.path))
            XCTAssertEqual($0.totals(at: moved.path)?.fileCount, 2)
        }
        XCTAssertEqual(controller.currentStatus().totalIssueCount, 0)
    }

    func testResumeKeepsCheckpointUntilArchivedStartupChangesAreReplayed() throws {
        let root = temporaryDirectory.path
        let excluded = temporaryDirectory.appendingPathComponent("excluded")
        let archiveDirectory = temporaryDirectory.appendingPathComponent("archive")
        let liveDirectory = temporaryDirectory.appendingPathComponent("current")
        try FileManager.default.createDirectory(at: excluded, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: archiveDirectory, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: liveDirectory, withIntermediateDirectories: true)
        let store = IndexStore(rootPath: root, records: try DirectoryScanner().scan(root: root).records)
        store.setLastEventID(1)
        let offline = archiveDirectory.appendingPathComponent("offline-tail")
        let live = liveDirectory.appendingPathComponent("live")
        try Data([1]).write(to: offline)
        try Data([2]).write(to: live)
        let factory = FakeWatcherFactory()
        let missed = FileSystemEvent(path: offline.path, flags: UInt32(kFSEventStreamEventFlagItemCreated), eventID: 25)
        let recorder = try DiagnosticsRecorder(url: excluded.appendingPathComponent("history.jsonl"))
        let lock = NSLock()
        var calls = 0
        var archiveCursor: UInt64 = 20
        let controller = IndexController(rootPath: root, store: store, savedFSEventsUUID: FSEventsWatcher.volumeUUID(for: root),
            scanner: DirectoryScanner(), snapshotStore: SnapshotStore(), excludedPaths: [excluded.path], latency: 0.01,
            diagnostics: recorder, archivedEventClock: {
                lock.withLock {
                    calls += 1
                    return calls == 1 ? 10 : archiveCursor
                }
            }, historyPollMaximumDelay: 1,
            watcherFactory: { root, since, latency, handler in
                if since == 10 { return FakeWatcher(sinceWhen: since, history: [missed], handler: handler) }
                return factory.make(rootPath: root, sinceWhen: since, latency: latency, handler: handler)
            })
        let checkpoint = excluded.appendingPathComponent("index.shidx")
        try controller.saveSnapshot(to: checkpoint)
        let now = Date()
        let checkpointDate = now - 80
        let previousActivity = SpaceActivity(root: root, now: now - 200)
        let allocated = store.totals(at: root)?.allocatedSize ?? 0
        let archive = previousActivity.archive(scope: [], eventID: 1, records: store.recordCount,
                                               allocated: allocated, now: checkpointDate)
        let activity = SpaceActivity(root: root, now: now)
        XCTAssertEqual(activity.restore(archive, scope: [], eventID: 1, records: store.recordCount,
                                        allocated: allocated), .exact)
        controller.observeActivity(activity)
        func earlierPointIsBlocked() -> Bool? {
            activity.timelineHistory(from: checkpointDate - 10, through: nil, now: Date()).rollbackInterrupted
        }
        try controller.start()
        defer { controller.stop() }
        factory.watchers[0].emit([FileSystemEvent(path: live.path, flags: UInt32(kFSEventStreamEventFlagItemCreated), eventID: 40)])
        factory.watchers[0].emit([FileSystemEvent(path: excluded.path + "/file", flags: 0, eventID: 45)])
        XCTAssertTrue(waitUntil {
            lock.withLock { calls >= 2 } && controller.currentStatus().isWaitingForStartupHistory
        })
        XCTAssertNotNil(controller.withStore { $0.record(at: live.path) })
        XCTAssertNil(controller.withStore { $0.record(at: offline.path) })
        XCTAssertEqual(controller.withStore { $0.lastEventID }, 1)
        let waiting = controller.currentStatus()
        XCTAssertFalse(waiting.eventQueueCaughtUp)
        XCTAssertEqual(waiting.checkpointEventID, 1)
        XCTAssertEqual(waiting.startupHistory?.requiredEventID, 40)
        XCTAssertEqual(waiting.startupHistory?.archivedEventID, 20)
        XCTAssertNil(waiting.startupHistory?.archiveReadyUptime)
        XCTAssertNil(waiting.startupHistory?.verifiedUptime)
        XCTAssertEqual(earlierPointIsBlocked(), true)
        lock.withLock { archiveCursor = 100 }
        XCTAssertTrue(waitUntil {
            controller.withStore { $0.record(at: offline.path) != nil && $0.lastEventID == 45 } && earlierPointIsBlocked() == false
        })
        try controller.flushCheckpoint()
        let caughtUp = controller.currentStatus()
        XCTAssertTrue(caughtUp.eventQueueCaughtUp)
        XCTAssertFalse(caughtUp.isWaitingForStartupHistory)
        XCTAssertEqual(caughtUp.checkpointEventID, 45)
        XCTAssertNotNil(caughtUp.startupHistory?.verifiedUptime)
        XCTAssertEqual(try SnapshotStore().load(from: checkpoint).lastEventID, 45)
        recorder.flush()
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        let logged = try String(contentsOf: recorder.url, encoding: .utf8).split(separator: "\n").map {
            try decoder.decode(DiagnosticsEvent.self, from: Data($0.utf8))
        }
        let polls = logged.filter { $0.category == "history_archive_poll" }
        let blocked = try XCTUnwrap(polls.first)
        XCTAssertEqual(blocked.eventID, 20)
        XCTAssertEqual(blocked.details["requiredCursor"], "40")
        XCTAssertEqual(blocked.details["ready"], "false")
        XCTAssertEqual(polls.last?.eventID, 100)
        XCTAssertEqual(polls.last?.details["ready"], "true")
        XCTAssertTrue(polls.allSatisfy { $0.details["scheduledDelaySeconds"] == "1.0" && $0.queueWaitMilliseconds != nil })
        XCTAssertEqual(logged.map(\.category).filter { $0 == "history_primary_done" || $0 == "history_verification_start" || $0 == "history_verified" },
                       ["history_primary_done", "history_verification_start", "history_verified"])
    }

    func testDeepReplayPublishesReadableSiblingsWhilePreservingDeniedDirectory() throws {
        let scope = temporaryDirectory.appendingPathComponent("scope")
        let locked = scope.appendingPathComponent("locked")
        let retained = locked.appendingPathComponent("retained")
        let created = scope.appendingPathComponent("new")
        try FileManager.default.createDirectory(at: locked, withIntermediateDirectories: true)
        try Data([1]).write(to: retained)
        let controller = makeController(scanner: DirectoryScanner(), factory: FakeWatcherFactory())
        defer { controller.stop() }
        try Data([2]).write(to: created)
        XCTAssertEqual(chmod(locked.path, 0), 0)
        defer { chmod(locked.path, 0o700) }
        controller.process([FileSystemEvent(path: scope.path, flags: UInt32(kFSEventStreamEventFlagMustScanSubDirs), eventID: 2)])
        controller.withStore {
            XCTAssertNotNil($0.record(at: created.path))
            XCTAssertNotNil($0.record(at: retained.path))
            XCTAssertEqual(Set($0.coverage.retryPaths.keys), [locked.path])
        }
    }

    func testRecoveryReplayDrainsQueueWithCoveragePendingUntilDirectoryIsReadable() throws {
        let dir = temporaryDirectory.appendingPathComponent("locked")
        let file = dir.appendingPathComponent("after")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { chmod(dir.path, 0o700) }
        let factory = FakeWatcherFactory()
        var scanner = DirectoryScanner()
        let flags = UInt32(kFSEventStreamEventFlagItemInodeMetaMod | kFSEventStreamEventFlagItemIsDir)
        var firstScan = true
        scanner.scanFinishedObserver = {
            guard firstScan else { return }
            firstScan = false
            chmod(dir.path, 0)
            factory.watchers.last?.emit([FileSystemEvent(path: dir.path, flags: flags, eventID: 22)])
        }
        let controller = IndexController(rootPath: temporaryDirectory.path, store: nil, savedFSEventsUUID: nil, scanner: scanner,
            snapshotStore: SnapshotStore(), excludedPaths: [], latency: 0.01, diagnostics: nil, eventClock: { 20 }, watcherFactory: factory.make)
        try controller.start()
        defer { controller.stop() }
        XCTAssertTrue(controller.currentStatus().hasIncompleteSubtrees)
        XCTAssertNil(controller.currentStatus().lastError)
        XCTAssertFalse(controller.currentStatus().isCaughtUp)
        XCTAssertTrue(controller.currentStatus().eventQueueCaughtUp)
        XCTAssertEqual(controller.currentStatus().processedEventID, 22)
        XCTAssertEqual(chmod(dir.path, 0o700), 0)
        try Data([1]).write(to: file)
        controller.process([FileSystemEvent(path: dir.path, flags: flags, eventID: 23)])
        XCTAssertTrue(controller.currentStatus().isCaughtUp)
        XCTAssertNotNil(controller.withStore { $0.record(at: file.path) })
    }

    func testChangedCustomRootRestoresOfflineChildrenWithoutHistory() throws {
        let root = temporaryDirectory.path
        let removed = temporaryDirectory.appendingPathComponent("before")
        try Data([1]).write(to: removed)
        try FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSince1970: 12345)], ofItemAtPath: root)
        let store = IndexStore(rootPath: root, records: try DirectoryScanner().scan(root: root).records, lastEventID: 10)
        let added = temporaryDirectory.appendingPathComponent("after")
        try FileManager.default.moveItem(at: removed, to: added)
        let excluded = temporaryDirectory.appendingPathComponent("ignored")
        try Data([2]).write(to: excluded)
        let factory = FakeWatcherFactory()
        let controller = IndexController(rootPath: root, store: store, savedFSEventsUUID: FSEventsWatcher.volumeUUID(for: root),
            scanner: DirectoryScanner(), snapshotStore: SnapshotStore(), excludedPaths: [excluded.path], latency: 0.01,
            diagnostics: nil, watcherFactory: factory.make)
        try controller.start()
        defer { controller.stop() }
        controller.withStore {
            XCTAssertNotNil($0.record(at: added.path))
            XCTAssertNil($0.record(at: removed.path))
            XCTAssertNil($0.record(at: excluded.path))
            XCTAssertEqual($0.lastEventID, 10)
        }
    }

    func testSnapshotRestartsFailedAndNewlyIncludedScopesWithoutFileEvents() throws {
        let locked = temporaryDirectory.appendingPathComponent("locked")
        let excluded = temporaryDirectory.appendingPathComponent("excluded")
        for dir in [locked, excluded] { try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true) }
        try Data([2]).write(to: excluded.appendingPathComponent("existing"))
        let factory = FakeWatcherFactory()
        let source = makeController(scanner: DirectoryScanner(excludedPaths: [excluded.path]), factory: factory)
        try source.start()
        defer { source.stop() }
        XCTAssertEqual(chmod(locked.path, 0), 0)
        defer { chmod(locked.path, 0o700) }
        source.process([FileSystemEvent(path: locked.path, flags: UInt32(kFSEventStreamEventFlagMustScanSubDirs), eventID: 30)])
        XCTAssertTrue(source.currentStatus().hasIncompleteSubtrees)
        XCTAssertEqual(source.currentStatus().issueCounts[EACCES], 1)
        XCTAssertNil(source.currentStatus().lastError)
        let sibling = temporaryDirectory.appendingPathComponent("still-indexed")
        try Data([3]).write(to: sibling)
        source.process([FileSystemEvent(path: sibling.path, flags: UInt32(kFSEventStreamEventFlagItemCreated), eventID: 31)])
        XCTAssertNotNil(source.withStore { $0.record(at: sibling.path) })
        XCTAssertTrue(source.calibrateFully())
        XCTAssertEqual(source.currentStatus().issueCounts[EACCES], 1)
        XCTAssertNil(source.currentStatus().lastError)
        let url = temporaryDirectory.deletingLastPathComponent().appendingPathComponent(UUID().uuidString + ".shidx")
        defer { try? FileManager.default.removeItem(at: url) }
        try source.saveSnapshot(to: url)
        source.stop()
        XCTAssertEqual(chmod(locked.path, 0o700), 0)
        try Data([1]).write(to: locked.appendingPathComponent("added-offline"))
        let snapshots = SnapshotStore()
        let snapshot = try snapshots.load(from: url)
        let restored = IndexController(rootPath: temporaryDirectory.path, store: snapshots.store(from: snapshot),
            savedFSEventsUUID: snapshot.fsEventsUUID, scanner: DirectoryScanner(), snapshotStore: snapshots,
            excludedPaths: [], latency: 0.01, diagnostics: nil, watcherFactory: factory.make)
        try restored.start()
        defer { restored.stop() }
        XCTAssertTrue(waitUntil { restored.currentStatus().isCaughtUp })
        let fresh = IndexStore(rootPath: temporaryDirectory.path, records: try DirectoryScanner().scan(root: temporaryDirectory.path).records)
        try restored.saveSnapshot(to: url)
        let reloaded = try snapshots.store(from: snapshots.load(from: url))
        XCTAssertEqual(Set(reloaded.records.keys), Set(fresh.records.keys))
        XCTAssertEqual(reloaded.totals, fresh.totals)
        XCTAssertTrue(reloaded.coverage.retryPaths.isEmpty)
    }

    func testAccessDeniedForMonitoringRootRemainsAnError() throws {
        let controller = makeController(scanner: DirectoryScanner(), factory: FakeWatcherFactory())
        defer { controller.stop() }
        XCTAssertEqual(chmod(temporaryDirectory.path, 0), 0)
        defer { chmod(temporaryDirectory.path, 0o700) }
        controller.process([FileSystemEvent(path: temporaryDirectory.path,
            flags: UInt32(kFSEventStreamEventFlagMustScanSubDirs), eventID: 41)])
        let status = controller.currentStatus()
        XCTAssertEqual(status.issueCounts[EACCES], 1)
        XCTAssertTrue(try XCTUnwrap(status.lastError).contains(temporaryDirectory.path))
    }

    private func waitUntil(timeout: TimeInterval = 10, condition: () -> Bool) -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if condition() { return true }
            Thread.sleep(forTimeInterval: 0.005)
        }
        return condition()
    }

    private func restoredController(factory: FakeWatcherFactory, archive: (() -> UInt64)? = nil) throws -> IndexController {
        let scanner = DirectoryScanner()
        let root = temporaryDirectory.path
        let store = IndexStore(rootPath: root, records: try scanner.scan(root: root).records, lastEventID: 1)
        let controller = IndexController(rootPath: root, store: store, savedFSEventsUUID: "journal",
                                         scanner: scanner, snapshotStore: SnapshotStore(), excludedPaths: [],
                                         latency: 0.01, diagnostics: nil, eventClock: { 1 }, archivedEventClock: archive,
                                         watcherFactory: factory.make)
        controller.readJournalID = { _ in "journal" }
        return controller
    }

    func testRestoredWatchReceivesHistoryAndRepeatedEventsBeforeSharingIsReady() throws {
        let folder = temporaryDirectory.appendingPathComponent("files")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let a = folder.appendingPathComponent("a"), b = folder.appendingPathComponent("b")
        try Data(repeating: 3, count: 16_384).write(to: a)
        try FileManager.default.linkItem(at: a, to: b)
        let scanner = DirectoryScanner()
        let bytes = Int64(try XCTUnwrap(scanner.metadata(at: a.path)).allocatedSize)
        XCTAssertGreaterThan(bytes, 0)
        let factory = FakeWatcherFactory()
        let controller = try restoredController(factory: factory)
        let worker = DispatchQueue(label: "sharing.test.delay")
        worker.suspend()
        var suspended = true
        defer {
            if suspended { worker.resume() }
            controller.stop()
        }
        controller.prepareRestoredActivity(on: worker)
        let activity = SpaceActivity(root: temporaryDirectory.path)
        controller.observeActivity(activity)
        let started = expectation(description: "Finished applying startup coverage")
        DispatchQueue.global().async {
            defer { started.fulfill() }
            do { try controller.start() } catch { XCTFail("Could not resume checkpoint \(error)") }
        }
        // The fake stream immediately sends HistoryDone. Reads and later
        // notifications must be admitted while the worker is still stopped.
        XCTAssertTrue(waitUntil { controller.currentStatus().pendingEventCount == 1 })
        let watcher = try XCTUnwrap(factory.watchers.first)
        XCTAssertEqual(watcher.sinceWhen, 1)
        let before = controller.withStore { $0.revision }
        try FileManager.default.removeItem(at: a)
        let flags = UInt32(kFSEventStreamEventFlagItemRemoved | kFSEventStreamEventFlagItemIsFile)
        let event = FileSystemEvent(path: a.path, flags: flags, eventID: 2)
        watcher.emit([event, event])
        watcher.emit([FileSystemEvent(path: a.path, flags: flags, eventID: 3)])
        let waiting = controller.currentStatus()
        XCTAssertTrue(waiting.isWatching)
        XCTAssertFalse(waiting.eventQueueCaughtUp)
        XCTAssertEqual(waiting.pendingEventCount, 2)
        XCTAssertEqual(waiting.processedEventID, 1)
        controller.withStore {
            XCTAssertEqual($0.lastEventID, 1)
            XCTAssertEqual($0.revision, before)
            XCTAssertNotNil($0.record(at: a.path))
        }
        func net(byPath: Bool) -> Int64 {
            activity.report(directory: temporaryDirectory.path, interval: 3600, byPath: byPath).net
        }
        XCTAssertEqual(net(byPath: true), 0)
        worker.resume()
        suspended = false
        wait(for: [started], timeout: 5)
        XCTAssertTrue(waitUntil { controller.currentStatus().processedEventID == 3 })
        XCTAssertEqual(net(byPath: false), 0)
        XCTAssertEqual(net(byPath: true), -bytes)
        try FileManager.default.removeItem(at: b)
        watcher.emit([FileSystemEvent(path: b.path, flags: flags, eventID: 4)])
        XCTAssertTrue(waitUntil { controller.currentStatus().processedEventID == 4 })
        XCTAssertEqual(net(byPath: false), -bytes)
        XCTAssertEqual(net(byPath: true), -2 * bytes)
        XCTAssertEqual(controller.currentStatus().recoveryCount, 0)
    }

    func testStoppingDuringSharingDoesNotConsumeHistoryOrWaitForTheWorker() throws {
        let factory = FakeWatcherFactory()
        let controller = try restoredController(factory: factory)
        let worker = DispatchQueue(label: "sharing.test.stop")
        worker.suspend()
        defer { worker.resume() }
        controller.prepareRestoredActivity(on: worker)
        let activity = SpaceActivity(root: temporaryDirectory.path)
        controller.observeActivity(activity)
        let interrupted = expectation(description: "Stopped while preparing")
        DispatchQueue.global().async {
            defer { interrupted.fulfill() }
            do {
                try controller.start()
                XCTFail("A stopped generation cannot finish starting")
            } catch is CancellationError {
            } catch { XCTFail("Unexpected startup failure \(error)") }
        }
        XCTAssertTrue(waitUntil { controller.currentStatus().pendingEventCount == 1 })
        let watcher = try XCTUnwrap(factory.watchers.last)
        watcher.emit([FileSystemEvent(path: temporaryDirectory.appendingPathComponent("missing").path,
                                      flags: UInt32(kFSEventStreamEventFlagItemModified), eventID: 3)])
        XCTAssertEqual(controller.currentStatus().pendingEventCount, 2)
        controller.stop()
        wait(for: [interrupted], timeout: 5)
        watcher.emit([FileSystemEvent(path: "/", flags: UInt32(kFSEventStreamEventFlagHistoryDone), eventID: 4)])
        XCTAssertFalse(controller.currentStatus().isWatching)
        XCTAssertEqual(controller.withStore { $0.lastEventID }, 1)
        XCTAssertEqual(activity.report(directory: temporaryDirectory.path, interval: 3600).net, 0)
    }

    func testStartupTailCanFinishWhileSharingIsStillBeingPrepared() throws {
        let file = temporaryDirectory.appendingPathComponent("existing")
        try Data([1]).write(to: file)
        let lock = NSLock()
        var archived: UInt64 = 1
        let factory = FakeWatcherFactory()
        let controller = try restoredController(factory: factory, archive: { lock.withLock { archived } })
        let worker = DispatchQueue(label: "sharing.test.tail")
        worker.suspend()
        defer { controller.stop() }
        let activity = SpaceActivity(root: temporaryDirectory.path)
        controller.prepareRestoredActivity(on: worker)
        controller.observeActivity(activity)
        let finished = expectation(description: "Archive boundary checked")
        DispatchQueue.global().async {
            defer { finished.fulfill() }
            do { try controller.start() } catch { XCTFail("Startup failed \(error)") }
        }
        var suspended = true
        defer { if suspended { worker.resume() } }
        XCTAssertTrue(waitUntil { controller.currentStatus().startupHistory?.primaryDoneUptime != nil })
        let main = try XCTUnwrap(factory.watchers.first)
        try Data(repeating: 2, count: 8192).write(to: file)
        main.emit([FileSystemEvent(path: file.path, flags: UInt32(kFSEventStreamEventFlagItemModified), eventID: 2)])
        XCTAssertEqual(controller.currentStatus().pendingEventCount, 1)
        lock.withLock { archived = 3 }
        XCTAssertTrue(waitUntil { controller.currentStatus().startupHistory?.verifiedUptime != nil })
        XCTAssertEqual(controller.currentStatus().processedEventID, 1)
        XCTAssertFalse(controller.currentStatus().eventQueueCaughtUp)
        XCTAssertEqual(controller.withStore { $0.record(at: file.path)?.logicalSize }, 1)
        worker.resume()
        suspended = false
        wait(for: [finished], timeout: 5)
        XCTAssertTrue(waitUntil { controller.currentStatus().eventQueueCaughtUp })
        XCTAssertEqual(controller.currentStatus().processedEventID, 2)
        XCTAssertEqual(controller.withStore { $0.record(at: file.path)?.logicalSize }, 8192)
        XCTAssertEqual(controller.currentStatus().recoveryCount, 0)
    }

    func testLostStartupStreamRecoversWithoutWaitingForSuspendedPreparation() throws {
        try checkLossDuringPreparation(repairable: false)
    }

    func testStartupArchiveTimeoutHandsRecoveryBackToTheWaitingStart() throws {
        try checkLossDuringPreparation(repairable: true)
    }

    func testEmptyRepairDoesNotDeclareThePreparingIndexCaughtUp() throws {
        let factory = FakeWatcherFactory()
        let controller = try restoredController(factory: factory, archive: { 1_000 })
        controller.lossReplayPolicy = .init(settle: 0.01)
        let worker = DispatchQueue(label: "sharing.test.repair")
        worker.suspend()
        var suspended = true
        defer {
            if suspended { worker.resume() }
            controller.stop()
        }
        controller.prepareRestoredActivity(on: worker)
        controller.observeActivity(SpaceActivity(root: temporaryDirectory.path))
        let started = expectation(description: "Started after empty replay")
        DispatchQueue.global().async {
            defer { started.fulfill() }
            do { try controller.start() } catch { XCTFail("Startup failed \(error)") }
        }
        XCTAssertTrue(waitUntil { controller.currentStatus().startupHistory?.primaryDoneUptime != nil })
        let main = try XCTUnwrap(factory.watchers.first)
        main.emit([FileSystemEvent(path: temporaryDirectory.path,
            flags: UInt32(kFSEventStreamEventFlagMustScanSubDirs | kFSEventStreamEventFlagUserDropped), eventID: 123)])
        // The fake replay stream sends only HistoryDone during registration.
        XCTAssertTrue(waitUntil { factory.watchers.count == 2 })
        _ = controller.currentStatus()
        XCTAssertFalse(controller.currentStatus().eventQueueCaughtUp)
        worker.resume()
        suspended = false
        wait(for: [started], timeout: 5)
        XCTAssertTrue(waitUntil { controller.currentStatus().eventQueueCaughtUp })
        XCTAssertEqual(controller.currentStatus().recoveryCount, 0)
        XCTAssertEqual(controller.currentStatus().processedEventID, 1)
    }

    private func checkLossDuringPreparation(repairable: Bool) throws {
        let factory = FakeWatcherFactory()
        // When a journal exists but cannot reach the loss, its asynchronous
        // timeout must follow the same startup transaction as a kernel drop.
        let controller = try restoredController(factory: factory, archive: repairable ? { 1 } : nil)
        controller.lossReplayPolicy = .init(settle: 0.01, firstPoll: 0.01, maximumPoll: 0.01, maximumWait: 0.03)
        let worker = DispatchQueue(label: "sharing.test.loss")
        worker.suspend()
        defer { worker.resume(); controller.stop() }
        controller.prepareRestoredActivity(on: worker)
        let activity = SpaceActivity(root: temporaryDirectory.path)
        controller.observeActivity(activity)
        let finished = expectation(description: "Recovered without the obsolete preparation")
        DispatchQueue.global().async {
            defer { finished.fulfill() }
            do { try controller.start() } catch { XCTFail("Startup failed \(error)") }
        }
        XCTAssertTrue(waitUntil {
            let status = controller.currentStatus()
            return repairable ? status.startupHistory?.primaryDoneUptime != nil : status.pendingEventCount == 1
        })
        let file = temporaryDirectory.appendingPathComponent("while-starting")
        try Data([1, 2, 3]).write(to: file)
        let old = try XCTUnwrap(factory.watchers.first)
        let flag = repairable ? kFSEventStreamEventFlagUserDropped : kFSEventStreamEventFlagKernelDropped
        old.emit([FileSystemEvent(path: temporaryDirectory.path,
            flags: UInt32(kFSEventStreamEventFlagMustScanSubDirs | flag), eventID: 123)])
        wait(for: [finished], timeout: 5)
        XCTAssertEqual(controller.currentStatus().recoveryCount, 1)
        XCTAssertEqual(controller.withStore { $0.record(at: file.path)?.logicalSize }, 3)
        let bytes = Int64(try XCTUnwrap(DirectoryScanner().metadata(at: file.path)).allocatedSize)
        XCTAssertGreaterThan(bytes, 0)
        for byPath in [true, false] {
            let report = activity.report(directory: temporaryDirectory.path, interval: 3600, byPath: byPath)
            XCTAssertEqual(report.net, bytes)
            XCTAssertEqual(report.correction, bytes)
        }
        XCTAssertEqual(controller.currentStatus().processedEventID, 1)
        XCTAssertEqual(factory.watchers.count, 2)
    }

    func testSharingWorkCannotCrossAChangedJournalOrVanishedVolume() throws {
        for missing in [true, false] {
            let factory = FakeWatcherFactory()
            let controller = try restoredController(factory: factory)
            let worker = DispatchQueue(label: "sharing.test.replaced")
            let identity = try XCTUnwrap(RootIdentity.read(temporaryDirectory.path))
            let lock = NSLock()
            var changed = false
            controller.readRoot = { _ in lock.withLock { changed && missing ? nil : identity } }
            controller.readJournalID = { _ in lock.withLock { changed && !missing ? "replacement" : "journal" } }
            controller.requiredVolume = identity.volumeUUID
            worker.suspend()
            defer { controller.stop() }
            controller.prepareRestoredActivity(on: worker)
            controller.observeActivity(SpaceActivity(root: temporaryDirectory.path))
            let finished = expectation(description: "Revalidated the subscription")
            DispatchQueue.global().async {
                defer { finished.fulfill() }
                do {
                    try controller.start()
                    XCTAssertFalse(missing)
                } catch MonitoringError.rootUnavailable {
                    XCTAssertTrue(missing)
                } catch { XCTFail("Unexpected startup failure \(error)") }
            }
            XCTAssertTrue(waitUntil { controller.currentStatus().pendingEventCount == 1 })
            lock.withLock { changed = true }
            worker.resume()
            wait(for: [finished], timeout: 5)
            let status = controller.currentStatus()
            XCTAssertEqual(status.recoveryCount, missing ? 0 : 1)
            XCTAssertEqual(status.isRootUnavailable, missing)
            XCTAssertEqual(factory.watchers.count, missing ? 1 : 2)
            XCTAssertEqual(controller.withStore { $0.lastEventID }, 1)
        }
    }

    func testLateEventsFromReplacedStreamCannotAdvanceRecoveryCursor() throws {
        let factory = FakeWatcherFactory()
        let scanStarted = DispatchSemaphore(value: 0)
        let allowScan = DispatchSemaphore(value: 0)
        var scanner = DirectoryScanner()
        scanner.scanStartedObserver = {
            scanStarted.signal()
            allowScan.wait()
        }
        let controller = makeController(scanner: scanner, factory: factory)
        try controller.start()
        let group = DispatchGroup()
        group.enter()
        DispatchQueue.global().async {
            controller.process([FileSystemEvent(
                path: self.temporaryDirectory.path,
                flags: UInt32(kFSEventStreamEventFlagUserDropped),
                eventID: 10
            )])
            group.leave()
        }
        XCTAssertEqual(scanStarted.wait(timeout: .now() + 2), .success)
        let watchers = factory.watchers
        XCTAssertEqual(watchers.count, 2)
        let file = temporaryDirectory.appendingPathComponent("current.txt")
        try Data("current".utf8).write(to: file)
        watchers[1].emit([FileSystemEvent(path: file.path, flags: 0x100, eventID: 20)])
        watchers[0].emit([FileSystemEvent(path: temporaryDirectory.appendingPathComponent("stale.txt").path, flags: 0x100, eventID: 9_999)])
        allowScan.signal()
        XCTAssertEqual(group.wait(timeout: .now() + 5), .success)

        XCTAssertEqual(controller.withStore { $0.lastEventID }, 20)
        XCTAssertNotNil(controller.withStore { $0.record(at: file.path) })
        XCTAssertEqual(controller.currentStatus().recoveryCount, 1)
        controller.stop()
    }

    func testRepeatedUncertaintyDuringRecoveryCoalescesIntoOneFollowingTransaction() throws {
        let factory = FakeWatcherFactory()
        let scanStarted = DispatchSemaphore(value: 0)
        let allowScan = DispatchSemaphore(value: 0)
        let lock = NSLock()
        var scanCount = 0
        var scanner = DirectoryScanner()
        scanner.scanStartedObserver = {
            lock.lock()
            scanCount += 1
            let current = scanCount
            lock.unlock()
            if current == 1 {
                scanStarted.signal()
                allowScan.wait()
            }
        }
        let log = temporaryDirectory.appendingPathComponent("loss.jsonl")
        let recorder = try DiagnosticsRecorder(url: log)
        let controller = makeController(scanner: scanner, factory: factory, diagnostics: recorder)
        try controller.start()
        let group = DispatchGroup()
        group.enter()
        DispatchQueue.global().async {
            controller.process([FileSystemEvent(
                path: self.temporaryDirectory.path,
                flags: UInt32(kFSEventStreamEventFlagUserDropped),
                eventID: 10
            )])
            group.leave()
        }
        XCTAssertEqual(scanStarted.wait(timeout: .now() + 2), .success)
        let recoveryWatcher = factory.watchers[1]
        for eventID in 11...13 {
            recoveryWatcher.emit([FileSystemEvent(
                path: self.temporaryDirectory.path,
                flags: UInt32(kFSEventStreamEventFlagUserDropped),
                eventID: UInt64(eventID)
            )])
        }
        allowScan.signal()
        XCTAssertEqual(group.wait(timeout: .now() + 5), .success)

        // The superseded attempt may start but must never be installed.
        XCTAssertEqual(lock.withLock { scanCount }, 2)
        XCTAssertEqual(controller.currentStatus().recoveryCount, 1)
        XCTAssertEqual(factory.watchers.count, 3)
        XCTAssertFalse(controller.currentStatus().isRebuilding)
        controller.stop()
        recorder.flush()
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        let events = try Data(contentsOf: log).split(separator: 10).map { try decoder.decode(DiagnosticsEvent.self, from: $0) }
        XCTAssertEqual(events.filter { $0.category == "recovery_stream_loss" }.count, 1)
        let restart = try XCTUnwrap(events.first { $0.category == "recovery_start" && $0.details["reason"] == "recovery-buffer-uncertainty" })
        XCTAssertEqual(restart.details["uncertaintyFlags"], String(kFSEventStreamEventFlagUserDropped))
    }

    func testLiveBurstKeepsScansLocalAndCursorWaitsForNewDirectory() throws {
        let factory = FakeWatcherFactory()
        let busy = temporaryDirectory.appendingPathComponent("busy")
        let old = busy.appendingPathComponent("gone-0")
        let fresh = busy.appendingPathComponent("fresh")
        let file = fresh.appendingPathComponent("nested")
        try FileManager.default.createDirectory(at: old, withIntermediateDirectories: true)
        try Data([1]).write(to: old.appendingPathComponent("old"))
        let started = DispatchSemaphore(value: 0)
        let resume = DispatchSemaphore(value: 0)
        var scanner = DirectoryScanner()
        scanner.scanStartedObserver = {
            started.signal()
            _ = resume.wait(timeout: .now() + 5)
        }
        let controller = makeController(scanner: scanner, factory: factory)
        try controller.start()
        defer { controller.stop() }
        XCTAssertTrue(waitUntil { controller.currentStatus().eventQueueCaughtUp })
        try FileManager.default.removeItem(at: old)
        try FileManager.default.createDirectory(at: fresh, withIntermediateDirectories: true)
        try Data([1, 2, 3]).write(to: file)
        var events = (0..<EventJournal.defaultLimit).map { index in
            FileSystemEvent(path: busy.path + "/gone-\(index)",
                            flags: UInt32(kFSEventStreamEventFlagItemRemoved | kFSEventStreamEventFlagItemIsDir),
                            eventID: UInt64(index + 2))
        }
        events.append(FileSystemEvent(path: fresh.path, flags: UInt32(kFSEventStreamEventFlagItemCreated |
            kFSEventStreamEventFlagItemIsDir), eventID: 5000))
        events.append(FileSystemEvent(path: temporaryDirectory.path + "-outside", flags: 0, eventID: 5001))
        factory.watchers[0].emit(events)
        XCTAssertEqual(started.wait(timeout: .now() + 5), .success)
        // A parent scan would leave the old subtree in place until installation.
        controller.withStore { store in
            XCTAssertNil(store.record(at: old.path))
            XCTAssertNotNil(store.record(at: fresh.path))
            XCTAssertEqual(store.lastEventID, 1)
        }
        XCTAssertFalse(controller.currentStatus().eventQueueCaughtUp)
        resume.signal()
        XCTAssertTrue(waitUntil { controller.withStore { $0.lastEventID == 5001 } })
        let expected = try DirectoryScanner().scan(root: temporaryDirectory.path).records
        controller.withStore { store in
            XCTAssertEqual(store.recordCount, expected.count)
            for item in expected { XCTAssertEqual(store.record(at: item.path)?.identity, item.identity) }
        }
        XCTAssertEqual(controller.currentStatus().recoveryCount, 0)
    }

    func testRecoveryInboxOverflowUsesKnownSubtreeWithoutAnotherFullRecovery() throws {
        let factory = FakeWatcherFactory()
        let lock = NSLock()
        var didInject = false
        var scanner = DirectoryScanner()
        scanner.scanFinishedObserver = {
            lock.lock()
            let shouldInject = !didInject
            didInject = true
            lock.unlock()
            guard shouldInject else { return }
            let events = (1...5_000).map {
                FileSystemEvent(path: self.temporaryDirectory.appendingPathComponent("missing.txt").path, flags: 0x1000, eventID: UInt64($0))
            }
            factory.watchers[1].emit(events)
        }
        let controller = makeController(scanner: scanner, factory: factory)
        try controller.start()
        controller.process([FileSystemEvent(
            path: temporaryDirectory.path,
            flags: UInt32(kFSEventStreamEventFlagUserDropped),
            eventID: 10
        )])

        XCTAssertEqual(controller.currentStatus().recoveryCount, 1)
        XCTAssertEqual(factory.watchers.count, 2)
        XCTAssertEqual(controller.withStore { $0.lastEventID }, 5_000)
        XCTAssertFalse(controller.currentStatus().isRebuilding)
        controller.stop()
    }

    func testRecoveryCursorWaitsForBufferedDirectoryDeepScan() throws {
        let factory = FakeWatcherFactory()
        let excluded = temporaryDirectory.appendingPathComponent("excluded")
        try FileManager.default.createDirectory(at: excluded, withIntermediateDirectories: true)
        let deepScanStarted = DispatchSemaphore(value: 0)
        let allowDeepScan = DispatchSemaphore(value: 0)
        let lock = NSLock()
        var scanCount = 0
        var didInject = false
        var scanner = DirectoryScanner(excludedPaths: [excluded.path])
        scanner.scanStartedObserver = {
            lock.lock()
            scanCount += 1
            let current = scanCount
            lock.unlock()
            if current == 2 {
                deepScanStarted.signal()
                allowDeepScan.wait()
            }
        }
        scanner.scanFinishedObserver = {
            lock.lock()
            let shouldInject = !didInject
            didInject = true
            lock.unlock()
            guard shouldInject else { return }
            let directory = self.temporaryDirectory.appendingPathComponent("created-directory")
            try! FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            try! Data("nested".utf8).write(to: directory.appendingPathComponent("nested.txt"))
            factory.watchers[1].emit([FileSystemEvent(path: directory.path, flags: 0x100, eventID: 20)])
        }
        let controller = makeController(scanner: scanner, factory: factory)
        try controller.start()
        let group = DispatchGroup()
        group.enter()
        DispatchQueue.global().async {
            controller.process([FileSystemEvent(
                path: self.temporaryDirectory.path,
                flags: UInt32(kFSEventStreamEventFlagUserDropped),
                eventID: 10
            )])
            group.leave()
        }
        XCTAssertEqual(deepScanStarted.wait(timeout: .now() + 2), .success)
        factory.watchers[1].emit([FileSystemEvent(path: excluded.path + "/file", flags: 0, eventID: 21)])
        _ = controller.currentStatus()
        XCTAssertEqual(controller.withStore { $0.lastEventID }, 1)
        XCTAssertFalse(controller.currentStatus().eventQueueCaughtUp)
        allowDeepScan.signal()
        XCTAssertEqual(group.wait(timeout: .now() + 5), .success)

        XCTAssertTrue(waitUntil { controller.withStore { $0.lastEventID == 21 } })
        XCTAssertNotNil(controller.withStore { $0.record(at: temporaryDirectory.appendingPathComponent("created-directory/nested.txt").path) })
        controller.stop()
    }

    func testLargeDeepScanWaitsForCheckpointAndThenReconciles() throws {
        let root = temporaryDirectory.appendingPathComponent("watch")
        let subtree = root.appendingPathComponent("wide")
        try FileManager.default.createDirectory(at: subtree, withIntermediateDirectories: true)
        for i in 0..<50_000 {
            let fd = open(subtree.path + "/item-\(i)", O_WRONLY | O_CREAT | O_EXCL, 0o600)
            guard fd >= 0 else { throw POSIXError(.EIO) }
            close(fd)
        }
        let initial = try DirectoryScanner().scan(root: root.path)
        let store = IndexStore(rootPath: root.path, records: initial.records, lastEventID: 1)
        let watcher = FakeWatcherFactory()
        let scanStarted = DispatchSemaphore(value: 0)
        var scanner = DirectoryScanner()
        scanner.scanStartedObserver = { scanStarted.signal() }
        let controller = IndexController(rootPath: root.path, store: store,
            savedFSEventsUUID: FSEventsWatcher.volumeUUID(for: root.path), scanner: scanner,
            snapshotStore: SnapshotStore(), excludedPaths: [], latency: 0.01,
            diagnostics: nil, eventClock: { 1 }, watcherFactory: watcher.make)
        try controller.start()
        defer { controller.stop() }
        XCTAssertTrue(waitUntil { controller.currentStatus().eventQueueCaughtUp })
        let checkpoint = temporaryDirectory.appendingPathComponent("index.shidx")
        let newPath = subtree.appendingPathComponent("grown")
        try withCheckpointDirectoryLock(checkpoint) {
            controller.configurePersistence(at: checkpoint)
            XCTAssertTrue(waitUntil { controller.currentStatus().isSaving })
            try Data(repeating: 1, count: 8192).write(to: newPath)
            let source = try XCTUnwrap(watcher.watchers.first)
            source.emit([FileSystemEvent(path: subtree.path,
                                        flags: UInt32(kFSEventStreamEventFlagMustScanSubDirs), eventID: 2)])
            XCTAssertTrue(waitUntil { controller.currentStatus().queuedDeepScanCount == 1 })
            XCTAssertEqual(scanStarted.wait(timeout: .now() + 0.15), .timedOut)
            XCTAssertEqual(controller.withStore { $0.lastEventID }, 1)
        }
        XCTAssertEqual(scanStarted.wait(timeout: .now() + 10), .success)
        XCTAssertTrue(waitUntil { controller.currentStatus().eventQueueCaughtUp && controller.withStore { $0.lastEventID == 2 } })
        let fresh = try DirectoryScanner().scan(root: root.path)
        let expected = IndexStore(rootPath: root.path, records: fresh.records)
        controller.withStore { current in
            let records = current.records
            XCTAssertEqual(records.count, expected.recordCount)
            // APFS reports different directory link counts for a direct stat
            // and a bulk listing. Compare directory allocation and identity.
            let mismatches = fresh.records.filter { item in
                guard let row = records[item.path], row.kind == item.kind else { return true }
                if item.kind != .directory { return row != item }
                return row.identity != item.identity || row.allocatedSize != item.allocatedSize
            }
            XCTAssertEqual(mismatches.count, 0)
            XCTAssertEqual(current.totals, expected.totals)
        }
        try controller.flushCheckpoint()
        XCTAssertEqual(try SnapshotStore().load(from: checkpoint, expectedRoot: root.path).lastEventID, 2)
    }

    func testChangesAfterScanBeforeInstallAreReplayedAndMatchFreshScan() throws {
        let movedFrom = temporaryDirectory.appendingPathComponent("old")
        try FileManager.default.createDirectory(at: movedFrom, withIntermediateDirectories: true)
        try Data("move".utf8).write(to: movedFrom.appendingPathComponent("file.txt"))
        let removed = temporaryDirectory.appendingPathComponent("removed.txt")
        try Data("remove".utf8).write(to: removed)
        let factory = FakeWatcherFactory()
        let lock = NSLock()
        var didInject = false
        var scanner = DirectoryScanner()
        scanner.scanFinishedObserver = {
            lock.lock()
            let shouldInject = !didInject
            didInject = true
            lock.unlock()
            guard shouldInject else { return }
            let created = self.temporaryDirectory.appendingPathComponent("created.txt")
            let movedTo = self.temporaryDirectory.appendingPathComponent("new")
            try! Data("created".utf8).write(to: created)
            try! FileManager.default.moveItem(at: movedFrom, to: movedTo)
            try! FileManager.default.removeItem(at: removed)
            factory.watchers[1].emit([
                FileSystemEvent(path: created.path, flags: 0x100, eventID: 20),
                FileSystemEvent(path: movedFrom.path, flags: 0x800, eventID: 21),
                FileSystemEvent(path: movedTo.path, flags: 0x800, eventID: 22),
                FileSystemEvent(path: removed.path, flags: 0x200, eventID: 23),
            ])
        }
        let controller = makeController(scanner: scanner, factory: factory)
        try controller.start()
        controller.process([FileSystemEvent(
            path: temporaryDirectory.path,
            flags: UInt32(kFSEventStreamEventFlagUserDropped),
            eventID: 10
        )])

        let fresh = IndexStore(rootPath: temporaryDirectory.path, records: try DirectoryScanner().scan(root: temporaryDirectory.path).records)
        XCTAssertEqual(controller.withStore { Set($0.records.keys) }, Set(fresh.records.keys))
        XCTAssertEqual(controller.withStore { $0.record(at: temporaryDirectory.appendingPathComponent("created.txt").path) }, fresh.record(at: temporaryDirectory.appendingPathComponent("created.txt").path))
        XCTAssertEqual(controller.withStore { $0.record(at: temporaryDirectory.appendingPathComponent("new/file.txt").path) }, fresh.record(at: temporaryDirectory.appendingPathComponent("new/file.txt").path))
        XCTAssertEqual(controller.withStore { $0.totals }, fresh.totals)
        XCTAssertEqual(controller.withStore { $0.lastEventID }, 23)
        XCTAssertEqual(controller.currentStatus().recoveryCount, 1)
        controller.stop()
    }

    func testDeepScanReplaysOnlyRelevantEventsInsteadOfRescanningForGlobalRevision() throws {
        let directory = temporaryDirectory.appendingPathComponent("directory")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let nested = directory.appendingPathComponent("nested.txt")
        try Data("old".utf8).write(to: nested)
        let scanStarted = DispatchSemaphore(value: 0)
        let allowScan = DispatchSemaphore(value: 0)
        let lock = NSLock()
        var scanCount = 0
        var scanner = DirectoryScanner()
        scanner.scanStartedObserver = {
            lock.lock()
            scanCount += 1
            let current = scanCount
            lock.unlock()
            if current == 1 {
                scanStarted.signal()
                allowScan.wait()
            }
        }
        let controller = makeController(scanner: scanner, factory: FakeWatcherFactory())
        let first = DispatchGroup()
        first.enter()
        DispatchQueue.global().async {
            controller.process([FileSystemEvent(
                path: directory.path,
                flags: UInt32(kFSEventStreamEventFlagMustScanSubDirs),
                eventID: 1
            )])
            first.leave()
        }
        XCTAssertEqual(scanStarted.wait(timeout: .now() + 2), .success)
        let outside = temporaryDirectory.appendingPathComponent("outside.txt")
        try Data(repeating: 1, count: 32).write(to: nested)
        try Data("outside".utf8).write(to: outside)
        let second = DispatchGroup()
        second.enter()
        DispatchQueue.global().async {
            controller.process([
                FileSystemEvent(path: nested.path, flags: 0x1000, eventID: 2),
                FileSystemEvent(path: outside.path, flags: 0x100, eventID: 3),
            ])
            second.leave()
        }
        var applied = false
        for _ in 0..<2_000 {
            applied = controller.withStore { $0.record(at: nested.path)?.logicalSize == 32 && $0.record(at: outside.path) != nil }
            if applied { break }
            Thread.sleep(forTimeInterval: 0.001)
        }
        XCTAssertTrue(applied)
        allowScan.signal()
        XCTAssertEqual(first.wait(timeout: .now() + 5), .success)
        XCTAssertEqual(second.wait(timeout: .now() + 5), .success)

        XCTAssertEqual(controller.withStore { $0.record(at: nested.path)?.logicalSize }, 32)
        XCTAssertNotNil(controller.withStore { $0.record(at: outside.path) })
        XCTAssertEqual(controller.withStore { $0.lastEventID }, 3)
        lock.lock()
        let completedScans = scanCount
        lock.unlock()
        XCTAssertEqual(completedScans, 1)
        controller.stop()
    }

    func testExistingDirectoryStructuralEventUsesShallowReconciliation() throws {
        let lock = NSLock()
        var scanCount = 0
        var scanner = DirectoryScanner()
        scanner.scanStartedObserver = {
            lock.lock()
            scanCount += 1
            lock.unlock()
        }
        let controller = makeController(scanner: scanner, factory: FakeWatcherFactory())
        let file = temporaryDirectory.appendingPathComponent("created.txt")
        try Data("new".utf8).write(to: file)
        controller.process([FileSystemEvent(path: temporaryDirectory.path, flags: 0x100, eventID: 1)])

        XCTAssertNotNil(controller.withStore { $0.record(at: file.path) })
        lock.lock()
        let completedScans = scanCount
        lock.unlock()
        XCTAssertEqual(completedScans, 0)
        controller.stop()
    }

    func testSingleParentHintReconcilesSilentSiblingChanges() throws {
        let fm = FileManager.default
        let root = temporaryDirectory!
        let edited = root.appendingPathComponent("edited")
        let renamed = root.appendingPathComponent("renamed")
        let removed = root.appendingPathComponent("removed")
        let replaced = root.appendingPathComponent("replaced")
        let alias = root.appendingPathComponent("alias")
        for file in [edited, renamed, removed, replaced] { try Data([1]).write(to: file) }
        let scanner = DirectoryScanner()
        let controller = makeController(scanner: scanner, factory: FakeWatcherFactory())
        defer { controller.stop() }

        try Data([1, 2, 3]).write(to: edited)
        try fm.linkItem(at: edited, to: alias)
        try fm.moveItem(at: renamed, to: root.appendingPathComponent("moved"))
        try fm.removeItem(at: removed)
        try fm.removeItem(at: replaced)
        try fm.createDirectory(at: replaced, withIntermediateDirectories: false)
        try Data([4, 5]).write(to: replaced.appendingPathComponent("nested"))
        controller.process([FileSystemEvent(path: root.path, flags: 0, eventID: 2)])

        let expected = IndexStore(rootPath: root.path, records: try scanner.scan(root: root.path).records)
        controller.withStore { store in
            let actual = store.records
            let fresh = expected.records
            XCTAssertEqual(Set(actual.keys), Set(fresh.keys))
            for (path, record) in fresh {
                XCTAssertEqual(actual[path]?.isSemanticallyEqual(to: record), true, path)
            }
            XCTAssertEqual(store.totals(at: root.path), expected.totals(at: root.path))
            XCTAssertEqual(store.lastEventID, 2)
        }
    }

    func testShallowReconciliationDeepScansOnlyNewChildDirectory() throws {
        let directory = temporaryDirectory.appendingPathComponent("new-directory")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let nested = directory.appendingPathComponent("nested.txt")
        try Data("nested".utf8).write(to: nested)
        let controller = makeController(scanner: DirectoryScanner(), factory: FakeWatcherFactory())
        controller.process([FileSystemEvent(path: temporaryDirectory.path, flags: 0, eventID: 1)])

        XCTAssertNotNil(controller.withStore { $0.record(at: nested.path) })
        XCTAssertEqual(controller.withStore { $0.lastEventID }, 1)
        controller.stop()
    }

    func testNewDirectoryDeepScanUsesInitialCoalescingWindow() throws {
        let controller = makeController(scanner: DirectoryScanner(), factory: FakeWatcherFactory())
        let directory = temporaryDirectory.appendingPathComponent("delayed")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try Data("nested".utf8).write(to: directory.appendingPathComponent("nested.txt"))
        let group = DispatchGroup()
        group.enter()
        DispatchQueue.global().async {
            controller.process([FileSystemEvent(path: directory.path, flags: 0x100, eventID: 1)])
            group.leave()
        }
        XCTAssertTrue(waitUntil { controller.currentStatus().queuedDeepScanCount == 1 })
        let status = controller.currentStatus()
        XCTAssertEqual(status.queuedDeepScanCount, 1)
        XCTAssertEqual(status.activeDeepScanElapsedMilliseconds, 0)
        XCTAssertEqual(group.wait(timeout: .now() + 5), .success)
        XCTAssertNotNil(controller.withStore { $0.record(at: directory.appendingPathComponent("nested.txt").path) })
        controller.stop()
    }

    func testDirectoryDeletedBeforeDeepScanConvergesWithoutPermanentIssue() throws {
        let directory = temporaryDirectory.appendingPathComponent("transient")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let scanStarted = DispatchSemaphore(value: 0)
        let allowScan = DispatchSemaphore(value: 0)
        var scanner = DirectoryScanner()
        scanner.scanStartedObserver = {
            scanStarted.signal()
            allowScan.wait()
        }
        let controller = makeController(scanner: scanner, factory: FakeWatcherFactory())
        let group = DispatchGroup()
        group.enter()
        DispatchQueue.global().async {
            controller.process([FileSystemEvent(
                path: directory.path,
                flags: UInt32(kFSEventStreamEventFlagMustScanSubDirs),
                eventID: 1
            )])
            group.leave()
        }
        XCTAssertEqual(scanStarted.wait(timeout: .now() + 2), .success)
        try FileManager.default.removeItem(at: directory)
        let deletionGroup = DispatchGroup()
        deletionGroup.enter()
        DispatchQueue.global().async {
            controller.process([FileSystemEvent(path: directory.path, flags: 0x200, eventID: 2)])
            deletionGroup.leave()
        }
        allowScan.signal()
        XCTAssertEqual(group.wait(timeout: .now() + 5), .success)
        XCTAssertEqual(deletionGroup.wait(timeout: .now() + 5), .success)

        XCTAssertNil(controller.withStore { $0.record(at: directory.path) })
        XCTAssertEqual(controller.currentStatus().totalIssueCount, 0)
        XCTAssertTrue(controller.currentStatus().eventQueueCaughtUp)
        XCTAssertEqual(controller.withStore { $0.lastEventID }, 2)
        controller.stop()
    }

    func testDirectoryReplacedByFileDuringDeepScanKeepsTheFile() throws {
        let directory = temporaryDirectory.appendingPathComponent("replaced")
        let child = directory.appendingPathComponent("old-child")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try Data([1]).write(to: child)
        var scanner = DirectoryScanner()
        scanner.scanStartedObserver = {
            do {
                try FileManager.default.removeItem(at: directory)
                try Data([2]).write(to: directory)
            } catch {
                XCTFail(String(describing: error))
            }
        }
        let controller = makeController(scanner: scanner, factory: FakeWatcherFactory())
        defer { controller.stop() }
        controller.process([FileSystemEvent(path: directory.path, flags: UInt32(kFSEventStreamEventFlagMustScanSubDirs), eventID: 2)])
        controller.withStore {
            XCTAssertEqual($0.kind(at: directory.path), .file)
            XCTAssertNil($0.record(at: child.path))
        }
        XCTAssertEqual(controller.currentStatus().totalIssueCount, 0)
    }

    func testNewDirectoryStormDuringDeepScanDoesNotDiscardLocalWorkForFullRecovery() throws {
        let scanning = temporaryDirectory.appendingPathComponent("scanning")
        try FileManager.default.createDirectory(at: scanning, withIntermediateDirectories: true)
        let scanStarted = DispatchSemaphore(value: 0)
        let allowScan = DispatchSemaphore(value: 0)
        let lock = NSLock()
        var scanCount = 0
        var scanner = DirectoryScanner()
        scanner.scanStartedObserver = {
            lock.lock()
            scanCount += 1
            let current = scanCount
            lock.unlock()
            if current == 1 {
                scanStarted.signal()
                allowScan.wait()
            }
        }
        let factory = FakeWatcherFactory()
        let controller = makeController(scanner: scanner, factory: factory)
        try controller.start()
        let first = DispatchGroup()
        first.enter()
        DispatchQueue.global().async {
            controller.process([FileSystemEvent(
                path: scanning.path,
                flags: UInt32(kFSEventStreamEventFlagMustScanSubDirs),
                eventID: 1
            )])
            first.leave()
        }
        XCTAssertEqual(scanStarted.wait(timeout: .now() + 2), .success)
        var events: [FileSystemEvent] = []
        for index in 0..<32 {
            let directory = temporaryDirectory.appendingPathComponent("new-\(index)")
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            try Data("new".utf8).write(to: directory.appendingPathComponent("file.txt"))
            events.append(FileSystemEvent(path: directory.path, flags: 0x100, eventID: UInt64(index + 2)))
        }
        let second = DispatchGroup()
        second.enter()
        DispatchQueue.global().async {
            controller.process(events)
            second.leave()
        }
        XCTAssertTrue(waitUntil {
            controller.withStore { $0.record(at: temporaryDirectory.appendingPathComponent("new-31").path) != nil }
        })
        XCTAssertEqual(controller.currentStatus().recoveryCount, 0)
        allowScan.signal()
        XCTAssertEqual(first.wait(timeout: .now() + 5), .success)
        XCTAssertEqual(second.wait(timeout: .now() + 5), .success)

        let fresh = IndexStore(rootPath: temporaryDirectory.path, records: try DirectoryScanner().scan(root: temporaryDirectory.path).records)
        XCTAssertEqual(controller.withStore { Set($0.records.keys) }, Set(fresh.records.keys))
        XCTAssertEqual(controller.currentStatus().recoveryCount, 0)
        controller.stop()
    }

    private func makeLargeDeferredDirectory(_ name: String = "wide") throws -> URL {
        let dir = temporaryDirectory.appendingPathComponent(name)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        for i in 0..<4096 { try Data().write(to: dir.appendingPathComponent("f\(i)")) }
        return dir
    }

    func testWideFirstHintLetsUnrelatedEventsThroughAndRechecksChangedListing() throws {
        let root = temporaryDirectory.appendingPathComponent("watched")
        let folder = root.appendingPathComponent("wide")
        let outside = root.appendingPathComponent("outside")
        let inside = folder.appendingPathComponent("new")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try Data([0]).write(to: outside)
        var scanner = DirectoryScanner()
        var records = try scanner.scan(root: root.path).records
        let device = try XCTUnwrap(records.first).identity.deviceID
        // Only the index contains these missing names. The filesystem fixture
        // stays tiny and the test uses a manual event stream throughout.
        for i in 0..<4_110 {
            let fileID = UInt64.max - 100 - UInt64(i)
            records.append(FileMetadata(path: folder.path + "/gone-\(i)",
                identity: FileIdentity(deviceID: device, fileID: fileID), physicalDeviceID: 1,
                kind: .file, logicalSize: 4096, allocatedSize: 4096, dataAllocatedSize: 4096,
                linkCount: 1, cloneID: fileID, cloneReferenceCount: 1, flags: 0, extendedFlags: 0,
                modificationSeconds: 1, modificationNanoseconds: 0))
        }
        let store = IndexStore(rootPath: root.path, records: records, lastEventID: 1)
        let snapshots = SnapshotStore()
        let file = temporaryDirectory.appendingPathComponent("copy.shidx")
        try snapshots.save(snapshots.makeSnapshot(from: store, fsEventsUUID: "journal"), to: file)
        let loaded = try snapshots.load(from: file).store
        let total = try XCTUnwrap(loaded.totals(at: root.path))
        let factory = FakeWatcherFactory()
        let entered = DispatchSemaphore(value: 0), release = DispatchSemaphore(value: 0)
        let retried = DispatchSemaphore(value: 0)
        var first = true
        scanner.deferredReadFinishedObserver = { _ in
            if first {
                first = false
                entered.signal()
                _ = release.wait(timeout: .now() + 5)
            } else { retried.signal() }
        }
        let controller = IndexController(rootPath: root.path, store: loaded, savedFSEventsUUID: "journal",
                                         scanner: scanner, snapshotStore: snapshots, excludedPaths: [],
                                         latency: 0.01, diagnostics: nil, eventClock: { 1 }, watcherFactory: factory.make)
        controller.readJournalID = { _ in "journal" }
        let activity = SpaceActivity(root: root.path)
        controller.prepareRestoredActivity()
        controller.observeActivity(activity)
        try controller.start()
        defer { release.signal(); controller.stop() }
        XCTAssertTrue(waitUntil { controller.currentStatus().eventQueueCaughtUp })
        let watcher = try XCTUnwrap(factory.watchers.first)
        let flags = UInt32(kFSEventStreamEventFlagItemModified | kFSEventStreamEventFlagItemIsFile)
        watcher.emit([FileSystemEvent(path: folder.path, flags: UInt32(kFSEventStreamEventFlagItemIsDir), eventID: 2)])
        guard entered.wait(timeout: .now() + 3) == .success else { return XCTFail("First listing ran inline") }
        try Data(repeating: 1, count: 8192).write(to: outside)
        watcher.emit([FileSystemEvent(path: outside.path, flags: flags, eventID: 3)])
        XCTAssertTrue(waitUntil(timeout: 2) { controller.withStore { $0.record(at: outside.path)?.logicalSize == 8192 } })
        try Data(repeating: 2, count: 4096).write(to: inside)
        watcher.emit([FileSystemEvent(path: inside.path, flags: flags, eventID: 4)])
        XCTAssertTrue(waitUntil(timeout: 2) { controller.withStore { $0.record(at: inside.path) != nil } })
        XCTAssertEqual(controller.currentStatus().processedEventID, 1)
        XCTAssertFalse(controller.currentStatus().eventQueueCaughtUp)
        release.signal()
        XCTAssertEqual(retried.wait(timeout: .now() + 3), .success)
        XCTAssertTrue(waitUntil { controller.currentStatus().processedEventID == 4 })
        let fresh = IndexStore(rootPath: root.path, records: try scanner.scan(root: root.path).records)
        let expected = try XCTUnwrap(fresh.totals(at: root.path))
        controller.withStore {
            XCTAssertEqual($0.totals(at: root.path), expected)
            XCTAssertEqual($0.recordCount, fresh.recordCount)
            XCTAssertEqual($0.record(at: inside.path), fresh.record(at: inside.path))
        }
        for byPath in [true, false] {
            XCTAssertEqual(activity.report(directory: root.path, interval: 3600, byPath: byPath).net,
                           expected.allocatedSize - total.allocatedSize)
        }
        XCTAssertEqual(controller.currentStatus().recoveryCount, 0)
    }

    func testDeferredListingRetriesOffQueueForANewerSilentSiblingChange() throws {
        let dir = try makeLargeDeferredDirectory()
        let reported = dir.appendingPathComponent("f0"), silent = dir.appendingPathComponent("f1")
        let factory = FakeWatcherFactory()
        var first = true // The deferred reader is serial.
        let read = DispatchSemaphore(value: 0)
        let release = DispatchSemaphore(value: 0), retried = DispatchSemaphore(value: 0)
        var scanner = DirectoryScanner()
        scanner.deferredReadFinishedObserver = { _ in
            if first {
                first = false
                read.signal()
                XCTAssertEqual(release.wait(timeout: .now() + 6), .success)
            } else { retried.signal() }
        }
        let controller = makeController(scanner: scanner, factory: factory)
        try controller.start()
        defer { release.signal(); controller.stop() }
        let watcher = try XCTUnwrap(factory.watchers.first)
        let created = UInt32(kFSEventStreamEventFlagItemCreated)
        watcher.emit([FileSystemEvent(path: reported.path, flags: created, eventID: 2)])
        guard read.wait(timeout: .now() + 5) == .success else { return XCTFail("No background read") }
        let before = controller.withStore { $0.revision }
        try Data([1, 2, 3]).write(to: silent)
        // Only the already indexed sibling is named. Its newer parent hint
        // must survive even if neither the store revision nor parent mtime changes.
        watcher.emit([FileSystemEvent(path: reported.path, flags: created, eventID: 3)])
        _ = controller.currentStatus() // Drain enqueue, then its scheduled batch.
        let status = controller.currentStatus()
        XCTAssertEqual(status.deferredEventCount, 1)
        XCTAssertFalse(status.eventQueueCaughtUp)
        XCTAssertEqual(controller.withStore { $0.lastEventID }, 1)
        XCTAssertEqual(controller.withStore { $0.revision }, before)
        release.signal()
        XCTAssertEqual(retried.wait(timeout: .now() + 5), .success)
        XCTAssertTrue(waitUntil { controller.withStore { $0.lastEventID == 3 } })
        XCTAssertEqual(controller.withStore { $0.record(at: silent.path)?.logicalSize }, 3)
        XCTAssertEqual(controller.withStore { $0.totals(at: dir.path)?.logicalSize }, 3)
    }

    func testDeferredBatchKeepsUnaffectedSiblingListingOnRetry() throws {
        let small = try makeLargeDeferredDirectory("small"), large = try makeLargeDeferredDirectory("large")
        let entered = DispatchSemaphore(value: 0), resume = DispatchSemaphore(value: 0)
        let lock = NSLock()
        var reads: [String: Int] = [:]
        var scanner = DirectoryScanner()
        scanner.deferredReadFinishedObserver = { path in
            let count = lock.withLock { reads[path, default: 0] += 1; return reads[path]! }
            if path == large.path && count == 1 {
                entered.signal()
                XCTAssertEqual(resume.wait(timeout: .now() + 6), .success)
            }
        }
        let factory = FakeWatcherFactory(), controller = makeController(scanner: scanner, factory: factory)
        try controller.start()
        defer { resume.signal(); controller.stop() }
        let watcher = try XCTUnwrap(factory.watchers.first)
        let created = UInt32(kFSEventStreamEventFlagItemCreated)
        watcher.emit([FileSystemEvent(path: small.appendingPathComponent("f0").path, flags: created, eventID: 2),
                      FileSystemEvent(path: large.appendingPathComponent("f0").path, flags: created, eventID: 3)])
        guard entered.wait(timeout: .now() + 5) == .success else { return XCTFail("No sibling read") }
        let added = small.appendingPathComponent("new")
        try Data([1]).write(to: added)
        try Data([2, 3]).write(to: small.appendingPathComponent("f2"))
        watcher.emit([FileSystemEvent(path: added.path, flags: created, eventID: 4)])
        XCTAssertTrue(waitUntil { controller.withStore { $0.record(at: added.path) != nil } })
        XCTAssertEqual(controller.withStore { $0.lastEventID }, 1)
        resume.signal()
        XCTAssertTrue(waitUntil { controller.withStore { $0.lastEventID == 4 } })
        XCTAssertEqual(controller.withStore { $0.totals(at: small.path)?.logicalSize }, 3)
        XCTAssertEqual(controller.withStore { $0.totals(at: large.path)?.fileCount }, 4096)
        XCTAssertEqual(lock.withLock { reads }, [small.path: 2, large.path: 1])
    }

    func testStoppingWithDeferredListingKeepsPreviousCheckpointCursor() throws {
        let dir = try makeLargeDeferredDirectory()
        let factory = FakeWatcherFactory()
        let read = DispatchSemaphore(value: 0), release = DispatchSemaphore(value: 0)
        let finished = DispatchSemaphore(value: 0)
        var scanner = DirectoryScanner()
        scanner.deferredReadFinishedObserver = { _ in
            read.signal()
            XCTAssertEqual(release.wait(timeout: .now() + 6), .success)
            finished.signal()
        }
        let controller = makeController(scanner: scanner, factory: factory)
        try controller.start()
        defer { release.signal(); controller.stop() }
        let checkpoint = temporaryDirectory.appendingPathComponent("stop.shidx")
        try controller.saveSnapshot(to: checkpoint)
        let silent = dir.appendingPathComponent("unreported")
        try Data([1]).write(to: silent)
        try XCTUnwrap(factory.watchers.first).emit([FileSystemEvent(path: dir.appendingPathComponent("f0").path,
            flags: UInt32(kFSEventStreamEventFlagItemCreated), eventID: 7)])
        guard read.wait(timeout: .now() + 5) == .success else { return XCTFail("No background read") }
        controller.stop()
        let snapshots = SnapshotStore()
        let saved = snapshots.store(from: try snapshots.load(from: checkpoint))
        XCTAssertEqual(saved.lastEventID, 1)
        XCTAssertNil(saved.record(at: silent.path))
        release.signal()
        XCTAssertEqual(finished.wait(timeout: .now() + 5), .success)
        XCTAssertEqual(controller.withStore { $0.lastEventID }, 1)
        XCTAssertNil(controller.withStore { $0.record(at: silent.path) })
        XCTAssertFalse(controller.currentStatus().isWatching)
    }

    func testSynchronousDrainAndRecoveryRejectOlderBackgroundListings() throws {
        for recover in [false, true] {
            let dir = try makeLargeDeferredDirectory()
            let file = dir.appendingPathComponent("f1")
            let factory = FakeWatcherFactory()
            let entered = DispatchSemaphore(value: 0), resume = DispatchSemaphore(value: 0)
            var scanner = DirectoryScanner()
            scanner.deferredReadFinishedObserver = { _ in
                entered.signal()
                XCTAssertEqual(resume.wait(timeout: .now() + 8), .success)
            }
            let controller = makeController(scanner: scanner, factory: factory)
            try controller.start()
            defer { resume.signal(); controller.stop() }
            let hint = { (id: UInt64) in
                FileSystemEvent(path: dir.appendingPathComponent("f0").path,
                                flags: UInt32(kFSEventStreamEventFlagItemCreated), eventID: id)
            }
            try XCTUnwrap(factory.watchers.last).emit([hint(2)])
            guard entered.wait(timeout: .now() + 5) == .success else { return XCTFail("No first listing") }
            try Data([1, 2, 3, 4]).write(to: file)
            if recover {
                try XCTUnwrap(factory.watchers.last).emit([FileSystemEvent(path: dir.path,
                    flags: UInt32(kFSEventStreamEventFlagUserDropped), eventID: 9)])
                XCTAssertTrue(waitUntil { controller.currentStatus().recoveryCount > 0 && !controller.currentStatus().isRebuilding })
            } else {
                controller.process([hint(9)])
                XCTAssertEqual(controller.withStore { $0.lastEventID }, 9)
            }
            XCTAssertEqual(controller.withStore { $0.record(at: file.path)?.logicalSize }, 4)
            resume.signal()
            // A second read on the same serial reader fences completion of
            // the cancelled read and its attempted hand-off to the index queue.
            try XCTUnwrap(factory.watchers.last).emit([hint(20)])
            guard entered.wait(timeout: .now() + 5) == .success else { return XCTFail("No second listing") }
            XCTAssertEqual(controller.withStore { $0.record(at: file.path)?.logicalSize }, 4)
            XCTAssertEqual(controller.currentStatus().deferredEventCount, 1)
            resume.signal()
            XCTAssertTrue(waitUntil { controller.withStore { $0.lastEventID == 20 } })
            controller.stop()
            try FileManager.default.removeItem(at: dir)
        }
    }

    func testPrefetchRejectsOverflowCancellationAndDirectoryReplacement() throws {
        let dir = temporaryDirectory.appendingPathComponent("bounded")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        for i in 0..<3 { try Data().write(to: dir.appendingPathComponent("f\(i)")) }
        let scanner = DirectoryScanner(), ticket = ScanCancellation()
        let directory = try XCTUnwrap(scanner.metadata(at: dir.path))
        XCTAssertEqual(try scanner.prefetchDirectory(directory, limit: 3, cancellation: ticket).count, 3)
        func checkFailure(_ limit: Int, _ cancel: ScanCancellation, _ expected: Int32) {
            XCTAssertThrowsError(try scanner.prefetchDirectory(directory, limit: limit, cancellation: cancel)) { error in
                guard case ScanError.posix(_, _, let code) = error else { return XCTFail("Unexpected error \(error)") }
                XCTAssertEqual(code, expected)
            }
        }
        checkFailure(2, ticket, EOVERFLOW)
        ticket.cancel()
        checkFailure(3, ticket, ECANCELED)
        try FileManager.default.moveItem(at: dir, to: temporaryDirectory.appendingPathComponent("original"))
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        checkFailure(3, ScanCancellation(), ESTALE)
    }

    func testRepeatedLiveWritesCoalesceAndAdvanceCursor() throws {
        let factory = FakeWatcherFactory()
        let controller = makeController(scanner: DirectoryScanner(), factory: factory)
        try controller.start()
        let file = temporaryDirectory.appendingPathComponent("hot.log")
        for eventID in 1...5_000 {
            try Data(repeating: UInt8(eventID % 251), count: eventID % 128).write(to: file)
            factory.watchers[0].emit([FileSystemEvent(path: file.path, flags: 0x1000, eventID: UInt64(eventID))])
        }

        XCTAssertTrue(waitUntil {
            controller.withStore { $0.lastEventID == 5_000 && $0.record(at: file.path)?.logicalSize == 8 }
        })
        let status = controller.currentStatus()
        XCTAssertTrue(status.eventQueueCaughtUp)
        XCTAssertEqual(status.recoveryCount, 0)
        XCTAssertEqual(status.pendingEventCount, 0)
        XCTAssertEqual(status.deferredEventCount, 0)
        XCTAssertEqual(status.queuedDeepScanCount, 0)
        XCTAssertEqual(status.processedEventID, 5_000)
        XCTAssertEqual(controller.withStore { $0.totals(at: temporaryDirectory.path)?.logicalSize }, 8)
        controller.stop()
    }

    func testLargeLossNotificationStartsOneRecovery() throws {
        let factory = FakeWatcherFactory()
        let controller = makeController(scanner: DirectoryScanner(), factory: factory)
        controller.recoveryPolicy = .init(quietSeconds: 0.1, firstRetry: 0.05)
        try controller.start()
        defer { controller.stop() }
        XCTAssertTrue(waitUntil { controller.currentStatus().eventQueueCaughtUp })
        var events = (0...EventJournal.defaultLimit).map {
            FileSystemEvent(path: temporaryDirectory.path + "/gone-\($0)",
                            flags: UInt32(kFSEventStreamEventFlagItemRemoved), eventID: UInt64($0 + 2))
        }
        events.append(FileSystemEvent(path: temporaryDirectory.path,
                                      flags: UInt32(kFSEventStreamEventFlagUserDropped), eventID: 6000))
        controller.process(events)
        XCTAssertEqual(controller.currentStatus().recoveryCount, 1)
        XCTAssertEqual(factory.watchers.count, 2)
    }

    func testLiveFileUpdatesYieldWithoutAdvancingHistoryOrDeferringSiblings() throws {
        let root = temporaryDirectory.path
        let log = temporaryDirectory.deletingLastPathComponent().appendingPathComponent("slices-\(UUID()).jsonl")
        defer { try? FileManager.default.removeItem(at: log) }
        let recorder = try DiagnosticsRecorder(url: log)
        let factory = FakeWatcherFactory()
        let scanner = DirectoryScanner()
        let files = ["f0000", "f0600", "f1199"].map { temporaryDirectory.appendingPathComponent($0) }
        for file in files { try Data().write(to: file) }
        let controller = makeController(scanner: scanner, factory: factory, diagnostics: recorder)
        try controller.start()
        defer { controller.stop() }
        XCTAssertTrue(waitUntil { controller.currentStatus().eventQueueCaughtUp })
        let activity = SpaceActivity(root: root, now: Date() - 60)
        controller.observeActivity(activity)
        var expected: Int64 = 0
        for file in files {
            try Data(repeating: 1, count: 8_192).write(to: file)
            expected += Int64(try XCTUnwrap(scanner.metadata(at: file.path)).allocatedSize)
        }
        let flags = UInt32(kFSEventStreamEventFlagItemIsFile | kFSEventStreamEventFlagItemModified)
        factory.watchers[0].emit((0..<1_200).map { i in
            FileSystemEvent(path: root + String(format: "/f%04d", i), flags: flags, eventID: UInt64(i + 2))
        })
        XCTAssertTrue(waitUntil { controller.withStore { $0.lastEventID } == 1_201 })
        let fresh = IndexStore(rootPath: root, records: try scanner.scan(root: root).records)
        XCTAssertTrue(controller.withStore { $0.hasSameContent(as: fresh) })
        XCTAssertEqual(activity.report(directory: root, interval: 3_600, now: Date(), includeTrend: false).net, expected)
        recorder.flush()
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        let batches = try Data(contentsOf: log).split(separator: 10).map {
            try decoder.decode(DiagnosticsEvent.self, from: Data($0))
        }.filter { $0.category == "events" && $0.details["source"] == "live" }
        XCTAssertEqual(batches.compactMap(\.events), [512, 512, 176])
        XCTAssertEqual(batches.compactMap(\.eventID), [1, 1, 1_201])
        XCTAssertEqual(batches.compactMap { $0.details["deferredEvents"] }, ["0", "0", "0"])
    }

    func testVerifiedCrossDirectoryRenamesAndMixedEventsKeepHistoryAndCheckpoint() throws {
        let root = temporaryDirectory.path
        let source = temporaryDirectory.appendingPathComponent("old")
        let target = temporaryDirectory.appendingPathComponent("new")
        for folder in [source, target] {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        }
        let scanner = DirectoryScanner()
        let files = (0..<270).map { source.appendingPathComponent("item-\($0)") }
        for (i, file) in files.enumerated() {
            try Data(count: i.isMultiple(of: 17) ? 4_096 : 0).write(to: file)
        }
        let gone = source.appendingPathComponent("removed")
        let changed = target.appendingPathComponent("changed")
        try Data(count: 4_096).write(to: gone)
        try Data().write(to: changed)
        let folder = temporaryDirectory.deletingLastPathComponent().appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let log = folder.appendingPathComponent("events.jsonl")
        let recorder = try DiagnosticsRecorder(url: log)
        let factory = FakeWatcherFactory()
        let controller = makeController(scanner: scanner, factory: factory, diagnostics: recorder)
        try controller.start()
        defer { controller.stop() }
        XCTAssertTrue(waitUntil { controller.currentStatus().eventQueueCaughtUp })
        let activity = SpaceActivity(root: root, now: Date() - 60)
        controller.observeActivity(activity)
        let initial = try XCTUnwrap(controller.withStore { $0.totals(at: source.path) }).allocatedSize
        let file = UInt32(kFSEventStreamEventFlagItemIsFile)
        let rename = UInt32(kFSEventStreamEventFlagItemRenamed)
        var events: [FileSystemEvent] = []
        func add(_ url: URL, _ flag: UInt32) {
            events.append(FileSystemEvent(path: url.path, flags: file | flag, eventID: UInt64(events.count + 2)))
        }
        // Neither event order nor lexical order describes these pairs.
        var destinations: [URL] = []
        for (i, url) in files.enumerated() {
            let destination = target.appendingPathComponent("record-\((i * 7) % files.count)")
            try FileManager.default.moveItem(at: url, to: destination)
            add(url, rename)
            destinations.append(destination)
        }
        try FileManager.default.removeItem(at: gone)
        add(gone, UInt32(kFSEventStreamEventFlagItemRemoved))
        try Data(count: 16_384).write(to: changed)
        add(changed, UInt32(kFSEventStreamEventFlagItemModified))
        for destination in destinations.reversed() { add(destination, rename) }
        let cursor = try XCTUnwrap(events.last?.eventID)
        factory.watchers[0].emit(events)
        XCTAssertTrue(waitUntil { controller.withStore { $0.lastEventID } == cursor })
        let fresh = IndexStore(rootPath: root, records: try scanner.scan(root: root).records)
        XCTAssertTrue(controller.withStore { $0.hasSameContent(as: fresh) })
        let final = try XCTUnwrap(fresh.totals(at: target.path)).allocatedSize
        let report = activity.report(directory: root, interval: 3600, includeTrend: false)
        XCTAssertEqual(report.net, final - initial)
        XCTAssertEqual(report.children, [source.path: -initial, target.path: final])
        let checkpoint = folder.appendingPathComponent("saved.shidx")
        try controller.saveSnapshot(to: checkpoint)
        let reopened = try SnapshotStore().load(from: checkpoint).store
        XCTAssertEqual(reopened.lastEventID, cursor)
        XCTAssertTrue(reopened.hasSameContent(as: fresh))
        recorder.flush()
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        let batches = try Data(contentsOf: log).split(separator: 10).map {
            try decoder.decode(DiagnosticsEvent.self, from: Data($0))
        }.filter { $0.category == "events" && $0.details["source"] == "live" }
        let first = try XCTUnwrap(batches.first)
        XCTAssertTrue((511...512).contains(first.events ?? 0))
        XCTAssertEqual(first.eventID, 1)
        XCTAssertEqual(first.details["eventQueueCaughtUp"], "false")
    }

    func testMixedBurstKeepsRemovalsBehindUpdatesAndUnpairedRenameAtomic() throws {
        let file = temporaryDirectory.appendingPathComponent("item")
        let moved = temporaryDirectory.appendingPathComponent("moved")
        try Data().write(to: file)
        let log = temporaryDirectory.deletingLastPathComponent().appendingPathComponent("mixed-\(UUID()).jsonl")
        defer { try? FileManager.default.removeItem(at: log) }
        let recorder = try DiagnosticsRecorder(url: log)
        let factory = FakeWatcherFactory()
        let scanner = DirectoryScanner()
        let controller = makeController(scanner: scanner, factory: factory, diagnostics: recorder)
        try controller.start()
        defer { controller.stop() }
        XCTAssertTrue(waitUntil { controller.currentStatus().eventQueueCaughtUp })
        let activity = SpaceActivity(root: temporaryDirectory.path, now: Date() - 60)
        controller.observeActivity(activity)
        let leaf = UInt32(kFSEventStreamEventFlagItemIsFile)
        let remove = leaf | UInt32(kFSEventStreamEventFlagItemRemoved)
        var cursor: UInt64 = 1
        func event(_ path: String, _ flags: UInt32) -> FileSystemEvent {
            cursor += 1
            return FileSystemEvent(path: path, flags: flags, eventID: cursor)
        }
        func removals() -> [FileSystemEvent] {
            (0..<700).map { event(temporaryDirectory.path + "/missing-\($0)", remove) }
        }
        try Data(count: 8_192).write(to: file)
        let bytes = Int64(try XCTUnwrap(scanner.metadata(at: file.path)).allocatedSize)
        var batch = removals()
        batch.append(event(file.path, leaf | UInt32(kFSEventStreamEventFlagItemModified)))
        factory.watchers[0].emit(batch)
        XCTAssertTrue(waitUntil { controller.withStore { $0.lastEventID } == cursor })
        try FileManager.default.moveItem(at: file, to: moved)
        batch = removals()
        batch.append(event(file.path, remove))
        batch.append(event(moved.path, leaf | UInt32(kFSEventStreamEventFlagItemRenamed)))
        factory.watchers[0].emit(batch)
        XCTAssertTrue(waitUntil { controller.withStore { $0.lastEventID } == cursor })
        let fresh = IndexStore(rootPath: temporaryDirectory.path, records: try scanner.scan(root: temporaryDirectory.path).records)
        XCTAssertTrue(controller.withStore { $0.hasSameContent(as: fresh) })
        let report = activity.report(directory: temporaryDirectory.path, interval: 3600, includeTrend: false)
        XCTAssertEqual(report.children, [moved.path: bytes])
        recorder.flush()
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        let events = try Data(contentsOf: log).split(separator: 10).map {
            try decoder.decode(DiagnosticsEvent.self, from: Data($0))
        }.filter { $0.category == "events" && $0.details["source"] == "live" }
        XCTAssertEqual(events.first?.events, 1)
        XCTAssertEqual(events.first?.eventID, 1)
        XCTAssertTrue(events.contains { $0.events == 702 })
    }

    func testDeletionSlicesYieldToReadersBeforeCommittingTheirCursor() throws {
        let factory = FakeWatcherFactory()
        let controller = makeController(scanner: DirectoryScanner(), factory: factory)
        try controller.start()
        defer { controller.stop() }
        XCTAssertTrue(waitUntil { controller.currentStatus().eventQueueCaughtUp })
        let root = temporaryDirectory.path
        let flags = UInt32(kFSEventStreamEventFlagItemRemoved | kFSEventStreamEventFlagItemIsDir)
        let issues = (0..<347).map { ScanIssue(path: root + "/restricted-\($0)", code: EACCES) }
        controller.withStore { $0.recordScanCoverage(excludedPaths: [], issues: issues, since: 1) }
        var cursor: UInt64 = 1
        for size in [4097, 15000, 30000] {
            let events = (1...size).map { FileSystemEvent(path: root + "/gone-\($0)", flags: flags, eventID: cursor + UInt64($0)) }
            let start = ProcessInfo.processInfo.systemUptime
            factory.watchers[0].emit(events)
            let firstCursor = controller.withStore { $0.lastEventID }
            let read = ProcessInfo.processInfo.systemUptime
            XCTAssertEqual(firstCursor, cursor)
            cursor += UInt64(size)
            XCTAssertTrue(waitUntil { controller.withStore { $0.lastEventID } == cursor })
            XCTAssertTrue(controller.currentStatus().eventQueueCaughtUp)
            XCTAssertEqual(controller.coverageIssues().count, issues.count)
            print("LIVE_DELETE count=\(size) firstReadMs=\((read - start) * 1000) totalMs=\((ProcessInfo.processInfo.systemUptime - start) * 1000)")
        }
    }

    func testBatchRemovalOnlyClearsIssuesUnderDeletedSubtrees() throws {
        let root = temporaryDirectory.path
        let store = IndexStore(rootPath: root, records: try DirectoryScanner().scan(root: root).records)
        let flags = UInt32(kFSEventStreamEventFlagItemRemoved | kFSEventStreamEventFlagItemIsDir)
        let events = (0..<5000).map { FileSystemEvent(path: root + "/gone-\($0)", flags: flags, eventID: UInt64($0 + 2)) }
        let other = (0..<347).map { ScanIssue(path: root + "/gone-0-extra-\($0)", code: EACCES) }
        store.recordScanCoverage(excludedPaths: [], issues: other + [ScanIssue(path: root + "/gone-1/child", code: EPERM),
                                                                    ScanIssue(path: root + "/gone-0", code: EACCES)], since: 1)
        let controller = IndexController(rootPath: root, store: store)
        let start = ProcessInfo.processInfo.systemUptime
        controller.process(events)
        print("DELETE_BATCH count=5000 remaining=347 ms=\((ProcessInfo.processInfo.systemUptime - start) * 1000)")
        XCTAssertEqual(Set(controller.coverageIssues().map(\.path)), Set(other.map(\.path)))
        XCTAssertEqual(controller.withStore { $0.lastEventID }, 5001)
    }

    func testExcludedBurstAdvancesCheckpointWithoutIndexWork() throws {
        let root = temporaryDirectory.appendingPathComponent("root")
        let excluded = root.appendingPathComponent("excluded")
        let log = temporaryDirectory.appendingPathComponent("events.jsonl")
        let checkpoint = temporaryDirectory.appendingPathComponent("root.shidx")
        try FileManager.default.createDirectory(at: excluded, withIntermediateDirectories: true)
        let scanner = DirectoryScanner(excludedPaths: [excluded.path])
        let store = IndexStore(rootPath: root.path, records: try scanner.scan(root: root.path).records)
        let factory = FakeWatcherFactory()
        let recorder = try DiagnosticsRecorder(url: log)
        let controller = IndexController(rootPath: root.path, store: store,
            savedFSEventsUUID: FSEventsWatcher.volumeUUID(for: root.path),
            scanner: scanner, snapshotStore: SnapshotStore(), excludedPaths: [], latency: 0.01,
            diagnostics: recorder, eventClock: { 1 }, watcherFactory: factory.make)
        store.setLastEventID(1)
        try controller.start()
        defer { controller.stop() }
        XCTAssertTrue(waitUntil { controller.currentStatus().eventQueueCaughtUp })
        try controller.saveSnapshot(to: checkpoint)
        let revision = controller.withStore { $0.revision }

        controller.configurePersistence(at: checkpoint, options: PersistenceOptions(interval: 0.1))
        let first = 100, last = 5_099
        let flags = UInt32(kFSEventStreamEventFlagItemCreated | kFSEventStreamEventFlagItemIsFile)
        factory.watchers[0].emit((first...last).map {
            FileSystemEvent(path: "/System/Volumes/Data" + excluded.path + "/nested/../file-\($0)",
                            flags: flags, eventID: UInt64($0))
        })
        XCTAssertTrue(waitUntil { controller.currentStatus().processedEventID == UInt64(last) })
        XCTAssertEqual(controller.withStore { $0.revision }, revision)
        XCTAssertTrue(waitUntil { controller.currentStatus().checkpointEventID == UInt64(last) })
        let snapshots = SnapshotStore()
        let restored = try snapshots.store(from: snapshots.load(from: checkpoint))
        XCTAssertEqual(restored.lastEventID, UInt64(last))
        XCTAssertNil(restored.record(at: excluded.path))
        controller.stop()
        recorder.flush()

        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        let rows = try String(contentsOf: log, encoding: .utf8).split(separator: "\n").map {
            try decoder.decode(DiagnosticsEvent.self, from: Data($0.utf8))
        }
        let stop = try XCTUnwrap(rows.last { $0.category == "stop" })
        XCTAssertEqual(stop.details["incomingEventCount"], "5001")
        XCTAssertEqual(stop.details["excludedEventCount"], "5000")
        XCTAssertEqual(stop.details["outsideRootEventCount"], "0")
        XCTAssertEqual(stop.details["eventOverflowCount"], "0")
        XCTAssertFalse(rows.contains { $0.eventID == UInt64(last) && $0.category == "events" })
        XCTAssertFalse(rows.contains { $0.category == "shallow_reconcile" || $0.category == "deep_start" })
    }

    func testFilteredEventsPreserveCrossBoundaryRenamesAndLossNotification() throws {
        let excluded = temporaryDirectory.appendingPathComponent("excluded")
        let visible = temporaryDirectory.appendingPathComponent("visible")
        let hidden = excluded.appendingPathComponent("hidden")
        try FileManager.default.createDirectory(at: excluded, withIntermediateDirectories: true)
        try Data([1, 2, 3]).write(to: visible)
        let factory = FakeWatcherFactory()
        let scanner = DirectoryScanner(excludedPaths: [excluded.path])
        let controller = makeController(scanner: scanner, factory: factory)
        try controller.start()
        defer { controller.stop() }
        let rename = UInt32(kFSEventStreamEventFlagItemRenamed | kFSEventStreamEventFlagItemIsFile)
        try FileManager.default.moveItem(at: visible, to: hidden)
        factory.watchers[0].emit([
            FileSystemEvent(path: visible.path, flags: rename, eventID: 10),
            FileSystemEvent(path: hidden.path, flags: rename, eventID: 11),
        ])
        XCTAssertTrue(waitUntil { controller.currentStatus().processedEventID == 11 })
        XCTAssertNil(controller.withStore { $0.record(at: visible.path) })
        XCTAssertNil(controller.withStore { $0.record(at: hidden.path) })

        try FileManager.default.moveItem(at: hidden, to: visible)
        factory.watchers[0].emit([
            FileSystemEvent(path: hidden.path, flags: rename, eventID: 12),
            FileSystemEvent(path: visible.path, flags: rename, eventID: 13),
        ])
        XCTAssertTrue(waitUntil { controller.currentStatus().processedEventID == 13 })
        XCTAssertEqual(controller.withStore { $0.record(at: visible.path)?.logicalSize }, 3)

        factory.watchers[0].emit([FileSystemEvent(path: excluded.path,
            flags: UInt32(kFSEventStreamEventFlagUserDropped), eventID: 14)])
        XCTAssertTrue(waitUntil { controller.currentStatus().recoveryCount == 1 })
        let fresh = IndexStore(rootPath: temporaryDirectory.path, records: try scanner.scan(root: temporaryDirectory.path).records)
        XCTAssertEqual(controller.withStore { Set($0.records.keys) }, Set(fresh.records.keys))
        XCTAssertEqual(controller.withStore { $0.totals }, fresh.totals)
    }

    func testFiveThousandUniquePathsConvergeThroughLocalParentScans() throws {
        let first = temporaryDirectory.appendingPathComponent("first")
        let second = temporaryDirectory.appendingPathComponent("second")
        try FileManager.default.createDirectory(at: first, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: second, withIntermediateDirectories: true)
        let factory = FakeWatcherFactory()
        let controller = makeController(scanner: DirectoryScanner(), factory: factory)
        try controller.start()
        var events: [FileSystemEvent] = []
        events.reserveCapacity(5_000)
        for index in 0..<5_000 {
            let file = (index.isMultiple(of: 2) ? first : second).appendingPathComponent("file-\(index).txt")
            try Data(repeating: UInt8(index % 251), count: 16).write(to: file)
            events.append(FileSystemEvent(path: file.path, flags: 0x100, eventID: UInt64(index + 1)))
        }
        factory.watchers[0].emit(events)

        XCTAssertTrue(waitUntil(timeout: 60) {
            controller.withStore { $0.lastEventID == 5_000 } && controller.currentStatus().eventQueueCaughtUp
        })
        let fresh = IndexStore(rootPath: temporaryDirectory.path, records: try DirectoryScanner().scan(root: temporaryDirectory.path).records)
        XCTAssertEqual(controller.withStore { Set($0.records.keys) }, Set(fresh.records.keys))
        XCTAssertEqual(controller.withStore { $0.totals }, fresh.totals)
        XCTAssertEqual(controller.currentStatus().recoveryCount, 0)
        controller.stop()
    }
}

extension RecoveryTransactionTests {
    func testMinuteWorkFollowsReplacementAndIgnoresNewSiblings() {
        let work = MinuteWork(target: 75, generation: 3, stream: 2, pending: false, deferredPaths: [], roots: ["/a/b","/c"])
        work.enqueue(["/unrelated"], active: "/c")
        work.enqueue(["/a"], active: "/c")
        XCTAssertEqual(work.roots, ["/a","/c"])
        XCTAssertTrue(work.complete("/a"))
        XCTAssertTrue(work.complete("/c"))
        XCTAssertTrue(work.finished)
        work.includeExisting(["/new/sub"], queued: ["/new", "/other"])
        work.enqueue(["/followup"], active: "/other", tracked: ["/followup"])
        XCTAssertEqual(work.roots, ["/new", "/followup"])
    }

    func testMinuteProgressWaitsForDeferredBatchWithoutAdvancingCursor() async throws {
        let factory = FakeWatcherFactory()
        let controller = makeController(scanner: DirectoryScanner(), factory: factory)
        try controller.start()
        defer { controller.stop() }
        let file = temporaryDirectory.appendingPathComponent("created")
        try Data([1]).write(to: file)
        let watcher = try XCTUnwrap(factory.watchers.last)
        watcher.emit([FileSystemEvent(path: file.path, flags: UInt32(kFSEventStreamEventFlagItemCreated), eventID: 2)])
        XCTAssertTrue(waitUntil { controller.currentStatus().deferredEventCount > 0 })
        let early = await controller.minuteProgress(timeout: 0.01)
        XCTAssertEqual(early["boundaryStatus"], "timeout")
        XCTAssertEqual(early["boundaryEventID"], "2")
        XCTAssertEqual(controller.withStore { $0.lastEventID }, 1)
        let complete = await controller.minuteProgress()
        XCTAssertEqual(complete["queueEmptyAtSample"], "false")
        XCTAssertEqual(complete["boundaryStatus"], "complete")
        XCTAssertEqual(controller.withStore { $0.lastEventID }, 2)
    }
}

extension RecoveryTransactionTests {
    func testMixedDeferredBatchKeepsTheLaterDenialOutOfTheEarlierMinute() async throws {
        let wide = try makeLargeDeferredDirectory()
        let other = temporaryDirectory.appendingPathComponent("other")
        try FileManager.default.createDirectory(at: other, withIntermediateDirectories: true)
        let read = DispatchSemaphore(value: 0), release = DispatchSemaphore(value: 0)
        var scanner = DirectoryScanner()
        scanner.deferredReadFinishedObserver = { _ in
            read.signal()
            _ = release.wait(timeout: .now() + 6)
        }
        let factory = FakeWatcherFactory()
        let controller = makeController(scanner: scanner, factory: factory)
        try controller.start()
        defer { release.signal(); chmod(other.path, 0o700); controller.stop() }
        let watcher = try XCTUnwrap(factory.watchers.last)
        watcher.emit([FileSystemEvent(path: wide.appendingPathComponent("f0").path,
            flags: UInt32(kFSEventStreamEventFlagItemCreated), eventID: 2)])
        guard waitUntil(timeout: 5, condition: { read.wait(timeout: .now()) == .success }) else {
            return XCTFail("The deferred listing did not start")
        }
        let flags = UInt32(kFSEventStreamEventFlagItemInodeMetaMod | kFSEventStreamEventFlagItemIsDir)
        watcher.emit([FileSystemEvent(path: other.path, flags: flags, eventID: 3)])
        XCTAssertTrue(waitUntil { controller.currentStatus().pendingEventCount == 0 })
        _ = controller.currentStatus()
        XCTAssertEqual(chmod(other.path, 0), 0)
        let result: [String: String] = await withCheckedContinuation { continuation in
            controller.observeMinute(timeout: 4) { continuation.resume(returning: $0) }
            watcher.emit([FileSystemEvent(path: other.path, flags: flags, eventID: 4)])
            XCTAssertTrue(waitUntil(timeout: 2) { controller.currentStatus().deferredEventCount == 2 })
            release.signal()
        }
        XCTAssertEqual(result["boundaryEventID"], "3")
        XCTAssertEqual(result["boundaryStatus"], "complete")
        let next = await controller.minuteProgress()
        XCTAssertEqual(result["coverageDenials"], "0")
        XCTAssertEqual(next["boundaryStatus"], "complete")
        XCTAssertEqual(next["processingFailures"], "0")
        XCTAssertEqual(next["coverageDenials"], "1")
    }

    func testIndexIsPublishedOnlyWhenMatchingHistoryIsWritable() throws {
        let root = temporaryDirectory.appendingPathComponent("root")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let controller = IndexController(rootPath: root.path,
            store: IndexStore(rootPath: root.path, records: try DirectoryScanner().scan(root: root.path).records))
        let output = temporaryDirectory.appendingPathComponent("checkpoints")
        try FileManager.default.createDirectory(at: output, withIntermediateDirectories: true)
        let index = output.appendingPathComponent("index.shidx")
        let parent = output.appendingPathComponent("history")
        try Data([0]).write(to: parent)
        let history = parent.appendingPathComponent("root.activity.json")
        let writer = ChangeHistoryStore.Writer()
        let activity = SpaceActivity(root: root.path)
        controller.observeActivity(activity, indexSavedAt: nil, checkpointID: nil, baseCheckpointID: nil,
            persistence: ChangeHistoryStore.IndexHistory(url: history, writer: writer, scope: ["journal"], volume: nil))
        XCTAssertThrowsError(try controller.saveSnapshot(to: index))
        XCTAssertFalse(FileManager.default.fileExists(atPath: index.path))
        try FileManager.default.removeItem(at: parent)
        try FileManager.default.createDirectory(at: parent, withIntermediateDirectories: false)
        // Reopen the storage after the path has been repaired.
        _ = writer.prepare(history)
        try controller.saveSnapshot(to: index)
        let saved = try SnapshotStore().load(from: index)
        let archive = try XCTUnwrap(ChangeHistoryStore.load(from: history)?.activity)
        XCTAssertNotNil(saved.checkpointID)
        XCTAssertTrue(archive.anchors?.contains { $0.checkpointID == saved.checkpointID } == true)
    }

    func testIndependentDenialBelongsToNextMinuteWithoutFailingQueue() async throws {
        let watched = temporaryDirectory.appendingPathComponent("scanning")
        let locked = temporaryDirectory.appendingPathComponent("unrelated")
        for url in [watched, locked] {
            try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        }
        let entered = DispatchSemaphore(value: 0), resume = DispatchSemaphore(value: 0)
        var scanner = DirectoryScanner()
        scanner.scanStartedObserver = {
            entered.signal()
            _ = resume.wait(timeout: .now() + 5)
        }
        let log = temporaryDirectory.appendingPathComponent("minute-diagnostics.jsonl")
        let recorder = try DiagnosticsRecorder(url: log)
        let factory = FakeWatcherFactory()
        let controller = makeController(scanner: scanner, factory: factory, diagnostics: recorder)
        try controller.start()
        defer { resume.signal(); controller.stop(); chmod(locked.path, 0o700) }
        XCTAssertEqual(chmod(locked.path, 0), 0)
        let watcher = try XCTUnwrap(factory.watchers.last)
        watcher.emit([FileSystemEvent(path: watched.path,
                                     flags: UInt32(kFSEventStreamEventFlagMustScanSubDirs), eventID: 2)])
        guard waitUntil(timeout: 3, condition: { entered.wait(timeout: .now()) == .success }) else {
            return XCTFail("Tracked scan did not start")
        }
        let denied = locked.appendingPathComponent("denied")
        let observed: [String: String] = await withCheckedContinuation { continuation in
            controller.observeMinute(timeout: 3) { continuation.resume(returning: $0) }
            // This runs after registering the observation, while event 2 is still scanning.
            watcher.emit([FileSystemEvent(path: denied.path,
                                         flags: UInt32(kFSEventStreamEventFlagItemModified), eventID: 3)])
            XCTAssertTrue(waitUntil(timeout: 2) { controller.currentStatus().issueCounts[EACCES] == 1 })
            resume.signal()
        }
        XCTAssertEqual(observed["boundaryEventID"], "2")
        XCTAssertEqual(observed["boundaryStatus"], "complete")
        XCTAssertEqual(observed["processingFailures"], "0")
        let next = await controller.minuteProgress()
        XCTAssertEqual(observed["coverageDenials"], "0")
        XCTAssertEqual(next["boundaryStatus"], "complete")
        XCTAssertEqual(next["processingFailuresAtSample"], "0")
        XCTAssertEqual(next["processingFailures"], "0")
        XCTAssertEqual(next["coverageDenialsAtSample"], "1")
        XCTAssertEqual(next["coverageDenials"], "1")
        XCTAssertTrue(controller.currentStatus().hasIncompleteSubtrees)
        let following = await controller.minuteProgress()
        XCTAssertEqual(following["processingFailures"], "0")
        XCTAssertEqual(following["coverageDenials"], "0")

        recorder.flush()
        let rows = try String(contentsOf: log, encoding: .utf8).split(separator: "\n")
        let failures = try rows.filter { $0.contains("minute_processing_failure") }.map {
            try XCTUnwrap(JSONSerialization.jsonObject(with: Data($0.utf8)) as? [String: Any])
        }
        XCTAssertEqual(failures.count, 1)
        let details = try XCTUnwrap(failures.first?["details"] as? [String: String])
        XCTAssertEqual(details["errno"], String(EACCES))
        XCTAssertEqual(details["ownership"], "next")
        XCTAssertEqual(details["outcome"], "coverageDenied")
        XCTAssertNotNil(details["scopeID"])
        XCTAssertFalse(rows.contains { $0.contains(denied.path) })
    }

    private func minuteFailures(in log: URL) throws -> [[String: String]] {
        try String(contentsOf: log, encoding: .utf8).split(separator: "\n").compactMap { line in
            let event = try JSONSerialization.jsonObject(with: Data(line.utf8)) as? [String: Any]
            return event?["category"] as? String == "minute_processing_failure" ? event?["details"] as? [String: String] : nil
        }
    }

    func testPlanningFailuresReportTheirStage() throws {
        let locked = temporaryDirectory.appendingPathComponent("locked")
        let child = locked.appendingPathComponent("child")
        try FileManager.default.createDirectory(at: child, withIntermediateDirectories: true)
        let log = temporaryDirectory.appendingPathComponent("stage-diagnostics.jsonl")
        let recorder = try DiagnosticsRecorder(url: log)
        let factory = FakeWatcherFactory()
        let controller = makeController(scanner: DirectoryScanner(), factory: factory, diagnostics: recorder)
        try controller.start()
        defer { chmod(locked.path, 0o700); controller.stop() }
        XCTAssertEqual(chmod(locked.path, 0), 0)
        let watcher = try XCTUnwrap(factory.watchers.last)
        let modified = UInt32(kFSEventStreamEventFlagItemModified)
        let batches = [FileSystemEvent(path: locked.appendingPathComponent("new/file").path, flags: modified, eventID: 2),
                       FileSystemEvent(path: child.path, flags: UInt32(kFSEventStreamEventFlagMustScanSubDirs), eventID: 3),
                       FileSystemEvent(path: locked.appendingPathComponent("file").path, flags: modified, eventID: 4)]
        for (index, event) in batches.enumerated() {
            watcher.emit([event])
            XCTAssertTrue(waitUntil(timeout: 5) {
                recorder.flush()
                return (try? self.minuteFailures(in: log).count) == index + 1
            })
        }
        let failures = try minuteFailures(in: log)
        XCTAssertEqual(failures.map { $0["stage"] }, ["ancestor_metadata", "deep_root_metadata", "event_metadata"])
        XCTAssertTrue(failures.allSatisfy { $0["errno"] == String(EACCES) && $0["outcome"] == "coverageDenied" })
    }

    func testDeferredDenialBelongsToTheMinuteWaitingForIt() async throws {
        let folder = temporaryDirectory.appendingPathComponent("folder")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let log = temporaryDirectory.appendingPathComponent("tracked-diagnostics.jsonl")
        let recorder = try DiagnosticsRecorder(url: log)
        let factory = FakeWatcherFactory()
        let controller = makeController(scanner: DirectoryScanner(), factory: factory, diagnostics: recorder)
        try controller.start()
        defer { chmod(folder.path, 0o700); controller.stop() }
        let file = folder.appendingPathComponent("file")
        try Data([1]).write(to: file)
        try XCTUnwrap(factory.watchers.last).emit([FileSystemEvent(path: file.path,
            flags: UInt32(kFSEventStreamEventFlagItemCreated), eventID: 2)])
        XCTAssertTrue(waitUntil(timeout: 5) { controller.currentStatus().deferredEventCount == 1 })
        XCTAssertEqual(chmod(folder.path, 0), 0)
        let minute = await controller.minuteProgress()
        XCTAssertEqual(minute["boundaryStatus"], "complete")
        XCTAssertEqual(minute["processingFailures"], "0")
        XCTAssertEqual(minute["coverageDenialsAtSample"], "0")
        XCTAssertEqual(minute["coverageDenials"], "1")
        recorder.flush()
        let failures = try minuteFailures(in: log)
        XCTAssertEqual(failures.map { $0["stage"] }, ["shallow_reconcile"])
        XCTAssertEqual(failures.first?["ownership"], "active")
    }

    func testTrackedRootDenialStillFailsAtCompletionOnlyOnce() async throws {
        let url = try XCTUnwrap(temporaryDirectory)
        let entered = DispatchSemaphore(value: 0), resume = DispatchSemaphore(value: 0)
        var scanner = DirectoryScanner()
        scanner.scanStartedObserver = {
            entered.signal()
            _ = resume.wait(timeout: .now() + 5)
        }
        let factory = FakeWatcherFactory()
        let controller = makeController(scanner: scanner, factory: factory)
        try controller.start()
        defer { resume.signal(); controller.stop(); chmod(url.path, 0o700) }
        try XCTUnwrap(factory.watchers.last).emit([FileSystemEvent(path: url.path,
            flags: UInt32(kFSEventStreamEventFlagMustScanSubDirs), eventID: 2)])
        guard waitUntil(timeout: 3, condition: { entered.wait(timeout: .now()) == .success }) else {
            return XCTFail("Tracked scan did not start")
        }
        let result: [String: String] = await withCheckedContinuation { continuation in
            controller.observeMinute(timeout: 3) { continuation.resume(returning: $0) }
            XCTAssertEqual(chmod(url.path, 0), 0)
            resume.signal()
        }
        XCTAssertEqual(result["boundaryStatus"], "failed")
        XCTAssertEqual(result["processingFailuresAtSample"], "0")
        XCTAssertEqual(result["processingFailures"], "1")
        XCTAssertEqual(result["coverageDenials"], "0")
        let next = await controller.minuteProgress()
        XCTAssertEqual(next["processingFailures"], "0")
    }

    func testDeepPermissionBackoffRetriesOnceAfterAccessReturns() async throws {
        let path = temporaryDirectory.appendingPathComponent("protected")
        try FileManager.default.createDirectory(at: path, withIntermediateDirectories: true)
        let original = path.appendingPathComponent("known")
        try Data([1]).write(to: original)
        let factory = FakeWatcherFactory()
        let controller = makeController(scanner: DirectoryScanner(), factory: factory)
        controller.permissionRetryDelay = 1.5
        try controller.start()
        defer { chmod(path.path, 0o700); controller.stop() }
        let watcher = try XCTUnwrap(factory.watchers.last)
        func emit(_ cursor: UInt64) {
            watcher.emit([FileSystemEvent(path: path.path,
                flags: UInt32(kFSEventStreamEventFlagMustScanSubDirs), eventID: cursor)])
        }
        XCTAssertEqual(chmod(path.path, 0), 0)
        emit(2)
        XCTAssertTrue(waitUntil { controller.currentStatus().issueCounts[EACCES] == 1 })
        let denied = await controller.minuteProgress()
        XCTAssertEqual(denied["boundaryStatus"], "complete")
        XCTAssertEqual(denied["coverageDenials"], "1")
        XCTAssertNotNil(controller.withStore { $0.record(at: original.path) })

        emit(3)
        emit(4)
        let deferred = await controller.minuteProgress()
        XCTAssertEqual(deferred["boundaryStatus"], "complete")
        XCTAssertEqual(deferred["coverageDenials"], "0")
        XCTAssertEqual(controller.currentStatus().processedEventID, 4)
        XCTAssertEqual(chmod(path.path, 0o700), 0)
        let restored = path.appendingPathComponent("after-access")
        try Data([2]).write(to: restored)
        XCTAssertTrue(waitUntil(timeout: 4) {
            controller.coverageIssues().isEmpty && controller.withStore { $0.record(at: restored.path) != nil }
        })
    }

    func testMinuteProgressDoesNotWaitForLaterIndependentScan() async throws {
        let a = temporaryDirectory.appendingPathComponent("a")
        let b = temporaryDirectory.appendingPathComponent("b")
        for url in [a,b] { try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true) }
        let entered = DispatchSemaphore(value: 0), resume = DispatchSemaphore(value: 0)
        var scanner = DirectoryScanner()
        scanner.scanStartedObserver = {
            entered.signal()
            _ = resume.wait(timeout: .now() + 6)
        }
        let factory = FakeWatcherFactory()
        let controller = makeController(scanner: scanner, factory: factory)
        try controller.start()
        defer { resume.signal(); resume.signal(); controller.stop() }
        let watcher = try XCTUnwrap(factory.watchers.last)
        let scan = UInt32(kFSEventStreamEventFlagMustScanSubDirs)
        watcher.emit([FileSystemEvent(path: a.path, flags: scan, eventID: 2)])
        guard waitUntil(timeout: 3, condition: { entered.wait(timeout: .now()) == .success }) else {
            return XCTFail("First scan not running")
        }
        let answer: [String: String] = await withCheckedContinuation { continuation in
            controller.observeMinute(timeout: 3) { continuation.resume(returning: $0) }
            // Both operations enqueue synchronously on the same serial queue.
            watcher.emit([FileSystemEvent(path: b.path, flags: scan, eventID: 3)])
            XCTAssertTrue(waitUntil { controller.currentStatus().queuedDeepScanCount == 2 })
            resume.signal()
        }
        XCTAssertEqual(answer["boundaryEventID"], "2")
        XCTAssertEqual(answer["boundaryStatus"], "complete")
        XCTAssertEqual(answer["queueEmptyAtCompletion"], "false")
        XCTAssertEqual(controller.withStore { $0.lastEventID }, 1)
        resume.signal()
        XCTAssertTrue(waitUntil { controller.withStore { $0.lastEventID == 3 } })
    }
}

extension RecoveryTransactionTests {
    func testMinuteProgressInvalidatedByStop() async throws {
        let factory = FakeWatcherFactory()
        let controller = makeController(scanner: DirectoryScanner(), factory: factory)
        try controller.start()
        defer { controller.stop() }
        let file = temporaryDirectory.appendingPathComponent("created")
        try Data([1]).write(to: file)
        try XCTUnwrap(factory.watchers.last).emit([
            FileSystemEvent(path: file.path, flags: UInt32(kFSEventStreamEventFlagItemCreated), eventID: 2)
        ])
        XCTAssertTrue(waitUntil { controller.currentStatus().deferredEventCount > 0 })
        let result: [String: String] = await withCheckedContinuation { continuation in
            controller.observeMinute(timeout: 3) { continuation.resume(returning: $0) }
            controller.stop()
        }
        XCTAssertEqual(result["boundaryStatus"], "interrupted")
    }
}


extension RecoveryTransactionTests {
    func testSubtreeComparisonKeepsAllocationOnlyChangesAndWideRemovals() throws {
        let root = "/r", folder = root + "/wide"
        func row(_ path: String, _ id: Int, _ allocated: UInt64 = 0, directory: Bool = false) -> FileMetadata {
            FileMetadata(path: path, identity: .init(deviceID: 1, fileID: UInt64(id)), physicalDeviceID: 1,
                         kind: directory ? .directory : .file, logicalSize: directory ? 0 : 65536,
                         allocatedSize: allocated, dataAllocatedSize: allocated, linkCount: 1,
                         cloneID: nil, cloneReferenceCount: 1, flags: 0, extendedFlags: 0,
                         modificationSeconds: 42, modificationNanoseconds: 0)
        }
        let base = [row(root, 1, directory: true), row(folder, 2, directory: true)] + (0..<512).map {
            row(folder + "/f" + String($0), $0 + 3, 8192)
        }
        let replacementRows = [row(folder, 2, directory: true)] + (0..<512).compactMap { index -> FileMetadata? in
            if index.isMultiple(of: 5) { return nil }
            let bytes: UInt64 = index == 1 ? 0 : index == 2 ? 16384 : 8192
            return row(folder + "/f" + String(index), index + 3, bytes)
        }
        let store = IndexStore(rootPath: root, records: base)
        let replacement = IndexStore(rootPath: folder, records: replacementRows)
        let history = SpaceActivity(root: root)
        store.activity = history
        let (comparison, concurrent) = store.beginSubtreeComparison()
        let changes = comparison.beginSaveChanges()
        XCTAssertTrue(comparison.reconcileSubtree(from: replacement, at: folder, whileRecording: changes))
        XCTAssertTrue(store.installComparedSubtrees(from: replacement, at: [folder], differences: changes, concurrent: concurrent))
        let expected = IndexStore(rootPath: root, records: Array(base.prefix(1)) + replacementRows)
        XCTAssertTrue(store.hasSameContent(as: expected))
        XCTAssertEqual(store.record(at: folder + "/f1")?.allocatedSize, 0)
        XCTAssertEqual(store.record(at: folder + "/f2")?.allocatedSize, 16384)
        let report = history.report(directory: folder, interval: 604_800)
        XCTAssertEqual(report.children[folder + "/f1"], -8192)
        XCTAssertEqual(report.children[folder + "/f2"], 8192)
        XCTAssertEqual(report.net, -103 * 8192)
    }
}

extension RecoveryTransactionTests {
    func testDeepReplayRetainsWideBurstWithoutRescanningCompletedRoot() throws {
        let root = temporaryDirectory.path
        let scope = temporaryDirectory.appendingPathComponent("wide")
        let marker = scope.appendingPathComponent("directory-marker")
        try FileManager.default.createDirectory(at: marker, withIntermediateDirectories: true)
        let removed = scope.appendingPathComponent("removed")
        let original = scope.appendingPathComponent("original")
        let renamed = scope.appendingPathComponent("renamed")
        try Data(repeating: 1, count: 16_384).write(to: removed)
        try Data(repeating: 2, count: 8_192).write(to: original)
        let independent = DirectoryScanner()
        let store = IndexStore(rootPath: root, records: try independent.scan(root: root).records)
        let before = try XCTUnwrap(store.totals(at: scope.path)).allocatedSize
        let enumerated = DispatchSemaphore(value: 0)
        let install = DispatchSemaphore(value: 0)
        let lock = NSLock()
        var scans = 0
        var scanner = DirectoryScanner()
        scanner.scanFinishedObserver = {
            let first = lock.withLock {
                scans += 1
                return scans == 1
            }
            if first {
                enumerated.signal()
                _ = install.wait(timeout: .now() + 20)
            }
        }
        let factory = FakeWatcherFactory()
        let controller = makeController(scanner: scanner, factory: factory, store: store)
        let activity = SpaceActivity(root: root)
        controller.observeActivity(activity)
        try controller.start()
        defer {
            install.signal()
            controller.stop()
        }
        let watcher = try XCTUnwrap(factory.watchers.last)
        let mustScan = UInt32(kFSEventStreamEventFlagMustScanSubDirs)
        watcher.emit([FileSystemEvent(path: scope.path, flags: mustScan, eventID: 2)])
        XCTAssertEqual(enumerated.wait(timeout: .now() + 5), .success)

        let file = UInt32(kFSEventStreamEventFlagItemIsFile)
        let created = file | UInt32(kFSEventStreamEventFlagItemCreated)
        let deleted = file | UInt32(kFSEventStreamEventFlagItemRemoved)
        let moved = file | UInt32(kFSEventStreamEventFlagItemRenamed)
        try FileManager.default.removeItem(at: removed)
        try FileManager.default.moveItem(at: original, to: renamed)
        var burst = [
            FileSystemEvent(path: removed.path, flags: deleted, eventID: 3),
            FileSystemEvent(path: original.path, flags: moved, eventID: 4),
            FileSystemEvent(path: renamed.path, flags: moved, eventID: 5),
            FileSystemEvent(path: marker.path,
                            flags: UInt32(kFSEventStreamEventFlagItemIsDir | kFSEventStreamEventFlagItemInodeMetaMod),
                            eventID: 6)
        ]
        for i in 0..<4_200 {
            let child = scope.appendingPathComponent("burst-\(i)")
            // Most entries stand for temporary files removed by callback time.
            // Keep some real inserts, including a sentinel at the last cursor.
            let exists = i < 32 || i == 4_199
            if exists { try Data([3]).write(to: child) }
            burst.append(FileSystemEvent(path: child.path, flags: exists ? created : deleted, eventID: UInt64(7 + i)))
        }
        let cursor = try XCTUnwrap(burst.last).eventID
        let lastPath = try XCTUnwrap(burst.last).path
        watcher.emit(burst)
        XCTAssertTrue(waitUntil { controller.withStore { $0.record(at: lastPath) != nil } })
        XCTAssertLessThan(controller.currentStatus().processedEventID, cursor)
        XCTAssertFalse(controller.currentStatus().eventQueueCaughtUp)
        install.signal()
        XCTAssertTrue(waitUntil {
            let status = controller.currentStatus()
            return status.eventQueueCaughtUp && status.processedEventID == cursor
        })
        let expected = IndexStore(rootPath: root, records: try independent.scan(root: root).records)
        controller.withStore {
            XCTAssertTrue($0.hasSameContent(as: expected))
            XCTAssertEqual($0.totals(at: scope.path), expected.totals(at: scope.path))
            XCTAssertEqual(activity.report(directory: scope.path, interval: 604_800).net,
                           expected.totals(at: scope.path)!.allocatedSize - before)
        }
        XCTAssertEqual(lock.withLock { scans }, 1, "Replaying exact events must not repeat the completed deep scan")
    }

    func testDeepReplayHonorsRootScanHintForUnreportedDescendant() throws {
        let scope = temporaryDirectory.appendingPathComponent("wide")
        let nested = scope.appendingPathComponent("nested")
        try FileManager.default.createDirectory(at: nested, withIntermediateDirectories: true)
        let silentFile = nested.appendingPathComponent("unreported")
        let sentinel = scope.appendingPathComponent("reported")
        let enumerated = DispatchSemaphore(value: 0)
        let install = DispatchSemaphore(value: 0)
        let lock = NSLock()
        var scans = 0
        var scanner = DirectoryScanner()
        scanner.scanFinishedObserver = {
            let first = lock.withLock {
                scans += 1
                return scans == 1
            }
            if first {
                enumerated.signal()
                _ = install.wait(timeout: .now() + 10)
            }
        }
        let factory = FakeWatcherFactory()
        let controller = makeController(scanner: scanner, factory: factory)
        try controller.start()
        defer {
            install.signal()
            controller.stop()
        }
        let watcher = try XCTUnwrap(factory.watchers.last)
        let mustScan = UInt32(kFSEventStreamEventFlagMustScanSubDirs)
        watcher.emit([FileSystemEvent(path: scope.path, flags: mustScan, eventID: 2)])
        XCTAssertEqual(enumerated.wait(timeout: .now() + 5), .success)
        try Data([1]).write(to: silentFile)
        try Data([2]).write(to: sentinel)
        watcher.emit([
            FileSystemEvent(path: scope.path, flags: mustScan, eventID: 3),
            FileSystemEvent(path: sentinel.path,
                            flags: UInt32(kFSEventStreamEventFlagItemIsFile | kFSEventStreamEventFlagItemCreated),
                            eventID: 4)
        ])
        XCTAssertTrue(waitUntil { controller.withStore { $0.record(at: sentinel.path) != nil } })
        XCTAssertLessThan(controller.currentStatus().processedEventID, 4)
        install.signal()
        XCTAssertTrue(waitUntil {
            let status = controller.currentStatus()
            return status.eventQueueCaughtUp && status.processedEventID == 4
        })
        XCTAssertNotNil(controller.withStore { $0.record(at: silentFile.path) })
        XCTAssertEqual(lock.withLock { scans }, 2)
    }
}

extension RecoveryTransactionTests {
    func testRecoveryPressureHasQuietWindowBackoffAndHardDeadline() {
        var pressure = RecoveryPressure()
        pressure.receive(1023, now: 0)
        XCTAssertFalse(pressure.busy(at: 0))
        pressure.receive(1, now: 0.5)
        XCTAssertTrue(pressure.busy(at: 0.5))
        pressure.invalidate(flags: 2, count: 20, now: 1)
        pressure.deferScan(now: 1)
        XCTAssertEqual(pressure.remaining(at: 1), 7.5)
        for second in 2...181 {
            pressure.receive(3000, now: Double(second))
            pressure.invalidate(flags: 4, count: 3000, now: Double(second))
            if second < 181 { XCTAssertGreaterThan(pressure.remaining(at: Double(second)), 0) }
        }
        XCTAssertEqual(pressure.remaining(at: 181), 0)
        XCTAssertEqual(pressure.lossFlags, 6)
        pressure.beginScan()
        for (step, expected) in [2, 4, 8, 16, 32, 60, 60].enumerated() {
            let now = Double(200 + step * 200)
            pressure.invalidate(flags: 2, count: 1, now: now)
            pressure.deferScan(now: now)
            XCTAssertEqual(pressure.remaining(at: now), Double(expected))
            pressure.beginScan()
        }
        pressure.completed()
        pressure.deferScan(now: 2000)
        XCTAssertEqual(pressure.remaining(at: 2000), 1)
    }

    func testStormDiscardsSupersededIndexAndAccountsOnlyFinalDirectoryDeltas() throws {
        let root = temporaryDirectory!
        let manager = FileManager.default
        let old = root.appendingPathComponent("old")
        let moved = root.appendingPathComponent("moved")
        let transient = root.appendingPathComponent("transient")
        try manager.createDirectory(at: old, withIntermediateDirectories: false)
        try Data(repeating: 1, count: 8192).write(to: old.appendingPathComponent("seed"))
        let baseline = IndexStore(rootPath: root.path, records: try DirectoryScanner().scan(root: root.path).records)
        let before = baseline.totals
        let factory = FakeWatcherFactory()
        let firstFinished = DispatchSemaphore(value: 0), release = DispatchSemaphore(value: 0)
        let lock = NSLock()
        var scans = 0
        var scanner = DirectoryScanner()
        scanner.scanFinishedObserver = {
            let n = lock.withLock { scans += 1; return scans }
            if n == 1 { firstFinished.signal(); _ = release.wait(timeout: .now() + 10) }
        }
        let controller = makeController(scanner: scanner, factory: factory, store: baseline)
        let activity = SpaceActivity(root: root.path)
        controller.observeActivity(activity)
        controller.recoveryPolicy = .init(burst: 512, quietSeconds: 0.35, firstRetry: 0.15, maximumRetry: 1, maximumWait: 15)
        try controller.start()
        defer { release.signal(); controller.stop() }
        let drop = FileSystemEvent(path: root.path, flags: UInt32(kFSEventStreamEventFlagUserDropped), eventID: 10)
        try Data(repeating: 2, count: 65_536).write(to: transient)
        factory.watchers[0].emit([drop])
        guard firstFinished.wait(timeout: .now() + 5) == .success else { return XCTFail("Missing first scan") }
        let interrupted = factory.watchers[1]
        interrupted.emit([drop])
        XCTAssertFalse(controller.currentStatus().eventQueueCaughtUp)
        release.signal()
        XCTAssertTrue(waitUntil { controller.currentStatus().recoveryRetryDelay != nil })
        try manager.removeItem(at: transient)
        try manager.moveItem(at: old, to: moved)
        try Data(repeating: 3, count: 16384).write(to: moved.appendingPathComponent("new"))
        let batch = (0..<1024).map {
            FileSystemEvent(path: root.path + "/bulk-\($0)", flags: UInt32(kFSEventStreamEventFlagItemCreated),
                            eventID: UInt64($0 + 100))
        }
        for turn in 0..<512 {
            interrupted.emit(batch)
            if turn % 8 == 0 { interrupted.emit([drop]) }
        }
        let waiting = controller.currentStatus()
        XCTAssertNotNil(waiting.recoveryRetryDelay)
        XCTAssertTrue(waiting.isRebuilding)
        XCTAssertFalse(waiting.eventQueueCaughtUp)
        XCTAssertEqual(waiting.processedEventID, 1)
        XCTAssertEqual(waiting.recoveryCount, 0)
        XCTAssertEqual(waiting.recoveryEventCount, 0)
        XCTAssertEqual(controller.withStore { $0.totals }, before)
        XCTAssertEqual(activity.report(directory: root.path, interval: 604_800).net, 0)
        XCTAssertTrue(activity.report(directory: root.path, interval: 604_800).gap)
        XCTAssertTrue(waitUntil { controller.currentStatus().eventQueueCaughtUp })
        interrupted.emit([FileSystemEvent(path: root.path, flags: drop.flags, eventID: 999_999)])
        XCTAssertEqual(controller.currentStatus().recoveryCount, 1)
        XCTAssertEqual(lock.withLock { scans }, 2)
        XCTAssertEqual(factory.watchers.count, 3)
        XCTAssertEqual(controller.currentStatus().processedEventID, 1)
        let fresh = IndexStore(rootPath: root.path, records: try DirectoryScanner().scan(root: root.path).records)
        XCTAssertEqual(controller.withStore { $0.records }, fresh.records)
        XCTAssertEqual(controller.withStore { $0.totals }, fresh.totals)
        let after = fresh.totals
        for path in Set(before.keys).union(after.keys) {
            let delta = (after[path]?.allocatedSize ?? 0) - (before[path]?.allocatedSize ?? 0)
            let report = activity.report(directory: path, interval: 604_800)
            XCTAssertEqual(report.net, delta)
            XCTAssertEqual(report.sources[ActivitySource.recovery.rawValue] ?? 0, delta)
        }
        let summary = activity.report(directory: root.path, interval: 604_800)
        XCTAssertEqual(summary.children[old.path], -(before[old.path]?.allocatedSize ?? 0))
        XCTAssertEqual(summary.children[moved.path], after[moved.path]?.allocatedSize)
        XCTAssertNil(summary.children[transient.path])
        XCTAssertTrue(summary.gap)
    }

    func testStormShutdownFencesRetryAndForcesRecoveryWhenReopened() throws {
        let root = temporaryDirectory!
        let factory = FakeWatcherFactory()
        let controller = makeController(scanner: DirectoryScanner(), factory: factory)
        controller.recoveryPolicy = .init(burst: 8, quietSeconds: 0.25, firstRetry: 0.1, maximumRetry: 1, maximumWait: 2)
        let url = root.deletingLastPathComponent().appendingPathComponent("storm-\(UUID()).shidx")
        defer {
            try? FileManager.default.removeItem(at: url)
            try? FileManager.default.removeItem(at: SnapshotStore.deltaURL(for: url))
        }
        try controller.start()
        try controller.saveSnapshot(to: url)
        let lost = FileSystemEvent(path: root.path, flags: UInt32(kFSEventStreamEventFlagKernelDropped), eventID: 30)
        factory.watchers[0].emit(Array(repeating: lost, count: 256))
        XCTAssertTrue(waitUntil { controller.currentStatus().recoveryRetryDelay != nil })
        XCTAssertEqual(factory.watchers.count, 1)
        try Data([1, 2, 3]).write(to: root.appendingPathComponent("missing"))
        try controller.stopForTermination()
        Thread.sleep(forTimeInterval: 0.35)
        XCTAssertFalse(controller.currentStatus().isWatching)
        XCTAssertNil(controller.currentStatus().recoveryRetryDelay)
        XCTAssertEqual(factory.watchers.count, 1)
        let saved = try SnapshotStore().load(from: url, expectedRoot: root.path)
        XCTAssertEqual(saved.lastEventID, 0)
        let restarted = IndexController(rootPath: root.path, store: SnapshotStore().store(from: saved),
                                        savedFSEventsUUID: saved.fsEventsUUID)
        try restarted.start()
        defer { restarted.stop() }
        XCTAssertEqual(restarted.currentStatus().recoveryCount, 1)
        XCTAssertNotNil(restarted.withStore { $0.record(at: root.appendingPathComponent("missing").path) })
    }
}

extension RecoveryTransactionTests {
    func testStormQuietWindowKeepsSingleWatcherAndReplaysChangesAfterScan() throws {
        let root = temporaryDirectory!
        let factory = FakeWatcherFactory()
        let lock = NSLock()
        var scans = 0
        let late = root.appendingPathComponent("late")
        var scanner = DirectoryScanner()
        scanner.scanFinishedObserver = {
            let first = lock.withLock { scans += 1; return scans == 1 }
            guard first else { return }
            do { try Data(repeating: 8, count: 8192).write(to: late) }
            catch { XCTFail("Unable to write a late sample: \(error)") }
            factory.watchers.last?.emit([FileSystemEvent(path: late.path,
                flags: UInt32(kFSEventStreamEventFlagItemCreated | kFSEventStreamEventFlagItemIsFile), eventID: 100_000)])
        }
        let controller = makeController(scanner: scanner, factory: factory)
        let activity = SpaceActivity(root: root.path)
        controller.observeActivity(activity)
        controller.recoveryPolicy = .init(burst: 100, quietSeconds: 0.35, firstRetry: 0.1, maximumRetry: 1, maximumWait: 10)
        try controller.start()
        defer { controller.stop() }
        let initial = controller.withStore { $0.totals(at: root.path)?.allocatedSize ?? 0 }
        let first = factory.watchers[0]
        let loss = FileSystemEvent(path: root.path, flags: UInt32(kFSEventStreamEventFlagUserDropped), eventID: 2)
        first.emit(Array(repeating: loss, count: 128))
        XCTAssertTrue(waitUntil { controller.currentStatus().recoveryRetryDelay != nil })
        let changes = (0..<4096).map {
            FileSystemEvent(path: root.path + "/temporary-\($0)", flags: UInt32(kFSEventStreamEventFlagItemRemoved),
                            eventID: UInt64($0 + 3))
        }
        for i in 0..<256 {
            first.emit(changes)
            if i % 16 == 0 {
                first.emit([loss])
                Thread.sleep(forTimeInterval: 0.03)
            }
        }
        try Data(repeating: 9, count: 4096).write(to: root.appendingPathComponent("unreported"))
        let status = controller.currentStatus()
        XCTAssertTrue(status.isRebuilding)
        XCTAssertFalse(status.eventQueueCaughtUp)
        XCTAssertEqual(status.processedEventID, 1)
        XCTAssertEqual(factory.watchers.count, 1)
        XCTAssertEqual(lock.withLock { scans }, 0)
        XCTAssertTrue(waitUntil { controller.currentStatus().eventQueueCaughtUp })
        XCTAssertNil(controller.currentStatus().recoveryRetryDelay)
        XCTAssertEqual(factory.watchers.count, 2)
        XCTAssertEqual(lock.withLock { scans }, 1)
        XCTAssertEqual(controller.currentStatus().processedEventID, 100_000)
        let fresh = IndexStore(rootPath: root.path, records: try DirectoryScanner().scan(root: root.path).records)
        XCTAssertEqual(controller.withStore { $0.records }, fresh.records)
        let net = try XCTUnwrap(fresh.totals(at: root.path)).allocatedSize - initial
        XCTAssertEqual(activity.report(directory: root.path, interval: 604_800).net, net)
    }

    func testRealWatcherAfterLossAndDirectoryChurnMatchesFreshScan() throws {
        let root = temporaryDirectory!
        let manager = FileManager.default
        let paths = (0..<8).map { root.appendingPathComponent("group-\($0)") }
        for path in paths {
            try manager.createDirectory(at: path, withIntermediateDirectories: false)
            try Data(repeating: 1, count: 4096).write(to: path.appendingPathComponent("old"))
        }
        let controller = IndexController(rootPath: root.path, latency: 0.04)
        let activity = SpaceActivity(root: root.path)
        controller.observeActivity(activity)
        try controller.start()
        defer { controller.stop() }
        let before = controller.withStore { $0.totals }
        let attempts = controller.currentStatus().recoveryCount
        for i in 0..<512 {
            let original = paths[i % paths.count].appendingPathComponent("file-\(i)")
            try Data(repeating: UInt8(truncatingIfNeeded: i), count: (i % 4 + 1) * 4096).write(to: original)
            if i % 3 == 0 { try manager.removeItem(at: original) }
            else if i % 5 == 0 {
                try manager.moveItem(at: original, to: paths[(i + 1) % paths.count].appendingPathComponent("moved-\(i)"))
            }
        }
        for path in paths { try manager.removeItem(at: path.appendingPathComponent("old")) }
        // Only the loss marker is injected. All metadata, normal callbacks
        // and subsequent registration come from the temporary filesystem.
        controller.process([FileSystemEvent(path: root.path, flags: UInt32(kFSEventStreamEventFlagUserDropped),
                                             eventID: FSEventsWatcher.currentEventID())])
        let sentinel = paths[0].appendingPathComponent("after-recovery")
        try Data(repeating: 4, count: 20480).write(to: sentinel)
        XCTAssertTrue(waitUntil { controller.withStore { $0.record(at: sentinel.path) != nil } &&
            controller.currentStatus().eventQueueCaughtUp })
        XCTAssertEqual(controller.currentStatus().recoveryCount, attempts + 1)
        let fresh = IndexStore(rootPath: root.path, records: try DirectoryScanner().scan(root: root.path).records)
        let after = fresh.totals
        let actual = controller.withStore { $0.records }
        let reference = fresh.records
        if let path = Set(actual.keys).union(reference.keys).first(where: { actual[$0] != reference[$0] }) {
            XCTAssertEqual(actual[path], reference[path])
        }
        XCTAssertEqual(controller.withStore { $0.totals }, after)
        for path in Set(before.keys).union(after.keys) {
            let expected = (after[path]?.allocatedSize ?? 0) - (before[path]?.allocatedSize ?? 0)
            let report = activity.report(directory: path, interval: 604_800)
            XCTAssertEqual(report.net, expected)
            XCTAssertTrue(report.gap)
        }
    }
}

extension RecoveryTransactionTests {
    func testStormRegistrationFailureRetriesWithoutAnotherEvent() throws {
        let factory = FakeWatcherFactory()
        factory.failingAttempt = 2
        let controller = makeController(scanner: DirectoryScanner(), factory: factory)
        controller.recoveryPolicy = .init(burst: 4, quietSeconds: 0.1, firstRetry: 0.05)
        try controller.start()
        defer { controller.stop() }
        let file = temporaryDirectory.appendingPathComponent("undelivered")
        try Data([42]).write(to: file)
        let loss = FileSystemEvent(path: temporaryDirectory.path, flags: UInt32(kFSEventStreamEventFlagUserDropped), eventID: 2)
        factory.watchers[0].emit(Array(repeating: loss, count: 5))
        XCTAssertTrue(waitUntil { factory.watchers.count == 3 && controller.currentStatus().eventQueueCaughtUp })
        XCTAssertEqual(controller.currentStatus().recoveryCount, 1)
        XCTAssertNotNil(controller.withStore { $0.record(at: file.path) })
    }

    func testStormShutdownDuringCalibrationFencesCursor() throws {
        let root = temporaryDirectory!
        let factory = FakeWatcherFactory()
        let started = DispatchSemaphore(value: 0)
        let release = DispatchSemaphore(value: 0)
        let finished = DispatchSemaphore(value: 0)
        var scanner = DirectoryScanner()
        scanner.scanStartedObserver = {
            started.signal()
            XCTAssertEqual(release.wait(timeout: .now() + 5), .success)
        }
        let controller = makeController(scanner: scanner, factory: factory)
        let url = root.deletingLastPathComponent().appendingPathComponent("storm-\(UUID()).shidx")
        defer {
            try? FileManager.default.removeItem(at: url)
            try? FileManager.default.removeItem(at: SnapshotStore.deltaURL(for: url))
        }
        try controller.start()
        try controller.saveSnapshot(to: url)
        let transfer = UncheckedTransfer(controller)
        DispatchQueue.global().async {
            XCTAssertFalse(transfer.value.calibrateFully())
            finished.signal()
        }
        XCTAssertEqual(started.wait(timeout: .now() + 5), .success)
        factory.watchers[0].emit([FileSystemEvent(path: root.path, flags: UInt32(kFSEventStreamEventFlagUserDropped), eventID: 2)])
        XCTAssertFalse(controller.currentStatus().eventQueueCaughtUp)
        try controller.stopForTermination()
        // The recovery scan has started beside the cancelled segment.
        release.signal()
        release.signal()
        XCTAssertEqual(finished.wait(timeout: .now() + 5), .success)
        let saved = try SnapshotStore().load(from: url, expectedRoot: root.path)
        XCTAssertEqual(saved.lastEventID, 0)
    }
}

extension RecoveryTransactionTests {
    func testStormScanFailureRetriesAfterRootReturnsWithoutAnotherHint() throws {
        let root = temporaryDirectory!
        let manager = FileManager.default
        let factory = FakeWatcherFactory()
        let controller = makeController(scanner: DirectoryScanner(), factory: factory)
        controller.recoveryPolicy = .init(firstRetry: 0.3)
        try controller.start()
        defer { controller.stop() }
        try manager.removeItem(at: root)
        factory.watchers[0].emit([FileSystemEvent(path: root.path, flags: UInt32(kFSEventStreamEventFlagRootChanged), eventID: 3)])
        XCTAssertTrue(waitUntil { controller.currentStatus().recoveryRetryDelay != nil })
        XCTAssertFalse(controller.currentStatus().eventQueueCaughtUp)
        XCTAssertEqual(controller.currentStatus().recoveryCount, 0)
        try manager.createDirectory(at: root, withIntermediateDirectories: false)
        let newFile = root.appendingPathComponent("new")
        try Data([42]).write(to: newFile)
        XCTAssertTrue(waitUntil { controller.currentStatus().eventQueueCaughtUp })
        XCTAssertEqual(controller.currentStatus().recoveryCount, 1)
        XCTAssertNotNil(controller.withStore { $0.record(at: newFile.path) })
    }
}

extension RecoveryTransactionTests {
    // Exercise the OS coverage-loss path without overflowing a machine-wide
    // journal. Replacing the watched root produces a real WatchRoot event.
    func testRealWatcherRootReplacementDuringBurst() throws {
        let base = temporaryDirectory!.resolvingSymlinksInPath()
        let root = base.appendingPathComponent("live")
        let next = base.appendingPathComponent("replacement")
        let manager = FileManager.default
        for dir in [root, next] { try manager.createDirectory(at: dir, withIntermediateDirectories: false) }
        let data = Data(repeating: 3, count: 8192)
        try data.write(to: root.appendingPathComponent("before"))
        let controller = IndexController(rootPath: root.path, latency: 0.04)
        controller.recoveryPolicy = .init(burst: 64, quietSeconds: 0.5, firstRetry: 0.2, maximumRetry: 1, maximumWait: 5)
        let activity = SpaceActivity(root: root.path)
        controller.observeActivity(activity)
        try controller.start()
        defer { controller.stop() }
        let baseline = controller.withStore { $0.totals(at: root.path)!.allocatedSize }
        let attempts = controller.currentStatus().recoveryCount
        for n in 0..<256 {
            try data.write(to: root.appendingPathComponent("old-\(n)"))
            try data.write(to: next.appendingPathComponent("new-\(n)"))
        }
        try manager.moveItem(at: root, to: base.appendingPathComponent("previous"))
        try manager.moveItem(at: next, to: root)
        for n in 0..<128 { try manager.removeItem(at: root.appendingPathComponent("new-\(n)")) }
        guard waitUntil(condition: {
            let status = controller.currentStatus()
            return status.recoveryCount > attempts && status.eventQueueCaughtUp
        }) else { return XCTFail("WatchRoot did not recover the replaced directory") }
        let marker = root.appendingPathComponent("after")
        try data.write(to: marker)
        XCTAssertTrue(waitUntil { controller.withStore { $0.record(at: marker.path) != nil } &&
            controller.currentStatus().eventQueueCaughtUp })
        let fresh = IndexStore(rootPath: root.path, records: try DirectoryScanner().scan(root: root.path).records)
        let actual = controller.withStore { $0.records }
        XCTAssertTrue(actual == fresh.records)
        XCTAssertEqual(controller.withStore { $0.totals }, fresh.totals)
        XCTAssertEqual(controller.currentStatus().recoveryCount, attempts + 1)
        let report = activity.report(directory: root.path, interval: 604_800)
        XCTAssertTrue(report.gap)
        XCTAssertEqual(report.net, fresh.totals(at: root.path)!.allocatedSize - baseline)
    }
}
