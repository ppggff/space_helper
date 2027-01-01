import Combine
import Darwin
import Foundation
import Observation
import ServiceManagement
import SwiftUI
import SpaceHelperCore
import SpaceHelperEngine
import SpaceHelperProtocol

private struct ContentSnapshot: Sendable {
    let requestUptime: TimeInterval
    let revision: UInt64
    let recordsCount: Int
    let rootTotals: DirectoryTotals
    let coveragePaths: [String]
    let currentTotals: DirectoryTotals?
    let calibrationDate: Date?
    let directoryPath: String
    var results: [SearchResult]
    var searchHighlights: [String: FileSearchHighlight] = [:]
    var changedPaths: Set<String>?
    var directoryPage: IndexStore.DirectoryPageToken?
    var strictRowOrder: DirectoryRowOrder?
    let scannedSearchIndex: Bool?
    var queueWaitMilliseconds: Double = 0
    var readDurationMilliseconds: Double = 0
}

enum DirectorySort: String, Codable, Sendable {
    case name = "名称", allocated = "已分配", logical = "逻辑", files = "文件数", change = "变化"

    var label: String.LocalizationValue { String.LocalizationValue(rawValue) }

    func comparator(ascending: Bool, allocation: AllocationMeasure = .estimated) -> KeyPathComparator<SearchResult> {
        let order: SortOrder = ascending ? .forward : .reverse
        switch self {
        case .name: return KeyPathComparator(\.metadata.name, order: order)
        case .allocated, .change:
            return allocation == .estimated ? KeyPathComparator(\.displayUniqueAllocatedSize, order: order)
                : KeyPathComparator(\.displayAllocatedSize, order: order)
        case .logical: return KeyPathComparator(\.displayLogicalSize, order: order)
        case .files: return KeyPathComparator(\.displayFileCount, order: order)
        }
    }
}

enum FileSearchScope: String, CaseIterable, Codable {
    case location, directory

    var symbol: String {
        switch self {
        case .location: "scope"
        case .directory: "folder"
        }
    }

    var label: String.LocalizationValue {
        switch self {
        case .location: return "整个监控位置"
        case .directory: return "此目录及子目录"
        }
    }
}

struct DirectoryNavigationHistory: Codable, Equatable {
    static let limit = 100

    var back: [String] = []
    var forward: [String] = []
    var trail = DirectoryTrail()

    var paths: Set<String> {
        var paths = Set(back.suffix(Self.limit))
        paths.formUnion(forward.suffix(Self.limit))
        if let tip = trail.tip { paths.insert(tip) }
        return paths
    }

    mutating func recordVisit(from current: String) {
        back.append(current)
        if back.count > Self.limit { back.removeFirst() }
        forward.removeAll()
    }

    mutating func step(_ direction: DirectorySwipeGesture.Direction, from current: String) -> String? {
        switch direction {
        case .back:
            guard let destination = back.popLast() else { return nil }
            forward.append(current)
            return destination
        case .forward:
            guard let destination = forward.popLast() else { return nil }
            back.append(current)
            return destination
        }
    }

    func swipeDestination(_ direction: DirectorySwipeGesture.Direction, root: String, current: String,
                          usingHistory: Bool) -> String? {
        if usingHistory { return direction == .back ? back.last : forward.last }
        let path = trail.paths(from: root, through: current)
        guard let index = path.firstIndex(of: current) else { return nil }
        let adjacent = index + (direction == .back ? -1 : 1)
        return path.indices.contains(adjacent) ? path[adjacent] : nil
    }

    mutating func retain(_ validPaths: Set<String>, current: String) {
        back = Self.validStack(back, in: validPaths, current: current)
        forward = Self.validStack(forward, in: validPaths, current: current)
        if let tip = trail.tip, !validPaths.contains(tip) { trail = DirectoryTrail() }
    }

    private static func validStack(_ stack: [String], in validPaths: Set<String>, current: String) -> [String] {
        var pathBefore = current
        let newestFirst = stack.suffix(limit).reversed().filter { path in
            guard path != pathBefore, validPaths.contains(path) else { return false }
            pathBefore = path
            return true
        }
        return newestFirst.reversed()
    }
}

struct LocationViewPreferences: Codable, Equatable {
    var changeInterval = ChangeInterval.minute
    var changesByPath = false
    var allocationMeasure = AllocationMeasure.estimated
    var sortField = DirectorySort.allocated
    var ascending = false
    var directoryPath: String?
    var directoryHistory: DirectoryNavigationHistory?
    var fuzzySearch = false
    var searchScope = FileSearchScope.location
    var stoppedAt: Date?
    var secondDisk = SecondDisk.automatic
    /// The page also counts the other disks below the open folder.
    var includesOtherDisks = false
}

/// The other disk in the box that shows the available space.
enum SecondDisk: Codable, Hashable {
    /// The one with the smallest available share.
    case automatic
    case hidden
    case volume(String)
}

extension LocationViewPreferences {
    init(from decoder: Decoder) throws {
        let data = try decoder.container(keyedBy: CodingKeys.self)
        // Earlier versions offered a range since the monitor started. A range
        // this version lacks must not make every other setting unreadable.
        changeInterval = ChangeInterval(rawValue: try data.decode(String.self, forKey: .changeInterval)) ?? .day
        changesByPath = try data.decodeIfPresent(Bool.self, forKey: .changesByPath) ?? false
        allocationMeasure = (try? data.decode(AllocationMeasure.self, forKey: .allocationMeasure)) ?? .estimated
        sortField = try data.decode(DirectorySort.self, forKey: .sortField)
        ascending = try data.decode(Bool.self, forKey: .ascending)
        directoryPath = try data.decodeIfPresent(String.self, forKey: .directoryPath)
        directoryHistory = try data.decodeIfPresent(DirectoryNavigationHistory.self, forKey: .directoryHistory)
        fuzzySearch = try data.decode(Bool.self, forKey: .fuzzySearch)
        searchScope = try data.decode(FileSearchScope.self, forKey: .searchScope)
        stoppedAt = try data.decodeIfPresent(Date.self, forKey: .stoppedAt)
        secondDisk = (try? data.decodeIfPresent(SecondDisk.self, forKey: .secondDisk)) ?? .automatic
        includesOtherDisks = (try? data.decodeIfPresent(Bool.self, forKey: .includesOtherDisks)) ?? false
    }
}

struct ChangeSummary: Equatable, Sendable {
    let interval: ChangeInterval
    let byPath: Bool
    /// For a page that counts the disk, not only lists it.
    var merged = false
}

struct DirectoryPresentation: Sendable {
    let rows: [SearchResult]
    let totals: DirectoryTotals?
    let uncoveredPaths: [String]
    let changes: [String: Int64]
    let interval: ChangeInterval
    let revision: UInt64?
    let order: DirectoryRowOrder?
}

struct SwipeDestination: Sendable {
    let path: String
    let content: DirectoryPresentation
    let report: ActivityReport
    fileprivate let sourceIdentity: [String]
    fileprivate let destinationSession: UUID?
    fileprivate let order: DirectoryRowOrder
}

@MainActor
@Observable
final class IndexViewModel {
    // SwiftUI tracks individual reads. Only lifecycle and menu-bar inputs
    // also need a catalog notification when no window is observing the model.
    let catalogUpdates = PassthroughSubject<Void, Never>()
    let preferenceUpdates = PassthroughSubject<LocationViewPreferences, Never>()

    var rootPath = NSHomeDirectory() {
        didSet {
            guard oldValue != rootPath else { return }
            directoryHistory = DirectoryNavigationHistory()
            endRapidFileVisit()
            directoryCache.removeAll()
            currentDirectoryPath = rootPath
            presentDirectory(rootPath)
        }
    }
    var query = "" {
        didSet {
            guard query != oldValue else { return }
            invalidateContentRequest()
            if query.isEmpty != oldValue.isEmpty {
                if query.isEmpty {
                    controller?.releaseNameSearchResources()
                    presentDirectory(currentDirectoryPath)
                } else {
                    if let content = visibleDirectoryPresentation {
                        rememberDirectory(content, at: currentDirectoryPath)
                    }
                    locatedPath = nil
                    results = []
                    searchHighlights = [:]
                    isLoading = isMonitoring
                }
                if refreshTimer != nil {
                    scheduleRefresh()
                    updateBrowsedDirectory()
                }
            }
        }
    }
    private(set) var viewPreferences: LocationViewPreferences {
        didSet { if viewPreferences != oldValue { preferenceUpdates.send(viewPreferences) } }
    }
    var secondDisk: SecondDisk {
        get { viewPreferences.secondDisk }
        set { viewPreferences.secondDisk = newValue }
    }
    var includesOtherDisks: Bool {
        get { viewPreferences.includesOtherDisks }
        set { viewPreferences.includesOtherDisks = newValue }
    }
    // Navigation, sorting, search and preferences belong to this location. Only
    // the reader changes when its browser crosses a mount point.
    private var browseMounts = [String: IndexViewModel]()

    func setBrowseMounts(_ mounts: [String: IndexViewModel]) {
        let changed = Set(browseMounts.keys).union(mounts.keys).filter { browseMounts[$0] !== mounts[$0] }
        guard !changed.isEmpty else { return }
        let removed = changed.filter { browseMounts[$0] != nil }
        browseMounts = mounts
        directoryCache.removeAll { cached in changed.contains { PathRules.contains(cached.path, under: $0) } }
        let lost = removed.filter { PathRules.contains(currentDirectoryPath, under: $0) }.min { $0.count < $1.count }
        let destination = lost.flatMap(PathRules.parent(of:)) ?? currentDirectoryPath
        if !removed.isEmpty {
            let valid = directoryHistory.paths.filter { path in !removed.contains { PathRules.contains(path, under: $0) } }
            directoryHistory.retain(valid, current: destination)
            if viewPreferences.directoryHistory != nil { viewPreferences.directoryHistory = directoryHistory }
        }
        if lost != nil {
            endRapidFileVisit()
            showDirectory(destination)
            directoryCache.removeAll { cached in removed.contains { PathRules.contains(cached.path, under: $0) } }
        } else if changed.contains(where: { PathRules.contains(currentDirectoryPath, under: $0) }) {
            invalidateContentRequest()
            resetDirectoryChangeTracking()
            presentDirectory(currentDirectoryPath)
            refresh()
        } else if let openingDirectory, changed.contains(where: { PathRules.contains(openingDirectory, under: $0) }) {
            invalidateContentRequest()
            isLoading = false
        }
    }

    func mountedIndex(at path: String) -> IndexViewModel? {
        browseMounts.keys.filter { PathRules.contains(path, under: $0) }
            .max { $0.count < $1.count }.flatMap { browseMounts[$0] }
    }

    private func pageMount(at path: String) -> IndexViewModel? {
        !query.isEmpty && searchScope == .location ? nil : mountedIndex(at: path)
    }

    private var browsingMount: IndexViewModel? { pageMount(at: currentDirectoryPath) }
    var directorySource: IndexViewModel { browsingMount ?? self }

    private func queries(at path: String) -> any DirectoryQueries {
        (mountedIndex(at: path) ?? self).queries(byPath: changesByPath)
    }

    var fuzzySearch: Bool {
        get { viewPreferences.fuzzySearch }
        set { viewPreferences.fuzzySearch = newValue }
    }
    var searchScope: FileSearchScope {
        get { viewPreferences.searchScope }
        set { viewPreferences.searchScope = newValue }
    }
    private(set) var searchHighlights: [String: FileSearchHighlight] = [:]
    private var sortField: DirectorySort { viewPreferences.sortField }
    private var ascending: Bool { viewPreferences.ascending }
    var changeInterval: ChangeInterval {
        get { viewPreferences.changeInterval }
        set {
            guard changeInterval != newValue else { return }
            hasDirectoryReport = false
            viewPreferences.changeInterval = newValue
            if connectedID != nil || browsingMount != nil { refresh() } else { updateChangeMetrics() }
        }
    }
    var allocationMeasure: AllocationMeasure {
        get { viewPreferences.allocationMeasure }
        set {
            guard allocationMeasure != newValue else { return }
            viewPreferences.allocationMeasure = newValue
            directoryCache.removeAll()
            mapCache = nil
            refresh()
        }
    }

    /// Changes count what happened on disk, or the full size of every path.
    var changesByPath: Bool {
        get { viewPreferences.changesByPath }
        set {
            guard changesByPath != newValue else { return }
            hasDirectoryReport = false
            rootRateWindowStart = nil
            viewPreferences.changesByPath = newValue
            directoryCache.removeAll()
            if connectedID != nil || browsingMount != nil { refresh() } else { updateChangeMetrics() }
        }
    }
    // Folder dashboards already display the shared volume sample. Keep a local
    // fallback for startup, missing capacity and standalone model clients.
    weak var capacityHistory: VolumeHistoryModel?
    /// Set when the location is not on the startup disk.
    var volumeUUID: String?
    /// The root of the stored index if the location shows only a part of it. Then this model
    /// never opens the index for writing, and asks its owner through `send`.
    var dataPath: String?
    /// Changes with each start, for clients that keep parts of an answer.
    private(set) var sessionID = UUID()
    /// Set when the start gave way to an eject request or lost its disk.
    private(set) var retryTime: Date?
    var availability = LocationAvailability.connected {
        didSet {
            guard availability != oldValue, !isMonitoring, !isStopping else { return }
            statusMessage = availability.statusMessage ?? (controller == nil ? "未启动" : "已停止")
            if availability != .connected { errorText = nil }
        }
    }
    private(set) var availableCapacity: Int64 = 0 { didSet { catalogUpdates.send(()) } }
    private(set) var totalCapacity: Int64 = 0 { didSet { catalogUpdates.send(()) } }
    private(set) var sessionChangeBytes: Int64 = 0
    private(set) var intervalChangeBytes: Int64 = 0
    /// The change of the whole root while another location lists it. Nil until it is known.
    var summaryChangeBytes: Int64? { diskSummary?.net }
    private(set) var diskSummary: DiskSummary?
    @ObservationIgnored private var summary: ChangeSummary?
    @ObservationIgnored private var summaryTask: Task<Void, Never>?
    private(set) var shortHistoryAvailable = true
    private var hasDirectoryReport = false
    var intervalAvailable: Bool { hasDirectoryReport && !directorySource.isRestoringHistory && (directorySource.shortHistoryAvailable || changeInterval.seconds > 60) }
    private(set) var directoryRatePerSecond: Double = 0
    private(set) var rootRateWindowStart: Date? {
        didSet {
            // A sliding timestamp alone does not change the graphic.
            if (oldValue == nil) != (rootRateWindowStart == nil) { catalogUpdates.send(()) }
        }
    }
    private(set) var changeRatePerSecond: Double = 0 { didSet { catalogUpdates.send(()) } }
    private(set) var directoryTrend: ActivityTrend?
    private(set) var directoryChanges: [String: Int64] = [:] {
        didSet { updateChangeOrder() }
    }
    private(set) var hasFullChangeHistory = false
    var directoryHistory = DirectoryNavigationHistory()
    var directoryTrail: DirectoryTrail { directoryHistory.trail }
    var directoryNavigationHistory: DirectoryNavigationHistory { directoryHistory }
    var previousDirectoryPath: String? { directoryHistory.back.last }
    var nextDirectoryPath: String? { directoryHistory.forward.last }
    var canGoBack: Bool { previousDirectoryPath != nil }
    var canGoForward: Bool { nextDirectoryPath != nil }

