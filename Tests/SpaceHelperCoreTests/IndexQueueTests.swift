import XCTest
@testable import SpaceHelperCore

final class IndexQueueTests: XCTestCase {
    private let queue = IndexQueue(label: "index-queue-tests", qos: .utility)

    private func onThread(_ body: @escaping () -> Void) -> DispatchSemaphore {
        let done = DispatchSemaphore(value: 0)
        Thread.detachNewThread { body(); done.signal() }
        return done
    }

    /// Returns once the read is waiting for the running work.
    private func waitForReader(_ body: @escaping () -> Void) -> DispatchSemaphore {
        let done = onThread { self.queue.read(body) }
        while !queue.hasWaitingReads { usleep(200) }
        return done
    }


    func testPageReadsRemainAvailableDuringInlineDirectoryEnumeration() throws {
        let root = FileManager.default.temporaryDirectory.resolvingSymlinksInPath().appendingPathComponent(UUID().uuidString)
        let folder = root.appendingPathComponent("folder")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = IndexStore(rootPath: root.path, records: try DirectoryScanner().scan(root: root.path).records)
        let file = folder.appendingPathComponent("new")
        try Data([1, 2, 3]).write(to: file)

        let entered = DispatchSemaphore(value: 0), resume = DispatchSemaphore(value: 0)
        var scanner = DirectoryScanner()
        scanner.inlineReadStartedObserver = { path in
            guard path == folder.path else { return }
            entered.signal()
            XCTAssertEqual(resume.wait(timeout: .now() + 10), .success)
        }
        let controller = IndexController(rootPath: root.path, store: store, scanner: scanner)
        defer { controller.stop() }
        let writer = onThread {
            controller.process([FileSystemEvent(path: folder.path, flags: 0, eventID: 1)])
        }
        XCTAssertEqual(entered.wait(timeout: .now() + 4), .success)
        let reader = onThread {
            controller.withPresentationStore { index, status in
                XCTAssertNil(index.record(at: file.path))
                XCTAssertTrue(index.directoryContents(at: folder.path).isEmpty)
                XCTAssertGreaterThan(status.pendingEventCount, 0)
            }
        }
        let result = reader.wait(timeout: .now() + 2)
        resume.signal()
        XCTAssertEqual(writer.wait(timeout: .now() + 4), .success)
        XCTAssertEqual(result, .success)
        XCTAssertEqual(controller.withStore { $0.record(at: file.path)?.logicalSize }, 3)
    }

    func testCancelledReadOpportunityNeverBlocksWriterOrStealsTheNextOpening() async throws {
        let started = DispatchSemaphore(value: 0), release = DispatchSemaphore(value: 0)
        let worker = onThread { self.queue.sync { started.signal(); _ = release.wait(timeout: .now() + 5) } }
        XCTAssertEqual(started.wait(timeout: .now() + 3), .success)
        defer { release.signal() }
        let cancelled = Task { try await self.queue.waitForReadOpportunity() }
        for _ in 0..<500 where !queue.hasWaitingReads { try await Task.sleep(for: .milliseconds(2)) }
        XCTAssertTrue(queue.hasWaitingReads)
        cancelled.cancel()
        do { try await cancelled.value; XCTFail("cancelled request was admitted") } catch is CancellationError {}
        XCTAssertFalse(queue.hasWaitingReads)
        let next = Task { try await self.queue.waitForReadOpportunity() }
        for _ in 0..<500 where !queue.hasWaitingReads { try await Task.sleep(for: .milliseconds(2)) }
        XCTAssertTrue(queue.hasWaitingReads)
        release.signal()
        try await next.value
        XCTAssertEqual(worker.wait(timeout: .now() + 2), .success)
        XCTAssertFalse(queue.hasWaitingReads)
    }

    func testReadOpportunityWaitsForAlreadyAdmittedReader() async throws {
        let started = DispatchSemaphore(value: 0), release = DispatchSemaphore(value: 0)
        let reader = onThread { self.queue.read { started.signal(); _ = release.wait(timeout: .now() + 5) } }
        XCTAssertEqual(started.wait(timeout: .now() + 3), .success)
        defer { release.signal() }
        let next = Task { try await self.queue.waitForReadOpportunity() }
        for _ in 0..<500 where !queue.hasWaitingReads { try await Task.sleep(for: .milliseconds(2)) }
        XCTAssertTrue(queue.hasWaitingReads)
        release.signal()
        try await next.value
        XCTAssertEqual(reader.wait(timeout: .now() + 2), .success)
        XCTAssertFalse(queue.hasWaitingReads)
    }

    func testReadsRunWhileWorkOnlyReads() {
        queue.sync {
            var isRead = false
            let done = waitForReader { isRead = true }
            XCTAssertFalse(isRead)
            // Would time out if the read had to wait for the end of the work.
            queue.readable { XCTAssertEqual(done.wait(timeout: .now() + 10), .success) }
            XCTAssertTrue(isRead)
        }
    }

