import Foundation
import SpaceHelperCore
import SpaceHelperEngine
import SpaceHelperProtocol

typealias HistoricalRapidRows = [String: HistoricalAnalysisSnapshot.RapidRow]

/// One presentation can own several independent disk snapshots. Register
/// each token as soon as it arrives, including partially completed reads.
/// Dropping a replaced or cancelled presentation releases only those tokens.
@MainActor final class HistoricalPageLifetime {
    private var releases = [@MainActor @Sendable () async -> Void]()

    func onRelease(_ action: @escaping @MainActor @Sendable () async -> Void) {
        releases.append(action)
    }

    /// Nil preserves the legacy cache-managed lifetime for accepted pages.
    /// Rejected replies keep their own release actions.
    func transfer(to destination: HistoricalPageLifetime?) {
        destination?.releases.append(contentsOf: releases)
        releases.removeAll()
    }

    deinit {
        // Releasing one remote snapshot must not stall cleanup on other disks.
        for action in releases { Task { @MainActor in await action() } }
    }
}

/// One cache per monitoring generation. Outstanding requests can only publish
/// into their own generation, even across a stop, restart or history clear.
@MainActor final class DirectoryQueryCache {
    struct Entry: Sendable {
        let directory: String
        let snapshot: HistoricalAnalysisSnapshot
        let sizes: HistoricalSizes

        var estimatedBytes: Int { snapshot.estimatedBytes + sizes.tableBytes }
        var readWork: WorkBudget.Work { estimatedBytes <= 8 * 1024 * 1024 ? .smallHistory : .history }
    }
    struct TrackedDirectory {
        let id = UUID()
        let token: IndexStore.DirectoryPageToken
    }
    var servedDirectory: TrackedDirectory?
    let analysis = AnalysisCache()
    /// Budget all generations without extending their lifetimes. Always
    /// protect the newest page of each disk: a merged query needs every
    /// participant's token, even if one page alone exceeds the budget.
    @MainActor final class HistoryBudget {
        static let shared = HistoryBudget(resources: .shared)
        private struct Saved {
            weak var owner: DirectoryQueryCache?
            let id: UUID
            let cost: Int
        }
        private struct Waiting {
            let entry: Entry
            let cost: Int
            var readers: Int
        }
        private var saved = [Saved]()
        private var waiting = [UUID: Waiting]()
        private let perDisk: Int
        private let total: Int
        private let resources: WorkBudget?
        private var limit: Int { min(total, resources?.limits.historyPageBytes ?? total) }
        var waitingBytes: Int { waiting.values.reduce(0) { $0 + $1.cost } }

        init(perDisk: Int = 64 * 1024 * 1024, total: Int = 128 * 1024 * 1024, resources: WorkBudget? = nil) {
            self.perDisk = perDisk
            self.total = total
            self.resources = resources
            resources?.observeLimits(self) { pool in
                Task { @MainActor in pool.trim() }
            }
        }

        fileprivate func remove(_ id: UUID) { saved.removeAll { $0.id == id } }

        // A queued expansion must not retain one frozen index per request.
        // Charge each generation once, even after its client drops the token.
        // When full, only keep the ID and revalidate it after admission.
        fileprivate func hold(_ id: UUID, entry: Entry) -> Bool {
            if waiting[id] != nil {
                waiting[id]?.readers += 1
                return true
            }
            guard let item = saved.first(where: { $0.id == id }), waiting.count < 16,
                  item.cost <= limit - waitingBytes else { return false }
            waiting[id] = Waiting(entry: entry, cost: item.cost, readers: 1)
            return true
        }

        fileprivate func unhold(_ id: UUID) {
            waiting[id]?.readers -= 1
            if waiting[id]?.readers == 0 { waiting[id] = nil }
        }

        fileprivate func held(_ id: UUID) -> Entry? { waiting[id]?.entry }

        fileprivate func record(_ id: UUID, in owner: DirectoryQueryCache, entry: Entry) {
            // An index can keep old mappings and detached columns alive
            // after a save or a large deletion. Reserve an entire disk's
            // allowance for it instead of guessing from the live row count.
            let cost = entry.sizes.retainsIndex ? max(perDisk, entry.estimatedBytes) : entry.estimatedBytes
            saved.append(Saved(owner: owner, id: id, cost: cost))
            trim()
        }

