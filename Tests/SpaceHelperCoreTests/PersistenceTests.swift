import XCTest
import os
@testable import SpaceHelperCore

final class PersistenceTests: XCTestCase {
    private var temporaryDirectory: URL!
    private let snapshots = SnapshotStore()

    override func setUpWithError() throws {
        temporaryDirectory = FileManager.default.temporaryDirectory
            .appendingPathComponent("space-helper-persistence-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: temporaryDirectory, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        if let temporaryDirectory {
            try? FileManager.default.removeItem(at: temporaryDirectory)
        }
    }

    func testChangesAreCoalescedIntoBackgroundSnapshot() throws {
        let snapshotURL = temporaryDirectory.deletingLastPathComponent().appendingPathComponent("scheduled-\(UUID().uuidString).shidx")
        defer { try? FileManager.default.removeItem(at: snapshotURL) }
        let controller = IndexController(rootPath: temporaryDirectory.path)
        try controller.start()
        controller.configurePersistence(at: snapshotURL, options: PersistenceOptions(interval: 0.1, overlayLimit: 1000))
        XCTAssertTrue(waitUntil { FileManager.default.fileExists(atPath: snapshotURL.path) })
        let file = temporaryDirectory.appendingPathComponent("scheduled.txt")
        try Data("scheduled".utf8).write(to: file)
        controller.process([FileSystemEvent(path: file.path, flags: 0x100, eventID: 1)])
        XCTAssertTrue(waitUntil { self.snapshotContains(file.path, at: snapshotURL) })
        Thread.sleep(forTimeInterval: 0.3)
        let savedAt = try XCTUnwrap(FileManager.default.attributesOfItem(atPath: snapshotURL.path)[.modificationDate] as? Date)
        Thread.sleep(forTimeInterval: 0.3)
        let unchangedAt = try XCTUnwrap(FileManager.default.attributesOfItem(atPath: snapshotURL.path)[.modificationDate] as? Date)
        XCTAssertEqual(savedAt, unchangedAt)
        controller.stop()
    }

    func testOverlayLimitTriggersSaveDespiteLongInterval() throws {
        let snapshotURL = temporaryDirectory.deletingLastPathComponent().appendingPathComponent("limited-\(UUID().uuidString).shidx")
        defer { try? FileManager.default.removeItem(at: snapshotURL) }
        let controller = IndexController(rootPath: temporaryDirectory.path)
        try controller.start()
        controller.configurePersistence(at: snapshotURL, options: PersistenceOptions(interval: 60, overlayLimit: 1))
        XCTAssertTrue(waitUntil { FileManager.default.fileExists(atPath: snapshotURL.path) })
        let file = temporaryDirectory.appendingPathComponent("limited.txt")
        try Data("limited".utf8).write(to: file)
        controller.process([FileSystemEvent(path: file.path, flags: 0x100, eventID: 1)])
        XCTAssertTrue(waitUntil(timeout: 2) { self.snapshotContains(file.path, at: snapshotURL) })
        controller.stop()
    }

    func testInitialSaveDelayAllowsReadBeforeFirstPersist() throws {
        let snapshotURL = temporaryDirectory.deletingLastPathComponent().appendingPathComponent("delayed-\(UUID().uuidString).shidx")
        defer { try? FileManager.default.removeItem(at: snapshotURL) }
        let controller = IndexController(rootPath: temporaryDirectory.path)
        try controller.start()
        controller.configurePersistence(at: snapshotURL, options: PersistenceOptions(interval: 60, initialSaveDelay: 0.2))
        XCTAssertFalse(FileManager.default.fileExists(atPath: snapshotURL.path))
        XCTAssertEqual(controller.withStore { $0.recordCount }, 1)
        XCTAssertFalse(FileManager.default.fileExists(atPath: snapshotURL.path))
        XCTAssertTrue(waitUntil { FileManager.default.fileExists(atPath: snapshotURL.path) }, "\(controller.currentStatus())")
        controller.stop()
    }

