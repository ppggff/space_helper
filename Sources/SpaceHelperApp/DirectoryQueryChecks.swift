import Foundation
import SpaceHelperCore
import SpaceHelperProtocol

extension SelfTest {
    private static func item(_ path: String, _ id: UInt64, _ size: UInt64? = nil) -> FileMetadata {
        FileMetadata(path: path, identity: .init(deviceID: 1, fileID: id), physicalDeviceID: 1,
                     kind: size == nil ? .directory : .file, logicalSize: size ?? 0, allocatedSize: size ?? 0,
                     dataAllocatedSize: size ?? 0, linkCount: 1, cloneID: nil, cloneReferenceCount: 0, flags: 0,
                     extendedFlags: 0, modificationSeconds: 0, modificationNanoseconds: 0)
    }

    static func directoryFixture(start: Date, end: Date) throws -> (DirectoryQueries, IndexStore) {
        let store = IndexStore(rootPath: "/r", records: [item("/r", 1), item("/r/a", 2), item("/r/a/b", 3),
                                                        item("/r/c", 4), item("/r/a/b/file", 5, 500)])
        let activity = SpaceActivity(root: "/r", now: start)
        let controller = IndexController(rootPath: "/r", store: store)
        controller.observeActivity(activity)
        guard store.apply(item("/r/a/b/file", 5, 100)), store.apply(item("/r/c/file", 6, 200)) else {
            throw Failure("Failed to prepare query sample")
        }
        let cache = DirectoryQueryCache()
        let queries = DirectoryQueries(rootPath: "/r", connectedID: nil, controller: controller, activity: activity,
                                       stoppedAt: end + 1, configuredExcludedPaths: [], cache: cache)
        return (queries, store)
    }

    static func verifyDirectoryQueries() async throws {
        let start = Date(timeIntervalSince1970: Date().timeIntervalSince1970.rounded(.down) - 4)
        let end = Date(timeIntervalSince1970: Date().timeIntervalSince1970.rounded(.down) + 1)
        let (queries, store) = try directoryFixture(start: start, end: end)
        let cache = queries.cache
        let page = try await queries.historicalDirectory(directory: "/r", at: start, through: end)
        guard let id = page.analysisID, let minimum = RapidChangeThreshold(rawValue: 0) else {
            throw Failure("No historical snapshot")
        }
        let live = try await queries.rapidPage(directory: "/r", interval: nil, threshold: minimum,
                                               direction: .all, depth: .deepest)
        let query = HistoricalTableQuery(snapshot: id, directory: "/r", interval: nil, rapid: true,
                                         threshold: minimum, direction: .all, depth: .deepest, sort: .init())
        let rows = try await query.load(page: page, queries: queries)
        guard rows.map(\.id) == live.ordered(by: .init()).rows.map(\.id),
              rows.map(\.delta) == [-400, 200], rows.first?.estimate.estimatedBytes == 100 else {
            throw Failure("Live and frozen rapid rows differ in order, amount or size")
        }
        try await verifyLinkedSelection(queries, start: start, end: end, minimum: minimum)
        _ = store.apply(item("/r/a/b/file", 5, 800))
        let tree = try await queries.analysisPage(directory: "/r", interval: nil, threshold: minimum,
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
        let top = try await queries.historicalRapid(directory: "/r", snapshotID: id, interval: nil,
                                                    threshold: minimum, direction: .shrinkage, depth: .one)
        var response = DailyResponse()
        response.supportsDirectoryQueries = true
        response.supportsTimelineSnapshots = true
        guard !response.supportsDashboard else { throw Failure("Accepted a legacy rapid query service") }
        response.supportsHistoricalRapid = true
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
        print("DIRECTORY_QUERIES PASS (live, frozen, depth, direction, order, deep sizes, transport, expiry)")
    }
}
