import XCTest
@testable import SpaceHelperApp
@testable import SpaceHelperCore
import SpaceHelperProtocol

@MainActor
enum DirectoryQueryFixture {
    static func item(_ path: String, _ id: UInt64, _ size: UInt64? = nil) -> FileMetadata {
        FileMetadata(path: path, identity: .init(deviceID: 1, fileID: id), physicalDeviceID: 1,
                     kind: size == nil ? .directory : .file, logicalSize: size ?? 0, allocatedSize: size ?? 0,
                     dataAllocatedSize: size ?? 0, linkCount: 1, cloneID: nil, cloneReferenceCount: 0, flags: 0,
                     extendedFlags: 0, modificationSeconds: 0, modificationNanoseconds: 0)
    }

    static func make(start: Date, end: Date) throws -> (LocalDirectoryQueries, IndexStore) {
        let store = IndexStore(rootPath: "/r", records: [item("/r", 1), item("/r/a", 2), item("/r/a/b", 3),
                                                        item("/r/c", 4), item("/r/a/b/file", 5, 500)])
        let activity = SpaceActivity(root: "/r", now: start)
        // Some queueing tests deliberately hold one reader while acquiring
        // another. Other suites can leave the shared budget at a single slot.
        let controller = IndexController(rootPath: "/r", store: store, savedFSEventsUUID: nil,
                                         scanner: DirectoryScanner(), snapshotStore: SnapshotStore(),
                                         excludedPaths: [], latency: 0.05, diagnostics: nil,
                                         workBudget: WorkBudget(), watcherFactory: { _, _, _, _ in
                                             fatalError("Unexpected subscription in a query fixture")
                                         })
        controller.observeActivity(activity)
        guard store.apply(item("/r/a/b/file", 5, 100)), store.apply(item("/r/c/file", 6, 200)) else {
            throw Failure("Failed to prepare query sample")
        }
        let cache = DirectoryQueryCache()
        let queries = LocalDirectoryQueries(rootPath: "/r", controller: controller, activity: activity,
                                       stoppedAt: end + 1, configuredExcludedPaths: [], cache: cache)
        return (queries, store)
    }
}

@MainActor
final class AppDirectoryQueryTests: XCTestCase {
    func testLiveAndFrozenQueries() async throws {
        let start = Date(timeIntervalSince1970: Date().timeIntervalSince1970.rounded(.down) - 4)
        let end = Date(timeIntervalSince1970: Date().timeIntervalSince1970.rounded(.down) + 1)
        let (queries, store) = try DirectoryQueryFixture.make(start: start, end: end)
        let cache = queries.cache
        let page = try await queries.historicalDirectory(directory: "/r", at: start, through: end)
        guard let id = page.analysisID, let minimum = RapidChangeThreshold(rawValue: 0) else {
            throw Failure("No historical snapshot")
        }
        let live = try await queries.rapidPage(directory: "/r", interval: 604_800, threshold: minimum,
                                               direction: .all, depth: .deepest)
        let query = HistoricalTableQuery(snapshot: id, directory: "/r", interval: 604_800, rapid: true,
                                         threshold: minimum, direction: .all, depth: .deepest, sort: .init())
        let rows = try await query.load(page: page, queries: queries)
        guard rows.map(\.id) == live.ordered(by: .init()).rows.map(\.id),
              rows.map(\.delta) == [-400, 200], rows.first?.estimate.estimatedBytes == 100 else {
            throw Failure("Live and frozen rapid rows differ in order, amount or size")
        }
        try await verifyLinkedSelection(queries, start: start, end: end, minimum: minimum)
        _ = store.apply(DirectoryQueryFixture.item("/r/a/b/file", 5, 800))
        let tree = try await queries.analysisPage(directory: "/r", interval: 604_800, threshold: minimum,
                                                  options: .init(), snapshotID: id)
        let sorted = AnalysisTableQuery(rows: tree.rows, sort: .init(), language: .english).orderedRows()
        let reversed = AnalysisTableQuery(rows: tree.rows, sort: .init(field: .change, ascending: true),
                                          language: .english).orderedRows()
        guard sorted.filter({ $0.level == 0 }).map(\.delta) == [-400, 200],
              reversed.filter({ $0.level == 0 }).map(\.delta) == [200, -400],
              TimelineSelection.range((start - 1)...(end + 1)).resolved(in: page) == .range(start...end),
              TimelineSelection.point(end + 1).resolved(in: page) == .point(end) else {
            throw Failure("Tree order or effective timeline bounds differ from the frozen query")
        }
        let top = try await queries.historicalRapid(directory: "/r", snapshotID: id, interval: 604_800,
                                                    threshold: minimum, direction: .shrinkage, depth: .one)
        var response = DailyResponse()
        response.supportsDirectoryQueries = true
        response.supportsTimelineSnapshots = true
        guard !response.supportsDashboard else { throw Failure("Accepted a legacy rapid query service") }
        response.supportsHistoricalRapid = true
        guard !response.supportsDashboard else { throw Failure("Accepted a service without the minute ranges") }
        response.supportsMinuteRanges = true
        guard !response.supportsDashboard else { throw Failure("Accepted a service that automatically enrolls disks") }
        response.supportsDiskOptIn = true
        response.historicalRapid = top
        let decoded = try JSONDecoder().decode(DailyResponse.self, from: JSONEncoder().encode(response))
        guard tree.rows.first(where: { $0.path == "/r/a/b" && $0.kind == .folder })?.allocated == 100,
              top.mapValues(\.delta) == ["/r/a": -400], decoded.supportsDashboard, decoded.historicalRapid == top else {
            throw Failure("Snapshot changed after a write, depth filter or transport round trip")
        }
        guard (try? cache.entry(id, directory: "/r/c")) == nil,
              (try? DirectoryQueryCache().entry(id, directory: "/r")) == nil else {
            throw Failure("Snapshot escaped its directory or generation")
        }
        let entry = try cache.entry(id, directory: "/r")
        for _ in 0..<4 { _ = cache.insert(entry) }
        guard (try? cache.entry(id, directory: "/r")) == nil else { throw Failure("Expired snapshot accepted") }
    }

