import Foundation
import XCTest
@testable import SpaceHelperCore

final class AttributionTests: XCTestCase {
    private func item(_ path: String, _ id: UInt64, bytes: UInt64 = 0) -> FileMetadata {
        FileMetadata(path: path, name: PathRules.name(of: path),
                     identity: FileIdentity(deviceID: 1, fileID: id), physicalDeviceID: 1,
                     kind: bytes == 0 ? .directory : .file, logicalSize: bytes, allocatedSize: bytes,
                     dataAllocatedSize: bytes, linkCount: 1, cloneID: nil, cloneReferenceCount: 1,
                     flags: 0, extendedFlags: 0, modificationSeconds: 0, modificationNanoseconds: 0)
    }

    func testOverflowThenDeleteDoesNotInventGrowthInUsers() {
        let branch = "/Users/example/Library/App.del"
        let store = IndexStore(rootPath: "/", records: [
            item("/", 1), item("/Users", 2), item("/Users/example", 3), item("/Users/example/Library", 4)
        ])
        let tracker = SpaceActivity(root: "/")
        store.activity = tracker
        let owner = store.beginActivityBatch(source: .live)
        XCTAssertTrue(store.apply(item(branch, 5)))
        for n in 0..<8300 {
            XCTAssertTrue(store.apply(item(branch + "/f\(n)", UInt64(n + 10), bytes: 4096)))
        }
        store.finishActivityBatch(owner)
        XCTAssertEqual(tracker.report(directory: branch, interval: nil).net, 8300 * 4096)
        XCTAssertTrue(store.remove(at: branch))
        for path in ["/", "/Users", "/Users/example", "/Users/example/Library", branch] {
            XCTAssertEqual(tracker.report(directory: path, interval: nil).net, 0, path)
        }
        let window = tracker.directoryWindow(directory: "/", interval: 3600, now: Date())
        XCTAssertTrue(window.locate(in: store, minimum: 1).isEmpty)
    }

    func testRollingWindowDropsOnlyPrefixOfFirstHour() throws {
        let base = Date(timeIntervalSince1970: 360_000)
        for hours in [3, 6, 12, 24] {
            let tracker = SpaceActivity(root: "/r", now: base)
            let now = base + Double(hours * 3600 + 1210)
            tracker.record(["/r/old/f": 811], source: .replay, now: base + 1199)
            tracker.record(["/r/a/f": 70], source: .coverage, now: base + 1201)
            tracker.record(["/r/b/f": -10], source: .live, now: base + 4300)
            tracker.record(["/r/a/f": 50], source: .live, now: now)
            let span = Double(hours * 3600)
            let report = tracker.report(directory: "/r", interval: span, now: now)
            XCTAssertEqual(report.from, base + 1200)
            XCTAssertEqual(report.net, 110)
            XCTAssertEqual(report.sources, ["coverage": 70])
            XCTAssertEqual(report.children, ["/r/a": 120, "/r/b": -10])
            XCTAssertEqual(report.trend?.points.last?.netBytes, 110)
            XCTAssertEqual(tracker.directoryWindow(directory: "/r", interval: span, now: now).net, 110)
        }
    }
}

extension AttributionTests {
    func testLargeDirectoryMoveThenRemovalBalancesBothBranches() {
        let src = "/r/a/cache", dst = "/r/b/tmp"
        let store = IndexStore(rootPath: "/r", records: [item("/r", 1), item("/r/a", 2), item("/r/b", 3)])
        let history = SpaceActivity(root: "/r")
        store.activity = history
        let owner = store.beginActivityBatch(source: .coverage)
        XCTAssertTrue(store.apply(item(src, 4)))
        for n in 0..<8500 {
            XCTAssertTrue(store.apply(item(src + "/f\(n)", UInt64(n + 10), bytes: 1024)))
        }
        store.finishActivityBatch(owner)
        XCTAssertTrue(store.move(from: src, to: dst, metadata: item(dst, 4)))
        XCTAssertEqual(history.report(directory: "/r/a", interval: nil).net, 0)
        XCTAssertEqual(history.report(directory: "/r/b", interval: nil).net, 8500 * 1024)
        XCTAssertTrue(store.remove(at: dst))
        XCTAssertEqual(history.report(directory: "/r", interval: nil).children, [:])
    }

    func testBoundarySurvivesSidecarAndPreservesPeaks() throws {
        let base = Date(timeIntervalSince1970: 1_800_000_000)
        let history = SpaceActivity(root: "/r", now: base)
        history.record(["/r/a/f": 900], source: .live, now: base + 20)
        history.record(["/r/a/f": 500], source: .live, now: base + 1300)
        history.record(["/r/a/f": -300], source: .coverage, now: base + 1310)
        let now = base + 21600 + 1200
        let full = history.archive(scope: [], eventID: 5, records: 3, allocated: 1100, now: now)
        let persisted = try JSONDecoder().decode(ActivityArchive.self, from: JSONEncoder().encode(full))
        history.record(["/r/a/f": 10], source: .live, now: now + 1)
        let recent = history.archive(scope: [], eventID: 6, records: 3, allocated: 1110, now: now + 2).recentOnly()
        XCTAssertNil(recent.boundaries)
        let restored = SpaceActivity(root: "/r", now: now + 2)
        restored.restore(try XCTUnwrap(recent.addingClosedHours(from: persisted)), scope: [], eventID: 6,
                         records: 3, allocated: 1110)
        let report = restored.report(directory: "/r/a", interval: 21600, now: now + 2)
        XCTAssertEqual(report.net, 210)
        XCTAssertEqual(report.trend?.points.map(\.netBytes), [500, 200, 210])
        XCTAssertEqual(report.sources["coverage"], -300)
        XCTAssertEqual(restored.directoryWindow(directory: "/r", interval: 21600, now: now + 120).net, 10)
        XCTAssertEqual(restored.directoryWindow(directory: "/r", interval: 21600, now: now + 2).net, 210)
        XCTAssertEqual(restored.report(directory: "/r", interval: 86400, now: now + 2).net, 1110)
        restored.clear(now: now + 2)
        XCTAssertEqual(restored.report(directory: "/r", interval: 21600, now: now + 3).net, 0)
    }