        private func trim() {
            saved.removeAll { $0.owner == nil }
            var local = [ObjectIdentifier: Int]()
            for item in saved {
                if let disk = item.owner { local[ObjectIdentifier(disk), default: 0] += item.cost }
            }
            let limit = self.limit
            var bytes = saved.reduce(waitingBytes) { $0 + (waiting[$1.id] == nil ? $1.cost : 0) }
            saved.removeAll { item in
                guard let disk = item.owner, disk.entries.last?.id != item.id else { return false }
                let key = ObjectIdentifier(disk)
                guard bytes > limit || local[key, default: 0] > perDisk || disk.entries.count > 4 else { return false }
                disk.entries.removeAll { $0.id == item.id }
                if waiting[item.id] == nil { bytes -= item.cost }
                local[key, default: 0] -= item.cost
                return true
            }
        }
    }
    private let budget: HistoryBudget
    private var entries = [(id: UUID, value: Entry)]()

    init(budget: HistoryBudget? = nil) {
        self.budget = budget ?? .shared
    }

    func insert(_ entry: Entry) -> UUID {
        let id = UUID()
        entries.append((id, entry))
        budget.record(id, in: self, entry: entry)
        return id
    }

    func release(_ id: UUID, directory: String) {
        guard let i = entries.firstIndex(where: { $0.id == id && $0.value.directory == directory }) else { return }
        entries.remove(at: i)
        budget.remove(id)
    }

    func entry(_ id: UUID, directory: String) throws -> Entry {
        guard let match = entries.first(where: { $0.id == id && $0.value.directory == directory }) else {
            throw ServiceFailure.busy
        }
        return match.value
    }

    private func prepare(_ id: UUID, directory: String) throws -> (work: WorkBudget.Work, held: Bool) {
        let page = try entry(id, directory: directory)
        return (page.readWork, budget.hold(id, entry: page))
    }

    func read(_ id: UUID, directory: String, top: Bool, using resources: WorkBudget) async throws
        -> (Entry, WorkBudget.Permit) {
        let request = try prepare(id, directory: directory)
        defer { if request.held { budget.unhold(id) } }
        let permit = try await resources.acquire(top ? .smallHistory : request.work)
        if request.held, let entry = budget.held(id) { return (entry, permit) }
        return (try entry(id, directory: directory), permit)
    }
}

struct DirectoryPreview: Sendable {
    let content: DirectoryPresentation
    let report: ActivityReport
}

/// Read-only questions about one location. The window asks without knowing
/// whether this process or the background service owns the index.
@MainActor protocol DirectoryQueries: Sendable {
    func chartHistory(now: Date, directory: String) async -> ActivityTrendHistory?
    func analysisPage(directory: String, interval: TimeInterval, threshold: RapidChangeThreshold,
                      options: AnalysisOptions, snapshotID: UUID?) async throws -> DirectoryAnalysis
    func historicalDirectory(directory: String, at: Date, through: Date?,
                             lifetime: HistoricalPageLifetime?) async throws -> HistoricalDirectoryPage
    func historicalRapid(directory: String, snapshotID: UUID, interval: TimeInterval, threshold: RapidChangeThreshold,
                         direction: RapidChangeDirection, depth: RapidDepth) async throws -> HistoricalRapidRows
    func rapidPage(directory: String, interval: TimeInterval, threshold: RapidChangeThreshold,
                   direction: RapidChangeDirection, depth: RapidDepth) async throws -> RapidChangePage
    func coverageIssues() async -> [ScanIssue]
    func directEntryCount(at path: String) async throws -> Int
    func directoryTotals(at path: String) async -> DirectoryTotals?
    func activityReport(directory: String, interval: TimeInterval) async -> ActivityReport?
    func activityPaths(_ paths: [String], includeHistory: Bool, interval: TimeInterval) async -> [String: ActivityPathStatus]
    func preview(directory: String, interval: ChangeInterval, order: DirectoryRowOrder,
                 cached: DirectoryPresentation?) async -> DirectoryPreview?
}

