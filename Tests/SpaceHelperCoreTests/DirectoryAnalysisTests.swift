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
        try history.analysis(directory: "/r", interval: nil, now: now, minimum: 50, options: options)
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
            try history.analysis(directory: "/r", interval: nil, now: now, minimum: minimum,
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
        let result = try history.analysis(directory: "/r", interval: nil, now: now,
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
        let page = try history.analysis(directory: "/r", interval: nil, now: now, minimum: 50,
                                        options: .init(), cache: cache)
        try verify(page, expected: 1030)
        XCTAssertLessThan(page.rows.count, 20)
        XCTAssertEqual(page.unknown, 1000)
        history.record(["/r/Caches/Chrome/a": 40], source: .live, now: now)
        let reused = try history.analysis(directory: "/r", interval: nil, now: now, minimum: 5,
                                          options: .init(direction: .growth), cache: cache, reuse: true)
        try verify(reused, expected: 340)
        let update = try history.analysis(directory: "/r", interval: nil, now: now, minimum: 50,
                                          options: .init(), cache: cache)
        try verify(update, expected: 1070)
        let denied = try history.analysis(directory: "/r", interval: nil, now: now, minimum: 50,
                                          options: .init(), blocked: ["/r/Caches"], cache: cache, reuse: true)
        XCTAssertFalse(denied.rows.contains { $0.path == "/r/Caches/Chrome" })
        let other = try history.analysis(directory: "/r/Caches", interval: nil, now: now, minimum: 50,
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
            for interval: TimeInterval? in [nil, 60, 3_600, 21_600, 43_200, 86_400] {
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
