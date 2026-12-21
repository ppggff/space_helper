import Darwin
import Foundation
import SpaceHelperCore
import SpaceHelperEngine
import SpaceHelperProtocol

/// A headless owner of the same per-location controllers used in local mode.
/// Only the UI writes settings.json. The host serializes changes to the set of writers.
@MainActor
final class DailyHost {
    private struct Location {
        let root: String
        let exclusions: Set<String>
        let latency: TimeInterval
        let model: IndexViewModel
        let recorder: DiagnosticsRecorder
        var session = UUID()
        var retryAt = Date.distantPast
        var delay: TimeInterval = 2

        @MainActor mutating func start(at now: Date) {
            session = UUID()
            retryAt = now.addingTimeInterval(delay)
            delay = min(60, delay * 2)
            model.startMonitoring()
        }
    }

    private let settingsURL: URL
    private let volumes: DailyVolumes
    private let probe: () -> DiskAccessStatus
    private var entries = [UUID: Location]()
    private var previous: Task<Void, Never>?
    private let probes = AllocationProbes()
    private let restricted = RestrictedSampler()
    private var restrictedEnabled: Bool {
        !draining && access && DailyConnection.restrictedAvailable &&
            configuration?.restrictedMonitoring == true && configuration?.fileMonitoringRequested == true &&
            configuration?.fullDiskAccessAcknowledged == true
    }
    private var draining = false
    private var access = false
    private var nextProbe = Date.distantPast
    private var lastSettings: Data?
    private var configuration: StoredMonitoringSettings?
    private var previousFree: Int64?

    init(settingsURL: URL, probe: @escaping () -> DiskAccessStatus = DiskAccessSettings.probe) {
        self.settingsURL = settingsURL
        volumes = DailyVolumes(base: settingsURL.deletingLastPathComponent())
        self.probe = probe
        volumes.onMinute = { [weak self] minute in
            await self?.entries.values.first { $0.root == "/" }?.model.reconcileCapacity(minute)
        }
        restricted.onSample = { [weak self] tree, sample in
            guard let self, self.restrictedEnabled else { return }
            for entry in self.entries.values { entry.model.observeRestricted(tree, sample: sample) }
        }
    }

    private func resetRestricted() {
        restricted.poll([])
        for entry in entries.values { entry.model.resetRestrictedBaselines() }
    }

    private func synchronize(force: Bool = false, drain: Bool = false) async throws {
        let earlier = previous
        let operation = Task {
            await earlier?.value
            if drain { self.draining = true }
            try await self.reconcile(force: force)
        }
        previous = Task { _ = try? await operation.value }
        try await operation.value
    }