    func directorySwipeDestination(_ direction: DirectorySwipeGesture.Direction, usingHistory: Bool = false) -> String? {
        guard query.isEmpty else { return nil }
        return directoryHistory.swipeDestination(direction, root: rootPath, current: currentDirectoryPath,
                                                 usingHistory: usingHistory)
    }

    private(set) var currentDirectoryPath = NSHomeDirectory() {
        didSet { directoryHistory.trail.visit(currentDirectoryPath) }
    }
    private(set) var currentDirectoryTotals: DirectoryTotals?
    private var directoryCache: [(path: String, content: DirectoryPresentation)] = []
    private(set) var hasDirectoryContents = false
    private(set) var results: [SearchResult] = [] {
        didSet {
            mapCache = nil
            updateChangeOrder()
        }
    }
    private(set) var locatedPath: String?
    private var changeOrderedResults: [SearchResult]?
    @ObservationIgnored private var mapCache: (minimum: Int64, summary: SpaceMapSummary)?
    func mapSummary(minimumAllocated: Int64) -> SpaceMapSummary {
        // Register the input even on a cache hit. A new page invalidates the
        // summary before SwiftUI draws it, without a second state update.
        let rows = results
        let measure = allocationMeasure
        if let cache = mapCache, cache.minimum == minimumAllocated, cache.summary.measure == measure { return cache.summary }
        let summary = SpaceMapSummary(rows: rows, minimumAllocated: minimumAllocated, measure: measure)
        mapCache = (minimumAllocated, summary)
        return summary
    }

    var tableResults: [SearchResult] { changeOrderedResults ?? results }
    static let largeDirectoryThreshold = IndexController.maximumBrowsedDirectoryEntries
    @ObservationIgnored var confirmLargeDirectory: ((String, Int) async -> Bool)?
    @ObservationIgnored private var directoryCheck: Task<Void, Never>?
    private(set) var openingDirectory: String?
    private(set) var checkingDirectory = false
    /// A chosen folder that has not been shown yet. While the service starts, that can take a while.
    @ObservationIgnored private var pendingVisit: RemoteVisit?
    /// The service answers from the saved index and has not finished starting.
    private(set) var isShowingSavedIndex = false
    /// No change is known yet, which is not the same as no change.
    private(set) var isRestoringHistory = false
    private(set) var directoryOpenFailed = false
    private(set) var rapidFileVisit: RapidFileVisit?
    private var magnitudeAscending: Bool?
    var tableSortField: DirectorySort {
        if magnitudeAscending != nil && query.isEmpty { return .change }
        return sortField == .change && !query.isEmpty ? .allocated : sortField
    }
    var tableAscending: Bool {
        if let magnitudeAscending, query.isEmpty { return magnitudeAscending }
        return sortField == tableSortField && ascending
    }
    private(set) var recordsCount = 0 { didSet { catalogUpdates.send(()) } }
    private(set) var totals = DirectoryTotals.zero { didSet { catalogUpdates.send(()) } }
    private(set) var statusMessage: String.LocalizationValue = "未启动"
    private var phase = MonitoringPhase.idle {
        didSet { if oldValue != phase { catalogUpdates.send(()) } }
    }
    var isMonitoring: Bool { phase.isMonitoring }
    var stoppedAt: Date? { isMonitoring ? nil : viewPreferences.stoppedAt }
    var canBrowseIndex: Bool { isMonitoring || controller != nil && recordsCount > 0 }
    var changeReferenceDate: Date? { directorySource.stoppedAt }
    var isStarting: Bool { phase == .starting }
    var isStopping: Bool { phase == .stopping }
    var canStartMonitoring: Bool { phase == .idle }
    var canStopMonitoring: Bool { phase == .running }
    private(set) var isLoading = false
    private(set) var isCalibrating = false
    private(set) var lastCalibrationDate: Date?
    private(set) var lastLocalCalibrationDate: Date?
    private(set) var nextFullCalibrationDate: Date?
    private(set) var lastCalibrationDurationMilliseconds = 0.0
    private(set) var lastCalibrationDirectoryCount = 0
    private(set) var lastCalibrationDirectoriesPerSecond = 0.0
    private(set) var lastQueryDurationMilliseconds = 0.0
    private let queryTiming = CurrentValueSubject<Double, Never>(0)
    var lastQueryEndToEndMilliseconds: Double { queryTiming.value }
    var queryTimingUpdates: AnyPublisher<Double, Never> { queryTiming.eraseToAnyPublisher() }
    private(set) var errorText: String.LocalizationValue? { didSet { catalogUpdates.send(()) } }
    private(set) var issueCount = 0
    private(set) var permissionIssueCount = 0
    var scanErrorCount: Int { max(issueCount - permissionIssueCount, errorText == nil ? 0 : 1) }
    private(set) var coverageRevision: UInt64 = 0
    private(set) var hasIncompleteSubtrees = false
    private(set) var indexHealth = IndexHealth() {
        didSet { catalogUpdates.send(()) }
    }
    var pendingVerificationSince: Date? { indexHealth.pending }
    private(set) var launchAtLogin = false

    var backgroundID: UUID?
    private var connectedID: UUID? { isMonitoring ? backgroundID : nil }
    var isConnected: Bool { connectedID != nil }
    private var remoteSession: UUID?
    @ObservationIgnored private var remoteDirectoryToken: UUID?
    @ObservationIgnored private var mountedCursor: (session: UUID?, revision: UInt64)?
    @ObservationIgnored private var locationSummaryTask: Task<Void, Never>?
    @ObservationIgnored private var lastLocationSummary = Date.distantPast
    var restrictedSizes: [RestrictedRoot: TreeSize] = [:]
    private(set) var restrictedCandidatesForDisplay: Set<RestrictedRoot> = []
    private(set) var restrictedFailures: [RestrictedRoot: RestrictedFailure] = [:]
    private var remoteEarliest: Date?
    private var remoteHistory: ActivityReport?
    private var remoteHistoryTask: Task<Void, Never>?
    var controller: IndexController?
    private let diagnosticRecorder: DiagnosticsRecorder?
    private var diagnostics: DiagnosticsRecorder? {
        diagnosticRecorder?.isEnabled == true ? diagnosticRecorder : nil
    }
    private var lastRecordedCatchUp: Bool?
    private(set) var windowVisible = true
    private var lastStatusPoll = Date.distantPast
    private(set) var cachedMonitoringStatus: (status: MonitoringStatus, sampledUptime: TimeInterval)? {
        didSet { publishIfChanged(IndexHealth(cachedMonitoringStatus?.status), at: \.indexHealth) }
    }
    private var refreshTimer: Timer?
    private var pollingGeneration: UInt64?
    private var startupTask: Task<Void, Never>?
    // AppKit's termination modal loop need not service MainActor work.
    // Only join detached IO, never the task publishing its result to the UI.
    @ObservationIgnored private var drainStartup: (@Sendable () async -> Void)?
    private var isPresentingPreviousIndex = false
    private var replacementStatusMessage: String.LocalizationValue?
    private var contentTask: Task<Void, Never>?
    private var stoppingTask: Task<MonitoringStatus?, Never>?
    private var savedResultsTask: Task<Void, Never>?
    private var generation: UInt64 = 0 { didSet { queryCache = DirectoryQueryCache() } }
    private var queryGeneration: UInt64 = 0
    private var displayedPage: IndexStore.DirectoryPageToken?
    private var displayedRowOrder: DirectoryRowOrder?
    private var presentedRevision: UInt64?
    private var presentedOrder: DirectoryRowOrder?
    private var requiredBrowseRevision: UInt64 = 0
    private var lastRevision: UInt64?
    private let snapshotURLOverride: URL?
    private let reuseSnapshotExclusions: Bool
    private var calibrationInterval: TimeInterval
    private var historyRetentionInterval: TimeInterval
    var fseventsLatency: TimeInterval
    var historyPollMaximumDelay = IndexController.defaultHistoryPollMaximumDelay
    private var configuredExcludedPaths: Set<String>
    private let persistsPreferences: Bool
    private var lowIOCalibration = true
    var historyURL: URL?
    private var legacyHistoryURL: URL?
    var activity: SpaceActivity?
    @ObservationIgnored private var queryCache = DirectoryQueryCache()

    var queries: any DirectoryQueries { queries(byPath: changesByPath) }
    func queries(byPath: Bool) -> any DirectoryQueries {
        if let id = connectedID { return RemoteDirectoryQueries(id: id, rootPath: rootPath, byPath: byPath, send: send) }
        var queries = localQueries
        queries.byPath = byPath
        return queries
    }
    @ObservationIgnored let mergedPages = MergedPages()
    var diskReadKey: String { volumeUUID ?? rootPath }

    /// The first matches by path in the whole location, for another page.
    func search(_ text: String, fuzzy: Bool) async throws -> [SearchResult] {
        if let id = connectedID {
            let page = try await send(.init(op: .page, id: id, directory: rootPath, search: text, fuzzy: fuzzy, omitPageHistory: true))
            guard page.root == rootPath, let rows = page.rows else { throw ServiceFailure.busy }
            return rows
        }
        guard let controller else { throw ServiceFailure.busy }
        let permit = try await controller.acquireIndexRead(.page)
        defer { withExtendedLifetime(permit) {} }
        let root = rootPath
        let work = Task.detached(priority: .userInitiated) {
            controller.withPresentationStore { store in
                DirectoryRows.read(in: store, directory: root, since: nil, search: FileSearchQuery(text, fuzzy: fuzzy),
                                   scope: store.rootPath == root ? nil : root)?.results
            }
        }
        guard let rows = await withTaskCancellationHandler(operation: { await work.value }, onCancel: { work.cancel() }) else {
            throw CancellationError()
        }
        return rows
    }

    /// The search results together with those of other disks.
    func tableResults(adding others: [SearchResult]) -> [SearchResult] {
        guard !others.isEmpty else { return tableResults }
        // Select the same path prefix as a single index before applying the column sort.
        let page = (results + others).sorted { $0.id < $1.id }.prefix(IndexStore.activeSearchLimit)
        return directoryOrder.sortedPage(Array(page))
    }

    @ObservationIgnored var send: @Sendable (DailyRequest) async throws -> DailyResponse = { try await DailyConnection.send($0) }

    var localQueries: LocalDirectoryQueries {
        LocalDirectoryQueries(rootPath: rootPath, controller: controller, activity: activity, stoppedAt: stoppedAt,
                              configuredExcludedPaths: configuredExcludedPaths, cache: queryCache, byPath: changesByPath)
    }

    private var changeMetricsTask: Task<Void, Never>?
    private(set) var lastReportDate: Date?
    private(set) var activitySources: [String: Int64] = [:]
    /// The measure of the published amounts. It follows `changesByPath` once
    /// the next report arrives.
    private(set) var activityByPath = false
    private(set) var pastCoverageIncomplete = false
    private(set) var activityCorrection: Int64 = 0
    private(set) var activityLimited = false
    private(set) var activityGap = false
    private(set) var activityReplayed = false
    private(set) var activityResolution = 1
    private(set) var uncoveredPaths: [String] = []

    @ObservationIgnored private(set) var maintenance: MonitoringMaintenance?
    // Archive, write and delete in submission order for this location. The
    // queue may wait for the index, so callers from the window only enqueue.
    let historyQueue = DispatchQueue(label: "com.spacehelper.location-history", qos: .utility)
    private var historyGeneration: UInt64 = 0
    var trendIdentity: [String] {
        var identity = [rootPath, currentDirectoryPath, changeInterval.rawValue, String(changesByPath), String(generation), String(historyGeneration)]
        if let owner = browsingMount { identity += [owner.sessionID.uuidString, String(owner.historyGeneration)] }
        return identity
    }
    private var historyWriter = ChangeHistoryStore.Writer()

    var volumeUsageRatio: Double {
        guard totalCapacity > 0 else { return 0 }
        return 1 - Double(availableCapacity) / Double(totalCapacity)
    }

    var volumeUsedCapacity: Int64 {
        max(0, totalCapacity - availableCapacity)
    }

    var canCalibrate: Bool { (controller != nil || connectedID != nil && !isStarting) && startupTask == nil && !isPresentingPreviousIndex && isMonitoring && !isStopping && !isCalibrating }

    var indexedSpaceDetail: String {
        Self.indexedSpaceDetail(issueCount: issueCount, hasIncompleteSubtrees: hasIncompleteSubtrees)
    }

    static func indexedSpaceDetail(issueCount: Int, hasIncompleteSubtrees: Bool) -> String {
        if hasIncompleteSubtrees || issueCount > 0 {
            return "按路径 · \(issueCount) 个路径未覆盖"
        }
        return "按路径汇总"
    }