    func testActivityBeforeInitialSaveDoesNotPostponeDeadlineIndefinitely() throws {
        let snapshotURL = temporaryDirectory.deletingLastPathComponent().appendingPathComponent("delayed-activity-\(UUID().uuidString).shidx")
        defer { try? FileManager.default.removeItem(at: snapshotURL) }
        let controller = IndexController(rootPath: temporaryDirectory.path)
        try controller.start()
        controller.configurePersistence(at: snapshotURL, options: PersistenceOptions(interval: 60, initialSaveDelay: 0.2))
        for eventID in 1...20 {
            controller.process([FileSystemEvent(path: temporaryDirectory.path, flags: 0, eventID: UInt64(eventID))])
            Thread.sleep(forTimeInterval: 0.005)
        }
        XCTAssertTrue(waitUntil(timeout: 2) { FileManager.default.fileExists(atPath: snapshotURL.path) }, "\(controller.currentStatus())")
        controller.stop()
    }

    func testRestartedControllerDoesNotRewriteSnapshotBeforeInterval() throws {
        let file = temporaryDirectory.appendingPathComponent("initial.txt")
        try Data("initial".utf8).write(to: file)
        let store = IndexStore(rootPath: temporaryDirectory.path, records: try DirectoryScanner().scan(root: temporaryDirectory.path).records)
        let snapshotURL = temporaryDirectory.deletingLastPathComponent().appendingPathComponent("restart-save-\(UUID().uuidString).shidx")
        defer { try? FileManager.default.removeItem(at: snapshotURL) }
        let snapshots = SnapshotStore()
        try snapshots.save(snapshots.makeSnapshot(from: store, fsEventsUUID: nil), to: snapshotURL)
        let restored = snapshots.store(from: try snapshots.load(from: snapshotURL))
        let controller = IndexController(rootPath: temporaryDirectory.path, store: restored)
        controller.configurePersistence(at: snapshotURL, options: PersistenceOptions(interval: 60))
        let added = temporaryDirectory.appendingPathComponent("added.txt")
        try Data("added".utf8).write(to: added)
        controller.process([FileSystemEvent(path: added.path, flags: 0x100, eventID: 1)])
        Thread.sleep(forTimeInterval: 0.5)
        XCTAssertEqual(controller.currentStatus().completedSaveCount, 0)
        controller.stop()
    }

    func testStopFlushesDirtySnapshot() throws {
        let snapshotURL = temporaryDirectory.deletingLastPathComponent().appendingPathComponent("stopped-\(UUID().uuidString).shidx")
        defer { try? FileManager.default.removeItem(at: snapshotURL) }
        let controller = IndexController(rootPath: temporaryDirectory.path)
        try controller.start()
        controller.configurePersistence(at: snapshotURL, options: PersistenceOptions(interval: 60, overlayLimit: 1000))
        XCTAssertTrue(waitUntil { FileManager.default.fileExists(atPath: snapshotURL.path) })
        let file = temporaryDirectory.appendingPathComponent("stopped.txt")
        try Data("stopped".utf8).write(to: file)
        controller.process([FileSystemEvent(path: file.path, flags: 0x100, eventID: 1)])
        controller.stop()
        XCTAssertTrue(snapshotContains(file.path, at: snapshotURL))
    }

