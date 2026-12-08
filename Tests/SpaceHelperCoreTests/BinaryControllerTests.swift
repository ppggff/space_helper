import XCTest
@testable import SpaceHelperCore

final class BinaryControllerTests: XCTestCase {
    func testControllerStartsFromMappedSnapshotAndPersistsLiveChanges() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("space-helper-controller-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let snapshotURL = root.deletingLastPathComponent().appendingPathComponent("controller-\(UUID().uuidString).shidx")
        defer { try? FileManager.default.removeItem(at: snapshotURL) }
        try Data("initial".utf8).write(to: root.appendingPathComponent("initial.txt"))

        let scanner = DirectoryScanner()
        let snapshots = SnapshotStore()
        let initial = IndexStore(rootPath: root.path, records: try scanner.scan(root: root.path).records)
        try snapshots.save(
            snapshots.makeSnapshot(from: initial, fsEventsUUID: FSEventsWatcher.volumeUUID(for: root.path)),
            to: snapshotURL
        )
        let saved = try snapshots.load(from: snapshotURL, expectedRoot: root.path)
        let controller = IndexController(
            rootPath: root.path,
            store: snapshots.store(from: saved),
            savedFSEventsUUID: saved.fsEventsUUID
        )
        try controller.start()
        let added = root.appendingPathComponent("added.txt")
        try Data("added".utf8).write(to: added)
        XCTAssertTrue(waitUntil {
            controller.withStore { $0.record(at: added.path) } != nil
        })
        try controller.saveSnapshot(to: snapshotURL)
        controller.stop()

        let reloaded = try snapshots.store(from: snapshots.load(from: snapshotURL))
        XCTAssertNotNil(reloaded.record(at: added.path))
        XCTAssertEqual(reloaded.recordCount, 3)
        XCTAssertEqual(reloaded.totals(at: root.path)?.logicalSize, 12)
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