    var statusText: String { InterfaceLanguage.simplifiedChinese.text(statusMessage) }
    var errorMessage: String? { errorText.map(InterfaceLanguage.simplifiedChinese.text) }

    static func monitoringStatusMessage(for status: MonitoringStatus) -> String.LocalizationValue {
        if status.isRootUnavailable { return "监控位置不可用" }
        if status.indexWriteIssue == .lowSpace || status.historyWriteIssue == .lowSpace || status.calibrationWriteIssue == .lowSpace {
            return "存储空间不足，尚未保存"
        }
        if status.calibrationWriteIssue != nil { return "校准进度未保存" }
        if status.indexWriteIssue != nil || status.historyWriteIssue != nil { return "保存失败，正在等待重试" }
        if status.recoveryRetryDelay != nil { return "等待文件事件平稳后恢复" }
        if status.isRebuilding { return "正在重新扫描" }
        if status.isWaitingForStartupHistory { return "正在核对启动历史" }
        if status.pendingVerificationSince != nil { return "监控中 · 部分数据待核对" }
        if let minutes = status.backlogMinutes { return "正在补齐变化 · 落后 \(minutes) 分钟" }
        guard status.eventQueueCaughtUp else {
            return status.hasIncompleteSubtrees ? "补扫中 · \(status.totalIssueCount) 个路径未覆盖" : "正在补齐变化"
        }
        if status.hasIncompleteSubtrees || status.totalIssueCount > 0 {
            return "监控中 · \(status.totalIssueCount) 个路径未覆盖"
        }
        return "监控中"
    }

    private static func monitoringErrorText(for status: MonitoringStatus) -> String.LocalizationValue? {
        guard let issue = status.lastScanIssue else {
            return status.lastError.map { String.LocalizationValue($0) }
        }
        if issue.code == EACCES || issue.code == EPERM {
            return "无权读取监控位置 \(issue.path)（\(issue.code)）"
        }
        return "扫描失败 \(issue.path)（\(String(cString: strerror(issue.code)))，\(issue.code)）"
    }

    init(
        snapshotURL: URL? = nil,
        calibrationInterval: TimeInterval = 259_200,
        historyRetentionDays: Int = 7,
        lowIOCalibration: Bool = true,
        fseventsLatency: TimeInterval = FSEventsWatcher.defaultLatency,
        excludedPaths: Set<String> = [],
        reuseSnapshotExclusions: Bool = false,
        diagnosticRecorder: DiagnosticsRecorder? = nil,
        viewPreferences: LocationViewPreferences = LocationViewPreferences()
    ) {
        self.viewPreferences = viewPreferences
        snapshotURLOverride = snapshotURL
        self.reuseSnapshotExclusions = reuseSnapshotExclusions
        self.diagnosticRecorder = diagnosticRecorder
        self.calibrationInterval = calibrationInterval
        historyRetentionInterval = TimeInterval(max(1, historyRetentionDays) * 86400)
        self.lowIOCalibration = lowIOCalibration
        self.fseventsLatency = fseventsLatency
        configuredExcludedPaths = excludedPaths
        persistsPreferences = snapshotURL == nil
        if snapshotURL == nil {
            rootPath = UserDefaults.standard.string(forKey: "rootPath") ?? NSHomeDirectory()
            currentDirectoryPath = rootPath
            launchAtLogin = SMAppService.mainApp.status == .enabled
        }
    }

    func updateSettings(calibrationMinutes: Double, historyRetentionDays: Int, lowIOCalibration: Bool) {
        calibrationInterval = max(86_400, calibrationMinutes * 60)
        self.lowIOCalibration = lowIOCalibration
        maintenance?.calibrationInterval = calibrationInterval
        maintenance?.lowIOCalibration = lowIOCalibration
        if maintenance != nil { publishCalibrationSchedule() }
        let retention = TimeInterval(max(1, historyRetentionDays) * 86400)
        guard retention != historyRetentionInterval else { return }
        historyRetentionInterval = retention
        // The index checkpoint and periodic history must share their clear fence.
        activity?.setRetention(days: historyRetentionDays)
        updateChangeMetrics()
    }

    func reportConfigurationError(_ message: String.LocalizationValue) {
        publishIfChanged(message, at: \.errorText)
    }

    func updateExcludedPaths(_ paths: Set<String>) {
        configuredExcludedPaths = paths
    }

    func restoreMonitoringIfNeeded() {
        guard persistsPreferences,
              UserDefaults.standard.bool(forKey: "restoreMonitoring"),
              !isMonitoring else { return }
        startMonitoring()
    }

    func setLaunchAtLogin(_ enabled: Bool) {
        do {
            if enabled {
                try SMAppService.mainApp.register()
            } else {
                try SMAppService.mainApp.unregister()
            }
        } catch {
            errorText = "登录启动设置失败：\(error.localizedDescription)"
        }
        launchAtLogin = SMAppService.mainApp.status == .enabled
    }

    func startMonitoring(restoringDirectory: Bool = false) {
        guard canStartMonitoring else { return }
        savedResultsTask?.cancel()
        savedResultsTask = nil
        controller = nil
        phase = .starting
        statusMessage = "正在初始化索引"
        retryTime = nil
        cachedMonitoringStatus = nil
        lastStatusPoll = .distantPast
        if persistsPreferences {
            UserDefaults.standard.set(rootPath, forKey: "rootPath")
        }
        query = ""
        generation &+= 1
        queryGeneration &+= 1
        sessionID = UUID()
        let generation = generation
        let normalized = PathRules.normalize(rootPath)
        let snapshotURL = snapshotURLOverride ?? Self.snapshotURL(for: normalized)
        let files = MonitoringFiles(snapshot: snapshotURL)
        let retention = historyRetentionInterval
        let recorder = diagnosticRecorder
        let scannerExclusions = files.exclusions(root: normalized, configured: configuredExcludedPaths, recorder: recorder)
        let requestedDirectory = restoringDirectory ? viewPreferences.directoryPath : nil
        let requestedHistory = restoringDirectory ? viewPreferences.directoryHistory : nil
        lastRecordedCatchUp = nil
        historyURL = files.history
        legacyHistoryURL = files.legacy
        let startingHistoryGeneration = historyGeneration
        historyWriter = ChangeHistoryStore.Writer()
        maintenance = nil
        shortHistoryAvailable = true
        rootPath = normalized
        let withinRoot: (String) -> Bool = { path in
            path.hasPrefix("/") && path == PathRules.normalize(path) &&
                PathRules.contains(path, under: normalized) &&
                !scannerExclusions.contains { PathRules.contains(path, under: $0) }
        }
        var initialHistory = requestedHistory ?? DirectoryNavigationHistory()
        let initialDirectory = requestedDirectory.flatMap { withinRoot($0) ? $0 : nil } ?? normalized
        initialHistory.retain(Set(initialHistory.paths.filter(withinRoot)), current: initialDirectory)
        directoryHistory = initialHistory
        currentDirectoryPath = initialDirectory
        directoryCache.removeAll()
        resetChangeTracking()
        updateVolumeCapacity()
        contentTask?.cancel()
        contentTask = nil
        refreshTimer?.invalidate()
        refreshTimer = nil
        isPresentingPreviousIndex = false
        replacementStatusMessage = nil
        results = []
        recordsCount = 0
        totals = .zero
        currentDirectoryTotals = nil
        displayedPage = nil
        displayedRowOrder = nil
        requiredBrowseRevision = 0
        lastRevision = nil
        mountedCursor = nil
        remoteDirectoryToken = nil
        lastLocationSummary = .distantPast
        lastCalibrationDate = nil
        isCalibrating = false
        isLoading = true
        errorText = nil
        isShowingSavedIndex = false
        isRestoringHistory = false
        pendingVisit = nil
        openingDirectory = nil
        if backgroundID != nil {
            self.activity = nil
            remoteSession = nil
            remoteHistory = nil
            remoteEarliest = nil
            scheduleRefresh()
            refresh()
            return
        }
        let activity = SpaceActivity(root: normalized)
        self.activity = activity
        activity.setRetention(days: Int(retention / 86400))
        let selfExclusions = configuredExcludedPaths
        let latency = fseventsLatency
        let historyPollMaximumDelay = historyPollMaximumDelay
        let reuseSnapshotExclusions = reuseSnapshotExclusions
        let volumeUUID = volumeUUID
        let historyQueue = historyQueue
        let writer = historyWriter
        let load = Task.detached(priority: windowVisible ? .userInitiated : .utility) {
            try historyQueue.sync {
                let session = try DatasetOwner.shared.open(root: normalized, volumeUUID: volumeUUID, files: files, activity: activity, writer: writer,
                    exclusions: scannerExclusions, scopeExclusions: selfExclusions,
                    reuseSnapshotExclusions: reuseSnapshotExclusions, latency: latency,
                    historyPollMaximumDelay: historyPollMaximumDelay, recorder: recorder)
                return (session, session.loadCalibration())
            }
        }
        // A session that was opened but never started has to make way for the next one.
        drainStartup = { try? await load.value.0.close() }
        startupTask = Task {
            let loaded = await load.result
            guard self.generation == generation, !Task.isCancelled else { return }
            let session: MonitoringSession, savedJournal: CalibrationJournal
            switch loaded {
            case .success(let value): (session, savedJournal) = value
            case .failure(let error):
                startupTask = nil
                drainStartup = nil
                failStart(controller: nil, generation: generation, error: error)
                return
            }
            let maintenance = MonitoringMaintenance(session: session, root: normalized, journal: savedJournal,
                calibrationInterval: calibrationInterval, lowIOCalibration: lowIOCalibration, historyQueue: historyQueue, sampleSystemLoad: true)
            self.maintenance = maintenance
            let controller = session.controller
            self.controller = controller
            publishCalibrationSchedule()
            if historyGeneration != startingHistoryGeneration { activity.clear() }
            activity.setRetention(days: Int(historyRetentionInterval / 86400))
            let mountedPaths = (requestedHistory?.paths ?? []).union([initialDirectory]).filter { mountedIndex(at: $0) != nil }
            let activation = Task.detached(priority: windowVisible ? .userInitiated : .utility) {
                () -> (status: MonitoringStatus, calibrationBaseline: Int64?, directory: String?, history: DirectoryNavigationHistory?) in
                try session.start(onInitialProgress: {
                    Task { @MainActor in
                        guard self.generation == generation, self.controller === controller,
                              self.startupTask != nil else { return }
                        self.isPresentingPreviousIndex = true
                        self.statusMessage = "首次扫描中 · 显示已读取部分"
                        if self.windowVisible && self.contentTask == nil { self.refreshContent(userInitiated: false) }
                    }
                }) {
                    Task { @MainActor in
                        guard self.generation == generation, self.controller === controller,
                              self.startupTask != nil else { return }
                        self.isPresentingPreviousIndex = true
                        self.statusMessage = "正在重新扫描 · 显示上次索引"
                        self.refresh()
                    }
                }
                let status = controller.currentStatus()
                let calibrationBaseline = savedJournal.restorableFullDate(from: status, at: Date()) != nil
                    ? controller.withStore { $0.totals(at: normalized)?.allocatedSize ?? 0 }
                    : nil
                var paths = requestedHistory?.paths ?? []
                if let requestedDirectory { paths.insert(requestedDirectory) }
                let candidates = paths.filter { path in
                    path.hasPrefix("/") && path == PathRules.normalize(path) &&
                        PathRules.contains(path, under: normalized) &&
                        !scannerExclusions.contains { PathRules.contains(path, under: $0) }
                }
                // Validate each saved path once without holding the index queue during disk reads.
                let indexed = candidates.isEmpty ? [] : controller.withStore { store in
                    candidates.filter { store.record(at: $0)?.kind == .directory || mountedPaths.contains($0) }
                }
                let scanner = DirectoryScanner()
                let valid = Set(indexed.filter { (try? scanner.metadata(at: $0))?.kind == .directory })
                let directory = requestedDirectory.flatMap { valid.contains($0) ? $0 : nil }
                var history = requestedHistory
                history?.retain(valid, current: directory ?? normalized)
                return (status, calibrationBaseline, directory, history)
            }
            drainStartup = { _ = await activation.result }
            let result = await activation.result
            // Cancellation transfers ownership to stopMonitoring or terminationWork.
            guard self.generation == generation, !Task.isCancelled else { return }
            startupTask = nil
            drainStartup = nil
            switch result {
            case .success(let startup):
                // Navigation can already be available while the initial scan is running.
                if (requestedDirectory != nil || requestedHistory != nil),
                   viewPreferences.directoryPath == requestedDirectory,
                   viewPreferences.directoryHistory == requestedHistory {
                    directoryHistory = startup.history ?? DirectoryNavigationHistory()
                    let path = startup.directory ?? normalized
                    if path != currentDirectoryPath {
                        currentDirectoryPath = path
                        if query.isEmpty { presentDirectory(path) }
                    } else {
                        directoryHistory.trail.visit(path)
                    }
                    if startup.directory != requestedDirectory || startup.history != requestedHistory {
                        var preferences = viewPreferences
                        preferences.directoryPath = startup.directory
                        preferences.directoryHistory = startup.history
                        viewPreferences = preferences
                    }
                }
                finishStart(status: startup.status, calibrationBaseline: startup.calibrationBaseline)
            case .failure(let error):
                failStart(controller: controller, generation: generation, error: error)
            }
        }
    }

    // Drop all callbacks before handing the writer to the shutdown queue.
    // A read-only client has no session and never writes the agent's files.
    private func beginShutdown(_ next: MonitoringPhase) {
        // Quit takes over the same session and retries synchronously. Wake
        // any sleeping stop task so a full disk cannot stall the quit panel.
        if next == .terminating, maintenance != nil { stoppingTask?.cancel() }
        phase = next
        generation &+= 1
        startupTask?.cancel()
        drainStartup = nil
        savedResultsTask?.cancel()
        locationSummaryTask?.cancel()
        locationSummaryTask = nil
        invalidateContentRequest()
        refreshTimer?.invalidate()
        refreshTimer = nil
        isPresentingPreviousIndex = false
        replacementStatusMessage = nil
        isLoading = false
        isCalibrating = false
        isShowingSavedIndex = false
        isRestoringHistory = false
    }

