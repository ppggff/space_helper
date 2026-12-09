import Combine
import Darwin
import Foundation
import SpaceHelperCore

struct VolumeCapacitySample: Codable, Equatable, Sendable {
    let date: Date
    let available: Int64
    let used: [String: Int64]
    var capacity: Int64? = nil

    static let dataMount = "/System/Volumes/Data"

    static func capture() -> (sample: Self, startupDevice: String)? {
        var root = statfs()
        guard statfs("/", &root) == 0 else { return nil }
        let source = name(root.f_mntfromname)
        var used: [String: Int64] = [:]

        // APFS shares available blocks. Query each mounted volume's allocation separately.
        if let container = containerDevice(of: source) {
            var mounts: UnsafeMutablePointer<statfs>?
            let count = getmntinfo_r_np(&mounts, MNT_NOWAIT)
            defer { free(mounts) }
            if let mounts, count > 0 {
                for mount in UnsafeBufferPointer(start: mounts, count: Int(count)) {
                    guard name(mount.f_fstypename) == "apfs",
                          containerDevice(of: name(mount.f_mntfromname)) == container else { continue }
                    let path = name(mount.f_mntonname)
                    if let bytes = usedBytes(at: path) { used[path] = bytes }
                }
            }
        }
        let available = Int64(clamping: root.f_bavail * UInt64(root.f_bsize))
        let total = Int64(clamping: root.f_blocks * UInt64(root.f_bsize))
        return (Self(date: Date(), available: available, used: used, capacity: total), source)
    }

    private static func name<T>(_ field: T) -> String {
        withUnsafeBytes(of: field) { String(decoding: $0.prefix { $0 != 0 }, as: UTF8.self) }
    }

    private static func containerDevice(of source: String) -> Substring? {
        let prefix = "/dev/disk"
        guard source.hasPrefix(prefix) else { return nil }
        let number = source.dropFirst(prefix.count).prefix(while: \.isNumber)
        return number.isEmpty ? nil : number
    }

    private static func usedBytes(at path: String) -> Int64? {
        var attributes = attrlist()
        attributes.bitmapcount = UInt16(ATTR_BIT_MAP_COUNT)
        attributes.volattr = ATTR_VOL_INFO | UInt32(ATTR_VOL_SPACEUSED)
        var bytes = [UInt8](repeating: 0, count: 12)
        let result = bytes.withUnsafeMutableBytes { getattrlist(path, &attributes, $0.baseAddress, $0.count, 0) }
        guard result == 0 else { return nil }
        let value = bytes.withUnsafeBytes { $0.loadUnaligned(fromByteOffset: 4, as: Int64.self) }
        return value >= 0 ? value : nil
    }
}

struct VolumeChartPoint: Codable, Equatable, Sendable {
    let date: Date
    let available: Int64
    private var capacity: Int64?

    var occupied: Int64? {
        guard let capacity, available >= 0, capacity >= available else { return nil }
        return capacity - available
    }

    init(_ sample: VolumeCapacitySample) {
        date = sample.date
        available = sample.available
        capacity = sample.capacity
    }

    func fillingCapacity(_ fallback: Int64?) -> Self {
        var point = self
        if point.capacity == nil { point.capacity = fallback }
        return point
    }
}

private struct VolumeMinute: Codable, Sendable {
    var first: VolumeCapacitySample
    var last: VolumeCapacitySample
    var low: VolumeChartPoint
    var high: VolumeChartPoint

    init(_ sample: VolumeCapacitySample) {
        first = sample
        last = sample
        low = VolumeChartPoint(sample)
        high = low
    }

    mutating func merge(_ other: Self) {
        if other.first.date < first.date { first = other.first }
        if other.last.date >= last.date { last = other.last }
        if other.low.available < low.available { low = other.low }
        if other.high.available > high.available { high = other.high }
    }

    var points: [VolumeChartPoint] {
        // Older minute records only kept the capacity on their first and last samples.
        let capacity = first.capacity == last.capacity ? first.capacity : nil
        return [VolumeChartPoint(first), low.fillingCapacity(capacity), high.fillingCapacity(capacity), VolumeChartPoint(last)]
            .sorted { $0.date < $1.date }
    }
}

struct VolumeCapacityReport: Equatable, Sendable {
    let from: Date
    let latest: VolumeCapacitySample
    let availableChange: Int64?
    let usedChanges: [String: Int64]
    let segments: [[VolumeChartPoint]]
    let complete: Bool
}

