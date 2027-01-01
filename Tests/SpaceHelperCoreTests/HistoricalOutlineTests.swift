import XCTest
@testable import SpaceHelperCore

final class HistoricalOutlineTests: XCTestCase {
    private func history(_ buckets: [ActivityBucket], byPath: Bool = false) -> TimelineHistory {
        TimelineHistory(from: 10, through: 20, buckets: buckets, gap: false,
                        unavailable: [], root: "/r", byPath: byPath)
    }

    private func archived(_ value: ActivityBucket) throws -> ActivityBucket {
        var saved = value
        saved.version.publish(try ActivitySegment(bucket: value))
        saved.adoptSegment()
        return saved
    }

    private func zeroDirectories() -> [String: Int64] {
        var paths = ["/r": Int64(0), "/r/large": 0]
        for i in 0..<200 {
            let parent = "/r/large/d\(i)"
            paths[parent] = 0
            for j in 0..<8 {
                let branch = parent + "/b\(j)"
                paths[branch] = 0
                for k in 0..<10 { paths[branch + "/z\(k)"] = 0 }
            }
        }
        return paths
    }

    func testLargeComponentPoolRestoresExactUTF8AcrossPrefixAndGroupBoundaries() throws {
        var names = (0..<65_600).map { "parent-with-a-long-shared-prefix-\($0)" }
        let long = String(repeating: "磁", count: 110)
        let special = ["", "📁", "📂", "é", "e\u{301}", "太", "大", "大", long, long + "a", long + "b", "很短"]
        for i in [1, 10, 31, 65_580] {
            names.replaceSubrange(i..<(i + special.count), with: special)
        }
        let storage = try HistoricalChangeTree.Components(names)
        for i in names.indices.reversed() {
            guard names[i].utf8.elementsEqual(storage[i].utf8) else { return XCTFail("Spelling at \(i)") }
        }
    }

    func testLargeLinkTableRoundTripsLeavesBranchesAndUncommonReferences() throws {
        typealias Link = HistoricalChangeTree.Link
        var links = ColumnBuffer<Link>()
        for i: Int32 in 0..<140_000 {
            let name = i.isMultiple(of: 113) ? Int32.max : i
            let first: Int32 = i < 16 || i.isMultiple(of: 3) ? -1 : i - 10
            let next: Int32 = i < 16 || i.isMultiple(of: 5) ? -1 : (i.isMultiple(of: 23) ? i - 9 : i - 1)
            let amounts: Int32 = i.isMultiple(of: 29) ? 12345 : (i % 2 + 1)
            links.append(Link(name: name, first: first, next: next, amounts: amounts))
        }
        let storage = try HistoricalChangeTree.Links(links, compact: true)
        for i in links.indices.reversed() {
            guard links[i] == storage[i] else { return XCTFail("Link at \(i)") }
        }
        let original = HistoricalChangeTree.Link(name: 9876, first: 777, next: 333, amounts: 93)
        let frozen = try HistoricalChangeTree.Links(links, compact: false)
        let previous = links[80_000]
        links[80_000] = original
        XCTAssertEqual(links[80_000], original)
        XCTAssertEqual(frozen[80_000], previous)
        XCTAssertEqual(storage[80_000], previous)
    }

    func testBlockedZeroBranchesLeaveNoLargeUnreachableTable() throws {
        var paths = ["/r": Int64(0), "/r/large": 0]
        var leaves = Set<String>()
        for i in 0..<200 {
            let folder = "/r/large/d\(i)"
            paths[folder] = 0
            for j in 0..<90 {
                let leaf = folder + "/unique-\(i)-\(j)"
                leaves.insert(leaf)
                paths[leaf] = 0
            }
        }
        let source = try archived(ActivityBucket(paths: paths, owners: Set(paths.keys), folded: leaves, sources: [:]))
        let result = try history([source]).analysisSnapshot(directory: "/r", blocked: ["/r/large"])
        XCTAssertEqual(result.summary.unknownChildren, ["/r/large"])
        XCTAssertTrue(result.deepFolders.isEmpty)
        XCTAssertLessThan(result.estimatedBytes, 32 * 1024)

        // A later hour can also touch every branch that was initially shared.
        let updated = ActivityBucket(paths: paths.mapValues { _ in 1 }, owners: Set(paths.keys), folded: [], sources: [:])
        let merged = try history([source, updated]).analysisSnapshot(directory: "/r")
        let direct = try history([source.expanded(), updated]).analysisSnapshot(directory: "/r")
        XCTAssertEqual(merged.tree.deepFolderCount, direct.tree.deepFolderCount)
        XCTAssertEqual(merged.deepFolders, direct.deepFolders)
        XCTAssertEqual(try merged.analysis(minimum: 0, options: .init()), try direct.analysis(minimum: 0, options: .init()))
    }

