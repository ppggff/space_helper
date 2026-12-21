import Foundation
import SpaceHelperCore
import SpaceHelperEngine
import SpaceHelperProtocol

typealias HistoricalRapidRows = [String: HistoricalAnalysisSnapshot.RapidRow]

/// One cache per monitoring generation. Outstanding requests can only publish
/// into their own generation, even across a stop, restart or history clear.
@MainActor final class DirectoryQueryCache {
    struct Entry: Sendable {
        let directory: String
        let snapshot: HistoricalAnalysisSnapshot
        let sizes: [String: Int64]
    }
    let analysis = AnalysisCache()
    private var entries = [(UUID, Entry)]()

    func insert(_ entry: Entry) -> UUID {
        let id = UUID()
        if entries.count == 4 { entries.removeFirst() }
        entries.append((id, entry))
        return id
    }

    func entry(_ id: UUID, directory: String) throws -> Entry {
        guard let match = entries.first(where: { $0.0 == id && $0.1.directory == directory }) else {
            throw ServiceFailure.busy
        }
        return match.1
    }
}

@MainActor struct DirectoryQueries {
    let rootPath: String
    let connectedID: UUID?
    let controller: IndexController?
    let activity: SpaceActivity?
    let stoppedAt: Date?
    let configuredExcludedPaths: Set<String>
    let cache: DirectoryQueryCache

    func chartHistory(now: Date, directory: String) async -> ActivityTrendHistory? {
        if let id = connectedID {
            return try? await DailyConnection.send(.init(op: .chart, id: id, directory: directory)).chart
        }
        guard let activity else { return nil }
        let referenceDate = stoppedAt ?? now
        let job = Task.detached(priority: .userInitiated) {
            guard !Task.isCancelled else { return nil as ActivityTrendHistory? }
            return activity.chartHistory(directory: directory, now: referenceDate)
        }
        return await withTaskCancellationHandler { await job.value } onCancel: { job.cancel() }
    }

    func analysisPage(directory: String, interval: TimeInterval?, threshold: RapidChangeThreshold,
                      options: AnalysisOptions, samples: [RestrictedRoot: TreeSize]? = nil,
                      snapshotID: UUID? = nil) async throws -> DirectoryAnalysis {
        if let id = connectedID {
            let reply = try await DailyConnection.send(.init(op: .rapid, id: id, directory: directory, interval: interval,
                analysisSnapshot: snapshotID,
                rapidMinimumMB: threshold.rawValue, rapidDirection: .all, analysisOptions: options))
            guard reply.root == rootPath, let page = reply.analysis,
                  snapshotID == nil || page.timeline != nil else { throw ServiceFailure.busy }
            return page
        }
        if let snapshotID {
            let entry = try cache.entry(snapshotID, directory: directory)
            let work = Task.detached(priority: .userInitiated) {
                var page = try entry.snapshot.analysis(minimum: threshold.bytes, options: options)
                for index in page.rows.indices where page.rows[index].kind == .folder {
                    page.rows[index].allocated = entry.sizes[page.rows[index].path]
                }
                return page
            }
            return try await withTaskCancellationHandler { try await work.value } onCancel: { work.cancel() }
        }
        guard let controller, let activity else { throw ServiceFailure.busy }
        let now = stoppedAt ?? Date()
        let exclusions = configuredExcludedPaths
        let cache = cache.analysis
        let work = Task.detached(priority: .userInitiated) {
            let blocked = controller.withPresentationStore { $0.analysisBlockedPaths() }
            var result = try activity.analysis(directory: directory, interval: interval, now: now,
                minimum: threshold.bytes, options: options, blocked: blocked, cache: cache, reuse: options.reuse)
            try Task.checkCancellation()
            let paths = Set(result.rows.compactMap { $0.kind == .folder ? $0.path : nil })
            let sizes = controller.withPresentationStore { store -> [String: Int64] in
                guard blocked == store.analysisBlockedPaths() else { return [:] }
                var rows = store.activityDirectoryRows(paths)
                if let samples, !samples.isEmpty, !rows.isEmpty {
                    rows = Overlay(store: store, samples: samples, excluding: exclusions).rows(rows, store: store)
                }
                return Dictionary(uniqueKeysWithValues: rows.map { ($0.id, $0.displayAllocatedSize) })
            }
            for i in result.rows.indices where result.rows[i].kind == .folder {
                result.rows[i].allocated = sizes[result.rows[i].path]
            }
            return result
        }
        return try await withTaskCancellationHandler { try await work.value } onCancel: { work.cancel() }
    }

