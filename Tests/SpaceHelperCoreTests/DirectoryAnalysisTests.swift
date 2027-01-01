import Foundation
import XCTest
@testable import SpaceHelperCore

final class DirectoryAnalysisTests: XCTestCase {
    private let now = Date(timeIntervalSince1970: 1_800_000_100)

    private func fixture() -> SpaceActivity {
        let history = SpaceActivity(root: "/r", now: now)
        history.record([
            "/r/Caches/Chrome/a": 100, "/r/Caches/Safari/b": -120,
            "/r/Support/Docker/c": 60, "/r/Support/VSCode/d": 20,
            "/r/Logs/e": -40, "/r/Developer/Xcode/f": 150,
            "/r/Developer/Simulator/g": -150, "/r/Preferences/h": 3,
            "/r/Containers/i": 4, "/r/direct": 3
        ], source: .live, now: now)
        return history
    }

    private func read(_ history: SpaceActivity, _ options: AnalysisOptions = .init()) throws -> DirectoryAnalysis {
        try history.analysis(directory: "/r", interval: 604_800, now: now, minimum: 50, options: options)
    }

    private func verify(_ page: DirectoryAnalysis, expected: Int64) throws {
        XCTAssertEqual(page.growth + page.shrinkage + page.unknown, page.net)
        XCTAssertEqual(page.rows.filter { $0.level == 0 }.map(\.delta).reduce(0, +), expected)
        XCTAssertEqual(Set(page.rows.map(\.id)).count, page.rows.count)
        for (i, row) in page.rows.enumerated() where row.expanded == true {
            let nested = page.rows.dropFirst(i + 1).prefix { $0.level > row.level }
            let children = nested.filter { $0.level == row.level + 1 }
            XCTAssertFalse(children.isEmpty, row.id)
            XCTAssertEqual(children.map(\.delta).reduce(0, +), row.delta, row.id)
        }
        let encoded = try JSONEncoder().encode(page)
        XCTAssertEqual(try JSONDecoder().decode(DirectoryAnalysis.self, from: encoded), page)
    }

    func testMixedChangesAndExpandingOtherGroups() throws {
        let history = fixture()
        let page = try read(history)
        XCTAssertEqual(page.growth, 340)
        XCTAssertEqual(page.shrinkage, -310)
        XCTAssertEqual(page.net, 30)
        try verify(page, expected: 30)
        let developer = try XCTUnwrap(page.rows.first { $0.path == "/r/Developer" })
        XCTAssertEqual(developer.delta, 0)
        XCTAssertEqual(developer.expanded, true)
        let groups = page.rows.filter { $0.kind == .otherGrowth || $0.kind == .otherShrinkage }
        XCTAssertEqual(groups.map(\.delta).sorted(), [-40, 10, 20])
        let expanded = try read(history, .init(toggled: Set(groups.map(\.id) + [developer.id])))
        try verify(expanded, expected: 30)
        XCTAssertFalse(expanded.rows.contains { $0.path == "/r/Developer/Xcode" })
        XCTAssertTrue(expanded.rows.contains { $0.path == "/r/Support/VSCode" })
        for (direction, expected) in [(AnalysisOptions.Direction.growth, Int64(340)), (.shrinkage, -310)] {
            let filtered = try read(history, .init(direction: direction))
            try verify(filtered, expected: expected)
            XCTAssertEqual(filtered.net, 30)
            XCTAssertTrue(filtered.rows.allSatisfy { ($0.delta > 0) == (expected > 0) })
        }
    }

    func testStrictThresholdFiltersSmallGroupsAndKeepsMatchingDescendants() throws {
        let history = fixture()
        let cache = AnalysisCache()
        var options = AnalysisOptions()
        options.meetsMinimumOnly = true
        func page(_ minimum: UInt64) throws -> DirectoryAnalysis {
            try history.analysis(directory: "/r", interval: 604_800, now: now, minimum: minimum,
                                 options: options, cache: cache, reuse: true)
        }

        let at150 = try page(150)
        XCTAssertEqual(at150.net, 30)
        XCTAssertEqual(at150.growth, 340)
        XCTAssertEqual(at150.rows.map(\.path), ["/r/Developer", "/r/Developer/Simulator", "/r/Developer/Xcode"])
        XCTAssertEqual(at150.rows.first?.delta, 0)
        XCTAssertTrue(try page(151).rows.isEmpty)

        options.direction = .growth
        let growth = try page(100)
        XCTAssertTrue(growth.rows.contains { $0.path == "/r/Caches/Chrome" && $0.delta == 100 })
        XCTAssertFalse(growth.rows.contains { $0.path == "/r/Caches/Safari" })
        XCTAssertTrue(growth.rows.allSatisfy { $0.delta >= 100 && $0.kind == .folder })
    }