extension DirectoryQueries {
    /// The server hands ownership to the client. Offline readers without a
    /// presentation use the bounded generation cache.
    func historicalDirectory(directory: String, at: Date, through: Date?) async throws -> HistoricalDirectoryPage {
        try await historicalDirectory(directory: directory, at: at, through: through, lifetime: nil)
    }
}

/// Reads the index owned by this process, for the window and the service alike.
@MainActor struct LocalDirectoryQueries: DirectoryQueries {
    /// Can be a folder inside the index, which then bounds every answer.
    var rootPath: String
    let controller: IndexController?
    let activity: SpaceActivity?
    let stoppedAt: Date?
    let configuredExcludedPaths: Set<String>
    let cache: DirectoryQueryCache
    /// Counts blocks that several paths share with every path, not once.
    var byPath = false
    /// Restricted folder sizes measured by the service. Only live analysis,
    /// rapid changes and `readForClient` include them.
    var samples: [RestrictedRoot: TreeSize]?

    // Admit at the local owner, once per leaf request. A merged view and
    // the XPC client must never hold a permit while asking another owner.
    private var workBudget: WorkBudget { controller?.workBudget ?? .shared }

    func chartHistory(now: Date, directory: String) async -> ActivityTrendHistory? {
        guard let activity, let permit = try? await workBudget.acquire(.page) else { return nil }
        defer { withExtendedLifetime(permit) {} }
        let referenceDate = stoppedAt ?? now
        let job = Task.detached(priority: .userInitiated) {
            guard !Task.isCancelled else { return nil as ActivityTrendHistory? }
            return activity.chartHistory(directory: directory, now: referenceDate, byPath: byPath)
        }
        return await withTaskCancellationHandler { await job.value } onCancel: { job.cancel() }
    }

    func analysisPage(directory: String, interval: TimeInterval, threshold: RapidChangeThreshold,
                      options: AnalysisOptions, snapshotID: UUID?) async throws -> DirectoryAnalysis {
        if let snapshotID {
            let (entry, permit) = try await cache.read(snapshotID, directory: directory,
                                                       top: options.expansion == .top, using: workBudget)
            defer { withExtendedLifetime(permit) {} }
            let work = Task.detached(priority: .userInitiated) {
                var page = try entry.snapshot.analysis(minimum: threshold.bytes, options: options)
                let sizes = try entry.sizes.resolve(page.rows.lazy.filter { $0.kind == .folder }.map(\.path))
                for index in page.rows.indices where page.rows[index].kind == .folder {
                    page.rows[index].allocated = sizes[page.rows[index].path]
                }
                return page
            }
            return try await withTaskCancellationHandler { try await work.value } onCancel: { work.cancel() }
        }
        guard let controller, let activity else { throw ServiceFailure.busy }
        let permit = try await controller.acquireIndexRead(activity.historyWork(since: (stoppedAt ?? Date()) - interval))
        defer { withExtendedLifetime(permit) {} }
        let now = stoppedAt ?? Date()
        let exclusions = configuredExcludedPaths
        let cache = cache.analysis
        let work = Task.detached(priority: .userInitiated) { [samples] in
            let blocked = controller.withPresentationStore { $0.analysisBlockedPaths() }
            var result = try activity.analysis(directory: directory, interval: interval, now: now,
                minimum: threshold.bytes, options: options, blocked: blocked, cache: cache, reuse: options.reuse, byPath: byPath)
            try Task.checkCancellation()
            let paths = Set(result.rows.compactMap { $0.kind == .folder ? $0.path : nil })
            let sizes = controller.withPresentationStore { store -> [String: DirectoryTotals] in
                guard blocked == store.analysisBlockedPaths() else { return [:] }
                var rows = store.activityDirectoryRows(paths)
                if let samples, !samples.isEmpty, !rows.isEmpty {
                    rows = Overlay(store: store, samples: samples, excluding: exclusions).rows(rows, store: store)
                }
                return Dictionary(uniqueKeysWithValues: rows.compactMap { row in row.totals.map { (row.id, $0) } })
            }
            for i in result.rows.indices where result.rows[i].kind == .folder {
                let totals = sizes[result.rows[i].path]
                result.rows[i].allocated = totals?.allocatedSize
                result.rows[i].estimatedAllocation = totals?.uniqueAllocatedSize
            }
            return result
        }
        return try await withTaskCancellationHandler { try await work.value } onCancel: { work.cancel() }
    }

