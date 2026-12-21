import Foundation
import SpaceHelperCore

struct DailyCapacity: Codable, Sendable {
    var reports: [ChangeInterval: VolumeCapacityReport]
    var earliest: Date?
}

/// Only the process holding instance.lock may operate these samplers.
@MainActor
final class DailyVolumes {
    private struct Source {
        let disk: MountedDisk
        let sampler: VolumeDiagnostics
        var latest: DailyCapacity?
    }

    var onMinute: (@MainActor (CapacityMinute) async -> DiagnosticsEvent?)?
    private let base: URL
    private var sources: [UUID: Source] = [:]
    private let startup = MountedDisk.startup.location.id
    private var nextMountCheck = Date.distantPast
    private var retention = 7
    private var logging = false

    init(base: URL) { self.base = base }

    func reconcile(_ configuration: StoredMonitoringSettings?, force: Bool) {
        let days = configuration?.historyRetentionDays ?? 7
        let enabled = configuration?.diagnosticsEnabled ?? false
        let now = Date()
        guard force || now >= nextMountCheck || days != retention || enabled != logging else { return }
        nextMountCheck = now.addingTimeInterval(10)
        let mounted = MountedDisk.localVolumes()
        for (id, source) in sources where !mounted.contains(source.disk) {
            source.sampler.stop()
            source.sampler.flushHistory()
            sources[id] = nil
        }
        for disk in mounted {
            let id = configuration?.locations.first(where: disk.matches)?.id ?? disk.location.id
            let key = disk.path == "/" ? startup : id
            if let existing = sources[key] {
                if retention != days { existing.sampler.setRetention(days) }
                if key == startup, logging != enabled { existing.sampler.setEnabled(enabled) }
                continue
            }
            let primary = key == startup
            let log = primary ? "volume-capacity.jsonl" : "disk-\(id.uuidString).jsonl"
            let folder = primary ? "VolumeHistory" : "DiskHistory/\(id.uuidString)"
            let sampler = VolumeDiagnostics(url: base.appendingPathComponent("Diagnostics/" + log),
                                            historyDirectory: base.appendingPathComponent(folder),
                                            mountPath: disk.path, volumeUUID: disk.volumeUUID)
            sources[key] = Source(disk: disk, sampler: sampler)
            sampler.start(retentionDays: days, diagnosticsEnabled: primary && enabled, onMinute: { [weak self] minute in
                await self?.onMinute?(minute)
            }) { [weak self, weak sampler] reports, start, _ in
                Task { @MainActor in
                    guard let self, let sampler, self.sources[key]?.sampler === sampler else { return }
                    self.sources[key]?.latest = DailyCapacity(reports: reports, earliest: start)
                }
            }
        }
        retention = days
        logging = enabled
    }

    func read(_ request: DailyRequest) async throws -> DailyResponse {
        var result = DailyResponse()
        if request.historicalCapacityReport == true {
            guard let from = request.from, request.through.map({ $0 >= from && $0.timeIntervalSince(from) <= 93 * 86400 }) ?? true
            else { throw POSIXError(.EINVAL) }
            result.volumeReport = await sources[request.id ?? startup]?.sampler.historicalReport(from: from, through: request.through)
        } else if let start = request.from, let end = request.through {
            guard start <= end, end.timeIntervalSince(start) <= 93 * 86400 else { throw POSIXError(.EINVAL) }
            result.volumeTrend = await sources[request.id ?? startup]?.sampler.trend(in: start...end)
        } else {
            result.primaryCapacity = sources[startup]?.latest
            result.otherCapacity = sources.filter { $0.key != startup }.compactMapValues(\.latest)
        }
        return result
    }

    func clearDiagnostics() throws { try sources[startup]?.sampler.clear() }

    func drain() throws {
        for source in sources.values { source.sampler.stop() }
        for source in sources.values { try source.sampler.commitHistory() }
        sources.removeAll()
    }
}
