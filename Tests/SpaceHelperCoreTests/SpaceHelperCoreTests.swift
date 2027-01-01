import CSpaceHelper
import Darwin
import XCTest
@testable import SpaceHelperCore

final class SpaceHelperCoreTests: XCTestCase {
    private var temporaryDirectory: URL!
    private let scanner = DirectoryScanner()

    override func setUpWithError() throws {
        temporaryDirectory = FileManager.default.temporaryDirectory
            .appendingPathComponent("space-helper-tests-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: temporaryDirectory, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        if let temporaryDirectory {
            try? FileManager.default.removeItem(at: temporaryDirectory)
        }
    }

    func testBulkScanBuildsLogicalAllocatedAndDirectoryTotals() throws {
        try Data("hello".utf8).write(to: temporaryDirectory.appendingPathComponent("a.txt"))
        let folder = temporaryDirectory.appendingPathComponent("folder")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try Data(repeating: 7, count: 10).write(to: folder.appendingPathComponent("b.bin"))
        try FileManager.default.createSymbolicLink(
            at: temporaryDirectory.appendingPathComponent("a-link"),
            withDestinationURL: temporaryDirectory.appendingPathComponent("a.txt")
        )

        let report = try scanner.scan(root: temporaryDirectory.path)
        let store = IndexStore(rootPath: temporaryDirectory.path, records: report.records)
        let totals = try XCTUnwrap(store.totals[temporaryDirectory.path])

        XCTAssertEqual(report.records.count, 5)
        XCTAssertEqual(report.issues, [])
        XCTAssertEqual(totals.logicalSize, 15)
        XCTAssertEqual(totals.fileCount, 2)
        XCTAssertEqual(totals.directoryCount, 2)
        XCTAssertEqual(store.totals[folder.path]?.logicalSize, 10)
        XCTAssertEqual(store.records[temporaryDirectory.appendingPathComponent("a-link").path]?.kind, .symlink)
        for record in report.records where record.kind == .file {
            var status = stat()
            XCTAssertEqual(lstat(record.path, &status), 0)
            XCTAssertEqual(record.allocatedSize, UInt64(status.st_blocks) * 512)
        }
    }

    func testIncrementalStoreMatchesFreshScanAfterCreateModifyMoveAndDelete() throws {
        let file = temporaryDirectory.appendingPathComponent("file.txt")
        try Data("one".utf8).write(to: file)
        let store = IndexStore(rootPath: temporaryDirectory.path, records: try scanner.scan(root: temporaryDirectory.path).records)

        let folder = temporaryDirectory.appendingPathComponent("folder")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        XCTAssertTrue(store.apply(try XCTUnwrap(scanner.metadata(at: folder.path))))
        try Data("four".utf8).write(to: file)
        XCTAssertTrue(store.apply(try XCTUnwrap(scanner.metadata(at: file.path))))
        assertMatchesFreshScan(store)

        let moved = folder.appendingPathComponent("moved.txt")
        try FileManager.default.moveItem(at: file, to: moved)
        XCTAssertTrue(store.apply(try XCTUnwrap(scanner.metadata(at: moved.path))))
        XCTAssertNil(store.records[file.path])
        XCTAssertNotNil(store.records[moved.path])
        assertMatchesFreshScan(store)

        try FileManager.default.removeItem(at: folder)
        store.remove(at: folder.path)
        assertMatchesFreshScan(store)
    }

    func testControllerReconcilesEventsAndRecoversFromDroppedHistory() throws {
        let report = try scanner.scan(root: temporaryDirectory.path)
        let controller = IndexController(rootPath: temporaryDirectory.path, store: IndexStore(rootPath: temporaryDirectory.path, records: report.records))
        let file = temporaryDirectory.appendingPathComponent("event.txt")
        try Data("event".utf8).write(to: file)
        controller.process([FileSystemEvent(path: file.path, flags: 0x100, eventID: 10)])
        XCTAssertNotNil(controller.withStore { $0.records[file.path] })
        assertControllerMatchesFreshScan(controller)

        let nested = temporaryDirectory.appendingPathComponent("nested")
        try FileManager.default.createDirectory(at: nested, withIntermediateDirectories: true)
        try Data("deep".utf8).write(to: nested.appendingPathComponent("deep.txt"))
        controller.process([FileSystemEvent(path: temporaryDirectory.path, flags: 0x1, eventID: 11)])
        XCTAssertNotNil(controller.withStore { $0.records[nested.appendingPathComponent("deep.txt").path] })

        try Data("outside".utf8).write(to: temporaryDirectory.appendingPathComponent("drop.txt"))
        controller.process([FileSystemEvent(path: temporaryDirectory.path, flags: 0x2, eventID: 12)])
        XCTAssertEqual(controller.currentStatus().recoveryCount, 1)
        assertControllerMatchesFreshScan(controller)
    }