    func historicalDirectory(directory: String, at: Date, through: Date?,
                             lifetime: HistoricalPageLifetime?) async throws -> HistoricalDirectoryPage {
        guard let controller, let activity, !controller.hasInitialPreview else { throw ServiceFailure.busy }
        let permit = try await controller.acquireIndexRead(activity.historyWork(since: at))
        defer { withExtendedLifetime(permit) {} }
        let stoppedAt = self.stoppedAt
        let work = Task.detached(priority: .userInitiated) {
            let result = try controller.historicalDirectory(activity: activity, directory: directory, at: at,
                                                            through: through, stoppedAt: stoppedAt, byPath: byPath)
            return (result.page, DirectoryQueryCache.Entry(directory: directory, snapshot: result.snapshot,
                                                           sizes: result.sizes))
        }
        let (result, entry) = try await withTaskCancellationHandler { try await work.value } onCancel: { work.cancel() }
        try Task.checkCancellation()
        var page = result
        let id = cache.insert(entry)
        page.analysisID = id
        lifetime?.onRelease { [weak cache] in cache?.release(id, directory: directory) }
        return page
    }

    func historicalRapid(directory: String, snapshotID: UUID, interval: TimeInterval, threshold: RapidChangeThreshold,
                         direction: RapidChangeDirection, depth: RapidDepth) async throws -> HistoricalRapidRows {
        let (entry, permit) = try await cache.read(snapshotID, directory: directory, top: false, using: workBudget)
        defer { withExtendedLifetime(permit) {} }
        let work = Task.detached(priority: .userInitiated) {
            try entry.snapshot.rapid(minimum: threshold.bytes, smart: depth == .smart, maxDepth: depth.limit,
                                     sizes: entry.sizes).filter { direction.includes($0.value.delta) }
        }
        return try await withTaskCancellationHandler { try await work.value } onCancel: { work.cancel() }
    }

