import Darwin
import XCTest
@testable import SpaceHelperCore

final class PermissionTests: XCTestCase {
    func testInaccessibleSubtreeIsPreservedAndMarkedIncomplete() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("space-helper-permission-\(UUID().uuidString)")
        let locked = root.appendingPathComponent("locked")
        defer {
            if let attributes = try? FileManager.default.attributesOfItem(atPath: locked.path),
               let permissions = attributes[.posixPermissions] as? NSNumber,
               permissions.intValue == 0 {
                chmod(locked.path, 0o700)
            }
            try? FileManager.default.removeItem(at: root)
        }
        try FileManager.default.createDirectory(at: locked, withIntermediateDirectories: true)
        let file = locked.appendingPathComponent("visible-before-lock.txt")
        try Data("keep".utf8).write(to: file)
        let scanner = DirectoryScanner()
        let store = IndexStore(rootPath: root.path, records: try scanner.scan(root: root.path).records)
        let controller = IndexController(rootPath: root.path, store: store)
        guard chmod(locked.path, 0) == 0 else {
            throw XCTSkip("Unable to change fixture permissions")
        }

        XCTAssertTrue(controller.calibrateFully())
        let status = controller.currentStatus()
        XCTAssertTrue(status.hasIncompleteSubtrees)
        XCTAssertFalse(status.issues.isEmpty)
        XCTAssertNotNil(controller.withStore { $0.record(at: file.path) })

        guard chmod(locked.path, 0o700) == 0 else {
            XCTFail("Unable to restore fixture permissions")
            return
        }
        XCTAssertTrue(controller.calibrateFully())
        XCTAssertFalse(controller.currentStatus().hasIncompleteSubtrees)
        XCTAssertNotNil(controller.withStore { $0.record(at: file.path) })
    }
}
