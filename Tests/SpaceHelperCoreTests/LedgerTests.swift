import Foundation
import XCTest
@testable import SpaceHelperCore

/// Unbounded event list. Never shares the production parent walk, bucket
/// selection, compaction, chart sampling or UI threshold logic.
private struct ReferenceLedger {
    var rows: [(second: Int, path: String, delta: Int64, source: ActivitySource)] = []

    mutating func append(_ changes: [String: Int64], at time: Int, source: ActivitySource) {
        for (key, value) in changes { rows.append((time, key, value, source)) }
    }

    func totals(_ path: String, from: Int, through: Int) -> (Int64, [String: Int64]) {
        var net: Int64 = 0
        var sources = [String: Int64]()
        for row in rows where row.second >= from && row.second <= through &&
            (row.path == path || row.path.hasPrefix(path == "/" ? "/" : path + "/")) {
            net += row.delta
            if row.source != .live { sources[row.source.rawValue, default: 0] += row.delta }
        }
        return (net, sources.filter { $0.value != 0 })
    }
}

final class LedgerTests: XCTestCase {
    private let base = Date(timeIntervalSince1970: 1_800_000_000)

    func testEvictionNeverTurnsZeroIntoDeletion() throws {
        for (count, span) in [(140, 21600), (2050, 3600)] {
            let activity = SpaceActivity(root: "/", now: base)
            var added = ["/u/temp/f": Int64(1_000_000)]
            for n in 0..<count { added["/u/d\(n)/f"] = 2_000_000 }
            activity.record(added, source: .coverage, now: base + 1202)
            activity.record(["/u/temp/f": -1_000_000], source: .live, now: base + 1261)
            let now = base + Double(span + 601)
            let snapshot = activity.archive(scope: [], eventID: 1, records: 1, allocated: 0, now: now)
            let loaded = try JSONDecoder().decode(ActivityArchive.self, from: JSONEncoder().encode(snapshot))
            let restored = SpaceActivity(root: "/", now: now)
            restored.restore(loaded, scope: [], eventID: 1, records: 1, allocated: 0)
            for engine in [activity, restored] {
                let report = engine.report(directory: "/u/temp", interval: Double(span), now: now)
                XCTAssertEqual(report.net, 0, "width \(count)")
                XCTAssertEqual(report.sources["coverage"], 1_000_000)
                XCTAssertEqual(engine.directoryWindow(directory: "/u/temp", interval: Double(span), now: now).net, 0)
                XCTAssertEqual(engine.report(directory: "/", interval: Double(span), now: now).net, Int64(count)*2_000_000)
            }
        }
    }

    func testEdgeSampleBelongsToBothViews() {
        for offset in [0, 1200] {
            let a = SpaceActivity(root: "/", now: base - 3600)
            let start = base + Double(offset)
            a.record(["/d/f": 1234], source: .live, now: start)
            a.record(["/d/f": 333], source: .live, now: start + 10)
            let end = start + 21600
            _ = a.archive(scope: [], eventID: 1, records: 1, allocated: 1, now: end)
            let report = a.report(directory: "/", interval: 21600, now: end)
            XCTAssertEqual(report.net, 1567)
            XCTAssertEqual(report.trend?.points.last?.netBytes, 1567)
            XCTAssertEqual(a.chartHistory(directory: "/", now: end).window(start...end).trend.points.last?.netBytes, 1567)
        }
    }