    func testPauseAdmitsWaitingReadsAndWaitsForThem() {
        queue.sync {
            var isRead = false
            let done = waitForReader { usleep(20_000); isRead = true }
            XCTAssertFalse(isRead)
            usleep(6_000)
            queue.pause()
            XCTAssertTrue(isRead)
            XCTAssertEqual(done.wait(timeout: .now() + 10), .success)
        }
    }

    func testPausesLeaveTheWorkItsShareOfTime() {
        queue.sync {
            usleep(6_000)
            let first = waitForReader { usleep(200_000) }
            queue.pause()
            XCTAssertEqual(first.wait(timeout: .now() + 10), .success)
            var isRead = false
            let second = waitForReader { isRead = true }
            queue.pause()
            XCTAssertFalse(isRead)
            usleep(250_000)
            queue.pause()
            XCTAssertTrue(isRead)
            XCTAssertEqual(second.wait(timeout: .now() + 10), .success)
        }
    }

    func testReadsDoNotWaitForQueuedWork() {
        let started = DispatchSemaphore(value: 0), release = DispatchSemaphore(value: 0)
        var finished = 0
        queue.async { started.signal(); release.wait(); finished += 1 }
        started.wait()
        for _ in 0..<200 { queue.async { usleep(1_000); finished += 1 } }
        var seen = 0
        let done = waitForReader { seen = finished }
        release.signal()
        XCTAssertEqual(done.wait(timeout: .now() + 10), .success)
        XCTAssertLessThan(seen, 5)
        queue.sync { XCTAssertEqual(finished, 201) }
    }

    func testErrorsLeaveTheQueueOpen() {
        struct Failure: Error {}
        XCTAssertThrowsError(try queue.sync { throw Failure() })
        XCTAssertThrowsError(try queue.read { throw Failure() })
        XCTAssertThrowsError(try queue.sync { try queue.readable { throw Failure() } })
        XCTAssertEqual(queue.read { 1 }, 1)
        XCTAssertEqual(queue.sync { 2 }, 2)
    }

    /// Constant reads and constant work both make progress, and never overlap
    /// unless the work allows it.
    func testReadsAndWorkExcludeEachOther() {
        var first = 0, second = 0, isReading = false
        let work = onThread {
            for index in 0..<4_000 {
                self.queue.sync {
                    first += 1
                    if index.isMultiple(of: 40) { usleep(5_500) }
                    if index.isMultiple(of: 3) { self.queue.pause() }
                    second += 1
                    if index.isMultiple(of: 5) {
                        self.queue.readable { XCTAssertEqual(first, second) }
                    }
                }
            }
        }
        let readers = (0..<4).map { _ in
            onThread {
                for _ in 0..<1_000 {
                    self.queue.read {
                        // A read admitted by `pause` can see the first half only.
                        XCTAssertTrue(first == second || first == second + 1)
                        XCTAssertFalse(isReading)
                        isReading = true
                        isReading = false
                    }
                }
            }
        }
        for done in readers + [work] { XCTAssertEqual(done.wait(timeout: .now() + 60), .success) }
        XCTAssertEqual(first, 4_000)
    }
}