    func testOppositeSmallItemsAndRepeatedWrites() throws {
        let history = SpaceActivity(root: "/r", now: now)
        history.record(["/r/a/file": 80, "/r/a/other": -12], source: .live, now: now)
        history.record(["/r/a/file": -68], source: .live, now: now + 1)
        let page = try read(history)
        XCTAssertEqual(page.growth, 12)
        XCTAssertEqual(page.shrinkage, -12)
        XCTAssertEqual(page.rows.map(\.delta), [12, -12])
        let opened = try read(history, .init(toggled: Set(page.rows.map(\.id))))
        try verify(opened, expected: 0)
        XCTAssertEqual(opened.rows.filter { $0.kind == .folder }.count, 2)
        let limited = try read(history, .init(limit: 1))
        XCTAssertTrue(limited.truncated)
        XCTAssertEqual(limited.rows.count, 1)
        XCTAssertEqual(limited.net, 0)
    }

    func testFoldedAndDeniedBranchesNeverExposeStaleFiles() throws {
        let history = SpaceActivity(root: "/r", now: now)
        history.record(["/r/a/old": 100, "/r/b/private/f": 80], source: .live, now: now)
        history.record(["/r/a": -70], source: .recovery, limited: true, now: now, owners: ["/r/a"])
        let result = try history.analysis(directory: "/r", interval: 604_800, now: now,
            minimum: 50, options: .init(), blocked: ["/r/b"])
        XCTAssertEqual(result.growth, 0)
        XCTAssertEqual(result.unknown, 110)
        XCTAssertEqual(result.rows.filter { $0.kind == .unknown }.map(\.delta).sorted(), [30, 80])
        XCTAssertFalse(result.rows.contains { $0.path.contains("private") })
        try verify(result, expected: 110)
    }

    func testUnattributedSmallFoldersAndCacheBoundaries() throws {
        let history = fixture()
        let cache = AnalysisCache()
        let small = Dictionary(uniqueKeysWithValues: (0..<1000).map { ("/r/small\($0)", Int64(1)) })
        history.record(small, source: .recovery, limited: true, now: now, owners: Set(small.keys))
        let page = try history.analysis(directory: "/r", interval: 604_800, now: now, minimum: 50,
                                        options: .init(), cache: cache)
        try verify(page, expected: 1030)
        XCTAssertLessThan(page.rows.count, 20)
        XCTAssertEqual(page.unknown, 1000)
        history.record(["/r/Caches/Chrome/a": 40], source: .live, now: now)
        let reused = try history.analysis(directory: "/r", interval: 604_800, now: now, minimum: 5,
                                          options: .init(direction: .growth), cache: cache, reuse: true)
        try verify(reused, expected: 340)
        let update = try history.analysis(directory: "/r", interval: 604_800, now: now, minimum: 50,
                                          options: .init(), cache: cache)
        try verify(update, expected: 1070)
        let denied = try history.analysis(directory: "/r", interval: 604_800, now: now, minimum: 50,
                                          options: .init(), blocked: ["/r/Caches"], cache: cache, reuse: true)
        XCTAssertFalse(denied.rows.contains { $0.path == "/r/Caches/Chrome" })
        let other = try history.analysis(directory: "/r/Caches", interval: 604_800, now: now, minimum: 50,
                                         options: .init(), cache: cache, reuse: true)
        try verify(other, expected: 20)
    }

    func testChangeViewsMatchReportAtRollingBoundaries() throws {
        let start = Date(timeIntervalSince1970: 1_800_000_000)
        let history = SpaceActivity(root: "/r", now: start)
        for minute in [0, 22, 23, 59, 60, 310, 383, 385, 386, 387] {
            history.record(["/r/a/growth": Int64(10 + minute), "/r/b/shrinkage": -4],
                           source: .live, now: start + Double(minute * 60 + 15))
        }
        let check = start + Double(387 * 60 + 26)
        let cache = AnalysisCache()
        for date in [check, check + 60, check + 120] {
            for interval: TimeInterval in [604_800, 60, 300, 900, 1_800, 3_600, 21_600, 43_200, 86_400] {
                for directory in ["/r", "/r/a"] {
                    let report = history.report(directory: directory, interval: interval, now: date, includeTrend: false)
                    let window = history.directoryWindow(directory: directory, interval: interval, now: date)
                    let page = try history.analysis(directory: directory, interval: interval, now: date, minimum: 1,
                                                    options: .init(), cache: cache)
                    XCTAssertEqual(window.net, report.net)
                    XCTAssertEqual(page.net, report.net)
                }
            }
        }
    }

