import Combine
import Foundation
import SpaceHelperCore

struct AllocationProbeSettings: Codable, Equatable, Sendable {
    var intervalSeconds = 60
    var filesPerRound = 32

    var interval: TimeInterval { TimeInterval(min(600, max(10, intervalSeconds))) }
    var budget: Int { min(512, max(1, filesPerRound)) }
}

struct AllocationProbeRow: Identifiable, Equatable, Codable, Sendable {
    var id: String { path }
    let path: String
    let logical: UInt64
    let allocated: UInt64
    let lastAttempt: Date?
    let nextAttempt: Date
    let unreadable: Bool
}

@MainActor
final class AllocationProbes: ObservableObject {
    @Published private(set) var rows: [UUID: [AllocationProbeRow]] = [:]
    @Published private(set) var discoveredLocations: Set<UUID> = []

    private struct Key: Hashable, Sendable {
        let identity: FileIdentity
        let path: String
    }

    private struct Candidate: Sendable {
        let location: UUID
        let controller: IndexController
        let metadata: FileMetadata

        var key: Key { Key(identity: metadata.identity, path: metadata.path) }
        var volume: UInt64 {
            metadata.physicalDeviceID == 0
                ? UInt64(UInt32(bitPattern: metadata.identity.deviceID))
                : metadata.physicalDeviceID
        }
    }

    private struct ProbeState {
        let discovered: Date
        var lastAttempt: Date?
        var lastGrowth: Date?
        var unreadable = false

        var priorityDate: Date { lastAttempt ?? discovered }
    }

    private struct Round {
        var lastRegular: Date?
        var attempts: [Date] = []
    }

    private struct Observation: Sendable {
        let key: Key
        let changed: FileMetadata?
        let missing: Bool
        let unreadable: Bool
        let grew: Bool
    }

    private var states: [Key: ProbeState] = [:]
    private var rounds: [UInt64: Round] = [:]
    private var task: Task<Void, Never>?
    private var urgent = false

    func tick(controllers: [UUID: IndexController], settings: AllocationProbeSettings, urgent: Bool) {
        self.urgent = self.urgent || urgent
        guard task == nil else { return }
        guard !controllers.isEmpty else {
            if !rows.isEmpty { rows = [:] }
            if !discoveredLocations.isEmpty { discoveredLocations = [] }
            states.removeAll()
            self.urgent = false
            return
        }
        task = Task { [weak self] in
            guard let self else { return }
            defer { self.task = nil }
            let worker = Task.detached(priority: .utility) {
                var collected: [Candidate] = []
                for (location, controller) in controllers {
                    while !Task.isCancelled && !controller.discoverAllocationProbeRows() {
                        try? await Task.sleep(for: .milliseconds(35))
                    }
                    guard !Task.isCancelled else { break }
                    collected += controller.allocationProbeCandidates().map {
                        Candidate(location: location, controller: controller, metadata: $0)
                    }
                }
                return collected
            }
            let candidates = await withTaskCancellationHandler {
                await worker.value
            } onCancel: {
                worker.cancel()
            }
            guard !Task.isCancelled else { return }
            let byFile = Dictionary(grouping: candidates, by: \.key)
            let now = Date()
            self.states = self.states.filter { byFile[$0.key] != nil }
            for key in byFile.keys where self.states[key] == nil {
                self.states[key] = ProbeState(discovered: now)
            }
            let order = self.plan(byFile, settings: settings, now: now, urgent: self.urgent)
            if !order.isEmpty { self.urgent = false }
            let batch = order.compactMap { byFile[$0] }
            var observations: [Key: Observation] = [:]
            if !batch.isEmpty {
                let reads = Task.detached(priority: .utility) { Self.read(batch) }
                let values = await withTaskCancellationHandler {
                    await reads.value
                } onCancel: {
                    reads.cancel()
                }
                guard !Task.isCancelled else { return }
                for item in values {
                    self.states[item.key]?.lastAttempt = now
                    self.states[item.key]?.unreadable = item.unreadable
                    if item.grew { self.states[item.key]?.lastGrowth = now }
                    observations[item.key] = item
                }
            }
            self.publish(candidates, observations: observations, settings: settings, now: now)
            let discovered = Set(controllers.keys)
            if discovered != self.discoveredLocations { self.discoveredLocations = discovered }
        }
    }

    func publishRemote(_ remote: [UUID: [AllocationProbeRow]], discovered: Set<UUID>) {
        if rows != remote { rows = remote }
        if discoveredLocations != discovered { discoveredLocations = discovered }
    }

    func stop() {
        task?.cancel()
        urgent = false
    }

    private func ordered(_ keys: [Key]) -> [Key] {
        keys.sorted {
            let first = states[$0]?.priorityDate ?? .distantPast
            let second = states[$1]?.priorityDate ?? .distantPast
            if first != second { return first < second }
            let lhsNew = states[$0]?.lastAttempt == nil
            let rhsNew = states[$1]?.lastAttempt == nil
            return lhsNew != rhsNew ? lhsNew : $0.path < $1.path
        }
    }

