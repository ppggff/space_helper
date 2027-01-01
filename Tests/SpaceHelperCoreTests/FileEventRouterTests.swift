import CoreServices
import XCTest
@testable import SpaceHelperCore

final class FileEventRouterTests: XCTestCase {
    func testDispatchUsesComponentsAndNormalizesAliases() {
        let a = "/private/var/a", b = "/private/var/ab"
        let batches = FileEventRouter.route([
            .init(path: "/System/Volumes/Data/private/var/a/x", flags: 0, eventID: 7),
            .init(path: "/var/ab/y", flags: 0, eventID: 8),
            .init(path: "/var/abc/z", flags: 0, eventID: 9)
        ], roots: [a, b])
        XCTAssertEqual(batches[a], [.init(path: a + "/x", flags: 0, eventID: 7)])
        XCTAssertEqual(batches[b], [.init(path: b + "/y", flags: 0, eventID: 8)])
    }

    func testNestedRootsAllReceiveTheEvent() {
        let outer = "/private/var/a", inner = outer + "/b"
        let event = FileSystemEvent(path: inner + "/x", flags: 0, eventID: 3)
        let batches = FileEventRouter.route([event, .init(path: outer + "/y", flags: 0, eventID: 4)], roots: [outer, inner])
        XCTAssertEqual(batches[outer], [event, .init(path: outer + "/y", flags: 0, eventID: 4)])
        XCTAssertEqual(batches[inner], [event])
    }

    func testLossScopedToEveryRootAndAncestorRescanOnlyToChildren() {
        let a = "/private/var/a", b = "/Library/b"
        let lost = UInt32(kFSEventStreamEventFlagUserDropped | kFSEventStreamEventFlagMustScanSubDirs)
        let rescan = UInt32(kFSEventStreamEventFlagMustScanSubDirs)
        let batches = FileEventRouter.route([
            .init(path: a + "/local-name", flags: lost, eventID: 4),
            .init(path: "/private/var", flags: rescan, eventID: 5)
        ], roots: [a, b])
        XCTAssertEqual(batches[a], [.init(path: a, flags: lost, eventID: 4),
                                    .init(path: a, flags: rescan, eventID: 5)])
        XCTAssertEqual(batches[b], [.init(path: b, flags: lost, eventID: 4)])
    }
}
