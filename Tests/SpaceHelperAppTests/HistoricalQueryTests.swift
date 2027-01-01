import XCTest
@testable import SpaceHelperApp
@testable import SpaceHelperCore

@MainActor
final class HistoricalQueryTests: XCTestCase {
    func testPressureDropsOlderPagesButKeepsMergedDiskTokens() async throws {
        let start = Date().addingTimeInterval(-5), end = Date().addingTimeInterval(1)
        let (queries, _) = try DirectoryQueryFixture.make(start: start, end: end)
        let page = try await queries.historicalDirectory(directory: "/r", at: start, through: end)
        let entry = try queries.cache.entry(XCTUnwrap(page.analysisID), directory: "/r")
        let budget = WorkBudget()
        let pool = DirectoryQueryCache.HistoryBudget(resources: budget)
        let root = DirectoryQueryCache(budget: pool), disk = DirectoryQueryCache(budget: pool)
        let old = root.insert(entry), recent = root.insert(entry), other = disk.insert(entry)
        XCTAssertNoThrow(try root.entry(old, directory: "/r"))
        budget.setPressure(.critical)
        let trimmed = await eventually { (try? root.entry(old, directory: "/r")) == nil }
        XCTAssertTrue(trimmed)
        XCTAssertNoThrow(try root.entry(recent, directory: "/r"))
        XCTAssertNoThrow(try disk.entry(other, directory: "/r"))
        budget.setPressure(.normal)
        _ = root.insert(entry)
        XCTAssertNoThrow(try root.entry(recent, directory: "/r"))
    }

    func testDirectoryReadAndCancellationWhileHistoryIsQueued() async throws {
        let start = Date().addingTimeInterval(-5), end = Date().addingTimeInterval(1)
        let (queries, _) = try DirectoryQueryFixture.make(start: start, end: end)
        let budget = try XCTUnwrap(queries.controller).workBudget
        let first = try await budget.acquire(.smallHistory)
        defer { withExtendedLifetime(first) {} }
        let task = Task { try await queries.historicalDirectory(directory: "/r", at: start, through: end) }
        let queued = await eventually { budget.counts.queued > 0 }
        XCTAssertTrue(queued)
        let read = Task { await queries.activityReport(directory: "/r", interval: 60) }
        let timeout = Task {
            try await Task.sleep(for: .seconds(5))
            read.cancel()
        }
        defer { timeout.cancel() }
        let report = await read.value
        XCTAssertEqual(report?.net, -200, "Directory navigation should have its own permit")
        task.cancel()
        do { _ = try await task.value; XCTFail("A cancelled page was published") } catch is CancellationError {}
        XCTAssertEqual(budget.counts.queued, 0)
    }

    func testAcceptedHistoricalReadSurvivesEvictionWhileWaiting() async throws {
        let start = Date().addingTimeInterval(-5), end = Date().addingTimeInterval(1)
        let (queries, _) = try DirectoryQueryFixture.make(start: start, end: end)
        let budget = try XCTUnwrap(queries.controller).workBudget
        let page = try await queries.historicalDirectory(directory: "/r", at: start, through: end)
        let id = try XCTUnwrap(page.analysisID)
        var first: WorkBudget.Permit? = try await budget.acquire(.smallHistory)
        let task = Task {
            var options = AnalysisOptions()
            options.expansion = .top
            return try await queries.analysisPage(directory: "/r", interval: 60, threshold: .mb500,
                                                   options: options, snapshotID: id)
        }
        let queued = await eventually { budget.counts.queued > 0 }
        XCTAssertTrue(queued)
        queries.cache.release(id, directory: "/r")
        XCTAssertThrowsError(try queries.cache.entry(id, directory: "/r"))
        XCTAssertNotNil(first)
        first = nil
        let analysis = try await task.value
        XCTAssertEqual(analysis.net, page.change?.net)
    }

