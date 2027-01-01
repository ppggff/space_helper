import DiskImageFixtures
import XCTest

final class ImageCleanupTests: XCTestCase {
    func testOnlyTheExactUnmountedImageCanBeReleased() throws {
        let path = "/private/tmp/fixture/first.dmg"
        let device = ["dev-entry": "/dev/disk42"]
        let image: [String: Any] = ["image-path": path, "owner-uid": Int(getuid()), "hdid-pid": 123,
                                    "system-entities": [device, ["dev-entry": "/dev/disk42s1"]]]
        let found = try XCTUnwrap(TestImage.unmountedDevice(path, in: [image]))
        XCTAssertEqual(found.name, "/dev/disk42")
        XCTAssertEqual(found.pid, 123)
        XCTAssertNil(TestImage.unmountedDevice(path + ".other", in: [image]))
        XCTAssertNil(TestImage.unmountedDevice(path, in: [image, image]))
        var foreign = image
        foreign["owner-uid"] = Int(getuid()) + 1
        XCTAssertNil(TestImage.unmountedDevice(path, in: [foreign]))
        var mounted = image
        mounted["system-entities"] = [device, ["dev-entry": "/dev/disk45s1", "mount-point": "/Volumes/Example"]]
        XCTAssertNil(TestImage.unmountedDevice(path, in: [mounted]))
        var partition = image
        partition["system-entities"] = [["dev-entry": "/dev/disk42s1"]]
        XCTAssertNil(TestImage.unmountedDevice(path, in: [partition]))
        var reused = image
        reused["hdid-pid"] = 124
        XCTAssertNotEqual(TestImage.unmountedDevice(path, in: [reused]), found)
    }
}