    private func reconcile(force: Bool) async throws {
        let now = Date()
        if force || now >= nextProbe {
            access = probe().isGranted
            nextProbe = now.addingTimeInterval(30)
        }
        if !draining && access {
            let raw: Data?
            do { raw = try Data(contentsOf: settingsURL) }
            catch CocoaError.fileReadNoSuchFile { raw = nil }
            if raw != lastSettings {
                configuration = try raw.map { try JSONDecoder().decode(StoredMonitoringSettings.self, from: $0) }
                lastSettings = raw
            }
        }
        if draining {
            probes.stop()
            try volumes.drain()
        } else if access && settingsURL.deletingLastPathComponent().lastPathComponent != "access-probe" {
            volumes.reconcile(configuration, force: force)
        }
        let options = configuration
        if !restrictedEnabled { resetRestricted() }
        let requested = !draining && access && options?.fileMonitoringRequested == true
            && options?.fullDiskAccessAcknowledged != false
        let active = requested ? (options?.locations ?? []).filter {
            !$0.isDisk && $0.isEnabled && $0.groupedPaths?.isEmpty != false && $0.path.hasPrefix("/")
                && PathRules.normalize($0.path) == $0.path && $0.isMounted
        } : []
        let latency = options?.fileEventLatencyMS.flatMap(FileEventLatency.init(rawValue:))?.seconds
            ?? FileEventLatency.standard.seconds
        for (id, current) in entries {
            if let spec = active.first(where: { $0.id == id }), current.root == spec.path,
               current.latency == latency, current.exclusions == MonitoringCatalog.exclusions(for: spec, settings: settingsURL) {
                continue
            }
            let finish = current.model.terminationWork()
            try await finish()
            entries[id] = nil
        }
        guard requested, let options else { probes.stop(); return }
        let base = settingsURL.deletingLastPathComponent()
        var slots = MonitoringPhase.startupSlots(inUse: entries.values.filter { $0.model.isStarting }.count)
        for spec in active {
            let id = spec.id
            if var current = entries[id] {
                current.model.updateSettings(calibrationMinutes: options.calibrationMinutes,
                                             historyRetentionDays: options.historyRetentionDays,
                                             lowIOCalibration: options.lowIOCalibration ?? true)
                current.recorder.setEnabled(options.diagnosticsEnabled ?? false)
                if current.model.isMonitoring && !current.model.isStarting {
                    current.delay = 2
                } else if current.model.canStartMonitoring, slots > 0, force || now >= current.retryAt {
                    current.start(at: now)
                    slots -= 1
                }
                entries[id] = current
                continue
            }
            guard slots > 0 else { continue }
            let exclusions = MonitoringCatalog.exclusions(for: spec, settings: settingsURL)
            let url = base.appendingPathComponent("locations/\(id.uuidString).shidx")
            let recorder = DiagnosticsRecorder(rotatingAt: base.appendingPathComponent("Diagnostics/monitor-\(id.uuidString).jsonl"),
                                               limitBytes: 8 * 1024 * 1024, enabled: options.diagnosticsEnabled ?? false,
                                               minimumHistory: 3600, preserveIncidents: true)
            let model = IndexViewModel(snapshotURL: url, calibrationInterval: max(1440, options.calibrationMinutes) * 60,
                                       historyRetentionDays: options.historyRetentionDays,
                                       lowIOCalibration: options.lowIOCalibration ?? true,
                                       fseventsLatency: latency, excludedPaths: exclusions, diagnosticRecorder: recorder)
            model.rootPath = spec.path
            model.setWindowVisible(false)
            var location = Location(root: spec.path, exclusions: exclusions, latency: latency, model: model, recorder: recorder)
            location.start(at: now)
            entries[id] = location
            slots -= 1
        }
    }

    func tick() async {
        do { try await synchronize() } catch { resetRestricted(); return }
        var candidates = Set<RestrictedRoot>()
        if restrictedEnabled {
            for entry in entries.values {
                candidates.formUnion(entry.model.restrictedCandidates())
            }
        }
        restricted.poll(candidates)
        guard !draining, access, let configuration, !entries.isEmpty else { return }
        let free = (try? FileManager.default.attributesOfFileSystem(forPath: "/")[.systemFreeSize] as? NSNumber)?.int64Value
        let urgent = free.map { ($0 - (previousFree ?? $0)).magnitude > 32 * 1024 * 1024 } ?? false
        previousFree = free
        probes.tick(controllers: entries.compactMapValues { $0.model.allocationProbeController },
                    settings: configuration.allocationProbes ?? .init(), urgent: urgent)
    }