    private func plan(_ candidates: [Key: [Candidate]], settings: AllocationProbeSettings,
                      now: Date, urgent: Bool) -> [Key] {
        let perVolume = Dictionary(grouping: candidates.keys) { candidates[$0]?.first?.volume ?? 0 }
        var batch: [Key] = []
        for (volume, keys) in perVolume {
            var round = rounds[volume, default: Round()]
            round.attempts.removeAll { now.timeIntervalSince($0) >= settings.interval }
            let regular = round.lastRegular.map { now.timeIntervalSince($0) >= settings.interval } ?? true
            let remaining = max(0, settings.budget - round.attempts.count)
            var selected: [Key] = []
            if (regular || urgent) && remaining > 0 {
                let waiting = ordered(keys)
                selected = Array(waiting.prefix(remaining))
                if regular {
                    round.lastRegular = now
                } else if selected.count > 1,
                          let growing = waiting.dropFirst(selected.count).first(where: {
                              states[$0]?.lastGrowth.map { now.timeIntervalSince($0) < settings.interval * 3 } ?? false
                          }) {
                    // Reserve the rest of an early round for the oldest entries.
                    selected[selected.count - 1] = growing
                }
                round.attempts += Array(repeating: now, count: selected.count)
                batch += selected
            }
            rounds[volume] = round
        }
        return batch
    }

    nonisolated private static func read(_ batch: [[Candidate]]) -> [Observation] {
        let scanner = DirectoryScanner()
        var completed: [Observation] = []
        for group in batch {
            guard !Task.isCancelled, let first = group.first else { break }
            do {
                let observed = try scanner.metadata(at: first.metadata.path)
                var accepted = false
                for item in group {
                    let applied = item.controller.applyAllocationProbe(expected: item.metadata, observed: observed)
                    accepted = accepted || applied
                }
                completed.append(Observation(key: first.key, changed: accepted ? observed : nil,
                                             missing: accepted && observed == nil, unreadable: false,
                                             grew: accepted && (observed?.allocatedSize ?? 0) > first.metadata.allocatedSize))
            } catch {
                completed.append(Observation(key: first.key, changed: nil, missing: false, unreadable: true, grew: false))
            }
        }
        return completed
    }

    private func publish(_ candidates: [Candidate], observations: [Key: Observation],
                         settings: AllocationProbeSettings, now: Date) {
        var next: [Key: Date] = [:]
        let active = candidates.filter { observations[$0.key]?.missing != true }
        let volumes = Dictionary(grouping: active, by: \.volume)
        for (volume, members) in volumes {
            let keys = ordered(Array(Set(members.map(\.key))))
            let round = rounds[volume]
            let earliest = max(now, round?.lastRegular?.addingTimeInterval(settings.interval) ?? now)
            for (index, key) in keys.enumerated() {
                next[key] = earliest.addingTimeInterval(Double(index / settings.budget) * settings.interval)
            }
        }
        let grouped = Dictionary(grouping: active, by: \.location).mapValues { members in
            members.map { entry in
                let state = states[entry.key]
                let metadata = observations[entry.key]?.changed ?? entry.metadata
                return AllocationProbeRow(path: entry.metadata.path, logical: metadata.logicalSize,
                                          allocated: metadata.allocatedSize, lastAttempt: state?.lastAttempt,
                                          nextAttempt: next[entry.key] ?? now, unreadable: state?.unreadable ?? false)
            }.sorted { $0.path.localizedStandardCompare($1.path) == .orderedAscending }
        }
        if grouped != rows { rows = grouped }
    }
}

extension AllocationProbes {
    static func verifyRoundBudget() throws {
        let scheduler = AllocationProbes()
        let controller = IndexController(rootPath: "/fixture")
        let firstLocation = UUID()
        let secondLocation = UUID()
        let start = Date(timeIntervalSince1970: 1_800_000_000)
        let entries = (0..<320).flatMap { number in
            let metadata = FileMetadata(path: "/fixture/disk-\(number)",
                identity: FileIdentity(deviceID: 1, fileID: UInt64(number + 1)),
                physicalDeviceID: 1, kind: .file, logicalSize: 2_000_000_000,
                allocatedSize: 4096, dataAllocatedSize: 4096, linkCount: 1, cloneID: nil,
                cloneReferenceCount: 1, flags: 0, extendedFlags: 0,
                modificationSeconds: 0, modificationNanoseconds: 0)
            return [firstLocation, secondLocation].map {
                Candidate(location: $0, controller: controller, metadata: metadata)
            }
        }
        let candidates = Dictionary(grouping: entries, by: \.key)
        for key in candidates.keys { scheduler.states[key] = ProbeState(discovered: start) }
        let settings = AllocationProbeSettings()
        var tested = Set<Key>()
        for round in 0..<10 {
            let now = start + Double(round * 60)
            let batch = scheduler.plan(candidates, settings: settings, now: now, urgent: false)
            guard batch.count == 32, tested.isDisjoint(with: batch),
                  scheduler.plan(candidates, settings: settings, now: now + 15, urgent: true).isEmpty else {
                throw SelfTest.Failure("Sparse file rechecks exceeded the shared volume budget or repeated a round early")
            }
            tested.formUnion(batch)
            for key in batch { scheduler.states[key]?.lastAttempt = now }
        }
        guard tested.count == 320 else { throw SelfTest.Failure("Sparse file rechecks starved queued files") }
        print("ALLOCATION_PROBE_SCHEDULING PASS (320 files, overlapping scopes, per-volume budget)")
    }
}