    func testTimelineRangeUsesCompleteBucketsAndExpandsRetainedFiles() throws {
        let start = Date(timeIntervalSince1970: 1_800_000_000)
        let history = SpaceActivity(root: "/r", now: start)
        history.record(["/r/Folder/excluded": 80], source: .live, now: start + 59)
        history.record(["/r/Folder/a": 30], source: .live, now: start + 65)
        history.record(["/r/Folder/a": -5, "/r/Folder/b": -10], source: .live, now: start + 120)
        history.record(["/r/Folder/excluded": -80], source: .live, now: start + 181)

        var options = AnalysisOptions()
        options.expansion = .top
        let cache = AnalysisCache()
        func page(_ range: ClosedRange<Date>) throws -> DirectoryAnalysis {
            try history.analysis(directory: "/r", interval: 604_800, now: start + 280, minimum: 0,
                                 options: options, cache: cache, reuse: true, range: range)
        }
        let range = (start + 58)...(start + 185)
        let closed = try page(range)
        let folder = try XCTUnwrap(closed.rows.first)
        XCTAssertEqual(folder.path, "/r/Folder")
        XCTAssertEqual(folder.expanded, false)
        XCTAssertEqual(closed.timeline?.from, start + 60)
        XCTAssertEqual(closed.timeline?.through, start + 180)
        XCTAssertEqual(closed.net, 15)

        options.toggled = [folder.id]
        let expanded = try page(range)
        XCTAssertEqual(expanded.rows.filter { $0.kind == .file }.map(\.delta), [25, -10])
        try verify(expanded, expected: 15)
        XCTAssertEqual(try page((start + 180)...(start + 240)).net, -80)
    }

    func testShortTimelineSelectionAndHistoricalPointUseSecondsWithoutIncludingTheRightEdge() throws {
        let start = Date(timeIntervalSince1970: 1_800_000_000)
        let history = SpaceActivity(root: "/r", now: start)
        for (second, size) in [(4, 5), (5, 20), (9, -3), (10, 40), (45, 10)] {
            history.record(["/r/a/file": Int64(size)], source: .live, now: start + Double(second))
        }
        let page = try history.analysis(directory: "/r", interval: 604_800, now: start + 45, minimum: 0,
                                        options: .init(), range: (start + 5)...(start + 10))
        XCTAssertEqual(page.net, 17)
        XCTAssertEqual(page.timeline?.from, start + 5)
        XCTAssertEqual(page.timeline?.through, start + 10)

        let point = history.timelineHistory(from: start + 10.8, through: nil, now: start + 45)
        let sizes: [String: Int64] = ["/r": 172, "/r/a": 172]
        let result = try point.distribution(directory: "/r", sizes: sizes, indexIssues: [])
        XCTAssertEqual(result.at, start + 10)
        XCTAssertEqual(point.pointResolution, 1)
        XCTAssertEqual(result.directory.estimatedBytes, 122)
        XCTAssertEqual(result.children.first?.estimatedBytes, 122)
        let selected = try history.timelineHistory(from: start + 10, through: start + 11, now: start + 45)
            .changes(in: "/r")
        XCTAssertEqual(selected.net, 40)
        XCTAssertEqual(selected.children["/r/a"], 40)
        XCTAssertEqual(try point.distribution(directory: "/r", sizes: sizes, indexIssues: ["/r/a"])
            .children.first?.estimatedBytes, nil)
    }

    func testArchivedTimelineRoundsOldPointsAndRejectsMissingCoverage() throws {
        let start = Date(timeIntervalSince1970: 1_800_000_000)
        let history = SpaceActivity(root: "/r", now: start)
        history.record(["/r/a/first": 8], source: .live, now: start + 300)
        history.record(["/r/a/second": 12], source: .live, now: start + 3700)
        let now = start + 2 * 86400
        let archive = history.archive(scope: [], eventID: 0, records: 0, allocated: 0, now: now)
        let saved = try JSONDecoder().decode(ActivityArchive.self, from: JSONEncoder().encode(archive))
        let restored = SpaceActivity(root: "/r", now: now)
        XCTAssertEqual(restored.restore(saved, scope: [], eventID: 0, records: 0, allocated: 0), .exact)

        let range = try restored.analysis(directory: "/r", interval: 604_800, now: now, minimum: 0,
            options: .init(), range: (start + 2)...(start + 7201))
        XCTAssertEqual(range.timeline?.from, start + 3600)
        XCTAssertEqual(range.timeline?.through, start + 7200)
        XCTAssertEqual(range.net, 12)
        let sizes: [String: Int64] = ["/r": 100, "/r/a": 100]
        let point = restored.timelineHistory(from: start + 3690, through: nil, now: now)
        XCTAssertEqual(try point.distribution(directory: "/r", sizes: sizes, indexIssues: []).directory.estimatedBytes, 88)

        restored.markHistoryUnavailable(since: start + 4000)
        let interrupted = restored.timelineHistory(from: start + 3690, through: nil, now: now)
        let interruptedPage = try interrupted.distribution(directory: "/r", sizes: sizes, indexIssues: [])
        XCTAssertTrue(interruptedPage.estimateInterrupted == true)
        XCTAssertNil(interruptedPage.directory.estimatedBytes)
        XCTAssertNil(interruptedPage.children.first?.estimatedBytes)
        XCTAssertEqual(interruptedPage.children.first?.detailsMissing, false)

        var pruned = saved
        pruned.hours.removeValue(forKey: Int(start.timeIntervalSince1970) / 3600)
        let wider = SpaceActivity(root: "/r", now: now)
        wider.restore(pruned, scope: [], eventID: 0, records: 0, allocated: 0)
        XCTAssertNil(wider.timelineHistory(from: start + 100, through: nil, now: now).start)
    }

