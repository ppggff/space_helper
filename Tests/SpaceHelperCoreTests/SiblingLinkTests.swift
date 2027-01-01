import XCTest
@testable import SpaceHelperCore

final class SiblingLinkTests: XCTestCase {
    private var temporaryDirectory: URL!
    private let scanner = DirectoryScanner()
    private let snapshots = SnapshotStore()

    override func setUpWithError() throws {
        temporaryDirectory = FileManager.default.temporaryDirectory
            .appendingPathComponent("space-helper-siblings-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: temporaryDirectory, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        if let temporaryDirectory {
            try? FileManager.default.removeItem(at: temporaryDirectory)
        }
    }

    func testInterleavedBackwardLinksAndSparseExceptionsAcrossPromotions() {
        let size = 140_007
        var expected = (0..<size).map { $0 < 13 ? Int32(-1) : Int32($0 - 13) }
        expected[100_000] = 34_466
        expected[100_001] = 34_466
        expected[100_002] = 34_466
        expected[17] = 120_000
        var links = SiblingLinks()
        links.rebuild(rowCount: size) { expected[$0] }
        XCTAssertLessThan(links.payloadBytes, size * 3)
        let initial = links
        let original = expected
        func check(_ table: SiblingLinks, _ rows: [Int32]) {
            XCTAssertEqual(table.count, rows.count)
            for i in rows.indices where table[i] != rows[i] {
                XCTFail("Unexpected link at row \(i)")
                return
            }
        }
        check(links, expected)
        for (row, target) in [(100_001, 99_995), (100_002, -1), (18, 139_999), (19, 19), (20, -1)] {
            links[row] = Int32(target)
            expected[row] = Int32(target)
        }
        for sibling: Int32 in [0, 140_006, -1] {
            links.append(sibling)
            expected.append(sibling)
        }
        check(links, expected)
        let intermediate = links
        let midway = expected
        for row in 0..<12_000 {
            links[row] = Int32(row + 40_000)
            expected[row] = Int32(row + 40_000)
        }
        XCTAssertEqual(links.payloadBytes, expected.count * 4)
        check(links, expected)
        check(intermediate, midway)
        check(initial, original)
    }

    func testPackedLinksPreserveFrozenRowsAcrossWordBoundaries() {
        var links = SiblingLinks()
        links.reserveCapacity(72)
        for row in 0..<70 { links.append(Int32(row) - 1) }
        let frozen = links

        links[31] = 64
        links[32] = -1
        links[69] = 0
        links.append(69)
        links[31] = 30

        XCTAssertEqual((0..<70).map { frozen[$0] }, (0..<70).map { Int32($0) - 1 })
        XCTAssertEqual(links[31], 30)
        XCTAssertEqual(links[32], -1)
        XCTAssertEqual(links[69], 0)
        XCTAssertEqual(links[70], 69)
    }

    func testSiblingLinksKeepForwardLinksAfterDensePromotion() {
        var links = SiblingLinks()
        var expected = (0..<256).map { Int32($0) - 1 }
        for link in expected { links.append(link) }
        for row in 0..<200 {
            let target = Int32((row + 73) % 256)
            links[row] = target
            expected[row] = target
        }
        var rebuilt = SiblingLinks()
        rebuilt.rebuild(rowCount: expected.count) { expected[$0] }
        XCTAssertEqual((0..<rebuilt.count).map { rebuilt[$0] }, expected)
        let frozen = links
        links[31] = -1
        links.append(42)

        XCTAssertEqual((0..<256).map { frozen[$0] }, expected)
        expected[31] = -1
        expected.append(42)
        XCTAssertEqual((0..<links.count).map { links[$0] }, expected)
    }

    func testDirectCountIgnoresDescendantsAndFollowsMoves() throws {
        let nested = temporaryDirectory.appendingPathComponent("nested")
        try FileManager.default.createDirectory(at: nested, withIntermediateDirectories: true)
        let file = nested.appendingPathComponent("file")
        try Data([1]).write(to: file)
        let root = temporaryDirectory.path
        let store = IndexStore(rootPath: root, records: try scanner.scan(root: root).records)
        XCTAssertEqual(store.directEntryCount(at: root), 1)
        XCTAssertEqual(store.directEntryCount(at: nested.path), 1)
        XCTAssertEqual(store.directEntryCount(at: file.path), 0)
        let moved = temporaryDirectory.appendingPathComponent("moved")
        try FileManager.default.moveItem(at: file, to: moved)
        XCTAssertTrue(store.move(from: file.path, to: moved.path, metadata: try XCTUnwrap(scanner.metadata(at: moved.path))))
        XCTAssertEqual(store.directEntryCount(at: root), 2)
        XCTAssertEqual(store.directEntryCount(at: nested.path), 0)
        XCTAssertTrue(store.remove(at: moved.path))
        XCTAssertEqual(store.directEntryCount(at: root), 1)
    }