    func testEveryQueryFollowsTheMeasure() async throws {
        func copy(_ path: String, _ id: UInt64) -> FileMetadata {
            FileMetadata(path: path, identity: .init(deviceID: 1, fileID: id), physicalDeviceID: 1, kind: .file,
                         logicalSize: 4096, allocatedSize: 4096, dataAllocatedSize: 4096, linkCount: 1, cloneID: 10,
                         cloneReferenceCount: 2, flags: 0, extendedFlags: 0, modificationSeconds: 0, modificationNanoseconds: 0)
        }
        let start = Date(timeIntervalSince1970: Date().timeIntervalSince1970.rounded(.down) - 4)
        let end = Date(timeIntervalSince1970: Date().timeIntervalSince1970.rounded(.down) + 1)
        let store = IndexStore(rootPath: "/r", records: [DirectoryQueryFixture.item("/r", 1), DirectoryQueryFixture.item("/r/d", 2),
                                                        copy("/r/d/a", 10), copy("/r/d/b", 11), copy("/r/d/c", 12)])
        let activity = SpaceActivity(root: "/r", now: start)
        let controller = IndexController(rootPath: "/r", store: store)
        controller.observeActivity(activity)
        XCTAssertTrue(store.remove(at: "/r/d/b"))
        XCTAssertTrue(store.apply(DirectoryQueryFixture.item("/r/d/new", 13, 100)))
        let minimum = try XCTUnwrap(RapidChangeThreshold(rawValue: 0))
        for (byPath, net) in [(false, Int64(100)), (true, -3996)] {
            var local = LocalDirectoryQueries(rootPath: "/r", controller: controller, activity: activity, stoppedAt: end + 1,
                                              configuredExcludedPaths: [], cache: DirectoryQueryCache())
            var remote = remote(local) { XCTAssertEqual($0.changesByPath, byPath) }
            remote.byPath = byPath
            local.byPath = byPath
            for queries in [local, remote] as [any DirectoryQueries] {
                let report = await queries.activityReport(directory: "/r", interval: 604_800)
                XCTAssertEqual(report?.net, net)
                XCTAssertEqual(report?.children, ["/r/d": net])
                XCTAssertEqual(report?.duplicateAllocationDelta, -4096)
                let chart = await queries.chartHistory(now: Date(), directory: "/r/d")
                XCTAssertEqual(chart?.points.last?.netBytes, net)
                let preview = await queries.preview(directory: "/r", interval: .week, order: .init(comparators: [], allocationAscending: nil), cached: nil)
                XCTAssertEqual(preview?.content.changes, ["/r/d": net])
                let rapid = try await queries.rapidPage(directory: "/r", interval: 604_800, threshold: minimum, direction: .all, depth: .deepest)
                XCTAssertEqual(rapid.changes, ["/r/d": net])
                let tree = try await queries.analysisPage(directory: "/r", interval: 604_800, threshold: minimum,
                                                          options: .init(), snapshotID: nil)
                let folder = try XCTUnwrap(tree.rows.first { $0.path == "/r/d" && $0.kind == .folder })
                XCTAssertEqual(folder.delta, net)
                XCTAssertEqual(AllocationMeasure.estimated.bytes(folder), 4196)
                XCTAssertEqual(AllocationMeasure.byPath.bytes(folder), 8292)
                XCTAssertEqual(rapid.rows.first?.displayUniqueAllocatedSize, 4196)
                XCTAssertEqual(rapid.rows.first?.displayAllocatedSize, 8292)
                let past = try await queries.historicalDirectory(directory: "/r", at: start, through: nil)
                XCTAssertEqual(past.children.first { $0.path == "/r/d" }?.estimatedBytes, 3 * 4096)
                let range = try await queries.historicalDirectory(directory: "/r", at: start, through: end)
                XCTAssertEqual(range.change?.net, net)
            }
        }
    }