    func testLiveFSEventsAndHistoricalCatchUp() throws {
        let logURL = temporaryDirectory.deletingLastPathComponent().appendingPathComponent("space-helper-live-\(UUID().uuidString).jsonl")
        let diagnostics = try DiagnosticsRecorder(url: logURL)
        defer { try? FileManager.default.removeItem(at: logURL) }
        func trace() -> String {
            diagnostics.flush()
            return (try? String(contentsOf: logURL, encoding: .utf8)) ?? "no diagnostics"
        }
        let controller = IndexController(rootPath: temporaryDirectory.path, diagnostics: diagnostics)
        try controller.start()
        let file = temporaryDirectory.appendingPathComponent("live.txt")
        try Data("live".utf8).write(to: file)
        XCTAssertTrue(waitUntil {
            controller.withStore { $0.record(at: file.path) } != nil
        }, trace())
        let lastEventID = controller.withStore { $0.lastEventID }
        let uuid = FSEventsWatcher.volumeUUID(for: temporaryDirectory.path)
        controller.stop()

        let offline = temporaryDirectory.appendingPathComponent("offline.txt")
        try Data("offline".utf8).write(to: offline)
        let restarted = IndexController(
            rootPath: temporaryDirectory.path,
            store: controller.withStore { $0 },
            savedFSEventsUUID: uuid,
            diagnostics: diagnostics
        )
        try restarted.start()
        XCTAssertTrue(waitUntil {
            restarted.withStore { $0.record(at: offline.path) } != nil
        }, trace())
        XCTAssertGreaterThanOrEqual(restarted.withStore { $0.lastEventID }, lastEventID)
        restarted.stop()
    }

    func testSnapshotRoundTripUsesMappedInputAndRejectsCorruption() throws {
        try Data("snapshot".utf8).write(to: temporaryDirectory.appendingPathComponent("item.txt"))
        let report = try scanner.scan(root: temporaryDirectory.path)
        let store = IndexStore(rootPath: temporaryDirectory.path, records: report.records, lastEventID: 42)
        let snapshots = SnapshotStore()
        let url = temporaryDirectory.appendingPathComponent("index.snapshot")
        try snapshots.save(snapshots.makeSnapshot(from: store, fsEventsUUID: "test-uuid"), to: url)

        let loaded = try snapshots.load(from: url, expectedRoot: temporaryDirectory.path)
        let restored = snapshots.store(from: loaded)
        XCTAssertEqual(restored.records, store.records)
        XCTAssertEqual(restored.totals, store.totals)
        XCTAssertEqual(restored.lastEventID, 42)
        XCTAssertEqual(restored.search("item").count, 1)

        try Data("broken".utf8).write(to: url)
        XCTAssertThrowsError(try snapshots.load(from: url))
    }

    func testHardLinksShareIdentityButRawTotalsCountEachPath() throws {
        let original = temporaryDirectory.appendingPathComponent("original.bin")
        try Data(repeating: 3, count: 1024 * 1024).write(to: original)
        let linked = temporaryDirectory.appendingPathComponent("linked.bin")
        XCTAssertEqual(link(original.path, linked.path), 0)

        let report = try scanner.scan(root: temporaryDirectory.path)
        let first = try XCTUnwrap(report.records.first { $0.path == original.path })
        let second = try XCTUnwrap(report.records.first { $0.path == linked.path })
        let store = IndexStore(rootPath: temporaryDirectory.path, records: report.records)
        XCTAssertEqual(first.identity, second.identity)
        XCTAssertGreaterThanOrEqual(first.linkCount, 2)
        XCTAssertEqual(store.totals[temporaryDirectory.path]?.logicalSize, 2 * 1024 * 1024)
        XCTAssertEqual(store.totals[temporaryDirectory.path]?.allocatedSize, 2 * 1024 * 1024)
    }