    func testChangesAndQueriesDuringAsyncSaveConvergeInMemoryAndOnDisk() throws {
        for index in 0..<5000 {
            try Data(repeating: 1, count: 64).write(to: temporaryDirectory.appendingPathComponent("initial-\(index).txt"))
        }
        let scanner = DirectoryScanner()
        let store = IndexStore(rootPath: temporaryDirectory.path, records: try scanner.scan(root: temporaryDirectory.path).records)
        // A 50 ms poll can miss the entire save. Hold just the first
        // staging write after the owner has frozen its checkpoint.
        let entered = DispatchSemaphore(value: 0), release = DispatchSemaphore(value: 0)
        let first = OSAllocatedUnfairLock(initialState: true)
        let space = CheckpointSpace { directory in
            if first.withLock({ pending in defer { pending = false }; return pending }) {
                entered.signal()
                if release.wait(timeout: .now() + 15) == .timedOut { return 0 }
            }
            return nil
        }
        defer { release.signal() }
        let controller = IndexController(rootPath: temporaryDirectory.path, store: store, snapshotStore: SnapshotStore(space: space))
        let snapshotURL = temporaryDirectory.deletingLastPathComponent().appendingPathComponent("concurrent-\(UUID().uuidString).shidx")
        defer { try? FileManager.default.removeItem(at: snapshotURL) }
        controller.configurePersistence(at: snapshotURL, options: PersistenceOptions(interval: 0.1))
        XCTAssertEqual(entered.wait(timeout: .now() + 10), .success)
        XCTAssertTrue(controller.currentStatus().isSaving)

        let results = controller.withStore { $0.search("initial-1") }
        XCTAssertFalse(results.isEmpty)
        XCTAssertLessThan(controller.currentStatus().lastReadQueueWaitMilliseconds, 500)
        try Data(repeating: 7, count: 1024).write(to: temporaryDirectory.appendingPathComponent("initial-1.txt"))
        controller.process([FileSystemEvent(path: temporaryDirectory.appendingPathComponent("initial-1.txt").path, flags: 0x1000, eventID: 1001)])
        try FileManager.default.moveItem(
            at: temporaryDirectory.appendingPathComponent("initial-2.txt"),
            to: temporaryDirectory.appendingPathComponent("moved-during-save.txt")
        )
        controller.process([
            FileSystemEvent(path: temporaryDirectory.appendingPathComponent("initial-2.txt").path, flags: 0x800, eventID: 1002),
            FileSystemEvent(path: temporaryDirectory.appendingPathComponent("moved-during-save.txt").path, flags: 0x800, eventID: 1003),
        ])
        try FileManager.default.removeItem(at: temporaryDirectory.appendingPathComponent("initial-3.txt"))
        controller.process([FileSystemEvent(path: temporaryDirectory.appendingPathComponent("initial-3.txt").path, flags: 0x200, eventID: 1004)])
        release.signal()
        for index in 0..<100 {
            let file = temporaryDirectory.appendingPathComponent("during-save-\(index).txt")
            try Data(repeating: 2, count: 128).write(to: file)
            controller.process([FileSystemEvent(path: file.path, flags: 0x100, eventID: UInt64(index + 1))])
        }
        XCTAssertTrue(waitUntil(timeout: 15) { controller.currentStatus().completedSaveCount >= 1 })
        XCTAssertEqual(store.recordCount, 5100)
        XCTAssertGreaterThan(store.mappedByteCount, 0)
        XCTAssertTrue(waitUntil(timeout: 15) {
            let status = controller.currentStatus()
            return !status.isSaving && !status.isSavePending && status.completedSaveCount >= 2
        })
        let status = controller.currentStatus()
        XCTAssertGreaterThan(status.lastSaveWriteMilliseconds, 0)
        XCTAssertGreaterThan(status.lastSaveMapMilliseconds, 0)
        print("ASYNC_SAVE read_wait_ms=\(status.lastReadQueueWaitMilliseconds) read_ms=\(status.lastReadDurationMilliseconds) write_ms=\(status.lastSaveWriteMilliseconds) map_ms=\(status.lastSaveMapMilliseconds) publish_wait_ms=\(status.lastSavePublishQueueWaitMilliseconds) publish_ms=\(status.lastSavePublishDurationMilliseconds) saves=\(status.completedSaveCount)")

        let fresh = IndexStore(rootPath: temporaryDirectory.path, records: try scanner.scan(root: temporaryDirectory.path).records)
        XCTAssertEqual(store.records, fresh.records)
        XCTAssertEqual(store.totals, fresh.totals)
        let persisted = try snapshots.store(from: snapshots.load(from: snapshotURL))
        XCTAssertEqual(persisted.records, fresh.records)
        XCTAssertEqual(persisted.totals, fresh.totals)
        controller.stop()
    }

    func testSaveFailurePreservesPreviousSnapshotAndExplicitSaveRecovers() throws {
        let original = temporaryDirectory.appendingPathComponent("original.txt")
        try Data("original".utf8).write(to: original)
        let scanner = DirectoryScanner()
        let store = IndexStore(rootPath: temporaryDirectory.path, records: try scanner.scan(root: temporaryDirectory.path).records)
        let snapshotURL = temporaryDirectory.deletingLastPathComponent().appendingPathComponent("recoverable-\(UUID().uuidString).shidx")
        defer { try? FileManager.default.removeItem(at: snapshotURL) }
        let controller = IndexController(rootPath: temporaryDirectory.path, store: store)
        controller.configurePersistence(at: snapshotURL, options: PersistenceOptions(interval: 0.1))
        XCTAssertTrue(waitUntil { self.snapshotContains(original.path, at: snapshotURL) })

        let first = temporaryDirectory.appendingPathComponent("first.txt")
        try Data("first".utf8).write(to: first)
        controller.process([FileSystemEvent(path: first.path, flags: 0x100, eventID: 1)])
        XCTAssertTrue(waitUntil { self.snapshotContains(first.path, at: snapshotURL) })

        let invalidURL = temporaryDirectory.deletingLastPathComponent().appendingPathComponent(String(repeating: "x", count: 5000))
        controller.configurePersistence(at: invalidURL, options: PersistenceOptions(interval: 0.1))
        let second = temporaryDirectory.appendingPathComponent("second.txt")
        try Data("second".utf8).write(to: second)
        controller.process([FileSystemEvent(path: second.path, flags: 0x100, eventID: 2)])
        XCTAssertTrue(waitUntil { controller.currentStatus().lastError != nil })
        XCTAssertTrue(snapshotContains(first.path, at: snapshotURL))
        XCTAssertFalse(snapshotContains(second.path, at: snapshotURL))

        try controller.saveSnapshot(to: snapshotURL)
        XCTAssertTrue(snapshotContains(second.path, at: snapshotURL))
        controller.stop()
    }

