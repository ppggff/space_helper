import XCTest
@testable import SpaceHelperCore

final class RapidProjectionTests: XCTestCase {
    private let now = Date(timeIntervalSince1970: 720_000)
    private let directories = ["/r", "/r/a", "/r/a/up", "/r/a/down", "/r/b", "/r/b/x", "/r/b/y", "/r/b/z",
                               "/r/moved", "/r/moved/a", "/r/é", "/r/clone", "/r/small", "/r/small/d"]

    private func index() -> IndexStore {
        let paths = directories + directories.map { $0 + "/f" } + ["/r/g"]
        let records = paths.enumerated().map { i, path -> FileMetadata in
            let file = !directories.contains(path)
            return FileMetadata(path: path, identity: .init(deviceID: 1, fileID: UInt64(i + 1)), physicalDeviceID: 1,
                                kind: file ? .file : .directory, logicalSize: file ? 100 : 0, allocatedSize: file ? 100 : 0,
                                dataAllocatedSize: file ? 100 : 0, linkCount: 1, cloneID: nil, cloneReferenceCount: 0,
                                flags: 0, extendedFlags: 0, modificationSeconds: 0, modificationNanoseconds: 0)
        }
        return IndexStore(rootPath: "/r", records: records)
    }

    private func activity(_ buckets: [ActivityBucket]) -> SpaceActivity {
        let model = SpaceActivity(root: "/r", now: now)
        var snapshot = model.archive(scope: [], eventID: 9, records: 1, allocated: 0, now: now)
        snapshot.hours = Dictionary(uniqueKeysWithValues: buckets.reversed().enumerated().map { (snapshot.hour - $0, $1) })
        XCTAssertEqual(model.restore(snapshot, scope: [], eventID: 9, records: 1, allocated: 0), .exact)
        return model
    }

    private func cold(_ input: ActivityBucket) throws -> ActivityBucket {
        var bucket = input
        bucket.version.publish(try ActivitySegment(bucket: bucket))
        bucket.adoptSegment()
        return bucket
    }

    // Stubs from compacted history can massively outnumber paths with a change.
    // The reference window has the same live paths without the inert stubs.
    private func padding(significant: Bool) throws -> ActivityBucket {
        var paths = [String: Int64]()
        for i in 0...65_537 { paths["/r/elsewhere/\(i)"] = significant && i < 17_000 ? 1 : 0 }
        if significant {
            // One large child keeps all the smaller siblings during projection.
            // This exercises narrowing the closed prefix before caching.
            paths["/r/elsewhere/0"] = 100
            paths["/r/elsewhere"] = 17_099
        }
        return try cold(ActivityBucket(paths: paths, owners: Set(paths.keys), folded: Set(paths.keys), sources: [:]))
    }

    func testProjectionMatchesOrdinaryWalkAcrossMeasuresScopesAndDepth() throws {
        let older = ActivityBucket(paths: ["/r": 153, "/r/a": 0, "/r/a/up": 40, "/r/a/down": -40, "/r/é": 51,
                                           "/r/b": 60, "/r/b/x": 40, "/r/b/y": 10, "/r/b/z": 10,
                                           "/r/f": 22, "/r/g": 20, "/r/moved/a/f": -11],
                                   owners: ["/r/a", "/r/b"], folded: ["/r/moved", "/r/a/up"],
                                   sources: [ActivityBucket.duplicateAllocationKey: ["/r": 90, "/r/clone": 90, "/r/clone/f": 90]])
        let recent = ActivityBucket(paths: ["/r": 97, "/r/a/up": 35, "/r/a/down": -35, "/r/b": 40,
                                           "/r/b/x": 20, "/r/b/y": 10, "/r/b/z": 10, "/r/é": -50,
                                           "/r/f": 25, "/r/g": 21, "/r/a/up/f": 90, "/r/moved/a/f": 72],
                                    owners: ["/r/a/up", "/r/a/down"], folded: [], sources: [:])
        let control = activity([older, recent])
        let large = try activity([padding(significant: false), cold(older), recent])
        let store = index()
        for byPath in [false, true] {
            for scope in ["/r", "/r/a", "/r/b", "/r/a/up", "/r/clone", "/r/moved"] {
                let reference = control.directoryWindow(directory: scope, interval: 604_800, now: now, byPath: byPath)
                for minimum: UInt64 in [60, 80, 0, 1, 75, .max] {
                    let result = large.directoryWindow(directory: scope, interval: 604_800, now: now, byPath: byPath, minimum: minimum)
                    XCTAssertEqual(result.net, reference.net)
                    for smart in [true, false] {
                        for depth: Int? in [nil, 1, 2] {
                            XCTAssertEqual(result.locate(in: store, minimum: minimum, smart: smart, maxDepth: depth),
                                           reference.locate(in: store, minimum: minimum, smart: smart, maxDepth: depth),
                                           "\(byPath) \(scope) \(minimum) \(smart) \(String(describing: depth))")
                        }
                    }
                }
            }
        }
    }