    private func shutdownWork(keepingIndex: Bool, stoppedAt: Date?) -> @Sendable () throws -> Void {
        let session = maintenance?.session
        let journal = maintenance?.finish()
        let recorder = diagnosticRecorder
        return {
            defer { recorder?.flush() }
            try session?.close(keepingIndex: keepingIndex, stoppedAt: stoppedAt, calibration: journal)
        }
    }

    func prepareForTermination() {
        beginShutdown(.terminating)
        let finish = shutdownWork(keepingIndex: false, stoppedAt: nil)
        try? historyQueue.sync(execute: finish)
    }

    func terminationWork() -> @Sendable () async throws -> Void {
        let starting = drainStartup
        let stopping = stoppingTask
        beginShutdown(.terminating)
        let finish = shutdownWork(keepingIndex: false, stoppedAt: nil)
        let queue = historyQueue
        return {
            _ = await stopping?.value
            // Cancel the controller before waiting for an initial scan. The
            // next writer must also wait for a pending snapshot open to exit.
            let result = Result { try queue.sync(execute: finish) }
            await starting?()
            try result.get()
        }
    }

    /// A location sharing this index may reopen its stopped snapshot as soon
    /// as the writer has finished. It need not wait for the owner's UI refresh.
    func waitForPendingStop() async {
        _ = await stoppingTask?.value
    }

    func stopMonitoring(keepingResults: Bool = false, at stopDate: Date = Date()) {
        guard phase != .terminating, !isStopping, isMonitoring || !keepingResults && controller != nil else { return }
        let remote = connectedID != nil
        let starting = drainStartup
        beginShutdown(.stopping)
        startupTask = nil
        statusMessage = "正在停止并保存"
        let token = generation
        let controller = controller
        if persistsPreferences { UserDefaults.standard.set(false, forKey: "restoreMonitoring") }
        if keepingResults {
            viewPreferences.stoppedAt = stopDate
        } else {
            results = []
            recordsCount = 0
            totals = .zero
            currentDirectoryTotals = nil
            lastCalibrationDate = nil
            activity = nil
            directoryCache.removeAll()
            resetChangeTracking()
            self.controller = nil
        }
        lastRevision = nil
        let stopping: Task<MonitoringStatus?, Never>
        if remote {
            restrictedSizes = [:]
            restrictedCandidatesForDisplay = []
            restrictedFailures = [:]
            stopping = Task.detached(priority: .utility) { [send] in
                do {
                    _ = try await send(.init(op: .synchronize))
                    return nil
                } catch {
                    var status = MonitoringStatus()
                    status.lastError = error.localizedDescription
                    return status
                }
            }
        } else {
            let finish = shutdownWork(keepingIndex: keepingResults, stoppedAt: keepingResults ? stopDate : nil)
            let queue = historyQueue
            stopping = Task.detached(priority: .utility) { [weak self] in
                var result = Result { try queue.sync(execute: finish) }
                await starting?()
                // Stay in .stopping until the write barrier succeeds. Readers,
                // deletion and replacement writers all wait for this task.
                var delay = 2
                while case .failure(let error) = result {
                    let message = error.localizedDescription
                    Task { @MainActor [weak self] in
                        guard let self, self.generation == token, self.isStopping else { return }
                        self.statusMessage = "保存失败，正在等待重试"
                        self.errorText = String.LocalizationValue(message)
                    }
                    do { try await Task.sleep(for: .seconds(delay)) }
                    catch { return nil }
                    delay = min(delay * 2, 60)
                    result = Result { try queue.sync(execute: finish) }
                }
                return controller?.currentStatus()
            }
        }
        stoppingTask = stopping
        Task {
            let status = await stopping.value
            guard self.generation == token else { return }
            if remote {
                remoteHistory = nil
                remoteSession = nil
                remoteEarliest = nil
            }
            maintenance = nil
            finishStop(generation: token, status: status, keepingResults: keepingResults && (!remote || status == nil))
        }
    }

    func loadSavedResults(forBrowser: Bool = false) {
        guard windowVisible || summary != nil || forBrowser, canStartMonitoring, controller == nil, savedResultsTask == nil,
              let snapshotURL = snapshotURLOverride, FileManager.default.fileExists(atPath: snapshotURL.path) else { return }
        let root = rootPath, dataPath = dataPath ?? rootPath
        let generation = generation
        let snapshotDate = viewPreferences.stoppedAt
        let requestedDirectory = viewPreferences.directoryPath
        let requestedHistory = viewPreferences.directoryHistory
        let mountedPaths = (requestedHistory?.paths ?? []).union([requestedDirectory ?? root]).filter { mountedIndex(at: $0) != nil }
        let scopeExclusions = configuredExcludedPaths
        let retentionDays = Int(historyRetentionInterval / 86_400)
        let volumeUUID = volumeUUID
        let historyQueue = historyQueue
        let files = MonitoringFiles(snapshot: snapshotURL)
        isLoading = true
        let recorder = diagnostics
        let read = Task.detached(priority: .userInitiated) {
            guard let saved = try? historyQueue.sync(execute: {
                try files.readStopped(root: dataPath, stoppedAt: snapshotDate, retentionDays: retentionDays,
                                      scopeExclusions: scopeExclusions, volumeUUID: volumeUUID, diagnostics: recorder)
            }), !Task.isCancelled else {
                return nil as (IndexController, SpaceActivity, Date?, String, DirectoryNavigationHistory, MonitoringStatus)?
            }
            let status = saved.controller.currentStatus()
            return saved.controller.withStore { store in
                let directory = requestedDirectory.flatMap { mountedPaths.contains($0) || store.record(at: $0)?.kind == .directory ? $0 : nil } ?? root
                var navigation = requestedHistory ?? DirectoryNavigationHistory()
                let validPaths = Set(navigation.paths.filter { mountedPaths.contains($0) || store.record(at: $0)?.kind == .directory })
                navigation.retain(validPaths, current: directory)
                return (saved.controller, saved.activity, saved.date, directory, navigation, status)
            }
        }
        savedResultsTask = Task { [weak self] in
            let result = await read.value
            guard let self, self.generation == generation, !Task.isCancelled else { return }
            self.savedResultsTask = nil
            self.isLoading = false
            guard let (controller, activity, date, directory, navigation, status) = result, self.canStartMonitoring else { return }
            self.controller = controller
            self.activity = activity
            self.publishCoverageStatus(status)
            self.shortHistoryAvailable = activity.shortHistoryAvailable
            self.directoryHistory = navigation
            self.currentDirectoryPath = directory
            if self.errorText == nil { self.statusMessage = self.availability.statusMessage ?? "已停止" }
            if self.viewPreferences.stoppedAt == nil { self.viewPreferences.stoppedAt = date }
            self.refresh()
            self.updateSummary()
        }
    }

    func coverageIssues() async -> [ScanIssue] { await queries.coverageIssues() }

    /// Keeps the totals and the change in this range current while the model is hidden.
    func summarize(_ value: ChangeSummary?) {
        guard summary != value else { return }
        let sameAmount = summary?.interval == value?.interval && summary?.byPath == value?.byPath && value?.merged != true
        summary = value
        summaryTask?.cancel()
        summaryTask = nil
        if !sameAmount { publishIfChanged(nil, at: \.diskSummary) }
        guard value != nil else { return }
        loadSavedResults()
        updateSummary()
    }

    private func updateSummary() {
        guard let summary, summaryTask == nil, !isRestoringHistory else { return }
        let root = rootPath, now = stoppedAt ?? Date()
        let remote = connectedID, activity = activity, send = send
        guard remote != nil || activity != nil else { return }
        summaryTask = Task { [weak self] in
            let report: ActivityReport?
            if let remote {
                report = (try? await send(.init(op: .activity, id: remote, directory: root, interval: summary.interval.seconds,
                                                changesByPath: summary.byPath)))?.history
            } else {
                let job = Task.detached(priority: .utility) { () -> ActivityReport? in
                    guard let permit = try? await WorkBudget.shared.acquire(.page) else { return nil }
                    defer { withExtendedLifetime(permit) {} }
                    return activity?.report(directory: root, interval: summary.interval.seconds, now: now,
                                            includeTrend: summary.merged, byPath: summary.byPath, root: root)
                }
                report = await withTaskCancellationHandler { await job.value } onCancel: { job.cancel() }
            }
            guard let self, !Task.isCancelled, self.summary == summary else { return }
            self.summaryTask = nil
            self.publishIfChanged(report.map { DiskSummary($0, complete: summary.merged) }, at: \.diskSummary)
        }
    }

    func setWindowVisible(_ visible: Bool) {
        guard windowVisible != visible else { return }
        windowVisible = visible
        if !visible {
            cancelDirectoryCheck()
            displayedPage = nil
            displayedRowOrder = nil
            controller?.releaseNameSearchResources()
        }
        if refreshTimer != nil { scheduleRefresh() }
        if connectedID != nil { refresh(); return }
        if controller != nil, startupTask == nil || isPresentingPreviousIndex {
            refresh()
            if visible && isMonitoring { poll() }
        }
    }

    func refresh() {
        refreshContent(userInitiated: true)
    }

    /// Wait for the initial index and the requested presentation read to publish.
    var isScanningFirstIndex: Bool { controller?.hasInitialPreview ?? false }

    func waitForContent(allowPreview: Bool = false) async {
        if !allowPreview || !isScanningFirstIndex { await startupTask?.value }
        while let check = directoryCheck { await check.value }
        await contentTask?.value
        await locationSummaryTask?.value
    }

    var monitoringStatus: MonitoringStatus? { controller?.currentStatus() ?? cachedMonitoringStatus?.status }

    private func updateBrowsedDirectory() {
        guard let controller, isMonitoring else { return }
        let own = mountedIndex(at: currentDirectoryPath) == nil
        if startupTask != nil && own { controller.prioritizeInitialDirectory(currentDirectoryPath) }
        let path = own && windowVisible && query.isEmpty && startupTask == nil ? currentDirectoryPath : nil
        controller.setBrowsedDirectory(path) { [weak self, weak controller] revision in
            Task { @MainActor in
                guard let self, let controller, self.controller === controller, self.windowVisible,
                      self.query.isEmpty, self.currentDirectoryPath == path else { return }
                self.requiredBrowseRevision = max(self.requiredBrowseRevision, revision)
                if self.contentTask == nil, self.lastRevision.map({ $0 < revision }) ?? true {
                    self.refreshContent(userInitiated: false)
                }
            }
        }
    }

    private var directoryOrder: DirectoryRowOrder {
        let field = sortField == .change ? DirectorySort.allocated : sortField
        let ascending = sortField != .change && self.ascending
        return DirectoryRowOrder(comparators: [
            field.comparator(ascending: ascending, allocation: allocationMeasure), KeyPathComparator<SearchResult>(\.metadata.path)
        ], allocationAscending: field == .allocated ? ascending : nil, allocation: allocationMeasure)
    }

    private func refreshContent(userInitiated: Bool) {
        updateBrowsedDirectory()
        if let owner = browsingMount {
            refreshLocationSummary()
            if windowVisible { refreshPage(from: owner, requested: userInitiated) }
            return
        }
        if connectedID != nil { refreshPage(from: self, requested: userInitiated); return }
        guard let controller, startupTask == nil || isPresentingPreviousIndex else {
            isLoading = isMonitoring
            return
        }
        queryGeneration &+= 1
        let requestStarted = ProcessInfo.processInfo.systemUptime
        let queryGeneration = queryGeneration
        let generation = generation
        let root = rootPath
        let directory = currentDirectoryPath
        let query = query
        let fuzzy = fuzzySearch
        let searchDirectory = searchScope == .directory ? directory : dataPath == nil ? nil : root
        let rootOrdered = query.isEmpty && directory == root && (sortField == .change || sortField == .allocated && !ascending)
        let order = directoryOrder
        let window = windowVisible
        let sampleDirectory = query.isEmpty && window
        let previous = window && query.isEmpty && DirectoryRowOrder.eligibleCounts.contains(results.count) ? results : []
        let priorOrder = displayedRowOrder
        let trackRows = window && query.isEmpty && (directory != root || rootOrdered)
        let token = trackRows && !userInitiated && priorOrder == order ? displayedPage : nil
        let recorder = diagnostics
        contentTask?.cancel()
        if userInitiated && window { isLoading = true }
        contentTask = Task.detached(priority: window ? .userInitiated : .utility) {
            guard let permit = try? await controller.acquireIndexRead(.page) else { return }
            defer { withExtendedLifetime(permit) {} }
            let fileQuery = window && !query.isEmpty ? FileSearchQuery(query, fuzzy: fuzzy) : nil
            func readSnapshot(since token: IndexStore.DirectoryPageToken?) -> ContentSnapshot? {
                let queuedAt = ProcessInfo.processInfo.systemUptime
                return controller.withPresentationStore { store -> ContentSnapshot? in
                    let readStarted = ProcessInfo.processInfo.systemUptime
                    guard !Task.isCancelled else { return nil }
                    let page: DirectoryRows
                    if window {
                        guard let read = DirectoryRows.read(in: store, directory: directory, since: token,
                                                            search: fileQuery, scope: searchDirectory) else { return nil }
                        page = read
                    } else {
                        page = DirectoryRows(results: [])
                    }
                    let results = page.results
                    let changes = page.changedPaths
                    if let recorder, let strategy = page.strategy, let scanned = page.scannedIndex {
                        var event = DiagnosticsEvent(category: "name_search")
                        event.revision = store.presentationRevision
                        event.durationMilliseconds = (ProcessInfo.processInfo.systemUptime - readStarted) * 1000
                        event.queueWaitMilliseconds = (readStarted - queuedAt) * 1000
                        event.records = store.recordCount
                        event.details = ["strategy": strategy, "fullIndex": String(scanned),
                                         "returnedRows": String(results.count),
                                         "queryUTF8Bytes": String(query.utf8.count), "fuzzy": String(fuzzy)]
                        recorder.record(event)
                    }
                    if !window, let recorder {
                        var event = DiagnosticsEvent(category: "background_summary")
                        event.details = ["directoryHistory": String(sampleDirectory)]
                        recorder.record(event)
                    }
                    return ContentSnapshot(
                        requestUptime: requestStarted,
                        revision: store.presentationRevision,
                        recordsCount: store.recordCount(under: root),
                        rootTotals: store.totals(at: root) ?? .zero,
                        coveragePaths: window ? store.uncoveredPaths(under: directory) : [],
                        currentTotals: window ? store.totals(at: directory) : nil,
                        calibrationDate: store.lastCalibrationDate,
                        directoryPath: directory,
                        results: results, changedPaths: changes,
                        directoryPage: trackRows && (changes != nil || DirectoryRowOrder.eligibleCounts.contains(results.count))
                            ? store.trackDirectoryPage(at: directory) : nil,
                        scannedSearchIndex: page.scannedIndex,
                        queueWaitMilliseconds: (readStarted - queuedAt) * 1000,
                        readDurationMilliseconds: (ProcessInfo.processInfo.systemUptime - readStarted) * 1000
                    )
                }
            }
            guard var snapshot = readSnapshot(since: token) else { return }
            guard !Task.isCancelled else { return }
            if window {
                if query.isEmpty {
                    if let paths = snapshot.changedPaths,
                       let patched = order.applying(paths: paths, replacements: snapshot.results, to: previous) {
                        snapshot.results = patched
                        snapshot.strictRowOrder = order
                    } else {
                        if snapshot.changedPaths != nil {
                            guard let full = readSnapshot(since: nil) else { return }
                            snapshot = full
                        }
                        snapshot.strictRowOrder = order.sort(&snapshot.results, previous: previous, priorOrder: priorOrder)
                    }
                } else {
                    snapshot.results.sort(using: order.comparators)
                    if let fileQuery {
                        for result in snapshot.results {
                            guard !Task.isCancelled else { return }
                            snapshot.searchHighlights[result.id] = fileQuery.highlight(for: result.metadata, relativeTo: root)
                        }
                    }
                }
            }
            guard !Task.isCancelled else { return }
            await self.applyContent(snapshot, order: order, controller: controller, generation: generation, queryGeneration: queryGeneration)
        }
    }