    func testDeletingMiddleSiblingPreservesOtherChildren() throws {
        for name in ["a", "b", "c", "d"] {
            try Data(name.utf8).write(to: temporaryDirectory.appendingPathComponent("\(name).txt"))
        }
        let store = IndexStore(rootPath: temporaryDirectory.path, records: try scanner.scan(root: temporaryDirectory.path).records)
        store.remove(at: temporaryDirectory.appendingPathComponent("b.txt").path)
        XCTAssertEqual(
            store.childPaths(at: temporaryDirectory.path),
            Set(["a.txt", "c.txt", "d.txt"].map { temporaryDirectory.appendingPathComponent($0).path })
        )
        store.remove(at: temporaryDirectory.appendingPathComponent("d.txt").path)
        XCTAssertEqual(
            store.childPaths(at: temporaryDirectory.path),
            Set(["a.txt", "c.txt"].map { temporaryDirectory.appendingPathComponent($0).path })
        )
    }

    func testMappedBaseRebuildsLinksAndSupportsMoreChanges() throws {
        for name in ["a", "b", "c"] {
            try Data(name.utf8).write(to: temporaryDirectory.appendingPathComponent("\(name).txt"))
        }
        let snapshotURL = temporaryDirectory.deletingLastPathComponent().appendingPathComponent("siblings-\(UUID().uuidString).shidx")
        defer { try? FileManager.default.removeItem(at: snapshotURL) }
        let initial = IndexStore(rootPath: temporaryDirectory.path, records: try scanner.scan(root: temporaryDirectory.path).records)
        try snapshots.save(snapshots.makeSnapshot(from: initial, fsEventsUUID: nil), to: snapshotURL)
        let store = try snapshots.store(from: snapshots.load(from: snapshotURL))

        store.remove(at: temporaryDirectory.appendingPathComponent("b.txt").path)
        let added = temporaryDirectory.appendingPathComponent("d.txt")
        try Data("d".utf8).write(to: added)
        store.insert(try XCTUnwrap(scanner.metadata(at: added.path)))
        XCTAssertEqual(
            store.childPaths(at: temporaryDirectory.path),
            Set(["a.txt", "c.txt", "d.txt"].map { temporaryDirectory.appendingPathComponent($0).path })
        )
        try snapshots.save(snapshots.makeSnapshot(from: store, fsEventsUUID: nil), to: snapshotURL)
        let reloaded = try snapshots.store(from: snapshots.load(from: snapshotURL))
        XCTAssertEqual(reloaded.childPaths(at: temporaryDirectory.path), store.childPaths(at: temporaryDirectory.path))
        XCTAssertEqual(reloaded.directEntryCount(at: temporaryDirectory.path), 3)
    }

    func testMovedFileRowCanBecomeAParentInFreshAndMappedIndexes() throws {
        let old = temporaryDirectory.appendingPathComponent("old")
        try Data().write(to: old)
        let initial = IndexStore(rootPath: temporaryDirectory.path, records: try scanner.scan(root: temporaryDirectory.path).records)
        let snapshotURL = temporaryDirectory.appendingPathComponent("initial.shidx")
        try snapshots.save(snapshots.makeSnapshot(from: initial, fsEventsUUID: nil), to: snapshotURL)
        let mapped = try snapshots.store(from: snapshots.load(from: snapshotURL))

        let directory = temporaryDirectory.appendingPathComponent("directory")
        let nested = directory.appendingPathComponent("nested")
        try FileManager.default.createDirectory(at: nested, withIntermediateDirectories: true)
        let file = nested.appendingPathComponent("file")
        try Data().write(to: file)
        let directoryMetadata = try XCTUnwrap(scanner.metadata(at: directory.path))
        let nestedMetadata = try XCTUnwrap(scanner.metadata(at: nested.path))
        let fileMetadata = try XCTUnwrap(scanner.metadata(at: file.path))

        for store in [initial, mapped] {
            XCTAssertTrue(store.move(from: old.path, to: directory.path, metadata: directoryMetadata))
            XCTAssertTrue(store.insert(nestedMetadata))
            XCTAssertTrue(store.insert(fileMetadata))
            XCTAssertEqual(store.childPaths(at: directory.path), [nested.path])
            XCTAssertEqual(store.childPaths(at: nested.path), [file.path])
            XCTAssertTrue(store.remove(at: nested.path))
            XCTAssertEqual(store.childPaths(at: directory.path), [])
            XCTAssertNil(store.record(at: file.path))

            let rewritten = temporaryDirectory.appendingPathComponent(UUID().uuidString + ".shidx")
            try writeBinary(snapshots.makeSnapshot(from: store, fsEventsUUID: nil), to: rewritten)
            let reloaded = snapshots.store(from: try snapshots.load(from: rewritten))
            XCTAssertEqual(reloaded.records, store.records)
            XCTAssertEqual(reloaded.totals, store.totals)
        }
    }
}
