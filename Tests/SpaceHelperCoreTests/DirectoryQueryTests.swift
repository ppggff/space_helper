import XCTest
@testable import SpaceHelperCore

final class DirectoryQueryTests: XCTestCase {
    let start = Date(timeIntervalSince1970: 1_800_000_000)

    func testHistoricalDepthAndRemainders() throws {
        let activity = SpaceActivity(root: "/r", now: start)
        activity.record(["/r/a/b/f": -400, "/r/a/add": 100, "/r/a/b/c/f": 200, "/r/direct": 50],
                        source: .live, now: start + 2)
        let snapshot = try activity.timelineHistory(from: start, through: start + 5, now: start + 10)
            .analysisSnapshot(directory: "/r")
        let sizes: [String: Int64] = ["/r/a": 800, "/r/a/b": 500, "/r/a/b/c": 200]
        let top = try snapshot.rapid(minimum: 50, smart: false, maxDepth: 1, sizes: sizes)
        XCTAssertEqual(top.mapValues(\.delta), ["/r/a": -100, "/r": 50])
        let deep = try snapshot.rapid(minimum: 50, smart: false, maxDepth: nil, sizes: sizes)
        XCTAssertEqual(deep.mapValues(\.delta), ["/r/a": 100, "/r/a/b": -400, "/r/a/b/c": 200, "/r": 50])
        XCTAssertEqual(deep["/r/a"]?.bytes, 300)
        XCTAssertEqual(deep["/r/a/b"]?.bytes, 300)
        XCTAssertNil(deep["/r"]?.bytes)
        XCTAssertEqual(deep.values.reduce(0) { $0 + $1.delta }, snapshot.summary.net)
        let missing = try snapshot.rapid(minimum: 50, smart: true, maxDepth: nil, sizes: ["/r/a": 800])
        XCTAssertNil(missing["/r/a"]?.bytes)
    }

    func testSmartGroupingAndCancellationOfSiblings() throws {
        let activity = SpaceActivity(root: "/r", now: start)
        activity.record(["/r/a/x/f": 60, "/r/a/y/f": 20, "/r/a/z/f": 20,
                         "/r/b/x/f": -80, "/r/b/y/f": 80], source: .live, now: start + 2)
        let snapshot = try activity.timelineHistory(from: start, through: start + 5, now: start + 10)
            .analysisSnapshot(directory: "/r")
        let smart = try snapshot.rapid(minimum: 50, smart: true, maxDepth: nil, sizes: [:])
        XCTAssertEqual(smart.mapValues(\.delta), ["/r/a": 100, "/r/b/x": -80, "/r/b/y": 80])
        let deep = try snapshot.rapid(minimum: 50, smart: false, maxDepth: nil, sizes: [:])
        XCTAssertEqual(deep.mapValues(\.delta), ["/r/a/x": 60, "/r/b/x": -80, "/r/b/y": 80])
    }

    func testDeepRollbackUsesEndpointAndRejectsUnavailableSizes() throws {
        let activity = SpaceActivity(root: "/r", now: start)
        activity.record(["/r/a/b/f": 100], source: .live, now: start + 3)
        activity.record(["/r/a/b/f": 20], source: .live, now: start + 6)
        let read = activity.timelineRead(now: start + 10)
        let query = try read.directoryQuery(directory: "/r", at: start, through: start + 5,
            sizes: ["/r": 150, "/r/a": 150], issues: [])
        XCTAssertEqual(query.page.change?.net, 100)
        XCTAssertEqual(query.page.directory.estimatedBytes, 130)
        XCTAssertEqual(query.snapshot.deepFolders, ["/r/a/b"])
        XCTAssertEqual(try query.estimates(current: ["/r/a/b": 150])["/r/a/b"], 130)
        XCTAssertNil(try query.estimates(current: ["/r/a/b": 1])["/r/a/b"])
        let blocked = try read.directoryQuery(directory: "/r", at: start + 3, through: nil,
            sizes: ["/r": 150, "/r/a": 150], issues: ["/r/a/b/missing"])
        XCTAssertNil(try blocked.estimates(current: ["/r/a/b": 150])["/r/a/b"])
        XCTAssertEqual(blocked.page.change?.net, 100)
    }
}