    func open(_ result: SearchResult) {
        if !query.isEmpty {
            locate(result.metadata)
        } else if result.metadata.kind == .directory {
            openDirectory(result.id)
        }
    }

    func locate(_ record: FileMetadata) {
        locate(record, afterOpening: nil)
    }

    func locate(_ record: FileMetadata, afterOpening: (() -> Void)?) {
        let parent = PathRules.parent(of: record.path) ?? rootPath
        navigate(to: PathRules.contains(parent, under: rootPath) ? parent : rootPath,
                 locating: record.path, prepared: nil, onArrival: afterOpening)
    }

    func select(_ record: FileMetadata) {
        guard PathRules.contains(record.path, under: rootPath) else { return }
        if record.kind == .directory { openDirectory(record.path) }
        else if !query.isEmpty || PathRules.parent(of: record.path) != currentDirectoryPath { locate(record) }
        else { locatedPath = record.path }
    }

    func directEntryCount(at path: String) async throws -> Int {
        let owner = mountedIndex(at: path) ?? self
        let byPath = changesByPath
        let count = try await mergedPages.slots.window(.seconds(5)).one(owner.diskReadKey) { [weak self] in
            if owner !== self, !owner.isMonitoring { await owner.prepareSavedReader() }
            try Task.checkCancellation()
            return try await owner.queries(byPath: byPath).directEntryCount(at: path)
        }
        guard owner === (mountedIndex(at: path) ?? self) else { throw ServiceFailure.busy }
        return count
    }

    private func prepareSavedReader() async {
        loadSavedResults(forBrowser: true)
        await savedResultsTask?.value
    }

    private func cancelDirectoryCheck() {
        directoryCheck?.cancel()
        directoryCheck = nil
        checkingDirectory = false
    }

    // Only explicit window visits ask for approval. A poll, startup restore,
    // or change to the current directory never pops up another alert.
    func checkDirectoryOpen(_ path: String, historyDirection: DirectorySwipeGesture.Direction? = nil,
                            proceed: @escaping () -> Void) {
        cancelDirectoryCheck()
        guard let confirmLargeDirectory else { proceed(); return }
        if openingDirectory != nil {
            invalidateContentRequest()
            isLoading = false
        }
        let token = generation, source = currentDirectoryPath, search = query, owner = mountedIndex(at: path)
        checkingDirectory = true
        directoryCheck = Task { [weak self] in
            guard let self else { return }
            defer {
                if !Task.isCancelled {
                    directoryCheck = nil
                    checkingDirectory = false
                }
            }
            @MainActor func stillCurrent() -> Bool {
                !Task.isCancelled && generation == token && windowVisible &&
                    currentDirectoryPath == source && query == search && mountedIndex(at: path) === owner
            }
            do {
                var known: Int?
                while known == nil {
                    do { known = try await directEntryCount(at: path) }
                    catch is IndexOpening { try await Task.sleep(for: IndexOpening.retryDelay) }
                    guard stillCurrent() else { return }
                }
                let count = known ?? 0
                // A zero count can also mean an empty folder or incomplete coverage.
                // Only discard a visit on confirmed absence or replacement by a file.
                if count == 0, let historyDirection {
                    let status = await activityPaths([path], includeHistory: false)[path]
                    guard stillCurrent() else { return }
                    switch status {
                    case .missing: break
                    case .indexed(let record) where record.kind != .directory: break
                    case .indexed: proceed(); return
                    // The visit itself tells a missing folder from an index that is still opening.
                    case .unindexed, nil:
                        while isConnected && !hasDirectoryContents {
                            try await Task.sleep(for: IndexOpening.retryDelay)
                            guard stillCurrent() else { return }
                        }
                        if isConnected { proceed() } else { directoryOpenFailed = true }
                        return
                    }
                    var history = directoryHistory
                    history.retain(history.paths.subtracting([path]), current: source)
                    directoryHistory = history
                    viewPreferences.directoryHistory = history
                    followHistory(historyDirection)
                    return
                }
                if count >= Self.largeDirectoryThreshold {
                    guard await confirmLargeDirectory(path, count), stillCurrent() else { return }
                }
                proceed()
            } catch {
                if stillCurrent() { directoryOpenFailed = true }
            }
        }
    }

    // Prepare the destination without changing the visible directory or its live index subscription.
    func prepareSwipe(to path: String) async -> SwipeDestination? {
        // Do not build a huge page for a gesture that might still be cancelled.
        // A committed swipe without a preview uses the normal open check.
        if confirmLargeDirectory != nil {
            let source = trendIdentity
            guard let count = try? await directEntryCount(at: path), count < Self.largeDirectoryThreshold,
                  source == trendIdentity, !Task.isCancelled else { return nil }
        }
        guard windowVisible, query.isEmpty, PathRules.contains(path, under: rootPath) else { return nil }
        let identity = trendIdentity, interval = changeInterval, order = directoryOrder
        let controller = controller, activity = activity
        let owner = mountedIndex(at: path)
        let source = queries(at: path), cached = directoryPresentation(for: path)
        let preview = try? await mergedPages.slots.window(.seconds(5)).one(owner?.diskReadKey ?? diskReadKey) {
            await source.preview(directory: path, interval: interval, order: order, cached: cached)
        }
        guard let preview, !Task.isCancelled, self.controller === controller, self.activity === activity,
              owner === mountedIndex(at: path), identity == trendIdentity, order == directoryOrder, windowVisible, query.isEmpty else { return nil }
        return SwipeDestination(path: path, content: preview.content, report: preview.report,
                                sourceIdentity: identity, destinationSession: owner?.sessionID, order: order)
    }

    func openDirectory(_ path: String, locating item: String? = nil) {
        navigate(to: path, locating: item, prepared: nil)
    }

    func openRapidFiles(_ visit: RapidFileVisit) {
        guard query.isEmpty, visit.directory == currentDirectoryPath else { return }
        navigate(to: visit.openedRow, locating: nil, prepared: nil, checkCurrent: true) { [weak self] in
            guard let self else { return }
            rapidFileVisit = visit
            magnitudeAscending = false
            updateChangeOrder()
        }
    }

    func endRapidFileVisit() {
        guard rapidFileVisit != nil else { return }
        rapidFileVisit = nil
        magnitudeAscending = nil
        updateChangeOrder()
    }

    func returnToRapidChanges(restore: @escaping (RapidFileVisit) -> Void) {
        guard let visit = rapidFileVisit, query.isEmpty else { return }
        navigate(to: visit.directory, locating: nil, prepared: nil, interval: visit.interval) { [weak self] in
            guard let self, rapidFileVisit != nil else { return }
            endRapidFileVisit()
            restore(visit)
        }
    }

    func openPreparedDirectory(_ destination: SwipeDestination) {
        guard windowVisible, query.isEmpty, destination.sourceIdentity == trendIdentity,
              destination.destinationSession == mountedIndex(at: destination.path)?.sessionID,
              destination.order == directoryOrder else { return }
        navigate(to: destination.path, locating: nil, prepared: destination)
    }

    private func navigate(to path: String, locating item: String?, prepared: SwipeDestination?,
                          interval: ChangeInterval? = nil, checkCurrent: Bool = false, onArrival: (() -> Void)? = nil) {
        guard PathRules.contains(path, under: rootPath) else { return }
        cancelDirectoryCheck()
        guard !query.isEmpty || currentDirectoryPath != path || item != nil else {
            if let onArrival {
                if checkCurrent { checkDirectoryOpen(path, proceed: onArrival); return }
                if let interval { changeInterval = interval }
                onArrival()
            }
            return
        }
        var history = directoryHistory
        if currentDirectoryPath != path { history.recordVisit(from: currentDirectoryPath) }
        visitDirectory(path, locating: item, prepared: prepared, history: history, interval: interval, onArrival: onArrival)
    }

    func goBack() { followHistory(.back) }
    func goForward() { followHistory(.forward) }

    // A history swipe consumes the same entry as the matching arrow. Opening
    // the destination as a new visit instead would discard the forward stack.
    func followHistory(_ direction: DirectorySwipeGesture.Direction) {
        var history = directoryHistory
        guard let destination = history.step(direction, from: currentDirectoryPath) else { return }
        visitDirectory(destination, history: history, historyDirection: direction)
    }

    private struct RemoteVisit {
        let path: String
        let item: String?
        let history: DirectoryNavigationHistory
        let interval: ChangeInterval?
        let onArrival: (() -> Void)?
    }

    private func visitDirectory(_ path: String, locating item: String? = nil, prepared: SwipeDestination? = nil,
                                history: DirectoryNavigationHistory, historyDirection: DirectorySwipeGesture.Direction? = nil,
                                interval: ChangeInterval? = nil,
                                onArrival: (() -> Void)? = nil) {
        directoryOpenFailed = false
        cancelDirectoryCheck()
        let open: () -> Void = { [weak self] in
            self?.commitVisit(path, locating: item, prepared: prepared, history: history, interval: interval, onArrival: onArrival)
        }
        if prepared == nil && (path != currentDirectoryPath || !query.isEmpty) {
            checkDirectoryOpen(path, historyDirection: historyDirection, proceed: open)
        } else {
            open()
        }
    }

    private func commitVisit(_ path: String, locating item: String?, prepared: SwipeDestination?,
                             history: DirectoryNavigationHistory, interval: ChangeInterval?, onArrival: (() -> Void)?) {
        let owner = mountedIndex(at: path)
        if (connectedID != nil || owner != nil), prepared == nil, path != currentDirectoryPath,
           windowVisible, query.isEmpty, hasDirectoryContents {
            // Keep the outgoing page visible until its replacement rows arrive.
            // Superseded requests never enter navigation history.
            let visit = RemoteVisit(path: path, item: item, history: history, interval: interval, onArrival: onArrival)
            pendingVisit = visit
            isLoading = true
            refreshPage(from: owner ?? self, requested: true, visit: visit)
            return
        }
        directoryHistory = history
        if let interval { viewPreferences.changeInterval = interval }
        showDirectory(path, locating: item, prepared: prepared)
        onArrival?()
    }

    private func commitDirectoryPath(_ path: String) {
        currentDirectoryPath = path
        var preferences = viewPreferences
        preferences.directoryPath = path == rootPath ? nil : path
        preferences.directoryHistory = directoryHistory
        viewPreferences = preferences
    }

    private func showDirectory(_ path: String, locating item: String? = nil, prepared: SwipeDestination? = nil) {
        let source = currentDirectoryPath
        let outgoing = source != path && query.isEmpty ? visibleDirectoryPresentation : nil
        if source != path {
            invalidateContentRequest()
            commitDirectoryPath(path)
            if let prepared {
                applyChangeMetrics(prepared.report)
                presentDirectory(path, prepared: prepared.content)
            } else {
                resetDirectoryChangeTracking()
                if query.isEmpty { presentDirectory(path) }
            }
        }
        query = ""
        if let outgoing { rememberDirectory(outgoing, at: source) }
        locatedPath = item
        refresh()
        updateChangeMetrics()
    }

    private var visibleDirectoryPresentation: DirectoryPresentation? {
        guard hasDirectoryContents else { return nil }
        return DirectoryPresentation(rows: results, totals: currentDirectoryTotals, uncoveredPaths: uncoveredPaths,
                                     changes: directoryChanges, interval: changeInterval,
                                     revision: presentedRevision, order: presentedOrder)
    }

    func directoryPresentation(for path: String) -> DirectoryPresentation? {
        if path == currentDirectoryPath, query.isEmpty { return visibleDirectoryPresentation }
        return directoryCache.first(where: { $0.path == path })?.content
    }