    func testStoppedCalibrationCannotInstallOrClearItsSuccessor() throws {
        let root = try XCTUnwrap(temporaryDirectory)
        let file = root.appendingPathComponent("value")
        try Data("old".utf8).write(to: file)
        let store = IndexStore(rootPath: root.path, records: try DirectoryScanner().scan(root: root.path).records)
        let original = store.records
        let first = OSAllocatedUnfairLock(initialState: true)
        let entered = DispatchSemaphore(value: 0)
        let releaseFirst = DispatchSemaphore(value: 0), releaseNext = DispatchSemaphore(value: 0)
        let scanner = DirectoryScanner(excludedPaths: [], scanStartedObserver: {
            let release = first.withLock { isFirst in
                defer { isFirst = false }
                return isFirst ? releaseFirst : releaseNext
            }
            entered.signal()
            _ = release.wait(timeout: .now() + 10)
        }, scanFinishedObserver: nil)
        let controller = IndexController(rootPath: root.path, store: store, scanner: scanner)
        defer { releaseFirst.signal(); releaseNext.signal(); controller.stop() }
        try Data("new value".utf8).write(to: file)
        let stopped = expectation(description: "stopped scan returned")
        DispatchQueue.global(qos: .utility).async {
            defer { stopped.fulfill() }
            guard case .segment(let result) = controller.calibrateSegment() else { return XCTFail("The scan did not run") }
            XCTAssertFalse(result.installed)
            XCTAssertNil(result.error)
        }
        XCTAssertEqual(entered.wait(timeout: .now() + 5), .success)
        controller.stop()

        let completed = expectation(description: "successor installed")
        DispatchQueue.global(qos: .utility).async {
            defer { completed.fulfill() }
            XCTAssertTrue(controller.calibrateFully())
        }
        XCTAssertEqual(entered.wait(timeout: .now() + 5), .success)
        releaseFirst.signal()
        wait(for: [stopped], timeout: 5)
        XCTAssertEqual(controller.withStore { $0.records }, original)
        releaseNext.signal()
        wait(for: [completed], timeout: 5)
        XCTAssertEqual(store.record(at: file.path), try DirectoryScanner().metadata(at: file.path))
    }