    func testFoldedAndLegacyHistoryMarksMissingDetailsWithoutInventingFilesOrSizes() throws {
        let start = Date(timeIntervalSince1970: 1_800_000_000)
        let history = SpaceActivity(root: "/r", now: start)
        history.record(["/r/a/hidden": 20, "/r/b/retained": 10], source: .live, now: start + 10)
        history.record(["/r/a": -20], source: .live, limited: true, now: start + 15, owners: ["/r/a"])
        history.setIssues(["/r/b/private"], now: start + 15)
        let range = try history.analysis(directory: "/r", interval: 604_800, now: start + 35, minimum: 0,
            options: .init(), range: start...(start + 30))
        XCTAssertEqual(range.timeline?.incomplete, true)
        XCTAssertEqual(range.rows.filter { $0.kind == .file }.map(\.path), ["/r/b/retained"])
        let summary = try history.timelineHistory(from: start, through: start + 30, now: start + 35).changes(in: "/r")
        XCTAssertEqual(summary.net, range.net)
        XCTAssertTrue(summary.coverage.incomplete)
        XCTAssertEqual(summary.children["/r/b"], 10)
        XCTAssertEqual(summary.children["/r/a"], 0)
        XCTAssertTrue(summary.unknownChildren.contains("/r/a"))
        XCTAssertTrue(summary.unknownChildren.contains("/r/b"))
        XCTAssertTrue(range.rows.contains { $0.kind == .unknown && $0.path == "/r/a" && $0.delta == 0 })
        let foldedPoint = history.timelineHistory(from: start, through: nil, now: start + 35)
        let foldedResult = try foldedPoint.distribution(directory: "/r", sizes: ["/r": 50, "/r/a": 25, "/r/b": 25],
                                                        indexIssues: [])
        let foldedFolder = try XCTUnwrap(foldedResult.children.first { $0.path == "/r/a" })
        XCTAssertEqual(foldedFolder.estimatedBytes, 25)
        XCTAssertTrue(foldedFolder.detailsMissing)

        let legacy = SpaceActivity(root: "/r", now: start + 7200)
        legacy.importLegacy(path: "/r/a", delta: 42, date: start)
        let point = legacy.timelineHistory(from: start + 10, through: nil, now: start + 7200)
        let result = try point.distribution(directory: "/r", sizes: ["/r": 100, "/r/a": 100], indexIssues: [])
        XCTAssertNotNil(result.at)
        XCTAssertNil(result.directory.estimatedBytes)
        XCTAssertTrue(result.children.allSatisfy(\.detailsMissing))
        let migrated = try legacy.analysis(directory: "/r", interval: 604_800, now: start + 7200, minimum: 0,
            options: .init(), range: start...(start + 3600))
        XCTAssertFalse(migrated.rows.contains { $0.kind == .file })
        XCTAssertEqual(migrated.timeline?.limited, true)
    }

    func testMergedRangePreservesReplayTimingAndOtherDisksMissingCoverage() throws {
        let start = Date(timeIntervalSince1970: 1_800_000_000)
        func page(_ path: String, net: Int64, replayed: Bool = false, missing: Bool = false) -> HistoricalDirectoryPage {
            var result = HistoricalDirectoryPage(at: start, directory: .init(path: path, estimatedBytes: 100, detailsMissing: false),
                                                 children: [])
            let coverage = TimelineCoverage(from: start, through: start + 3600, incomplete: missing, limited: false,
                                            replayed: replayed ? true : nil)
            result.change = .init(coverage: coverage, net: net, children: [:], unknownChildren: [], directories: [])
            return result
        }
        let local = page("/", net: 10)
        let external = DiskPart<HistoricalDirectoryPage?>(path: "/Volumes/A", bytes: 100,
            page: page("/Volumes/A", net: 15, replayed: true))
        let other = DiskPart<HistoricalDirectoryPage?>(path: "/Volumes/B", bytes: 100,
            page: page("/Volumes/B", net: -7, missing: true))
        let confirmed = try XCTUnwrap(local.adding([external]).change)
        XCTAssertEqual(confirmed.net, 25)
        XCTAssertEqual(confirmed.children["/Volumes"], 15)
        XCTAssertFalse(confirmed.coverage.incomplete)
        XCTAssertEqual(confirmed.coverage.replayed, true)
        let mixed = try XCTUnwrap(local.adding([external, other]).change)
        XCTAssertEqual(mixed.net, 18)
        XCTAssertTrue(mixed.coverage.incomplete)
        XCTAssertEqual(mixed.coverage.replayed, true)
    }

