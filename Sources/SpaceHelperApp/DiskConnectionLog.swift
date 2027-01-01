import Foundation

/// One line of `connections.jsonl` in the history folder of a disk.
struct DiskConnection: Codable, Equatable {
    enum Event: String, Codable { case connected, disconnected }

    let event: Event
    /// When the change was noticed.
    let time: Date
    /// Set when nothing was watching right before that. The change happened in between.
    var since: Date?
    /// The disk was there when recording began, for an unknown time.
    var isFirstSight: Bool?
    let path: String
    let name: String?
}

/// Records when disks come and go, compared with the last call.
@MainActor
final class DiskConnectionLog {
    private struct Known { let path: String, name: String? }

    nonisolated static let fileName = "connections.jsonl"
    /// Exists once recording has begun, also when no disk was connected.
    static let markerName = "connections-recorded"
    private let base: URL
    private var known: [UUID: Known]?
    private var lastCheck: Date?
    private var attachments = [UUID: PassiveMounts.Key]()
    private var recordedBefore = false

    /// Takes the application data folder.
    init(base: URL) { self.base = base }

    /// `polling` is the longest time between two calls that still counts as
    /// watching. Without it, every change is announced while the app runs.
    func update(_ disks: [UUID: MountedDisk], polling: TimeInterval? = nil, at now: Date = Date()) {
        let starting = known == nil
        var known = self.known ?? stored()
        let marker = base.appendingPathComponent("DiskHistory/" + Self.markerName)
        if starting {
            lastCheck = lastSample()
            recordedBefore = FileManager.default.fileExists(atPath: marker.path)
        }
        let watched = !starting && (polling == nil || lastCheck.map { now.timeIntervalSince($0) <= polling! } == true)
        let since = watched ? nil : lastCheck.map { min($0, now) }
        for (id, disk) in disks {
            let replaced = attachments[id].map { $0 != disk.attachment } ?? false
            guard replaced || (known[id].map { $0.path != disk.path || $0.name != disk.name } ?? true) else { continue }
            let first = starting && !recordedBefore && known[id] == nil && !FileManager.default.fileExists(atPath: file(id).path)
            let entry = DiskConnection(event: .connected, time: now, since: first ? nil : replaced ? lastCheck : since, isFirstSight: first ? true : nil,
                                       path: disk.path, name: disk.name)
            if append(entry, for: id) {
                known[id] = Known(path: disk.path, name: disk.name)
                attachments[id] = disk.attachment
            }
        }
        for (id, disk) in known where disks[id] == nil {
            let entry = DiskConnection(event: .disconnected, time: now, since: since, path: disk.path, name: disk.name)
            if append(entry, for: id) {
                known[id] = nil
                attachments[id] = nil
            }
        }
        if starting, !recordedBefore {
            try? FileManager.default.createDirectory(at: marker.deletingLastPathComponent(), withIntermediateDirectories: true)
            try? Data().write(to: marker)
        }
        if starting { attachments = disks.compactMapValues(\.attachment) }
        self.known = known
        lastCheck = now
    }

    func entries(for id: UUID) -> [DiskConnection] {
        Self.read(in: file(id).deletingLastPathComponent())
    }

    nonisolated static func read(in directory: URL) -> [DiskConnection] {
        guard let data = try? Data(contentsOf: directory.appendingPathComponent(fileName)) else { return [] }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return data.split(separator: 10).compactMap { try? decoder.decode(DiskConnection.self, from: $0) }
    }

    private func file(_ id: UUID) -> URL {
        base.appendingPathComponent("DiskHistory/\(id.uuidString)/\(Self.fileName)")
    }

    private func append(_ entry: DiskConnection, for id: UUID) -> Bool {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        let url = file(id)
        do {
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            if !FileManager.default.fileExists(atPath: url.path) { try Data().write(to: url) }
            let output = try FileHandle(forWritingTo: url)
            defer { try? output.close() }
            try output.seekToEnd()
            try output.write(contentsOf: encoder.encode(entry) + [10])
            return true
        } catch { return false }
    }

    private func stored() -> [UUID: Known] {
        let folders = (try? FileManager.default.contentsOfDirectory(atPath: base.appendingPathComponent("DiskHistory").path)) ?? []
        var result: [UUID: Known] = [:]
        for id in folders.compactMap(UUID.init(uuidString:)) {
            guard let last = entries(for: id).last, last.event == .connected else { continue }
            result[id] = Known(path: last.path, name: last.name)
        }
        return result
    }

    /// The capacity of the startup disk is written while a process watches the disks.
    private func lastSample() -> Date? {
        let files = (try? FileManager.default.contentsOfDirectory(
            at: base.appendingPathComponent("VolumeHistory"), includingPropertiesForKeys: [.contentModificationDateKey])) ?? []
        return files.compactMap { try? $0.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate }.max()
    }
}

extension DiskConnection {
    /// Nil if nobody was watching the disk at that time.
    static func wasConnected(in entries: [DiskConnection], at time: Date) -> Bool? {
        guard let first = entries.first else { return nil }
        guard let last = entries.last(where: { ($0.since ?? $0.time) <= time }) else {
            // Recording had begun when the disk came for the first time.
            return first.event == .connected && first.isFirstSight != true ? false : nil
        }
        return last.time <= time ? last.event == .connected : nil
    }
}