    func handle(_ request: DailyRequest) async throws -> DailyResponse {
        guard request.version == 1 else { throw ServiceFailure.incompatible }
        if request.op == .drain {
            try await synchronize(drain: true)
            return DailyResponse()
        }
        guard !draining else { throw ServiceFailure.busy }
        if request.op == .capacity {
            var result = try await volumes.read(request)
            result.granted = access
            return result
        }
        if request.op == .clearDiagnostics {
            try volumes.clearDiagnostics()
            let recorders = entries.values.map(\.recorder)
            try DiagnosticsRecorder.clearInactive(in: settingsURL.deletingLastPathComponent().appendingPathComponent("Diagnostics"),
                                                  prefix: "monitor-", except: recorders)
            for recorder in recorders { try recorder.clear() }
            return DailyResponse()
        }
        if request.op == .probe || request.op == .synchronize || request.id.map({ entries[$0] == nil }) == true {
            try await synchronize(force: request.op == .probe || request.op == .synchronize)
        }
        var response = DailyResponse()
        response.granted = access
        if request.op == .probe {
            response.supportsDirectoryQueries = true
            response.supportsQueryCancellation = true
            response.supportsTimelineSnapshots = true
            response.supportsHistoricalRapid = true
        }
        if request.op == .probe || request.op == .synchronize { return response }
        guard access else { throw DailyFailure(message: "后台进程的磁盘访问验证失败，请在设置中重新验证。") }
        if request.op == .probes {
            response.probeRows = probes.rows
            response.discovered = probes.discoveredLocations
            return response
        }
        guard let id = request.id else { throw ServiceFailure.invalid }
        guard let location = entries[id] else {
            if configuration?.fileMonitoringRequested == true,
               configuration?.locations.contains(where: { $0.id == id && $0.isEnabled && $0.isMounted }) == true {
                response.warming = true
                return response
            }
            throw DailyFailure(message: "后台未启用此位置，请检查监控位置和磁盘连接。")
        }
        response.session = location.session
        response.root = location.root
        let model = location.model
        guard model.isMonitoring else { throw DailyFailure(message: "后台索引启动失败，请检查监控位置。") }
        guard !model.isStarting else { response.warming = true; return response }
        let path = request.directory ?? location.root
        guard path.hasPrefix("/"), path == PathRules.normalize(path), !path.utf8.contains(0),
              PathRules.contains(path, under: location.root),
              request.paths.allSatisfy({ $0.hasPrefix("/") && $0 == PathRules.normalize($0) &&
                  !$0.utf8.contains(0) && PathRules.contains($0, under: location.root) }),
              request.search.utf8.count <= 16384 else { throw ServiceFailure.invalid }
        switch request.op {
        case .directoryCount: response.directEntryCount = try await model.directEntryCount(at: path)
        case .coverage: response.issues = await model.coverageIssues()
        case .calibrate: model.calibrateFromClient(at: request.directory)
        case .clear: model.clearChangeHistory()
        case .paths: response.pathStates = await model.activityPaths(request.paths, includeHistory: request.includeHistory,
                                                                    requestedInterval: request.interval)
        case .rapid:
            guard request.paths.isEmpty,
                  let minimum = request.rapidMinimumMB.flatMap(RapidChangeThreshold.init(rawValue:)),
                  let direction = request.rapidDirection,
                  ChangeInterval.allCases.contains(where: { $0.seconds == request.interval })
            else { throw ServiceFailure.invalid }
            if let options = request.analysisOptions {
                guard (1...50_000).contains(options.limit), options.toggled.count <= 50_000 else {
                    throw ServiceFailure.invalid
                }
                guard request.from == nil, request.through == nil else { throw ServiceFailure.invalid }
                response.analysis = try await model.queries.analysisPage(directory: path, interval: request.interval,
                    threshold: minimum, options: options, samples: restrictedEnabled ? restricted.samples : nil,
                    snapshotID: request.analysisSnapshot)
                return response
            }
            if let snapshot = request.analysisSnapshot {
                response.historicalRapid = try await model.queries.historicalRapid(directory: path, snapshotID: snapshot,
                    interval: request.interval, threshold: minimum, direction: direction, depth: request.rapidDepth ?? .smart)
                return response
            }
            response.rapid = try await model.queries.rapidPage(directory: path, interval: request.interval,
                                                       threshold: minimum, direction: direction, depth: request.rapidDepth ?? .smart,
                                                       samples: restrictedEnabled ? restricted.samples : nil)
        case .historicalDirectory:
            guard let at = request.from, request.through.map({ at < $0 }) ?? true else { throw ServiceFailure.invalid }
            response.historicalDirectory = try await model.queries.historicalDirectory(directory: path, at: at, through: request.through)
        case .page, .chart, .activity:
            return try await model.readForClient(request, directory: path, response: response,
                                                 samples: restrictedEnabled ? restricted.samples : nil,
                                                 failures: restricted.failed)
        default: throw ServiceFailure.invalid
        }
        return response
    }