    // Only the visible Rapid Changes panel asks for this result. The regular
    // page, charts and directory summaries remain single-level queries.
    func rapidPage(directory: String, interval: TimeInterval, threshold: RapidChangeThreshold,
                   direction: RapidChangeDirection, depth: RapidDepth) async throws -> RapidChangePage {
        guard let controller, let activity else { throw ServiceFailure.busy }
        let permit = try await controller.acquireIndexRead(activity.historyWork(since: (stoppedAt ?? Date()) - interval))
        defer { withExtendedLifetime(permit) {} }
        let now = stoppedAt ?? Date()
        let exclusions = configuredExcludedPaths
        let work = Task.detached(priority: .userInitiated) { [samples] in
            let window = activity.directoryWindow(directory: directory, interval: interval, now: now, byPath: byPath,
                                                  minimum: threshold.bytes)
            try Task.checkCancellation()
            return controller.withRapidStore(window: window, minimum: threshold.bytes) { store -> RapidChangePage in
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

extension LocalDirectoryQueries {
    func coverageIssues() async -> [ScanIssue] {
        guard let controller else { return [] }
        return await Task.detached(priority: .utility) { [rootPath] in
            controller.coverageIssues().filter { PathRules.contains($0.path, under: rootPath) || PathRules.contains(rootPath, under: $0.path) }
        }.value
    }

    func directEntryCount(at path: String) async throws -> Int {
        guard let controller else { throw ServiceFailure.busy }
        return await Task.detached(priority: .userInitiated) {
            controller.withPresentationStore { $0.directEntryCount(at: path) }
        }.value
    }

    func directoryTotals(at path: String) async -> DirectoryTotals? {
        guard let controller, PathRules.contains(path, under: rootPath) else { return nil }
        return await Task.detached(priority: .userInitiated) {
            controller.withPresentationStore { $0.totals(at: path) }
        }.value
    }

    func activityReport(directory: String, interval: TimeInterval) async -> ActivityReport? {
        guard let activity, PathRules.contains(directory, under: rootPath),
              let permit = try? await workBudget.acquire(.page) else { return nil }
        defer { withExtendedLifetime(permit) {} }
        let now = stoppedAt ?? Date()
        let job = Task.detached(priority: .userInitiated) {
            activity.report(directory: directory, interval: interval, now: now, byPath: byPath, root: rootPath)
        }
        return await withTaskCancellationHandler { await job.value } onCancel: { job.cancel() }
    }

    func preview(directory: String, interval: ChangeInterval, order: DirectoryRowOrder,
                 cached: DirectoryPresentation?) async -> DirectoryPreview? {
        guard let controller, let activity, PathRules.contains(directory, under: rootPath) else { return nil }
        guard let permit = try? await controller.acquireIndexRead(.page) else { return nil }
        defer { withExtendedLifetime(permit) {} }
        let referenceDate = stoppedAt
        let job = Task.detached(priority: .userInitiated) { () -> DirectoryPreview? in
            guard !Task.isCancelled else { return nil }
            let snapshot = controller.withPresentationStore { store -> ([SearchResult], DirectoryTotals?, [String], UInt64, Bool)? in
                guard !Task.isCancelled else { return nil }
                if let cached, cached.revision == store.presentationRevision, cached.order == order {
                    return (cached.rows, cached.totals, cached.uncoveredPaths, store.presentationRevision, true)
                }
                guard let rows = store.directoryContents(at: directory, isCancelled: { Task.isCancelled }) else { return nil }
                return (rows, store.totals(at: directory), store.uncoveredPaths(under: directory), store.presentationRevision, false)
            }
            guard let snapshot, !Task.isCancelled else { return nil }
            let rows = snapshot.4 ? snapshot.0 : order.sortedPage(snapshot.0)
            guard !Task.isCancelled else { return nil }
            let report = activity.report(directory: directory, interval: interval.seconds, now: referenceDate ?? Date(), byPath: byPath, root: rootPath)
            let content = DirectoryPresentation(rows: rows, totals: snapshot.1, uncoveredPaths: snapshot.2,
                                                changes: report.children, interval: interval, revision: snapshot.3, order: order)
            return DirectoryPreview(content: content, report: report)
        }
        return await withTaskCancellationHandler { await job.value } onCancel: { job.cancel() }
    }

    func activityPaths(_ paths: [String], includeHistory: Bool, interval: TimeInterval) async -> [String: ActivityPathStatus] {
        guard let controller, !paths.isEmpty else { return [:] }
        guard let permit = try? await controller.acquireIndexRead(.page) else { return [:] }
        defer { withExtendedLifetime(permit) {} }
        let activity = self.activity
        let job = Task.detached(priority: .userInitiated) { () -> [String: ActivityPathStatus] in
            var statuses = controller.withPresentationStore { store in
                var indexed: [String: ActivityPathStatus] = [:]
                for path in paths {
                    if let record = store.record(at: path) { indexed[path] = .indexed(record) }
                }
                return indexed
            }
            for path in paths where statuses[path] == nil {
                if Task.isCancelled { return [:] }
                var information = stat()
                let missing = lstat(path, &information) != 0 && (errno == ENOENT || errno == ENOTDIR)
                let hasChildren = includeHistory && activity?.report(directory: path, interval: interval, includeTrend: false, byPath: true).children.isEmpty == false
                statuses[path] = missing ? .missing(hasChildren: hasChildren) : .unindexed(hasChildren: hasChildren)
            }
            return statuses
        }
        return await withTaskCancellationHandler { await job.value } onCancel: { job.cancel() }
    }

    /// Answers a request about a running index, for the service and for locations that share it in the app.
    func answer(_ request: DailyRequest, response: DailyResponse, failures: [RestrictedRoot: RestrictedFailure] = [:],
                diagnostics: DiagnosticsRecorder? = nil, maintenance: MonitoringMaintenance? = nil,
                calibrate: (String?) -> Void, clear: () -> Void) async throws -> DailyResponse {
        var response = response
        let path = request.directory ?? rootPath
        guard path.hasPrefix("/"), path == PathRules.normalize(path), !path.utf8.contains(0),
              PathRules.contains(path, under: rootPath),
              request.paths.allSatisfy({ $0.hasPrefix("/") && $0 == PathRules.normalize($0) &&
                  !$0.utf8.contains(0) && PathRules.contains($0, under: rootPath) }),
              request.search.utf8.count <= 16384 else { throw ServiceFailure.invalid }
        var queries = self
        queries.byPath = request.changesByPath == true
        switch request.op {
        case .directoryCount: response.directEntryCount = try await queries.directEntryCount(at: path)
        case .coverage: response.issues = await queries.coverageIssues()
        case .calibrate: calibrate(request.directory)
        case .clear: clear()
        case .paths: response.pathStates = await queries.activityPaths(request.paths, includeHistory: request.includeHistory,
                                                                              interval: request.range)
        case .rapid:
            guard request.paths.isEmpty,
                  let minimum = request.rapidMinimumMB.flatMap(RapidChangeThreshold.init(rawValue:)),
                  let direction = request.rapidDirection,
                  let interval = request.interval, ChangeInterval.allCases.contains(where: { $0.seconds == interval })
            else { throw ServiceFailure.invalid }
            if let options = request.analysisOptions {
                guard (1...50_000).contains(options.limit), options.toggled.count <= 50_000 else {
                    throw ServiceFailure.invalid
                }
                guard request.from == nil, request.through == nil else { throw ServiceFailure.invalid }
                response.analysis = try await queries.analysisPage(directory: path, interval: interval,
                    threshold: minimum, options: options, snapshotID: request.analysisSnapshot)
                return response
            }
            if let snapshot = request.analysisSnapshot {
                response.historicalRapid = try await queries.historicalRapid(directory: path, snapshotID: snapshot,
                    interval: interval, threshold: minimum, direction: direction, depth: request.rapidDepth ?? .smart)
                return response
            }
            response.rapid = try await queries.rapidPage(directory: path, interval: interval,
                threshold: minimum, direction: direction, depth: request.rapidDepth ?? .smart)
        case .historicalDirectory:
            guard let at = request.from, request.through.map({ at < $0 }) ?? true else { throw ServiceFailure.invalid }
            response.historicalDirectory = try await queries.historicalDirectory(directory: path, at: at, through: request.through)
        case .releaseHistoricalPage:
            guard let id = request.analysisSnapshot else { throw ServiceFailure.invalid }
            cache.release(id, directory: path)
        case .page, .chart, .activity:
            return try await queries.readForClient(request, directory: path, response: response,
                nextFullCalibrationDate: maintenance?.journal.nextFullCalibrationDate,
                lastLocalCalibrationDate: maintenance?.journal.lastLocalCalibrationDate,
                isCalibrating: maintenance?.isCalibrating == true, diagnostics: diagnostics, failures: failures)
        default: throw ServiceFailure.invalid
        }
        return response
    }

    func readForClient(_ request: DailyRequest, directory: String, response: DailyResponse,
                       nextFullCalibrationDate: Date? = nil, lastLocalCalibrationDate: Date? = nil, isCalibrating: Bool = false,
                       diagnostics: DiagnosticsRecorder? = nil,
                       failures: [RestrictedRoot: RestrictedFailure] = [:]) async throws -> DailyResponse {
        guard let controller else { throw DailyFailure(message: "索引暂不可用") }
        let permit = try await controller.acquireIndexRead(.page)
        defer { withExtendedLifetime(permit) {} }
        let activity = activity
        var output = response
        if activity == nil { output.historyPending = true }
        output.nextCalibration = nextFullCalibrationDate
        output.lastLocalCalibration = lastLocalCalibrationDate
        output.isCalibrating = isCalibrating
        let root = rootPath
        let exclusions = configuredExcludedPaths
        let prior = cache.servedDirectory
        let recorder = diagnostics
        let byPath = request.changesByPath == true
        let referenceDate = stoppedAt
        let work = Task.detached(priority: .userInitiated) { [output, samples] in
            try Task.checkCancellation()
            var value = output
            var next: DirectoryQueryCache.TrackedDirectory?
            let clock = ProcessInfo.processInfo
            let started = clock.systemUptime
            let now = referenceDate ?? Date()
            var historyMilliseconds = 0.0
            var storeWaitMilliseconds = 0.0
            var storeStarted: TimeInterval?
            defer {
                let finished = clock.systemUptime
                let elapsed = (finished - started) * 1000
                if elapsed >= 250, let recorder {
                    var event = DiagnosticsEvent(category: "daily_read")
                    event.durationMilliseconds = elapsed
                    event.queueWaitMilliseconds = storeWaitMilliseconds
                    event.records = value.rows?.count
                    event.details = ["operation": request.op.rawValue, "historyMilliseconds": String(historyMilliseconds),
                                     "storeMilliseconds": String(storeStarted.map { (finished - $0) * 1000 } ?? 0),
                                     "cancelled": String(Task.isCancelled)]
                    if let id = request.queryID { event.details["queryID"] = id.uuidString }
                    recorder.record(event, preserve: true)
                }
            }
            if request.op == .chart {
                value.chart = activity?.chartHistory(directory: directory, now: now, byPath: byPath)
                historyMilliseconds = (clock.systemUptime - started) * 1000
                return (value, next)
            }
            if request.op == .activity || request.omitPageHistory != true {
                value.history = activity?.report(directory: directory, interval: request.range, summaryOnly: !request.visible,
                                                 now: now, byPath: byPath, root: root)
                historyMilliseconds = (clock.systemUptime - started) * 1000
            }
            if request.op == .activity { return (value, next) }
            try Task.checkCancellation()
            value.earliest = activity?.trendHistoryStart(now: now)
            let waitingForStore = clock.systemUptime
            controller.withPresentationStore { store, status in
                let entered = clock.systemUptime
                value.status = store.status(status, under: root)
                storeStarted = entered
                storeWaitMilliseconds = (entered - waitingForStore) * 1000
                guard !Task.isCancelled else { return }
                let candidates = samples == nil ? [] : Set(Overlay.candidates(in: store, excluding: exclusions).filter { PathRules.contains($0.path, under: root) })
                let overlay = samples.map { Overlay(store: store, samples: $0, candidates: candidates) }
                if let overlay {
                    value.restrictedCandidates = candidates
                    value.restrictedFailures = failures.filter { candidates.contains($0.key) }
                    value.supplements = overlay.values
                }
                func totals(_ path: String) -> DirectoryTotals? {
                    guard let base = store.totals(at: path) else { return nil }
                    return overlay?.adjusted(base, at: path, store: store) ?? base
                }
                value.rootTotals = totals(root) ?? .zero
                value.directoryTotals = totals(directory)
                value.records = store.recordCount(under: root)
                value.revision = store.presentationRevision
                guard request.visible else { return }
                value.uncovered = store.uncoveredPaths(under: directory)
                let sameSource = request.knownSession == value.session &&
                    (request.knownSupplements ?? [:]) == (value.supplements ?? [:])
                if request.knownRevision == store.presentationRevision && sameSource { return }
                let search = request.search.isEmpty ? nil : FileSearchQuery(request.search, fuzzy: request.fuzzy)
                let track = search == nil && request.acceptsDirectoryBatchV1 == true
                let token = track && sameSource && request.directoryToken == prior?.id ? prior?.token : nil
                guard let page = DirectoryRows.read(in: store, directory: directory, since: token, search: search,
                                                    scope: request.scoped ? directory : root == store.rootPath ? nil : root),
                      page.changedPaths?.isEmpty != true else { return }
                value.rows = page.results
                value.changedPaths = page.changedPaths
                if track, page.changedPaths != nil || page.results.count >= DailyDirectoryBatch.minimumCount {
                    next = DirectoryQueryCache.TrackedDirectory(token: store.trackDirectoryPage(at: directory))
                    value.directoryToken = next?.id
                }
                if let overlay, let rows = value.rows { value.rows = overlay.rows(rows, store: store) }
            }
            return (value, next)
        }
        let (response, next) = try await withTaskCancellationHandler { try await work.value } onCancel: { work.cancel() }
        try Task.checkCancellation()
        if let next { cache.servedDirectory = next }
        return response
    }
}