    private func presentDirectory(_ path: String, prepared: DirectoryPresentation? = nil) {
        let content = prepared ?? directoryCache.first(where: { $0.path == path })?.content
        presentedRevision = content?.revision
        presentedOrder = content?.order
        hasDirectoryContents = content != nil
        currentDirectoryTotals = content?.totals
        uncoveredPaths = content?.uncoveredPaths ?? []
        searchHighlights = [:]
        if let content, content.interval == changeInterval {
            publishIfChanged(content.changes, at: \.directoryChanges)
        }
        results = content?.rows ?? []
        isLoading = isMonitoring
    }

    private func invalidateContentRequest() {
        cancelDirectoryCheck()
        remoteDirectoryToken = nil
        mountedCursor = nil
        openingDirectory = nil
        pendingVisit = nil
        directoryOpenFailed = false
        queryGeneration &+= 1
        contentTask?.cancel()
        contentTask = nil
        remoteHistoryTask?.cancel()
        remoteHistoryTask = nil
        displayedPage = nil
        displayedRowOrder = nil
        requiredBrowseRevision = 0
    }

    private func rememberDirectory(_ content: DirectoryPresentation, at path: String) {
        directoryCache.removeAll { $0.path == path }
        // Keep nearby pages ready to display without retaining very large directory listings.
        guard content.rows.count <= 4096 else { return }
        directoryCache.append((path, content))
        if directoryCache.count > 4 { directoryCache.removeFirst() }
    }

    func sort(by field: DirectorySort) {
        guard field != .change || query.isEmpty else { return }
        let previous = tableSortField
        let reverse = !tableAscending
        if query.isEmpty, let temporary = magnitudeAscending {
            if field == .change {
                magnitudeAscending = !temporary
                updateChangeOrder()
                return
            }
            magnitudeAscending = nil
        }
        var preferences = viewPreferences
        preferences.ascending = previous == field ? reverse : field == .name
        preferences.sortField = field
        viewPreferences = preferences
        updateChangeOrder()
        if field == .change, previous == .change { return }
        refresh()
    }

    private func updateChangeOrder() {
        changeOrderedResults = tableSortField == .change && query.isEmpty
            ? changeOrder(of: results, changes: directoryChanges) : nil
    }

    func tableRows(for presentation: DirectoryPresentation) -> [SearchResult] {
        guard tableSortField == .change, presentation.interval == changeInterval else { return presentation.rows }
        return changeOrder(of: presentation.rows, changes: presentation.changes) ?? presentation.rows
    }

    func orderedRows(_ rows: [SearchResult], changes: [String: Int64]) -> [SearchResult] {
        let sorted = directoryOrder.sortedPage(rows)
        guard tableSortField == .change else { return sorted }
        return changeOrder(of: sorted, changes: changes) ?? sorted
    }

    private func changeOrder(of rows: [SearchResult], changes: [String: Int64]) -> [SearchResult]? {
        guard !changes.isEmpty else { return nil }
        var changed: [(offset: Int, delta: Int64)] = []
        var unchanged: [SearchResult] = []
        for (offset, row) in rows.enumerated() {
            let delta = changes[row.id] ?? 0
            if delta == 0 { unchanged.append(row) }
            else { changed.append((offset, delta)) }
        }
        guard !changed.isEmpty else { return nil }
        if let magnitudeAscending {
            changed.sort { lhs, rhs in
                let a = lhs.delta.magnitude, b = rhs.delta.magnitude
                if a == b { return lhs.offset < rhs.offset }
                return magnitudeAscending ? a < b : a > b
            }
            let ranked = changed.map { rows[$0.offset] }
            return magnitudeAscending ? unchanged + ranked : ranked + unchanged
        }
        changed.sort { lhs, rhs in
            if lhs.delta == rhs.delta { return lhs.offset < rhs.offset }
            return ascending ? lhs.delta < rhs.delta : lhs.delta > rhs.delta
        }
        let split = changed.firstIndex { ascending ? $0.delta > 0 : $0.delta < 0 } ?? changed.endIndex
        var ordered = changed[..<split].map { rows[$0.offset] }
        ordered.append(contentsOf: unchanged)
        ordered.append(contentsOf: changed[split...].map { rows[$0.offset] })
        return ordered
    }

    func relativePath(_ path: String) -> String {
        let prefix = rootPath == "/" ? "/" : rootPath + "/"
        return path.hasPrefix(prefix) ? String(path.dropFirst(prefix.count)) : path
    }

    func goToParent() {
        guard query.isEmpty, currentDirectoryPath != rootPath,
              let parent = PathRules.parent(of: currentDirectoryPath),
              PathRules.contains(parent, under: rootPath) else { return }
        openDirectory(parent)
    }

    func calibrateCurrentDirectory() {
        (mountedIndex(at: currentDirectoryPath) ?? self).calibrate(scope: .directory(currentDirectoryPath))
    }

    func calibrate() {
        calibrate(scope: .full)
    }

    private func calibrate(scope: CalibrationScope, automatic: Bool = false) {
        if let id = connectedID {
            guard canCalibrate else { return }
            let target: String?
            switch scope { case .full: target = nil; case .directory(let path): target = path }
            remoteCommand(.init(op: .calibrate, id: id, directory: target))
            return
        }
        guard let maintenance, canCalibrate else { return }
        let generation = generation
        switch scope {
        case .full:
            statusMessage = "正在完整校准"
        case let .directory(path):
            statusMessage = "正在刷新 \(PathRules.name(of: path))"
        }
        isCalibrating = true
        Task {
            let result = await maintenance.calibrate(scope, automatic: automatic)
            guard self.generation == generation else { return }
            isCalibrating = false
            if let result { finishCalibrate(result) }
        }
    }

    private func activeStatusMessage(for status: MonitoringStatus) -> String.LocalizationValue {
        let isIdle = status.eventQueueCaughtUp && status.backlogMinutes == nil && !status.isRebuilding && status.recoveryRetryDelay == nil
        return isCalibrating && isIdle ? "监控中 · 正在校准" : Self.monitoringStatusMessage(for: status)
    }

    private func finishCalibrate(_ result: CalibrationResult) {
        let status = result.status
        lastCalibrationDate = status.lastCalibrationDate
        lastCalibrationDurationMilliseconds = status.lastRebuildDurationMilliseconds
        lastCalibrationDirectoryCount = status.lastRebuildDirectoryCount
        lastCalibrationDirectoriesPerSecond = status.lastRebuildDurationMilliseconds > 0
            ? Double(status.lastRebuildDirectoryCount) * 1000 / status.lastRebuildDurationMilliseconds
            : 0
        publishCalibrationSchedule()
        statusMessage = !result.installed ? "校准失败" : result.calibration == nil ? "校准未覆盖全部路径" : "校准完成"
        errorText = result.error.map(InterfaceLanguage.message(for:)) ?? Self.monitoringErrorText(for: status)
        refresh()
    }

    private func publishCalibrationSchedule() {
        publishIfChanged(maintenance?.journal.lastLocalCalibrationDate, at: \.lastLocalCalibrationDate)
        publishIfChanged(maintenance?.journal.nextFullCalibrationDate, at: \.nextFullCalibrationDate)
    }

    private func finishStart(status: MonitoringStatus, calibrationBaseline: Int64?) {
        cachedMonitoringStatus = (status, ProcessInfo.processInfo.systemUptime)
        phase = .running
        viewPreferences.stoppedAt = nil
        publishCoverageStatus(status)
        let message = Self.monitoringStatusMessage(for: status)
        if isPresentingPreviousIndex { replacementStatusMessage = message }
        else { statusMessage = message }
        maintenance?.restoreBaseline(status: status, allocated: calibrationBaseline, now: Date())
        publishCalibrationSchedule()
        if persistsPreferences {
            UserDefaults.standard.set(true, forKey: "restoreMonitoring")
        }
        scheduleRefresh()
        refresh()
    }

    private func failStart(controller: IndexController?, generation: UInt64, error: Error) {
        guard self.generation == generation, self.controller === controller else { return }
        isPresentingPreviousIndex = false
        phase = .idle
        isLoading = false
        maintenance = nil
        self.controller = nil
        nextFullCalibrationDate = nil
        retryTime = DatasetOwner.retryDelay(after: error).map { Date().addingTimeInterval($0) }
        if case MonitoringError.ejectRequested = error {
            statusMessage = availability.statusMessage ?? "监控位置不可用"
        } else {
            statusMessage = "启动失败"
            errorText = InterfaceLanguage.message(for: error)
        }
        if viewPreferences.stoppedAt != nil { loadSavedResults() }
    }

    private func finishStop(generation: UInt64, status: MonitoringStatus?, keepingResults: Bool) {
        guard self.generation == generation else { return }
        cachedMonitoringStatus = status.map { ($0, ProcessInfo.processInfo.systemUptime) }
        stoppingTask = nil
        phase = .idle
        statusMessage = availability.statusMessage ?? "已停止"
        lastCalibrationDate = status?.lastCalibrationDate
        nextFullCalibrationDate = nil
        errorText = availability == .connected ? status.flatMap(Self.monitoringErrorText) : nil
        if keepingResults {
            if controller != nil { refresh() }
            else { loadSavedResults() }
        }
    }

    private func applyContent(_ snapshot: ContentSnapshot, order: DirectoryRowOrder, controller: IndexController?, generation: UInt64,
                              queryGeneration: UInt64, mounted: Bool = false) {
        guard self.generation == generation,
              self.queryGeneration == queryGeneration,
              snapshot.directoryPath == currentDirectoryPath,
              self.controller === controller else { return }
        let publishStarted = ProcessInfo.processInfo.systemUptime
        contentTask = nil
        if !mounted {
            lastRevision = snapshot.revision
            publishIfChanged(snapshot.recordsCount, at: \.recordsCount)
            publishIfChanged(snapshot.rootTotals, at: \.totals)
            publishIfChanged(snapshot.calibrationDate, at: \.lastCalibrationDate)
            finishIndexReplacement()
            if !isPresentingPreviousIndex { updateChangeMetrics() }
        }
        if !windowVisible {
            publishIfChanged(false, at: \.isLoading)
            return
        }
        if query.isEmpty { publishIfChanged(true, at: \.hasDirectoryContents) }
        publishIfChanged(snapshot.coveragePaths, at: \.uncoveredPaths)
        publishIfChanged(snapshot.currentTotals, at: \.currentDirectoryTotals)
        displayedPage = snapshot.strictRowOrder == nil ? nil : snapshot.directoryPage
        displayedRowOrder = snapshot.strictRowOrder
        presentedRevision = snapshot.revision
        presentedOrder = order
        publishIfChanged(snapshot.searchHighlights, at: \.searchHighlights)
        publishIfChanged(snapshot.results, at: \.results)
        lastQueryDurationMilliseconds = snapshot.readDurationMilliseconds
        let published = ProcessInfo.processInfo.systemUptime
        let queryMilliseconds = (published - snapshot.requestUptime) * 1000
        queryTiming.send(queryMilliseconds)
        publishIfChanged(false, at: \.isLoading)
        if let diagnostics {
            var event = DiagnosticsEvent(category: "ui_content")
            event.records = snapshot.recordsCount
            event.revision = snapshot.revision
            event.durationMilliseconds = queryMilliseconds
            event.queueWaitMilliseconds = snapshot.queueWaitMilliseconds
            event.details = ["uptime": String(published),
                             "search": String(!query.isEmpty), "results": String(results.count),
                             "readMilliseconds": String(snapshot.readDurationMilliseconds),
                             "publishMilliseconds": String((published - publishStarted) * 1000)]
            if let changes = snapshot.changedPaths { event.details["changedDirectoryRows"] = String(changes.count) }
            if let scanned = snapshot.scannedSearchIndex { event.details["fullSearch"] = String(scanned) }
            diagnostics.record(event, preserve: queryMilliseconds >= 500)
        }
        if !mounted && query.isEmpty && snapshot.revision < requiredBrowseRevision {
            refreshContent(userInitiated: false)
        }
    }

    private func finishIndexReplacement() {
        guard isPresentingPreviousIndex, startupTask == nil else { return }
        isPresentingPreviousIndex = false
        if let replacementStatusMessage { statusMessage = replacementStatusMessage }
        replacementStatusMessage = nil
    }

    private func publishIfChanged<Value: Equatable>(_ value: Value, at keyPath: ReferenceWritableKeyPath<IndexViewModel, Value>) {
        guard self[keyPath: keyPath] != value else { return }
        self[keyPath: keyPath] = value
    }

    func historyReport(at directory: String, interval: ChangeInterval? = nil, now: Date = Date()) -> ActivityReport? {
        guard PathRules.contains(directory, under: rootPath) else { return nil }
        if connectedID != nil || mountedIndex(at: directory) != nil { return directory == currentDirectoryPath ? remoteHistory : nil }
        return activity?.report(directory: directory, interval: (interval ?? changeInterval).seconds, now: stoppedAt ?? now,
                                byPath: changesByPath, root: rootPath)
    }

    func trendHistoryStart(now: Date) -> Date? {
        activity?.trendHistoryStart(now: stoppedAt ?? now) ?? remoteEarliest
    }

    func indexedDirectoryTotals(at path: String) async -> DirectoryTotals? {
        let controller = controller
        let owner = mountedIndex(at: path)
        let source = queries(at: path)
        guard var totals = try? await mergedPages.slots.window(.seconds(5)).one(owner?.diskReadKey ?? diskReadKey, {
            await source.directoryTotals(at: path)
        }) else { return nil }
        if includesOtherDisks {
            for (mount, source) in browseMounts where mount != path && PathRules.contains(mount, under: path) {
                if source.recordsCount > 0 && !source.isScanningFirstIndex { totals = totals + source.totals }
            }
        }
        return self.controller === controller && owner === mountedIndex(at: path) ? totals : nil
    }