extension DirectoryQueryTests {
    func testPointHitTestingAndDownsamplingKeepObservationDelta() throws {
        let samples = (0..<300).map { i in
            ActivityTrendPoint(date: start + Double(i), deltaBytes: 10, netBytes: Int64(i + 1) * 10)
        }
        let trend = ActivityTrend(from: start, through: start + 3600, resolution: 1,
                                  points: samples, gaps: [(start + 50)..<(start + 60)])
        let reduced = trend.sampled(width: 120).sampled(width: 80)
        let retained = try XCTUnwrap(reduced.points.first { $0.deltaBytes > 10 })
        XCTAssertEqual(retained.observationDelta, 10)
        XCTAssertEqual(reduced.points.reduce(0) { $0 + $1.deltaBytes }, 3000)
        let decoded = try JSONDecoder().decode(ActivityTrend.self, from: JSONEncoder().encode(reduced))
        XCTAssertEqual(decoded, reduced)
        XCTAssertEqual(trend.observation(at: start + 3.5, tolerance: 1)?.date, start + 3)
        XCTAssertNil(trend.observation(at: start + 55, tolerance: 60))
        let single = ActivityTrend(from: start, through: start + 100, resolution: 1,
                                   points: [samples[49]], gaps: trend.gaps)
        XCTAssertNil(single.observation(at: start + 60, tolerance: 30))
        XCTAssertNil(single.observation(at: start + 10, tolerance: 1))
        XCTAssertEqual(single.observation(at: start + 48, tolerance: 1), samples[49])
    }

    func testLiveAndHistoricalRapidParityAcrossDepthAndThreshold() throws {
        func item(_ path: String, _ id: UInt64, _ size: UInt64? = nil) -> FileMetadata {
            FileMetadata(path: path, identity: .init(deviceID: 1, fileID: id), physicalDeviceID: 1,
                         kind: size == nil ? .directory : .file, logicalSize: size ?? 0, allocatedSize: size ?? 0,
                         dataAllocatedSize: size ?? 0, linkCount: 1, cloneID: nil, cloneReferenceCount: 0, flags: 0,
                         extendedFlags: 0, modificationSeconds: 0, modificationNanoseconds: 0)
        }
        let paths = ["/r", "/r/a", "/r/a/b", "/r/a/b/c", "/r/a/d", "/r/a/e", "/r/x", "/r/x/y"]
        let records = paths.enumerated().map { item($0.element, UInt64($0.offset + 1)) }
        let store = IndexStore(rootPath: "/r", records: records + paths.enumerated().map {
            item($0.element + "/f", UInt64($0.offset + 101), 1000)
        })
        let activity = SpaceActivity(root: "/r", now: start)
        for i in 0..<12 {
            let changes = Dictionary(uniqueKeysWithValues: paths.enumerated().map {
                ($0.element + "/f", Int64((17 * $0.offset + 13 * i) % 61 - 30))
            })
            activity.record(changes, source: .live, now: start + Double(i + 1))
        }
        let window = activity.directoryWindow(directory: "/r", interval: 604_800, now: start + 20)
        let snapshot = try activity.timelineHistory(from: start, through: start + 20, now: start + 20)
            .analysisSnapshot(directory: "/r")
        for threshold: UInt64 in [0, 5, 20, 50, 100] {
            for depth: Int? in [nil, 1, 2, 3, 12] {
                for smart in [false, true] {
                    let live = window.locate(in: store, minimum: threshold, smart: smart, maxDepth: depth)
                    let historical = try snapshot.rapid(minimum: threshold, smart: smart, maxDepth: depth, sizes: [:])
                    XCTAssertEqual(live.mapValues(\.delta), historical.mapValues(\.delta))
                    XCTAssertEqual(live.mapValues(\.remainder), historical.mapValues(\.remainder))
                }
            }
        }
    }
}