struct VolumeCapacityTrend: Equatable, Sendable {
    let range: ClosedRange<Date>
    let segments: [[VolumeChartPoint]]
    let complete: Bool

    /// Align requests so a continuous pan can reuse nearby samples.
    static func bufferedRange(around window: ClosedRange<Date>, within limits: ClosedRange<Date>) -> ClosedRange<Date> {
        let duration = max(1, window.upperBound.timeIntervalSince(window.lowerBound))
        let step = pow(2, ceil(log2(duration)))
        let center = window.lowerBound.addingTimeInterval(duration / 2).timeIntervalSinceReferenceDate
        let bucket = Date(timeIntervalSinceReferenceDate: floor(center / step) * step)
        return max(limits.lowerBound, bucket - step)...min(limits.upperBound, bucket + 2 * step)
    }

    func covers(_ window: ClosedRange<Date>) -> Bool {
        range.contains(window.lowerBound) && range.contains(window.upperBound)
            && range.upperBound.timeIntervalSince(range.lowerBound) <= 8 * window.upperBound.timeIntervalSince(window.lowerBound)
    }

    func showing(_ window: ClosedRange<Date>) -> Self {
        guard range != window else { return self }
        let visible = segments.compactMap { segment -> [VolumeChartPoint]? in
            let points = segment.filter { window.contains($0.date) }
            return points.isEmpty ? nil : points
        }
        let complete = visible.count == 1
            && visible.first?.first.map { $0.date.timeIntervalSince(window.lowerBound) <= 90 } == true
            && visible.last?.last.map { window.upperBound.timeIntervalSince($0.date) <= 90 } == true
        return Self(range: window, segments: visible, complete: complete)
    }
}

@MainActor
final class VolumeHistoryModel: ObservableObject {
    @Published private(set) var reports: [ChangeInterval: VolumeCapacityReport] = [:]
    private(set) var historyStart: Date?
    private let diagnostics: VolumeDiagnostics

    init(diagnostics: VolumeDiagnostics) { self.diagnostics = diagnostics }

    func update(_ current: [ChangeInterval: VolumeCapacityReport], historyStart: Date?) {
        self.historyStart = historyStart
        reports = current
    }

    func trend(in range: ClosedRange<Date>) async -> VolumeCapacityTrend? {
        await diagnostics.trend(in: range)
    }
}

// Accessed on the volume sampler's serial queue.
final class VolumeHistory {
    private let directory: URL
    private let sessionStart: Date
    private var retentionDays: Int
    private var minutes: [Int: VolumeMinute] = [:]
    private var pending: Set<Int> = []
    private var lastPruneDay: Int?
    private var firstSessionSample: VolumeCapacitySample?

    init(directory: URL, retentionDays: Int, now: Date = Date()) {
        self.directory = directory
        self.retentionDays = min(30, max(1, retentionDays))
        sessionStart = now
    }

    func restore(diagnostics: [URL]) {
        prune(at: sessionStart)
        let files = historyFiles()
        for (day, url) in files where day >= dayKey(sessionStart) - retentionDays {
            guard let data = try? Data(contentsOf: url) else { continue }
            let decoder = JSONDecoder()
            for line in data.split(separator: 10) {
                if let minute = try? decoder.decode(VolumeMinute.self, from: line) {
                    merge(minute)
                }
            }
        }
        guard minutes.isEmpty else { return }
        importDiagnostics(diagnostics)
        flush()
    }

    func setRetention(_ days: Int) {
        retentionDays = min(30, max(1, days))
        lastPruneDay = nil
        prune(at: Date())
    }

    func record(_ sample: VolumeCapacitySample) {
        if lastPruneDay != dayKey(sample.date) { prune(at: sample.date) }
        if firstSessionSample == nil { firstSessionSample = sample }
        let key = minuteKey(sample.date)
        merge(VolumeMinute(sample))
        pending.insert(key)
        flush(through: key - 1)
    }

    func flush() {
        flush(through: Int.max)
    }