    func testNotesGiveTheOtherMeasure() {
        let sources = [ActivityReport.duplicateAllocationKey: Int64(-4000), ActivityReport.sharedAllocationKey: Int64(-5000)]
        let language = InterfaceLanguage.english
        XCTAssertEqual(ActivityBrowser.sharingNotes(net: -1000, sources: sources, byPath: false, language: language),
                       ["By path \(language.signedBytes(-5000))",
                        "\(language.signedBytes(-1000)) may be shared with other files and counts in full"])
        XCTAssertEqual(ActivityBrowser.sharingNotes(net: -5000, sources: sources, byPath: true, language: language).first,
                       "Change on disk \(language.signedBytes(-1000))")
        XCTAssertEqual(ActivityBrowser.sharingNotes(net: 7, sources: [:], byPath: false, language: language), [])
    }

    /// Answers like the service does, with both directions encoded.
    private func remote(_ local: LocalDirectoryQueries, root: String = "/r",
                        sent: @escaping @MainActor (DailyRequest) -> Void = { _ in }) -> RemoteDirectoryQueries {
        RemoteDirectoryQueries(id: UUID(), rootPath: "/r") { request in
            let request = try JSONDecoder().decode(DailyRequest.self, from: JSONEncoder().encode(request))
            let response = try await Self.answer(request, local: local, root: root, sent: sent)
            return try JSONDecoder().decode(DailyResponse.self, from: JSONEncoder().encode(response))
        }
    }

    private static func answer(_ request: DailyRequest, local: LocalDirectoryQueries, root: String,
                               sent: @MainActor (DailyRequest) -> Void) async throws -> DailyResponse {
        sent(request)
        var local = local
        local.byPath = request.changesByPath == true
        var response = DailyResponse()
        response.root = root
        let path = request.directory ?? "/r"
        let minimum = request.rapidMinimumMB.flatMap(RapidChangeThreshold.init(rawValue:))
        switch request.op {
        case .directoryCount: response.directEntryCount = try await local.directEntryCount(at: path)
        case .coverage: response.issues = await local.coverageIssues()
        case .paths:
            response.pathStates = await local.activityPaths(request.paths, includeHistory: request.includeHistory,
                                                            interval: request.range)
        case .historicalDirectory:
            response.historicalDirectory = try await local.historicalDirectory(
                directory: path, at: XCTUnwrap(request.from), through: request.through)
        case .rapid:
            let minimum = try XCTUnwrap(minimum), direction = try XCTUnwrap(request.rapidDirection)
            let interval = try XCTUnwrap(request.interval)
            if let options = request.analysisOptions {
                response.analysis = try await local.analysisPage(directory: path, interval: interval,
                    threshold: minimum, options: options, snapshotID: request.analysisSnapshot)
            } else if let snapshot = request.analysisSnapshot {
                response.historicalRapid = try await local.historicalRapid(directory: path, snapshotID: snapshot,
                    interval: interval, threshold: minimum, direction: direction, depth: XCTUnwrap(request.rapidDepth))
            } else {
                response.rapid = try await local.rapidPage(directory: path, interval: interval,
                    threshold: minimum, direction: direction, depth: XCTUnwrap(request.rapidDepth))
            }
        case .page, .chart, .activity:
            return try await local.readForClient(request, directory: path, response: response)
        default: throw ServiceFailure.invalid
        }
        return response
    }