    func testBackgroundRebuildAllowsQueriesAndChangesBeforeInstall() throws {
        for index in 0..<20000 {
            try Data(repeating: 1, count: 64).write(to: temporaryDirectory.appendingPathComponent("initial-\(index).txt"))
        }
        let scanner = DirectoryScanner()
        let store = IndexStore(rootPath: temporaryDirectory.path, records: try scanner.scan(root: temporaryDirectory.path).records)
        let snapshotURL = temporaryDirectory.deletingLastPathComponent().appendingPathComponent("rebuild-\(UUID().uuidString).shidx")
        defer { try? FileManager.default.removeItem(at: snapshotURL) }
        let started = DispatchSemaphore(value: 0), resume = DispatchSemaphore(value: 0)
        let paused = DirectoryScanner(excludedPaths: [], scanStartedObserver: {
            started.signal()
            _ = resume.wait(timeout: .now() + 15)
        }, scanFinishedObserver: nil)
        let controller = IndexController(rootPath: temporaryDirectory.path, store: store, scanner: paused)
        controller.configurePersistence(at: snapshotURL, options: PersistenceOptions(interval: 0.1))
        XCTAssertTrue(waitUntil {
            let status = controller.currentStatus()
            return !status.isSaving && !status.isSavePending && status.completedSaveCount >= 1
        })

        let rebuildGroup = DispatchGroup()
        rebuildGroup.enter()
        DispatchQueue.global(qos: .utility).async {
            XCTAssertTrue(controller.calibrateFully())
            rebuildGroup.leave()
        }
        XCTAssertEqual(started.wait(timeout: .now() + 10), .success)
        XCTAssertFalse(controller.currentStatus().isRebuilding)
        let results = controller.withStore { $0.search("initial-1") }
        XCTAssertFalse(results.isEmpty)
        XCTAssertLessThan(controller.currentStatus().lastReadQueueWaitMilliseconds, 500)

        let added = temporaryDirectory.appendingPathComponent("added-during-rebuild.txt")
        try Data("during-rebuild".utf8).write(to: added)
        controller.process([FileSystemEvent(path: added.path, flags: 0x100, eventID: 2001)])
        resume.signal()
        XCTAssertEqual(rebuildGroup.wait(timeout: .now() + 15), .success)
        let fresh = IndexStore(rootPath: temporaryDirectory.path, records: try scanner.scan(root: temporaryDirectory.path).records)
        XCTAssertEqual(store.records, fresh.records)
        XCTAssertEqual(store.totals, fresh.totals)
        XCTAssertTrue(waitUntil(timeout: 30) { self.snapshotContains(added.path, at: snapshotURL) })
        controller.stop()
    }

    func testPartialRebuildReconcilesEventsArrivingDuringScan() throws {
        let target = temporaryDirectory.appendingPathComponent("target")
        try FileManager.default.createDirectory(at: target, withIntermediateDirectories: true)
        for directoryIndex in 0..<20 {
            let directory = target.appendingPathComponent("directory-\(directoryIndex)")
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            for fileIndex in 0..<500 {
                try Data(repeating: 1, count: 64).write(to: directory.appendingPathComponent("initial-\(fileIndex).txt"))
            }
        }
        let scanner = DirectoryScanner()
        let store = IndexStore(rootPath: temporaryDirectory.path, records: try scanner.scan(root: temporaryDirectory.path).records)
        let readComplete = DispatchSemaphore(value: 0), resume = DispatchSemaphore(value: 0)
        let paused = DirectoryScanner(excludedPaths: [], scanStartedObserver: nil, scanFinishedObserver: {
            readComplete.signal()
            _ = resume.wait(timeout: .now() + 15)
        })
        let controller = IndexController(rootPath: temporaryDirectory.path, store: store, scanner: paused)
        let rebuildGroup = DispatchGroup()
        rebuildGroup.enter()
        DispatchQueue.global(qos: .utility).async {
            XCTAssertTrue(controller.calibrateFully(at: target.path))
            rebuildGroup.leave()
        }
        XCTAssertEqual(readComplete.wait(timeout: .now() + 10), .success)
        XCTAssertFalse(controller.currentStatus().isRebuilding)
        let added = target.appendingPathComponent("added-during-partial-rebuild.txt")
        try Data("current".utf8).write(to: added)
        controller.process([FileSystemEvent(path: added.path, flags: 0x100, eventID: 3001)])
        resume.signal()
        XCTAssertEqual(rebuildGroup.wait(timeout: .now() + 60), .success)
        let fresh = IndexStore(rootPath: temporaryDirectory.path, records: try scanner.scan(root: temporaryDirectory.path).records)
        let currentRecords = store.records
        let freshRecords = fresh.records
        let differences = currentRecords.compactMap { path, metadata -> String? in
            guard let freshMetadata = freshRecords[path] else { return "Missing \(path)" }
            let matches: Bool
            if metadata.kind == .directory {
                matches = freshMetadata.kind == metadata.kind
                    && freshMetadata.identity == metadata.identity
                    && freshMetadata.logicalSize == metadata.logicalSize
                    && freshMetadata.allocatedSize == metadata.allocatedSize
                    && freshMetadata.modificationSeconds == metadata.modificationSeconds
                    && freshMetadata.modificationNanoseconds == metadata.modificationNanoseconds
            } else {
                matches = freshMetadata == metadata
            }
            return matches ? nil : "Different \(path)"
        }
        XCTAssertTrue(differences.isEmpty, "Different records: \(differences.prefix(12))")
        XCTAssertNotNil(store.record(at: added.path))
        XCTAssertEqual(store.totals, fresh.totals)
    }