    func testArchiveRetryJoinsOnlyCompleteIntervalsAndKeepsOriginalTimes() throws {
        let start = Date(timeIntervalSince1970: 1_800_000_000)
        let original = SpaceActivity(root: "/r", now: start)
        let saved = original.archive(scope: [], eventID: 10, records: 2, allocated: 100, now: start + 60)
        let resumed = SpaceActivity(root: "/r", now: start + 120)
        XCTAssertEqual(resumed.restore(saved, scope: [], eventID: 10, records: 2, allocated: 100), .exact)
        let delay = MonitoringGap(start: start + 122, end: start + 1034)
        resumed.recordDeferredGap(delay)
        resumed.record(["/r/d/live": 50], source: .live, now: start + 1032)
        resumed.record(["/r/d/offline": 40], source: .replay, now: start + 1050,
                       duplicate: ["/r/d/offline": 10])
        let now = start + 1200
        func selection(_ activity: SpaceActivity, _ lower: Double, _ upper: Double, paths: Bool = false) throws -> TimelineDirectoryChange {
            try activity.timelineRead(now: now).history(from: start + lower, through: start + upper,
                                                        byPath: paths).changes(in: "/r")
        }
        let frozen = resumed.timelineRead(now: now)
        let raw = resumed.chartHistory(directory: "/r", now: now).gaps
        XCTAssertTrue(try selection(resumed, 0, 1140).coverage.incomplete)
        resumed.caughtUp(now: start + 1052)
        XCTAssertTrue(resumed.verifyRestartReplay(now: start + 1055, deferred: delay))
        XCTAssertFalse(resumed.verifyRestartReplay(now: start + 1056, deferred: delay))
        XCTAssertEqual(resumed.chartHistory(directory: "/r", now: now).gaps, raw)
        XCTAssertTrue(frozen.history(from: start, through: start + 1140).gap)
        let all = try selection(resumed, 0, 1140)
        XCTAssertFalse(all.coverage.incomplete)
        XCTAssertEqual(all.coverage.replayed, true)
        XCTAssertEqual(all.net, 80)
        XCTAssertEqual(try selection(resumed, 0, 1140, paths: true).net, 90)
        for (from, through) in [(0.0, 600.0), (300, 1140), (0, 1040), (1040, 1140), (120, 1140)] {
            XCTAssertTrue(try selection(resumed, from, through).coverage.incomplete)
        }
        XCTAssertFalse(try selection(resumed, 1080, 1140).coverage.incomplete)
        XCTAssertNil(try selection(resumed, 1080, 1140).coverage.replayed)
        XCTAssertTrue(resumed.timelineHistory(from: start + 600, through: nil, now: now).rollbackInterrupted == true)
        let page = try resumed.timelineHistory(from: start, through: nil, now: now)
            .distribution(directory: "/r", sizes: ["/r": 180, "/r/d": 180], indexIssues: [])
        XCTAssertEqual(page.directory.estimatedBytes, 100)
        let early = resumed.timelineRead(now: now)
        let archive = resumed.archive(scope: [], eventID: 20, records: 4, allocated: 180, now: now, stopped: true)
        let decoded = try JSONDecoder().decode(ActivityArchive.self, from: JSONEncoder().encode(archive))
        XCTAssertEqual(decoded.gaps.compactMap(\.replayVerifiedAt), [start + 1055, start + 1055])
        let reopened = SpaceActivity(root: "/r", now: now, stopped: true)
        XCTAssertEqual(reopened.restore(decoded, scope: [], eventID: 20, records: 4, allocated: 180, stopped: true), .exact)
        XCTAssertEqual(try selection(reopened, 0, 1140).net, all.net)
        XCTAssertFalse(try selection(reopened, 0, 1140).coverage.incomplete)
        // A later correction in that same retained minute invalidates
        // the estimate, including when the earlier reader is still cached.
        resumed.record(["/r/d/late": 5], source: .replay, now: start + 1060)
        let sizes: [String: Int64] = ["/r": 185, "/r/d": 185]
        XCTAssertNil(try resumed.timelineHistory(from: start, through: nil, now: now)
            .distribution(directory: "/r", sizes: sizes, indexIssues: []).directory.estimatedBytes)
        XCTAssertEqual(try early.history(from: start, through: nil)
            .distribution(directory: "/r", sizes: ["/r": 180, "/r/d": 180], indexIssues: []).directory.estimatedBytes, 100)
        reopened.setIssues(["/r/d"], now: now)
        XCTAssertTrue(try selection(reopened, 0, 1140).coverage.incomplete)
    }

