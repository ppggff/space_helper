import Foundation
import ServiceManagement
import SpaceHelperCore
import SpaceHelperProtocol

/// This interface is only exported by the current user's signed indexer.
/// Location IDs resolve against the catalog on disk, never an IPC-supplied storage URL.
@objc(SHDailyMonitorV1) protocol DailyAPI {
    func perform(_ request: Data, reply: @escaping (Data) -> Void)
    func cancelQuery(_ id: String)
}

struct DailyRequest: Codable, Sendable {
    enum Operation: String, Codable {
        case probe, synchronize, page, directoryCount, chart, activity, rapid, historicalDirectory, paths, coverage, calibrate, clear, probes, drain, capacity, clearDiagnostics
        case releaseHistoricalPage

        var supportsCancellation: Bool {
            switch self {
            case .page, .rapid, .activity, .historicalDirectory, .chart, .capacity, .paths, .directoryCount, .coverage:
                return true
            default: return false
            }
        }
    }
    var version = 1
    var op: Operation
    var id: UUID?
    var directory: String?
    var search = ""
    var fuzzy = false
    var scoped = false
    var visible = true
    var interval: TimeInterval?
    var changesByPath: Bool?
    var paths: [String] = []
    var includeHistory = false
    var omitPageHistory: Bool?
    var knownRevision: UInt64?
    var knownSession: UUID?
    var knownSupplements: [RestrictedRoot: TreeSize]?
    var from: Date?
    var through: Date?
    var historicalCapacityReport: Bool?
    var analysisSnapshot: UUID?
    var rapidMinimumMB: Int?
    var rapidDirection: RapidChangeDirection?
    var rapidDepth: RapidDepth?
    var analysisOptions: AnalysisOptions?
    var acceptsDirectoryBatchV1: Bool?
    var directoryToken: UUID?
    var queryID: UUID?

    /// Requests that name no range read the one shown by default.
    var range: TimeInterval { interval ?? ChangeInterval.minute.seconds }
}

extension DailyRequest {
    /// A cancelled transport can lose the race with creation of a page.
    /// Release only that exact token, never the next page of the same owner.
    func discardedPage(in response: DailyResponse) -> DailyRequest? {
        guard op == .historicalDirectory, let id, let token = response.historicalDirectory?.analysisID else { return nil }
        return DailyRequest(op: .releaseHistoricalPage, id: id, directory: directory,
                            changesByPath: changesByPath, analysisSnapshot: token)
    }
}

struct DailyResponse: Codable, Sendable {
    var version = 1
    var process = getpid()
    var error: String?
    var granted = false
    var supportsDirectoryQueries: Bool?
    var supportsTimelineSnapshots: Bool?
    var supportsHistoricalRapid: Bool?
    var supportsMinuteRanges: Bool?
    var supportsDiskOptIn: Bool?
    var supportsDashboard: Bool {
        supportsDirectoryQueries == true && supportsTimelineSnapshots == true && supportsHistoricalRapid == true
            && supportsMinuteRanges == true && supportsDiskOptIn == true
    }
    var supportsQueryCancellation: Bool?
    var session: UUID?
    var root: String?
    var revision: UInt64?
    var records = 0
    var status: MonitoringStatus?
    /// Monitoring is starting. A reply with a revision shows the saved index.
    var warming = false
    /// The change history is not restored yet, so its absence means unknown.
    var historyPending: Bool?
    var rootTotals: DirectoryTotals?
    var directoryTotals: DirectoryTotals?
    var directEntryCount: Int?
    var rows: [SearchResult]?
    var directoryBatchV1: DailyDirectoryBatch?
    var directoryToken: UUID?
    var changedPaths: Set<String>?
    var rapid: RapidChangePage?
    var historicalRapid: HistoricalRapidRows?
    var analysis: DirectoryAnalysis?
    var historicalDirectory: HistoricalDirectoryPage?
    var uncovered: [String] = []
    var history: ActivityReport?
    var earliest: Date?
    var chart: ActivityTrendHistory?
    var issues: [ScanIssue] = []
    var pathStates: [String: ActivityPathStatus] = [:]
    var nextCalibration: Date?
    var lastLocalCalibration: Date?
    var isCalibrating: Bool?
    var probeRows: [UUID: [AllocationProbeRow]] = [:]
    var discovered: Set<UUID> = []
    var primaryCapacity: DailyCapacity?
    var otherCapacity: [UUID: DailyCapacity]?
    var volumeTrend: VolumeCapacityTrend?
    var volumeReport: VolumeCapacityReport?
    var supplements: [RestrictedRoot: TreeSize]?
    var restrictedCandidates: Set<RestrictedRoot>?
    var restrictedFailures: [RestrictedRoot: RestrictedFailure]?
}

