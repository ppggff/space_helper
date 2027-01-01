import XCTest
@testable import SpaceHelperApp
@testable import SpaceHelperCore

@MainActor
final class AllocationMeasureTests: XCTestCase {
    private func rows() -> [SearchResult] {
        let clone = FileMetadata(path: "/r/shared", identity: .init(deviceID: 1, fileID: 10), physicalDeviceID: 1,
            kind: .file, logicalSize: 10_000, allocatedSize: 10_000, dataAllocatedSize: 10_000, linkCount: 2,
            cloneID: 10, cloneReferenceCount: 5, flags: 0, extendedFlags: 0, modificationSeconds: 0, modificationNanoseconds: 0)
        return [
            SearchResult(metadata: clone, totals: nil),
            SearchResult(metadata: DirectoryQueryFixture.item("/r/folder", 2),
                         totals: .init(logicalSize: 5500, allocatedSize: 5500, fileCount: 3, directoryCount: 1,
                                       uniqueAllocatedSize: 2500)),
            SearchResult(metadata: DirectoryQueryFixture.item("/r/ordinary", 3, 4000), totals: nil)
        ]
    }

    func testSwitchUsesOneMeasureForOrderingMapSharesThresholdAndOther() throws {
        let rows = rows()
        let model = IndexViewModel(snapshotURL: FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString))
        let totals = DirectoryTotals(logicalSize: 19_500, allocatedSize: 19_500, fileCount: 5, directoryCount: 1,
                                     uniqueAllocatedSize: 7500)
        XCTAssertEqual(model.allocationMeasure, .estimated)
        XCTAssertFalse(model.changesByPath)
        model.changesByPath = true
        let rapid = RapidChangePage(rows: rows, changes: [rows[0].id: 40, rows[1].id: -30, rows[2].id: 20], net: 30)
        for measure in [AllocationMeasure.estimated, .byPath, .estimated] {
            model.allocationMeasure = measure
            let expected = measure == .estimated ? Array(rows.reversed()) : rows
            XCTAssertEqual(model.orderedRows(rows, changes: [:]), expected)
            let map = SpaceMapSummary(rows: rows, minimumAllocated: 2000, measure: measure)
            XCTAssertEqual(map.ordered, expected)
            XCTAssertEqual(map.hiddenCount, measure == .estimated ? 1 : 0)
            XCTAssertEqual(map.hiddenAllocated, measure == .estimated ? 1000 : 0)
            XCTAssertEqual(map.leading.reduce(map.otherAllocated) { $0 + measure.bytes($1) }, measure.denominator(totals))
            XCTAssertEqual(map.otherRows(includesHidden: true).map(\.id), measure == .estimated ? [rows[0].id] : [])
            XCTAssertEqual(SpaceMapDetailsView.ordered(map.ordered, by: .init(field: .allocated, ascending: true)),
                           Array(expected.reversed()))
            let ordered = rapid.ordered(by: .init(field: .allocated), allocation: measure)
            XCTAssertEqual(ordered.rows, expected)
            XCTAssertEqual(ordered.changes, rapid.changes)
            XCTAssertEqual(ordered.net, 30)
            XCTAssertTrue(model.changesByPath)
        }
        XCTAssertEqual(try DailyDirectoryBatch(rows).unpack(), rows)
    }

    func testLegacyLocationDefaultsToEstimatedWithoutChangingSavedPreferences() throws {
        var preferences = LocationViewPreferences()
        preferences.changesByPath = true
        preferences.sortField = .allocated
        preferences.includesOtherDisks = true
        let data = try JSONEncoder().encode(preferences)
        var legacy = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        legacy.removeValue(forKey: "allocationMeasure")
        let decoded = try JSONDecoder().decode(LocationViewPreferences.self, from: JSONSerialization.data(withJSONObject: legacy))
        XCTAssertEqual(decoded, preferences)
        preferences.allocationMeasure = .byPath
        let saved = try JSONEncoder().encode(preferences)
        XCTAssertEqual(try JSONDecoder().decode(LocationViewPreferences.self, from: saved), preferences)
    }

    func testWidePageAndIncrementalOrderingCannotReuseTheOtherMeasure() throws {
        func order(_ measure: AllocationMeasure, ascending: Bool) -> DirectoryRowOrder {
            DirectoryRowOrder(comparators: [DirectorySort.allocated.comparator(ascending: ascending, allocation: measure),
                                           KeyPathComparator<SearchResult>(\.metadata.path)],
                              allocationAscending: ascending, allocation: measure)
        }
        let count = IndexController.maximumBrowsedDirectoryEntries + 1
        let sample = (0..<count).map { i in
            SearchResult(metadata: DirectoryQueryFixture.item("/r/f\(i)", UInt64(i + 2)),
                totals: DirectoryTotals(logicalSize: 0, allocatedSize: Int64(i + count), fileCount: 1, directoryCount: 1,
                                        uniqueAllocatedSize: Int64(count - i)))
        }
        for ascending in [false, true] {
            let estimated = order(.estimated, ascending: ascending), raw = order(.byPath, ascending: ascending)
            for size in [300, 4096, count] {
                let page = Array(sample.prefix(size))
                var previous = page
                let token = estimated.sort(&previous, previous: [], priorOrder: nil)
                XCTAssertEqual(previous.map(\.id), (ascending ? Array(page.reversed()) : page).map(\.id))
                var updated = page
                _ = raw.sort(&updated, previous: previous, priorOrder: token)
                XCTAssertEqual(updated.map(\.id), previous.reversed().map(\.id))
            }
        }
    }

    func testAPFSCloneChangesTheOrderAfterToggleWithoutChangingHistory() async throws {
        let root = FileManager.default.temporaryDirectory.resolvingSymlinksInPath().appendingPathComponent(UUID().uuidString)
        let dir = root.appendingPathComponent("Example")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let a = dir.appendingPathComponent("a")
        try Data(repeating: 87, count: 1_048_576).write(to: a)
        guard clonefile(a.path, dir.appendingPathComponent("b").path, 0) == 0,
              try DirectoryScanner().metadata(at: a.path)?.cloneReferenceCount == 2 else {
            throw XCTSkip("APFS clone metadata unavailable")
        }
        try Data(repeating: 23, count: 786_432).write(to: dir.appendingPathComponent("c"))
        let model = IndexViewModel(snapshotURL: root.appendingPathComponent("local.shidx"), calibrationInterval: .infinity)
        defer { model.prepareForTermination() }
        model.rootPath = dir.path
        model.startMonitoring()
        await model.waitForContent()
        XCTAssertEqual(model.results.count, 3)
        let original = try XCTUnwrap(model.currentDirectoryTotals)
        let originalChanges = model.directoryChanges
        for measure in [AllocationMeasure.estimated, .byPath, .estimated] {
            model.allocationMeasure = measure
            await model.waitForContent()
            let map = model.mapSummary(minimumAllocated: 700_000)
            let order = measure == .estimated ? ["c", "a", "b"] : ["a", "b", "c"]
            XCTAssertEqual(model.tableResults.map(\.metadata.name), order)
            XCTAssertEqual(map.ordered.map(\.metadata.name), order)
            XCTAssertEqual(map.visible.count, measure == .estimated ? 1 : 3)
            XCTAssertEqual(model.currentDirectoryTotals, original)
            XCTAssertEqual(model.directoryChanges, originalChanges)
            XCTAssertEqual(model.viewPreferences.allocationMeasure, measure)
            XCTAssertFalse(model.changesByPath)
        }
    }
}