    func testDeepReconciliationDefersRoutineSaveUntilInstall() throws {
        let folder = temporaryDirectory.appendingPathComponent("folder")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let file = folder.appendingPathComponent("file.txt")
        try Data("old".utf8).write(to: file)
        let baseScanner = DirectoryScanner()
        let store = IndexStore(rootPath: temporaryDirectory.path, records: try baseScanner.scan(root: temporaryDirectory.path).records)
        let scanStarted = DispatchSemaphore(value: 0)
        let allowScan = DispatchSemaphore(value: 0)
        var scanner = DirectoryScanner()
        scanner.scanStartedObserver = {
            scanStarted.signal()
            allowScan.wait()
        }
        let controller = IndexController(rootPath: temporaryDirectory.path, store: store, scanner: scanner)
        let snapshotURL = temporaryDirectory.deletingLastPathComponent().appendingPathComponent("deep-save-\(UUID().uuidString).shidx")
        defer { try? FileManager.default.removeItem(at: snapshotURL) }
        controller.configurePersistence(at: snapshotURL, options: PersistenceOptions(interval: 0.1))
        XCTAssertTrue(waitUntil { controller.currentStatus().completedSaveCount == 1 })

        let scanGroup = DispatchGroup()
        scanGroup.enter()
        DispatchQueue.global().async {
            controller.process([FileSystemEvent(
                path: folder.path,
                flags: UInt32(kFSEventStreamEventFlagMustScanSubDirs),
                eventID: 10
            )])
            scanGroup.leave()
        }
        XCTAssertEqual(scanStarted.wait(timeout: .now() + 2), .success)
        try Data(repeating: 2, count: 64).write(to: file)
        let eventGroup = DispatchGroup()
        eventGroup.enter()
        DispatchQueue.global().async {
            controller.process([FileSystemEvent(path: file.path, flags: 0x1000, eventID: 11)])
            eventGroup.leave()
        }
        // Even a lookup updates the child cache. Serialize with the concurrent event.
        XCTAssertTrue(waitUntil { controller.withStore { $0.record(at: file.path)?.logicalSize == 64 } })
        XCTAssertEqual(controller.currentStatus().completedSaveCount, 1)
        allowScan.signal()
        XCTAssertEqual(scanGroup.wait(timeout: .now() + 5), .success)
        XCTAssertEqual(eventGroup.wait(timeout: .now() + 5), .success)
        XCTAssertTrue(waitUntil {
            let status = controller.currentStatus()
            return !status.isSaving && !status.isSavePending && status.completedSaveCount >= 2
        })
        let snapshot = try snapshots.load(from: snapshotURL)
        XCTAssertEqual(snapshots.store(from: snapshot).record(at: file.path)?.logicalSize, 64)
        controller.stop()
    }

    private func snapshotContains(_ path: String, at url: URL) -> Bool {
        guard let snapshot = try? snapshots.load(from: url) else { return false }
        return snapshots.store(from: snapshot).record(at: path) != nil
    }

    private func waitUntil(timeout: TimeInterval = 5, condition: @escaping () -> Bool) -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if condition() { return true }
            Thread.sleep(forTimeInterval: 0.05)
        }
        return condition()
    }
}

extension PersistenceTests {
    func testStorageClassificationAndBackoff() throws {
        let quota = NSError(domain: NSPOSIXErrorDomain, code: Int(EDQUOT))
        XCTAssertEqual(CheckpointIssue(NSError(domain: NSCocoaErrorDomain, code: 512,
                                              userInfo: [NSUnderlyingErrorKey: quota])), .lowSpace)
        XCTAssertEqual(CheckpointIssue(CocoaError(.fileWriteOutOfSpace)), .lowSpace)
        XCTAssertEqual(CheckpointIssue(POSIXError(.EIO)), .writeFailed)
        var retry = CheckpointRetry()
        let now = Date()
        for delay in [5, 10, 20, 40, 80, 160, 300, 300] {
            retry.failed(at: now)
            XCTAssertEqual(retry.after, now + TimeInterval(delay))
        }
        let space = CheckpointSpace { _ in CheckpointSpace.reserve + 1024 }
        XCTAssertNoThrow(try space.check(temporaryDirectory, bytes: 1024))
        XCTAssertThrowsError(try space.check(temporaryDirectory, bytes: 1025))
        XCTAssertThrowsError(try space.check(temporaryDirectory, optional: true))
    }