    func activityPaths(_ paths: [String], includeHistory: Bool) async -> [String: ActivityPathStatus] {
        let interval = changeInterval.seconds, identity = trendIdentity
        let groups = Dictionary(grouping: paths) { (mountedIndex(at: $0) ?? self).diskReadKey }
        let requests = groups.map { (key: $0.key, paths: $0.value, source: queries(at: $0.value[0])) }
        let owners = requests.map { mountedIndex(at: $0.paths[0]) }
        let replies = try? await mergedPages.slots.window(.seconds(5)).read(requests, key: { $0.key },
            missing: { [String: ActivityPathStatus]() }) { group in
                await group.source.activityPaths(group.paths, includeHistory: includeHistory, interval: interval)
            }
        guard identity == trendIdentity, let replies else { return [:] }
        var result = [String: ActivityPathStatus]()
        for (index, states) in replies.enumerated() {
            for (path, state) in states where mountedIndex(at: path) === owners[index] { result[path] = state }
        }
        return result
    }

    func updateChangeMetrics() {
        guard let activity, changeMetricsTask == nil, browsingMount == nil else { return }
        let referenceDate = stoppedAt
        let directory = currentDirectoryPath
        let interval = changeInterval, byPath = changesByPath
        let visible = windowVisible
        let historyGeneration = historyGeneration
        let now = referenceDate ?? Date(), root = rootPath
        let job = Task.detached(priority: visible ? .userInitiated : .utility) { () -> ActivityReport? in
            guard let permit = try? await WorkBudget.shared.acquire(.page) else { return nil }
            defer { withExtendedLifetime(permit) {} }
            return activity.report(directory: directory, interval: interval.seconds, summaryOnly: !visible, now: now, byPath: byPath, root: root)
        }
        changeMetricsTask = Task { [weak self] in
            let report = await withTaskCancellationHandler { await job.value } onCancel: { job.cancel() }
            guard let self else { return }
            self.changeMetricsTask = nil
            guard let report, !Task.isCancelled else { return }
            guard self.activity === activity, self.currentDirectoryPath == directory, self.browsingMount == nil,
                  self.stoppedAt == referenceDate, self.changeInterval == interval, self.changesByPath == byPath, self.windowVisible == visible,
                  self.historyGeneration == historyGeneration else {
                self.updateChangeMetrics()
                return
            }
            self.lastReportDate = now
            self.applyChangeMetrics(report)
        }
    }

    private func applyChangeMetrics(_ report: ActivityReport) {
        if browsingMount == nil {
            publishIfChanged(report.rootSession, at: \.sessionChangeBytes)
            publishIfChanged(report.rootRate, at: \.changeRatePerSecond)
            publishIfChanged(report.rateWindowStart, at: \.rootRateWindowStart)
        }
        guard windowVisible else { return }
        publishIfChanged(true, at: \.hasDirectoryReport)
        publishIfChanged(report.directoryRate, at: \.directoryRatePerSecond)
        publishIfChanged(report.net, at: \.intervalChangeBytes)
        publishIfChanged(report.children, at: \.directoryChanges)
        publishIfChanged(report.correction, at: \.activityCorrection)
        publishIfChanged(report.limited, at: \.activityLimited)
        publishIfChanged(report.sources, at: \.activitySources)
        publishIfChanged(report.byPath == true, at: \.activityByPath)
        publishIfChanged(report.incompleteCoverage, at: \.pastCoverageIncomplete)
        publishIfChanged(report.gap, at: \.activityGap)
        publishIfChanged(report.replayed == true, at: \.activityReplayed)
        publishIfChanged(report.resolution, at: \.activityResolution)
        publishIfChanged(report.trend, at: \.directoryTrend)
        publishIfChanged(report.complete, at: \.hasFullChangeHistory)
    }

    var allocationProbeController: IndexController? {
        guard isMonitoring, startupTask == nil, !isStopping else { return nil }
        return controller
    }

    private func resetDirectoryChangeTracking() {
        hasDirectoryReport = false
        directoryRatePerSecond = 0
        intervalChangeBytes = 0
        directoryChanges = [:]
        directoryTrend = nil
        hasFullChangeHistory = false
        activitySources = [:]
        pastCoverageIncomplete = false
        activityCorrection = 0
        activityLimited = false
        activityGap = false
        activityReplayed = false
        activityResolution = 1
    }

    private func resetChangeTracking() {
        rootRateWindowStart = nil
        resetDirectoryChangeTracking()
        hasDirectoryContents = false
        locatedPath = nil
        sessionChangeBytes = 0
        changeRatePerSecond = 0
        availableCapacity = 0
        totalCapacity = 0
        issueCount = 0
        permissionIssueCount = 0
        coverageRevision = 0
        hasIncompleteSubtrees = false
        indexHealth = IndexHealth()
        uncoveredPaths = []
    }

    func clearChangeHistory() {
        if let id = connectedID { remoteCommand(.init(op: .clear, id: id)); return }
        historyGeneration &+= 1
        let current = historyURL ?? snapshotURLOverride.map(ChangeHistoryStore.activityURL(for:))
        let legacy = legacyHistoryURL ?? snapshotURLOverride.map(ChangeHistoryStore.legacyURL(for:))
        queryCache = DirectoryQueryCache()
        let now = Date()
        // Fence outstanding saves first. No I/O or index-queue wait on the
        // main actor, and any newly captured archive follows the deletion.
        if let maintenance {
            maintenance.clearHistory(now: now)
        } else {
            if let current { historyWriter.clear(current, starting: now, legacy: legacy) }
            activity?.clear(now: now)
        }
        updateChangeMetrics()
    }

    func updateVolumeCapacity() {
        // Another disk, or the startup disk, can be at the path.
        guard availability == .connected else { return }
        if let volumeUUID {
            // A menu refresh must not stat the path, including a missing
            // mount now backed by the startup disk.
            let sample = capacityHistory?.reports[.hour]?.latest
            let disk = PassiveMounts.lastKnown.first {
                $0.volumeUUID == volumeUUID && PathRules.contains(rootPath, under: $0.path)
            }
            guard let free = sample?.available ?? disk?.space?.available,
                  let total = sample?.capacity ?? disk?.space?.capacity else { return }
            publishIfChanged(free, at: \.availableCapacity)
            publishIfChanged(total, at: \.totalCapacity)
            return
        }
        guard let attributes = try? FileManager.default.attributesOfFileSystem(forPath: rootPath) else { return }
        let available = (attributes[FileAttributeKey(rawValue: "NSFileSystemFreeSize")] as? NSNumber)?.int64Value ?? 0
        let total = (attributes[FileAttributeKey(rawValue: "NSFileSystemSize")] as? NSNumber)?.int64Value ?? 0
        publishIfChanged(available, at: \.availableCapacity)
        publishIfChanged(total, at: \.totalCapacity)
    }

    private func poll() {
        updateSummary()
        if contentTask == nil, let waiting = pendingVisit, windowVisible, connectedID == nil,
           let owner = mountedIndex(at: waiting.path) {
            refreshPage(from: owner, requested: true, visit: waiting)
        }
        if let owner = browsingMount {
            refreshLocationSummary()
            if windowVisible && contentTask == nil { refreshPage(from: owner, requested: false) }
        } else if connectedID != nil {
            if contentTask == nil { refreshPage(from: self, requested: false) }
        }
        guard let controller, !isStopping else { return }
        if windowVisible, !isStarting, !isCalibrating, !isPresentingPreviousIndex,
           let sampled = cachedMonitoringStatus?.sampledUptime,
           ProcessInfo.processInfo.systemUptime - sampled > 5 {
            publishIfChanged("正在等待监控状态", at: \.statusMessage)
        }
        guard pollingGeneration != generation else { return }
        let generation = generation
        pollingGeneration = generation
        let now = Date()
        let includeStatus = now.timeIntervalSince(lastStatusPoll) >= 0.9
        if includeStatus { lastStatusPoll = now }
        let activity = activity
        Task.detached(priority: .utility) {
            let state = controller.presentationState(includeStatus: includeStatus)
            let sampledUptime = ProcessInfo.processInfo.systemUptime
            await self.applyPoll(revision: state.revision, historyRevision: activity?.persistenceRevision ?? 0,
                                 status: state.status, sampledUptime: sampledUptime,
                                 controller: controller, generation: generation)
        }
    }

    func publishCoverageStatus(_ status: MonitoringStatus) {
        publishIfChanged(IndexHealth(status), at: \.indexHealth)
        publishIfChanged(status.totalIssueCount, at: \.issueCount)
        publishIfChanged((status.issueCounts[EPERM] ?? 0) + (status.issueCounts[EACCES] ?? 0), at: \.permissionIssueCount)
        publishIfChanged(status.hasIncompleteSubtrees, at: \.hasIncompleteSubtrees)
        publishIfChanged(status.coverageRevision, at: \.coverageRevision)
    }

    private func applyPoll(revision: UInt64, historyRevision: UInt64, status: MonitoringStatus?, sampledUptime: TimeInterval,
                           controller: IndexController, generation: UInt64) {
        guard self.generation == generation, self.controller === controller else { return }
        pollingGeneration = nil
        if lastRevision != revision, contentTask == nil, browsingMount == nil { refreshContent(userInitiated: false) }
        guard let status else { return }
        cachedMonitoringStatus = (status, sampledUptime)
        // Retry binding the current path if its vnode was moved or replaced.
        if windowVisible && query.isEmpty { updateBrowsedDirectory() }
        if let diagnostics, lastRecordedCatchUp != status.eventQueueCaughtUp {
            lastRecordedCatchUp = status.eventQueueCaughtUp
            var event = DiagnosticsEvent(category: "ui_catchup")
            event.issueCount = status.totalIssueCount
            event.details = ["caughtUp": String(status.eventQueueCaughtUp), "incomplete": String(status.hasIncompleteSubtrees),
                             "uptime": String(ProcessInfo.processInfo.systemUptime)]
            diagnostics.record(event)
        }
        if windowVisible, capacityHistory?.reports[changeInterval]?.latest.capacity == nil {
            updateVolumeCapacity()
        }
        updateChangeMetrics()
        let now = Date()
        if startupTask == nil { maintenance?.saveHistoryIfDue(revision: historyRevision, now: now) }
        maintenance?.observe(status)
        if !isPresentingPreviousIndex { publishIfChanged(activeStatusMessage(for: status), at: \.statusMessage) }
        publishIfChanged(status.lastCalibrationDate, at: \.lastCalibrationDate)
        publishCoverageStatus(status)
        publishIfChanged(Self.monitoringErrorText(for: status), at: \.errorText)
        // Use the root totals already published for this revision.
        if canCalibrate, contentTask == nil || browsingMount != nil, lastRevision == revision {
            calibrateIfDue(status: status, allocated: totals.allocatedSize, now: now)
        }
    }

    private func calibrateIfDue(status: MonitoringStatus, allocated: Int64, now: Date) {
        guard let maintenance else { return }
        let generation = generation
        Task {
            let scope = await maintenance.dueCalibration(status: status, allocated: allocated, now: now)
            guard self.generation == generation else { return }
            publishCalibrationSchedule()
            if let scope { calibrate(scope: scope, automatic: true) }
        }
    }

    private func scheduleRefresh() {
        refreshTimer?.invalidate()
        let hidden = !windowVisible
        let interval: TimeInterval
        if hidden {
            interval = MaintenancePower.current.conserve ? 30 : 15
        } else {
            interval = query.isEmpty ? 1 : 0.2
        }
        let timer = Timer(timeInterval: interval, repeats: true) { [weak self] _ in
            Task { @MainActor in
                self?.poll()
            }
        }
        if hidden { timer.tolerance = 2 }
        RunLoop.main.add(timer, forMode: .common)
        refreshTimer = timer
    }

    static func snapshotURL(for root: String) -> URL {
        let directory = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("SpaceHelper", isDirectory: true)
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let name = Data(root.utf8).base64EncodedString().replacingOccurrences(of: "/", with: "_")
        return directory.appendingPathComponent("\(name).shidx")
    }

    static func historyURL(for root: String) -> URL {
        snapshotURL(for: root).deletingPathExtension().appendingPathExtension("history.json")
    }
}

extension SearchResult {

    var displayLogicalSize: Int64 {
        metadata.kind == .directory ? totals?.logicalSize ?? 0 : Int64(clamping: metadata.logicalSize)
    }

    var displayAllocatedSize: Int64 {
        metadata.kind == .directory ? totals?.allocatedSize ?? 0 : Int64(clamping: metadata.allocatedSize)
    }

    var displayFileCount: Int64 {
        metadata.kind == .directory ? totals?.fileCount ?? 0 : metadata.kind == .file ? 1 : 0
    }

    var displayUniqueAllocatedSize: Int64 {
        if metadata.kind == .directory { return totals?.uniqueAllocatedSize ?? 0 }
        return DirectoryTotals.file(metadata).uniqueAllocatedSize
    }

    var displayFreeableSize: Int64 {
        if metadata.kind == .directory { return totals?.freeableSize ?? 0 }
        return DirectoryTotals.file(metadata).freeableSize
    }
}

// MARK: - Signed daily monitor client and read-only service queries

extension IndexViewModel {
    func reconcileCapacity(_ minute: CapacityMinute) async -> DiagnosticsEvent? {
        guard rootPath == "/", isMonitoring, !isStopping, diagnostics != nil, let activity, let controller else { return nil }
        let progress = await controller.minuteProgress()
        guard self.controller === controller, self.activity === activity, isMonitoring, !isStopping else { return nil }
        return minute.event(activity: activity, progress: progress)
    }

    func restrictedCounts(in language: InterfaceLanguage) -> String {
        language.text("受限 \(permissionIssueCount) · 已补充 \(restrictedSizes.count)")
    }

    func restrictedSummary(in language: InterfaceLanguage) -> String {
        let bytes = restrictedSizes.values.reduce(Int64(0)) { $0 + $1.bytes }
        let partial = restrictedSizes.values.filter { $0.partialGeneration != nil }.count
        if partial > 0 {
            return language.text("已补充 \(restrictedSizes.count) 项 · ≥\(language.bytes(bytes)) · 部分计入 \(partial) 项")
        }
        return language.text("已补充 \(restrictedSizes.count) 项 · \(language.bytes(bytes))")
    }