    func testRandomOperationsAgainstIndependentLedger() throws {
        let engine = SpaceActivity(root: "/", now: base)
        var state: UInt64 = 0x751d9a13
        func next(_ bound: Int) -> Int {
            state = state &* 6364136223846793005 &+ 1442695040888963407
            return Int((state >> 32) % UInt64(bound))
        }
        var files = [String: Int64]()
        var reference = ReferenceLedger()
        let sources: [ActivitySource] = [.live,.coverage,.allocationProbe,.replay,.calibration,.restricted,.recovery]
        func file() -> String { "/u/d\(next(40))/sub/f\(next(80))" }
        for i in 0..<18000 {
            let time = i * 6
            let path = file(), old = files[path] ?? 0
            var changes = [String: Int64]()
            switch next(4) {
            case 0:
                changes[path] = -old
                files[path] = nil
            case 1:
                let destination = file()
                guard destination != path, old != 0 else { continue }
                changes[destination] = old - (files[destination] ?? 0)
                changes[path] = -old
                files[path] = nil
                files[destination] = old
            default:
                let size = Int64(1 + next(100000)) * 4096
                changes[path] = size - old
                files[path] = size
            }
            let source = sources[next(sources.count)]
            reference.append(changes, at: time, source: source)
            engine.record(changes, source: source, now: base + Double(time))
        }
        let end = 107_999
        let now = base + Double(end)
        let frozen = engine.archive(scope: [], eventID: 5, records: 1, allocated: 0, now: now)
        let saved = try JSONDecoder().decode(ActivityArchive.self, from: JSONEncoder().encode(frozen))
        let copy = SpaceActivity(root: "/", now: now)
        copy.restore(saved, scope: [], eventID: 5, records: 1, allocated: 0)
        for h in [1,6,12,24] {
            let cutoff = end / 60 * 60 - h * 3600
            for path in ["/","/u","/u/d1","/u/d10/sub","/u/d30"] {
                let expected = reference.totals(path, from: cutoff, through: end)
                for instance in [engine,copy] {
                    let report = instance.report(directory: path, interval: Double(h*3600), now: now)
                    XCTAssertEqual(report.net, expected.0, "\(path) \(h)")
                    XCTAssertEqual(report.sources.filter { $0.value != 0 }, expected.1)
                    XCTAssertEqual(report.trend?.points.last?.netBytes ?? 0, expected.0)
                    let chart = instance.chartHistory(directory: path, now: now)
                    let range = (base + Double(cutoff))...now
                    XCTAssertEqual(chart.window(range).trend.points.last?.netBytes ?? 0, expected.0)
                    XCTAssertEqual(instance.directoryWindow(directory: path, interval: Double(h*3600), now: now).net, expected.0)
                }
            }
        }
    }
}

extension LedgerTests {
    func testWideBatchesAgainstDirectOwnerBalances() {
        for count in [100_000, 1_000_000] {
            var insert = ActivityBatch(), remove = ActivityBatch()
            let engine = SpaceActivity(root: "/", now: base)
            var expected = [String: Int64]()
            for i in 0..<count {
                let owner = "/tree/d\(i % 4093)"
                let bytes = Int64(1 + i % 17) * 4096
                let file = owner + "/f\(i)"
                insert.add(file, bytes: bytes)
                if i % 23 == 0 { expected[owner, default: 0] += bytes }
                else { remove.add(file, bytes: -bytes) }
            }
            for (offset, batch) in [insert, remove].enumerated() {
                XCTAssertLessThanOrEqual(batch.changes.count, ActivityBatch.fileBudget + 4093)
                engine.record(batch.changes, source: .live, limited: true,
                              now: base + Double(offset * 60), owners: batch.owners)
            }
            let report = engine.report(directory: "/tree", interval: 3600, now: base + 120)
            XCTAssertEqual(report.children, expected)
            XCTAssertEqual(report.net, expected.values.reduce(0, +))
        }
    }

    func testMissingFileDetailNeverShowsOneSidedChange() {
        let engine = SpaceActivity(root: "/", now: base)
        engine.record(["/d/target": 100], source: .live, now: base)
        engine.record(["/d": -100, "/d/child/f": 80], source: .live, limited: true,
                      now: base + 70, owners: ["/d"])
        let report = engine.report(directory: "/d", interval: 3600, now: base + 80)
        XCTAssertEqual(report.children, ["/d/child": 80])
        XCTAssertEqual(report.net, 80)
        XCTAssertTrue(report.limited)
    }
}
