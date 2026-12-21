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

private enum CalibrationScope: Sendable {
    case directory(String)
    case full
}

private typealias ActivityScope = (journal: [String], fileSystemVolumeUUID: String?)

private struct HistoryCheckpoint: Sendable {
    let controller: IndexController
    let activity: SpaceActivity
    let scope: ActivityScope
    let url: URL

    let writer: ChangeHistoryStore.Writer
    let writerGeneration: UInt64

    func save(stoppedAt: Date? = nil, periodic: Bool = false) throws {
        guard writer.currentGeneration == writerGeneration else { return }
        let archive = controller.withStore { store in
            activity.archive(scope: scope.journal, fileSystemVolumeUUID: scope.fileSystemVolumeUUID,
                             eventID: store.lastEventID, records: store.recordCount,
                             allocated: store.totals(at: store.rootPath)?.allocatedSize ?? 0,
                             now: stoppedAt ?? Date(), stopped: stoppedAt != nil)
        }
        try writer.save(archive, to: url, periodic: periodic, expectedGeneration: writerGeneration)
    }
}

enum DirectorySort: String, Codable, Sendable {
    case name = "名称", allocated = "已分配", logical = "逻辑", files = "文件数", change = "变化"

    var label: String.LocalizationValue { String.LocalizationValue(rawValue) }

