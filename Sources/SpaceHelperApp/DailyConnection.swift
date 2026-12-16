import Foundation
import ServiceManagement
import SpaceHelperCore
import SpaceHelperProtocol

/// This interface is only exported by the current user's signed indexer.
/// Location IDs resolve against the catalog on disk, never an IPC-supplied storage URL.
@objc(SHDailyMonitorV1) protocol DailyAPI {
    func perform(_ request: Data, reply: @escaping (Data) -> Void)
}

struct DailyRequest: Codable, Sendable {
    enum Operation: String, Codable {
        case probe, synchronize, page, directoryCount, chart, activity, rapid, paths, coverage, calibrate, clear, probes, drain, capacity, clearDiagnostics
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
    var paths: [String] = []
    var includeHistory = false
    var knownRevision: UInt64?
    var knownSession: UUID?
    var knownSupplements: [RestrictedRoot: TreeSize]?
    var from: Date?
    var through: Date?
    var rapidMinimumMB: Int?
    var rapidDirection: RapidChangeDirection?
    var rapidDepth: RapidDepth?
    var analysisOptions: AnalysisOptions?
    var acceptsDirectoryBatchV1: Bool?
    var directoryToken: UUID?
}

struct DailyResponse: Codable, Sendable {
    var version = 1
    var process = getpid()
    var error: String?
    var granted = false
    var supportsDirectoryQueries: Bool?
    var session: UUID?
    var root: String?
    var revision: UInt64?
    var records = 0
    var status: MonitoringStatus?
    var warming = false
    var rootTotals: DirectoryTotals?
    var directoryTotals: DirectoryTotals?
    var directEntryCount: Int?
    var rows: [SearchResult]?
    var directoryBatchV1: DailyDirectoryBatch?
    var directoryToken: UUID?
    var changedPaths: Set<String>?
    var rapid: RapidChangePage?
    var analysis: DirectoryAnalysis?
    var uncovered: [String] = []
    var history: ActivityReport?
    var earliest: Date?
    var chart: ActivityTrendHistory?
    var issues: [ScanIssue] = []
    var pathStates: [String: ActivityPathStatus] = [:]
    var nextCalibration: Date?
    var lastLocalCalibration: Date?
    var probeRows: [UUID: [AllocationProbeRow]] = [:]
    var discovered: Set<UUID> = []
    var primaryCapacity: DailyCapacity?
    var otherCapacity: [UUID: DailyCapacity]?
    var volumeTrend: VolumeCapacityTrend?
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

    // Each query owns a single XPC connection. Publish it only after resume,
    // including the race where the caller cancelled before setup completed.
    private final class QueryCancellation: @unchecked Sendable {
        private let lock = NSLock()
        private var call: Pending<DailyResponse>?

        func track(_ pending: Pending<DailyResponse>) {
            lock.withLock { call = pending }
            if Task.isCancelled { cancel() }
        }

        func cancel() {
            let pending = lock.withLock { call }
            pending?.finish(.failure(CancellationError()))
        }
    }

    static func send(_ request: DailyRequest) async throws -> DailyResponse {
        guard available, !isService else { throw ServiceFailure.invalid }
        var wire = request
        if request.op == .page && request.search.isEmpty { wire.acceptsDirectoryBatchV1 = true }
        let data = try JSONEncoder().encode(wire)
        let connection = NSXPCConnection(machServiceName: service)
        connection.setCodeSigningRequirement(try Peers.requirement(for: service))
        connection.remoteObjectInterface = NSXPCInterface(with: DailyAPI.self)
        let timeout: Double = [.synchronize, .drain].contains(request.op) ? 180 : (request.op == .probe ? 8 : 45)
        let cancellation = request.op == .page || request.op == .rapid ? QueryCancellation() : nil
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                let pending = Pending<DailyResponse>(connection, timeout: timeout) { continuation.resume(with: $0) }
                connection.resume()
                guard let remote = connection.remoteObjectProxyWithErrorHandler({ _ in
                    pending.finish(.failure(ServiceFailure.disconnected))
                }) as? DailyAPI else { pending.finish(.failure(ServiceFailure.disconnected)); return }
                remote.perform(data) { bytes in
                    do {
                        var response = try JSONDecoder().decode(DailyResponse.self, from: bytes)
                        guard response.version == request.version else { throw ServiceFailure.incompatible }
                        if let message = response.error { throw DailyFailure(message: message) }
                        if let batch = response.directoryBatchV1 {
                            guard request.op == .page, request.search.isEmpty, response.rows == nil else { throw ServiceFailure.invalid }
                            response.rows = try batch.unpack()
                            response.directoryBatchV1 = nil
                        }
                        pending.finish(.success(response))
                    } catch { pending.finish(.failure(error)) }
                }
                cancellation?.track(pending)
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
            // Old V1 agents understand probe and drain, but cannot decode
            // directoryCount or rapid. Never attach the new UI to one.
            if result.granted, result.supportsDirectoryQueries != true {
                guard job.status == .enabled else { throw ServiceFailure.disconnected }
                try await stopAgent(directory: AppEntry.settingsURL.deletingLastPathComponent())
                guard job.status == .notRegistered || job.status == .notFound else { throw ServiceFailure.incompatible }
                try job.register()
                guard job.status == .enabled else { throw ServiceFailure.disconnected }
                result = try await probeWithRetry()
                guard result.supportsDirectoryQueries == true else { throw ServiceFailure.incompatible }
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