    func testNewlyImportantNewestBranchRestoresSmallerClosedAmounts() throws {
        let closed = ActivityBucket(paths: ["/r": 94, "/r/small": 7, "/r/small/d": 7, "/r/small/d/f": 7,
                                           "/r/a": 87, "/r/a/up": 87, "/r/a/up/f": 87],
                                    owners: ["/r/small", "/r/small/d"], folded: [], sources: [:])
        let hot = ActivityBucket(paths: ["/r/f": 1], owners: [], folded: [], sources: [:])
        let reference = activity([closed, hot])
        let actual = try activity([padding(significant: true), cold(closed), hot])
        let store = index()
        func compare() {
            let control = reference.directoryWindow(directory: "/r", interval: 604_800, now: now)
            let result = actual.directoryWindow(directory: "/r", interval: 604_800, now: now, minimum: 100)
            XCTAssertEqual(result.net, control.net)
            XCTAssertEqual(result.locate(in: store, minimum: 100), control.locate(in: store, minimum: 100))
        }
        compare()
        for model in [actual, reference] { model.record(["/r/a/up/f": 13], source: .live, now: now) }
        compare()
        for model in [actual, reference] { model.record(["/r/small/d/f": 94], source: .live, now: now) }
        compare()
        let last = actual.directoryWindow(directory: "/r", interval: 604_800, now: now, minimum: 100)
        XCTAssertEqual(last.locate(in: store, minimum: 100)["/r/small/d"]?.delta, 101)
    }

    func testReadingCacheNeverConfusesMissingFoldedAndZeroValues() throws {
        let paths = Dictionary(uniqueKeysWithValues: (0..<18).map { ("/r/\($0)", Int64($0)) })
        let frozen = try cold(ActivityBucket(paths: paths, owners: Set(paths.keys), folded: ["/r/0"], sources: [:]))
        for _ in 0..<3 {
            for path in Array(paths.keys) + ["/r/absent"] {
                let row = frozen.reading(path)
                XCTAssertEqual(row.amount, paths[path])
                XCTAssertEqual(row.folded, path == "/r/0")
                XCTAssertEqual(frozen.amount(path), paths[path])
            }
        }
    }
}