    private func fixture() throws -> (LocalDirectoryQueries, Date, Date) {
        let end = Date(timeIntervalSince1970: Date().timeIntervalSince1970.rounded(.down) + 1)
        let start = end - 5
        return (try DirectoryQueryFixture.make(start: start, end: end).0, start, end)
    }

    func testRemoteQueriesMatchLocalQueries() async throws {
        let (local, start, end) = try fixture()
        var sent = [DailyRequest]()
        let remote = remote(local) { sent.append($0) }
        let minimum = try XCTUnwrap(RapidChangeThreshold(rawValue: 0))

        let localRapid = try await local.rapidPage(directory: "/r", interval: 604_800, threshold: minimum, direction: .growth, depth: .one)
        let remoteRapid = try await remote.rapidPage(directory: "/r", interval: 604_800, threshold: minimum, direction: .growth, depth: .one)
        XCTAssertFalse(localRapid.rows.isEmpty)
        XCTAssertEqual(remoteRapid, localRapid)

        let page = try await remote.historicalDirectory(directory: "/r", at: start, through: end)
        let snapshot = try XCTUnwrap(page.analysisID)
        let localRows = try await local.historicalRapid(directory: "/r", snapshotID: snapshot, interval: 604_800,
                                                        threshold: minimum, direction: .shrinkage, depth: .deepest)
        let remoteRows = try await remote.historicalRapid(directory: "/r", snapshotID: snapshot, interval: 604_800,
                                                          threshold: minimum, direction: .shrinkage, depth: .deepest)
        XCTAssertFalse(localRows.isEmpty)
        XCTAssertEqual(remoteRows, localRows)
        let localTree = try await local.analysisPage(directory: "/r", interval: 604_800, threshold: minimum,
                                                     options: .init(), snapshotID: snapshot)
        let remoteTree = try await remote.analysisPage(directory: "/r", interval: 604_800, threshold: minimum,
                                                       options: .init(), snapshotID: snapshot)
        XCTAssertEqual(remoteTree, localTree)

        let count = try await remote.directEntryCount(at: "/r")
        XCTAssertEqual(count, 2)
        let localTotals = await local.directoryTotals(at: "/r/a"), remoteTotals = await remote.directoryTotals(at: "/r/a")
        XCTAssertNotNil(localTotals)
        XCTAssertEqual(remoteTotals, localTotals)
        XCTAssertEqual(sent.last?.op, .page)
        XCTAssertEqual(sent.last?.visible, false)
        let localReport = await local.activityReport(directory: "/r", interval: 604_800)
        let remoteReport = await remote.activityReport(directory: "/r", interval: 604_800)
        XCTAssertEqual(localReport?.children, ["/r/a": -400, "/r/c": 200])
        XCTAssertEqual(remoteReport?.children, localReport?.children)
        let states = await remote.activityPaths(["/r/a", "/r/gone"], includeHistory: false, interval: 604_800)
        guard case .indexed(let record) = states["/r/a"], record.path == "/r/a", case .missing = states["/r/gone"] else {
            return XCTFail("Path states changed in transport")
        }
        let chart = await remote.chartHistory(now: end, directory: "/r")
        XCTAssertNotNil(chart)

        let order = DirectoryRowOrder(comparators: [KeyPathComparator(\.metadata.path, order: .reverse)], allocationAscending: nil)
        let localPreview = await local.preview(directory: "/r", interval: .week, order: order, cached: nil)
        let remotePreview = await remote.preview(directory: "/r", interval: .week, order: order, cached: nil)
        XCTAssertEqual(remotePreview?.content.rows.map(\.id), ["/r/c", "/r/a"])
        XCTAssertEqual(localPreview?.content.rows.map(\.id), ["/r/c", "/r/a"])
        XCTAssertEqual(remotePreview?.content.totals, localPreview?.content.totals)
        XCTAssertEqual(remotePreview?.content.changes, localPreview?.content.changes)
        XCTAssertEqual(remotePreview?.content.revision, localPreview?.content.revision)
        XCTAssertTrue(sent.allSatisfy { $0.id == remote.id })
    }