    func testQueuedExpansionsShareOneBoundedReservationAndReleaseOnCancel() async throws {
        let start = Date().addingTimeInterval(-5), end = Date().addingTimeInterval(1)
        let (queries, _) = try DirectoryQueryFixture.make(start: start, end: end)
        let page = try await queries.historicalDirectory(directory: "/r", at: start, through: end)
        let sample = try queries.cache.entry(XCTUnwrap(page.analysisID), directory: "/r")
        let bytes = sample.estimatedBytes
        let budget = WorkBudget()
        let pool = DirectoryQueryCache.HistoryBudget(perDisk: bytes, total: 2 * bytes)
        let cache = DirectoryQueryCache(budget: pool)
        var gate: WorkBudget.Permit? = try await budget.acquire(.smallHistory)
        let slot = cache.insert(sample)
        func read(_ id: UUID) -> Task<Int64, Error> {
            Task {
                let (entry, permit) = try await cache.read(id, directory: "/r", top: true, using: budget)
                return withExtendedLifetime(permit) { entry.snapshot.summary.net }
            }
        }
        let a = read(slot), b = read(slot)
        let queued = await eventually { budget.counts.queued == 2 }
        XCTAssertTrue(queued)
        XCTAssertEqual(pool.waitingBytes, bytes)
        cache.release(slot, directory: "/r")
        var pending = [Task<Int64, Error>]()
        for i in 0..<10 {
            let next = cache.insert(sample)
            pending.append(read(next))
            let started = await eventually { budget.counts.queued == i + 3 }
            XCTAssertTrue(started)
            cache.release(next, directory: "/r")
            XCTAssertEqual(pool.waitingBytes, 2 * bytes)
        }
        for task in pending + [a] {
            task.cancel()
            do { _ = try await task.value; XCTFail("Queued read should have been cancelled") } catch is CancellationError {}
        }
        XCTAssertEqual(pool.waitingBytes, bytes)
        XCTAssertNotNil(gate)
        gate = nil
        let value = try await b.value
        XCTAssertEqual(value, page.change?.net)
        XCTAssertEqual(pool.waitingBytes, 0)
        XCTAssertEqual(budget.counts.queued, 0)
    }

    func testDeferredSizesSurviveLiveEditsReplacementAndConcurrentExpansion() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let url = folder.appendingPathComponent("test.shidx")
        let snapshots = SnapshotStore()
        let start = Date(timeIntervalSince1970: 1_800_000_000)
        let history = SpaceActivity(root: "/r", now: start)
        let item = DirectoryQueryFixture.item
        var rows = [item("/r", 1, nil), item("/r/set", 2, nil)]
        var changes = [String: Int64]()
        for i in 0..<4_200 {
            let path = "/r/set/d\(i)"
            let id = UInt64(3 + 2 * i)
            rows.append(item(path, id, nil))
            rows.append(item(path + "/f", id + 1, UInt64(500 + i)))
            changes[path + "/f"] = i == 0 ? 120 : 10
        }
        let base = IndexStore(rootPath: "/r", records: rows)
        try snapshots.save(snapshots.makeSnapshot(from: base, fsEventsUUID: nil), to: url)
        let store = snapshots.store(from: try snapshots.load(from: url))
        history.record(changes, source: .live, now: start + 1)
        history.record(["/r/set/d0/f": 30], source: .live, now: start + 8)
        let controller = IndexController(rootPath: "/r", store: store)
        let queries = LocalDirectoryQueries(rootPath: "/r", controller: controller, activity: history,
                                             stoppedAt: start + 10, configuredExcludedPaths: [], cache: DirectoryQueryCache())
        let page = try await queries.historicalDirectory(directory: "/r", at: start, through: start + 5)
        let id = try XCTUnwrap(page.analysisID)
        let entry = try queries.cache.entry(id, directory: "/r")
        XCTAssertGreaterThan(entry.snapshot.tree.deepFolderCount, 4096)
        let minimum = try XCTUnwrap(RapidChangeThreshold(rawValue: 0))
        var expanded = AnalysisOptions(limit: 20)
        expanded.expansion = .expanded
        let options = expanded
        XCTAssertTrue(entry.sizes.retainsIndex)
        XCTAssertTrue(store.apply(item("/r/set/d0/f", 4, 900)))
        XCTAssertTrue(store.remove(at: "/r/set/d1"))
        XCTAssertTrue(store.move(from: "/r/set/d2", to: "/r/set/renamed", metadata: item("/r/set/renamed", 7, nil)))
        history.record(["/r/set/d0/f": 400], source: .live, now: start + 9)
        try controller.saveSnapshot(to: url)
        let reloaded = snapshots.store(from: try snapshots.load(from: url))
        XCTAssertEqual(reloaded.totals(at: "/r/set/d0")?.allocatedSize, 900)
        XCTAssertNil(reloaded.totals(at: "/r/set/d1"))
        XCTAssertNil(reloaded.totals(at: "/r/set/d2"))
        XCTAssertEqual(reloaded.totals(at: "/r/set/renamed")?.allocatedSize, 502)

