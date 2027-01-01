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
        XCTAssertEqual(tracker.report(directory: branch, interval: 604_800).net, 8300 * 4096)
        XCTAssertTrue(store.remove(at: branch))
        for path in ["/", "/Users", "/Users/example", "/Users/example/Library", branch] {
            XCTAssertEqual(tracker.report(directory: path, interval: 604_800).net, 0, path)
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
        XCTAssertEqual(history.report(directory: "/r/a", interval: 604_800).net, 0)
        XCTAssertEqual(history.report(directory: "/r/b", interval: 604_800).net, 8500 * 1024)
        XCTAssertTrue(store.remove(at: dst))
        XCTAssertEqual(history.report(directory: "/r", interval: 604_800).children, [:])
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
        XCTAssertEqual(history.report(directory: "/Users/example/temp", interval: 604_800).net, 0)
        XCTAssertEqual(history.report(directory: "/Users/example", interval: 604_800).net, 8452 * 4096)
    }
}

extension AttributionTests {
    func testFullReplacementBalancesDeepSiblingsAndRechecksStaleComparison() throws {
        let root = "/r"
        let folders = [item(root, 1), item("/r/u", 2), item("/r/u/a", 3), item("/r/u/b", 4)]
        for source in [ActivitySource.recovery, .calibration] {
            let old = IndexStore(rootPath: root, records: folders + [item("/r/u/a/f", 5, bytes: 794742784)])
            let new = IndexStore(rootPath: root, records: folders + [
                item("/r/u/a/f", 5, bytes: 784658432), item("/r/u/b/file", 6, bytes: 10084352)
            ])
            let h = SpaceActivity(root: root)
            old.activity = h
            let prepared = try XCTUnwrap(old.prepareComparison(with: new, cancellation: ScanCancellation()))()
            if source == .calibration {
                XCTAssertTrue(new.apply(item("/r/u/b/file", 6, bytes: 10084353)))
            }
            let owner = old.beginActivityBatch(source: source)
            old.takeContents(from: new, discardingSource: true, comparison: prepared)
            old.finishActivityBatch(owner)
            let report = h.report(directory: "/r/u", interval: 604_800)
            let extra: Int64 = source == .calibration ? 1 : 0
            XCTAssertEqual(report.net, extra)
            XCTAssertEqual(report.children, ["/r/u/a": -10084352, "/r/u/b": 10084352 + extra])
            XCTAssertEqual(h.report(directory: "/r/u/a", interval: 604_800).sources[source.rawValue], -10084352)
        }
    }

    func testFullReplacementPreservesDeepRemovalAndFirstScanIsBaseline() {
        let root = "/r", path = "/r/a/sub"
        let store = IndexStore(rootPath: root)
        let h = SpaceActivity(root: root)
        store.activity = h
        let old = [item(root, 1), item("/r/a", 2), item(path, 3)] +
            (0..<7082).map { item(path + "/f\($0)", UInt64($0 + 10), bytes: $0 == 0 ? 1126817792 : 4096) }
        store.takeContents(from: IndexStore(rootPath: root, records: old))
        XCTAssertEqual(h.report(directory: root, interval: 604_800).net, 0)
        let before = store.totals(at: path)!.allocatedSize
        let new = [item(root, 1), item("/r/a", 8000), item(path, 8001)] +
            (0..<4).map { item(path + "/f\($0)", UInt64($0 + 9000), bytes: 4096) }
        store.takeContents(from: IndexStore(rootPath: root, records: new))
        XCTAssertEqual(h.report(directory: path, interval: 604_800).net, 16384 - before)
        store.takeContents(from: IndexStore(rootPath: root, records: [item(root, 1)]))
        XCTAssertEqual(h.report(directory: path, interval: 604_800).net, -before)
    }