    func testRemoteQueriesSendEveryParameter() async throws {
        var sent = [DailyRequest]()
        let remote = RemoteDirectoryQueries(id: UUID(), rootPath: "/r") { request in
            await MainActor.run { sent.append(request) }
            throw ServiceFailure.disconnected
        }
        let minimum = try XCTUnwrap(RapidChangeThreshold(rawValue: 100)), snapshot = UUID()
        let from = Date(timeIntervalSince1970: 100), through = from + 50
        let order = DirectoryRowOrder(comparators: [], allocationAscending: nil)
        _ = try? await remote.analysisPage(directory: "/r/a", interval: 3600, threshold: minimum,
                                           options: .init(), snapshotID: snapshot)
        _ = try? await remote.historicalRapid(directory: "/r/a", snapshotID: snapshot, interval: 3600, threshold: minimum,
                                              direction: .growth, depth: .one)
        _ = try? await remote.rapidPage(directory: "/r/a", interval: 3600, threshold: minimum, direction: .shrinkage, depth: .one)
        _ = await remote.activityReport(directory: "/r/a", interval: 3600)
        _ = await remote.preview(directory: "/r/a", interval: .hour, order: order, cached: nil)
        _ = await remote.activityPaths(["/r/a"], includeHistory: true, interval: 3600)
        _ = try? await remote.historicalDirectory(directory: "/r/a", at: from, through: through)
        XCTAssertEqual(sent.map(\.op), [.rapid, .rapid, .rapid, .activity, .page, .paths, .historicalDirectory])
        guard sent.count == 7 else { return }
        XCTAssertTrue(sent.prefix(6).allSatisfy { $0.interval == 3600 })
        XCTAssertTrue(sent.prefix(3).allSatisfy { $0.rapidMinimumMB == minimum.rawValue && $0.directory == "/r/a" })
        XCTAssertEqual(sent.prefix(3).map(\.analysisSnapshot), [snapshot, snapshot, nil])
        XCTAssertEqual(sent.prefix(3).map(\.rapidDirection), [.all, .growth, .shrinkage])
        XCTAssertEqual(sent.prefix(3).map(\.rapidDepth), [nil, .one, .one])
        XCTAssertEqual(sent.prefix(3).map { $0.analysisOptions != nil }, [true, false, false])
        XCTAssertTrue(sent[4].visible)
        XCTAssertNil(sent[4].omitPageHistory)
        XCTAssertEqual(sent[5].paths, ["/r/a"])
        XCTAssertTrue(sent[5].includeHistory)
        XCTAssertEqual(sent[6].from, from)
        XCTAssertEqual(sent[6].through, through)
    }

