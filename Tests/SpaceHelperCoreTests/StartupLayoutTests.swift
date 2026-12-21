import XCTest
@testable import SpaceHelperCore

final class StartupLayoutTests: XCTestCase {
    func testFirmLinksAndPhysicalOnlyPaths() {
        let data = StartupLayout.data
        XCTAssertEqual(StartupLayout.logical(data + "/Users/item"), "/Users/item")
        XCTAssertEqual(StartupLayout.logical(data + "/usr/local/share"), "/usr/local/share")
        for path in ["/.Spotlight-V100/Store-V2", "/UsersOther", "/usr/other", "/System/Library/Other"] {
            XCTAssertEqual(PathRules.canonicalEventPath(data + path, under: "/"), data + path)
        }
        XCTAssertEqual(StartupLayout.deviceEvent("/.Spotlight-V100/Store-V2"), data + "/.Spotlight-V100/Store-V2")
        XCTAssertEqual(StartupLayout.deviceEvent("/future-data-only-root/item"), data + "/future-data-only-root/item")
        XCTAssertEqual(StartupLayout.deviceEvent("/private/var"), "/private/var")
        XCTAssertEqual(PathRules.canonicalEventPath(data + "/var/folders/item", under: "/var/folders"),
                       "/var/folders/item")
        XCTAssertTrue(StartupLayout.parse("/Users\tUsers\n/bad\t../bad").isEmpty)
    }

    func testStartupScannerIncludesDataButSkipsDuplicateChildren() throws {
        let data = StartupLayout.data
        try XCTSkipUnless(FileManager.default.fileExists(atPath: data))
        let scanner = DirectoryScanner(includedRoots: [data + "/.Spotlight-V100", data + "/Users/__space_helper_no_such_child", data + "/private/__space_helper_no_such_child"])
        let rows = Set(try scanner.scan(root: "/").records.map(\.path))
        XCTAssertTrue(rows.contains(data))
        if FileManager.default.fileExists(atPath: data + "/.Spotlight-V100") {
            XCTAssertTrue(rows.contains(data + "/.Spotlight-V100"))
        }
        XCTAssertFalse(rows.contains(data + "/Users"))
        XCTAssertFalse(rows.contains(data + "/private"))
    }
}

extension StartupLayoutTests {
    func testDeviceRelativeEventsMatchScanKeysUnderSharedAncestors() {
        for path in ["/usr/other/a", "/System/Library/Other/a", "/usr/localish/deleted", "/.Spotlight-V100/a",
                     "/usr/local/bin/tool", "/System/Library/Caches/new", "/Users/example/item", "/private/var/a"] {
            let physical = StartupLayout.data + path
            let expected = PathRules.canonicalEventPath(physical, under: "/")
            XCTAssertEqual(PathRules.canonicalEventPath(StartupLayout.deviceEvent(path), under: "/"), expected)
            XCTAssertEqual(PathRules.canonicalEventPath(StartupLayout.deviceEvent(physical), under: "/"), expected)
        }
    }
}

extension StartupLayoutTests {
    func testDeviceEventFastPathMatchesFullFirmlinkResolution() {
        for mapping in StartupLayout.links.keys {
            let base = String(mapping.dropFirst(StartupLayout.data.count))
            for suffix in ["", "/中文/🇺🇳/cafe\u{301}", "Other", "/a/b/c/d/e/f/g/test"] {
                let path = base + suffix
                XCTAssertEqual(StartupLayout.deviceEvent(path), StartupLayout.logical(StartupLayout.data + path))
            }
        }
    }
}