    /// Answers for a location that shares this index.
    func answer(_ request: DailyRequest, for folder: String) async throws -> DailyResponse {
        var response = DailyResponse(session: sessionID, root: folder)
        response.granted = true
        if isStarting {
            response.warming = true
            guard isPresentingPreviousIndex, !isScanningFirstIndex,
                  [.page, .directoryCount, .paths, .activity, .chart].contains(request.op) else { return response }
        }
        var queries = localQueries
        queries.rootPath = folder
        return try await queries.answer(request, response: response, diagnostics: diagnostics, maintenance: maintenance,
            calibrate: { calibrate(scope: $0.map(CalibrationScope.directory) ?? .full) }, clear: clearChangeHistory)
    }

    func historyForBrowser(directory: String) async -> ActivityReport? {
        let owner = mountedIndex(at: directory)
        let source = queries(at: directory), interval = changeInterval.seconds
        let report = try? await mergedPages.slots.window(.seconds(5)).one(owner?.diskReadKey ?? diskReadKey) {
            await source.activityReport(directory: directory, interval: interval)
        }
        return owner === mountedIndex(at: directory) ? report : nil
    }

    private func remoteCommand(_ request: DailyRequest) {
        let token = generation
        Task {
            do {
                _ = try await send(request)
                if generation == token { refresh() }
            } catch {
                if generation == token { errorText = InterfaceLanguage.message(for: error) }
            }
        }
    }

    private nonisolated static func sortedPage(_ request: DailyRequest, order: DirectoryRowOrder, previous: [SearchResult],
                                               send: @Sendable (DailyRequest) async throws -> DailyResponse)
        async throws -> (DailyResponse, Double, Double) {
        let clock = ProcessInfo.processInfo
        let started = clock.systemUptime
        var page = try await send(request)
        let received = clock.systemUptime
        try Task.checkCancellation()
        if let paths = page.changedPaths {
            guard request.directoryToken != nil, request.knownSession == page.session,
                  request.search.isEmpty, let edits = page.rows, page.directoryToken != nil,
                  edits.allSatisfy({ paths.contains($0.id) }) else { throw ServiceFailure.invalid }
            var rows = previous.filter { !paths.contains($0.id) }
            rows.append(contentsOf: edits)
            page.rows = rows
        }
        if request.search.isEmpty {
            if var rows = page.rows {
                page.rows = nil
                order.sortPage(&rows)
                page.rows = rows
            }
        } else {
            page.rows?.sort(using: order.comparators)
        }
        return (page, (received - started) * 1000, (clock.systemUptime - received) * 1000)
    }

    private func requestRemoteHistory(id: UUID, path: String, interval: ChangeInterval, session: UUID?) {
        remoteHistoryTask?.cancel()
        let token = generation, byPath = changesByPath
        remoteHistoryTask = Task { [weak self] in
            let reply = try? await self?.send(.init(op: .activity, id: id, directory: path, interval: interval.seconds,
                                                changesByPath: byPath))
            guard let self, !Task.isCancelled else { return }
            remoteHistoryTask = nil
            guard generation == token, connectedID == id, windowVisible, currentDirectoryPath == path,
                  changeInterval == interval, changesByPath == byPath, remoteSession == session, reply?.session == session,
                  reply?.root == rootPath, let history = reply?.history else { return }
            remoteHistory = history
            lastReportDate = Date()
            applyChangeMetrics(history)
        }
    }

    /// Both the background service and an in-process monitor already implement
    /// this read protocol. A browser never opens a second copy of the dataset.
    private var pageSender: @Sendable (DailyRequest) async throws -> DailyResponse {
        if connectedID != nil { return send }
        let root = rootPath
        return { [weak self] request in
            guard let self else { throw ServiceFailure.busy }
            if await !self.isMonitoring { await self.prepareSavedReader() }
            return try await self.answer(request, for: root)
        }
    }

    /// Keep the enclosing monitor's own totals, rate and status up to date at
    /// the hidden-window cadence. Its rows must not replace the mounted page.
    private func refreshLocationSummary() {
        guard isMonitoring, !isStopping, locationSummaryTask == nil,
              Date().timeIntervalSince(lastLocationSummary) >= 5 else { return }
        lastLocationSummary = Date()
        let request = DailyRequest(op: .page, id: connectedID ?? sessionID, directory: rootPath,
                                   visible: false, interval: changeInterval.seconds, changesByPath: changesByPath)
        let token = generation
        locationSummaryTask = Task { [weak self, pageSender] in
            let page = try? await pageSender(request)
            guard let self, !Task.isCancelled, generation == token else { return }
            locationSummaryTask = nil
            guard browsingMount != nil, let page, page.root == rootPath,
                  let status = page.status, let revision = page.revision else { return }
            if connectedID != nil { applyRemoteStatus(page, status: status) }
            lastRevision = revision
            publishIfChanged(page.records, at: \.recordsCount)
            publishIfChanged(page.rootTotals ?? .zero, at: \.totals)
            if let history = page.history {
                publishIfChanged(history.rootSession, at: \.sessionChangeBytes)
                publishIfChanged(history.rootRate, at: \.changeRatePerSecond)
                publishIfChanged(history.rateWindowStart, at: \.rootRateWindowStart)
            }
            finishIndexReplacement()
        }
    }

    private func applyRemoteStatus(_ page: DailyResponse, status: MonitoringStatus) {
        if remoteSession != page.session {
            directoryCache.removeAll()
        } else if restrictedSizes != (page.supplements ?? [:]) {
            let next = page.supplements ?? [:]
            let changed = Set(restrictedSizes.keys).union(next.keys).filter { self.restrictedSizes[$0] != next[$0] }
            directoryCache.removeAll { cached in
                changed.contains { PathRules.contains($0.path, under: cached.path) ||
                    PathRules.contains(cached.path, under: $0.path) }
            }
        }
        publishIfChanged(page.supplements ?? [:], at: \.restrictedSizes)
        publishIfChanged(page.restrictedCandidates ?? [], at: \.restrictedCandidatesForDisplay)
        publishIfChanged(page.restrictedFailures ?? [:], at: \.restrictedFailures)
        remoteSession = page.session
        remoteEarliest = page.earliest
        DailyConnection.pid = page.process
        isShowingSavedIndex = page.warming
        publishIfChanged(page.historyPending == true, at: \.isRestoringHistory)
        if isStarting && !page.warming { phase = .running }
        isCalibrating = page.isCalibrating ?? status.isRebuilding
        viewPreferences.stoppedAt = nil
        cachedMonitoringStatus = (status, ProcessInfo.processInfo.systemUptime)
        if page.warming {
            statusMessage = status.isRebuilding ? "正在重新扫描 · 显示上次索引" : "正在更新索引 · 显示已保存的数据"
        } else {
            publishCoverageStatus(status)
            statusMessage = activeStatusMessage(for: status)
            nextFullCalibrationDate = page.nextCalibration
            lastLocalCalibrationDate = page.lastLocalCalibration
        }
        errorText = Self.monitoringErrorText(for: status)
        lastCalibrationDate = status.lastCalibrationDate
        lastCalibrationDurationMilliseconds = status.lastRebuildDurationMilliseconds
        lastCalibrationDirectoryCount = status.lastRebuildDirectoryCount
        if lastCalibrationDurationMilliseconds > 0 {
            lastCalibrationDirectoriesPerSecond = Double(lastCalibrationDirectoryCount) * 1000 / lastCalibrationDurationMilliseconds
        }
    }

    private func refreshPage(from owner: IndexViewModel, requested: Bool, visit: RemoteVisit? = nil) {
        guard !isStopping else { return }
        let started = ProcessInfo.processInfo.systemUptime
        let token = generation
        let order = directoryOrder
        let path = visit?.path ?? currentDirectoryPath
        let mounted = owner !== self
        let root = owner.rootPath
        let id = owner.connectedID ?? owner.sessionID
        let send = owner.pageSender
        let visibleRoot = rootPath
        let window = windowVisible
        let base = !requested && window && query.isEmpty && hasDirectoryContents ? remoteDirectoryToken : nil
        let previous = base == nil ? [] : results
        let interval = visit?.interval ?? changeInterval
        if requested {
            remoteHistoryTask?.cancel()
            remoteHistoryTask = nil
        }
        let searchRoot = !query.isEmpty && searchScope == .location && mountedIndex(at: path) != nil
        let request = DailyRequest(op: .page, id: id, directory: searchRoot ? root : path, search: query, fuzzy: fuzzySearch,
                                   scoped: searchScope == .directory, visible: window, interval: interval.seconds, changesByPath: changesByPath,
                                   omitPageHistory: !mounted && (visit != nil || remoteHistoryTask != nil),
                                   knownRevision: requested ? nil : mounted ? mountedCursor?.revision : lastRevision,
                                   knownSession: mounted ? mountedCursor?.session : remoteSession,
                                   knownSupplements: owner.restrictedSizes, directoryToken: base,
                                   queryID: diagnostics == nil ? nil : UUID())
        queryGeneration &+= 1
        let serial = queryGeneration
        contentTask?.cancel()
        if !query.isEmpty { pendingVisit = nil }
        openingDirectory = (visit ?? pendingVisit)?.path
        if requested && window && pendingVisit == nil { isLoading = true }
        let readKey = owner.diskReadKey, slots = mergedPages.slots
        contentTask = Task { [weak self, weak owner, send] in
            do {
                let (page, ipcMilliseconds, sortMilliseconds) = try await slots.window(.seconds(5)).one(readKey) {
                    try await Self.sortedPage(request, order: order, previous: previous, send: send)
                }
                guard let self, !Task.isCancelled, generation == token, queryGeneration == serial else { return }
                guard let owner, (pageMount(at: path) ?? self) === owner, owner.rootPath == root else {
                    invalidateContentRequest()
                    isLoading = false
                    return
                }
                if let diagnostics, ipcMilliseconds + sortMilliseconds >= 250 {
                    var event = DiagnosticsEvent(category: "daily_page")
                    event.durationMilliseconds = ipcMilliseconds + sortMilliseconds
                    event.records = page.rows?.count
                    event.details = ["ipcMilliseconds": String(ipcMilliseconds), "sortMilliseconds": String(sortMilliseconds),
                                     "navigation": String(visit != nil)]
                    if let id = request.queryID { event.details["queryID"] = id.uuidString }
                    diagnostics.record(event, preserve: true)
                }
                contentTask = nil
                if let visit {
                    pendingVisit = page.warming && page.directoryTotals == nil ? visit : nil
                }
                openingDirectory = pendingVisit?.path
                if visit != nil, pendingVisit != nil {
                    isLoading = false
                    return
                }
                // The shown folder comes first, so it keeps up while the other one waits.
                defer {
                    if visit == nil, contentTask == nil, windowVisible, let waiting = pendingVisit {
                        refreshPage(from: mountedIndex(at: waiting.path) ?? self, requested: true, visit: waiting)
                    }
                }
                if page.warming && page.revision == nil {
                    isLoading = false
                    if !mounted { statusMessage = "正在初始化索引" }
                    return
                }
                guard page.root == root, let status = page.status, let revision = page.revision else {
                    throw DailyFailure(message: "后台监控位置不匹配")
                }
                if let visit {
                    guard page.rows != nil, page.directoryTotals != nil else {
                        directoryOpenFailed = true
                        isLoading = false
                        return
                    }
                    if let outgoing = visibleDirectoryPresentation { rememberDirectory(outgoing, at: currentDirectoryPath) }
                    directoryHistory = visit.history
                    if let interval = visit.interval { viewPreferences.changeInterval = interval }
                    remoteHistory = nil
                    resetDirectoryChangeTracking()
                    commitDirectoryPath(visit.path)
                    updateBrowsedDirectory()
                    locatedPath = visit.item
                }
                if mounted {
                    if let prior = mountedCursor, prior.session != page.session {
                        directoryCache.removeAll { PathRules.contains($0.path, under: root) }
                    }
                    mountedCursor = (page.session, revision)
                } else {
                    mountedCursor = nil
                    applyRemoteStatus(page, status: status)
                }
                if let history = page.history {
                    remoteHistory = history
                    lastReportDate = Date()
                    applyChangeMetrics(history)
                }
                if window && request.search.isEmpty && !page.warming && page.directoryTotals == nil && path != root && status.eventQueueCaughtUp {
                    showDirectory(root)
                    return
                }
                guard let sorted = page.rows else {
                    if !mounted {
                        publishIfChanged(page.records, at: \.recordsCount)
                        publishIfChanged(page.rootTotals ?? .zero, at: \.totals)
                    }
                    isLoading = false
                    return
                }
                remoteDirectoryToken = page.directoryToken
                var snapshot = ContentSnapshot(requestUptime: started, revision: revision, recordsCount: page.records,
                                               rootTotals: page.rootTotals ?? .zero, coveragePaths: page.uncovered,
                                               currentTotals: page.directoryTotals, calibrationDate: status.lastCalibrationDate,
                                               directoryPath: path, results: sorted, scannedSearchIndex: nil,
                                               readDurationMilliseconds: (ProcessInfo.processInfo.systemUptime - started) * 1000)
                if !request.search.isEmpty {
                    let search = FileSearchQuery(request.search, fuzzy: request.fuzzy)
                    for row in sorted { snapshot.searchHighlights[row.id] = search.highlight(for: row.metadata, relativeTo: visibleRoot) }
                }
                applyContent(snapshot, order: order, controller: controller, generation: token, queryGeneration: serial, mounted: mounted)
                if let visit {
                    if !mounted && page.history == nil && !isRestoringHistory {
                        requestRemoteHistory(id: id, path: path, interval: interval, session: page.session)
                    }
                    visit.onArrival?()
                }
            } catch {
                guard let self, !Task.isCancelled, generation == token, queryGeneration == serial else { return }
                contentTask = nil
                openingDirectory = nil
                if visit != nil || pendingVisit != nil { directoryOpenFailed = true }
                pendingVisit = nil
                isLoading = false
                if mounted {
                    directoryOpenFailed = true
                    return
                }
                if isStarting { phase = .running }
                statusMessage = "正在等待监控状态"
                errorText = InterfaceLanguage.message(for: error)
            }
        }
    }
}