    private func flush(through lastKey: Int) {
        let due = pending.filter { $0 <= lastKey }
        guard !due.isEmpty else { return }
        let grouped = Dictionary(grouping: due, by: { $0 / 1_440 })
        let encoder = JSONEncoder()
        for (day, keys) in grouped {
            do {
                try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
                let url = directory.appendingPathComponent("\(day).jsonl")
                var bytes = Data([10])
                for key in keys.sorted() {
                    guard let minute = minutes[key] else { continue }
                    bytes.append(try encoder.encode(minute))
                    bytes.append(10)
                }
                if FileManager.default.fileExists(atPath: url.path) {
                    let handle = try FileHandle(forWritingTo: url)
                    defer { try? handle.close() }
                    try handle.seekToEnd()
                    try handle.write(contentsOf: bytes)
                } else {
                    try bytes.write(to: url, options: .atomic)
                }
                pending.subtract(keys)
            } catch {
                // Retry on the next sample. Retention bounds the in-memory backlog.
            }
        }
    }

    private func merge(_ minute: VolumeMinute) {
        let key = minuteKey(minute.first.date)
        if minutes[key] != nil { minutes[key]?.merge(minute) }
        else { minutes[key] = minute }
    }

    private func importDiagnostics(_ urls: [URL]) {
        struct LegacySample: Decodable {
            let category: String
            let date: Date
            let details: [String: String]
        }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        let oldest = sessionStart.addingTimeInterval(-Double(retentionDays) * 86_400)
        for url in urls {
            guard let data = try? Data(contentsOf: url) else { continue }
            for line in data.split(separator: 10) {
                guard let row = try? decoder.decode(LegacySample.self, from: line),
                      row.category == "volume_capacity" || row.category == "volume_capacity_jump",
                      row.date >= oldest, row.date <= sessionStart,
                      let available = row.details["availableBytes"].flatMap(Int64.init), available >= 0 else { continue }
                let used = row.details.reduce(into: [String: Int64]()) { output, item in
                    if item.key.hasPrefix("usedBytes "), let value = Int64(item.value), value >= 0 {
                        output[String(item.key.dropFirst("usedBytes ".count))] = value
                    }
                }
                let capacity = row.details["capacityBytes"].flatMap(Int64.init)
                merge(VolumeMinute(VolumeCapacitySample(date: row.date, available: available, used: used, capacity: capacity)))
                pending.insert(minuteKey(row.date))
            }
        }
    }