        async let tree = queries.analysisPage(directory: "/r", interval: 60, threshold: minimum,
                                               options: options, snapshotID: id)
        async let rapid = queries.historicalRapid(directory: "/r", snapshotID: id, interval: 60,
                                                   threshold: minimum, direction: .all, depth: .deepest)
        let (outline, table) = try await (tree, rapid)
        XCTAssertEqual(outline.net, page.change?.net)
        XCTAssertEqual(outline.rows.first { $0.path == "/r/set/d0" }?.allocated, 470)
        XCTAssertEqual(table["/r/set/d0"]?.bytes, 470)
        XCTAssertEqual(table["/r/set/d1"]?.bytes, 501)
        XCTAssertEqual(table["/r/set/d2"]?.bytes, 502)
        XCTAssertNil(table["/r/set/renamed"])
        XCTAssertEqual(table.values.reduce(0) { $0 + $1.delta }, page.change?.net)

        let cancelled = Task {
            try await queries.historicalRapid(directory: "/r", snapshotID: id, interval: 60,
                                               threshold: minimum, direction: .all, depth: .deepest)
        }
        cancelled.cancel()
        do {
            _ = try await cancelled.value
            XCTFail("A cancelled expansion returned rows")
        } catch is CancellationError {}
        XCTAssertEqual(try entry.sizes.resolve(["/r/set/d1"])["/r/set/d1"], 501)
        _ = queries.cache.insert(entry)
        XCTAssertThrowsError(try queries.cache.entry(id, directory: "/r"))
    }

    private static func respond(_ request: DailyRequest, using local: LocalDirectoryQueries) async throws -> DailyResponse {
        var response = DailyResponse()
        response.root = "/r"
        return try await local.answer(request, response: response,
                                      calibrate: { _ in XCTFail("Unexpected calibration") },
                                      clear: { XCTFail("History must not be cleared") })
    }

    func testClosingLocalAndRemotePresentationsReleasesOnlyTheirTokens() async throws {
        let start = Date().addingTimeInterval(-6), end = Date().addingTimeInterval(1)
        let (local, _) = try DirectoryQueryFixture.make(start: start, end: end)
        let remote = RemoteDirectoryQueries(id: UUID(), rootPath: "/r") { request in
            let input = try JSONDecoder().decode(DailyRequest.self, from: JSONEncoder().encode(request))
            let output = try await Self.respond(input, using: local)
            return try JSONDecoder().decode(DailyResponse.self, from: JSONEncoder().encode(output))
        }
        for queries in [local, remote] as [any DirectoryQueries] {
            let reader = TimelineQuery(queries: queries, readVolume: { _, _ in nil }, diskOnly: false, interval: 60,
                                       liveDirectory: "/r", now: end, filters: nil, previous: nil)
            let request = TimelineRequest(selection: .range(start...end), directory: "/r",
                                          identity: ["test"], source: .directory)
            var old: TimelinePresentation? = await reader.load(request)
            let token = try XCTUnwrap(old?.page?.analysisID)
            let net = try XCTUnwrap(old?.page?.change?.net)
            var current: TimelinePresentation? = await reader.load(request)
            let other = try XCTUnwrap(current?.page?.analysisID)
            XCTAssertNotEqual(token, other)
            local.cache.release(token, directory: "/r/a")
            XCTAssertNoThrow(try local.cache.entry(token, directory: "/r"))
            old = nil
            let gone = await eventually { (try? local.cache.entry(token, directory: "/r")) == nil }
            XCTAssertTrue(gone)
            XCTAssertEqual(try local.cache.entry(other, directory: "/r").snapshot.summary.net, net)
            current = nil
            let released = await eventually { (try? local.cache.entry(other, directory: "/r")) == nil }
            XCTAssertTrue(released)
            XCTAssertEqual(local.activity?.report(directory: "/r", interval: 60, now: end).net, net)
        }
    }
    func testHistoryBudgetEvictsOldPagesWithoutDroppingActiveDiskTokens() async throws {
        let start = Date().addingTimeInterval(-5), end = Date().addingTimeInterval(1)
        let (queries, _) = try DirectoryQueryFixture.make(start: start, end: end)
        let page = try await queries.historicalDirectory(directory: "/r", at: start, through: end)
        let entry = try queries.cache.entry(XCTUnwrap(page.analysisID), directory: "/r")
        let size = entry.estimatedBytes
        XCTAssertGreaterThan(size, 0)
        let pool = DirectoryQueryCache.HistoryBudget(perDisk: size * 2, total: size * 3)
        let first = DirectoryQueryCache(budget: pool), second = DirectoryQueryCache(budget: pool)
        let a = first.insert(entry)
        let b = first.insert(entry)
        let c = first.insert(entry)
        XCTAssertThrowsError(try first.entry(a, directory: "/r"))
        XCTAssertNoThrow(try first.entry(b, directory: "/r"))
        let d = second.insert(entry)
        let e = second.insert(entry)
        XCTAssertThrowsError(try first.entry(b, directory: "/r"))
        XCTAssertNoThrow(try first.entry(c, directory: "/r"))
        XCTAssertNoThrow(try second.entry(d, directory: "/r"))
        XCTAssertNoThrow(try second.entry(e, directory: "/r"))
        let tiny = DirectoryQueryCache.HistoryBudget(perDisk: 1, total: 1)
        let root = DirectoryQueryCache(budget: tiny), external = DirectoryQueryCache(budget: tiny)
        let selected = root.insert(entry), included = external.insert(entry)
        XCTAssertNoThrow(try root.entry(selected, directory: "/r"))
        XCTAssertNoThrow(try external.entry(included, directory: "/r"))
        _ = root.insert(entry)
        XCTAssertThrowsError(try root.entry(selected, directory: "/r"))
        XCTAssertNoThrow(try external.entry(included, directory: "/r"))
    }

    func testCancelledRequestDoesNotReplaceAnEarlierPage() async throws {
        let start = Date().addingTimeInterval(-5), end = Date().addingTimeInterval(1)
        let (queries, _) = try DirectoryQueryFixture.make(start: start, end: end)
        let page = try await queries.historicalDirectory(directory: "/r", at: start, through: end)
        let id = try XCTUnwrap(page.analysisID)
        for _ in 0..<5 {
            let task = Task { try await queries.historicalDirectory(directory: "/r", at: start, through: nil) }
            task.cancel()
            do {
                _ = try await task.value
                XCTFail("Cancelled read published a page")
            } catch is CancellationError {}
        }
        XCTAssertNoThrow(try queries.cache.entry(id, directory: "/r"))
    }
}