    func historicalDirectory(directory: String, at: Date, through: Date? = nil) async throws -> HistoricalDirectoryPage {
        if let id = connectedID {
            let reply = try await DailyConnection.send(.init(op: .historicalDirectory, id: id, directory: directory,
                                                             from: at, through: through))
            guard reply.root == rootPath, let page = reply.historicalDirectory else { throw ServiceFailure.busy }
            guard page.analysisID != nil else { throw ServiceFailure.incompatible }
            return page
        }
        guard let controller, let activity, !controller.hasInitialPreview else { throw ServiceFailure.busy }
        let stoppedAt = self.stoppedAt
        let work = Task.detached(priority: .userInitiated) {
            let (read, sizes, issues, revision) = controller.withPresentationStore { store in
                (activity.timelineRead(now: stoppedAt ?? Date()), store.historicalDirectorySizes(at: directory),
                 Set(store.uncoveredPaths(under: directory)), store.revision)
            }
            try Task.checkCancellation()
            let query = try read.directoryQuery(directory: directory, at: at, through: through, sizes: sizes, issues: issues)
            let paths = Array(query.snapshot.deepFolders)
            var deep = [String: Int64]()
            // Bound individual index reads so a wide historical selection
            // cannot monopolize the event queue. Reject newer revisions.
            for start in stride(from: 0, to: paths.count, by: 512) {
                try Task.checkCancellation()
                let batch = paths[start..<min(start + 512, paths.count)]
                let rows = controller.withPresentationStore { store -> [SearchResult]? in
                    guard store.revision == revision else { return nil }
                    return store.activityDirectoryRows(batch)
                }
                guard let rows else { break }
                for row in rows { deep[row.id] = row.totals?.allocatedSize }
            }
            try Task.checkCancellation()
            let entry = try DirectoryQueryCache.Entry(directory: directory, snapshot: query.snapshot,
                                                      sizes: query.estimates(current: deep))
            return (query.page, entry)
        }
        let (result, entry) = try await withTaskCancellationHandler { try await work.value } onCancel: { work.cancel() }
        try Task.checkCancellation()
        var page = result
        page.analysisID = cache.insert(entry)
        return page
    }

    func historicalRapid(directory: String, snapshotID: UUID, interval: TimeInterval?, threshold: RapidChangeThreshold,
                         direction: RapidChangeDirection, depth: RapidDepth) async throws -> HistoricalRapidRows {
        if let id = connectedID {
            let reply = try await DailyConnection.send(.init(op: .rapid, id: id, directory: directory, interval: interval,
                analysisSnapshot: snapshotID, rapidMinimumMB: threshold.rawValue, rapidDirection: direction, rapidDepth: depth))
            guard reply.root == rootPath, let rows = reply.historicalRapid else { throw ServiceFailure.incompatible }
            return rows
        }
        let entry = try cache.entry(snapshotID, directory: directory)
        let work = Task.detached(priority: .userInitiated) {
            try entry.snapshot.rapid(minimum: threshold.bytes, smart: depth == .smart, maxDepth: depth.limit,
                                     sizes: entry.sizes).filter { direction.includes($0.value.delta) }
        }
        return try await withTaskCancellationHandler { try await work.value } onCancel: { work.cancel() }
    }

    // Only the visible Rapid Changes panel asks for this result. The regular
    // page, charts and directory summaries remain single-level queries.
    func rapidPage(directory: String, interval: TimeInterval?, threshold: RapidChangeThreshold,
                   direction: RapidChangeDirection, depth: RapidDepth = .smart,
                   samples: [RestrictedRoot: TreeSize]? = nil) async throws -> RapidChangePage {
        if let id = connectedID {
            let reply = try await DailyConnection.send(.init(op: .rapid, id: id, directory: directory, interval: interval,
                                                             rapidMinimumMB: threshold.rawValue, rapidDirection: direction, rapidDepth: depth))
            guard reply.root == rootPath, let page = reply.rapid else { throw ServiceFailure.busy }
            return page
        }
        guard let controller, let activity else { throw ServiceFailure.busy }
        let now = stoppedAt ?? Date()
        let exclusions = configuredExcludedPaths
        let work = Task.detached(priority: .userInitiated) {
            let window = activity.directoryWindow(directory: directory, interval: interval, now: now)
            try Task.checkCancellation()
            return controller.withPresentationStore { store -> RapidChangePage in
                let resolved = window.resolvedRows(in: store, minimum: threshold.bytes, smart: depth == .smart,
                                                   maxDepth: depth.limit) { rows in
                    guard let samples, !samples.isEmpty, !rows.isEmpty else { return rows }
                    return Overlay(store: store, samples: samples, excluding: exclusions).rows(rows, store: store)
                }
                let entries = resolved.entries.filter { direction.includes($0.value.delta) }
                let deltas = entries.mapValues(\.delta)
                let other = Set(entries.compactMap { $0.value.remainder ? $0.key : nil })
                let rows = resolved.rows.filter { entries[$0.id] != nil }
                return RapidChangePage(rows: rows, changes: deltas, other: other, net: window.net)
            }
        }
        return try await withTaskCancellationHandler { try await work.value } onCancel: { work.cancel() }
    }
}

/// Materialize rows under the caller's index read. Both the embedded client
/// and the background service use the same token fallback and cancellation.
struct DirectoryRows {
    let results: [SearchResult]
    var changedPaths: Set<String>?
    var scannedIndex: Bool?
    var strategy: String?

    static func read(in store: IndexStore, directory: String, since token: IndexStore.DirectoryPageToken?,
                     search: FileSearchQuery?, scope: String?) -> Self? {
        guard !Task.isCancelled else { return nil }
        if let search {
            guard let hit = store.activeFileSearch(search, inDirectory: scope, isCancelled: { Task.isCancelled }) else { return nil }
            return Self(results: hit.results, scannedIndex: hit.scannedIndex, strategy: hit.strategy)
        }
        if let token, let delta = store.directoryRowChanges(at: directory, since: token) {
            return Self(results: delta.rows, changedPaths: delta.paths)
        }
        guard let rows = store.directoryContents(at: directory, isCancelled: { Task.isCancelled }) else { return nil }
        return Self(results: rows)
    }
}