    func testRemoteQueriesRejectOtherLocationsAndMissingResults() async throws {
        let (local, start, _) = try fixture()
        let minimum = try XCTUnwrap(RapidChangeThreshold(rawValue: 0))
        let moved = remote(local, root: "/other")
        await assertFailure(.busy) { _ = try await moved.directEntryCount(at: "/r") }
        await assertFailure(.busy) { _ = try await moved.historicalDirectory(directory: "/r", at: start, through: nil) }
        await assertFailure(.busy) {
            _ = try await moved.rapidPage(directory: "/r", interval: 604_800, threshold: minimum, direction: .all, depth: .smart)
        }
        let snapshot = try await local.historicalDirectory(directory: "/r", at: start, through: nil)
        let snapshotID = try XCTUnwrap(snapshot.analysisID)
        await assertFailure(.busy) {
            _ = try await moved.analysisPage(directory: "/r", interval: 604_800, threshold: minimum,
                                             options: .init(), snapshotID: snapshotID)
        }
        await assertFailure(.busy) {
            _ = try await moved.historicalRapid(directory: "/r", snapshotID: snapshotID, interval: 604_800, threshold: minimum,
                                                direction: .all, depth: .smart)
        }
        let order = DirectoryRowOrder(comparators: [], allocationAscending: nil)
        let preview = await moved.preview(directory: "/r", interval: .week, order: order, cached: nil)
        XCTAssertNil(preview)
        let totals = await moved.directoryTotals(at: "/r"), chart = await moved.chartHistory(now: Date(), directory: "/r")
        let report = await moved.activityReport(directory: "/r", interval: 604_800)
        let states = await moved.activityPaths(["/r/a"], includeHistory: false, interval: 604_800)
        XCTAssertNil(totals)
        XCTAssertNil(chart)
        XCTAssertNil(report)
        XCTAssertTrue(states.isEmpty)

        let old = RemoteDirectoryQueries(id: UUID(), rootPath: "/r") { _ in
            var response = DailyResponse()
            response.root = "/r"
            return response
        }
        await assertFailure(.busy) { _ = try await old.directEntryCount(at: "/r") }
        await assertFailure(.incompatible) {
            _ = try await old.historicalRapid(directory: "/r", snapshotID: UUID(), interval: 604_800, threshold: minimum,
                                              direction: .all, depth: .smart)
        }
        let live = try await local.analysisPage(directory: "/r", interval: 604_800, threshold: minimum,
                                                options: .init(), snapshotID: nil)
        XCTAssertNil(live.timeline)
        var unnamed = snapshot
        unnamed.analysisID = nil
        let partial = RemoteDirectoryQueries(id: UUID(), rootPath: "/r") { [unnamed] _ in
            var response = DailyResponse()
            response.root = "/r"
            response.analysis = live
            response.historicalDirectory = unnamed
            return response
        }
        await assertFailure(.incompatible) {
            _ = try await partial.historicalDirectory(directory: "/r", at: start, through: nil)
        }
        await assertFailure(.busy) {
            _ = try await partial.analysisPage(directory: "/r", interval: 604_800, threshold: minimum,
                                               options: .init(), snapshotID: snapshotID)
        }
        let lost = RemoteDirectoryQueries(id: UUID(), rootPath: "/r") { _ in throw ServiceFailure.disconnected }
        await assertFailure(.disconnected) { _ = try await lost.directEntryCount(at: "/r") }
        let issues = await lost.coverageIssues()
        XCTAssertTrue(issues.isEmpty)
        for (root, expected) in [("/r", 1), ("/other", 0)] {
            let answering = RemoteDirectoryQueries(id: UUID(), rootPath: "/r") { _ in
                var response = DailyResponse()
                response.root = root
                response.issues = [ScanIssue(path: "/r/a", code: EACCES)]
                return response
            }
            let issues = await answering.coverageIssues()
            XCTAssertEqual(issues.count, expected, root)
        }
    }

    func testPreviewsSortOutsideTheMainThread() async throws {
        let (local, _, _) = try fixture()
        for queries in [local, remote(local)] as [any DirectoryQueries] {
            let calls = ComparisonThreads()
            let order = DirectoryRowOrder(comparators: [KeyPathComparator(\.metadata.path, comparator: ThreadRecorder(calls: calls))],
                                          allocationAscending: nil)
            let preview = await queries.preview(directory: "/r", interval: .week, order: order, cached: nil)
            XCTAssertEqual(preview?.content.rows.map(\.id), ["/r/a", "/r/c"])
            XCTAssertFalse(calls.values.isEmpty)
            XCTAssertFalse(calls.values.contains(true), "\(type(of: queries))")
        }
    }

    private final class ComparisonThreads: @unchecked Sendable {
        private let lock = NSLock()
        private var onMain = [Bool]()
        var values: [Bool] { lock.withLock { onMain } }
        func record() { lock.withLock { onMain.append(pthread_main_np() != 0) } }
    }

    private struct ThreadRecorder: SortComparator {
        let calls: ComparisonThreads
        var order = SortOrder.forward
        func compare(_ lhs: String, _ rhs: String) -> ComparisonResult {
            calls.record()
            return lhs == rhs ? .orderedSame : (lhs < rhs) == (order == .forward) ? .orderedAscending : .orderedDescending
        }
        static func == (lhs: Self, rhs: Self) -> Bool { lhs.calls === rhs.calls && lhs.order == rhs.order }
        func hash(into hasher: inout Hasher) { hasher.combine(ObjectIdentifier(calls)) }
    }

    private func assertFailure(_ expected: ServiceFailure, line: UInt = #line, _ body: () async throws -> Void) async {
        do {
            try await body()
            XCTFail("Accepted an invalid reply", line: line)
        } catch {
            XCTAssertEqual(String(describing: error), String(describing: expected), line: line)
        }
    }