    func testDelayedReplayCannotCertifyMergedClearedOrUnrelatedGaps() throws {
        let start = Date(timeIntervalSince1970: 1_800_000_000)
        let archive = SpaceActivity(root: "/r", now: start)
            .archive(scope: [], eventID: 1, records: 3, allocated: 100, now: start + 60)
        let delay = MonitoringGap(start: start + 130, end: start + 170)
        for failure in 0..<5 {
            let history = SpaceActivity(root: "/r", now: start + 120)
            history.restore(archive, scope: [], eventID: failure == 0 ? 2 : 1, records: 3, allocated: 100)
            if failure == 1 { history.recordDeferredGap(.init(start: start + 145, end: start + 150)) }
            history.recordDeferredGap(delay)
            if failure == 2 { history.recordDeferredGap(.init(start: start + 171, end: start + 175)) }
            if failure == 3 { history.clear(now: start + 175) }
            if failure == 4 { history.markHistoryUnavailable(since: start + 160) }
            history.caughtUp(now: start + 180)
            XCTAssertFalse(history.verifyRestartReplay(now: start + 190, deferred: delay))
            XCTAssertTrue(history.timelineRead(now: start + 200).gaps.allSatisfy { $0.replayVerifiedAt == nil })
        }
    }

    func testVerifiedRestartLetsAnEarlierPointSubtractReplayWithoutGuessingInsideTheGap() throws {
        let start = Date(timeIntervalSince1970: 1_800_000_000)
        let original = SpaceActivity(root: "/r", now: start)
        original.record(["/r/changed/before": 10], source: .live, now: start + 5)
        let checkpoint = original.archive(scope: [], eventID: 1, records: 3, allocated: 210, now: start + 60)
        let resumed = SpaceActivity(root: "/r", now: start + 120)
        XCTAssertEqual(resumed.restore(checkpoint, scope: [], eventID: 1, records: 3, allocated: 210), .exact)
        resumed.record(["/r/changed/offline": 25], source: .replay, now: start + 123)
        resumed.record(["/r/calibrated/file": 50], source: .calibration, now: start + 124)
        let sizes: [String: Int64] = ["/r": 285, "/r/changed": 135, "/r/calibrated": 150]
        func distribution(at date: Date) throws -> HistoricalDirectoryPage {
            try resumed.timelineHistory(from: date, through: nil, now: start + 128)
                .distribution(directory: "/r", sizes: sizes, indexIssues: [])
        }
        XCTAssertTrue(try distribution(at: start + 30).estimateInterrupted == true)
        resumed.caughtUp(now: start + 126)
        XCTAssertTrue(resumed.verifyRestartReplay(now: start + 126))

        let earlier = try distribution(at: start + 30)
        XCTAssertNil(earlier.estimateInterrupted)
        XCTAssertEqual(earlier.children.first { $0.path == "/r/changed" }?.estimatedBytes, 100)
        XCTAssertNil(earlier.children.first { $0.path == "/r/calibrated" }?.estimatedBytes)
        XCTAssertTrue(try distribution(at: start + 90).estimateInterrupted == true)
        XCTAssertTrue(try distribution(at: start + 123).estimateInterrupted == true)
        XCTAssertNil(try distribution(at: start + 127).estimateInterrupted)
        let persisted = resumed.archive(scope: [], eventID: 2, records: 4, allocated: 285, now: start + 128, stopped: true)
        let decoded = try JSONDecoder().decode(ActivityArchive.self, from: JSONEncoder().encode(persisted))
        XCTAssertEqual(decoded.gaps.last?.replayVerifiedAt, start + 126)
        let reopened = SpaceActivity(root: "/r", now: start + 128, stopped: true)
        XCTAssertEqual(reopened.restore(decoded, scope: [], eventID: 2, records: 4, allocated: 285, stopped: true), .exact)
        let reopenedPoint = reopened.timelineHistory(from: start + 30, through: nil, now: start + 128)
        XCTAssertNil(try reopenedPoint.distribution(directory: "/r", sizes: sizes, indexIssues: []).estimateInterrupted)

        let damaged = SpaceActivity(root: "/r", now: start + 120)
        damaged.restore(checkpoint, scope: [], eventID: 1, records: 3, allocated: 210)
        damaged.markHistoryUnavailable(since: start + 60)
        damaged.caughtUp(now: start + 126)
        XCTAssertFalse(damaged.verifyRestartReplay(now: start + 126))
    }

