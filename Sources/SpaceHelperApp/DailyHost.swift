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
        let attachment: PassiveMounts.Key?
        let model: DailyMonitor
        let recorder: DiagnosticsRecorder
        var session = UUID()
        var retryAt = Date.distantPast
        var delay: TimeInterval = 2
        var closeRetry: Date?
        var closeDelay: TimeInterval = 5

        @MainActor mutating func start(at now: Date) {
            session = UUID()
            retryAt = now.addingTimeInterval(delay)
            delay = min(60, delay * 2)
            model.startMonitoring()
        }
    }

    private let settingsURL: URL
    private let volumes: DailyVolumes
    private let probe: @Sendable () -> DiskAccessReading
    private let recheckDelay: Duration
    /// Keyed by dataset, so that locations with the same one share its writer.
    private var entries = [UUID: Location]()
    private let datasets: DatasetRegistryFile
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
    private var included: [MonitorLocation] = []
    private let mountedDisks: @Sendable () -> [MountedDisk]
    private let allowsDiskImages: Bool
    private let presence = FolderPresence()
    private var availability = [UUID: LocationAvailability]()
    private var previousFree: Int64?

    init(settingsURL: URL, recheckDelay: Duration = .seconds(1),
         probe: @escaping @Sendable () -> DiskAccessReading = { DiskAccessSettings.read() },
         mountedDisks: @escaping @Sendable () -> [MountedDisk] = { MountedDisk.localVolumes() },
         allowsDiskImages: Bool = false) {
        self.settingsURL = settingsURL
        self.recheckDelay = recheckDelay
        datasets = DatasetRegistryFile(settings: settingsURL)
        volumes = DailyVolumes(base: settingsURL.deletingLastPathComponent())
        self.mountedDisks = mountedDisks
        self.allowsDiskImages = allowsDiskImages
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
        // An access check in progress then ends without another attempt.
        if drain { draining = true }
        let earlier = previous
        let operation = Task {
            await earlier?.value
            try await self.reconcile(force: force)
        }
        previous = Task { _ = try? await operation.value }
        try await operation.value
    }

    private func checkAccess() async {
        let status = await DiskAccessSettings.verify(granted: access, delay: recheckDelay,
                                                     cancelled: { draining }, probe: probe, report: recordAccess)
        if let status { access = status.isGranted }
    }

    private func recordAccess(_ reading: DiskAccessReading, _ attempt: Int, _ seconds: TimeInterval) {
        guard reading.status != .granted || seconds >= 1 else { return }
        var event = DiagnosticsEvent(category: "disk_access_check")
        event.durationMilliseconds = seconds * 1000
        event.details = reading.errors.mapValues(String.init)
        event.details["status"] = String(describing: reading.status)
        event.details["attempt"] = String(attempt)
        for entry in entries.values { entry.recorder.record(event, preserve: true) }
    }

    private func reconcile(force: Bool) async throws {
        if !draining && (force || Date() >= nextProbe) {
            await checkAccess()
            nextProbe = Date().addingTimeInterval(30)
        }
        let now = Date()
        var mounted: [MountedDisk] = []
        if !draining && access {
            let raw: Data?
            do { raw = try Data(contentsOf: settingsURL) }
            catch CocoaError.fileReadNoSuchFile { raw = nil }
            if raw != lastSettings {
                var stored = try raw.map { try JSONDecoder().decode(StoredMonitoringSettings.self, from: $0) }
                if let locations = stored?.locations { stored?.locations = datasets.resolving(locations) }
                configuration = stored
                lastSettings = raw
            }
            // A failing disk can block this for a long time. Requests for others are still answered.
            let checked = configuration?.locations.filter { !$0.isDisk } ?? []
            let (found, disks) = await Task.detached(priority: .utility) { [mountedDisks, allowsDiskImages, presence] in
                let disks = mountedDisks()
                let states = checked.map { ($0.id, presence.state($0, mounted: disks, allowsDiskImages: allowsDiskImages)) }
                return (Dictionary(states) { first, _ in first }, disks)
            }.value
            mounted = disks
            availability = found.mapValues(\.availability)
            // The window may not be open to record the new path.
            for index in configuration?.locations.indices ?? 0..<0 {
                guard let mountPath = found[configuration!.locations[index].id]?.mountPath else { continue }
                configuration!.locations[index].follow(to: mountPath)
            }
            included = []
            if var configuration, datasets.isReadable {
                let removing = configuration.pendingRemovalIDs ?? []
                let inclusion = DiskInclusion(mounted: mounted, datasets: datasets.registry.datasets,
                                              rules: configuration.diskRules ?? [:])
                configuration.locations = inclusion.limitingWholeDiskShares(configuration.locations, removing: removing)
                self.configuration = configuration
                included = inclusion.locations(for: configuration.locations, removing: removing)
                    .filter { location in mounted.contains { $0.volumeUUID == location.volumeUUID } }
                let kept = included
                let states = await Task.detached(priority: .utility) { [allowsDiskImages, presence] in
                    kept.map { ($0.id, presence.state($0, mounted: disks, allowsDiskImages: allowsDiskImages).availability) }
                }.value
                for (id, state) in states { availability[id] = state }
                try? datasets.update(configuration.locations + datasets.registered(
                    included, monitoring: configuration.fileMonitoringRequested == true), removing: removing)
            }
        }
        var closeError: Error?
        if draining {
            probes.stop()
            do { try volumes.drain() } catch { closeError = error }
        } else if access && settingsURL.deletingLastPathComponent().lastPathComponent != "access-probe" {
            volumes.reconcile(configuration, mounted: mounted, force: force)
        }
        presence.retain(Set(monitoredLocations.map(\.id)))
        func attachment(_ spec: MonitorLocation) -> PassiveMounts.Key? {
            mounted.first { $0.volumeUUID == spec.volumeUUID && $0.path == spec.mountPath }?.attachment
        }
        let options = configuration
        if !restrictedEnabled { resetRestricted() }
        let requested = !draining && access && options?.fileMonitoringRequested == true
            && options?.fullDiskAccessAcknowledged != false
        // Locations that only show a part of the data read it from its owner.
        let active = requested ? monitoredLocations.filter {
            $0.ownsData && !$0.isDisk && $0.isEnabled && $0.groupedPaths?.isEmpty != false && $0.path.hasPrefix("/")
                && PathRules.normalize($0.path) == $0.path && availability[$0.id] == .connected
        } : []
        let latency = options?.fileEventLatencyMS.flatMap(FileEventLatency.init(rawValue:))?.seconds
            ?? FileEventLatency.standard.seconds
        for (id, var current) in entries {
            // A failed close still owns its data. Finish closing even if
            // settings revert or the identical mount comes back meanwhile.
            if let retry = current.closeRetry, !force, !draining, now < retry { continue }
            if current.closeRetry == nil, let spec = active.first(where: { $0.storageID == id }), current.root == spec.path, !current.model.needsReopening,
               current.attachment == attachment(spec), current.latency == latency, current.exclusions == spec.exclusions(settings: settingsURL) {
                continue
            }
            do {
                try await current.model.close()
                entries[id] = nil
            } catch {
                current.closeRetry = now + current.closeDelay
                current.closeDelay = min(300, current.closeDelay * 2)
                entries[id] = current
                closeError = closeError ?? error
            }
        }
        // Never acknowledge an explicit drain/removal before the checkpoint.
        // A background tick must still maintain every other healthy dataset.
        if let closeError, force || draining { throw closeError }
        guard requested, let options else { probes.stop(); return }
        let base = settingsURL.deletingLastPathComponent()
        var slots = MonitoringPhase.startupSlots(inUse: entries.values.filter { $0.model.isStarting }.count)
        for spec in active {
            let id = spec.storageID
            if var current = entries[id] {
                guard current.closeRetry == nil else { continue }
                current.model.updateSettings(calibrationMinutes: options.calibrationMinutes,
                                             historyRetentionDays: options.historyRetentionDays,
                                             lowIOCalibration: options.lowIOCalibration ?? true)
                current.recorder.setEnabled(options.diagnosticsEnabled ?? false)
                if current.model.isMonitoring && !current.model.isStarting {
                    current.delay = 2
                    current.model.maintain(now: now)
                } else if current.model.canStartMonitoring, slots > 0, force || now >= current.retryAt,
                          now >= current.model.retryTime ?? now {
                    current.start(at: now)
                    slots -= 1
                }
                entries[id] = current
                continue
            }
            guard slots > 0 else { continue }
            let exclusions = spec.exclusions(settings: settingsURL)
            let url = base.appendingPathComponent("locations/\(id.uuidString).shidx")
            let recorder = DiagnosticsRecorder(rotatingAt: base.appendingPathComponent("Diagnostics/monitor-\(id.uuidString).jsonl"),
                                               limitBytes: 8 * 1024 * 1024, enabled: options.diagnosticsEnabled ?? false,
                                               minimumHistory: 3600, preserveIncidents: true, summarizeReconciliations: true)
            let model = DailyMonitor(root: spec.path, volumeUUID: spec.volumeUUID, snapshotURL: url, calibrationInterval: max(1440, options.calibrationMinutes) * 60,
                                       historyRetentionDays: options.historyRetentionDays,
                                       lowIOCalibration: options.lowIOCalibration ?? true,
                                       fseventsLatency: latency, excludedPaths: exclusions, diagnosticRecorder: recorder)
            var location = Location(root: spec.path, exclusions: exclusions, latency: latency, attachment: attachment(spec), model: model, recorder: recorder)
            location.start(at: now)
            entries[id] = location
            slots -= 1
        }
    }

    private var monitoredLocations: [MonitorLocation] { (configuration?.locations ?? []) + included }

    /// Takes the ID of a location.
    private func entry(for id: UUID) -> Location? {
        guard let spec = monitoredLocations.first(where: { $0.id == id && $0.isEnabled }),
              let value = entries[spec.storageID], value.closeRetry == nil else { return nil }
        return value
    }

    func tick() async {
        do { try await synchronize() } catch { resetRestricted(); return }
        var candidates = Set<RestrictedRoot>()
        if restrictedEnabled {
            for entry in entries.values {
                entry.model.refreshRestrictedCandidates()
                candidates.formUnion(entry.model.restrictedCandidates)
            }
        }
        restricted.poll(candidates)
        guard !draining, access, let configuration, !entries.isEmpty else { return }
        let free = (try? FileManager.default.attributesOfFileSystem(forPath: "/")[.systemFreeSize] as? NSNumber)?.int64Value
        let urgent = free.map { ($0 - (previousFree ?? $0)).magnitude > 32 * 1024 * 1024 } ?? false
        previousFree = free
        let controllers = monitoredLocations.filter(\.ownsData).compactMap { location in
            entry(for: location.id)?.model.allocationProbeController.map { (location.id, $0) }
        }
        let owners = monitoredLocations.compactMap { location -> (String, IndexController)? in
            guard location.ownsData, location.volumeUUID != nil, let controller = entry(for: location.id)?.model.allocationProbeController else { return nil }
            return (location.mountPath, controller)
        }
        volumes.observeActivity(Dictionary(owners) { VolumeDiagnostics.olderActivity($0, $1) ? $1 : $0 })
        probes.tick(controllers: Dictionary(controllers) { first, _ in first },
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
        // Releasing a stale query after eject or stop must not reopen an index.
        if request.op == .releaseHistoricalPage, let id = request.id, entry(for: id) == nil {
            return DailyResponse()
        }
        // A client gives up on a slow probe. Access that was granted is checked in the background anyway.
        if request.op == .probe && !access || request.op == .synchronize || request.id.map({ entry(for: $0) == nil }) == true {
            try await synchronize(force: request.op == .probe || request.op == .synchronize)
        }
        var response = DailyResponse()
        response.granted = access
        if request.op == .probe {
            response.supportsDirectoryQueries = true
            response.supportsQueryCancellation = true
            response.supportsTimelineSnapshots = true
            response.supportsHistoricalRapid = true
            response.supportsMinuteRanges = true
            response.supportsDiskOptIn = true
        }
        if request.op == .probe || request.op == .synchronize { return response }
        guard access else { throw DailyFailure(message: "后台进程的磁盘访问验证失败，请在设置中重新验证。") }
        if request.op == .probes {
            response.probeRows = probes.rows
            response.discovered = probes.discoveredLocations
            return response
        }
        guard let id = request.id else { throw ServiceFailure.invalid }
        guard let location = entry(for: id), let view = monitoredLocations.first(where: { $0.id == id }) else {
            if configuration?.fileMonitoringRequested == true,
               monitoredLocations.contains(where: { $0.id == id && $0.isEnabled && availability[$0.id] == .connected }) == true {
                response.warming = true
                return response
            }
            throw DailyFailure(message: "后台未启用此位置，请检查监控位置和磁盘连接。")
        }
        response.session = location.session
        response.root = view.path
        let model = location.model
        guard model.isMonitoring else { throw DailyFailure(message: "后台索引启动失败，请检查监控位置。") }
        if model.isStarting {
            response.warming = true
            guard model.canRead, [.page, .directoryCount, .paths, .activity, .chart].contains(request.op) else { return response }
        }
        var queries = model.queries
        queries.rootPath = view.path
        queries.samples = restrictedEnabled ? restricted.samples : nil
        return try await queries.answer(request, response: response, failures: restricted.failed, diagnostics: location.recorder,
                                        maintenance: model.maintenance, calibrate: model.calibrateFromClient(at:), clear: model.clearChangeHistory)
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
                    if Task.isCancelled {
                        if let release = value.discardedPage(in: output) { _ = try? await host.handle(release) }
                        throw CancellationError()
                    }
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