extension RapidProjectionTests {
    func testBoundedHeaderAndPathMeasureMatchExpansion() throws {
        var paths: [String: Int64] = ["/r": 400, "/r/a": 0, "/r/a/f": 11, "/r/wide": -8, "/r/é": 5]
        for id in 0...8_300 { paths["/r/wide/\(id)"] = Int64(id % 13) }
        let raw = ActivityBucket(paths: paths, owners: ["/r", "/r/a", "/r/wide", "/r/zero"],
                                 folded: ["/r/a", "/r/missing/folded"],
                                 sources: ["replay": ["/r": 10, "/r/é": -2],
                                           ActivityBucket.duplicateAllocationKey: ["/r": 40, "/r/a": -4, "/r/a/f": -2,
                                               "/r/nested/added/file": 12, "/r/wide/1": 0],
                                           "duplicateAllocation.replay": ["/r": 11, "/r/é": 6]])
        let segment = try cold(raw)
        let wide = (0..<12).map { "/r/wide/\($0)" }
        for path in ["/", "/r", "/r/a", "/r/é", "/r/e\u{301}", "/r/nested", "/r/nested/added", "/r/missing/folded",
                     "/r/none/item", "/other", "/r/zero", "/r/wide"] + wide {
            for byPath in [false, true] {
                let target = (byPath ? raw.byPath : raw).reading(path)
                let actual = segment.reading(path, byPath: byPath)
                XCTAssertEqual(actual.amount, target.amount)
                XCTAssertEqual(actual.owner, target.owner)
                XCTAssertEqual(actual.folded, target.folded)
                XCTAssertEqual(actual.sources, target.sources)
                XCTAssertEqual(segment.amount(path, byPath: byPath), target.amount)
                XCTAssertEqual(Dictionary(uniqueKeysWithValues: actual.children.map { ($0.path, $0.amount) }),
                               Dictionary(uniqueKeysWithValues: target.children.map { ($0.path, $0.amount) }))
                XCTAssertEqual(Set(actual.children.filter(\.directory).map(\.path)), Set(target.children.filter(\.directory).map(\.path)))
            }
        }
    }

    func testPartialFirstHourMatchesMergedReferenceIncludingSourcesAndTrends() throws {
        let model = SpaceActivity(root: "/r", now: now)
        for minute in [1, 9, 15, 20, 26, 29, 39, 44, 56, 59, 60, 120, 150, 206, 212] {
            let amount = Int64(minute.isMultiple(of: 3) ? -minute : 2 * minute)
            model.record(["/r/a/file": amount, "/r/b/file": -3, "/r/f": -amount],
                         source: minute.isMultiple(of: 2) ? .live : .replay,
                         now: now + Double(minute * 60 + 6),
                         duplicate: minute == 29 || minute == 56 ? ["/r/a/file": 30, "/r/b/file": -7] : [:])
        }
        let ref = activityFromArchive(model.archive(scope: [], eventID: 15, records: 1, allocated: 0, now: now + 212 * 60 + 8))
        for byPath in [false, true] {
            for scope in ["/r", "/r/a", "/r/b", "/r/unknown"] {
                for minute in [186, 203, 209, 212] {
                    let end = now + Double(minute * 60 + 9)
                    let clipped = model.report(directory: scope, interval: 10_800, now: end, byPath: byPath)
                    let combined = ref.readReport(directory: scope, interval: 10_800, summaryOnly: false, now: end,
                                                  includeTrend: true, byPath: byPath) { _ in }
                    XCTAssertEqual(clipped.net, combined.net)
                    XCTAssertEqual(clipped.children, combined.children)
                    XCTAssertEqual(clipped.sources, combined.sources)
                    XCTAssertEqual(clipped.limited, combined.limited)
                    XCTAssertEqual(clipped.correction, combined.correction)
                    XCTAssertEqual(clipped.trend?.points.map(\.deltaBytes), combined.trend?.points.map(\.deltaBytes))
                    XCTAssertEqual(clipped.trend?.points.map(\.date), combined.trend?.points.map(\.date))
                    XCTAssertEqual(model.directoryWindow(directory: scope, interval: 10_800, now: end, byPath: byPath).net, combined.net)
                }
            }
        }
    }

    private func activityFromArchive(_ data: ActivityArchive) -> SpaceActivity {
        let engine = SpaceActivity(root: data.root, now: data.saved)
        XCTAssertEqual(engine.restore(data, scope: data.scope, eventID: data.eventID, records: data.records, allocated: data.allocated), .exact)
        return engine
    }
}