    func testSharedZeroDirectoriesReopenOnlyTheChangedBranchAndPreserveFoldAndCoverage() throws {
        let paths = zeroDirectories()
        let folds = Set(paths.keys.filter { $0.hasSuffix("/z0") })
        let live = ActivityBucket(paths: paths, owners: Set(paths.keys), folded: folds, sources: [:])
        let cold = try archived(live)
        let parent = "/r/large/d2/b0"
        let edit = ActivityBucket(paths: ["/r": 7, "/r/large": 7, "/r/large/d2": 7, parent: 7,
            parent + "/z0": 10, parent + "/z0/f": 10, parent + "/z1": -3, parent + "/z1/f": -3],
            owners: ["/r", "/r/large", "/r/large/d2", parent, parent + "/z0", parent + "/z1"],
            folded: [], sources: [:])
        let blocked: Set<String> = ["/r/large/d5/b2", "/r/large/d80/b3/z1/missing"]
        var options = AnalysisOptions(limit: 20_000)
        options.expansion = .expanded
        let expected = try history([live, edit]).analysisSnapshot(directory: "/r", blocked: blocked)
        let outline = try expected.analysis(minimum: 0, options: options)
        XCTAssertEqual(outline.unknown, 10)
        XCTAssertEqual(outline.shrinkage, -3)
        for order in [[cold, edit], [edit, cold], [cold, cold, edit], [cold, edit, cold]] {
            let snapshot = try history(order).analysisSnapshot(directory: "/r", blocked: blocked)
            XCTAssertEqual(snapshot.tree.deepFolderCount, expected.deepFolders.count)
            XCTAssertEqual(snapshot.deepFolders, expected.deepFolders)
            XCTAssertEqual(snapshot.summary.unknownChildren, expected.summary.unknownChildren)
            XCTAssertEqual(try snapshot.analysis(minimum: 0, options: options), outline)
            XCTAssertEqual(try snapshot.rapid(minimum: 0, smart: true, maxDepth: nil, sizes: [:]),
                           try expected.rapid(minimum: 0, smart: true, maxDepth: nil, sizes: [:]))
        }
    }

    func testAdjacentPointListingsRecheckReplayMeasureGapsDirectoryAndCurrentSizes() throws {
        var paths = zeroDirectories()
        let deltas = ["/r": Int64(20), "/r/a": 20, "/r/a/f": 20]
        paths.merge(deltas) { _, new in new }
        let bucket = try archived(ActivityBucket(paths: paths, owners: Set(paths.keys).subtracting(["/r/a/f"]),
            folded: ["/r/large"], sources: ["replay": deltas, "duplicateAllocation": deltas.mapValues { _ in 7 }]))
        var value = history([bucket])
        func read(_ size: Int64 = 100) throws -> HistoricalDirectoryPage.Row {
            try value.distribution(directory: "/r", sizes: ["/r": size, "/r/a": size], indexIssues: []).directory
        }
        XCTAssertTrue(TimelineBucket.listing("/r", bucket: bucket, in: value).fitsCache)
        XCTAssertNil(try read().estimatedBytes)
        value.bridgedReplayBuckets.insert(ObjectIdentifier(bucket.version))
        XCTAssertEqual(try read().estimatedBytes, 80)
        XCTAssertEqual(try read(200).estimatedBytes, 180)
        value.byPath = true
        XCTAssertEqual(try read().estimatedBytes, 73)
        let nested = try value.distribution(directory: "/r/a", sizes: ["/r/a": 80], indexIssues: [])
        XCTAssertEqual(nested.directory.estimatedBytes, 53)
        XCTAssertEqual(try read().estimatedBytes, 73)
        value.rollbackInterrupted = true
        XCTAssertNil(try read().estimatedBytes)
        value.rollbackInterrupted = false
        value.opaqueBuckets.insert(ObjectIdentifier(bucket.version))
        XCTAssertTrue(try read().detailsMissing)
        XCTAssertNil(try read().estimatedBytes)
        value.opaqueBuckets = []
        value.bridgedReplayBuckets = []
        XCTAssertNil(try read().estimatedBytes)
    }