    private func historyFiles() -> [(Int, URL)] {
        let files = (try? FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)) ?? []
        return files.compactMap { url in
            guard url.pathExtension == "jsonl", let day = Int(url.deletingPathExtension().lastPathComponent) else { return nil }
            return (day, url)
        }
    }

    private func prune(at now: Date) {
        lastPruneDay = dayKey(now)
        let earliest = minuteKey(now.addingTimeInterval(-Double(retentionDays) * 86_400))
        minutes = minutes.filter { $0.key >= earliest }
        pending = pending.filter { $0 >= earliest }
        for (day, url) in historyFiles() where day < earliest / 1_440 {
            try? FileManager.default.removeItem(at: url)
        }
    }

    private func minuteKey(_ date: Date) -> Int { Int(date.timeIntervalSince1970 / 60) }
    private func dayKey(_ date: Date) -> Int { minuteKey(date) / 1_440 }

    var oldestSample: Date? { minutes.keys.min().flatMap { minutes[$0]?.first.date } }

    func trend(in range: ClosedRange<Date>) -> VolumeCapacityTrend {
        let history = (minuteKey(range.lowerBound)...minuteKey(range.upperBound)).compactMap { minutes[$0] }
        let (segments, gap) = chartSegments(in: range, history: history)
        let complete = !gap && segments.first?.first.map { $0.date.timeIntervalSince(range.lowerBound) <= 90 } == true
            && segments.last?.last.map { range.upperBound.timeIntervalSince($0.date) <= 90 } == true
        return VolumeCapacityTrend(range: range, segments: segments, complete: complete)
    }

    func reports(at latest: VolumeCapacitySample) -> [ChangeInterval: VolumeCapacityReport] {
        let firstVisible = min(minuteKey(sessionStart), minuteKey(latest.date - 7 * 86_400 - 90))
        let lastVisible = minuteKey(latest.date)
        let history = minutes.keys.filter { firstVisible <= $0 && $0 <= lastVisible }.sorted().compactMap { minutes[$0] }
        return Dictionary(uniqueKeysWithValues: ChangeInterval.allCases.map { interval in
            let from = interval.seconds.map { latest.date.addingTimeInterval(-$0) } ?? sessionStart
            let report = report(from: from, latest: latest, history: history,
                                sessionBaseline: interval == .session ? firstSessionSample : nil)
            return (interval, report)
        })
    }

    private func report(from: Date, latest: VolumeCapacitySample,
                        history: [VolumeMinute], sessionBaseline: VolumeCapacitySample?) -> VolumeCapacityReport {
        let range = history.drop(while: { $0.last.date < from })
        let before = history.last { $0.last.date <= from }?.last
        let first = range.first.map { $0.first.date >= from ? $0.first : $0.last }
        let baseline = sessionBaseline ?? before.flatMap { from.timeIntervalSince($0.date) <= 90 ? $0 : nil } ?? first
        let hasBaseline = baseline.map { $0.date < latest.date } ?? false
        let changes = latest.used.reduce(into: [String: Int64]()) { output, item in
            if hasBaseline, let old = baseline?.used[item.key] { output[item.key] = item.value - old }
        }

        let (segments, gap) = chartSegments(in: from...max(from, latest.date), history: range)
        let complete = !gap && (baseline.map { $0.date.timeIntervalSince(from) <= 15 } ?? false)
        return VolumeCapacityReport(from: from, latest: latest,
                                    availableChange: hasBaseline ? baseline.map { latest.available - $0.available } : nil,
                                    usedChanges: changes, segments: segments, complete: complete)
    }

    private func chartSegments(in range: ClosedRange<Date>, history: some Collection<VolumeMinute>)
        -> (segments: [[VolumeChartPoint]], gap: Bool) {
        // Keep extrema when reducing long ranges for the chart.
        let stride = max(1, history.count / 180)
        var segments: [[VolumeChartPoint]] = []
        var segment: [VolumeChartPoint] = []
        var bin: [VolumeChartPoint] = []
        var previous: Date?
        var gap = false
        func collect() {
            guard let first = bin.first, let last = bin.last else { return }
            let low = bin.min { $0.available < $1.available } ?? first
            let high = bin.max { $0.available < $1.available } ?? last
            var selected = [first, low, high, last]
            if let occupiedFirst = bin.first(where: { $0.occupied != nil }) {
                var occupiedLow = occupiedFirst
                var occupiedHigh = occupiedFirst
                for point in bin {
                    guard let occupied = point.occupied else { continue }
                    if occupied < (occupiedLow.occupied ?? .max) { occupiedLow = point }
                    if occupied > (occupiedHigh.occupied ?? 0) { occupiedHigh = point }
                }
                selected += [occupiedLow, occupiedHigh]
                for (previous, point) in zip(bin, bin.dropFirst()) where (previous.occupied == nil) != (point.occupied == nil) {
                    selected += [previous, point]
                }
            }
            for point in selected.sorted(by: { $0.date < $1.date }) where segment.last != point {
                segment.append(point)
            }
            bin.removeAll(keepingCapacity: true)
        }
        for (index, minute) in history.enumerated() {
            let points = minute.points.filter { range.contains($0.date) }
            guard let first = points.first, let last = points.last else { continue }
            if let previous, first.date.timeIntervalSince(previous) > 90 {
                gap = true
                collect()
                if !segment.isEmpty { segments.append(segment) }
                segment = []
            }
            bin.append(contentsOf: points)
            previous = last.date
            if (index + 1).isMultiple(of: stride) { collect() }
        }
        collect()
        if !segment.isEmpty { segments.append(segment) }
        return (segments, gap)
    }
}

extension VolumeHistory {
    static func verifyPersistence() throws {
        let fixture = FileManager.default.temporaryDirectory.appendingPathComponent("space-helper-volume-history-\(UUID())")
        try FileManager.default.createDirectory(at: fixture, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: fixture) }
        let directory = fixture.appendingPathComponent("history")
        let diagnostic = fixture.appendingPathComponent("diagnostic.jsonl")
        let start = Date(timeIntervalSince1970: 1_800_000_000)
        let importDate = ISO8601DateFormatter().string(from: start.addingTimeInterval(-120))
        let legacy = """
        {"category":"volume_capacity","date":"\(importDate)","details":{"availableBytes":"1400","usedBytes /System/Volumes/Data":"500"}}
        """
        try Data(legacy.utf8).write(to: diagnostic)

        func sample(_ seconds: TimeInterval, available: Int64, used: Int64) -> VolumeCapacitySample {
            VolumeCapacitySample(date: start.addingTimeInterval(seconds), available: available,
                                 used: [VolumeCapacitySample.dataMount: used], capacity: 2_500)
        }