    func testAPFSFullAndPartialCloneMetadata() throws {
        let original = temporaryDirectory.appendingPathComponent("original.bin")
        try Data(repeating: 9, count: 1024 * 1024).write(to: original)
        let clone = temporaryDirectory.appendingPathComponent("clone.bin")
        guard clonefile(original.path, clone.path, 0) == 0 else {
            throw XCTSkip("APFS clonefile is unavailable in this test environment")
        }
        let initial = try XCTUnwrap(scanner.metadata(at: original.path))
        let full = try XCTUnwrap(scanner.metadata(at: clone.path))
        guard let family = initial.cloneID, full.cloneID == family, initial.cloneReferenceCount >= 2 else {
            throw XCTSkip("Full-clone metadata is unavailable on this volume")
        }
        XCTAssertEqual(initial.cloneReferenceCount, full.cloneReferenceCount)
        let handle = try FileHandle(forUpdating: clone)
        try handle.seek(toOffset: 4096)
        try handle.write(contentsOf: Data(repeating: 1, count: 4096))
        try handle.close()

        let first = try XCTUnwrap(scanner.metadata(at: original.path))
        let second = try XCTUnwrap(scanner.metadata(at: clone.path))
        XCTAssertNotNil(first.cloneID)
        XCTAssertEqual(first.logicalSize, second.logicalSize)
        XCTAssertEqual(first.allocatedSize, 1024 * 1024)
        XCTAssertEqual(second.allocatedSize, 1024 * 1024)
        if first.cloneID == second.cloneID {
            XCTAssertGreaterThanOrEqual(first.cloneReferenceCount, 2)
        } else {
            // Current APFS assigns a new clone ID on partial COW even when
            // extents are still shared. A count of one does not imply exclusive use.
            XCTAssertEqual(first.cloneReferenceCount, 1)
            XCTAssertEqual(second.cloneReferenceCount, 1)
            XCTAssertTrue(second.mayShareAllocation)
        }
        XCTAssertEqual(DirectoryTotals.file(second).freeableSize, 0)
    }

    func testSparseFileKeepsLogicalLargerThanAllocated() throws {
        let sparse = temporaryDirectory.appendingPathComponent("sparse.bin")
        FileManager.default.createFile(atPath: sparse.path, contents: nil)
        let handle = try FileHandle(forUpdating: sparse)
        try handle.truncate(atOffset: 8 * 1024 * 1024)
        try handle.close()

        let metadata = try XCTUnwrap(scanner.metadata(at: sparse.path))
        XCTAssertEqual(metadata.logicalSize, 8 * 1024 * 1024)
        XCTAssertLessThan(metadata.allocatedSize, metadata.logicalSize)
    }

    func testUnicodeNamesAndSymlinkAreIndexedWithoutFollowingTarget() throws {
        let file = temporaryDirectory.appendingPathComponent("空间 测试-é.txt")
        try Data("unicode".utf8).write(to: file)
        let outside = temporaryDirectory.deletingLastPathComponent().appendingPathComponent("outside-\(UUID().uuidString).txt")
        try Data("outside".utf8).write(to: outside)
        defer { try? FileManager.default.removeItem(at: outside) }
        let link = temporaryDirectory.appendingPathComponent("outside-link")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: outside)

        let report = try scanner.scan(root: temporaryDirectory.path)
        XCTAssertNotNil(report.records.first { $0.path == file.path })
        XCTAssertEqual(report.records.first { $0.path == link.path }?.kind, .symlink)
        XCTAssertFalse(report.records.contains { $0.path == outside.path })
    }

    private func assertMatchesFreshScan(_ store: IndexStore, file: StaticString = #filePath, line: UInt = #line) {
        do {
            let fresh = try scanner.scan(root: temporaryDirectory.path)
            let freshStore = IndexStore(rootPath: temporaryDirectory.path, records: fresh.records)
            XCTAssertEqual(Set(store.records.keys), Set(freshStore.records.keys), file: file, line: line)
            for record in fresh.records {
                let actual = store.records[record.path]
                if record.kind == .directory {
                    XCTAssertEqual(actual?.identity, record.identity, file: file, line: line)
                    XCTAssertEqual(actual?.kind, record.kind, file: file, line: line)
                } else {
                    XCTAssertEqual(actual, record, file: file, line: line)
                }
            }
            XCTAssertEqual(store.totals, freshStore.totals, file: file, line: line)
        } catch {
            XCTFail("Fresh scan failed: \(error)", file: file, line: line)
        }
    }

    private func assertControllerMatchesFreshScan(_ controller: IndexController, file: StaticString = #filePath, line: UInt = #line) {
        controller.withStore { store in
            assertMatchesFreshScan(store, file: file, line: line)
        }
    }

    private func waitUntil(timeout: TimeInterval = 8, condition: @escaping () -> Bool) -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if condition() { return true }
            // Allow the native event service to deliver callbacks while waiting.
            RunLoop.current.run(until: Date().addingTimeInterval(0.05))
        }
        return condition()
    }
}