enum DailyConnection {
    static let preference = "useIndependentFileMonitor"
    static let bundle: Bundle = {
        // The helper is a separately signed sibling of the UI executable.
        let url = Bundle.main.executableURL ?? URL(fileURLWithPath: CommandLine.arguments[0])
        let app = url.deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        return Bundle(url: app) ?? Bundle.main
    }()
    static let client = bundle.bundleIdentifier ?? ""
    static let service = client + ".indexer"
    static let available = !client.isEmpty && bundle.object(forInfoDictionaryKey: "SpaceHelperDailyMonitor") as? Bool == true
    static var agent: SMAppService { .agent(plistName: service + ".plist") }
    static var restrictedAvailable: Bool {
        available && client == ServiceID.dailyClient
            && bundle.object(forInfoDictionaryKey: "SpaceHelperRestrictedMonitor") as? Bool == true
    }
    static var daemon: SMAppService { .daemon(plistName: ServiceID.dailyHelper + ".plist") }

    // An app update unregisters the old job without clearing the user's choice.
    // Never unregister/re-register a job the user has disabled in System Settings.
    static func ensureDaemon(status: () -> SMAppService.Status, register: () throws -> Void) throws {
        let current = status()
        guard current == .notRegistered || current == .notFound else { return }
        do { try register() }
        catch {
            let result = status()
            guard result == .requiresApproval || result == .enabled else { throw error }
        }
    }

    static func ensureDaemon() throws {
        guard restrictedAvailable, !isService else { throw ServiceFailure.invalid }
        let job = daemon
        try ensureDaemon(status: { job.status }, register: { try job.register() })
    }
    static func unregisterDaemon() async throws {
        guard restrictedAvailable else { return }
        let job = daemon
        if job.status == .enabled || job.status == .requiresApproval { try await job.unregister() }
    }
    static var isService: Bool {
        URL(fileURLWithPath: CommandLine.arguments[0]).lastPathComponent.hasPrefix("space-helper-indexer-")
    }
    @MainActor static var connected = false
    @MainActor static var launchNote: String?
    @MainActor static var pid: Int32?

    private static let transport = SharedXPC(service: service) { NSXPCInterface(with: DailyAPI.self) }
    private static let querySupport = QuerySupport()

    private final class QuerySupport: @unchecked Sendable {
        private let lock = NSLock()
        private var supported = false
        var canCancel: Bool { lock.withLock { supported } }
        func update(_ value: Bool) { lock.withLock { supported = value } }
    }

    private final class QueryCancellation: @unchecked Sendable {
        private let lock = NSLock()
        private var action: (() -> Void)?
        private var cancelled = false
        private var finished = false

        func track(_ action: @escaping () -> Void) {
            let run = lock.withLock {
                if cancelled { return true }
                if !finished { self.action = action }
                return false
            }
            if run { action() }
        }

        func cancel() {
            let action = lock.withLock {
                guard !finished, !cancelled else { return nil as (() -> Void)? }
                cancelled = true
                defer { self.action = nil }
                return self.action
            }
            action?()
        }

        func finish() { lock.withLock { finished = true; action = nil } }
    }

    static func send(_ request: DailyRequest) async throws -> DailyResponse {
        guard available, !isService else { throw ServiceFailure.invalid }
        var wire = request
        if request.op == .page && request.search.isEmpty { wire.acceptsDirectoryBatchV1 = true }
        let cancellable = request.op.supportsCancellation
        let dedicated = cancellable && !querySupport.canCancel
        if cancellable && !dedicated, wire.queryID == nil { wire.queryID = UUID() }
        let queryID = wire.queryID
        let data = try JSONEncoder().encode(wire)
        let timeout: Double = [.synchronize, .drain].contains(request.op) ? 180 : (request.op == .probe ? 8 : 45)
        let cancellation = cancellable ? QueryCancellation() : nil
        return try await withTaskCancellationHandler {
            try Task.checkCancellation()
            return try await withCheckedThrowingContinuation { continuation in
                let completion: (Result<DailyResponse, Error>) -> Void = { result in
                    if case let .failure(error) = result, case ServiceFailure.disconnected = error {
                        cancellation?.cancel()
                    }
                    cancellation?.finish()
                    continuation.resume(with: result)
                }
                func submit(_ connection: NSXPCConnection, _ pending: Pending<DailyResponse>,
                            _ received: @escaping () -> Void, _ lost: @escaping () -> Void) {
                    guard let remote = connection.remoteObjectProxyWithErrorHandler({ _ in lost() }) as? DailyAPI else {
                        lost()
                        return
                    }
                    remote.perform(data) { bytes in
                        received()
                        do {
                            var response = try JSONDecoder().decode(DailyResponse.self, from: bytes)
                            guard response.version == request.version else { throw ServiceFailure.incompatible }
                            if let message = response.error { throw DailyFailure(message: message) }
                            if request.op == .probe { querySupport.update(response.supportsQueryCancellation == true) }
                            if let batch = response.directoryBatchV1 {
                                guard request.op == .page, request.search.isEmpty, response.rows == nil else { throw ServiceFailure.invalid }
                                response.rows = try batch.unpack()
                                response.directoryBatchV1 = nil
                            }
                            if !pending.finish(.success(response)), let release = request.discardedPage(in: response) {
                                Task { _ = try? await DailyConnection.send(release) }
                            }
                        } catch { pending.finish(.failure(error)) }
                    }
                    cancellation?.track {
                        pending.finish(.failure(CancellationError()))
                        if let queryID { remote.cancelQuery(queryID.uuidString) }
                    }
                }
                do {
                    if dedicated {
                        let requirement = try Peers.requirement(for: service)
                        let connection = NSXPCConnection(machServiceName: service)
                        connection.setCodeSigningRequirement(requirement)
                        connection.remoteObjectInterface = NSXPCInterface(with: DailyAPI.self)
                        let pending = Pending(connection, timeout: timeout, completion: completion)
                        connection.resume()
                        submit(connection, pending, {}, { pending.finish(.failure(ServiceFailure.disconnected)) })
                    } else {
                        try transport.send(timeout: timeout, resetOnTimeout: !cancellable && request.op != .releaseHistoricalPage,
                                           completion: completion, perform: submit)
                    }
                } catch { completion(.failure(error)) }
            }
        } onCancel: {
            cancellation?.cancel()
        }
    }