    func testRestartDiscountsOnlyAlreadyRecordedOwnerChanges() throws {
        let h = SpaceActivity(root: "/")
        h.markIndexFreeze(eventID: 10, records: 4, allocated: 200)
        h.record(["/u/a/f": 80, "/u/b/f": -10], source: .live)
        h.markIndexFreeze(eventID: 11, records: 4, allocated: 270)
        h.record(["/u/a/f": 30], source: .live)
        let archive = h.archive(scope: ["disk"], eventID: 12, records: 4, allocated: 300)
        let copy = try JSONDecoder().decode(ActivityArchive.self, from: JSONEncoder().encode(archive.recentOnly()))
        for (id, size, delta) in [(10, 200, 120), (11, 270, 40)] {
            let resumed = SpaceActivity(root: "/")
            resumed.restore(copy, scope: ["disk"], eventID: UInt64(id), records: 4, allocated: Int64(size))
            resumed.record(["/u/a/f": Int64(delta), "/u/c/new": 15], source: .replay)
            resumed.caughtUp()
            resumed.caughtUp()
            let r = resumed.report(directory: "/u", interval: 604_800)
            XCTAssertEqual(r.children["/u/a"], 110 + 10)
            XCTAssertEqual(r.children["/u/c"], 15)
            XCTAssertEqual(r.net, 100 + (id == 10 ? 35 : 25))
            XCTAssertEqual(resumed.report(directory: "/u/a", interval: 3600).net, 120)
        }
    }
}

extension AttributionTests {
    func testLateBalancedChangeUpdatesSealedWindowAndItsCache() {
        let start = Date(timeIntervalSince1970: 1_800_000_000)
        let history = SpaceActivity(root: "/r", now: start)
        history.record(["/r/y/f": 70], source: .live, now: start + 1601)
        history.record(["/r/y/f": -70], source: .live, now: start + 1701)
        history.record(["/r/x/f": 1], source: .live, now: start + 3401)
        _ = history.archive(scope: [], eventID: 1, records: 2, allocated: 1, now: start + 3601)
        let query = start + 6 * 3600 + 1650
        XCTAssertEqual(history.report(directory: "/r/y", interval: 21600, now: query).net, -70)
        history.record(["/r/y/f": 90, "/r/z/f": -90], source: .restricted, now: start + 1801)
        let updated = history.report(directory: "/r/y", interval: 21600, now: query)
        XCTAssertEqual(updated.net, 20)
        XCTAssertFalse(updated.limited)
        let gap = history.report(directory: "/r", interval: 21600, now: query)
        XCTAssertEqual(gap.net, -69)
    }

    func testCheckpointIdentityDisambiguatesEqualTimesAndTotals() throws {
        let start = Date(timeIntervalSince1970: 1_800_000_000)
        let old = SpaceActivity(root: "/r", now: start)
        let first = UUID(), second = UUID()
        old.attachIndexCheckpoint(savedAt: start, checkpointID: first, baseID: first,
                                  eventID: 7, records: 4, allocated: 100)
        old.record(["/r/a/f": -100, "/r/b/f": 100], source: .live, now: start + 1)
        old.markIndexFreeze(savedAt: start, eventID: 7, records: 4, allocated: 100, checkpointID: second)
        let archive = old.archive(scope: ["journal"], eventID: 7, records: 4, allocated: 100, now: start + 2)
        let restored = SpaceActivity(root: "/r", now: start + 3)
        XCTAssertEqual(restored.restore(archive, scope: ["journal"], eventID: 7, records: 4, allocated: 100,
                                        indexSavedAt: start, checkpointID: first), .anchored)
        restored.record(["/r/a/f": -100, "/r/b/f": 100], source: .replay, now: start + 4)
        XCTAssertEqual(restored.report(directory: "/r/b", interval: 3600, now: start + 5).net, 100)
        let unknown = SpaceActivity(root: "/r", now: start + 3)
        XCTAssertEqual(unknown.restore(archive, scope: ["journal"], eventID: 7, records: 4, allocated: 100,
                                       indexSavedAt: start, checkpointID: UUID()), .unverified)
        XCTAssertTrue(unknown.report(directory: "/r", interval: 3600, now: start + 5).gap)
    }