    func testLegacyHourDoesNotPretendMinutePrecision() {
        let base = Date(timeIntervalSince1970: 1_800_000_000)
        let history = SpaceActivity(root: "/r", now: base)
        let now = base + 6 * 3600 + 1250
        history.record(["/r/d/f": 900], source: .live, now: base + 12)
        var old = history.archive(scope: [], eventID: 5, records: 3, allocated: 900, now: now)
        old.boundaries = nil
        let restored = SpaceActivity(root: "/r", now: now)
        restored.restore(old, scope: [], eventID: 5, records: 3, allocated: 900)
        let report = restored.report(directory: "/r", interval: 21600, now: now)
        XCTAssertEqual(report.net, 900)
        XCTAssertEqual(report.from, base)
        XCTAssertTrue(report.limited)
        XCTAssertFalse(report.complete)
    }

    func testMinuteBreakdownDistinguishesMissingAndQuiet() throws {
        let start = Date(timeIntervalSince1970: 1_800_000_000)
        let activity = SpaceActivity(root: "/", now: start + 1)
        let key = Int(start.timeIntervalSince1970 / 60)
        XCTAssertNil(activity.rootMinute(key))
        activity.record(["/Users/a": 777], source: .coverage, limited: true, now: start + 65)
        let minute = try XCTUnwrap(activity.rootMinute(key + 1))
        XCTAssertEqual(minute.net, 777)
        XCTAssertEqual(minute.sources, ["coverage": 777])
        XCTAssertTrue(minute.limited)
        XCTAssertEqual(activity.rootMinute(key + 2)?.net, 0)
        XCTAssertNil(SpaceActivity(root: "/sub", now: start).rootMinute(key + 1))
    }
}

extension AttributionTests {
    func testMinuteBudgetRetainsLargeNestedMovesUnderWideRoot() throws {
        let base = Date(timeIntervalSince1970: 1_800_000_000)
        let history = SpaceActivity(root: "/r", now: base)
        var changes = ["/r/u/old/cache": -600_000_000 as Int64, "/r/u/new/cache": 600_000_000]
        for n in 0..<3000 { changes["/r/d\(n)"] = 1 }
        history.record(changes, source: .live, now: base + 1200)
        history.record(["/r/u/new/cache": 200], source: .live, now: base + 1261)
        let end = base + 24 * 3600 + 1190
        let report = history.report(directory: "/r/u", interval: 86400, now: end)
        XCTAssertEqual(report.net, 200)
        XCTAssertEqual(report.children, ["/r/u/old": -600_000_000, "/r/u/new": 600_000_200])
        let saved = history.archive(scope: [], eventID: 0, records: 0, allocated: 0, now: end)
        let hour = Int(base.timeIntervalSince1970) / 3600
        let slices = try XCTUnwrap(saved.boundaries?.closed[hour])
        XCTAssertLessThanOrEqual(try XCTUnwrap(slices[hour * 60 + 20]).paths.count, 128)
        XCTAssertTrue(report.limited)
        let expired = history.archive(scope: [], eventID: 0, records: 0, allocated: 0, now: end + 3600)
        XCTAssertNil(expired.boundaries?.closed[hour])
    }
}

extension AttributionTests {
    func testOverflowWithUnrelatedFoldersKeepsBothSides() {
        let store = IndexStore(rootPath: "/", records: [
            item("/", 1), item("/Users", 2), item("/Users/example", 3),
            item("/Users/example/cache", 4), item("/Users/example/temp", 5)
        ])
        let history = SpaceActivity(root: "/")
        store.activity = history
        let batch = store.beginActivityBatch(source: .live)
        for n in 0..<8192 {
            XCTAssertTrue(store.apply(item("/Users/example/cache/f\(n)", UInt64(n+10), bytes: 4096)))
        }
        for n in 0..<300 {
            XCTAssertTrue(store.apply(item("/Users/example/temp/file\(n)", UInt64(n+10000), bytes: 2_000_000)))
        }
        for n in 0..<260 {
            let dir = "/Users/example/cache/d\(n)"
            XCTAssertTrue(store.apply(item(dir, UInt64(n+12000))))
            XCTAssertTrue(store.apply(item(dir+"/f", UInt64(n+13000), bytes: 4096)))
        }
        store.finishActivityBatch(batch)
        XCTAssertTrue(store.remove(at: "/Users/example/temp"))
        XCTAssertEqual(history.report(directory: "/Users/example/temp", interval: nil).net, 0)
        XCTAssertEqual(history.report(directory: "/Users/example", interval: nil).net, 8452 * 4096)
    }
}
