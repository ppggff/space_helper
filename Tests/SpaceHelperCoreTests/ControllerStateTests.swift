import XCTest
@testable import SpaceHelperCore

final class ControllerStateTests: XCTestCase {
    func testMissingCursorReconcilesOfflineChangesBeforeReportingCaughtUp() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("space-helper-state-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let scanner = DirectoryScanner()
        let store = IndexStore(rootPath: root.path, records: try scanner.scan(root: root.path).records)
        let controller = IndexController(
            rootPath: root.path,
            store: store,
            savedFSEventsUUID: FSEventsWatcher.volumeUUID(for: root.path)
        )
        let offline = root.appendingPathComponent("offline.txt")
        try Data("offline".utf8).write(to: offline)
        try controller.start()
        XCTAssertNotNil(controller.withStore { $0.record(at: offline.path) })
        XCTAssertTrue(controller.currentStatus().isCaughtUp)
        controller.stop()
    }
}