        var minute = VolumeMinute(sample(0, available: 1_000, used: 900))
        minute.merge(VolumeMinute(sample(8, available: 200, used: 1_700)))
        minute.merge(VolumeMinute(sample(52, available: 900, used: 1_000)))
        var oldMinute = try JSONSerialization.jsonObject(with: JSONEncoder().encode(minute)) as? [String: Any] ?? [:]
        for key in ["low", "high"] {
            var point = oldMinute[key] as? [String: Any]
            point?.removeValue(forKey: "capacity")
            oldMinute[key] = point
        }
        let recovered = try JSONDecoder().decode(VolumeMinute.self, from: JSONSerialization.data(withJSONObject: oldMinute))
        guard recovered.points.compactMap(\.occupied).max() == 2_300 else {
            throw SelfTest.Failure("The used-space chart lost an existing minute's extrema")
        }

        let history = VolumeHistory(directory: directory, retentionDays: 7, now: start)
        history.restore(diagnostics: [diagnostic])
        history.record(sample(0, available: 1_000, used: 900))
        history.record(sample(8, available: 200, used: 1_700))
        let latest = sample(52, available: 900, used: 1_000)
        history.record(latest)
        history.flush()

        let restored = VolumeHistory(directory: directory, retentionDays: 7, now: start + 58)
        restored.restore(diagnostics: [])
        let current = sample(60, available: 850, used: 1_050)
        restored.record(current)
        let reports = restored.reports(at: current)
        guard let hour = reports[.hour], hour.availableChange == -550,
              hour.usedChanges[VolumeCapacitySample.dataMount] == 550,
              !hour.complete,
              hour.segments.count == 2,
              hour.segments.flatMap({ $0 }).contains(where: { $0.available == 200 }),
              reports[.session]?.availableChange == nil else {
            throw SelfTest.Failure("Volume capacity history lost its migration, outage, minimum or session baseline")
        }
        let older = restored.trend(in: (start - 120)...(start + 10))
        let narrow = restored.trend(in: (start + 5)...(start + 15))
        let empty = restored.trend(in: (start - 90)...(start - 60))
        guard restored.oldestSample == start - 120, !older.complete, older.segments.count == 2,
              older.segments.flatMap({ $0 }).map(\.available) == [1400, 1000, 200],
              older.segments.first?.first?.occupied == nil, older.segments.last?.last?.occupied == 2_300,
              narrow.complete, narrow.segments.flatMap({ $0 }).map(\.available) == [200],
              !empty.complete, empty.segments.isEmpty else {
            throw SelfTest.Failure("A historical disk window lost an extremum or drew through an outage")
        }
        let limits = (start - 120)...(start + 60)
        let firstWindow = (start - 1)...(start + 15)
        let nextWindow = start...(start + 16)
        let buffered = VolumeCapacityTrend.bufferedRange(around: firstWindow, within: limits)
        let cached = restored.trend(in: buffered)
        guard buffered == VolumeCapacityTrend.bufferedRange(around: nextWindow, within: limits),
              cached.covers(firstWindow), cached.covers(nextWindow),
              !cached.covers((start + 7)...(start + 9)),
              cached.showing((start + 5)...(start + 15)) == narrow else {
            throw SelfTest.Failure("Panning the disk trend did not reuse nearby samples or recover the visible window")
        }
        let quiet = VolumeAvailabilityScale(minimum: 3_370_000_000, maximum: 3_371_000_000)
        let shifted = VolumeAvailabilityScale(minimum: 3_369_000_000, maximum: 3_372_000_000)
        let overnight = VolumeAvailabilityScale(minimum: 3_020_000_000, maximum: 22_270_000_000)
        guard quiet.lower == shifted.lower, quiet.upper == shifted.upper,
              overnight.position(of: 3_020_000_000) <= 1,
              overnight.position(of: 22_270_000_000) >= 0,
              overnight.position(of: 3_020_000_000) > overnight.position(of: 22_270_000_000) else {
            throw SelfTest.Failure("The disk plot amplified tiny writes or clipped overnight free-space changes")
        }
        let second = sample(74, available: 800, used: 1_100)
        restored.record(second)
        guard restored.reports(at: second)[.session]?.availableChange == -50 else {
            throw SelfTest.Failure("Volume capacity history borrowed a baseline from a previous app session")
        }
        print("VOLUME_HISTORY PASS (diagnostic import, restart, free and occupied extrema, gaps, buffered panning, session and disk scale)")
    }
}