    func verifyLinkedSelection(_ queries: any DirectoryQueries, start: Date, end: Date,
                                      minimum: RapidChangeThreshold) async throws {
        let filters = DirectoryAnalysisFilters(settings: .init(), threshold: minimum, direction: .all)
        var windows: [(Date, Date?)] = []
        let query = TimelineQuery(queries: queries, readVolume: { from, through in
            windows.append((from, through))
            let sample = VolumeCapacitySample(date: through ?? from, available: 75, used: [:], capacity: 100)
            return VolumeCapacityReport(from: from, latest: sample, latestOccupiedBytes: 25,
                                        occupiedChange: nil, availableChange: nil, usedChanges: [:],
                                        segments: [], complete: false)
        }, diskOnly: false, interval: 604_800, liveDirectory: "/r", now: end + 1, filters: filters, previous: nil)
        let request = TimelineRequest(selection: .range((start + 0.2)...(end + 0.4)), directory: "/r",
                                      identity: ["test"], source: .directory)
        let linked = await query.load(request)
        guard linked.matches(request), !linked.matches(nil),
              linked.effectiveSelection == .range((start + 1)...end),
              windows.last?.0 == start + 1, windows.last?.1 == end, linked.diskReport?.latest.date == end,
              linked.page?.change?.net == -200, linked.analysis?.value.net == -200,
              case .directory(let bytes) = linked.occupancy, bytes == 300 else {
            throw Failure("Selected range did not update capacity, directory, map and tree together")
        }
        let point = end - 0.25
        let next = TimelineRequest(selection: .point(point), directory: "/r/a", identity: ["test"], source: .disk)
        let child = await query.load(next)
        guard !linked.matches(next), child.matches(next), child.effectiveSelection == .point(point),
              windows.last?.0 == point, windows.last?.1 == nil, child.diskReport?.latest.date == point,
              child.page?.directory.path == "/r/a", child.page?.at == end - 1, child.trend != nil,
              child.page?.change?.net == child.analysis?.value.net else {
            throw Failure("Disk point lost precision or reused the live directory while drilling down")
        }
        let other = TimelineRequest(selection: next.selection, directory: next.directory, identity: ["other"], source: .disk)
        guard !child.matches(other) else { throw Failure("Accepted a result from another location") }
    }
}

extension AppDirectoryQueryTests {
    func testStoppedRequestsUseOneTimeForPagesChartsAndChanges() async throws {
        let end = Date(timeIntervalSince1970: 1_700_000_000)
        let index = IndexStore(rootPath: "/r", records: [
            DirectoryQueryFixture.item("/r", 1), DirectoryQueryFixture.item("/r/file", 2, 32)
        ])
        let controller = IndexController(rootPath: "/r", store: index)
        defer { controller.stop() }
        let activity = SpaceActivity(root: "/r", now: end - 120)
        activity.record(["/r/file": 32], source: .replay, now: end - 10, duplicate: ["/r/file": 16])
        let local = LocalDirectoryQueries(rootPath: "/r", controller: controller, activity: activity,
                                          stoppedAt: end, configuredExcludedPaths: [], cache: DirectoryQueryCache())
        for byPath in [false, true] {
            var queries = local
            queries.byPath = byPath
            let answer = await queries.activityReport(directory: "/r", interval: 60)
            let expected = try XCTUnwrap(answer)
            // The 32 bytes by path include 16 shared bytes.
            XCTAssertEqual(expected.net, byPath ? 32 : 16)
            let rapid = try await queries.rapidPage(directory: "/r", interval: 60, threshold: XCTUnwrap(.init(rawValue: 0)),
                                                     direction: .all, depth: .smart)
            XCTAssertEqual(rapid.net, expected.net)
            for kind in [DailyRequest.Operation.page, .activity, .chart] {
                let request = DailyRequest(op: kind, directory: "/r", interval: 60, changesByPath: byPath)
                let reply = try await local.readForClient(request, directory: "/r", response: DailyResponse())
                if kind == .chart {
                    XCTAssertEqual(reply.chart?.through, end)
                } else {
                    XCTAssertEqual(reply.history?.net, expected.net)
                    XCTAssertEqual(reply.history?.from, expected.from)
                }
            }
        }
    }
}