    func comparator(ascending: Bool) -> KeyPathComparator<SearchResult> {
        let order: SortOrder = ascending ? .forward : .reverse
        switch self {
        case .name: return KeyPathComparator(\.metadata.name, order: order)
        case .allocated, .change: return KeyPathComparator(\.displayAllocatedSize, order: order)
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
    var sortField = DirectorySort.allocated
    var ascending = false
    var directoryPath: String?
    var directoryHistory: DirectoryNavigationHistory?
    var fuzzySearch = false
    var searchScope = FileSearchScope.location
    var stoppedAt: Date?
}

struct DirectoryPresentation: Sendable {
    let rows: [SearchResult]
    let totals: DirectoryTotals?
    let uncoveredPaths: [String]
    let changes: [String: Int64]
    let interval: ChangeInterval
    fileprivate let revision: UInt64?
    fileprivate let order: DirectoryRowOrder?
}

struct SwipeDestination: Sendable {
    let path: String
    let content: DirectoryPresentation
    let report: ActivityReport
    fileprivate let sourceIdentity: [String]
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
            viewPreferences.changeInterval = newValue
            if connectedID != nil { refresh() } else { updateChangeMetrics() }
        }
    }
    // Folder dashboards already display the shared volume sample. Keep a local
    // fallback for startup, missing capacity and standalone model clients.
    weak var capacityHistory: VolumeHistoryModel?
    private(set) var availableCapacity: Int64 = 0 { didSet { catalogUpdates.send(()) } }
    private(set) var totalCapacity: Int64 = 0 { didSet { catalogUpdates.send(()) } }
    private(set) var sessionChangeBytes: Int64 = 0
    private(set) var intervalChangeBytes: Int64 = 0
    private(set) var shortHistoryAvailable = true
    var intervalAvailable: Bool { shortHistoryAvailable || (changeInterval.seconds ?? 0) > 60 }
    private(set) var directoryRatePerSecond: Double = 0
    private(set) var changeRatePerSecond: Double = 0 { didSet { catalogUpdates.send(()) } }
    private(set) var directoryTrend: ActivityTrend?
    private(set) var directoryChanges: [String: Int64] = [:] {
        didSet { updateChangeOrder() }
    }
    private(set) var hasFullChangeHistory = false
    private var directoryHistory = DirectoryNavigationHistory()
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
        if let cache = mapCache, cache.minimum == minimumAllocated { return cache.summary }
        let summary = SpaceMapSummary(rows: rows, minimumAllocated: minimumAllocated)
        mapCache = (minimumAllocated, summary)
        return summary
    }

    var tableResults: [SearchResult] { changeOrderedResults ?? results }
    static let largeDirectoryThreshold = IndexController.maximumBrowsedDirectoryEntries
    @ObservationIgnored var confirmLargeDirectory: ((String, Int) async -> Bool)?
    @ObservationIgnored private var directoryCheck: Task<Void, Never>?
    private(set) var openingDirectory: String?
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
    private(set) var isMonitoring = false { didSet { catalogUpdates.send(()) } }
    var stoppedAt: Date? { isMonitoring ? nil : viewPreferences.stoppedAt }
    var canBrowseIndex: Bool { isMonitoring || controller != nil && recordsCount > 0 }
    var changeReferenceDate: Date? { stoppedAt }
    private(set) var isStarting = false { didSet { catalogUpdates.send(()) } }
    var canStartMonitoring: Bool { !isMonitoring && !isStarting && !isStopping }
    var canStopMonitoring: Bool { isMonitoring && !isStarting && !isStopping }
    private(set) var isStopping = false { didSet { catalogUpdates.send(()) } }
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
    private(set) var launchAtLogin = false

    var backgroundID: UUID?
    private var connectedID: UUID? { isMonitoring ? backgroundID : nil }
    private var remoteSession: UUID?
    @ObservationIgnored private var remoteDirectoryToken: UUID?
    private struct TrackedDirectory {
        let id = UUID()
        let token: IndexStore.DirectoryPageToken
    }
    @ObservationIgnored private var servedDirectory: TrackedDirectory?
    private(set) var restrictedSizes: [RestrictedRoot: TreeSize] = [:]
    private(set) var restrictedCandidatesForDisplay: Set<RestrictedRoot> = []
    private(set) var restrictedFailures: [RestrictedRoot: RestrictedFailure] = [:]
    private var remoteEarliest: Date?
    private var remoteHistory: ActivityReport?
    private var remoteHistoryTask: Task<Void, Never>?
    private var controller: IndexController?
    private let diagnosticRecorder: DiagnosticsRecorder?
    private var diagnostics: DiagnosticsRecorder? {
        diagnosticRecorder?.isEnabled == true ? diagnosticRecorder : nil
    }
    private var lastRecordedCatchUp: Bool?
    private(set) var windowVisible = true
    private var lastStatusPoll = Date.distantPast
    private(set) var cachedMonitoringStatus: (status: MonitoringStatus, sampledUptime: TimeInterval)?
    private var refreshTimer: Timer?
    private var pollingGeneration: UInt64?
    private var startupTask: Task<Void, Never>?
    private var isPresentingPreviousIndex = false
    private var replacementStatusMessage: String.LocalizationValue?
    private var contentTask: Task<Void, Never>?
    private var stoppingTask: Task<MonitoringStatus?, Never>?
    private var savedResultsTask: Task<Void, Never>?
    private var generation: UInt64 = 0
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
    private var historyURL: URL?
    private var legacyHistoryURL: URL?
    private var calibrationJournalURL: URL?
    private var calibrationJournal = CalibrationJournal()
    private var lastAutomaticLocalCalibration = Date.distantPast
    private var activity: SpaceActivity?
    private var analysisCache = AnalysisCache()
    @ObservationIgnored private var historicalAnalyses: [UUID: HistoricalAnalysisEntry] = [:]
    @ObservationIgnored private var historicalAnalysisOrder: [UUID] = []

    private struct HistoricalAnalysisEntry: Sendable {
        let directory: String
        let generation: UInt64
        let historyGeneration: UInt64
        let snapshot: HistoricalAnalysisSnapshot
        let sizes: [String: Int64]
    }
    private var changeMetricsTask: Task<Void, Never>?
    private(set) var lastReportDate: Date?
    private(set) var activitySources: [String: Int64] = [:]
    private(set) var pastCoverageIncomplete = false
    private(set) var activityCorrection: Int64 = 0
    private(set) var activityLimited = false
    private(set) var activityGap = false
    private(set) var activityResolution = 1
    private(set) var uncoveredPaths: [String] = []

    private var activityScope: ActivityScope = ([], nil)
    // Archive, write and delete in submission order for this location. The
    // queue may wait for the index, so callers from the window only enqueue.
    private let historyQueue = DispatchQueue(label: "com.spacehelper.location-history", qos: .utility)
    private var historyGeneration: UInt64 = 0
    var trendIdentity: [String] {
        [rootPath, currentDirectoryPath, changeInterval.rawValue, String(generation), String(historyGeneration)]
    }
    private var historyIsDirty = false
    private var historyWriter = ChangeHistoryStore.Writer()
    private var observedHistoryRevision: UInt64 = 0
    private var historySaveInProgress = false
    private var lastHistorySave = Date.distantPast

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
        if status.isRebuilding { return "正在重新扫描" }
        if status.isWaitingForStartupHistory { return "正在核对启动历史" }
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

    private var calibrationBaseDays: Int {
        calibrationInterval.isFinite ? max(1, Int((calibrationInterval / 86_400).rounded())) : 3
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
        let retention = TimeInterval(max(1, historyRetentionDays) * 86400)
        guard retention != historyRetentionInterval else { return }
        historyRetentionInterval = retention
        historyWriter = ChangeHistoryStore.Writer()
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
        isStarting = true
        statusMessage = "正在初始化索引"
        cachedMonitoringStatus = nil
        lastStatusPoll = .distantPast
        if persistsPreferences {
            UserDefaults.standard.set(rootPath, forKey: "rootPath")
        }
        query = ""
        generation &+= 1
        queryGeneration &+= 1
        let generation = generation
        let normalized = PathRules.normalize(rootPath)
        let snapshotURL = snapshotURLOverride ?? Self.snapshotURL(for: normalized)
        let legacyHistory = ChangeHistoryStore.legacyURL(for: snapshotURL)
        let history = ChangeHistoryStore.activityURL(for: snapshotURL)
        let journal = snapshotURL.deletingPathExtension().appendingPathExtension("calibration.json")
        let retention = historyRetentionInterval
        let recorder = diagnosticRecorder
        let diagnosticDirectory = recorder?.url.deletingLastPathComponent()
        var exclusions = configuredExcludedPaths.union([snapshotURL, SnapshotStore.deltaURL(for: snapshotURL), history, ChangeHistoryStore.recentURL(for: history), ChangeHistoryStore.segmentURL(for: history), ChangeHistoryStore.recoveryURL(for: history), legacyHistory, journal].map(\.path))
        if let diagnosticDirectory, PathRules.contains(diagnosticDirectory.path, under: normalized),
           !configuredExcludedPaths.contains(where: { PathRules.contains(diagnosticDirectory.path, under: $0) }) {
            if diagnosticDirectory.path == normalized {
                exclusions.formUnion([recorder?.url.path, recorder?.previousURL.path].compactMap { $0 })
            } else {
                exclusions.insert(diagnosticDirectory.path)
            }
        }
        let scannerExclusions = exclusions
        let requestedDirectory = restoringDirectory ? viewPreferences.directoryPath : nil
        let requestedHistory = restoringDirectory ? viewPreferences.directoryHistory : nil
        lastRecordedCatchUp = nil
        historyURL = history
        legacyHistoryURL = legacyHistory
        let startingHistoryGeneration = historyGeneration
        historyIsDirty = false
        historyWriter = ChangeHistoryStore.Writer()
        observedHistoryRevision = 0
        calibrationJournalURL = nil
        let activity = SpaceActivity(root: normalized)
        self.activity = activity
        shortHistoryAvailable = true
        activity.setRetention(days: Int(retention / 86400))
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
        lastCalibrationDate = nil
        isCalibrating = false
        isMonitoring = true
        isLoading = true
        errorText = nil
        if backgroundID != nil {
            self.activity = nil
            remoteSession = nil
            remoteHistory = nil
            remoteEarliest = nil
            scheduleRefresh()
            refresh()
            return
        }
        // Start validating the checkpoint while SwiftUI builds the first window.
        let selfExclusions = configuredExcludedPaths
        let latency = fseventsLatency
        let historyPollMaximumDelay = historyPollMaximumDelay
        let reuseSnapshotExclusions = reuseSnapshotExclusions
        let historyQueue = historyQueue
        let writer = historyWriter
        let load = Task.detached(priority: windowVisible ? .userInitiated : .utility) {
            let snapshots = SnapshotStore()
            let saved = try? snapshots.load(from: snapshotURL, expectedRoot: normalized,
                                            diagnostics: recorder?.isEnabled == true ? recorder : nil)
            var savedExclusions = reuseSnapshotExclusions ? (saved?.excludedPaths ?? []) : []
            // Never re-normalize physical exclusions into their visible firmlinks.
            if normalized == "/" {
                savedExclusions.remove(StartupLayout.data)
                savedExclusions.subtract(StartupLayout.duplicateRoots)
            }
            let controller = IndexController(rootPath: normalized, store: saved.map { snapshots.store(from: $0) },
                                             savedFSEventsUUID: saved?.fsEventsUUID,
                                             excludedPaths: scannerExclusions.union(savedExclusions),
                                             latency: latency, diagnostics: recorder, historyPollMaximumDelay: historyPollMaximumDelay)
            let eventLogUUID = FSEventsWatcher.volumeUUID(for: normalized)
            let scope: ActivityScope = (
                [eventLogUUID ?? "unknown"] + selfExclusions.union(savedExclusions).sorted(),
                try? URL(fileURLWithPath: normalized).resourceValues(forKeys: [.volumeUUIDStringKey]).volumeUUIDString
            )
            let opened = historyQueue.sync { writer.prepare(history) }
            let oldHistory = opened.history ?? (opened.issue == nil ? ChangeHistoryStore.load(from: legacyHistory) : nil)
            if let old = oldHistory {
                if let archive = old.activity {
                    let restoration = controller.withStore { store in
                        activity.restore(archive, scope: scope.journal, fileSystemVolumeUUID: scope.fileSystemVolumeUUID,
                                         eventID: store.lastEventID, records: store.recordCount,
                                         allocated: store.totals(at: normalized)?.allocatedSize ?? 0, indexSavedAt: saved?.savedAt,
                                         checkpointID: saved?.checkpointID)
                    }
                    var event = DiagnosticsEvent(category: "activity_restore")
                    event.details["mode"] = restoration.rawValue
                    recorder?.record(event)
                } else { ChangeHistoryStore.migrate(old, into: activity, root: normalized) }
            }
            if let issue = opened.issue {
                activity.markHistoryUnavailable(since: opened.history?.activity?.lastSavedDate)
                var event = DiagnosticsEvent(category: "activity_history_recovery")
                event.details = ["reason": issue.rawValue, "writes": "separate"]
                recorder?.record(event)
            }
            controller.observeActivity(activity, indexSavedAt: saved?.savedAt, checkpointID: saved?.checkpointID,
                baseCheckpointID: saved?.baseCheckpointID,
                persistence: ChangeHistoryStore.IndexHistory(url: history, writer: writer,
                                                            scope: scope.journal, volume: scope.fileSystemVolumeUUID))
            return (controller, CalibrationStore.load(from: journal, expectedVolumeUUID: eventLogUUID), scope, recorder)
        }
        startupTask = Task {
            let (controller, savedJournal, scope, recorder) = await load.value
            guard self.generation == generation, !Task.isCancelled else { return }
            self.controller = controller
            calibrationJournalURL = journal
            calibrationJournal = savedJournal
            lastLocalCalibrationDate = savedJournal.localRecords.values.map(\.date).max()
            nextFullCalibrationDate = savedJournal.nextFullCalibrationDate
            activityScope = scope
            if historyGeneration != startingHistoryGeneration { activity.clear() }
            activity.setRetention(days: Int(historyRetentionInterval / 86400))
            let result = await Task.detached(priority: windowVisible ? .userInitiated : .utility) {
                () -> (status: MonitoringStatus, calibrationBaseline: Int64?, directory: String?, history: DirectoryNavigationHistory?) in
                let started = ProcessInfo.processInfo.systemUptime
                do {
                    defer {
                        if let recorder {
                            var event = DiagnosticsEvent(category: "monitor_start")
                            event.durationMilliseconds = (ProcessInfo.processInfo.systemUptime - started) * 1000
                            recorder.record(event)
                        }
                    }
                    try controller.start(onInitialProgress: {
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
                } catch {
                    controller.stop()
                    throw error
                }
                // Offline replay can hold the index queue well past watcher registration.
                controller.configurePersistence(at: snapshotURL, options: PersistenceOptions(initialSaveDelay: 1))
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
                    candidates.filter { store.record(at: $0)?.kind == .directory }
                }
                let scanner = DirectoryScanner()
                let valid = Set(indexed.filter { (try? scanner.metadata(at: $0))?.kind == .directory })
                let directory = requestedDirectory.flatMap { valid.contains($0) ? $0 : nil }
                var history = requestedHistory
                history?.retain(valid, current: directory ?? normalized)
                return (status, calibrationBaseline, directory, history)
            }.result
            guard self.generation == generation, !Task.isCancelled else {
                await Task.detached(priority: .utility) { controller.stop() }.value
                return
            }
            startupTask = nil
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

    func prepareForTermination() {
        generation &+= 1
        startupTask?.cancel()
        contentTask?.cancel()
        refreshTimer?.invalidate()
        let history = isMonitoring && startupTask == nil ? historyCheckpoint(controller: controller) : nil
        historyQueue.sync { try? history?.save() }
        persistCalibrationJournal(sync: true)
        controller?.stop()
        diagnosticRecorder?.flush()
    }

    func terminationWork() -> @Sendable () async throws -> Void {
        generation &+= 1
        startupTask?.cancel()
        savedResultsTask?.cancel()
        contentTask?.cancel()
        refreshTimer?.invalidate()

        let stopping = stoppingTask
        let controller = controller
        let history = isMonitoring && startupTask == nil ? historyCheckpoint(controller: controller) : nil
        let historyQueue = historyQueue
        let journalURL = calibrationJournalURL
        let journal = calibrationJournal
        let recorder = diagnosticRecorder
        return {
            _ = await stopping?.value
            try controller?.stopForTermination()
            try historyQueue.sync { try history?.save() }
            if let journalURL { try CalibrationStore.saveSync(journal, to: journalURL) }
            recorder?.flush()
        }
    }

    func stopMonitoring(keepingResults: Bool = false, at stopDate: Date = Date()) {
        guard !isStopping, isMonitoring || isStarting || !keepingResults && controller != nil else { return }
        if connectedID != nil {
            stopRemote(keepingResults: keepingResults, at: stopDate)
            return
        }
        isStopping = true
        isStarting = false
        statusMessage = "正在停止并保存"
        let startup = startupTask
        startupTask?.cancel()
        startupTask = nil
        isPresentingPreviousIndex = false
        replacementStatusMessage = nil
        let history = historyCheckpoint(controller: controller)
        let historyQueue = historyQueue
        let journalURL = calibrationJournalURL
        let journal = calibrationJournal
        if history != nil { lastHistorySave = Date() }
        if persistsPreferences {
            UserDefaults.standard.set(false, forKey: "restoreMonitoring")
        }
        generation &+= 1
        queryGeneration &+= 1
        let generation = generation
        refreshTimer?.invalidate()
        refreshTimer = nil
        contentTask?.cancel()
        contentTask = nil
        isMonitoring = false
        isLoading = false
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
        }
        displayedPage = nil
        displayedRowOrder = nil
        requiredBrowseRevision = 0
        lastRevision = nil
        isCalibrating = false
        let controller = controller
        if !keepingResults { self.controller = nil }
        historyQueue.async {
            controller?.stop()
            try? history?.save(stoppedAt: keepingResults ? stopDate : nil)
            if let journalURL { try? CalibrationStore.saveSync(journal, to: journalURL) }
        }
        let stopping = Task.detached(priority: .utility) {
            historyQueue.sync {}
            await startup?.value
            return controller?.currentStatus()
        }
        stoppingTask = stopping
        Task {
            self.finishStop(generation: generation, status: await stopping.value, keepingResults: keepingResults)
        }
    }

    func loadSavedResults() {
        guard windowVisible, canStartMonitoring, controller == nil, savedResultsTask == nil,
              let snapshotURL = snapshotURLOverride, FileManager.default.fileExists(atPath: snapshotURL.path) else { return }
        let root = rootPath
        let generation = generation
        let snapshotDate = viewPreferences.stoppedAt
        let requestedDirectory = viewPreferences.directoryPath
        let requestedHistory = viewPreferences.directoryHistory
        let scopeExclusions = configuredExcludedPaths
        let retentionDays = Int(historyRetentionInterval / 86_400)
        let historyQueue = historyQueue
        let activityURL = ChangeHistoryStore.activityURL(for: snapshotURL)
        let oldHistoryURL = ChangeHistoryStore.legacyURL(for: snapshotURL)
        isLoading = true
        let recorder = diagnostics
        let read = Task.detached(priority: .userInitiated) {
            let snapshots = SnapshotStore()
            guard let saved = try? snapshots.load(from: snapshotURL, expectedRoot: root, diagnostics: recorder),
                  !Task.isCancelled else {
                return nil as (IndexController, SpaceActivity, Date?, String, DirectoryNavigationHistory)?
            }
            let store = snapshots.store(from: saved)
            let controller = IndexController(rootPath: root, store: store, savedFSEventsUUID: saved.fsEventsUUID)
            let date = snapshotDate ?? (try? snapshotURL.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate)
            let activity = SpaceActivity(root: root, now: date ?? Date(), stopped: true)
            activity.setRetention(days: retentionDays)
            let fileSystemVolume = try? URL(fileURLWithPath: root).resourceValues(forKeys: [.volumeUUIDStringKey]).volumeUUIDString
            let history = historyQueue.sync {
                ChangeHistoryStore.load(from: activityURL) ?? ChangeHistoryStore.load(from: oldHistoryURL)
            }
            if let history {
                if let archive = history.activity {
                    activity.restore(archive, scope: [saved.fsEventsUUID ?? "unknown"] + scopeExclusions.sorted(),
                                     fileSystemVolumeUUID: fileSystemVolume, eventID: store.lastEventID,
                                     records: store.recordCount, allocated: store.totals(at: root)?.allocatedSize ?? 0,
                                     stopped: true, indexSavedAt: saved.savedAt, checkpointID: saved.checkpointID)
                } else {
                    ChangeHistoryStore.migrate(history, into: activity, root: root)
                }
            }
            let directory = requestedDirectory.flatMap { store.record(at: $0)?.kind == .directory ? $0 : nil } ?? root
            var navigation = requestedHistory ?? DirectoryNavigationHistory()
            let validPaths = Set(navigation.paths.filter { store.record(at: $0)?.kind == .directory })
            navigation.retain(validPaths, current: directory)
            return (controller, activity, date, directory, navigation)
        }
        savedResultsTask = Task { [weak self] in
            let result = await read.value
            guard let self, self.generation == generation, !Task.isCancelled else { return }
            self.savedResultsTask = nil
            self.isLoading = false
            guard let (controller, activity, date, directory, navigation) = result, self.canStartMonitoring else { return }
            self.controller = controller
            self.activity = activity
            self.shortHistoryAvailable = activity.shortHistoryAvailable
            self.directoryHistory = navigation
            self.currentDirectoryPath = directory
            if self.errorText == nil { self.statusMessage = "已停止" }
            if self.viewPreferences.stoppedAt == nil { self.viewPreferences.stoppedAt = date }
            self.refresh()
        }
    }

    func coverageIssues() async -> [ScanIssue] {
        if let id = connectedID { return (try? await DailyConnection.send(.init(op: .coverage, id: id)).issues) ?? [] }
        guard let controller else { return [] }
        return await Task.detached(priority: .utility) { controller.coverageIssues() }.value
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
    }

    var monitoringStatus: MonitoringStatus? { controller?.currentStatus() ?? cachedMonitoringStatus?.status }

    private func updateBrowsedDirectory() {
        guard let controller, isMonitoring else { return }
        if startupTask != nil { controller.prioritizeInitialDirectory(currentDirectoryPath) }
        let path = isMonitoring && windowVisible && query.isEmpty && startupTask == nil ? currentDirectoryPath : nil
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
            field.comparator(ascending: ascending), KeyPathComparator<SearchResult>(\.metadata.path)
        ], allocationAscending: field == .allocated ? ascending : nil)
    }

    private func refreshContent(userInitiated: Bool) {
        if let id = connectedID { refreshRemote(id: id, requested: userInitiated); return }
        updateBrowsedDirectory()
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
        let searchDirectory = searchScope == .directory ? directory : nil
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
            guard !Task.isCancelled else { return }
            let fileQuery = window && !query.isEmpty ? FileSearchQuery(query, fuzzy: fuzzy) : nil
            func readSnapshot(since token: IndexStore.DirectoryPageToken?) -> ContentSnapshot? {
                let queuedAt = ProcessInfo.processInfo.systemUptime
                return controller.withPresentationStore { store -> ContentSnapshot? in
                    let readStarted = ProcessInfo.processInfo.systemUptime
                    guard !Task.isCancelled else { return nil }
                    var results: [SearchResult] = []
                    var scanned: Bool?
                    var changes: Set<String>?
                    if let fileQuery {
                        guard let search = store.activeFileSearch(fileQuery, inDirectory: searchDirectory,
                                                                 isCancelled: { Task.isCancelled }) else { return nil }
                        results = search.results
                        scanned = search.scannedIndex
                        if let recorder {
                            var event = DiagnosticsEvent(category: "name_search")
                            event.revision = store.revision
                            event.durationMilliseconds = (ProcessInfo.processInfo.systemUptime - readStarted) * 1000
                            event.queueWaitMilliseconds = (readStarted - queuedAt) * 1000
                            event.records = store.recordCount
                            event.details = ["strategy": search.strategy, "fullIndex": String(search.scannedIndex),
                                             "returnedRows": String(results.count),
                                             "queryUTF8Bytes": String(query.utf8.count), "fuzzy": String(fuzzy)]
                            recorder.record(event)
                        }
                    } else if let token, let delta = store.directoryRowChanges(at: directory, since: token) {
                        results = delta.rows
                        changes = delta.paths
                    } else if sampleDirectory {
                        guard let rows = store.directoryContents(at: directory, isCancelled: { Task.isCancelled }) else { return nil }
                        results = rows
                    }
                    if !window, let recorder {
                        var event = DiagnosticsEvent(category: "background_summary")
                        event.details = ["directoryHistory": String(sampleDirectory)]
                        recorder.record(event)
                    }
                    return ContentSnapshot(
                        requestUptime: requestStarted,
                        revision: store.revision,
                        recordsCount: store.recordCount,
                        rootTotals: store.totals(at: root) ?? .zero,
                        coveragePaths: window ? store.uncoveredPaths(under: directory) : [],
                        currentTotals: window ? store.totals(at: directory) : nil,
                        calibrationDate: store.lastCalibrationDate,
                        directoryPath: directory,
                        results: results, changedPaths: changes,
                        directoryPage: trackRows && (changes != nil || DirectoryRowOrder.eligibleCounts.contains(results.count))
                            ? store.trackDirectoryPage(at: directory) : nil,
                        scannedSearchIndex: scanned,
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
        if let id = connectedID {
            let reply = try await DailyConnection.send(.init(op: .directoryCount, id: id, directory: path))
            guard reply.root == rootPath, let count = reply.directEntryCount else { throw ServiceFailure.busy }
            return count
        }
        guard let controller else { throw ServiceFailure.busy }
        return await Task.detached(priority: .userInitiated) {
            controller.withPresentationStore { $0.directEntryCount(at: path) }
        }.value
    }

    private func cancelDirectoryCheck() {
        directoryCheck?.cancel()
        directoryCheck = nil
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
        let token = generation, source = currentDirectoryPath, search = query
        directoryCheck = Task { [weak self] in
            guard let self else { return }
            defer { if !Task.isCancelled { directoryCheck = nil } }
            @MainActor func stillCurrent() -> Bool {
                !Task.isCancelled && generation == token && windowVisible &&
                    currentDirectoryPath == source && query == search
            }
            do {
                let count = try await directEntryCount(at: path)
                guard stillCurrent() else { return }
                // A zero count can also mean an empty folder or incomplete coverage.
                // Only discard a visit on confirmed absence or replacement by a file.
                if count == 0, let historyDirection {
                    let status = await activityPaths([path], includeHistory: false)[path]
                    guard stillCurrent() else { return }
                    switch status {
                    case .missing: break
                    case .indexed(let record) where record.kind != .directory: break
                    case .indexed: proceed(); return
                    case .unindexed, nil: directoryOpenFailed = true; return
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
        if let id = connectedID {
            let order = directoryOrder, identity = trendIdentity, interval = changeInterval
            guard windowVisible, query.isEmpty,
                  let page = try? await DailyConnection.send(.init(op: .page, id: id, directory: path, interval: interval.seconds)),
                  let rows = page.rows, let report = page.history, !Task.isCancelled,
                  identity == trendIdentity, order == directoryOrder, connectedID == id else { return nil }
            let content = DirectoryPresentation(rows: order.sortedPage(rows), totals: page.directoryTotals,
                                                uncoveredPaths: page.uncovered, changes: report.children,
                                                interval: interval, revision: page.revision, order: order)
            return SwipeDestination(path: path, content: content, report: report, sourceIdentity: identity, order: order)
        }
        guard let controller, let activity, windowVisible, query.isEmpty,
              PathRules.contains(path, under: rootPath) else { return nil }
        let identity = trendIdentity
        let interval = changeInterval
        let order = directoryOrder
        let cached = directoryPresentation(for: path)
        let referenceDate = stoppedAt
        let job = Task.detached(priority: .userInitiated) { () -> SwipeDestination? in
            guard !Task.isCancelled else { return nil }
            let snapshot = controller.withPresentationStore { store -> ([SearchResult], DirectoryTotals?, [String], UInt64, Bool)? in
                guard !Task.isCancelled else { return nil }
                if let cached, cached.revision == store.revision, cached.order == order {
                    return (cached.rows, cached.totals, cached.uncoveredPaths, store.revision, true)
                }
                guard let rows = store.directoryContents(at: path, isCancelled: { Task.isCancelled }) else { return nil }
                return (rows, store.totals(at: path), store.uncoveredPaths(under: path), store.revision, false)
            }
            guard let snapshot, !Task.isCancelled else { return nil }
            let rows = snapshot.4 ? snapshot.0 : order.sortedPage(snapshot.0)
            let totals = snapshot.1
            let coverage = snapshot.2
            guard !Task.isCancelled else { return nil }
            let report = activity.report(directory: path, interval: interval.seconds, now: referenceDate ?? Date())
            let content = DirectoryPresentation(rows: rows, totals: totals, uncoveredPaths: coverage,
                                                changes: report.children, interval: interval, revision: snapshot.3, order: order)
            return SwipeDestination(path: path, content: content, report: report, sourceIdentity: identity, order: order)
        }
        let destination = await withTaskCancellationHandler { await job.value } onCancel: { job.cancel() }
        guard !Task.isCancelled, self.controller === controller, self.activity === activity,
              identity == trendIdentity, order == directoryOrder, windowVisible, query.isEmpty else { return nil }
        return destination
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
        if let id = connectedID, prepared == nil, path != currentDirectoryPath,
           windowVisible, query.isEmpty, hasDirectoryContents {
            // Keep the outgoing page visible until its replacement rows arrive.
            // Superseded requests never enter navigation history.
            let visit = RemoteVisit(path: path, item: item, history: history, interval: interval, onArrival: onArrival)
            refreshRemote(id: id, requested: true, visit: visit)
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
        openingDirectory = nil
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
        calibrate(scope: .directory(currentDirectoryPath))
    }

    func calibrate() {
        calibrate(scope: .full)
    }

    private func calibrate(scope: CalibrationScope) {
        if let id = connectedID {
            guard canCalibrate else { return }
            let target: String?
            switch scope { case .full: target = nil; case .directory(let path): target = path }
            remoteCommand(.init(op: .calibrate, id: id, directory: target))
            return
        }
        guard let controller, canCalibrate else { return }
        let generation = generation
        let root = rootPath
        let target: String
        switch scope {
        case .full:
            target = root
            statusMessage = "正在完整校准"
        case let .directory(path):
            target = path
            statusMessage = "正在刷新 \(PathRules.name(of: path))"
        }
        isCalibrating = true
        let delay = lowIOCalibration ? 0.005 : 0
        Task.detached(priority: .utility) {
            let before = controller.withStore { ($0.totals(at: target)?.allocatedSize, $0.record(at: target)?.identity) }
            let previousAllocated = before.0 ?? 0
            let failure: Error?
            var installed = false
            do {
                installed = try controller.rebuild(at: target, directoryDelay: delay)
                failure = nil
            } catch {
                failure = error
            }
            let status = controller.currentStatus()
            let calibration: (allocated: Int64, metadata: FileMetadata?)? = installed
                ? controller.withStore { store in
                    guard let totals = store.totals(at: target), store.uncoveredPaths(under: target).isEmpty else { return nil }
                    if case .full = scope { return (totals.allocatedSize, nil) }
                    guard let metadata = store.record(at: target), before.1 == metadata.identity,
                          before.0 != nil else { return nil }
                    return (totals.allocatedSize, metadata)
                }
                : nil
            await self.finishCalibrate(
                controller: controller, generation: generation, scope: scope,
                previousAllocated: previousAllocated, status: status, calibration: calibration, installed: installed, error: failure
            )
        }
    }

    private func finishCalibrate(
        controller: IndexController,
        generation: UInt64,
        scope: CalibrationScope,
        previousAllocated: Int64,
        status: MonitoringStatus,
        calibration: (allocated: Int64, metadata: FileMetadata?)?,
        installed: Bool,
        error: Error?
    ) {
        guard self.generation == generation, self.controller === controller else { return }
        isCalibrating = false
        lastCalibrationDate = status.lastCalibrationDate
        lastCalibrationDurationMilliseconds = status.lastRebuildDurationMilliseconds
        lastCalibrationDirectoryCount = status.lastRebuildDirectoryCount
        lastCalibrationDirectoriesPerSecond = status.lastRebuildDurationMilliseconds > 0
            ? Double(status.lastRebuildDirectoryCount) * 1000 / status.lastRebuildDurationMilliseconds
            : 0
        if let calibration {
            let date = Date()
            switch scope {
            case .full:
                calibrationJournal.recordFull(
                    previousAllocated: previousAllocated,
                    currentAllocated: calibration.allocated,
                    baseDays: calibrationBaseDays,
                    date: date
                )
            case .directory:
                if let metadata = calibration.metadata {
                    calibrationJournal.recordLocal(metadata: metadata, previousAllocated: previousAllocated,
                                                   currentAllocated: calibration.allocated, date: date)
                }
            }
            lastLocalCalibrationDate = calibrationJournal.localRecords.values.map(\.date).max()
            nextFullCalibrationDate = calibrationJournal.nextFullCalibrationDate
            persistCalibrationJournal(sync: false)
        } else if case .full = scope {
            if installed {
                calibrationJournal.recordPartial(date: Date(), baseDays: calibrationBaseDays)
            } else {
                calibrationJournal.nextFullCalibrationDate = Date().addingTimeInterval(3600)
            }
            nextFullCalibrationDate = calibrationJournal.nextFullCalibrationDate
            persistCalibrationJournal(sync: false)
        }
        statusMessage = !installed ? "校准失败" : calibration == nil ? "校准未覆盖全部路径" : "校准完成"
        errorText = error.map(InterfaceLanguage.message(for:)) ?? Self.monitoringErrorText(for: status)
        refresh()
    }

    private func restoreCalibrationBaseline(from status: MonitoringStatus, allocated: Int64, now: Date) {
        guard let date = calibrationJournal.restorableFullDate(from: status, at: now) else { return }
        calibrationJournal.recordFull(previousAllocated: allocated, currentAllocated: allocated,
                                      baseDays: calibrationBaseDays, date: date)
        nextFullCalibrationDate = calibrationJournal.nextFullCalibrationDate
        persistCalibrationJournal(sync: false)
    }

    private func finishStart(status: MonitoringStatus, calibrationBaseline: Int64?) {
        cachedMonitoringStatus = (status, ProcessInfo.processInfo.systemUptime)
        isStarting = false
        viewPreferences.stoppedAt = nil
        publishCoverageStatus(status)
        let message = Self.monitoringStatusMessage(for: status)
        if isPresentingPreviousIndex { replacementStatusMessage = message }
        else { statusMessage = message }
        if let calibrationBaseline {
            restoreCalibrationBaseline(from: status, allocated: calibrationBaseline, now: Date())
        } else if calibrationJournal.nextFullCalibrationDate == nil,
                  calibrationJournal.lastFullCalibrationDate == nil, status.hasIncompleteSubtrees,
                  calibrationInterval.isFinite {
            // Avoid immediately repeating a partial initial scan on every launch.
            calibrationJournal.nextFullCalibrationDate = Date().addingTimeInterval(calibrationInterval)
            nextFullCalibrationDate = calibrationJournal.nextFullCalibrationDate
            persistCalibrationJournal(sync: false)
        }
        if persistsPreferences {
            UserDefaults.standard.set(true, forKey: "restoreMonitoring")
        }
        scheduleRefresh()
        refresh()
    }

    private func failStart(controller: IndexController, generation: UInt64, error: Error) {
        guard self.generation == generation, self.controller === controller else { return }
        isPresentingPreviousIndex = false
        isMonitoring = false
        isStarting = false
        isLoading = false
        self.controller = nil
        statusMessage = "启动失败"
        errorText = InterfaceLanguage.message(for: error)
        if viewPreferences.stoppedAt != nil { loadSavedResults() }
    }

    private func finishStop(generation: UInt64, status: MonitoringStatus?, keepingResults: Bool) {
        guard self.generation == generation else { return }
        cachedMonitoringStatus = status.map { ($0, ProcessInfo.processInfo.systemUptime) }
        stoppingTask = nil
        isStopping = false
        statusMessage = "已停止"
        lastCalibrationDate = status?.lastCalibrationDate
        errorText = status.flatMap(Self.monitoringErrorText)
        if keepingResults {
            if controller != nil { refresh() }
            else { loadSavedResults() }
        }
    }

    private func applyContent(_ snapshot: ContentSnapshot, order: DirectoryRowOrder, controller: IndexController?, generation: UInt64, queryGeneration: UInt64) {
        guard self.generation == generation,
              self.queryGeneration == queryGeneration,
              snapshot.directoryPath == currentDirectoryPath,
              self.controller === controller else { return }
        let publishStarted = ProcessInfo.processInfo.systemUptime
        contentTask = nil
        lastRevision = snapshot.revision
        publishIfChanged(snapshot.recordsCount, at: \.recordsCount)
        publishIfChanged(snapshot.rootTotals, at: \.totals)
        publishIfChanged(snapshot.calibrationDate, at: \.lastCalibrationDate)
        if isPresentingPreviousIndex, startupTask == nil {
            // finishStart issued a new query generation against the replacement.
            isPresentingPreviousIndex = false
            if let replacementStatusMessage { statusMessage = replacementStatusMessage }
            replacementStatusMessage = nil
        }
        if !isPresentingPreviousIndex {
            updateChangeMetrics()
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
        if query.isEmpty && snapshot.revision < requiredBrowseRevision {
            refreshContent(userInitiated: false)
        }
    }

    private func publishIfChanged<Value: Equatable>(_ value: Value, at keyPath: ReferenceWritableKeyPath<IndexViewModel, Value>) {
        guard self[keyPath: keyPath] != value else { return }
        self[keyPath: keyPath] = value
    }

    func historyReport(at directory: String, interval: ChangeInterval? = nil, now: Date = Date()) -> ActivityReport? {
        guard PathRules.contains(directory, under: rootPath) else { return nil }
        if connectedID != nil { return directory == currentDirectoryPath ? remoteHistory : nil }
        return activity?.report(directory: directory, interval: (interval ?? changeInterval).seconds, now: stoppedAt ?? now)
    }

    func trendHistoryStart(now: Date) -> Date? {
        activity?.trendHistoryStart(now: stoppedAt ?? now) ?? remoteEarliest
    }

    func chartHistory(now: Date, directory path: String? = nil) async -> ActivityTrendHistory? {
        let directory = path ?? currentDirectoryPath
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

    func indexedDirectoryTotals(at path: String) async -> DirectoryTotals? {
        if let id = connectedID {
            return try? await DailyConnection.send(.init(op: .page, id: id, directory: path, visible: false)).directoryTotals
        }
        guard let controller, PathRules.contains(path, under: rootPath) else { return nil }
        let totals = await Task.detached(priority: .userInitiated) {
            controller.withPresentationStore { $0.totals(at: path) }
        }.value
        return self.controller === controller ? totals : nil
    }

    func activityPaths(_ paths: [String], includeHistory: Bool, requestedInterval: TimeInterval? = nil) async -> [String: ActivityPathStatus] {
        if let id = connectedID {
            return (try? await DailyConnection.send(.init(op: .paths, id: id, interval: changeInterval.seconds,
                                                         paths: paths, includeHistory: includeHistory)).pathStates) ?? [:]
        }
        guard let controller, !paths.isEmpty else { return [:] }
        let activity = self.activity
        let interval = requestedInterval ?? changeInterval.seconds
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
                let hasChildren = includeHistory && activity?.report(directory: path, interval: interval, includeTrend: false).children.isEmpty == false
                statuses[path] = missing ? .missing(hasChildren: hasChildren) : .unindexed(hasChildren: hasChildren)
            }
            return statuses
        }
        return await withTaskCancellationHandler { await job.value } onCancel: { job.cancel() }
    }

    func updateChangeMetrics() {
        guard let activity, changeMetricsTask == nil else { return }
        let referenceDate = stoppedAt
        let directory = currentDirectoryPath
        let interval = changeInterval
        let visible = windowVisible
        let historyGeneration = historyGeneration
        let now = referenceDate ?? Date()
        let job = Task.detached(priority: visible ? .userInitiated : .utility) {
            activity.report(directory: directory, interval: interval.seconds, summaryOnly: !visible, now: now)
        }
        changeMetricsTask = Task { [weak self] in
            let report = await job.value
            guard let self else { return }
            self.changeMetricsTask = nil
            guard self.activity === activity, self.currentDirectoryPath == directory,
                  self.stoppedAt == referenceDate, self.changeInterval == interval, self.windowVisible == visible,
                  self.historyGeneration == historyGeneration else {
                self.updateChangeMetrics()
                return
            }
            self.lastReportDate = now
            self.applyChangeMetrics(report)
        }
    }

    private func applyChangeMetrics(_ report: ActivityReport) {
        publishIfChanged(report.rootSession, at: \.sessionChangeBytes)
        publishIfChanged(report.rootRate, at: \.changeRatePerSecond)
        guard windowVisible else { return }
        publishIfChanged(report.directoryRate, at: \.directoryRatePerSecond)
        publishIfChanged(report.net, at: \.intervalChangeBytes)
        publishIfChanged(report.children, at: \.directoryChanges)
        publishIfChanged(report.correction, at: \.activityCorrection)
        publishIfChanged(report.limited, at: \.activityLimited)
        publishIfChanged(report.sources, at: \.activitySources)
        publishIfChanged(report.incompleteCoverage, at: \.pastCoverageIncomplete)
        publishIfChanged(report.gap, at: \.activityGap)
        publishIfChanged(report.resolution, at: \.activityResolution)
        publishIfChanged(report.trend, at: \.directoryTrend)
        publishIfChanged(report.complete, at: \.hasFullChangeHistory)
    }

    var allocationProbeController: IndexController? {
        guard isMonitoring, startupTask == nil, !isStopping else { return nil }
        return controller
    }

    private func resetDirectoryChangeTracking() {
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
        activityResolution = 1
    }

    private func resetChangeTracking() {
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
        uncoveredPaths = []
    }

    func clearChangeHistory() {
        if let id = connectedID { remoteCommand(.init(op: .clear, id: id)); return }
        historyGeneration &+= 1
        let current = historyURL ?? snapshotURLOverride.map(ChangeHistoryStore.activityURL(for:))
        let legacy = legacyHistoryURL ?? snapshotURLOverride.map(ChangeHistoryStore.legacyURL(for:))
        analysisCache = AnalysisCache()
        historicalAnalyses.removeAll()
        historicalAnalysisOrder.removeAll()
        let now = Date()
        // Fence outstanding saves first. No I/O or index-queue wait on the
        // main actor, and any newly captured archive follows the deletion.
        if let current { historyWriter.clear(current, starting: now) }
        activity?.clear(now: now)
        observedHistoryRevision = activity?.persistenceRevision ?? 0
        historyIsDirty = false
        historyQueue.async {
            if let legacy { ChangeHistoryStore.delete(at: legacy) }
        }
        updateChangeMetrics()
    }

    private func persistCalibrationJournal(sync: Bool) {
        guard let calibrationJournalURL else { return }
        if sync {
            try? CalibrationStore.saveSync(calibrationJournal, to: calibrationJournalURL)
        } else {
            CalibrationStore.saveAsync(calibrationJournal, to: calibrationJournalURL)
        }
    }

    private func historyCheckpoint(controller: IndexController?) -> HistoryCheckpoint? {
        guard let controller, let activity, let historyURL else { return nil }
        return HistoryCheckpoint(controller: controller, activity: activity, scope: activityScope, url: historyURL,
                                 writer: historyWriter, writerGeneration: historyWriter.currentGeneration)
    }

    private func persistChangeHistory() {
        guard startupTask == nil, historyIsDirty, !historySaveInProgress,
              Date().timeIntervalSince(lastHistorySave) >= 60,
              let history = historyCheckpoint(controller: controller) else { return }
        historyIsDirty = false
        historySaveInProgress = true
        lastHistorySave = Date()
        let generation = generation
        let historyGeneration = historyGeneration
        historyQueue.async { [weak self] in
            let saved = (try? history.save(periodic: true)) != nil
            Task { @MainActor [weak self] in
                guard let self else { return }
                historySaveInProgress = false
                if !saved, self.generation == generation, self.historyGeneration == historyGeneration {
                    historyIsDirty = true
                }
            }
        }
    }

    func updateVolumeCapacity() {
        guard let attributes = try? FileManager.default.attributesOfFileSystem(forPath: rootPath) else { return }
        let available = (attributes[FileAttributeKey(rawValue: "NSFileSystemFreeSize")] as? NSNumber)?.int64Value ?? 0
        let total = (attributes[FileAttributeKey(rawValue: "NSFileSystemSize")] as? NSNumber)?.int64Value ?? 0
        publishIfChanged(available, at: \.availableCapacity)
        publishIfChanged(total, at: \.totalCapacity)
    }

    private func poll() {
        if let id = connectedID {
            if contentTask == nil { refreshRemote(id: id, requested: false) }
            return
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

    private func publishCoverageStatus(_ status: MonitoringStatus) {
        publishIfChanged(status.totalIssueCount, at: \.issueCount)
        publishIfChanged((status.issueCounts[EPERM] ?? 0) + (status.issueCounts[EACCES] ?? 0), at: \.permissionIssueCount)
        publishIfChanged(status.hasIncompleteSubtrees, at: \.hasIncompleteSubtrees)
        publishIfChanged(status.coverageRevision, at: \.coverageRevision)
    }

    private func applyPoll(revision: UInt64, historyRevision: UInt64, status: MonitoringStatus?, sampledUptime: TimeInterval,
                           controller: IndexController, generation: UInt64) {
        guard self.generation == generation, self.controller === controller else { return }
        pollingGeneration = nil
        if lastRevision != revision, contentTask == nil { refreshContent(userInitiated: false) }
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
        if historyRevision > observedHistoryRevision {
            historyIsDirty = true
            observedHistoryRevision = historyRevision
        }
        persistChangeHistory()
        if !isCalibrating && !isPresentingPreviousIndex {
            publishIfChanged(Self.monitoringStatusMessage(for: status), at: \.statusMessage)
        }
        publishIfChanged(status.lastCalibrationDate, at: \.lastCalibrationDate)
        publishCoverageStatus(status)
        publishIfChanged(Self.monitoringErrorText(for: status), at: \.errorText)
        let now = Date()
        if status.isWatching,
           status.eventQueueCaughtUp, !status.isWaitingForStartupHistory, !status.isRebuilding,
           status.pendingEventCount == 0, status.deferredEventCount == 0, status.queuedDeepScanCount == 0,
           !status.isSaving, canCalibrate,
           contentTask == nil, lastRevision == revision {
            // Use the root totals already published for this revision. Waiting for
            // startup history must not turn a recent scan into an immediate rebuild.
            restoreCalibrationBaseline(from: status, allocated: totals.allocatedSize, now: now)
            guard calibrationInterval.isFinite else { return }
            if calibrationJournal.fullDue(at: now, interval: calibrationInterval) {
                calibrate()
            } else {
                scheduleAutomaticLocalCalibration(now: now, controller: controller)
            }
        }
    }

    private func scheduleAutomaticLocalCalibration(now: Date, controller: IndexController) {
        guard calibrationJournal.lastFullCalibrationDate != nil || calibrationJournal.lastPartialCalibrationDate != nil,
              now.timeIntervalSince(lastAutomaticLocalCalibration) >= 900 else { return }
        lastAutomaticLocalCalibration = now
        let root = rootPath
        let journal = calibrationJournal
        let generation = generation
        Task {
            let path = await Task.detached(priority: .utility) { () -> String? in
                var bestPath: String?
                var bestScore = -Double.infinity
                let priorities = journal.localRecords.values.filter(\.isRisky).map(\.path)
                let issues = controller.coverageIssues()
                for candidate in controller.nextCalibrationCandidates(priority: priorities) where candidate.metadata.path != root {
                    let age = now.timeIntervalSince(journal.effectiveDate(for: candidate.metadata))
                    let risky = journal.isRisky(candidate.metadata)
                    guard age >= 86_400 || risky && age >= 3_600 else { continue }
                    let sizeScore = min(3_600, log10(Double(max(1, candidate.allocatedSize))) * 60)
                    let score = age + (risky ? 86_400 : 0) + sizeScore
                    let target = candidate.metadata.path
                    if score > bestScore, !issues.contains(where: {
                        PathRules.contains($0.path, under: target) || PathRules.contains(target, under: $0.path)
                    }) {
                        bestPath = candidate.metadata.path
                        bestScore = score
                    }
                }
                return bestPath
            }.value
            guard self.generation == generation, self.controller === controller, let path else { return }
            if canCalibrate {
                calibrate(scope: .directory(path))
            }
        }
    }

    private func scheduleRefresh() {
        refreshTimer?.invalidate()
        let hidden = !windowVisible
        let interval: TimeInterval
        if hidden {
            interval = 5
        } else {
            interval = query.isEmpty ? 1 : 0.2
        }
        let timer = Timer(timeInterval: interval, repeats: true) { [weak self] _ in
            Task { @MainActor in
                self?.poll()
            }
        }
        if hidden { timer.tolerance = 0.5 }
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

fileprivate extension IndexViewModel {
    static func verifyLargeDirectoryConfirmation() async throws {
        let root = "/fixture", wide = root + "/wide", limit = largeDirectoryThreshold
        func item(_ path: String, _ id: Int, _ kind: ItemKind) -> FileMetadata {
            FileMetadata(path: path, identity: .init(deviceID: 1, fileID: UInt64(id)), physicalDeviceID: 1,
                         kind: kind, logicalSize: 1, allocatedSize: 1, dataAllocatedSize: 1, linkCount: 1, cloneID: nil,
                         cloneReferenceCount: 1, flags: 0, extendedFlags: 0, modificationSeconds: 1, modificationNanoseconds: 0)
        }
        let files = (0..<limit).map { item(wide + "/row-\($0)", $0 + 3, .file) }
        let store = IndexStore(rootPath: root, records: [item(root, 1, .directory), item(wide, 2, .directory)] + files)
        var checked = 0
        let partial = store.directoryContents(at: wide, isCancelled: {
            checked += 1
            return checked >= 3
        })
        guard partial == nil, checked == 3 else {
            throw SelfTest.Failure("Cancelled directory enumeration returned a partial listing")
        }
        let model = IndexViewModel(snapshotURL: URL(fileURLWithPath: root + "/test.shidx"))
        model.rootPath = root
        model.controller = IndexController(rootPath: root, store: store, savedFSEventsUUID: nil)
        model.activity = SpaceActivity(root: root)
        var prompts = [Int]()
        var accept = false
        model.confirmLargeDirectory = { path, count in
            prompts.append(count)
            return path == wide && accept
        }
        guard await model.prepareSwipe(to: wide) == nil, prompts.isEmpty else {
            throw SelfTest.Failure("Swipe preview opened a large folder before release")
        }
        let visit = RapidFileVisit(directory: root, interval: .minute, threshold: .mb500, direction: .all,
                                   depth: .smart, sort: .init(), topRow: nil, openedRow: wide)
        model.openRapidFiles(visit)
        await model.waitForContent()
        guard prompts == [limit], model.currentDirectoryPath == root, model.rapidFileVisit == nil, !model.canGoBack else {
            throw SelfTest.Failure("Cancelled large directory changed browsing state")
        }
        accept = true
        model.openDirectory(wide)
        await model.waitForContent()
        guard model.results.count == limit, prompts == [limit, limit] else {
            throw SelfTest.Failure("Approved large directory did not open exactly once")
        }
        model.goBack()
        await model.waitForContent()
        accept = false
        model.goForward()
        await model.waitForContent()
        guard prompts == [limit, limit, limit], model.currentDirectoryPath == root, model.nextDirectoryPath == wide else {
            throw SelfTest.Failure("Cancelled history navigation lost its target or counted descendants")
        }
        let missing = root + "/deleted"
        model.directoryHistory.forward.append(missing)
        model.goForward()
        await model.waitForContent()
        guard prompts.count == 4, model.currentDirectoryPath == root, model.nextDirectoryPath == wide else {
            throw SelfTest.Failure("Skipping a deleted folder bypassed or consumed the next confirmation")
        }
        accept = true
        model.goForward()
        await model.waitForContent()
        model.directoryHistory.back.append(contentsOf: [missing, wide + "/row-0"])
        model.goBack()
        await model.waitForContent()
        guard model.currentDirectoryPath == root, model.nextDirectoryPath == wide, !model.canGoBack else {
            throw SelfTest.Failure("Back did not skip missing and replaced folders")
        }
        model.directoryHistory.back.append(missing)
        model.goBack()
        await model.waitForContent()
        guard !model.canGoBack, model.nextDirectoryPath == wide,
              model.viewPreferences.directoryHistory == model.directoryHistory else {
            throw SelfTest.Failure("Exhausted history retained a deleted destination")
        }
        print("HISTORY_SKIP PASS (missing, replaced, exhausted, cancel and forward)")
        print("LARGE_DIRECTORY PASS (direct count, boundary, swipe, cancel, accept, forward history)")
    }

    static func verifyRestrictedCounts() throws {
        let model = IndexViewModel(snapshotURL: FileManager.default.temporaryDirectory.appendingPathComponent("counts.shidx"))
        var status = MonitoringStatus()
        status.issueCounts = [EACCES: 7, EPERM: 4, EIO: 1]
        status.totalIssueCount = 12
        model.publishCoverageStatus(status)
        guard model.scanErrorCount == 1, model.restrictedCounts(in: .simplifiedChinese) == "受限 11 · 已补充 0" else {
            throw SelfTest.Failure("Restricted count included non-permission errors")
        }
        model.restrictedSizes = [
            RestrictedRoot(path: "/fixture/empty", inode: 1, device: 1): TreeSize(bytes: 0, files: 0),
            RestrictedRoot(path: "/fixture/partial", inode: 2, device: 1): TreeSize(bytes: 4096, files: 1, partialGeneration: 1)
        ]
        guard model.issueCount == 12,
              model.restrictedCounts(in: .simplifiedChinese) == "受限 11 · 已补充 2",
              model.restrictedCounts(in: .english) == "Restricted 11 · Measured 2",
              model.restrictedSummary(in: .simplifiedChinese).contains("部分计入 1") else {
            throw SelfTest.Failure("Restricted totals must include zero-byte and partial measurements")
        }
        model.restrictedSizes.removeAll()
        guard model.restrictedCounts(in: .english) == "Restricted 11 · Measured 0" else {
            throw SelfTest.Failure("Cleared measurements still appear in the footer")
        }
        status.issueCounts[EIO] = nil
        status.totalIssueCount = 11
        model.publishCoverageStatus(status)
        guard model.scanErrorCount == 0 else { throw SelfTest.Failure("Permissions counted as scan errors") }
        model.reportConfigurationError("fixture")
        guard model.scanErrorCount == 1 else { throw SelfTest.Failure("A global error must be discoverable") }
        print("RESTRICTED_COUNTS PASS (uncovered, denied, zero-byte, partial and cleared measurements)")
    }

    func checkHistoryResponsiveness() async throws {
        guard let historyURL else { throw SelfTest.Failure("Missing history URL") }
        var enqueued = false
        try await checkIndexContention("history checkpoint and clear") {
            historyIsDirty = true
            lastHistorySave = .distantPast
            persistChangeHistory()
            enqueued = !historyIsDirty
            clearChangeHistory()
        }
        let historyQueue = historyQueue
        await Task.detached { historyQueue.sync {} }.value
        guard enqueued, !FileManager.default.fileExists(atPath: historyURL.path) else {
            throw SelfTest.Failure("Queued checkpoint did not precede clearing history")
        }
        let folder = results.first(where: { $0.metadata.kind == .directory })?.id
        var responsive = false
        try await checkIndexContention("directory navigation and stop") {
            if let folder {
                openDirectory(folder)
                let moved = currentDirectoryPath == folder && canGoBack
                goBack()
                responsive = moved && currentDirectoryPath == rootPath && canGoForward
            }
            stopMonitoring()
        }
        guard responsive, isStopping, statusText == "正在停止并保存",
              !canStartMonitoring, !canStopMonitoring else {
            throw SelfTest.Failure("Index contention delayed directory navigation or the stopping status")
        }
        print("DIRECTORY_NAVIGATION PASS (immediate path, cached rows, rapid changes, endpoints and busy index)")
    }

    private func checkIndexContention(_ operation: String, perform: () -> Void) async throws {
        guard let controller else { throw SelfTest.Failure("Missing index during \(operation)") }
        let release = DispatchSemaphore(value: 0)
        await withCheckedContinuation { (ready: CheckedContinuation<Void, Never>) in
            DispatchQueue.global(qos: .utility).async {
                controller.withStore { _ in
                    ready.resume()
                    _ = release.wait(timeout: .now() + 2)
                }
            }
        }
        let started = ContinuousClock.now
        perform()
        let elapsed = started.duration(to: .now)
        release.signal()
        guard elapsed < .milliseconds(750) else {
            throw SelfTest.Failure("\(operation) blocked the main actor for \(elapsed)")
        }
    }
}

@MainActor
enum SelfTest {
    struct Failure: Error, CustomStringConvertible {
        let description: String
        init(_ description: String) { self.description = description }
    }

    private static func verifyDetailTables() throws {
        let now = Date()
        var probes: [AllocationProbeRow] = []
        for i in 0...100 {
            let last: Date? = i == 0 ? nil : now.addingTimeInterval(Double(i))
            let next = now.addingTimeInterval(-Double(i))
            let row = AllocationProbeRow(path: "/fixture/item-\(i)", logical: UInt64(100 - i),
                                         allocated: UInt64(i), lastAttempt: last, nextAttempt: next,
                                         unreadable: i == 100)
            probes.append(row)
        }
        func ordered(_ field: AllocationProbeList.Column, ascending: Bool) -> [AllocationProbeRow] {
            AllocationProbeList.ordered(probes, by: .init(field: field, ascending: ascending))
        }
        guard ordered(.name, ascending: true) == probes,
              ordered(.logical, ascending: false) == probes,
              ordered(.allocated, ascending: false).prefix(80).last == probes[21],
              ordered(.last, ascending: false).last == probes[0],
              ordered(.last, ascending: true).first == probes[1],
              ordered(.next, ascending: true).first == probes[100],
              ordered(.status, ascending: false).first == probes[100] else {
            throw Failure("Probe sorting lost numeric, chronological or missing-value order")
        }
        let changes: [String: Int64] = ["/item-2": -90, "/item-10": 10, "/item-3": -5]
        var sort = FileListSort<ActivityBrowser.Column>(field: .magnitude, ascending: false)
        func values() -> [Int64] { ActivityBrowser.ordered(changes, by: sort).map(\.value) }
        guard values() == [-90, 10, -5] else { throw Failure("Default activity order changed") }
        sort.select(.change, ascendingFirst: false)
        guard values() == [10, -5, -90] else { throw Failure("Signed growth order") }
        sort.select(.change, ascendingFirst: false)
        guard values() == [-90, -5, 10] else { throw Failure("Signed shrinkage order") }
        sort.select(.name, ascendingFirst: true)
        guard values() == [-90, -5, 10] else { throw Failure("Activity name order") }
        print("DETAIL_SORT PASS (probe columns, pagination boundary, missing dates, signed changes and names)")
    }

    private static func verifyRapidMinimum() throws {
        guard RapidChangeThreshold.presets == [100, 250, 500, 1_000, 2_000],
              let threshold = RapidChangeThreshold(rawValue: 100),
              threshold.includes(100_000_000, direction: .growth),
              threshold.includes(-100_000_000, direction: .shrinkage),
              !threshold.includes(-100_000_000, direction: .growth),
              !threshold.includes(99_999_999, direction: .all),
              RapidChangeThreshold(rawValue: 0)?.includes(1, direction: .all) == true,
              RapidChangeThreshold(rawValue: 0)?.includes(0, direction: .all) == false,
              RapidChangeThreshold(rawValue: Int.max) == nil,
              MinimumMegabytes.parse(" 137 ") == 137,
              ["", "-1", "1.5", "1000000001", "1GB"].allSatisfy({ MinimumMegabytes.parse($0) == nil })
        else { throw Failure("Rapid change size threshold or custom input validation failed") }
        print("RAPID_MINIMUM PASS (presets, inclusive growth and shrinkage, custom input and limits)")
    }

    private static func verifyDirectoryOrdering(directory: FileMetadata) throws {
        func row(_ i: Int, size: Int64) -> SearchResult {
            let name = "item-\(i)"
            let record = directory.replacing(path: PathRules.join(directory.path, name), name: name)
            return SearchResult(metadata: record, totals: DirectoryTotals(logicalSize: size, allocatedSize: size,
                                                                          fileCount: size, directoryCount: 0))
        }
        let source = (0..<300).map { row($0, size: Int64($0)) }
        let a = SearchResult(metadata: directory.replacing(path: "/a/z", name: "z"), totals: source[1].totals)
        let b = SearchResult(metadata: directory.replacing(path: "/b/a", name: "a"), totals: source[2].totals)
        let rapid = RapidChangePage(rows: [b, a], changes: [a.id: -200, b.id: 100])
        guard b.rapidGrowthNeedsReview(3), !b.rapidGrowthNeedsReview(2),
              !a.rapidGrowthNeedsReview(-200), !SearchResult(metadata: a.metadata, totals: nil).rapidGrowthNeedsReview(1)
        else { throw Failure("Rapid growth review must require a known size below a positive change") }
        guard rapid.growth == 100, rapid.shrinkage == -200, rapid.listed == -100,
              rapid.ordered(by: .init()).rows == [a, b],
              rapid.ordered(by: .init(field: .name, ascending: true)).rows == [a, b],
              rapid.ordered(by: .init(field: .allocated, ascending: false)).rows == [b, a] else {
            throw Failure("Rapid change order lost magnitude, relative path or allocated size")
        }
        let model = IndexViewModel(snapshotURL: FileManager.default.temporaryDirectory.appendingPathComponent("rapid-order.shidx"))
        let origin = model.currentDirectoryPath
        let original = model.viewPreferences
        let presentation = DirectoryPresentation(rows: [b, source[0], a], totals: nil, uncoveredPaths: [],
                                                 changes: rapid.changes, interval: model.changeInterval,
                                                 revision: nil, order: nil)
        model.openRapidFiles(.init(directory: origin, interval: model.changeInterval, threshold: .mb500,
                                   direction: .all, depth: .smart, sort: .init(), topRow: nil, openedRow: origin, mode: .analysis))
        guard model.tableRows(for: presentation) == [a, b, source[0]] else {
            throw Failure("Temporary file list must rank large decreases before smaller increases")
        }
        model.sort(by: .change)
        guard model.tableRows(for: presentation) == [source[0], b, a] else {
            throw Failure("Temporary file list did not reverse magnitude order")
        }
        var restoredMode: DirectoryTableMode?
        model.returnToRapidChanges { restoredMode = $0.mode }
        guard restoredMode == .analysis, model.viewPreferences == original, model.rapidFileVisit == nil else {
            throw Failure("Temporary file list changed the saved directory preferences")
        }
        print("RAPID_FILE_RETURN PASS (magnitude, reverse, unchanged preferences)")
        let mapRows = SpaceMapSummary(rows: source, minimumAllocated: 0).ordered
        guard SpaceMapDetailsView.ordered(mapRows, by: .init(field: .allocated, ascending: false)) == mapRows,
              SpaceMapDetailsView.ordered(mapRows, by: .init(field: .allocated)) == source,
              SpaceMapDetailsView.ordered(mapRows, by: .init(field: .name)) == source else {
            throw Failure("Space map detail order lost sizes or natural names")
        }
        for field in [DirectorySort.name, .allocated, .logical, .files] {
            for ascending in [false, true] {
                let comparators = [field.comparator(ascending: ascending), KeyPathComparator<SearchResult>(\.metadata.path)]
                let order = DirectoryRowOrder(comparators: comparators)
                var previous = source
                let token = order.sort(&previous, previous: [], priorOrder: nil)
                guard token == order else { throw Failure("Expected a strict directory order") }
                var edited = Array(source.dropFirst(4).reversed())
                edited[0] = row(299, size: 4)
                edited.append(row(301, size: 5))
                let expected = edited.sorted(using: comparators)
                let replacements = [row(299, size: 4), row(301, size: 5)]
                let paths = Set(source.prefix(4).map(\.id) + replacements.map(\.id))
                guard order.applying(paths: paths, replacements: replacements, to: previous) == expected else {
                    throw Failure("Incremental directory rows differ for \(field)")
                }
                _ = order.sort(&edited, previous: previous, priorOrder: token)
                guard edited == expected else { throw Failure("Sparse directory sort differs for \(field)") }
            }
        }
        // Introduce equal keys, then reverse the source order. The next
        // refresh must recover the stable input order within the tied group.
        let order = DirectoryRowOrder(comparators: [DirectorySort.allocated.comparator(ascending: true)])
        var previous = source
        let token = order.sort(&previous, previous: [], priorOrder: nil)
        let equalKey = row(301, size: 3)
        guard order.applying(paths: [equalKey.id], replacements: [equalKey], to: previous) == nil else {
            throw Failure("An incremental tie needs a full directory read")
        }
        var tied = source + [equalKey]
        let expected = tied.sorted(using: order.comparators)
        let tiedToken = order.sort(&tied, previous: previous, priorOrder: token)
        guard tiedToken == nil, tied == expected else { throw Failure("Directory sort tie insertion failed") }
        var reversed = Array(tied.reversed())
        let reversedExpected = reversed.sorted(using: order.comparators)
        _ = order.sort(&reversed, previous: tied, priorOrder: tiedToken)
        guard reversed == reversedExpected else { throw Failure("Directory sort lost stable ties") }
    }

    private static func verifyDirectoryBatch() throws {
        let rows = [ItemKind.directory, .file, .symlink, .other].enumerated().map { index, kind in
            let item = FileMetadata(path: "/fixture/目录-\(index)", identity: .init(deviceID: -7, fileID: .max),
                                    physicalDeviceID: .max, kind: kind, logicalSize: 32, allocatedSize: 16,
                                    dataAllocatedSize: 12, linkCount: .max, cloneID: index == 1 ? 0 : nil,
                                    cloneReferenceCount: 3, flags: .max, extendedFlags: 42,
                                    modificationSeconds: -42, modificationNanoseconds: 33)
            return SearchResult(metadata: item, totals: index == 0 ?
                DirectoryTotals(logicalSize: 10, allocatedSize: 20, fileCount: 3, directoryCount: 4,
                                uniqueAllocatedSize: 5, freeableSize: 6) : nil)
        }
        let encoded = try JSONEncoder().encode(DailyDirectoryBatch(rows))
        let batch = try JSONDecoder().decode(DailyDirectoryBatch.self, from: encoded)
        guard try batch.unpack() == rows else { throw Failure("Directory batch changed metadata or totals") }
        var damaged = try JSONSerialization.jsonObject(with: encoded) as! [String: Any]
        for bytes in [batch.fields.dropLast(), batch.fields + Data([0])] {
            damaged["fields"] = bytes.base64EncodedString()
            let invalid = try JSONDecoder().decode(DailyDirectoryBatch.self, from: JSONSerialization.data(withJSONObject: damaged))
            guard (try? invalid.unpack()) == nil else { throw Failure("Malformed directory batch accepted") }
        }
        print("DIRECTORY_BATCH PASS (metadata, totals, truncated and trailing data)")
    }

    private static func verifyDirectorySwipeBoundaries() throws {
        let root = "/fixture"
        let parent = root + "/parent"
        let leaf = parent + "/leaf"
        let model = IndexViewModel(snapshotURL: URL(fileURLWithPath: root + "/index.shidx"))
        model.rootPath = root
        model.openDirectory(parent)
        model.openDirectory(leaf)
        model.openDirectory(root)
        model.goBack()
        guard model.currentDirectoryPath == leaf, model.nextDirectoryPath == root else {
            throw Failure("Could not reproduce a visit to the root after the deepest directory")
        }
        guard model.directorySwipeDestination(.forward) == nil,
              model.directorySwipeDestination(.back) == parent else {
            throw Failure("Swiping beyond the deepest directory offered a jump to the root")
        }
        for (direction, expected) in [(DirectorySwipeGesture.Direction.back, parent), (.back, root),
                                      (.forward, parent), (.forward, leaf)] {
            guard model.directorySwipeDestination(direction) == expected else {
                throw Failure("Directory swipe did not target the adjacent breadcrumb")
            }
            model.openDirectory(expected)
            if expected == root {
                guard model.previousDirectoryPath != nil, model.directorySwipeDestination(.back) == nil else {
                    throw Failure("Swiping beyond the root offered a previously visited directory")
                }
            }
        }
        guard model.directorySwipeDestination(.forward) == nil, !model.hasDirectoryContents else {
            throw Failure("Directory swipes ignored the final level or required loaded contents")
        }
        let jump = IndexViewModel(snapshotURL: URL(fileURLWithPath: root + "/jump.shidx"))
        jump.rootPath = root
        jump.openDirectory(leaf)
        guard jump.directorySwipeDestination(.back, usingHistory: true) == root,
              jump.directorySwipeDestination(.back) == parent else {
            throw Failure("Rapid and breadcrumb navigation did not distinguish a deep jump")
        }
        jump.followHistory(.back)
        guard jump.currentDirectoryPath == root, jump.directorySwipeDestination(.forward, usingHistory: true) == leaf,
              jump.directorySwipeDestination(.forward) == parent else {
            throw Failure("A rapid history swipe lost its forward destination")
        }
        jump.goForward()
        jump.goBack()
        jump.openDirectory(parent)
        guard jump.currentDirectoryPath == parent, !jump.canGoForward else {
            throw Failure("A new click retained the old forward branch")
        }
        print("RAPID_SWIPE_HISTORY PASS (deep jump, forward, branch, independent breadcrumbs)")
        print("DIRECTORY_SWIPE_BOUNDARIES PASS (root, deepest level and repeated visits)")
    }

    private static func verifyDaemonRegistration() throws {
        for old in [SMAppService.Status.notRegistered, .notFound, .enabled, .requiresApproval] {
            var status = old
            var calls = 0
            for _ in 0..<2 {
                try DailyConnection.ensureDaemon(status: { status }) {
                    calls += 1
                    status = .enabled
                }
            }
            guard calls == (old == .notRegistered || old == .notFound ? 1 : 0) else {
                throw Failure("Unexpected daemon registration count")
            }
        }
        var waiting = false
        try DailyConnection.ensureDaemon(status: { waiting ? .requiresApproval : .notRegistered }) {
            waiting = true
            throw ServiceFailure.disconnected
        }
        guard waiting else { throw Failure("Expected pending administrator approval") }
        do {
            try DailyConnection.ensureDaemon(status: { .notRegistered }) { throw ServiceFailure.disconnected }
            throw Failure("Registration failure was ignored")
        } catch ServiceFailure.disconnected {}
        print("DAEMON_REGISTRATION PASS (upgrade, already active, pending, error)")
    }

    static func run() async throws {
        try verifyDaemonRegistration()
        try await verifyMonitoringLocations()
        try verifyByteLabels()
        try verifyDirectoryBatch()
        try verifyDirectorySwipeBoundaries()
        try VolumeHistory.verifyPersistence()
        try CapacityReconciliation.verify()
        try AllocationProbes.verifyRoundBudget()
        try SpaceMapSummary.verifyMinimumSize()
        try await IndexViewModel.verifyLargeDirectoryConfirmation()
        try IndexViewModel.verifyRestrictedCounts()
        try RestrictedGuidance.verifyRouting()
        try FileColumnWidths.verify()
        try verifyDetailTables()
        try verifyRapidMinimum()
        var swipe = DirectorySwipeGesture()
        swipe.add(horizontal: 2, vertical: 5, naturalScrolling: true)
        swipe.add(horizontal: 13, vertical: 3, naturalScrolling: true)
        guard swipe.displacement == 15, swipe.direction == nil else {
            throw Failure("A short swipe should move the panel without navigating")
        }
        swipe.add(horizontal: 14, vertical: 2, naturalScrolling: true)
        guard swipe.displacement == 29, swipe.direction == .back else {
            throw Failure("A horizontal swipe with a diagonal start was missed")
        }
        swipe.add(horizontal: -21, vertical: 0, naturalScrolling: true)
        guard swipe.displacement == 0, swipe.direction == nil else { throw Failure("Reversing a swipe did not cancel navigation") }
        var forward = DirectorySwipeGesture()
        forward.add(horizontal: 32, vertical: 4, naturalScrolling: false)
        guard forward.direction == .forward else { throw Failure("Swipe direction depended on natural scrolling") }
        var vertical = DirectorySwipeGesture()
        vertical.add(horizontal: 28, vertical: 35, naturalScrolling: true)
        vertical.add(horizontal: 90, vertical: -12, naturalScrolling: true)
        guard vertical.displacement == 0, vertical.direction == nil else {
            throw Failure("Vertical scrolling moved the directory panel")
        }
        var diagonal = DirectorySwipeGesture()
        diagonal.add(horizontal: 35, vertical: 1, naturalScrolling: true)
        diagonal.add(horizontal: 3, vertical: 50, naturalScrolling: true)
        guard diagonal.displacement == 38, diagonal.direction == .back else {
            throw Failure("A vertical drift cancelled a horizontal swipe")
        }
        let frames: [DashboardPane: CGRect] = [
            .map: CGRect(x: 0, y: 0, width: 300, height: 420),
            .changes: CGRect(x: 308, y: 0, width: 240, height: 230),
            .directory: CGRect(x: 308, y: 238, width: 240, height: 182)
        ]
        for (pane, frame) in frames {
            guard DashboardSwipeInput.pane(at: CGPoint(x: frame.midX, y: frame.midY), frames: frames) == pane else {
                throw Failure("Swipe did not route to its starting panel")
            }
        }
        let divider = CGPoint(x: 304, y: 110)
        let overlap: [DashboardPane: CGRect] = [.map: frames[.map]!, .changes: frames[.map]!]
        guard DashboardSwipeInput.pane(at: divider, frames: frames) == nil,
              DashboardSwipeInput.pane(at: CGPoint(x: 150, y: 100), frames: overlap) == nil else {
            throw Failure("A gesture in a divider or an ambiguous panel range was accepted")
        }
        let router = DashboardSwipeInput.Region()
        var routed: [DashboardSwipeEvent] = []
        router.report = { routed.append($0) }
        router.route(phase: .began, startingIn: .changes, horizontal: 2, vertical: 0, naturalScrolling: true)
        router.route(phase: .changed, startingIn: .map, horizontal: 40, vertical: 0, naturalScrolling: true)
        router.route(phase: .ended, startingIn: .directory, horizontal: 0, vertical: 0, naturalScrolling: true)
        guard routed.isEmpty else { throw Failure("Chart swipes entered directory navigation") }
        let verticalStart = router.route(phase: .began, startingIn: .directory, horizontal: 0, vertical: 12, naturalScrolling: true)
        let verticalDrift = router.route(phase: .changed, startingIn: .directory, horizontal: 36, vertical: 1, naturalScrolling: true)
        router.route(phase: .ended, startingIn: nil, horizontal: 0, vertical: 0, naturalScrolling: true)
        guard !verticalStart, !verticalDrift, routed.isEmpty else {
            throw Failure("Vertical scrolling activated a page preview")
        }
        router.route(phase: .began, startingIn: .map, horizontal: 2, vertical: 0, naturalScrolling: true)
        let claimed = router.route(phase: .changed, startingIn: .changes, horizontal: 40, vertical: 0, naturalScrolling: true)
        let finished = router.route(phase: .ended, startingIn: .directory, horizontal: 0, vertical: 0, naturalScrolling: true)
        guard claimed, finished, routed.count == 3, case .began? = routed.first?.update,
              routed.allSatisfy({ $0.pane == .map }),
              routed.contains(where: { if case .moved(42) = $0.update { true } else { false } }),
              case .ended(.back)? = routed.last?.update else {
            throw Failure("A swipe stopped belonging to the panel where it began")
        }
        var horizontalChartScroll = TrendScrollIntent()
        var verticalChartScroll = TrendScrollIntent()
        guard horizontalChartScroll.advance(horizontal: 2, vertical: 3) == nil,
              horizontalChartScroll.advance(horizontal: 15, vertical: 1) == 17,
              horizontalChartScroll.advance(horizontal: -8, vertical: 20) == -8,
              verticalChartScroll.advance(horizontal: 1, vertical: 7) == nil,
              verticalChartScroll.advance(horizontal: 20, vertical: 0) == nil else {
            throw Failure("Chart scrolling did not lock horizontal and vertical gestures separately")
        }
        let liveEnd = Date(timeIntervalSince1970: 360_000)
        let liveRange = (liveEnd - 60)...liveEnd
        let earliest = liveEnd - 3600
        var viewport = TrendViewport()
        viewport.pan(0.5, live: liveRange, earliest: earliest)
        guard viewport.historical == (liveEnd - 90)...(liveEnd - 30) else { throw Failure("The chart did not pan into history") }
        viewport.zoom(by: 2, anchor: 0.25, live: liveRange, earliest: earliest)
        let zoomed = (liveEnd - 82.5)...(liveEnd - 52.5)
        guard viewport.window(live: (liveEnd - 55)...(liveEnd + 5), earliest: earliest) == zoomed else {
            throw Failure("The chart zoom moved its anchor or resumed following new live samples")
        }
        viewport.pan(1000, live: liveRange, earliest: earliest)
        guard viewport.historical == earliest...(earliest + 30) else { throw Failure("The chart panned past retained history") }
        viewport.reset()
        guard viewport.window(live: liveRange, earliest: earliest) == nil else { throw Failure("The chart did not resume live tracking") }
        print("TREND_NAVIGATION PASS (pan, anchored zoom, history bounds, live reset and scroll axes)")
        let probeCases: [([Int32], DiskAccessStatus)] = [
            ([0, ENOENT], .granted), ([ENOENT, ENOENT], .inconclusive),
            ([0, EIO], .inconclusive), ([EIO, 0], .inconclusive),
            ([0, EPERM], .denied), ([EACCES], .denied)
        ]
        for (codes, expected) in probeCases {
            var iterator = codes.makeIterator()
            let actual = DiskAccessSettings.probe(paths: codes.map { _ in "/fixture" }) { _ in iterator.next()! }
            guard actual == expected else { throw Failure("Unexpected protected-file probe result") }
        }
        guard DiskAccessSettings.openProtectedFile("/") != 0 else { throw Failure("A directory cannot verify protected-file access") }

        var sparseTracker = ChangeTracker(minimumSampleInterval: 60, maximumSamples: 10_080, maximumAge: 604_800, sparseDirectories: true)
        let start = Date()
        sparseTracker.record(ChangeSample(date: start, allocatedSize: 300, directories: ["a": 100, "b": 200]))
        sparseTracker.record(ChangeSample(date: start.addingTimeInterval(61), allocatedSize: 150, directories: ["a": 150]))
        guard sparseTracker.storedSamples.last?.directories == ["a": 150, "b": -1],
              sparseTracker.netChange(for: .session, now: start.addingTimeInterval(61)) == -150,
              sparseTracker.directoryChanges(for: .session, now: start.addingTimeInterval(61)) == ["a": 50] else {
            throw Failure("SpaceHelperApp sparse history self-test failed")
        }
        var prunedTracker = ChangeTracker(minimumSampleInterval: 0, maximumSamples: 2, sparseDirectories: true)
        prunedTracker.record(ChangeSample(date: start, allocatedSize: 300, directories: ["a": 100, "b": 200]))
        prunedTracker.record(ChangeSample(date: start.addingTimeInterval(1), allocatedSize: 350, directories: ["a": 150, "b": 200]))
        prunedTracker.record(ChangeSample(date: start.addingTimeInterval(2), allocatedSize: 350, directories: ["a": 150, "b": 200]))
        guard prunedTracker.storedSamples.first?.directories == ["a": 150, "b": 200],
              prunedTracker.directoryChanges(for: .session, now: start.addingTimeInterval(2)) == ["a": 50, "b": 0] else {
            throw Failure("SpaceHelperApp sparse history pruning self-test failed: samples=\(prunedTracker.storedSamples) changes=\(prunedTracker.directoryChanges(for: .session, now: start.addingTimeInterval(2)))")
        }
        var steady = ChangeTracker()
        for second in 0...120 {
            steady.record(ChangeSample(date: start.addingTimeInterval(Double(second)), allocatedSize: Int64(second * 4096), directories: [:]))
        }
        guard steady.netChange(for: .minute, now: start.addingTimeInterval(120)) == 245_760,
              steady.ratePerSecond(now: start.addingTimeInterval(120)) == 4096,
              steady.ratePerSecond(now: start.addingTimeInterval(180)) == 0 else {
            throw Failure("SpaceHelperApp rolling minute self-test failed")
        }
        let highlights = ChangeView.highlights(["e": -1, "c": -2, "d": -2, "z": 6, "a": 5, "b": 5, "zero": 0])
        guard highlights.map(\.path) == ["z", "a", "d", "c"] else { throw Failure("Changed extrema ordering") }
        var partial = CalibrationJournal()
        for day in [0, 3, 6] {
            let date = start.addingTimeInterval(Double(day * 86_400))
            guard partial.fullDue(at: date, interval: 259200) else { throw Failure("Partial calibration never retries") }
            partial.recordPartial(date: date, baseDays: 3)
            guard partial.lastFullCalibrationDate == nil, !partial.fullDue(at: date + 300, interval: 259200) else {
                throw Failure("Partial calibration advanced the full watermark or retried too soon")
            }
        }
        var journal = CalibrationJournal()
        journal.recordFull(previousAllocated: 100, currentAllocated: 100, baseDays: 3, date: start)
        guard journal.nextFullCalibrationDate == start.addingTimeInterval(3 * 86_400) else {
            throw Failure("SpaceHelperApp initial calibration schedule self-test failed")
        }
        journal.recordFull(previousAllocated: 100, currentAllocated: 100, baseDays: 3, date: start)
        guard journal.nextFullCalibrationDate == start.addingTimeInterval(6 * 86_400) else {
            throw Failure("SpaceHelperApp calibration extension self-test failed")
        }
        journal.recordFull(previousAllocated: 100, currentAllocated: 200_000_000, baseDays: 6, date: start)
        guard journal.nextFullCalibrationDate == start.addingTimeInterval(3 * 86_400) else {
            throw Failure("SpaceHelperApp calibration shortening self-test failed")
        }
        let workspace = FileManager.default.temporaryDirectory.appendingPathComponent("space-helper-app-selftest-\(UUID().uuidString)")
        let root = workspace.appendingPathComponent("fixture")
        let snapshotURL = workspace.appendingPathComponent("index.shidx")
        defer { try? FileManager.default.removeItem(at: workspace) }
        try FileManager.default.createDirectory(at: root.appendingPathComponent("folder"), withIntermediateDirectories: true)
        try Data("alpha".utf8).write(to: root.appendingPathComponent("alpha.txt"))
        try Data("beta".utf8).write(to: root.appendingPathComponent("folder/beta.bin"))
        let model = IndexViewModel(snapshotURL: snapshotURL, calibrationInterval: .infinity)
        defer { model.prepareForTermination() }
        model.rootPath = root.path
        model.startMonitoring()
        guard model.isStarting, !model.canStartMonitoring, !model.canStopMonitoring,
              model.statusText == "正在初始化索引" else {
            throw Failure("Start did not immediately lock the monitoring button and publish its status")
        }
        model.startMonitoring()
        model.query = "alpha"
        model.refresh()
        await model.waitForContent()
        guard model.recordsCount == 4,
              model.results.count == 1,
              model.results.first?.metadata.name == "alpha.txt",
              model.isMonitoring, model.canStopMonitoring, !model.isStarting,
              model.lastQueryDurationMilliseconds > 0,
              model.lastQueryEndToEndMilliseconds >= model.lastQueryDurationMilliseconds,
              model.lastCalibrationDate != nil,
              model.errorMessage == nil else {
            throw Failure("SpaceHelperApp search self-test failed")
        }
        let searchResultCount = model.results.count

        model.query = ""
        model.refresh()
        guard await wait(until: { !model.isLoading && model.results.count == 2 }),
              let folder = model.results.first(where: { $0.metadata.name == "folder" }) else {
            throw Failure("SpaceHelperApp directory listing self-test failed")
        }
        try verifyDirectoryOrdering(directory: folder.metadata)
        let fullPage = try await model.readForClient(.init(op: .page), directory: folder.id, response: DailyResponse())
        let rowsOnly = try await model.readForClient(.init(op: .page, omitPageHistory: true), directory: folder.id,
                                                     response: DailyResponse())
        let deferredReport = try await model.readForClient(.init(op: .activity), directory: folder.id,
                                                           response: DailyResponse())
        guard rowsOnly.rows?.map(\.id) == [folder.id + "/beta.bin"],
              rowsOnly.rows == fullPage.rows, rowsOnly.directoryTotals == fullPage.directoryTotals,
              rowsOnly.history == nil, let history = fullPage.history, let deferredHistory = deferredReport.history,
              history.net == deferredHistory.net, history.children == deferredHistory.children else {
            throw Failure("Daily directory rows and deferred history disagree with the combined page")
        }
        guard let upcoming = await model.prepareSwipe(to: folder.id),
              upcoming.content.rows.map(\.metadata.name) == ["beta.bin"],
              model.currentDirectoryPath == root.path, model.results.contains(folder),
              model.directoryPresentation(for: folder.id) == nil else {
            throw Failure("Preparing an uncached swipe changed the current directory")
        }
        model.open(folder)
        guard model.currentDirectoryPath == folder.id, model.canGoBack, model.results.isEmpty,
              !model.hasDirectoryContents else {
            throw Failure("An uncached directory did not navigate immediately with its own loading state")
        }
        model.goBack()
        guard model.currentDirectoryPath == root.path, model.canGoForward,
              model.hasDirectoryContents, model.results.contains(folder) else {
            throw Failure("Back navigation waited for a read or hid an available snapshot")
        }
        model.goBack()
        guard model.currentDirectoryPath == root.path else { throw Failure("Back wrapped at the first page") }
        model.goForward()
        model.goForward()
        guard model.currentDirectoryPath == folder.id, !model.canGoForward else {
            throw Failure("Forward navigation waited for data or wrapped at the last page")
        }
        guard await wait(until: { !model.isLoading && model.currentDirectoryPath == folder.metadata.path }),
              model.results.map(\.metadata.name) == ["beta.bin"] else {
            throw Failure("SpaceHelperApp directory navigation self-test failed")
        }
        let browseResultCount = model.results.count
        guard model.canGoBack, !model.canGoForward else { throw Failure("Missing initial back history") }
        model.goBack()
        guard await wait(until: { model.canGoForward }), model.currentDirectoryPath == root.path, !model.canGoBack else {
            throw Failure("Back navigation did not restore the root")
        }
        model.goForward()
        guard model.canGoBack, model.currentDirectoryPath == folder.id, !model.canGoForward,
              model.results.map(\.metadata.name) == ["beta.bin"] else {
            throw Failure("Forward navigation did not restore the folder")
        }
        model.goBack()
        guard await wait(until: { model.canGoForward }) else { throw Failure("Missing forward history") }
        model.openDirectory(folder.id)
        guard await wait(until: { model.canGoBack }), !model.canGoForward else {
            throw Failure("Opening a directory did not discard the forward branch")
        }
        model.goToParent()
        guard await wait(until: { !model.isLoading && model.currentDirectoryPath == root.path && model.results.count == 2 }) else {
            throw Failure("SpaceHelperApp parent navigation self-test failed")
        }
        guard model.mapSummary(minimumAllocated: .max).visible.isEmpty,
              model.mapSummary(minimumAllocated: 0).visible.count == 2 else {
            throw Failure("Changing the map minimum reused the previous filter")
        }
        let mapUpdates = ChangeCount { _ = model.mapSummary(minimumAllocated: 0) }
        try Data("gamma".utf8).write(to: root.appendingPathComponent("gamma.txt"))
        guard await wait(until: { model.recordsCount == 5 && model.sessionChangeBytes > 0 && model.directoryChanges[root.appendingPathComponent("gamma.txt").path] != nil && model.directoryTrend != nil }),
              model.availableCapacity > 0 else {
            throw Failure("SpaceHelperApp change tracking self-test failed: records=\(model.recordsCount) session=\(model.sessionChangeBytes) changes=\(model.directoryChanges) trend=\(model.directoryTrend?.points.count ?? 0) capacity=\(model.availableCapacity)")
        }

        guard mapUpdates.count > 0, model.mapSummary(minimumAllocated: 0).ordered.count == 3 else {
            throw Failure("A warm map summary missed a directory change")
        }

        model.openDirectory(folder.id)
        guard let destination = await model.prepareSwipe(to: root.path), destination.report.trend != nil else {
            throw Failure("Missing trend for prepared parent page")
        }
        let trendUpdates = ChangeCount { _ = model.directoryTrend }
        let rowUpdates = ChangeCount { _ = model.results }
        model.openPreparedDirectory(destination)
        // Clearing and refilling either nonempty value would require two writes.
        guard trendUpdates.count <= 1, rowUpdates.count <= 1, model.directoryTrend == destination.report.trend,
              model.currentDirectoryPath == root.path, model.results.count == 3,
              model.currentDirectoryTotals == destination.content.totals,
              model.directoryChanges == destination.report.children else {
            throw Failure("Swipe published a blank or mismatched dashboard before the destination was ready")
        }
        print("SWIPE_PRESENTATION PASS (uncached preparation, rows and trend committed together)")
        for query in ["missing", "beta", "alpha"] {
            model.query = query
            model.refresh()
        }
        guard await wait(until: { !model.isLoading && model.results.map(\.metadata.name) == ["alpha.txt"] }) else {
            throw Failure("SpaceHelperApp stale query self-test failed")
        }
        try? await Task.sleep(for: .milliseconds(200))
        guard model.results.map(\.metadata.name) == ["alpha.txt"] else {
            throw Failure("SpaceHelperApp applied a stale query result")
        }
        model.calibrate()
        guard await wait(until: { !model.isCalibrating && model.statusText == "校准完成" }),
              model.lastCalibrationDurationMilliseconds > 0,
              model.lastCalibrationDate != nil,
              model.results.map(\.metadata.name) == ["alpha.txt"] else {
            throw Failure("SpaceHelperApp calibration self-test failed")
        }
        model.query = ""
        model.refresh()
        guard await wait(until: { !model.isLoading && model.results.count == 3 }),
              let folder = model.results.first(where: { $0.metadata.name == "folder" }) else {
            throw Failure("SpaceHelperApp local calibration listing self-test failed")
        }
        model.open(folder)
        guard await wait(until: { !model.isLoading && model.currentDirectoryPath == folder.metadata.path }) else {
            throw Failure("SpaceHelperApp local calibration navigation self-test failed")
        }
        model.calibrateCurrentDirectory()
        guard await wait(until: { !model.isCalibrating && model.statusText == "校准完成" }),
              model.lastLocalCalibrationDate != nil,
              model.lastCalibrationDirectoryCount > 0 else {
            throw Failure("SpaceHelperApp local calibration self-test failed")
        }
        var presentationStatus = MonitoringStatus()
        guard InterfaceLanguage.simplifiedChinese.text(IndexViewModel.monitoringStatusMessage(for: presentationStatus)) == "正在补齐变化" else {
            throw Failure("SpaceHelperApp queue status presentation self-test failed")
        }
        presentationStatus.eventQueueCaughtUp = true
        guard InterfaceLanguage.simplifiedChinese.text(IndexViewModel.monitoringStatusMessage(for: presentationStatus)) == "监控中" else {
            throw Failure("SpaceHelperApp caught-up presentation self-test failed")
        }
        presentationStatus.totalIssueCount = 12
        presentationStatus.hasIncompleteSubtrees = true
        guard InterfaceLanguage.simplifiedChinese.text(IndexViewModel.monitoringStatusMessage(for: presentationStatus)) == "监控中 · 12 个路径未覆盖",
              IndexViewModel.indexedSpaceDetail(issueCount: 12, hasIncompleteSubtrees: true) == "按路径 · 12 个路径未覆盖" else {
            throw Failure("SpaceHelperApp incomplete coverage presentation self-test failed")
        }
        presentationStatus.eventQueueCaughtUp = false
        guard InterfaceLanguage.simplifiedChinese.text(IndexViewModel.monitoringStatusMessage(for: presentationStatus)) == "补扫中 · 12 个路径未覆盖" else {
            throw Failure("SpaceHelperApp rescan status presentation self-test failed")
        }
        presentationStatus.isWaitingForStartupHistory = true
        guard InterfaceLanguage.simplifiedChinese.text(IndexViewModel.monitoringStatusMessage(for: presentationStatus)) == "正在核对启动历史",
              InterfaceLanguage.english.text(IndexViewModel.monitoringStatusMessage(for: presentationStatus)) == "Verifying Startup History" else {
            throw Failure("SpaceHelperApp startup history status presentation self-test failed")
        }
        let summary = "SELFTEST records=\(model.recordsCount) results=\(searchResultCount) monitoring=\(model.isMonitoring) browse=\(browseResultCount)"

        model.stopMonitoring()
        guard await wait(until: { !model.isStopping }), model.results.isEmpty else {
            throw Failure("SpaceHelperApp stop self-test failed")
        }
        model.startMonitoring()
        guard await wait(until: { !model.isLoading && model.recordsCount == 5 && model.results.count == 3 }),
              model.lastCalibrationDate != nil,
              model.lastLocalCalibrationDate != nil else {
            throw Failure("SpaceHelperApp snapshot restart self-test failed: records=\(model.recordsCount) results=\(model.results.map(\.metadata.name)) loading=\(model.isLoading) calibration=\(String(describing: model.lastCalibrationDate)) error=\(String(describing: model.errorMessage))")
        }
        model.changeInterval = .day
        guard await wait(until: { model.directoryTrend != nil }) else {
            throw Failure("SpaceHelperApp persistent history self-test failed")
        }
        model.changeInterval = .minute
        try await model.checkHistoryResponsiveness()
        guard await wait(until: { !model.isStopping }) else {
            throw Failure("SpaceHelperApp final stop self-test failed")
        }
        try await verifyCalibrationRestore(snapshotURL: snapshotURL, root: root)
        try Data("broken".utf8).write(to: snapshotURL)
        let historyURL = ChangeHistoryStore.activityURL(for: snapshotURL)
        try Data("broken".utf8).write(to: historyURL)
        model.startMonitoring()
        guard await wait(until: { !model.isLoading && model.recordsCount == 5 && model.results.count == 3 }) else {
            throw Failure("SpaceHelperApp corrupt snapshot recovery self-test failed")
        }
        model.stopMonitoring()
        guard await wait(until: { !model.isStopping }) else {
            throw Failure("SpaceHelperApp corrupt snapshot stop self-test failed")
        }
        try await runCatalogTest(firstRoot: root)
        print(summary)
    }

    private static func verifyByteLabels() throws {
        let sizes: [Int64] = [.min, -1, 0, 1, 999, 1_000, 1_024, 999_999, 1_000_000, 1 << 40, .max]
        for pass in 0...1 {
            for size in sizes {
                for language in InterfaceLanguage.allCases {
                    let style = ByteCountFormatStyle(style: .file, spellsOutZero: false).locale(language.locale)
                    let first = language.bytes(size)
                    guard first == max(0, size).formatted(style), language.bytes(size) == first else {
                        throw Failure("Cached capacity label differs from the system formatter")
                    }
                }
            }
            if pass == 0 {
                for i in 1...520 {
                    for language in InterfaceLanguage.allCases { _ = language.bytes(Int64(i * 4_096)) }
                }
            }
        }
        print("BYTE_LABELS PASS (language, size boundaries and eviction)")
    }

    private static func verifyCalibrationRestore(snapshotURL: URL, root: URL) async throws {
        let now = Date()
        let old = now.addingTimeInterval(-4 * 86_400)
        var status = MonitoringStatus()
        status.isWatching = true
        status.lastCalibrationDate = old
        var journal = CalibrationJournal()
        guard journal.restorableFullDate(from: status, at: now) == nil else {
            throw Failure("An index still replaying events established a calibration baseline")
        }
        status.isCaughtUp = true
        status.eventQueueCaughtUp = true
        for invalid in [nil, now.addingTimeInterval(60)] {
            status.lastCalibrationDate = invalid
            guard journal.restorableFullDate(from: status, at: now) == nil else {
                throw Failure("A missing or future date postponed a calibration")
            }
        }
        status.lastCalibrationDate = old
        for flag in [\MonitoringStatus.isWaitingForStartupHistory, \.hasIncompleteSubtrees, \.isRebuilding] {
            status[keyPath: flag] = true
            guard journal.restorableFullDate(from: status, at: now) == nil else {
                throw Failure("An unverified calibration baseline was accepted")
            }
            status[keyPath: flag] = false
        }
        guard let date = journal.restorableFullDate(from: status, at: now), date == old else {
            throw Failure("Lost the original snapshot calibration date")
        }
        journal.recordFull(previousAllocated: 1, currentAllocated: 1, baseDays: 3, date: date)
        guard journal.fullDue(at: now, interval: 259_200),
              journal.restorableFullDate(from: status, at: now) == nil,
              CalibrationJournal(lastPartialCalibrationDate: now).restorableFullDate(from: status, at: now) == nil,
              CalibrationJournal(nextFullCalibrationDate: now).restorableFullDate(from: status, at: now) == nil else {
            throw Failure("Restoring a baseline displaced an existing or overdue calibration")
        }

        // Reopen a current checkpoint with no scheduling journal and automatic calibration enabled.
        let url = snapshotURL.deletingLastPathComponent().appendingPathComponent("without-journal.shidx")
        let snapshots = SnapshotStore()
        try snapshots.save(snapshots.load(from: snapshotURL, expectedRoot: root.path), to: url)
        let saved = try snapshots.load(from: url, expectedRoot: root.path)
        let restored = IndexViewModel(snapshotURL: url)
        defer { restored.prepareForTermination() }
        restored.rootPath = root.path
        restored.startMonitoring()
        guard let original = snapshots.store(from: saved).lastCalibrationDate,
              await wait(until: { !restored.isLoading && restored.nextFullCalibrationDate != nil }),
              restored.nextFullCalibrationDate == original.addingTimeInterval(3 * 86_400),
              restored.lastCalibrationDate == original, !restored.isCalibrating,
              restored.lastCalibrationDirectoryCount == 0 else {
            throw Failure("Opening a recent snapshot without its journal triggered another full scan")
        }
        print("CALIBRATION_RESTORE PASS (history, coverage, retries, overdue and missing journal)")
    }

    private static func verifyHistoryCheckpoints(in folder: URL) throws {
        let url = folder.appendingPathComponent("history.activity.json")
        let recent = ChangeHistoryStore.recentURL(for: url)
        let writer = ChangeHistoryStore.Writer()
        let now = Date(timeIntervalSince1970: 360_030)
        let activity = SpaceActivity(root: "/r", now: now)
        for i in 1...24 {
            activity.importLegacy(path: "/r", delta: 10, date: now - Double(i * 3600))
        }
        let revision = activity.persistenceRevision
        func archive(_ time: Date) -> ActivityArchive {
            activity.archive(scope: ["volume"], eventID: 1, records: 1, allocated: 240, now: time)
        }
        try writer.save(archive(now), to: url, periodic: true)
        let original = try Data(contentsOf: url)
        _ = activity.report(directory: "/r", interval: 60, now: now)
        guard activity.persistenceRevision == revision else { throw Failure("Browsing dirtied activity") }
        activity.importLegacy(path: "/r", delta: 5, date: now)
        try writer.save(archive(now + 1), to: url, periodic: true)
        let tail = try Data(contentsOf: recent)
        guard try Data(contentsOf: url) == original, tail.count < original.count,
              let combined = ChangeHistoryStore.load(from: url)?.activity else { throw Failure("Activity checkpoint rewrote closed hours") }
        func total(_ saved: ActivityArchive) -> Int64 {
            let copy = SpaceActivity(root: "/r", now: now + 10)
            copy.restore(saved, scope: ["volume"], eventID: 1, records: 1, allocated: 240)
            return copy.report(directory: "/r", interval: 172800, now: now + 10).net
        }
        guard total(combined) == 245 else { throw Failure("Activity lost sealed hours") }
        try Data("invalid".utf8).write(to: recent)
        guard let fallback = ChangeHistoryStore.load(from: url)?.activity, total(fallback) == 240 else {
            throw Failure("Bad activity tail corrupted the base")
        }
        try writer.save(archive(now + 3600), to: url, periodic: true)
        guard !FileManager.default.fileExists(atPath: recent.path) else { throw Failure("Hour rollover retained the old tail") }
        try writer.save(archive(now + 3601), to: url, periodic: false)
        try tail.write(to: recent)
        guard let final = ChangeHistoryStore.load(from: url)?.activity, final.hour == archive(now + 3601).hour else {
            throw Failure("Stale tail shadowed final history")
        }
        ChangeHistoryStore.delete(at: url)
        guard !FileManager.default.fileExists(atPath: recent.path) else { throw Failure("Activity tail not cleared") }
        print("HISTORY_CHECKPOINT PASS base=\(original.count) recent=\(tail.count)")
    }

    private static func verifyMonitoringLocations() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("space-helper-scopes-\(UUID())")
            .resolvingSymlinksInPath()
        let settings = folder.appendingPathComponent("state/settings.json")
        let legacySettings = folder.appendingPathComponent("legacy/settings.json")
        let parent = folder.appendingPathComponent("project")
        let child = parent.appendingPathComponent("ui")
        let second = folder.appendingPathComponent("notes")
        let outside = folder.appendingPathComponent("ignored")
        defer { try? FileManager.default.removeItem(at: folder) }
        for directory in [child, second, outside] {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            try Data("example".utf8).write(to: directory.appendingPathComponent("file"))
        }
        try FileManager.default.createDirectory(at: legacySettings.deletingLastPathComponent(), withIntermediateDirectories: true)
        try verifyHistoryCheckpoints(in: folder)
        let rootID = UUID()
        let oldSettings: [String: Any] = [
            "locations": [
                ["id": rootID.uuidString, "path": "/", "kind": "startupVolume", "isEnabled": true, "excludedPaths": []],
                ["id": UUID().uuidString, "path": outside.path, "kind": "customDirectory", "isEnabled": true, "excludedPaths": []]
            ],
            "selectedID": rootID.uuidString, "activeIDs": [rootID.uuidString],
            "showWindowAtLaunch": true, "calibrationMinutes": 4320, "historyRetentionDays": 7
        ]
        try JSONSerialization.data(withJSONObject: oldSettings).write(to: legacySettings)
        let legacy = MonitoringCatalog(settingsURL: legacySettings, migrateLegacyDefaults: false,
                                       diskAccessProbe: { .denied }, mountedDisks: { [.startup] })
        defer { legacy.prepareForTermination() }
        guard legacy.fileMonitoringRequested, legacy.enabledFileLocations.map(\.id) == [rootID],
              legacy.selectedID == rootID, legacy.selectedModel.rootPath == "/",
              legacy.mountedDiskLocations.map(\.id) == [MountedDisk.startup.location.id],
              legacy.fileLocations.count == 2 else {
            throw Failure("Legacy monitoring lost the root index identity or enabled an idle location")
        }
        let copiedSettings = legacySettings.deletingLastPathComponent().appendingPathComponent("future.json")
        var future = oldSettings
        future["interfaceScale"] = 107
        try JSONSerialization.data(withJSONObject: future).write(to: copiedSettings)
        let compatible = MonitoringCatalog(settingsURL: copiedSettings, migrateLegacyDefaults: false,
                                           diskAccessProbe: { .denied }, mountedDisks: { [.startup] })
        compatible.appearance = .dark
        compatible.prepareForTermination()
        let saved = try JSONSerialization.jsonObject(with: Data(contentsOf: copiedSettings)) as? [String: Any]
        guard compatible.interfaceScale == .actual, (saved?["locations"] as? [Any])?.count == 2 else {
            throw Failure("An unsupported display preference erased the monitoring locations")
        }
        let broken = Data("{".utf8)
        try broken.write(to: copiedSettings)
        let protected = MonitoringCatalog(settingsURL: copiedSettings, migrateLegacyDefaults: false,
                                          diskAccessProbe: { .denied }, mountedDisks: { [.startup] })
        protected.appearance = .dark
        protected.prepareForTermination()
        guard try Data(contentsOf: copiedSettings) == broken else { throw Failure("Unreadable settings were overwritten") }

        var probes = 0
        var access = DiskAccessStatus.granted
        var mounted = [MountedDisk.startup]
        let catalog = MonitoringCatalog(settingsURL: settings, migrateLegacyDefaults: false, diskAccessProbe: {
            probes += 1
            return access
        }, mountedDisks: { mounted })
        defer { catalog.prepareForTermination() }
        let automaticDiskID = catalog.selectedID
        guard catalog.fileLocations.isEmpty, catalog.selectedLocation.kind == .startupVolume,
              catalog.currentModel?.isMonitoring == false, catalog.currentModel?.totalCapacity ?? 0 > 0,
              !catalog.startFolderMonitoring(), probes == 0,
              !FileManager.default.fileExists(atPath: catalog.snapshotURL(for: automaticDiskID).path),
              await wait(until: { !catalog.volumeHistory.reports.isEmpty }) else {
            throw Failure("Automatic disk information required file access or did not report capacity")
        }
        let removable = MountedDisk(path: outside.path, name: "Test Disk", volumeUUID: "temporary-disk")
        mounted.append(removable)
        catalog.refreshMountedDisks()
        guard catalog.mountedDiskLocations.contains(where: { $0.id == removable.location.id }), catalog.fileLocations.isEmpty else {
            throw Failure("Newly mounted disks did not appear separately from file locations")
        }
        catalog.select(removable.location.id)
        guard catalog.selectedID == automaticDiskID else {
            throw Failure("The monitoring location selector accepted a disk")
        }
        catalog.statusItemPreferences.selectedIcon = .ring
        catalog.statusItemPreferences.display = .iconOnly
        catalog.statusItemPreferences.diskID = removable.location.id
        guard catalog.statusItemReadings.usage != nil else {
            throw Failure("The ring did not read the selected mounted disk")
        }
        mounted.removeLast()
        catalog.refreshMountedDisks()
        guard catalog.statusItemReadings.usage == nil else {
            throw Failure("An unmounted disk was silently replaced by startup disk readings")
        }
        catalog.statusItemPreferences = StatusItemPreferences()
        guard catalog.selectedID == automaticDiskID, catalog.model(for: removable.location.id) == nil else {
            throw Failure("Removing a discovered disk did not restore the startup disk selection")
        }
        let parentID = try catalog.addLocation(path: parent.path, name: "开发", selectAfterAdding: false)
        guard catalog.selectedID == parentID else {
            throw Failure("The first folder added in settings did not replace the disk overview")
        }
        catalog.setLocationEnabled(false, id: parentID)
        guard catalog.selectedID == automaticDiskID else {
            throw Failure("Disabling the last folder did not restore the disk overview")
        }
        catalog.setLocationEnabled(true, id: parentID)
        guard catalog.selectedID == parentID else {
            throw Failure("Re-enabling the only folder did not restore its dashboard")
        }
        let childID = try catalog.addLocation(path: child.path, name: "界面项目")
        let secondID = try catalog.addLocation(path: second.path)
        catalog.setLocationEnabled(false, id: secondID)
        catalog.select(automaticDiskID)
        guard catalog.selectedID == parentID, catalog.enabledFileLocations.map(\.id) == [parentID, childID],
              let first = catalog.model(for: parentID), let nested = catalog.model(for: childID),
              let disabled = catalog.model(for: secondID), !first.isMonitoring,
              catalog.startFolderMonitoring(), probes == 1 else {
            throw Failure("Global monitoring did not start with an enabled folder selected")
        }
        catalog.select(childID)
        guard catalog.selectedID == childID,
              await wait(until: { first.canStopMonitoring && nested.canStopMonitoring && nested.results.count == 1 }),
              !disabled.isMonitoring else {
            throw Failure("Global monitoring did not respect enabled locations")
        }
        access = .inconclusive
        _ = catalog.verifyDiskAccess()
        guard catalog.fileMonitoringRequested, await wait(until: { !first.isStopping && !nested.isStopping }),
              !first.isMonitoring, !nested.isMonitoring else { throw Failure("Permission pause lost user intent") }
        access = .granted
        _ = catalog.verifyDiskAccess()
        guard await wait(until: { first.canStopMonitoring && nested.canStopMonitoring && nested.results.count == 1 && nested.monitoringStatus?.eventQueueCaughtUp == true }) else {
            throw Failure("Permission recheck did not resume monitoring")
        }
        try Data(repeating: 1, count: 65536).write(to: child.appendingPathComponent("file-new"))
        for _ in 0..<80 where nested.directoryRatePerSecond <= 0 {
            try await Task.sleep(for: .milliseconds(100))
            nested.refresh()
            await nested.waitForContent()
        }
        guard nested.intervalChangeBytes > 0, nested.directoryRatePerSecond > 0, nested.results.count == 2 else {
            throw Failure("Missing activity before stop rows=\(nested.results.count) net=\(nested.intervalChangeBytes) rate=\(nested.directoryRatePerSecond)")
        }
        let rows = nested.results
        let totals = nested.totals
        catalog.stopFolderMonitoring()
        guard await wait(until: { !first.isStopping && !nested.isStopping && !nested.isLoading }),
              let stoppedAt = nested.stoppedAt, first.stoppedAt == stoppedAt,
              nested.results == rows, nested.totals == totals, !nested.isMonitoring,
              !catalog.fileMonitoringRequested, catalog.activeCapacityIDs.contains(automaticDiskID) else {
            throw Failure("Global stop lost saved results or affected the disk")
        }
        try Data("change while stopped".utf8).write(to: child.appendingPathComponent("later"))
        let restored = MonitoringCatalog(settingsURL: settings, migrateLegacyDefaults: false,
                                         diskAccessProbe: { .denied }, mountedDisks: { [.startup] })
        defer { restored.prepareForTermination() }
        restored.restoreMonitoring()
        guard await wait(until: { restored.currentModel?.canBrowseIndex == true && restored.currentModel?.isLoading == false }),
              !restored.fileMonitoringRequested, restored.currentModel?.stoppedAt == stoppedAt,
              restored.currentModel?.results == rows, restored.currentModel?.totals == totals,
              restored.currentModel?.isMonitoring == false else {
            throw Failure("Opening stopped results from disk required authorization or lost the stop checkpoint")
        }
        guard await wait(until: {
            restored.currentModel?.intervalChangeBytes == nested.intervalChangeBytes &&
            restored.currentModel?.directoryRatePerSecond == nested.directoryRatePerSecond &&
            restored.currentModel?.sessionChangeBytes == nested.sessionChangeBytes
        }), nested.intervalChangeBytes > 0 else { throw Failure("Stopped activity changed after reopening") }
        _ = catalog.verifyDiskAccess()
        guard !catalog.fileMonitoringRequested, !nested.isMonitoring else { throw Failure("User stop was overridden") }
        restored.currentModel?.query = "file"
        restored.currentModel?.refresh()
        guard await wait(until: { restored.currentModel?.isLoading == false }),
              restored.currentModel?.results.map(\.id) == rows.map(\.id) else {
            throw Failure("Searching the stopped index did not return the last result: \(restored.currentModel?.results.map(\.id) ?? [])")
        }
        print("MONITORING_LOCATIONS PASS (automatic capacity, global file controls, disabled folders and persisted stopped results)")
    }

    @MainActor
    private final class ChangeCount {
        private(set) var count = 0
        private let read: () -> Void

        init(_ read: @escaping () -> Void) {
            self.read = read
            observe()
        }

        private func observe() {
            withObservationTracking(read) { [weak self] in
                MainActor.assumeIsolated {
                    self?.count += 1
                    self?.observe()
                }
            }
        }
    }

    private static func checkCatalogPresentation(_ catalog: MonitoringCatalog, backgroundID: UUID) async throws {
        catalog.setWindowSection(nil)
        var publications = 0
        let subscription = catalog.objectWillChange.sink { publications += 1 }
        defer { subscription.cancel() }
        catalog.selectedModel.reportConfigurationError("hidden")
        try await Task.sleep(for: .milliseconds(100))
        guard publications == 0 else { throw Failure("Hidden window received a model update") }

        catalog.setWindowSection(.settings)
        publications = 0
        catalog.selectedModel.reportConfigurationError("first")
        catalog.selectedModel.reportConfigurationError("second")
        guard await wait(until: { publications > 0 }), publications == 1 else {
            throw Failure("Settings did not receive the completed model update")
        }
        guard !catalog.selectedModel.windowVisible else { throw Failure("Settings requested the monitoring presentation") }
        catalog.setWindowSection(.monitoring)
        publications = 0
        let selectedModel = catalog.selectedModel
        let selectedUpdates = ChangeCount { _ = selectedModel.errorText }
        let rowUpdates = ChangeCount { _ = selectedModel.results }
        let trendUpdates = ChangeCount { _ = selectedModel.directoryTrend }
        catalog.selectedModel.reportConfigurationError("reopened")
        guard catalog.selectedModel.windowVisible, selectedUpdates.count == 1 else {
            throw Failure("Reopened monitoring window missed a model update")
        }
        guard let background = catalog.model(for: backgroundID), backgroundID != catalog.selectedID else {
            throw Failure("Missing second location for presentation test")
        }
        var statusUpdates = 0
        let status = catalog.statusItemUpdates.sink { statusUpdates += 1 }
        defer { status.cancel() }
        publications = 0
        background.reportConfigurationError("background only")
        guard await wait(until: { statusUpdates > 0 }), selectedUpdates.count == 1, publications == 0 else {
            throw Failure("Background location refreshed the folder window or missed the menu bar")
        }
        statusUpdates = 0
        background.reportConfigurationError("background first")
        catalog.selectedModel.reportConfigurationError("selected next")
        guard await wait(until: { statusUpdates > 0 }), selectedUpdates.count == 2, publications == 0 else {
            throw Failure("Selected folder updates were lost or sent through the catalog twice")
        }
        guard rowUpdates.count == 0, trendUpdates.count == 0 else {
            throw Failure("A status-only update invalidated directory rows or trend data")
        }
        catalog.setWindowSection(.settings)
        publications = 0
        background.reportConfigurationError("background settings")
        guard await wait(until: { publications > 0 }) else {
            throw Failure("Settings missed a background model update")
        }
        catalog.setWindowSection(.monitoring)
    }

    private static func runCatalogTest(firstRoot: URL) async throws {
        let secondRoot = firstRoot.deletingLastPathComponent().appendingPathComponent("space-helper-catalog-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: secondRoot) }
        try FileManager.default.createDirectory(at: secondRoot, withIntermediateDirectories: true)
        try Data("second".utf8).write(to: secondRoot.appendingPathComponent("second.txt"))
        let settingsURL = firstRoot.deletingLastPathComponent().appendingPathComponent("space-helper-settings-\(UUID().uuidString)/settings.json")
        defer { try? FileManager.default.removeItem(at: settingsURL.deletingLastPathComponent()) }
        // 注入固定探测结果，避免自检依赖宿主是否已授予完全磁盘访问。
        var hostDiskAccess = DiskAccessStatus.denied
        let catalog = MonitoringCatalog(
            settingsURL: settingsURL,
            migrateLegacyDefaults: false,
            diskAccessProbe: { hostDiskAccess },
            mountedDisks: { [] }
        )
        defer { catalog.prepareForTermination() }
        guard catalog.locations.isEmpty, catalog.currentModel == nil else {
            throw Failure("SpaceHelperApp installed a default monitoring location")
        }
        let disabledRoot = firstRoot.deletingLastPathComponent().appendingPathComponent("space-helper-disabled-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: disabledRoot) }
        try FileManager.default.createDirectory(at: disabledRoot, withIntermediateDirectories: false)
        let disabledID = try catalog.addLocation(path: disabledRoot.path)
        catalog.setLocationEnabled(false, id: disabledID)
        let one = 1, many = 2
        guard catalog.interfaceLanguage == .simplifiedChinese, catalog.appearance == .system, catalog.appIcon == .ember,
              InterfaceLanguage.english.text("\(one) 项") == "1 item",
              InterfaceLanguage.english.text("\(many) 项") == "2 items",
              InterfaceLanguage.simplifiedChinese.text("\(one) 项") == "1 项" else {
            throw Failure("SpaceHelperApp interface language resources self-test failed")
        }
        do {
            try catalog.addLocation(path: firstRoot.path, name: "  工作目录  ")
            let selected = catalog.selectedID
            let backgroundID = try catalog.addLocation(path: secondRoot.path, selectAfterAdding: false)
            try await checkCatalogPresentation(catalog, backgroundID: backgroundID)
            guard catalog.selectedID == selected,
                  catalog.selectedLocation.displayName(in: .simplifiedChinese) == "工作目录" else {
                throw Failure("Adding a named location did not preserve the dashboard selection or trim the name")
            }
        } catch {
            throw Failure("SpaceHelperApp add location self-test failed: \(error)")
        }
        guard let firstID = catalog.locations.first(where: { $0.path == firstRoot.path })?.id,
              let secondID = catalog.locations.first(where: { $0.path == secondRoot.path })?.id,
              let disabledIDForTests = catalog.fileLocations.first(where: { !$0.isEnabled })?.id,
              let firstModel = catalog.model(for: firstID),
              let disabledModel = catalog.model(for: disabledIDForTests) else {
            throw Failure("SpaceHelperApp location identity self-test failed")
        }
        // Clearing history from settings must also work before this location has started in the current run.
        let inactiveSnapshot = catalog.snapshotURL(for: disabledIDForTests)
        let inactiveHistory = ChangeHistoryStore.activityURL(for: inactiveSnapshot)
        let legacyHistory = ChangeHistoryStore.legacyURL(for: inactiveSnapshot)
        let selectedHistory = ChangeHistoryStore.activityURL(for: catalog.snapshotURL(for: firstID))
        for url in [inactiveHistory, legacyHistory, selectedHistory] {
            try ChangeHistoryStore.saveSync(StoredChangeHistory(), to: url)
        }
        disabledModel.clearChangeHistory()
        guard catalog.selectedID == firstID,
              await wait(until: {
                  !FileManager.default.fileExists(atPath: inactiveHistory.path)
                      && !FileManager.default.fileExists(atPath: legacyHistory.path)
              }),
              FileManager.default.fileExists(atPath: selectedHistory.path) else {
            throw Failure("Clearing inactive location history affected the wrong location")
        }
        ChangeHistoryStore.delete(at: selectedHistory)
        catalog.select(disabledIDForTests)
        guard catalog.selectedID == firstID, !catalog.enabledFileLocations.contains(where: { $0.id == disabledIDForTests }) else {
            throw Failure("A disabled folder appeared in the main window")
        }
        catalog.select(firstID)
        catalog.startFolderMonitoring()
        guard !catalog.selectedModel.isMonitoring,
              !catalog.fullDiskAccessAcknowledged,
              catalog.diskAccessStatus == .denied else {
            throw Failure("SpaceHelperApp missing full disk access start self-test failed")
        }
        hostDiskAccess = .inconclusive
        catalog.startFolderMonitoring()
        guard !catalog.selectedModel.isMonitoring, catalog.diskAccessStatus == .inconclusive else {
            throw Failure("SpaceHelperApp inconclusive disk access start self-test failed")
        }
        hostDiskAccess = .granted
        catalog.startFolderMonitoring()
        guard catalog.selectedModel.isStarting, !catalog.selectedModel.isStopping,
              catalog.fullDiskAccessAcknowledged, catalog.diskAccessStatus == .granted else {
            throw Failure("SpaceHelperApp verified full disk access self-test failed")
        }
        guard await wait(until: { !catalog.selectedModel.isLoading && catalog.selectedModel.recordsCount == 5 }) else {
            throw Failure("SpaceHelperApp first location self-test failed: records=\(catalog.selectedModel.recordsCount) loading=\(catalog.selectedModel.isLoading) monitoring=\(catalog.selectedModel.isMonitoring) status=\(catalog.selectedModel.statusText) error=\(String(describing: catalog.selectedModel.errorMessage))")
        }
        catalog.select(secondID)
        guard await wait(until: { !catalog.selectedModel.isLoading && catalog.selectedModel.recordsCount == 2 }) else {
            throw Failure("SpaceHelperApp second location self-test failed")
        }
        try catalog.addLocation(path: firstRoot.path, name: "项目目录", selectAfterAdding: false)
        guard catalog.locations.count == 3, catalog.model(for: firstID) === firstModel,
              firstModel.isMonitoring, catalog.selectedID == secondID else {
            throw Failure("Naming an existing location replaced or restarted its monitor")
        }
        guard catalog.fileEventLatency == .standard else { throw Failure("File event latency did not default to 200 ms") }
        let secondModel = catalog.selectedModel
        catalog.fileEventLatency = .responsive
        guard firstModel.fseventsLatency == 0.12, secondModel.fseventsLatency == 0.12,
              !firstModel.isMonitoring, !secondModel.isMonitoring, !disabledModel.isMonitoring else {
            throw Failure("File event latency did not restart both active locations")
        }
        guard await wait(until: {
            firstModel.canCalibrate && secondModel.canCalibrate && firstModel.recordsCount == 5 && secondModel.recordsCount == 2
        }), !disabledModel.isMonitoring else {
            throw Failure("Changing file event latency did not restore the active locations")
        }
        firstModel.calibrate()
        guard firstModel.isCalibrating, !catalog.selectedModel.isCalibrating, catalog.selectedID == secondID,
              await wait(until: { !firstModel.isCalibrating && firstModel.statusText == "校准完成" }) else {
            throw Failure("Calibrating a settings target affected the dashboard location")
        }
        catalog.setExcludedPaths([firstRoot.appendingPathComponent("folder").path], id: firstID)
        catalog.select(firstID)
        guard await wait(until: { !catalog.selectedModel.isLoading && catalog.selectedModel.recordsCount == 3 && !catalog.selectedModel.isStopping }) else {
            throw Failure("SpaceHelperApp location exclusion self-test failed: records=\(catalog.selectedModel.recordsCount)")
        }
        catalog.setExcludedPaths([], id: firstID)
        guard await wait(until: { !catalog.selectedModel.isLoading && catalog.selectedModel.recordsCount == 5 }) else {
            throw Failure("Removed exclusion did not restore existing files")
        }
        let settingsBefore = try? FileManager.default.attributesOfItem(atPath: settingsURL.path)
        for index in 0..<8 {
            catalog.selectedModel.query = "no-match-\(index)"
            catalog.selectedModel.refresh()
            guard await wait(until: { !catalog.selectedModel.isLoading }) else { throw Failure("Query timeout") }
        }
        let settingsAfter = try? FileManager.default.attributesOfItem(atPath: settingsURL.path)
        guard let before = settingsBefore?[.systemFileNumber] as? NSNumber,
              before == settingsAfter?[.systemFileNumber] as? NSNumber,
              settingsBefore?[.modificationDate] as? Date == settingsAfter?[.modificationDate] as? Date else {
            throw Failure("Searching rewrote settings")
        }
        catalog.setExcludedPaths([firstRoot.appendingPathComponent("folder").path], id: firstID)
        catalog.setLocationEnabled(false, id: firstID)
        guard await wait(until: { !firstModel.isStopping }), !firstModel.isMonitoring else {
            throw Failure("Queued rule change restarted a disabled location")
        }
        catalog.setLocationEnabled(true, id: firstID)
        catalog.select(firstID)
        guard await wait(until: { !catalog.selectedModel.isLoading && catalog.selectedModel.recordsCount == 3 }) else {
            throw Failure("Could not restart the first location")
        }
        let selectedModel = catalog.selectedModel
        catalog.interfaceLanguage = .english
        catalog.appearance = .dark
        catalog.appIcon = .signal
        guard catalog.selectedModel === selectedModel, selectedModel.isMonitoring else {
            throw Failure("Changing language or appearance restarted monitoring")
        }
        try await verifyLiveDiagnostics(catalog: catalog, settingsURL: settingsURL)
        let volumeLog = catalog.diagnosticsDirectory.appendingPathComponent("volume-capacity.jsonl")
        let eventLog = catalog.diagnosticsDirectory.appendingPathComponent("monitor-\(firstID.uuidString).jsonl")
        let probe = firstRoot.appendingPathComponent("diagnostic-probe.txt")
        try Data("diagnostic".utf8).write(to: probe)
        guard await wait(until: {
            (try? String(contentsOf: volumeLog, encoding: .utf8).contains("availableBytes")) == true
                && (try? String(contentsOf: eventLog, encoding: .utf8).contains("receivedThroughEventID")) == true
        }), catalog.selectedModel === selectedModel, selectedModel.isMonitoring else {
            throw Failure("Enabling diagnostics in settings failed during live monitoring")
        }
        try FileManager.default.removeItem(at: probe)
        guard await wait(until: { selectedModel.recordsCount == 3 }) else {
            throw Failure("Diagnostic probe cleanup was not indexed")
        }
        for number in 1...14 { catalog.rememberSearch("search-\(number)") }
        catalog.rememberSearch("  search-7  ")
        catalog.rememberSearch("   ")
        let expectedSearchHistory = ["search-7"] + (3...14).reversed().filter { $0 != 7 }.map { "search-\($0)" }
        guard catalog.searchHistory == expectedSearchHistory else {
            throw Failure("Recent searches did not trim, deduplicate or respect the history limit")
        }
        guard catalog.dashboardView.rapidChangeDepth == .smart, catalog.dashboardView.rapidChangeDirection == .all,
              catalog.dashboardView.stableTrendAxis,
              catalog.dashboardView.folderRangeMB == 100, catalog.dashboardView.diskRangeMB == 1_000,
              catalog.dashboardView[.map] == .directory, catalog.dashboardView[.directory] == .directory,
              catalog.dashboardView[.changes] == .disk else {
            throw Failure("The initial dashboard did not combine folder contents with the disk trend")
        }
        catalog.dashboardView[.map] = .disk
        catalog.dashboardView.stableTrendAxis = false
        catalog.dashboardView.folderRangeMB = 137
        catalog.dashboardView.diskRangeMB = 0
        catalog.dashboardView[.changes] = .directory
        catalog.dashboardView.directoryMode = .analysis
        catalog.dashboardView.analysisSort.select(.allocated)
        catalog.dashboardView.rapidChangeDirection = .shrinkage
        catalog.dashboardView.rapidChangeDepth = .three
        catalog.dashboardView.rapidChangeSort.select(.name)
        guard let customThreshold = RapidChangeThreshold(rawValue: 137) else {
            throw Failure("A custom rapid change threshold was rejected")
        }
        catalog.rapidChangeThreshold = customThreshold
        catalog.spaceMapMinimumMB = 10
        let expectedDashboardView = catalog.dashboardView
        catalog.setExcludedPaths([], id: firstID)
        guard await wait(until: { selectedModel.canCalibrate && selectedModel.recordsCount == 5 }) else {
            throw Failure("Could not restore the browse fixture before testing view preferences")
        }
        let browsePath = firstRoot.appendingPathComponent("folder").path
        let nestedDirectory = URL(fileURLWithPath: browsePath).appendingPathComponent("nested")
        let discardedHistory = firstRoot.appendingPathComponent("discarded")
        for directory in [nestedDirectory, discardedHistory] {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        }
        guard await wait(until: { selectedModel.recordsCount == 7 }) else {
            throw Failure("Could not index the navigation history fixtures")
        }
        selectedModel.openDirectory(discardedHistory.path)
        selectedModel.openDirectory(firstRoot.path)
        selectedModel.openDirectory(browsePath)
        selectedModel.openDirectory(nestedDirectory.path)
        guard await wait(until: { selectedModel.canGoBack }) else {
            throw Failure("Could not navigate to the end of the breadcrumb")
        }
        selectedModel.goBack()
        selectedModel.changeInterval = .sixHours
        selectedModel.sort(by: .logical)
        selectedModel.sort(by: .logical)
        // NSMenu routes actions through NSApp, even in the command-line self-test.
        _ = NSApplication.shared
        let scope = FileSearchScope.directory
        guard scope.summary(count: 0, loading: true, language: .simplifiedChinese) == "此目录及子目录 · 正在搜索…",
              scope.summary(count: 0, loading: false, language: .simplifiedChinese) == "此目录及子目录 · 已显示 0 项",
              scope.summary(count: 9, loading: false, language: .english).hasSuffix("Showing 9"),
              scope.summary(count: IndexStore.activeSearchLimit, loading: false, language: .simplifiedChinese)
                == "此目录及子目录 · 已显示 100 项（上限）" else {
            throw Failure("Search summary did not reflect the current page")
        }
        let menu = SearchScopeMenu(model: selectedModel, language: .simplifiedChinese)
        let items = menu.items
        selectedModel.refresh()
        await selectedModel.waitForContent()
        guard items.map(\.title) == ["整个监控位置", "此目录及子目录"],
              items.allSatisfy({ $0.submenu == nil && $0.isEnabled }),
              items.map(\.state) == [.on, .off],
              menu.items.elementsEqual(items, by: { $0 === $1 }) else {
            throw Failure("Search scopes were nested or changed during a content refresh")
        }
        menu.performActionForItem(at: 1)
        let reopened = SearchScopeMenu(model: selectedModel, language: .english)
        guard selectedModel.searchScope == .directory, reopened.items.map(\.state) == [.off, .on] else {
            throw Failure("Search scope selection was not applied")
        }
        selectedModel.fuzzySearch = true
        selectedModel.query = "temporary-query"
        let removedDirectory = secondRoot.appendingPathComponent("removed")
        try FileManager.default.createDirectory(at: removedDirectory, withIntermediateDirectories: false)
        catalog.select(secondID)
        guard await wait(until: { secondModel.results.contains { $0.id == removedDirectory.path } }) else {
            throw Failure("The directory to remove was not available to browse")
        }
        secondModel.openDirectory(removedDirectory.path)
        secondModel.changeInterval = .hour
        catalog.select(firstID)
        catalog.prepareForTermination()
        for directory in [removedDirectory, discardedHistory] {
            try FileManager.default.removeItem(at: directory)
        }
        try? await Task.sleep(for: .milliseconds(100))
        // 这里验证设置与快照恢复，不验证宿主权限，因此同样注入固定结果
        let restored = MonitoringCatalog(
            settingsURL: settingsURL,
            migrateLegacyDefaults: false,
            diskAccessProbe: { hostDiskAccess },
            mountedDisks: { [] }
        )
        defer { restored.prepareForTermination() }
        guard restored.locations.count == 3, restored.fullDiskAccessAcknowledged,
              restored.interfaceLanguage == .english, restored.appearance == .dark, restored.appIcon == .signal,
              restored.diagnosticsEnabled,
              restored.searchHistory == expectedSearchHistory,
              restored.selectedID == firstID, restored.dashboardView == expectedDashboardView,
              !restored.dashboardView.stableTrendAxis, restored.dashboardView.folderRangeMB == 137,
              restored.dashboardView.diskRangeMB == 0,
              restored.rapidChangeThreshold == customThreshold, restored.spaceMapMinimumMB == 10,
              restored.selectedModel.changeInterval == .sixHours,
              restored.selectedModel.tableSortField == .logical, restored.selectedModel.tableAscending,
              restored.selectedModel.searchScope == .directory, restored.selectedModel.fuzzySearch,
              restored.selectedModel.query.isEmpty,
              restored.fileEventLatency == .responsive, restored.selectedModel.fseventsLatency == 0.12 else {
            throw Failure("SpaceHelperApp settings restore self-test failed")
        }
        restored.clearSearchHistory()
        let settings = try JSONSerialization.jsonObject(with: Data(contentsOf: settingsURL)) as? [String: Any]
        guard restored.searchHistory.isEmpty, settings?["searchHistory"] == nil else {
            throw Failure("Clearing recent searches did not clear the saved history")
        }
        restored.diagnosticsEnabled = false
        try await restored.clearDiagnostics()
        guard !FileManager.default.fileExists(atPath: volumeLog.path),
              !FileManager.default.fileExists(atPath: eventLog.path),
              FileManager.default.fileExists(atPath: selectedHistory.path) else {
            throw Failure("Clearing diagnostic logs failed or removed change history")
        }
        restored.restoreMonitoring()
        restored.select(firstID)
        guard restored.selectedLocation.displayName(in: .english) == "项目目录",
              await wait(until: { !restored.selectedModel.isLoading && restored.selectedModel.recordsCount == 6 }),
              restored.selectedModel.currentDirectoryPath == browsePath,
              restored.selectedModel.canGoBack, restored.selectedModel.canGoForward,
              restored.selectedModel.previousDirectoryPath == firstRoot.path,
              restored.selectedModel.nextDirectoryPath == nestedDirectory.path,
              restored.selectedModel.directoryTrail.paths(from: firstRoot.path, through: browsePath)
                == [firstRoot.path, browsePath, nestedDirectory.path] else {
            throw Failure("SpaceHelperApp restored first location self-test failed")
        }
        restored.selectedModel.goForward()
        guard await wait(until: { restored.selectedModel.canGoBack }),
              restored.selectedModel.currentDirectoryPath == nestedDirectory.path else {
            throw Failure("Forward navigation did not follow the restored history")
        }
        restored.selectedModel.goBack()
        guard await wait(until: { restored.selectedModel.canGoBack }) else {
            throw Failure("Back navigation did not follow the restored history")
        }
        restored.selectedModel.goBack()
        guard await wait(until: { restored.selectedModel.canGoForward }),
              restored.selectedModel.currentDirectoryPath == firstRoot.path, !restored.selectedModel.canGoBack,
              restored.selectedModel.viewPreferences.directoryPath == nil,
              restored.selectedModel.viewPreferences.directoryHistory?.forward.last == browsePath,
              restored.selectedModel.directoryTrail.paths(from: firstRoot.path, through: firstRoot.path)
                == [firstRoot.path, browsePath, nestedDirectory.path] else {
            throw Failure("Returning to the root lost history or kept a deleted entry")
        }
        restored.select(secondID)
        guard await wait(until: { !restored.selectedModel.isLoading && restored.selectedModel.recordsCount == 2 }),
              restored.selectedModel.currentDirectoryPath == secondRoot.path,
              restored.selectedModel.viewPreferences.directoryPath == nil,
              restored.selectedModel.changeInterval == .hour,
              restored.selectedModel.searchScope == .location, !restored.selectedModel.fuzzySearch,
              restored.selectedModel.tableSortField == .allocated, !restored.selectedModel.tableAscending else {
            throw Failure("SpaceHelperApp restored second location self-test failed")
        }
        restored.setExcludedPaths([secondRoot.appendingPathComponent("second.txt").path], id: secondID)
        hostDiskAccess = .denied
        guard await wait(until: { restored.diskAccessStatus == .denied && !restored.selectedModel.isStopping }),
              !restored.selectedModel.isMonitoring else { throw Failure("Rule restart skipped the permission check") }

        let removedSnapshot = restored.snapshotURL(for: disabledIDForTests)
        let removedHistory = ChangeHistoryStore.activityURL(for: removedSnapshot)
        let recent = ChangeHistoryStore.recentURL(for: removedHistory)
        try Data("fixture".utf8).write(to: recent)
        try restored.removeLocation(disabledIDForTests)
        guard await wait(until: { !FileManager.default.fileExists(atPath: recent.path) }),
              FileManager.default.fileExists(atPath: secondRoot.path) else {
            throw Failure("Removal left the recent checkpoint or deleted a monitored folder")
        }
        do {
            try restored.addLocation(path: "/")
            throw Failure("The disk root was added as a folder location")
        } catch MonitorLocationError.filesystemRoot {}

    }

    private static func verifyLiveDiagnostics(catalog: MonitoringCatalog, settingsURL: URL) async throws {
        let endpoint = try LiveDiagnostics.endpoint(for: settingsURL)
        defer {
            catalog.setLiveDiagnosticsEnabled(false)
            try? FileManager.default.removeItem(at: endpoint.appendingPathExtension("lock"))
        }
        func send(_ op: String, enabled: Bool? = nil) async throws -> [String: Any] {
            let data = try await Task.detached {
                try LiveDiagnostics.request(LiveDiagnosticsRequest(op: op, enabled: enabled), at: endpoint)
            }.value
            guard let object = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
                throw Failure("Invalid live diagnostics response")
            }
            return object
        }
        guard !catalog.liveDiagnosticsEnabled, (try? await send("status")) == nil else {
            throw Failure("Live diagnostics must start disabled")
        }
        catalog.setLiveDiagnosticsEnabled(true)
        let initial = try await send("status")
        guard initial["ok"] as? Bool == true, let result = initial["result"] as? [String: Any],
              result["pid"] as? Int32 == getpid(),
              let locations = result["locations"] as? [[String: Any]],
              let selected = locations.first(where: { $0["id"] as? String == catalog.selectedID.uuidString }),
              let sample = selected["sample"] as? [String: Any],
              sample["historyPollMaximumSeconds"] as? Double == 3,
              sample["sampleAgeSeconds"] as? Double != nil else {
            throw Failure("Live diagnostics did not report the running monitor and its cached state")
        }
        guard try await send("restart")["ok"] as? Bool == false,
              try await send("setRecording")["ok"] as? Bool == false,
              !catalog.diagnosticsEnabled,
              try await send("setRecording", enabled: true)["ok"] as? Bool == true,
              catalog.diagnosticsEnabled else {
            throw Failure("Live diagnostics command scope or recording control failed")
        }
        catalog.setLiveDiagnosticsEnabled(false)
        guard !FileManager.default.fileExists(atPath: endpoint.path), (try? await send("status")) == nil else {
            throw Failure("Disabling live diagnostics left a reachable listener")
        }
        print("LIVE_DIAGNOSTICS PASS (running monitor, cached state, recording control, disable)")
    }

    static func benchmark(root rootPath: String) async throws {
        let root = URL(fileURLWithPath: rootPath).standardizedFileURL
        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: root.path, isDirectory: &isDirectory), isDirectory.boolValue else {
            throw Failure("UI benchmark root is not a directory")
        }
        // Keep the snapshot and all sidecars together on the benchmark volume.
        let workspace = root.deletingLastPathComponent()
            .appendingPathComponent(".space-helper-ui-benchmark-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: workspace, withIntermediateDirectories: false,
                                                attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: workspace) }
        let snapshotURL = workspace.appendingPathComponent("index.shidx")
        let model = IndexViewModel(snapshotURL: snapshotURL)
        defer { model.prepareForTermination() }
        model.rootPath = root.path

        let started = ContinuousClock.now
        model.startMonitoring()
        guard await wait(until: { !model.isLoading }, timeoutSeconds: 180),
              model.recordsCount > 0,
              model.errorMessage == nil,
              model.results.contains(where: { $0.metadata.kind == .directory }) else {
            throw Failure("UI benchmark initialization failed")
        }
        let readyMilliseconds = milliseconds(since: started)

        for query in ["missing-1", "missing-2", "file-0002", "file-0001"] {
            model.query = query
            model.refresh()
        }
        let searchStarted = ContinuousClock.now
        guard await wait(until: { !model.isLoading && model.results.count == 100 }, timeoutSeconds: 30),
              model.results.allSatisfy({ $0.metadata.name.contains("file-0001") }) else {
            throw Failure("UI benchmark search failed")
        }
        let searchMilliseconds = milliseconds(since: searchStarted)
        let searchResultCount = model.results.count
        try? await Task.sleep(for: .milliseconds(200))
        guard model.results.allSatisfy({ $0.metadata.name.contains("file-0001") }) else {
            throw Failure("UI benchmark applied a stale result")
        }

        model.query = ""
        model.refresh()
        guard await wait(until: { !model.isLoading }, timeoutSeconds: 30),
              let directory = model.results.first(where: { $0.metadata.kind == .directory }) else {
            throw Failure("UI benchmark root listing failed")
        }
        let browseStarted = ContinuousClock.now
        model.open(directory)
        guard await wait(until: { !model.isLoading && model.currentDirectoryPath == directory.metadata.path && !model.results.isEmpty }, timeoutSeconds: 30) else {
            throw Failure("UI benchmark directory navigation failed")
        }
        let browseMilliseconds = milliseconds(since: browseStarted)
        let recordCount = model.recordsCount

        let stopStarted = ContinuousClock.now
        model.stopMonitoring()
        guard await wait(until: { !model.isStopping }, timeoutSeconds: 180), model.errorMessage == nil else {
            throw Failure("UI benchmark stop failed")
        }
        print("UIBENCH records=\(recordCount) ready_ms=\(readyMilliseconds) search_ms=\(searchMilliseconds) browse_ms=\(browseMilliseconds) stop_ms=\(milliseconds(since: stopStarted)) search_results=\(searchResultCount)")
    }

    private static func wait(until condition: () -> Bool, timeoutSeconds: Int = 10) async -> Bool {
        for _ in 0..<(timeoutSeconds * 1000) {
            if condition() { return true }
            try? await Task.sleep(for: .milliseconds(1))
        }
        return condition()
    }

    private static func milliseconds(since start: ContinuousClock.Instant) -> Double {
        let components = start.duration(to: .now).components
        return (Double(components.seconds) + Double(components.attoseconds) / 1_000_000_000_000_000_000) * 1000
    }
}

// MARK: - Signed daily monitor client and read-only service queries

extension IndexViewModel {
    func finishBackgroundWriter() async throws {
        // The cancelled start may still be installing its controller. Its last
        // stop must finish before another controller can open this location.
        let starting = startupTask
        let finish = terminationWork()
        await starting?.value
        try await finish()
    }

    func calibrateFromClient(at path: String?) {
        if let path { calibrate(scope: .directory(path)) } else { calibrate() }
    }

    func reconcileCapacity(_ minute: CapacityMinute) async -> DiagnosticsEvent? {
        guard rootPath == "/", isMonitoring, !isStopping, diagnostics != nil, let activity, let controller else { return nil }
        let progress = await controller.minuteProgress()
        guard self.controller === controller, self.activity === activity, isMonitoring, !isStopping else { return nil }
        var event = minute.event(activity: activity, caughtUp: progress["boundaryStatus"] == "complete")
        if let count = Int(progress["coverageDenials"] ?? ""), count > 0, event.details["incompleteCoverage"] != nil {
            event.details["incompleteCoverage"] = "true"
        }
        event.details.merge(progress) { _, new in new }
        return event
    }

    func restrictedCandidates() -> Set<RestrictedRoot> {
        guard isMonitoring, !isStarting, !isStopping, let controller else { return [] }
        let candidates = controller.withPresentationStore { Overlay.candidates(in: $0, excluding: configuredExcludedPaths) }
        activity?.retainRestrictedBaselines(Set(candidates.map(\.path)))
        return candidates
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

    func resetRestrictedBaselines() {
        activity?.retainRestrictedBaselines([])
    }

    func observeRestricted(_ tree: RestrictedRoot, sample: TreeSize) {
        guard isMonitoring, !isStarting, !isStopping, let controller, let activity else { return }
        controller.withStore { store in
            guard Overlay.candidate(at: tree.path, in: store, excluding: configuredExcludedPaths) == tree else { return }
            activity.observeRestricted(path: tree.path, measured: sample.bytes,
                                       indexed: store.deniedDirectory(at: tree.path)?.totals.allocatedSize ?? 0,
                                       inode: tree.inode, partialGeneration: sample.partialGeneration)
        }
    }

    func readForClient(_ request: DailyRequest, directory: String, response: DailyResponse,
                       samples: [RestrictedRoot: TreeSize]? = nil, failures: [RestrictedRoot: RestrictedFailure] = [:]) async throws -> DailyResponse {
        guard let controller, let activity else { throw DailyFailure(message: "索引暂不可用") }
        var output = response
        output.nextCalibration = nextFullCalibrationDate
        output.lastLocalCalibration = lastLocalCalibrationDate
        let root = rootPath
        let exclusions = configuredExcludedPaths
        let prior = servedDirectory
        let recorder = diagnostics
        let work = Task.detached(priority: .userInitiated) { [output] in
            try Task.checkCancellation()
            var value = output
            var next: TrackedDirectory?
            let clock = ProcessInfo.processInfo
            let started = clock.systemUptime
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
                value.chart = activity.chartHistory(directory: directory)
                historyMilliseconds = (clock.systemUptime - started) * 1000
                return (value, next)
            }
            if request.op == .activity || request.omitPageHistory != true {
                value.history = activity.report(directory: directory, interval: request.interval, summaryOnly: !request.visible)
                historyMilliseconds = (clock.systemUptime - started) * 1000
            }
            if request.op == .activity { return (value, next) }
            try Task.checkCancellation()
            value.earliest = activity.trendHistoryStart()
            value.status = controller.currentStatus()
            let waitingForStore = clock.systemUptime
            controller.withPresentationStore { store in
                let entered = clock.systemUptime
                storeStarted = entered
                storeWaitMilliseconds = (entered - waitingForStore) * 1000
                guard !Task.isCancelled else { return }
                let candidates = samples == nil ? [] : Overlay.candidates(in: store, excluding: exclusions)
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
                value.records = store.recordCount
                value.revision = store.revision
                guard request.visible else { return }
                value.uncovered = store.uncoveredPaths(under: directory)
                let sameSource = request.knownSession == value.session &&
                    (request.knownSupplements ?? [:]) == (value.supplements ?? [:])
                if request.knownRevision == store.revision && sameSource { return }
                if request.search.isEmpty {
                    // A token belongs to one exact page. The store invalidates it
                    // on a rebase, an ancestor move or a large burst of changes.
                    let track = request.acceptsDirectoryBatchV1 == true
                    if track, sameSource, let prior, request.directoryToken == prior.id,
                       let delta = store.directoryRowChanges(at: directory, since: prior.token) {
                        guard !delta.paths.isEmpty else { return }
                        value.changedPaths = delta.paths
                        value.rows = delta.rows
                    } else {
                        guard let rows = store.directoryContents(at: directory, isCancelled: { Task.isCancelled }) else { return }
                        value.rows = rows
                    }
                    if track, value.changedPaths != nil || (value.rows?.count ?? 0) >= DailyDirectoryBatch.minimumCount {
                        next = TrackedDirectory(token: store.trackDirectoryPage(at: directory))
                        value.directoryToken = next?.id
                    }
                } else {
                    let query = FileSearchQuery(request.search, fuzzy: request.fuzzy)
                    value.rows = store.activeFileSearch(query, inDirectory: request.scoped ? directory : nil,
                                                        isCancelled: { Task.isCancelled })?.results ?? []
                }
                if let overlay, let rows = value.rows { value.rows = overlay.rows(rows, store: store) }
            }
            return (value, next)
        }
        let (response, next) = try await withTaskCancellationHandler { try await work.value } onCancel: { work.cancel() }
        try Task.checkCancellation()
        if let next { servedDirectory = next }
        return response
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
            guard let entry = historicalAnalyses[snapshotID], entry.directory == directory,
                  entry.generation == generation, entry.historyGeneration == historyGeneration else { throw ServiceFailure.busy }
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
        let cache = analysisCache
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
        let generation = self.generation
        let historyGeneration = self.historyGeneration
        let work = Task.detached(priority: .userInitiated) {
            let (read, sizes, issues) = controller.withPresentationStore { store in
                (activity.timelineRead(now: stoppedAt ?? Date()),
                 store.historicalDirectorySizes(at: directory), Set(store.uncoveredPaths(under: directory)))
            }
            try Task.checkCancellation()
            let history: TimelineHistory
            let changes: TimelineHistory
            if let through {
                changes = read.history(from: at, through: through)
                let rollback = read.history(from: changes.end ?? .distantFuture, through: nil)
                history = rollback.start == changes.end ? rollback : read.history(from: .distantFuture, through: nil)
            } else {
                history = read.history(from: at, through: nil)
                let start = history.start ?? .distantFuture
                changes = read.history(from: start, through: start + Double(history.pointResolution ?? 1))
            }
            var page = try history.distribution(directory: directory, sizes: sizes, indexIssues: issues)
            let snapshot = try changes.analysisSnapshot(directory: directory)
            page.change = snapshot.summary
            return (page, snapshot)
        }
        var (page, snapshot) = try await withTaskCancellationHandler { try await work.value } onCancel: { work.cancel() }
        try Task.checkCancellation()
        guard generation == self.generation, historyGeneration == self.historyGeneration else { throw ServiceFailure.busy }
        let id = UUID()
        let sizes = Dictionary(uniqueKeysWithValues: page.children.compactMap { row in
            row.estimatedBytes.map { (row.path, $0) }
        })
        historicalAnalyses[id] = HistoricalAnalysisEntry(directory: directory, generation: generation,
                                                       historyGeneration: historyGeneration, snapshot: snapshot, sizes: sizes)
        historicalAnalysisOrder.append(id)
        if historicalAnalysisOrder.count > 4 {
            historicalAnalyses.removeValue(forKey: historicalAnalysisOrder.removeFirst())
        }
        page.analysisID = id
        return page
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

    func historyForBrowser(directory: String) async -> ActivityReport? {
        guard let id = connectedID else { return historyReport(at: directory) }
        return try? await DailyConnection.send(.init(op: .activity, id: id, directory: directory,
                                                    interval: changeInterval.seconds)).history
    }

    private func remoteCommand(_ request: DailyRequest) {
        let token = generation
        Task {
            do {
                _ = try await DailyConnection.send(request)
                if generation == token { refresh() }
            } catch {
                if generation == token { errorText = InterfaceLanguage.message(for: error) }
            }
        }
    }

    private nonisolated static func sortedPage(_ request: DailyRequest, order: DirectoryRowOrder,
                                               previous: [SearchResult]) async throws -> (DailyResponse, Double, Double) {
        let clock = ProcessInfo.processInfo
        let started = clock.systemUptime
        var page = try await DailyConnection.send(request)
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
        let token = generation
        remoteHistoryTask = Task { [weak self] in
            let reply = try? await DailyConnection.send(.init(op: .activity, id: id, directory: path, interval: interval.seconds))
            guard let self, !Task.isCancelled else { return }
            remoteHistoryTask = nil
            guard generation == token, connectedID == id, windowVisible, currentDirectoryPath == path,
                  changeInterval == interval, remoteSession == session, reply?.session == session,
                  reply?.root == rootPath, let history = reply?.history else { return }
            remoteHistory = history
            lastReportDate = Date()
            applyChangeMetrics(history)
        }
    }

    private func refreshRemote(id: UUID, requested: Bool, visit: RemoteVisit? = nil) {
        guard !isStopping else { return }
        let started = ProcessInfo.processInfo.systemUptime
        let token = generation
        let order = directoryOrder
        let path = visit?.path ?? currentDirectoryPath
        let root = rootPath
        let window = windowVisible
        let base = !requested && window && query.isEmpty && hasDirectoryContents ? remoteDirectoryToken : nil
        let previous = base == nil ? [] : results
        let interval = visit?.interval ?? changeInterval
        if requested {
            remoteHistoryTask?.cancel()
            remoteHistoryTask = nil
        }
        let request = DailyRequest(op: .page, id: id, directory: path, search: query, fuzzy: fuzzySearch,
                                   scoped: searchScope == .directory, visible: window, interval: interval.seconds,
                                   omitPageHistory: visit != nil || remoteHistoryTask != nil,
                                   knownRevision: requested ? nil : lastRevision, knownSession: remoteSession,
                                   knownSupplements: restrictedSizes, directoryToken: base,
                                   queryID: diagnostics == nil ? nil : UUID())
        queryGeneration &+= 1
        let serial = queryGeneration
        contentTask?.cancel()
        openingDirectory = visit?.path
        if requested && window { isLoading = true }
        contentTask = Task { [weak self] in
            do {
                let (page, ipcMilliseconds, sortMilliseconds) = try await Self.sortedPage(request, order: order, previous: previous)
                guard let self, !Task.isCancelled, generation == token, queryGeneration == serial else { return }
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
                openingDirectory = nil
                if page.warming {
                    isLoading = false
                    directoryOpenFailed = visit != nil
                    statusMessage = "正在初始化索引"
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
                    locatedPath = visit.item
                }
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
                isStarting = false
                isCalibrating = status.isRebuilding
                viewPreferences.stoppedAt = nil
                cachedMonitoringStatus = (status, ProcessInfo.processInfo.systemUptime)
                publishCoverageStatus(status)
                statusMessage = Self.monitoringStatusMessage(for: status)
                errorText = Self.monitoringErrorText(for: status)
                lastCalibrationDate = status.lastCalibrationDate
                nextFullCalibrationDate = page.nextCalibration
                lastLocalCalibrationDate = page.lastLocalCalibration
                lastCalibrationDurationMilliseconds = status.lastRebuildDurationMilliseconds
                lastCalibrationDirectoryCount = status.lastRebuildDirectoryCount
                if lastCalibrationDurationMilliseconds > 0 {
                    lastCalibrationDirectoriesPerSecond = Double(lastCalibrationDirectoryCount) * 1000 / lastCalibrationDurationMilliseconds
                }
                if let history = page.history {
                    remoteHistory = history
                    lastReportDate = Date()
                    applyChangeMetrics(history)
                }
                if window && page.directoryTotals == nil && path != root && status.eventQueueCaughtUp {
                    showDirectory(root)
                    return
                }
                guard let sorted = page.rows else {
                    publishIfChanged(page.records, at: \.recordsCount)
                    publishIfChanged(page.rootTotals ?? .zero, at: \.totals)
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
                    for row in sorted { snapshot.searchHighlights[row.id] = search.highlight(for: row.metadata, relativeTo: root) }
                }
                applyContent(snapshot, order: order, controller: nil, generation: token, queryGeneration: serial)
                if let visit {
                    if page.history == nil {
                        requestRemoteHistory(id: id, path: path, interval: interval, session: page.session)
                    }
                    visit.onArrival?()
                }
            } catch {
                guard let self, !Task.isCancelled, generation == token, queryGeneration == serial else { return }
                contentTask = nil
                openingDirectory = nil
                if visit != nil { directoryOpenFailed = true }
                isStarting = false
                isLoading = false
                statusMessage = "正在等待监控状态"
                errorText = InterfaceLanguage.message(for: error)
            }
        }
    }

    private func stopRemote(keepingResults: Bool, at date: Date) {
        restrictedSizes = [:]
        restrictedCandidatesForDisplay = []
        restrictedFailures = [:]
        generation &+= 1
        let token = generation
        isStopping = true
        isMonitoring = false
        isStarting = false
        isLoading = false
        refreshTimer?.invalidate()
        refreshTimer = nil
        invalidateContentRequest()
        statusMessage = "正在停止并保存"
        if keepingResults { viewPreferences.stoppedAt = date }
        let stopping = Task<MonitoringStatus?, Never> {
            do {
                _ = try await DailyConnection.send(.init(op: .synchronize))
                return nil
            } catch {
                var status = MonitoringStatus()
                status.lastError = error.localizedDescription
                return status
            }
        }
        stoppingTask = stopping
        Task {
            let status = await stopping.value
            guard generation == token else { return }
            remoteHistory = nil
            remoteSession = nil
            remoteEarliest = nil
            finishStop(generation: token, status: status, keepingResults: keepingResults && status == nil)
        }
    }
}
