import XCTest
@testable import SpaceHelperCore

final class ExclusionTests: XCTestCase {
    func testSparseIndexScansAndUpdatesOnlySelectedDirectories() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("space-helper-scope-\(UUID())")
        let selected = root.appendingPathComponent("projects/selected")
        let otherSelection = root.appendingPathComponent("documents")
        let sibling = root.appendingPathComponent("projects/unselected")
        defer { try? FileManager.default.removeItem(at: root) }
        for directory in [selected, otherSelection, sibling] {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            try Data("existing".utf8).write(to: directory.appendingPathComponent("old.txt"))
        }

        let scanner = DirectoryScanner(includedRoots: [selected.path, otherSelection.path])
        let controller = IndexController(rootPath: root.path, scanner: scanner)
        try controller.start()
        defer { controller.stop() }
        controller.withStore { store in
            XCTAssertNotNil(store.record(at: selected.appendingPathComponent("old.txt").path))
            XCTAssertNotNil(store.record(at: otherSelection.appendingPathComponent("old.txt").path))
            XCTAssertNil(store.record(at: sibling.path))
        }

        let changed = selected.appendingPathComponent("new.txt")
        let ignored = sibling.appendingPathComponent("new.txt")
        for file in [changed, ignored] { try Data("new".utf8).write(to: file) }
        controller.process([changed, ignored].map { FileSystemEvent(path: $0.path, flags: 0x1000, eventID: 0) })
        controller.withStore { store in
            XCTAssertNotNil(store.record(at: changed.path))
            XCTAssertNil(store.record(at: ignored.path))
        }
        XCTAssertTrue(controller.calibrateFully())
        XCTAssertNil(controller.withStore { $0.record(at: sibling.path) })
    }

    func testStreamingScanFiltersNestedExclusionsAndTheirStagingFiles() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let nested = root.appendingPathComponent("nested")
        let skipped = nested.appendingPathComponent("skipped")
        defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createDirectory(at: skipped, withIntermediateDirectories: true)
        let snapshot = nested.appendingPathComponent("index.shidx")
        let staging = nested.appendingPathComponent(".index.shidx.\(UUID().uuidString).tmp")
        let unrelated = root.appendingPathComponent(staging.lastPathComponent)
        for url in [snapshot, staging, unrelated, skipped.appendingPathComponent("child")] {
            try Data().write(to: url)
        }
        let scanner = DirectoryScanner(excludedPaths: [snapshot.path, skipped.path])
        let report = try scanner.scan(root: root.path)
        XCTAssertTrue(report.issues.isEmpty)
        XCTAssertEqual(Set(report.records.map(\.path)), [root.path, nested.path, unrelated.path])
        XCTAssertEqual(try scanner.scan(root: skipped.path).records.map(\.path), [skipped.path])
    }

    func testSnapshotInsideWatchedRootIsExcludedFromIndexAndEvents() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("space-helper-exclusion-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let snapshotURL = root.appendingPathComponent("index.json")
        let controller = IndexController(rootPath: root.path, excludedPaths: [snapshotURL.path])
        try controller.start()
        try controller.saveSnapshot(to: snapshotURL)
        try Data("changed".utf8).write(to: snapshotURL)
        controller.process([FileSystemEvent(path: snapshotURL.path, flags: 0x1000, eventID: 1)])
        XCTAssertNil(controller.withStore { $0.records[snapshotURL.path] })
        XCTAssertNotNil(controller.withStore { $0.records[root.path] })
        controller.stop()
    }

    func testExistingExcludedRecordIsRemovedAtStartup() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("space-helper-exclusion-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let snapshotURL = root.appendingPathComponent("index.json")
        try Data("stale".utf8).write(to: snapshotURL)
        let scanner = DirectoryScanner()
        let store = IndexStore(rootPath: root.path, records: try scanner.scan(root: root.path).records)
        XCTAssertNotNil(store.records[snapshotURL.path])
        let controller = IndexController(rootPath: root.path, store: store, excludedPaths: [snapshotURL.path])
        try controller.start()
        XCTAssertNil(controller.withStore { $0.records[snapshotURL.path] })
        controller.stop()
    }
}