    func testRollingAnalysisGroupsFileNetsAcrossHotAndArchivedHoursAndKeepsSingleGroupsClosed() throws {
        let start = Date(timeIntervalSince1970: 1_800_000_000)
        let now = start + 7200
        let activity = SpaceActivity(root: "/r", now: now)
        var saved = activity.archive(scope: [], eventID: 0, records: 0, allocated: 0, now: now)
        saved.began = start
        let first = ActivityBucket(paths: ["/r": 25, "/r/a": 20, "/r/a/f": 35, "/r/a/g": -15,
                                           "/r/b": 5, "/r/b/file": 5],
            owners: ["/r", "/r/a", "/r/b"], folded: [], sources: [
                "duplicateAllocation": ["/r": 7, "/r/a": 7, "/r/a/g": 7]
            ])
        saved.hours[saved.hour - 2] = try archived(first)
        saved.hours[saved.hour - 1] = ActivityBucket(paths: ["/r": -12, "/r/a": -12, "/r/a/f": -12],
            owners: ["/r", "/r/a"], folded: [], sources: [:])
        XCTAssertEqual(activity.restore(saved, scope: [], eventID: 0, records: 0, allocated: 0), .exact)
        let cache = AnalysisCache()
        var options = AnalysisOptions()
        options.expansion = .expanded
        for byPath in [false, true, false] {
            for minimumOnly in [false, true] {
                options.meetsMinimumOnly = minimumOnly
                let page = try activity.analysis(directory: "/r", interval: 604_800, now: now, minimum: 1,
                                                  options: options, cache: cache, reuse: true, byPath: byPath)
                XCTAssertNil(page.timeline)
                XCTAssertEqual(page.net, byPath ? 20 : 13)
                XCTAssertEqual(page.growth, 28)
                XCTAssertEqual(page.shrinkage, byPath ? -8 : -15)
                XCTAssertEqual(page.unknown, 0)
                XCTAssertEqual(page.rows.filter { $0.kind == .files }.map(\.delta), [23, byPath ? -8 : -15])
                XCTAssertFalse(page.rows.contains { $0.kind == .file })
                XCTAssertNil(try XCTUnwrap(page.rows.first { $0.path == "/r/b" }).expanded)
            }
        }
    }

    func testRollingCacheDoesNotKeepReplacedBucketsOrTheirPreparedSegmentsAlive() throws {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let activity = SpaceActivity(root: "/r", now: now)
        let cache = AnalysisCache()
        activity.record(["/r/a/file": 90], source: .live, now: now)
        weak var obsolete: ActivityBucket.Version?
        weak var prepared: ActivitySegment?
        try autoreleasepool {
            let bucket = try XCTUnwrap(activity.directoryBuckets(interval: 604_800, now: now).first)
            let segment = try ActivitySegment(bucket: bucket)
            bucket.version.publish(segment)
            obsolete = bucket.version
            prepared = segment
            let result = try activity.analysis(directory: "/r", interval: 604_800, now: now,
                                               minimum: 1, options: .init(), cache: cache)
            XCTAssertEqual(result.net, 90)
        }
        activity.clear(now: now)
        XCTAssertNil(obsolete)
        XCTAssertNil(prepared)
        let result = try activity.analysis(directory: "/r", interval: 604_800, now: now,
                                           minimum: 1, options: .init(), cache: cache)
        XCTAssertTrue(result.rows.isEmpty)
        XCTAssertEqual(result.net, 0)
    }

    func testArchivedProjectionMatchesExpandedBucketIncludingImplicitAncestorsAndCorrections() throws {
        let original = ActivityBucket(paths: ["/r": 8, "/r/a": 8, "/r/a/f": 8],
            owners: ["/r", "/r/a", "/r/b"], folded: [], sources: [
                "duplicateAllocation": ["/r": 10, "/r/a": 4, "/r/a/f": 4, "/r/b": 6, "/r/b/c/file": 6],
                "coverage": ["/r/a": 2],
                "duplicateAllocation.coverage": ["/r/a": -2],
                "duplicateAllocation.restricted": ["/r/b": 3]
            ])
        let stored = try archived(original)
        let data = try XCTUnwrap(stored.cold).bytes
        let current: [String: Int64] = ["/r": 100, "/r/a": 40, "/r/b": 60]
        let a = history([stored], byPath: true)
        let b = history([original.byPath])
        let actual = try a.distribution(directory: "/r", sizes: current, indexIssues: [])
        let expanded = try b.distribution(directory: "/r", sizes: current, indexIssues: [])
        XCTAssertEqual(actual.directory, expanded.directory)
        XCTAssertEqual(actual.children, expanded.children)
        XCTAssertEqual(actual.children.first { $0.path == "/r/a" }?.estimatedBytes, 28)
        XCTAssertNil(actual.children.first { $0.path == "/r/b" }?.estimatedBytes)
        let x = try a.analysisSnapshot(directory: "/r")
        let y = try b.analysisSnapshot(directory: "/r")
        var options = AnalysisOptions()
        options.expansion = .expanded
        XCTAssertEqual(try x.analysis(minimum: 0, options: options), try y.analysis(minimum: 0, options: options))
        XCTAssertTrue(x.deepFolders.contains("/r/b/c"))
        XCTAssertEqual(x.summary.net, 18)
        XCTAssertEqual(try history([stored]).changes(in: "/r").net, 8)
        XCTAssertEqual(stored.cold?.bytes, data)
    }