extension RapidProjectionTests {
    func testLargeWalkReleasesTheLiveIndexAndReadsOneRevision() {
        let store = index()
        let controller = IndexController(rootPath: "/r", store: store)
        defer { controller.stop() }
        let paths = Dictionary(uniqueKeysWithValues: (0..<5000).map { ("/r/folder-\($0)", Int64(200)) })
        let window = activity([ActivityBucket(paths: paths, owners: Set(paths.keys), folded: [], sources: [:])])
            .directoryWindow(directory: "/r", interval: 604_800, now: now)
        XCTAssertTrue(window.needsSnapshot(minimum: 100))
        XCTAssertFalse(window.needsSnapshot(minimum: 500))
        let locked = DispatchSemaphore(value: 0), release = DispatchSemaphore(value: 0)
        let finished = DispatchGroup()
        DispatchQueue.global().async(group: finished) {
            controller.withRapidStore(window: window, minimum: 100) { snapshot in
                let revision = snapshot.revision
                let bytes = snapshot.totals(at: "/r")
                locked.signal()
                XCTAssertEqual(release.wait(timeout: .now() + 10), .success)
                XCTAssertEqual(snapshot.revision, revision)
                XCTAssertEqual(snapshot.totals(at: "/r"), bytes)
                XCTAssertNotNil(snapshot.record(at: "/r/a/f"))
            }
        }
        XCTAssertEqual(locked.wait(timeout: .now() + 5), .success)
        let writer = DispatchSemaphore(value: 0)
        DispatchQueue.global().async(group: finished) {
            XCTAssertTrue(controller.withStore { $0.remove(at: "/r/a/f") })
            writer.signal()
        }
        XCTAssertEqual(writer.wait(timeout: .now() + 3), .success)
        release.signal()
        XCTAssertEqual(finished.wait(timeout: .now() + 5), .success)
        XCTAssertNil(controller.withStore { $0.record(at: "/r/a/f") })
    }
}

extension RapidProjectionTests {
    func testBoundedHintsIncludeSharedAndOrdinaryChangesAtThreshold() throws {
        let store = index()
        var archived = ["/r": Int64(5_000_000), "/r/a": 0, "/r/a/up": 50_000_000, "/r/a/down": -50_000_000]
        let extras: [String: Int64] = ["/r/clone": 120_000_000, "/r/clone/f": 120_000_000, "/r": 120_000_000]
        let recent = ActivityBucket(paths: ["/r/a": 0, "/r/a/up": 50_000_000, "/r/a/down": -50_000_000],
                                    owners: [], folded: [], sources: [:])
        let control = activity([ActivityBucket(paths: archived, owners: [], folded: [],
                                               sources: [ActivityBucket.duplicateAllocationKey: extras]), recent])
        for i in 0...65_536 { archived["/r/unused/\(i)"] = 0 }
        let full = try cold(ActivityBucket(paths: archived, owners: [], folded: [],
                                           sources: [ActivityBucket.duplicateAllocationKey: extras]))
        XCTAssertNotNil(full.cold?.hints)
        let large = activity([full, recent])
        for scope in ["/r", "/r/a", "/r/clone"] {
            for byPath in [false, true] {
                for threshold: UInt64 in [100_000_000, 100_000_001, 1_000_000] {
                    let expected = control.directoryWindow(directory: scope, interval: 604_800, now: now, byPath: byPath)
                    let actual = large.directoryWindow(directory: scope, interval: 604_800, now: now, byPath: byPath,
                                                       minimum: threshold)
                    XCTAssertEqual(actual.net, expected.net)
                    XCTAssertEqual(actual.locate(in: store, minimum: threshold), expected.locate(in: store, minimum: threshold))
                }
            }
        }
        let wide = Dictionary(uniqueKeysWithValues: (0..<5000).map { ("/r/path-\($0)/f", Int64(100_000_000)) })
        let fallback = try cold(ActivityBucket(paths: wide, owners: [], folded: [], sources: [:]))
        XCTAssertNil(fallback.cold?.hints)
        var plan = RapidProjection("/r", minimum: 100_000_000, count: 1)
        plan.consider(fallback, byPath: false)
        XCTAssertEqual(plan.parents.count, 5001)
    }
}