    func testBalancedMoveAndSecondInterruptionShareOnlyMatchedCheckpoint() throws {
        let date = Date(timeIntervalSince1970: 1_800_000_000)
        let first = SpaceActivity(root: "/")
        first.markIndexFreeze(savedAt: date, eventID: 7, records: 5, allocated: 100)
        first.record(["/u/a/f": -100, "/u/b/f": 100], source: .live)
        let saved = first.archive(scope: ["volume"], eventID: 7, records: 5, allocated: 100)
        let next = SpaceActivity(root: "/")
        next.restore(saved, scope: ["volume"], eventID: 7, records: 5, allocated: 100, indexSavedAt: date)
        next.markIndexFreeze(savedAt: date, eventID: 7, records: 5, allocated: 100)
        next.record(["/u/b/f": 100], source: .replay)
        XCTAssertEqual(next.report(directory: "/u/b", interval: 604_800).net, 100)
        let interrupted = next.archive(scope: ["volume"], eventID: 9, records: 6, allocated: 200)
        let copy = try JSONDecoder().decode(ActivityArchive.self, from: JSONEncoder().encode(interrupted))
        for (cursor, records, allocated) in [(7,5,100),(9,6,200)] {
            let again = SpaceActivity(root: "/")
            again.restore(copy, scope: ["volume"], eventID: UInt64(cursor), records: records,
                          allocated: Int64(allocated), indexSavedAt: date)
            if cursor == 7 { again.record(["/u/b/f": 100], source: .replay) }
            again.record(["/u/a/f": -100], source: .replay)
            again.caughtUp()
            XCTAssertEqual(again.report(directory: "/u", interval: 3600).children, ["/u/a": -100, "/u/b": 100])
        }
    }

    func testReplayFromNewerIndexAndAllocationProbeDoNotDuplicate() {
        let original = SpaceActivity(root: "/")
        let saved = original.archive(scope: ["volume"], eventID: 10, records: 2, allocated: 100)
        let live = SpaceActivity(root: "/")
        live.restore(saved, scope: ["volume"], eventID: 15, records: 2, allocated: 100)
        live.record(["/app/chrome": -10], source: .replay)
        live.caughtUp()
        live.record(["/app/chrome": -20], source: .allocationProbe)
        let report = live.report(directory: "/app", interval: 604_800)
        XCTAssertEqual(report.net, -30)
        XCTAssertEqual(report.sources, ["replay": -10, "allocationProbe": -20])
        XCTAssertEqual(report.directoryRate, 0)
    }
}


extension AttributionTests {
    func testRejectedDeltaUsesMatchingBaseWithoutDoublePosting() throws {
        let base = Date(timeIntervalSince1970: 1_800_000_000)
        let first = SpaceActivity(root: "/")
        first.markIndexFreeze(savedAt: base, eventID: 50, records: 316, allocated: 794742784)
        first.record(["/u/other/file": 4096], source: .live)
        let saved = first.archive(scope: ["disk"], eventID: 52, records: 317, allocated: 794746880)
        let live = SpaceActivity(root: "/")
        live.restore(saved, scope: ["disk"], eventID: 0, records: 316, allocated: 794742784,
                     indexSavedAt: base)
        live.record(["/u/other": 4096, "/app/versions/159": -10084352], source: .recovery,
                    owners: ["/u/other", "/app/versions/159"])
        live.caughtUp()
        XCTAssertEqual(live.report(directory: "/app/versions/159", interval: 604_800).net, -10084352)
        XCTAssertEqual(live.report(directory: "/u/other", interval: 604_800).net, 4096)
        XCTAssertEqual(live.report(directory: "/", interval: 604_800).net, 4096 - 10084352)
        let wrong = SpaceActivity(root: "/")
        wrong.restore(saved, scope: ["disk"], eventID: 0, records: 316, allocated: 794742784,
                      indexSavedAt: base - 1)
        wrong.record(["/u/other/file": 4096], source: .recovery)
        XCTAssertEqual(wrong.report(directory: "/", interval: 604_800).net, 4096)
    }
}