final class ConcurrentReadTests: XCTestCase {
    /// Browses, searches and reads totals while bursts of changes are applied.
    /// Every answer has to belong to a complete state of the index.
    func testPresentationReadsDuringLargeBatches() throws {
        let folder = FileManager.default.temporaryDirectory.resolvingSymlinksInPath().appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: folder) }
        let root = folder.appendingPathComponent("root")
        let names = (0..<24).map { "folder-\($0)" }
        for name in names {
            let directory = root.appendingPathComponent(name)
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            for file in 0..<40 { try Data(count: 1).write(to: directory.appendingPathComponent("file-\(file)")) }
        }
        let url = folder.appendingPathComponent("index.shidx")
        let snapshots = SnapshotStore()
        let scanned = IndexStore(rootPath: root.path, records: try DirectoryScanner().scan(root: root.path).records)
        try snapshots.save(snapshots.makeSnapshot(from: scanned, fsEventsUUID: nil), to: url)
        // A mapped base makes both sides decode names and build child lookups.
        let store = try snapshots.store(from: snapshots.load(from: url, expectedRoot: root.path))
        let controller = IndexController(rootPath: root.path, store: store)
        let activity = SpaceActivity(root: root.path)
        controller.observeActivity(activity)

        let lock = NSLock()
        var isRunning = true, reads = 0
        let group = DispatchGroup()
        for reader in 0..<3 {
            DispatchQueue.global(qos: .userInitiated).async(group: group) {
                var round = reader
                while lock.withLock({ isRunning }) {
                    round += 1
                    let directory = root.appendingPathComponent(names[round % names.count]).path
                    controller.withPresentationStore { store, status in
                        let rows = store.directoryContents(at: directory)
                        XCTAssertEqual(Set(rows.map(\.id)).count, rows.count)
                        XCTAssertEqual(store.totals(at: directory)?.allocatedSize,
                                       rows.reduce(0) { $0 + Int64($1.metadata.allocatedSize) })
                        XCTAssertEqual(store.totals(at: root.path)?.allocatedSize,
                                       names.reduce(0) { $0 + (store.totals(at: root.path + "/" + $1)?.allocatedSize ?? 0) })
                        if round.isMultiple(of: 7) { _ = store.activeNameSearch("file-\(round % 40)") }
                        // The next search creates the names again.
                        if round.isMultiple(of: 11) { store.releaseNameSearchResources() }
                        if round.isMultiple(of: 5) { _ = store.trackDirectoryPage(at: directory) }
                        _ = store.activityDirectoryRows([directory])
                        XCTAssertGreaterThanOrEqual(status.pendingEventCount, 0)
                    }
                    _ = controller.presentationState(includeStatus: true)
                    lock.withLock { reads += 1 }
                }
            }
        }
        var eventID: UInt64 = 1
        for round in 0..<30 {
            var events: [FileSystemEvent] = []
            for (index, name) in names.enumerated() {
                for file in 0..<40 {
                    let path = root.appendingPathComponent(name).appendingPathComponent("file-\(file)")
                    if (file + index + round).isMultiple(of: 4) { try? FileManager.default.removeItem(at: path) }
                    else { try Data(count: 1 + (file * round * 977) % 30_000).write(to: path) }
                    eventID += 1
                    events.append(FileSystemEvent(path: path.path, flags: 0, eventID: eventID))
                }
            }
            controller.process(events)
        }
        lock.withLock { isRunning = false }
        XCTAssertEqual(group.wait(timeout: .now() + 60), .success)
        XCTAssertGreaterThan(reads, 30)
        let expected = IndexStore(rootPath: root.path, records: try DirectoryScanner().scan(root: root.path).records)
        XCTAssertTrue(controller.withStore { $0.records } == expected.records)
        XCTAssertEqual(controller.withStore { $0.totals }, expected.totals)
        controller.stop()
    }

    /// A long batch has left the journal, but it is not finished yet.
    func testReadsDuringABatchReportItsEventsAsPending() throws {
        let root = FileManager.default.temporaryDirectory.resolvingSymlinksInPath().appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let controller = IndexController(rootPath: root.path, store: IndexStore(rootPath: root.path,
            records: try DirectoryScanner().scan(root: root.path).records))
        defer { controller.stop() }
        let paths = try (1...2000).map { index in
            let path = root.appendingPathComponent("file-\(index)")
            try Data(count: 1).write(to: path)
            return path.path
        }
        let lock = NSLock()
        var isRunning = true, readsDuringBatch = 0
        let reader = DispatchGroup()
        DispatchQueue.global(qos: .userInitiated).async(group: reader) {
            while lock.withLock({ isRunning }) {
                XCTAssertFalse(controller.hasInitialPreview)
                let (count, status) = controller.withPresentationStore { ($0.recordCount, $1) }
                if count > 1, count <= paths.count { XCTAssertEqual(status.pendingEventCount, paths.count) }
                if status.pendingEventCount > 0 {
                    XCTAssertEqual(status.pendingEventCount, paths.count)
                    lock.withLock { readsDuringBatch += 1 }
                }
            }
        }
        // A busy computer may not run the reader during the first batch.
        for round in 0..<100 where lock.withLock({ readsDuringBatch == 0 }) {
            controller.process(paths.enumerated().map {
                FileSystemEvent(path: $1, flags: 0, eventID: UInt64(round * paths.count + $0 + 1))
            })
        }
        lock.withLock { isRunning = false }
        XCTAssertEqual(reader.wait(timeout: .now() + 60), .success)
        XCTAssertGreaterThan(readsDuringBatch, 0)
        XCTAssertEqual(controller.currentStatus().pendingEventCount, 0)
    }
}

extension IndexQueueTests {
    func testPreloadCountsReadersStillAdmittedAtClose() {
        queue.sync {
            XCTAssertEqual(queue.readableCountingDrain { 0 }.readers, 0)
            let entered = DispatchSemaphore(value: 0)
            let done = waitForReader {
                entered.signal()
                Thread.sleep(forTimeInterval: 0.1)
            }
            let sample = queue.readableCountingDrain {
                XCTAssertEqual(entered.wait(timeout: .now() + 2), .success)
                return 42
            }
            XCTAssertEqual(sample.value, 42)
            XCTAssertEqual(sample.readers, 1)
            XCTAssertEqual(done.wait(timeout: .now() + 2), .success)
            XCTAssertEqual(queue.readableCountingDrain { 0 }.readers, 0)
        }
    }
}