    func testSummarizedCoverageKeepsRecordedChangesAndEstimatesForOtherDirectories() throws {
        let start = Date(timeIntervalSince1970: 1_800_000_000)
        let history = SpaceActivity(root: "/r", now: start)
        history.setIssues(Set((0..<129).map { "/r/restricted/\($0)" }), now: start + 5)
        history.record(["/r/known/file": 20], source: .live, now: start + 15)
        history.setIssues(["/r/archived/private"], now: start + 40)
        let saved = history.archive(scope: [], eventID: 0, records: 0, allocated: 0, now: start + 90)

        let restored = SpaceActivity(root: "/r", now: saved.saved)
        XCTAssertEqual(restored.restore(saved, scope: [], eventID: 0, records: 0, allocated: 0), .exact)
        restored.setIssues(["/r/restricted/private"], now: start + 90)
        let point = restored.timelineHistory(from: start + 10, through: nil, now: start + 92)
        let sizes: [String: Int64] = ["/r": 260, "/r/known": 100, "/r/restricted": 80, "/r/archived": 80]
        let page = try point.distribution(directory: "/r", sizes: sizes, indexIssues: [])
        XCTAssertEqual(page.coverageSummarized, true)
        XCTAssertNil(page.directory.estimatedBytes)
        let known = try XCTUnwrap(page.children.first { $0.path == "/r/known" })
        XCTAssertEqual(known.estimatedBytes, 80)
        XCTAssertFalse(known.detailsMissing)
        XCTAssertNil(page.children.first { $0.path == "/r/restricted" }?.estimatedBytes)
        XCTAssertNil(page.children.first { $0.path == "/r/archived" }?.estimatedBytes)
        let range = restored.timelineHistory(from: start, through: start + 60, now: start + 92)
        let snapshot = try range.analysisSnapshot(directory: "/r")
        XCTAssertTrue(snapshot.summary.coverage.incomplete)
        XCTAssertEqual(snapshot.summary.children["/r/known"], 20)
        XCTAssertTrue(try snapshot.analysis(minimum: 0, options: .init()).rows.contains { $0.path == "/r/known/file" })

        restored.setIssues(["/r"], now: start + 92)
        let rootDenied = restored.timelineHistory(from: start + 10, through: nil, now: start + 94)
        XCTAssertTrue(try rootDenied.distribution(directory: "/r", sizes: sizes, indexIssues: [])
            .children.allSatisfy { $0.estimatedBytes == nil })
    }

    func testLegacyHourCannotBeReadAsEmptyMinutesEvenAfterModernPostings() throws {
        let hour = Date(timeIntervalSince1970: 1_800_000_000)
        let start = hour + 3_620
        let history = SpaceActivity(root: "/r", now: start)
        history.importLegacy(path: "/r", delta: 40, date: hour + 3_540)
        history.importLegacy(path: "/r/a", delta: 40, date: hour + 3_540)
        history.record(["/r/a/retained": 9], source: .live, now: hour + 3_550)
        let now = start + 30

        let slice = history.timelineHistory(from: hour + 3_540, through: hour + 3_600, now: now)
        XCTAssertNil(slice.start)
        XCTAssertTrue(try slice.changes(in: "/r").coverage.incomplete)

        let point = history.timelineHistory(from: hour + 3_540, through: nil, now: now)
        let size = try point.distribution(directory: "/r", sizes: ["/r": 100, "/r/a": 100], indexIssues: [])
        XCTAssertNil(size.directory.estimatedBytes)
        XCTAssertTrue(size.directory.detailsMissing)

        let mixedRange = history.timelineHistory(from: hour + 3_540, through: start + 15, now: now)
        XCTAssertTrue(try mixedRange.changes(in: "/r").coverage.incomplete)
    }

    func testHistoricalSnapshotKeepsObservedSiblingAndPinnedNet() throws {
        let start = Date(timeIntervalSince1970: 1_800_000_000)
        let history = SpaceActivity(root: "/r", now: start)
        history.record(["/r/folded": 20], source: .live, limited: true, now: start + 5, owners: ["/r/folded"])
        history.record(["/r/known/file": -7], source: .live, now: start + 8)
        let read = history.timelineRead(now: start + 30)
        history.record(["/r/known/file": 12], source: .live, now: start + 10)
        let snapshot = try read.history(from: start, through: start + 15).analysisSnapshot(directory: "/r")
        let summary = snapshot.summary
        let tree = try snapshot.analysis(minimum: 0, options: .init())
        XCTAssertEqual(tree.net, 13)
        XCTAssertEqual(summary.net, tree.net)
        XCTAssertEqual(summary.children, ["/r/folded": 20, "/r/known": -7])
        XCTAssertEqual(summary.unknownChildren, ["/r/folded"])
        XCTAssertTrue(tree.rows.contains { $0.path == "/r/known/file" && $0.delta == -7 })
    }