    func testSharedDescendantsKeepIndependentPathsAndOpposingChangesNetBeforeFiltering() throws {
        let roots = ["/r/a", "/r/b", "/r/c"]
        var values = ["/r": Int64(240)]
        var owners: Set<String> = ["/r"]
        for path in roots {
            values[path] = 80
            values[path + "/child"] = 80
            values[path + "/child/grow"] = 100
            values[path + "/child/shrink"] = -20
            owners.formUnion([path, path + "/child"])
        }
        let first = ActivityBucket(paths: values, owners: owners, folded: [], sources: [:])
        let second = ActivityBucket(paths: ["/r": -100, "/r/a": -100, "/r/a/child": -100,
                                            "/r/a/child/grow": -100],
                                    owners: ["/r", "/r/a", "/r/a/child"], folded: [], sources: [:])
        let frozen = try history([archived(first), second]).analysisSnapshot(directory: "/r")
        var options = AnalysisOptions()
        options.expansion = .expanded
        let page = try frozen.analysis(minimum: 0, options: options)
        XCTAssertEqual(page.net, 140)
        XCTAssertEqual(page.growth, 200)
        XCTAssertEqual(page.shrinkage, -60)
        XCTAssertEqual(Set(page.rows.map(\.id)).count, page.rows.count)
        XCTAssertFalse(page.rows.contains { $0.path == "/r/a/child/grow" })
        for parent in roots.dropFirst() {
            XCTAssertEqual(page.rows.first { $0.path == parent + "/child/grow" }?.delta, 100)
        }
        let totals = ["/r/b/child": Int64(310), "/r/c/child": 420]
        let rapid = try frozen.rapid(minimum: 50, smart: true, maxDepth: nil, sizes: totals)
        XCTAssertEqual(rapid.mapValues(\.delta), ["/r/b/child": 80, "/r/c/child": 80])
        XCTAssertEqual(rapid.compactMapValues(\.bytes), totals)
    }

    func testEquivalentComponentSpellingsInDifferentBranchesSurviveCompaction() throws {
        let a = "/r/a/\u{00e9}", b = "/r/b/e\u{301}"
        let bucket = ActivityBucket(paths: ["/r": 20, "/r/a": 10, "/r/b": 10, a: 10, b: 10],
                                    owners: ["/r", "/r/a", "/r/b"], folded: [], sources: [:])
        for value in [bucket, try archived(bucket)] {
            let snap = try history([value]).analysisSnapshot(directory: "/r")
            var options = AnalysisOptions()
            options.expansion = .expanded
            let files = try snap.analysis(minimum: 0, options: options).rows.filter { $0.kind == .file }
            XCTAssertEqual(Set(files.map { Array($0.path.utf8) }), Set([Array(a.utf8), Array(b.utf8)]))
        }
    }

    func testIndexedCoverageUsesTheSamePathRuleAsTheTimeline() throws {
        let names = ["d", "k", "d-2", "ä", "\u{0308}b", "empty", "邻居"]
        let directory = "/r/A"
        let paths = names.map { directory + "/" + $0 }
        let sizes = Dictionary(uniqueKeysWithValues: paths.map { ($0, Int64(100)) })
        for blocked in [directory, directory + "/d", directory + "/ä/hidden", directory + "/\u{0308}b/file"] {
            let page = try history([]).distribution(directory: directory, sizes: sizes, indexIssues: [blocked])
            XCTAssertEqual(page.children.count, paths.count)
            for row in page.children {
                let overlaps = PathRules.contains(row.path, under: blocked) || PathRules.contains(blocked, under: row.path)
                XCTAssertEqual(row.detailsMissing, overlaps, row.path)
                XCTAssertEqual(row.estimatedBytes, overlaps ? nil : 100, row.path)
            }
        }
    }

    func testZeroNetFoldKeepsMissingDetailAndDoesNotExposeEarlierFiles() throws {
        let folder = "/r/a/b"
        let a = ActivityBucket(paths: ["/r": 20, "/r/a": 20, folder: 20, folder + "/f": 20],
                               owners: ["/r", "/r/a", folder], folded: [], sources: [:])
        var b = ActivityBucket(paths: ["/r": -20, "/r/a": -20, folder: -20],
                               owners: ["/r", "/r/a", folder], folded: [folder], sources: [:])
        b.limited = true
        let whole = try history([archived(a), archived(b)]).analysisSnapshot(directory: "/r")
        var options = AnalysisOptions()
        options.expansion = .expanded
        let page = try whole.analysis(minimum: 0, options: options)
        XCTAssertEqual(page.net, 0)
        XCTAssertEqual(whole.summary.unknownChildren, ["/r/a"])
        XCTAssertEqual(page.rows.last?.kind, .unknown)
        XCTAssertFalse(page.rows.contains { $0.kind == .file })
    }
}
