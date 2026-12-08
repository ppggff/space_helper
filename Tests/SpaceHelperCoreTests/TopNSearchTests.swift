import XCTest
@testable import SpaceHelperCore

final class TopNSearchTests: XCTestCase {
    func testTopNReturnsExactLexicographicPrefix() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("space-helper-topn-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let scanner = DirectoryScanner()
        for index in 0..<250 {
            try Data("x".utf8).write(to: root.appendingPathComponent(String(format: "file-%03d.txt", index)))
        }
        let store = IndexStore(rootPath: root.path, records: try scanner.scan(root: root.path).records)
        let results = store.search("file-", limit: 50)
        let expected = (0..<50).map { String(format: "file-%03d.txt", $0) }
        XCTAssertEqual(results.map(\.metadata.name), expected)
        XCTAssertEqual(store.search("file-", limit: 0).count, 0)
        XCTAssertEqual(store.search("file-", limit: 500).count, 250)

        store.remove(at: root.appendingPathComponent("file-000.txt").path)
        XCTAssertEqual(store.recordCount, 250)
        XCTAssertEqual(store.search("file-", limit: 50).first?.metadata.name, "file-001.txt")
    }

    func testFuzzySearchTracksModeAndSearchesMappedAndAppendedNames() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("fuzzy-fixture-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let snapshot = root.appendingPathComponent("index.shidx")
        let scanner = DirectoryScanner()
        for name in ["SpaceHelper.txt", "空间使用报告.txt", "Hello.txt"] {
            try Data("x".utf8).write(to: root.appendingPathComponent(name))
        }
        let initial = IndexStore(rootPath: root.path, records: try scanner.scan(root: root.path).records)
        let snapshots = SnapshotStore()
        try snapshots.save(snapshots.makeSnapshot(from: initial, fsEventsUUID: nil), to: snapshot)
        let store = try snapshots.store(from: snapshots.load(from: snapshot))
        let appended = root.appendingPathComponent("Space-Helper.json")
        try Data("x".utf8).write(to: appended)
        store.insert(try XCTUnwrap(scanner.metadata(at: appended.path)))

        XCTAssertTrue(store.activeNameSearch("SHL").results.isEmpty)
        XCTAssertEqual(store.activeNameSearch("SHL", fuzzy: true).results.map(\.metadata.name),
                       ["Space-Helper.json", "SpaceHelper.txt"])
        XCTAssertEqual(store.activeNameSearch("SHLP", fuzzy: true).results.count, 2)
        XCTAssertTrue(store.activeNameSearch("SHLP").results.isEmpty)
        XCTAssertEqual(store.activeNameSearch("空报", fuzzy: true).results.map(\.metadata.name), ["空间使用报告.txt"])
        XCTAssertTrue(store.activeNameSearch("报空", fuzzy: true).results.isEmpty)
        store.remove(at: appended.path)
        XCTAssertEqual(store.activeNameSearch("SHL", fuzzy: true).results.map(\.metadata.name), ["SpaceHelper.txt"])

        let repeated = store.activeNameSearch("SHL", fuzzy: true) { false }
        XCTAssertEqual(repeated?.strategy, "repeat")
        XCTAssertEqual(repeated?.results.first?.metadata.logicalSize, 1)
        let existing = root.appendingPathComponent("SpaceHelper.txt")
        try Data("updated".utf8).write(to: existing)
        XCTAssertTrue(store.apply(try XCTUnwrap(scanner.metadata(at: existing.path))))
        XCTAssertEqual(store.activeNameSearch("SHL", fuzzy: true).results.first?.metadata.logicalSize, 7)

        store.releaseNameSearchResources()
        let rebuilt = store.activeNameSearch("SHL", fuzzy: true)
        XCTAssertTrue(rebuilt.scannedIndex)
        XCTAssertEqual(rebuilt.results.first?.metadata.logicalSize, 7)
    }

    func testTopNWorksAcrossMappedBaseAndOverlay() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("space-helper-topn-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let snapshotURL = root.deletingLastPathComponent().appendingPathComponent("topn-\(UUID().uuidString).shidx")
        defer { try? FileManager.default.removeItem(at: snapshotURL) }
        let scanner = DirectoryScanner()
        for index in 0..<20 {
            try Data("x".utf8).write(to: root.appendingPathComponent(String(format: "file-%02d.txt", index)))
        }
        let initial = IndexStore(rootPath: root.path, records: try scanner.scan(root: root.path).records)
        let snapshots = SnapshotStore()
        try snapshots.save(snapshots.makeSnapshot(from: initial, fsEventsUUID: nil), to: snapshotURL)
        let store = try snapshots.store(from: snapshots.load(from: snapshotURL))
        for index in 20..<40 {
            try Data("x".utf8).write(to: root.appendingPathComponent(String(format: "file-%02d.txt", index)))
            store.insert(try XCTUnwrap(scanner.metadata(at: root.appendingPathComponent(String(format: "file-%02d.txt", index)).path)))
        }
        let results = store.search("file-", limit: 15)
        XCTAssertEqual(results.map(\.metadata.name), (0..<15).map { String(format: "file-%02d.txt", $0) })
    }
}