    func testExactAnalysisCacheUpdatesWhenBucketExpiresWithoutNewWrites() throws {
        let history = SpaceActivity(root: "/r", now: now)
        history.record(["/r/a/first": 40], source: .live, now: now)
        history.record(["/r/b/second": 70], source: .live, now: now + 35)
        let cache = AnalysisCache()
        func read(at date: Date) throws -> DirectoryAnalysis {
            try history.analysis(directory: "/r", interval: 60, now: date, minimum: 1, options: .init(), cache: cache)
        }
        let full = try read(at: now + 40)
        XCTAssertEqual(full.net, 110)
        XCTAssertEqual(try read(at: now + 41), full)
        XCTAssertEqual(try read(at: now + 61).net, 70)
        XCTAssertEqual(try read(at: now + 96).net, 0)
    }

    func testAdaptiveOutlineKeepsSiblingsAndManualOverrides() throws {
        let history = SpaceActivity(root: "/r", now: now)
        var updates = [String: Int64]()
        for i in 0..<20 {
            let base = "/r/parent/branch\(i)/path/deep/last"
            updates[base + "/up/item"] = 70
            updates[base + "/down/item"] = -70
        }
        updates["/r/sibling/file"] = 90
        history.record(updates, source: .live, now: now)
        let automatic = try read(history)
        XCTAssertEqual(automatic.initialDepth, 2)
        XCTAssertLessThanOrEqual(automatic.rows.count, 60)
        XCTAssertTrue(automatic.rows.contains { $0.path == "/r/sibling" })
        try verify(automatic, expected: 90)
        let collapsed = try XCTUnwrap(automatic.rows.first { $0.expanded == false })
        let opened = try read(history, .init(toggled: [collapsed.id]))
        XCTAssertEqual(opened.rows.count, automatic.rows.count + 1)
        try verify(opened, expected: 90)
        var options = AnalysisOptions()
        options.expansion = .top
        let top = try read(history, options)
        XCTAssertEqual(top.rows.count, 2)
        XCTAssertEqual(top.growth, automatic.growth)
        options.expansion = .expanded
        let full = try read(history, options)
        XCTAssertGreaterThan(full.rows.count, 100)
        try verify(full, expected: 90)
        options.limit = 60
        let page = try read(history, options)
        XCTAssertTrue(page.truncated)
        XCTAssertEqual(page.rows, Array(full.rows.prefix(60)))
    }

    func testManualExpansionDoesNotInvertWhenHistoryCrossesAutomaticLimit() throws {
        let history = fixture()
        let initial = try read(history)
        XCTAssertEqual(initial.initialDepth, 10)
        let id = try XCTUnwrap(initial.rows.first { $0.path == "/r/Developer" }?.id)
        var settings = AnalysisOptions(toggled: [id])
        settings.pinnedDepth = initial.initialDepth
        let values = Dictionary(uniqueKeysWithValues: (0..<80).map { ("/r/wide/folder\($0)/file", Int64(100)) })
        history.record(values, source: .live, now: now)
        XCTAssertEqual(try read(history).initialDepth, 0)
        let refreshed = try read(history, settings)
        XCTAssertEqual(refreshed.initialDepth, 10)
        XCTAssertEqual(refreshed.rows.first { $0.id == id }?.expanded, false)
        XCTAssertTrue(refreshed.rows.contains { $0.path == "/r/wide/folder1" })
        try verify(refreshed, expected: 8030)
    }

    func testSilentFoldDoesNotLeakOnlyOneSideFromAnotherMinute() throws {
        let history = SpaceActivity(root: "/r", now: now)
        history.record(["/r/a/f": 25], source: .live, now: now)
        history.record(["/r/b/f": 6], source: .live, limited: true, now: now + 65, owners: ["/r/a"])
        let page = try history.analysis(directory: "/r", interval: 3600, now: now + 66,
                                        minimum: 0, options: .init())
        XCTAssertEqual(page.growth, 6)
        XCTAssertEqual(page.unknown, 25)
        try verify(page, expected: 31)
    }

    func testRollingScopeAgreesWithOrdinaryAndRapidWindows() throws {
        let history = fixture()
        for path in ["/r", "/r/Developer", "/r/Caches", "/r/Support"] {
            for span in [60.0, 3600, 10800, 86400] {
                let analysis = try history.analysis(directory: path, interval: span, now: now,
                                                    minimum: 0, options: .init())
                let report = history.report(directory: path, interval: span, now: now)
                XCTAssertEqual(analysis.net, report.net)
                XCTAssertEqual(analysis.net, history.directoryWindow(directory: path, interval: span, now: now).net)
                try verify(analysis, expected: report.net)
                XCTAssertTrue(analysis.rows.allSatisfy { PathRules.contains($0.path, under: path) })
            }
        }
    }
}