    func testLowSpaceRetainsCheckpointAndRetriesWithNoFurtherEvents() throws {
        let state = OSAllocatedUnfairLock(initialState: (low: false, refusals: 0))
        let space = CheckpointSpace { _ in
            state.withLock {
                if $0.low { $0.refusals += 1; return 0 }
                return Int64.max
            }
        }
        let root = temporaryDirectory.appendingPathComponent("tree")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        let file = temporaryDirectory.appendingPathComponent("copy.shidx")
        let store = IndexStore(rootPath: root.path, records: try DirectoryScanner().scan(root: root.path).records)
        let controller = IndexController(rootPath: root.path, store: store, snapshotStore: SnapshotStore(space: space))
        defer { controller.stop() }
        controller.configurePersistence(at: file, options: PersistenceOptions(interval: 0.1))
        XCTAssertTrue(waitUntil { controller.currentStatus().completedSaveCount == 1 })
        let original = try Data(contentsOf: file)
        let oldCursor = controller.currentStatus().checkpointEventID
        state.withLock { $0.low = true }
        func change(_ number: UInt64) throws -> URL {
            let item = root.appendingPathComponent("new-\(number)")
            try Data("item".utf8).write(to: item)
            controller.process([.init(path: item.path, flags: 0x100, eventID: number)])
            return item
        }
        let first = try change(1)
        XCTAssertTrue(waitUntil { controller.currentStatus().indexWriteIssue == .lowSpace })
        let last = try change(2)
        let status = controller.currentStatus()
        XCTAssertTrue(status.isSavePending)
        XCTAssertEqual(status.checkpointEventID, oldCursor)
        XCTAssertEqual(status.completedSaveCount, 1)
        XCTAssertEqual(try Data(contentsOf: file), original)
        XCTAssertFalse(snapshotContains(first.path, at: file))
        XCTAssertNotNil(controller.withStore { $0.record(at: last.path) })
        Thread.sleep(forTimeInterval: 0.25)
        XCTAssertEqual(state.withLock { $0.refusals }, 1)
        state.withLock { $0.low = false }
        XCTAssertTrue(waitUntil(timeout: 10) { controller.currentStatus().completedSaveCount == 2 })
        XCTAssertNil(controller.currentStatus().indexWriteIssue)
        XCTAssertNil(controller.currentStatus().lastError)
        XCTAssertTrue(snapshotContains(first.path, at: file))
        XCTAssertTrue(snapshotContains(last.path, at: file))
        XCTAssertEqual(try snapshots.load(from: file).store.lastEventID, 2)
    }

    func testFailedHistoryPublicationKeepsOldManifestAndAllowsSameArchiveToRetry() throws {
        let url = temporaryDirectory.appendingPathComponent("copy.activity.json")
        let remaining = OSAllocatedUnfairLock(initialState: Int64.max)
        let writer = ChangeHistoryStore.Writer(space: CheckpointSpace { _ in remaining.withLock { $0 } })
        let now = Date(), activity = SpaceActivity(root: "/fixture", now: now - 7200)
        activity.record(["/fixture/old": 12], source: .live, now: now - 7000)
        func freeze(_ id: UInt64) -> ActivityArchive {
            activity.archive(scope: ["test"], eventID: id, records: 2, allocated: 12, now: now + Double(id))
        }
        try writer.save(freeze(1), to: url, periodic: true)
        let old = try Data(contentsOf: url)
        activity.record(["/fixture/new": 6], source: .live, now: now + 2)
        let new = freeze(2)
        remaining.withLock { $0 = CheckpointSpace.reserve }
        XCTAssertThrowsError(try writer.save(new, to: url, periodic: true, requiredForIndex: true)) {
            XCTAssertEqual(CheckpointIssue($0), .lowSpace)
        }
        XCTAssertEqual(try Data(contentsOf: url), old)
        XCTAssertEqual(ChangeHistoryStore.load(from: url)?.activity?.eventID, 1)
        remaining.withLock { $0 = .max }
        try writer.save(new, to: url, periodic: true, requiredForIndex: true)
        let reopened = ChangeHistoryStore.Writer().prepare(url)
        XCTAssertNil(reopened.issue)
        XCTAssertEqual(reopened.history?.activity?.eventID, 2)
    }
}