    static func run(settings: URL) throws {
        guard DailyConnection.available, getuid() != 0, geteuid() == getuid(), getppid() == 1 else { throw ServiceFailure.invalid }
        umask(0o077)
        guard let lock = try ApplicationDataLock.acquire(in: settings.deletingLastPathComponent()) else { return }
        let host = DailyHost(settingsURL: settings)
        let listener = NSXPCListener(machServiceName: DailyConnection.service)
        let requirement = try Peers.requirement(for: DailyConnection.client)
        let endpoint = DailyEndpoint(host: host, requirement: requirement)
        listener.setConnectionCodeSigningRequirement(requirement)
        listener.delegate = endpoint
        signal(SIGTERM, SIG_IGN)
        let termination = DispatchSource.makeSignalSource(signal: SIGTERM, queue: .main)
        termination.setEventHandler {
            listener.invalidate()
            Task { @MainActor in
                do { try await host.synchronize(drain: true); exit(0) }
                catch { exit(1) }
            }
        }
        termination.resume()
        listener.resume()
        let upkeep = Task { @MainActor in
            while !Task.isCancelled {
                await host.tick()
                try? await Task.sleep(for: .seconds(2))
            }
        }
        withExtendedLifetime((lock, endpoint, listener, termination, upkeep)) { RunLoop.main.run() }
    }
}

private final class DailyEndpoint: NSObject, NSXPCListenerDelegate {
    let host: DailyHost
    let requirement: String

    init(host: DailyHost, requirement: String) {
        self.host = host
        self.requirement = requirement
    }

    func listener(_ listener: NSXPCListener, shouldAcceptNewConnection connection: NSXPCConnection) -> Bool {
        guard connection.effectiveUserIdentifier == geteuid() else { return false }
        connection.setCodeSigningRequirement(requirement)
        connection.exportedInterface = NSXPCInterface(with: DailyAPI.self)
        let client = DailyClient(host: host)
        connection.exportedObject = client
        connection.invalidationHandler = { [weak client] in client?.cancelAll() }
        connection.interruptionHandler = { [weak client] in client?.cancelAll() }
        connection.resume()
        return true
    }
}

private final class DailyClient: NSObject, DailyAPI {
    private let host: DailyHost
    private let lock = NSLock()
    private var queries: [UUID: Task<Void, Never>] = [:]
    private var closed = false

    init(host: DailyHost) { self.host = host }

    func perform(_ request: Data, reply: @escaping (Data) -> Void) {
        guard request.count <= 8 * 1024 * 1024,
              let value = try? JSONDecoder().decode(DailyRequest.self, from: request) else {
            reply((try? JSONEncoder().encode(DailyResponse(error: ServiceFailure.invalid.localizedDescription))) ?? Data())
            return
        }
        let queryID = value.op.supportsCancellation ? (value.queryID ?? UUID()) : nil
        let accepted = lock.withLock {
            guard !closed, queryID.map({ queries[$0] == nil }) != false else { return false }
            let work = Task.detached { [self] in
                defer {
                    if let queryID { lock.withLock { queries[queryID] = nil } }
                }
                var output: DailyResponse
                do {
                    try Task.checkCancellation()
                    output = try await host.handle(value)
                    try Task.checkCancellation()
                    if value.op == .page, value.search.isEmpty, value.acceptsDirectoryBatchV1 == true,
                       let rows = output.rows, rows.count >= DailyDirectoryBatch.minimumCount {
                        output.directoryBatchV1 = DailyDirectoryBatch(rows)
                        output.rows = nil
                    }
                } catch { output = DailyResponse(error: error.localizedDescription) }
                reply((try? JSONEncoder().encode(output)) ?? Data())
            }
            if let queryID { queries[queryID] = work }
            return true
        }
        if !accepted { reply((try? JSONEncoder().encode(DailyResponse(error: ServiceFailure.invalid.localizedDescription))) ?? Data()) }
    }

    func cancelQuery(_ id: String) {
        guard let id = UUID(uuidString: id) else { return }
        lock.withLock { queries[id] }?.cancel()
    }

    func cancelAll() {
        let active = lock.withLock {
            closed = true
            return Array(queries.values)
        }
        for query in active { query.cancel() }
    }
}
