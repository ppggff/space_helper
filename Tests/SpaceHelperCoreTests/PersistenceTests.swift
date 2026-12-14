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
        let controller = IndexController(rootPath: temporaryDirectory.path, store: store)
        let snapshotURL = temporaryDirectory.deletingLastPathComponent().appendingPathComponent("concurrent-\(UUID().uuidString).shidx")
        defer { try? FileManager.default.removeItem(at: snapshotURL) }
        controller.configurePersistence(at: snapshotURL, options: PersistenceOptions(interval: 0.1))
        XCTAssertTrue(waitUntil { controller.currentStatus().isSaving })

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
            do {
                let installed = try controller.rebuild()
                XCTAssertFalse(installed)
            } catch { XCTFail("Stopping calibration reported an error: \(error)") }
        }
        XCTAssertEqual(entered.wait(timeout: .now() + 5), .success)
        controller.stop()
        XCTAssertFalse(controller.currentStatus().isRebuilding)

        let completed = expectation(description: "successor installed")
        DispatchQueue.global(qos: .utility).async {
            defer { completed.fulfill() }
            do {
                let installed = try controller.rebuild()
                XCTAssertTrue(installed)
            } catch { XCTFail("Second calibration failed: \(error)") }
        }
        XCTAssertEqual(entered.wait(timeout: .now() + 5), .success)
        releaseFirst.signal()
        wait(for: [stopped], timeout: 5)
        XCTAssertTrue(controller.currentStatus().isRebuilding)
        XCTAssertEqual(controller.withStore { $0.records }, original)
        releaseNext.signal()
        wait(for: [completed], timeout: 5)
        XCTAssertFalse(controller.currentStatus().isRebuilding)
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
        var rebuildError: Error?
        DispatchQueue.global(qos: .utility).async {
            do {
                try controller.rebuild()
            } catch {
                rebuildError = error
            }
            rebuildGroup.leave()
        }
        XCTAssertEqual(started.wait(timeout: .now() + 10), .success)
        XCTAssertTrue(controller.currentStatus().isRebuilding)
        let results = controller.withStore { $0.search("initial-1") }
        XCTAssertFalse(results.isEmpty)
        XCTAssertLessThan(controller.currentStatus().lastReadQueueWaitMilliseconds, 500)

        let added = temporaryDirectory.appendingPathComponent("added-during-rebuild.txt")
        try Data("during-rebuild".utf8).write(to: added)
        controller.process([FileSystemEvent(path: added.path, flags: 0x100, eventID: 2001)])
        resume.signal()
        XCTAssertEqual(rebuildGroup.wait(timeout: .now() + 15), .success)
        XCTAssertNil(rebuildError)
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
        var rebuildError: Error?
        DispatchQueue.global(qos: .utility).async {
            do {
                try controller.rebuild(at: target.path, directoryDelay: 0.0002)
            } catch {
                rebuildError = error
            }
            rebuildGroup.leave()
        }
        XCTAssertEqual(readComplete.wait(timeout: .now() + 10), .success)
        XCTAssertTrue(controller.currentStatus().isRebuilding)
        let added = target.appendingPathComponent("added-during-partial-rebuild.txt")
        try Data("current".utf8).write(to: added)
        controller.process([FileSystemEvent(path: added.path, flags: 0x100, eventID: 3001)])
        resume.signal()
        XCTAssertEqual(rebuildGroup.wait(timeout: .now() + 60), .success)
        XCTAssertNil(rebuildError)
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