    private static func probeWithRetry() async throws -> DailyResponse {
        for delay in [250, 1000, 2500] {
            do { return try await send(.init(op: .probe)) }
            catch ServiceFailure.disconnected { try await Task.sleep(for: .milliseconds(delay)) }
        }
        return try await send(.init(op: .probe))
    }

    /// Only reachable in a diagnostic bundle with an empty, separate catalog.
    @MainActor static func checkIsolatedAccess() async throws {
        let job = agent
        guard job.status == .notFound || job.status == .notRegistered else { throw ServiceFailure.busy }
        do {
            try job.register()
            guard job.status == .enabled else { throw ServiceFailure.disconnected }
            let response = try await send(.init(op: .probe))
            print(response.granted ? "BACKGROUND_ACCESS granted" : "BACKGROUND_ACCESS notVerified")
        } catch {
            if job.status == .enabled || job.status == .requiresApproval { try await job.unregister() }
            throw error
        }
        try await job.unregister()
    }

    // Also runs from AppKit's terminateLater modal loop. Do not require a
    // MainActor continuation here: the termination reply waits for this work.
    static func stopAgent(directory: URL) async throws {
        let job = agent
        if job.status == .enabled {
            _ = try await send(.init(op: .drain))
            try await job.unregister()
        } else if job.status == .requiresApproval {
            try await job.unregister()
        }
        // Unregister can complete before the process exits. Verify the old
        // writer is gone before Sparkle is allowed to replace the bundle.
        for _ in 0..<150 {
            if try ApplicationDataLock.acquire(in: directory) != nil { return }
            try await Task.sleep(for: .milliseconds(100))
        }
        throw ServiceFailure.busy
    }

    /// The caller holds the client lock. A local fallback must also acquire the
    /// original writer lock, even if registration reports an unexpected state.
    @MainActor static func connectIfRequested() async {
        connected = false
        pid = nil
        launchNote = nil
        guard available else { return }
        let job = agent
        let wanted = UserDefaults.standard.bool(forKey: preference)
        do {
            if !wanted {
                if job.status == .enabled {
                    _ = try await send(.init(op: .drain))
                    try await job.unregister()
                } else if job.status == .requiresApproval {
                    try await job.unregister()
                }
                return
            }
            if job.status == .notRegistered || job.status == .notFound { try job.register() }
            guard job.status == .enabled else {
                launchNote = "请先在「系统设置 → 通用 → 登录项与扩展」中允许「Space Helper」，再从菜单栏退出并重新打开应用。"
                return
            }
            var result = try await probeWithRetry()
            // Drain agents that cannot serve the dashboard query protocol.
            if result.granted, !result.supportsDashboard {
                guard job.status == .enabled else { throw ServiceFailure.disconnected }
                try await stopAgent(directory: AppEntry.settingsURL.deletingLastPathComponent())
                guard job.status == .notRegistered || job.status == .notFound else { throw ServiceFailure.incompatible }
                try job.register()
                guard job.status == .enabled else { throw ServiceFailure.disconnected }
                result = try await probeWithRetry()
                guard result.supportsDashboard else { throw ServiceFailure.incompatible }
            }
            guard result.granted else {
                launchNote = "后台进程未通过磁盘访问检查，已保留原监控方式。"
                try await job.unregister()
                return
            }
            connected = true
            pid = result.process
        } catch {
            launchNote = error.localizedDescription
        }
    }
}

struct DailyFailure: LocalizedError {
    let message: String
    var errorDescription: String? { message }
}
