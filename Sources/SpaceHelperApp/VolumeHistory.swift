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

    static func capture(at path: String = "/", volumeUUID: String? = nil) -> (sample: Self, startupDevice: String)? {
        if let volumeUUID {
            let current = try? URL(fileURLWithPath: path).resourceValues(forKeys: [.volumeUUIDStringKey]).volumeUUIDString
            guard current == volumeUUID else { return nil }
        }
        var root = statfs()
        guard path.withCString({ statfs($0, &root) }) == 0, name(root.f_mntonname) == path else { return nil }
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
    let occupiedBytes: Int64
    var isInterpolated = false

    func interpolated(at boundary: Date, toward next: Self) -> Self {
        let fraction = boundary.timeIntervalSince(date) / next.date.timeIntervalSince(date)
        let delta = Double(next.occupiedBytes - occupiedBytes) * fraction
        return Self(date: boundary, occupiedBytes: occupiedBytes + Int64(delta.rounded()), isInterpolated: true)
    }
}

private struct VolumeCapacityPoint: Codable, Sendable {
    let date: Date
    let available: Int64
    let capacity: Int64?

    init(_ sample: VolumeCapacitySample) {
        date = sample.date
        available = sample.available
        capacity = sample.capacity
    }

    func chartPoint(fallbackCapacity: Int64?) -> VolumeChartPoint? {
        guard let capacity = capacity ?? fallbackCapacity, capacity > 0 else { return nil }
        return VolumeChartPoint(date: date, occupiedBytes: max(0, capacity - max(0, available)))
    }

    func isMoreOccupied(than other: Self, fallbackCapacity: Int64?) -> Bool {
        guard let point = chartPoint(fallbackCapacity: fallbackCapacity),
              let otherPoint = other.chartPoint(fallbackCapacity: fallbackCapacity) else {
            return available < other.available
        }
        return point.occupiedBytes > otherPoint.occupiedBytes
    }
}

private struct VolumeMinute: Codable, Sendable {
    var first: VolumeCapacitySample
    var last: VolumeCapacitySample
    var peak: VolumeCapacityPoint
    var trough: VolumeCapacityPoint

    // Earlier summaries stored these points as the minimum and maximum available bytes.
    private enum CodingKeys: String, CodingKey {
        case first, last
        case peak = "low"
        case trough = "high"
    }

    init(_ sample: VolumeCapacitySample) {
        first = sample
        last = sample
        peak = VolumeCapacityPoint(sample)
        trough = peak
    }

    var capacity: Int64? { last.capacity ?? first.capacity }

    mutating func merge(_ other: Self) {
        if other.first.date < first.date { first = other.first }
        if other.last.date >= last.date { last = other.last }
        if other.peak.isMoreOccupied(than: peak, fallbackCapacity: capacity) { peak = other.peak }
        if trough.isMoreOccupied(than: other.trough, fallbackCapacity: capacity) { trough = other.trough }
    }

    func points(in context: ClosedRange<Date>, fallbackCapacity: Int64?, useMinuteCapacity: Bool, into points: inout [VolumeChartPoint]) {
        // A week can include 10,080 minutes. Reuse four slots instead of
        // allocating separate arrays to convert, sort and clip each minute.
        points.removeAll(keepingCapacity: true)
        let capacity = useMinuteCapacity ? capacity ?? fallbackCapacity : nil
        func add(_ sample: VolumeCapacityPoint) {
            if context.contains(sample.date), let point = sample.chartPoint(fallbackCapacity: capacity) {
                points.append(point)
            }
        }
        add(VolumeCapacityPoint(first))
        add(peak)
        add(trough)
        add(VolumeCapacityPoint(last))
        points.sort { $0.date < $1.date }
    }
}

struct VolumeCapacityReport: Codable, Equatable, Sendable {
    let from: Date
    let latest: VolumeCapacitySample
    let latestOccupiedBytes: Int64?
    let occupiedChange: Int64?
    let availableChange: Int64?
    let usedChanges: [String: Int64]
    let segments: [[VolumeChartPoint]]
    let complete: Bool
}

struct VolumeCapacityTrend: Codable, Equatable, Sendable {
    static let maximumSampleGap: TimeInterval = 90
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
        // Clip each continuous line separately, even when both samples lie outside the window.
        let visible = segments.compactMap { segment -> [VolumeChartPoint]? in
            guard let lower = segment.firstIndex(where: { $0.date >= window.lowerBound }),
                  let upper = segment.lastIndex(where: { $0.date <= window.upperBound }) else { return nil }
            var points: [VolumeChartPoint] = []
            if lower > 0, segment[lower].date > window.lowerBound {
                points.append(segment[lower - 1].interpolated(at: window.lowerBound, toward: segment[lower]))
            }
            if lower <= upper { points.append(contentsOf: segment[lower...upper]) }
            if upper + 1 < segment.count, segment[upper].date < window.upperBound {
                points.append(segment[upper].interpolated(at: window.upperBound, toward: segment[upper + 1]))
            }
            return points
        }
        let complete = visible.count == 1
            && visible.first?.first.map { $0.date.timeIntervalSince(window.lowerBound) <= Self.maximumSampleGap } == true
            && visible.last?.last.map { window.upperBound.timeIntervalSince($0.date) <= Self.maximumSampleGap } == true
        return Self(range: window, segments: visible, complete: complete)
    }
}

@MainActor
final class VolumeHistoryModel: ObservableObject {
    @Published private(set) var reports: [ChangeInterval: VolumeCapacityReport] = [:]
    private(set) var historyStart: Date?
    private let diagnostics: VolumeDiagnostics

    private let remoteID: UUID?

    init(diagnostics: VolumeDiagnostics, remoteID: UUID? = nil) {
        self.diagnostics = diagnostics
        self.remoteID = remoteID
    }

    func update(_ current: [ChangeInterval: VolumeCapacityReport], historyStart: Date?) {
        self.historyStart = historyStart
        reports = current
    }

    func trend(in range: ClosedRange<Date>) async -> VolumeCapacityTrend? {
        if DailyConnection.connected {
            return try? await DailyConnection.send(.init(op: .capacity, id: remoteID, from: range.lowerBound,
                                                        through: range.upperBound)).volumeTrend
        }
        return await diagnostics.trend(in: range)
    }

    func historicalReport(from: Date, through: Date?) async -> VolumeCapacityReport? {
        if DailyConnection.connected {
            return try? await DailyConnection.send(.init(op: .capacity, id: remoteID, from: from,
                through: through, historicalCapacityReport: true)).volumeReport
        }
        return await diagnostics.historicalReport(from: from, through: through)
    }
}

// Accessed on the volume sampler's serial queue.
final class VolumeHistory {
    private let directory: URL
    private let sessionStart: Date
    private var retentionDays: Int
    private var minutes: [Int: VolumeMinute] = [:]
    private var sortedKeys: [Int]?
    private var minuteKeys: [Int] {
        if let sortedKeys { return sortedKeys }
        let keys = minutes.keys.sorted()
        sortedKeys = keys
        return keys
    }
    // Only the most recent hour needs individual observations. The persisted
    // minute summaries and the sampler's wake-up schedule stay unchanged.
    private var recent: [Int: [VolumeCapacitySample]] = [:]
    private var pending: Set<Int> = []
    private var lastPruneDay: Int?
    private var firstSessionSample: VolumeCapacitySample?
    private var latestCapacity: (date: Date, bytes: Int64)?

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
        if recent[key] == nil { recent = recent.filter { $0.key >= key - 62 } }
        recent[key, default: []].append(sample)
        merge(VolumeMinute(sample))
        pending.insert(key)
        flush(through: key - 1)
    }

    func flush() {
        flush(through: Int.max)
    }

    func commit() throws {
        flush()
        if !pending.isEmpty { throw CocoaError(.fileWriteUnknown) }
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
        let sample = minute.last.capacity == nil ? minute.first : minute.last
        if let capacity = sample.capacity, capacity > 0, latestCapacity.map({ sample.date >= $0.date }) ?? true {
            latestCapacity = (sample.date, capacity)
        }
        let key = minuteKey(minute.first.date)
        if minutes[key] != nil { minutes[key]?.merge(minute) }
        else {
            minutes[key] = minute
            sortedKeys = nil
        }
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
        sortedKeys = nil
        pending = pending.filter { $0 >= earliest }
        for (day, url) in historyFiles() where day < earliest / 1_440 {
            try? FileManager.default.removeItem(at: url)
        }
    }

    private func minuteKey(_ date: Date) -> Int { Int(date.timeIntervalSince1970 / 60) }
    private func dayKey(_ date: Date) -> Int { minuteKey(date) / 1_440 }

    var oldestSample: Date? { minuteKeys.first.flatMap { minutes[$0]?.first.date } }

    func trend(in range: ClosedRange<Date>) -> VolumeCapacityTrend {
        let margin = VolumeCapacityTrend.maximumSampleGap
        let context = (range.lowerBound - margin)...(range.upperBound + margin)
        let history = (minuteKey(context.lowerBound)...minuteKey(context.upperBound)).compactMap { minutes[$0] }
        return chartTrend(in: range, context: context, history: history)
    }

    // Disk extrema retained on disk have aggregate capacity only. Do not
    // attach the first or last sample's per-volume breakdown to an extremum.
    private func observations(_ minute: VolumeMinute) -> [VolumeCapacitySample] {
        var samples = [minute.first, minute.last]
        samples.append(contentsOf: recent[minuteKey(minute.first.date)] ?? [])
        for point in [minute.peak, minute.trough] where !samples.contains(where: { $0.date == point.date }) {
            samples.append(VolumeCapacitySample(date: point.date, available: point.available,
                                                used: [:], capacity: point.capacity ?? minute.capacity))
        }
        return samples
    }

    func historicalReport(from: Date, through: Date?) -> VolumeCapacityReport? {
        let end = through ?? from
        guard from <= end else { return nil }
        let tolerance = VolumeCapacityTrend.maximumSampleGap
        let lastMinute = minuteKey(end)
        let latest = (minuteKey(end - tolerance)...lastMinute).reversed().lazy
            .compactMap { self.minutes[$0] }
            .compactMap { minute in
                self.observations(minute).filter {
                    $0.date <= end && end.timeIntervalSince($0.date) <= tolerance &&
                        (through == nil || $0.date >= from)
                }.max { $0.date < $1.date }
            }.first
        guard let latest else { return nil }
        let start = through == nil ? latest.date : from
        let series = (minuteKey(start)...lastMinute).compactMap { minutes[$0] }
        return report(from: start, latest: latest, history: series, sessionBaseline: nil, historicalEnd: end)
    }

    func reports(at latest: VolumeCapacitySample) -> [ChangeInterval: VolumeCapacityReport] {
        let firstVisible = min(minuteKey(sessionStart), minuteKey(latest.date - 7 * 86_400 - 90))
        let lastVisible = minuteKey(latest.date)
        let history = minuteKeys.compactMap { firstVisible <= $0 && $0 <= lastVisible ? minutes[$0] : nil }
        return Dictionary(uniqueKeysWithValues: ChangeInterval.allCases.map { interval in
            let from = interval.seconds.map { span -> Date in
                let cutoff = latest.date.addingTimeInterval(-span)
                guard span >= 3600, span <= 86400 else { return cutoff }
                return Date(timeIntervalSince1970: Double(minuteKey(cutoff) * 60))
            } ?? sessionStart
            let report = report(from: from, latest: latest, history: history,
                                sessionBaseline: interval == .session ? firstSessionSample : nil)
            return (interval, report)
        })
    }

    private func report(from: Date, latest: VolumeCapacitySample,
                        history: [VolumeMinute], sessionBaseline: VolumeCapacitySample?, historicalEnd: Date? = nil) -> VolumeCapacityReport {
        // Each minute is ordered by time. Locate the two adjacent samples for
        // the baseline without scanning the whole history for every interval.
        func firstIndex(endingAtOrAfter date: Date) -> Int {
            var lo = 0, hi = history.count
            while lo < hi {
                let mid = (lo + hi) / 2
                if history[mid].last.date < date { lo = mid + 1 } else { hi = mid }
            }
            return lo
        }
        let index = firstIndex(endingAtOrAfter: from)
        let current = history[index...].first
        let before = current?.last.date == from ? current?.last : history[..<index].last?.last
        let first = current.map { $0.first.date >= from ? $0.first : $0.last }
        let baseline: VolumeCapacitySample?
        if historicalEnd != nil {
            baseline = current.flatMap { minute in
                observations(minute).filter { $0.date >= from && $0.date <= latest.date }.min { $0.date < $1.date }
            }
        } else {
            baseline = sessionBaseline ?? before.flatMap { from.timeIntervalSince($0.date) <= 90 ? $0 : nil } ?? first
        }
        let hasBaseline = baseline.map { $0.date < latest.date } ?? false
        let changes = latest.used.reduce(into: [String: Int64]()) { output, item in
            if hasBaseline, let old = baseline?.used[item.key] { output[item.key] = item.value - old }
        }

        let window = from...max(from, latest.date)
        let context = (historicalEnd == nil ? from - VolumeCapacityTrend.maximumSampleGap : from)...window.upperBound
        let trend = chartTrend(in: window, context: context, history: history[firstIndex(endingAtOrAfter: context.lowerBound)...],
                               useLatestCapacity: historicalEnd == nil)
        let complete = trend.complete && (baseline.map { $0.date.timeIntervalSince(from) <= 15 } ?? false)
            && (historicalEnd.map { hasBaseline && $0.timeIntervalSince(latest.date) <= 15 } ?? true)
        let capacity = historicalEnd == nil ? latestCapacity?.bytes : nil
        let latestOccupied = VolumeCapacityPoint(latest).chartPoint(fallbackCapacity: capacity)?.occupiedBytes
        let baselineOccupied = baseline.flatMap {
            let baselineCapacity = historicalEnd == nil ? minutes[minuteKey($0.date)]?.capacity ?? capacity : nil
            return VolumeCapacityPoint($0).chartPoint(fallbackCapacity: baselineCapacity)?.occupiedBytes
        }
        let occupiedChange: Int64? = if hasBaseline, let latestOccupied, let baselineOccupied {
            latestOccupied - baselineOccupied
        } else {
            nil
        }
        return VolumeCapacityReport(from: from, latest: latest,
                                    latestOccupiedBytes: latestOccupied, occupiedChange: occupiedChange,
                                    availableChange: hasBaseline ? baseline.map { latest.available - $0.available } : nil,
                                    usedChanges: changes, segments: trend.segments, complete: complete)
    }

    private func chartTrend(in window: ClosedRange<Date>, context: ClosedRange<Date>,
                            history: some Collection<VolumeMinute>, useLatestCapacity: Bool = true) -> VolumeCapacityTrend {
        // Keep extrema when reducing long ranges for the chart.
        let span = window.upperBound.timeIntervalSince(window.lowerBound)
        let stride = max(1, TrendSampling.interval(span: span, width: 1440) / 60)
        var group: Int?
        var segments: [[VolumeChartPoint]] = []
        var segment: [VolumeChartPoint] = []
        var bin: [VolumeChartPoint] = []
        var previous: Date?
        func collect() {
            guard let first = bin.first, let last = bin.last else { return }
            let low = bin.min { $0.occupiedBytes < $1.occupiedBytes } ?? first
            let high = bin.max { $0.occupiedBytes < $1.occupiedBytes } ?? last
            for point in [first, low, high, last].sorted(by: { $0.date < $1.date }) where segment.last != point {
                segment.append(point)
            }
            bin.removeAll(keepingCapacity: true)
        }
        var points: [VolumeChartPoint] = []
        points.reserveCapacity(4)
        for minute in history {
            let key = minuteKey(minute.first.date)
            if group != key / stride {
                collect()
                group = key / stride
            }
            let raw = stride == 1 ? recent[key] : nil
            if let raw, raw.first?.date == minute.first.date, raw.last?.date == minute.last.date {
                points = raw.compactMap { sample in
                    guard context.contains(sample.date) else { return nil }
                    return VolumeCapacityPoint(sample).chartPoint(fallbackCapacity: useLatestCapacity ? latestCapacity?.bytes : nil)
                }
            } else {
                minute.points(in: context, fallbackCapacity: latestCapacity?.bytes, useMinuteCapacity: useLatestCapacity, into: &points)
            }
            guard let first = points.first, let last = points.last else { continue }
            if let previous, first.date.timeIntervalSince(previous) > VolumeCapacityTrend.maximumSampleGap {
                collect()
                if !segment.isEmpty { segments.append(segment) }
                segment = []
            }
            if raw != nil {
                collect()
                for point in points where segment.last != point { segment.append(point) }
            } else {
                bin.append(contentsOf: points)
            }
            previous = last.date
        }
        collect()
        if !segment.isEmpty { segments.append(segment) }
        return VolumeCapacityTrend(range: context, segments: segments, complete: false).showing(window)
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

        func sample(_ seconds: TimeInterval, available: Int64, used: Int64, capacity: Int64 = 2_500) -> VolumeCapacitySample {
            VolumeCapacitySample(date: start.addingTimeInterval(seconds), available: available,
                                 used: [VolumeCapacitySample.dataMount: used], capacity: capacity)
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
        let point = restored.historicalReport(from: start + 59, through: nil)
        let selection = restored.historicalReport(from: start, through: start + 59)
        guard point?.latest.date == latest.date, point?.availableChange == nil,
              selection?.latest.date == latest.date, selection?.availableChange == -100,
              selection?.usedChanges[VolumeCapacitySample.dataMount] == 100,
              restored.historicalReport(from: start + 151, through: nil) == nil else {
            throw SelfTest.Failure("Historical disk reports used a future sample or a missing endpoint")
        }
        let boundaryHistory = VolumeHistory(directory: directory, retentionDays: 7, now: start)
        boundaryHistory.record(sample(-1, available: 1_400, used: 500))
        boundaryHistory.record(sample(0, available: 1_000, used: 900))
        boundaryHistory.record(sample(30, available: 950, used: 950))
        let inside = boundaryHistory.historicalReport(from: start, through: start + 30)
        guard inside?.availableChange == -50, inside?.occupiedChange == 50, inside?.complete == true,
              boundaryHistory.historicalReport(from: start + 4, through: start + 30)?.availableChange == nil,
              boundaryHistory.historicalReport(from: start + 4, through: start + 20) == nil else {
            throw SelfTest.Failure("Historical disk report counted a sample outside the selected range")
        }
        let addedRanges: [(ChangeInterval, TimeInterval)] = [(.threeHours, 10_800), (.sixHours, 21_600),
                                                            (.twelveHours, 43_200), (.threeDays, 259_200)]
        for (interval, seconds) in addedRanges {
            guard let report = reports[interval], report.from == current.date - seconds,
                  report.segments.last?.last?.date == current.date else {
                throw SelfTest.Failure("Disk history did not cover the new time range \(interval.rawValue)")
            }
        }
        guard let hour = reports[.hour], hour.availableChange == -550, hour.occupiedChange == 550,
              hour.latestOccupiedBytes == 1_650,
              hour.usedChanges[VolumeCapacitySample.dataMount] == 550,
              !hour.complete,
              hour.segments.count == 2,
              hour.segments.flatMap({ $0 }).contains(where: { $0.occupiedBytes == 2_300 }),
              reports[.session]?.occupiedChange == nil else {
            throw SelfTest.Failure("Volume capacity history lost its migration, outage, peak usage or session baseline")
        }
        let retainedPeak = restored.historicalReport(from: start + 8, through: nil)
        let peakOnly = restored.historicalReport(from: start + 4, through: start + 15)
        guard retainedPeak?.latest.date == start + 8, retainedPeak?.latestOccupiedBytes == 2_300,
              retainedPeak?.latest.used.isEmpty == true, peakOnly?.latestOccupiedBytes == 2_300,
              peakOnly?.occupiedChange == nil, peakOnly?.usedChanges.isEmpty == true else {
            throw SelfTest.Failure("A retained extremum borrowed the wrong total or volume breakdown")
        }
        let older = restored.trend(in: (start - 120)...(start + 10))
        let narrow = restored.trend(in: (start + 5)...(start + 15))
        let empty = restored.trend(in: (start - 90)...(start - 60))
        guard restored.oldestSample == start - 120, !older.complete, older.segments.count == 2,
              older.segments.joined().filter({ !$0.isInterpolated }).map(\.occupiedBytes) == [1_100, 1_500, 2_300],
              narrow.complete, narrow.segments.first?.map(\.occupiedBytes) == [2_000, 2_300, 2_189],
              narrow.segments.first?.map(\.isInterpolated) == [true, false, true],
              !empty.complete, empty.segments.isEmpty else {
            throw SelfTest.Failure("A historical disk window lost an extremum or drew through an outage")
        }
        let limits = (start - 120)...(start + 60)
        let firstWindow = (start - 1)...(start + 15)
        let nextWindow = start...(start + 16)
        let buffered = VolumeCapacityTrend.bufferedRange(around: firstWindow, within: limits)
        let cached = restored.trend(in: buffered)
        let betweenSamples = cached.showing((start + 12)...(start + 22))
        guard betweenSamples.segments.count == 1,
              betweenSamples.segments.first?.map(\.date) == [start + 12, start + 22],
              betweenSamples.segments.first?.allSatisfy(\.isInterpolated) == true,
              older.showing((start - 90)...(start - 60)).segments.isEmpty else {
            throw SelfTest.Failure("Disk chart clipping dropped a crossing line or joined separate sessions")
        }
        guard buffered == VolumeCapacityTrend.bufferedRange(around: nextWindow, within: limits),
              cached.covers(firstWindow), cached.covers(nextWindow),
              !cached.covers((start + 7)...(start + 9)),
              cached.showing((start + 5)...(start + 15)) == narrow else {
            throw SelfTest.Failure("Panning the disk trend did not reuse nearby samples or recover the visible window")
        }
        let quiet = VolumeUsageScale(minimum: 3_370_000_000, maximum: 3_371_000_000)
        let shifted = VolumeUsageScale(minimum: 3_369_000_000, maximum: 3_372_000_000)
        let overnight = VolumeUsageScale(minimum: 3_020_000_000, maximum: 22_270_000_000)
        guard quiet.lower == shifted.lower, quiet.upper == shifted.upper,
              overnight.position(of: 3_020_000_000) <= 1,
              overnight.position(of: 22_270_000_000) >= 0,
              overnight.position(of: 3_020_000_000) > overnight.position(of: 22_270_000_000) else {
            throw SelfTest.Failure("The disk plot amplified tiny writes or clipped overnight used-space changes")
        }
        let second = sample(74, available: 800, used: 1_100)
        restored.record(second)
        guard restored.reports(at: second)[.session]?.occupiedChange == 50 else {
            throw SelfTest.Failure("Volume capacity history borrowed a baseline from a previous app session")
        }
        let reclaimed = sample(80, available: 950, used: 950)
        restored.record(reclaimed)
        guard restored.reports(at: reclaimed)[.session]?.occupiedChange == -100 else {
            throw SelfTest.Failure("Released space was not reported as a decrease in disk usage")
        }
        let resized = VolumeHistory(directory: fixture.appendingPathComponent("resized"), retentionDays: 7, now: start)
        let beforeResize = sample(0, available: 1_000, used: 900)
        let peak = sample(8, available: 1_050, used: 900, capacity: 3_500)
        let afterResize = sample(16, available: 1_100, used: 900, capacity: 3_000)
        for sample in [beforeResize, peak, afterResize] { resized.record(sample) }
        let resizeReport = resized.reports(at: afterResize)[.session]
        guard resizeReport?.availableChange == 100, resizeReport?.occupiedChange == 400,
              resizeReport?.segments.flatMap({ $0 }).map(\.occupiedBytes) == [1_500, 2_450, 1_900] else {
            throw SelfTest.Failure("Disk usage history lost an extremum or used the wrong capacity after a resize")
        }
        // Warm the minute order, then update a minute and append its successor.
        let boundary = sample(110, available: 800, used: 1_100)
        let newest = sample(170, available: 700, used: 1_200)
        restored.record(boundary)
        let merged = restored.reports(at: boundary)[.minute]
        restored.record(newest)
        let advanced = restored.reports(at: newest)[.minute]
        guard merged?.segments.last?.last?.date == boundary.date,
              advanced?.segments.first?.first?.date == boundary.date,
              advanced?.segments.last?.last?.date == newest.date,
              advanced?.occupiedChange == 100, advanced?.availableChange == -100 else {
            throw SelfTest.Failure("Disk report missed a new minute or its exact baseline")
        }
        let dense = VolumeHistory(directory: fixture.appendingPathComponent("dense"), retentionDays: 7, now: start)
        for offset in stride(from: 0, through: 60, by: 10) {
            dense.record(sample(Double(offset), available: Int64(900 + offset), used: 1000))
        }
        let middle = dense.historicalReport(from: start + 20, through: nil)
        let partial = dense.historicalReport(from: start + 9, through: start + 31)
        guard middle?.latest.date == start + 20, middle?.latestOccupiedBytes == 1_580,
              middle?.latest.used[VolumeCapacitySample.dataMount] == 1000,
              partial?.latest.date == start + 30, partial?.occupiedChange == -20,
              partial?.segments.first?.map(\.date) == [start + 10, start + 20, start + 30] else {
            throw SelfTest.Failure("A selected disk point or sub-minute range dropped recent observations")
        }
        let raw = dense.trend(in: start...(start + 60))
        guard raw.segments.first?.count == 7, raw == dense.reports(at: sample(60, available: 960, used: 1000))[.minute].map({
            VolumeCapacityTrend(range: start...(start + 60), segments: $0.segments, complete: $0.complete)
        }) else { throw SelfTest.Failure("Recent disk observations were lost before drawing") }
        let offset = sample(86_437, available: 800, used: 1_100)
        let aligned = dense.reports(at: offset)
        for interval in [ChangeInterval.hour, .threeHours, .sixHours, .twelveHours, .day] {
            guard let span = interval.seconds, aligned[interval]?.from == start + (86_400 - span) else {
                throw SelfTest.Failure("Disk and directory baselines use different minutes")
            }
        }
        print("VOLUME_HISTORY PASS (used-space direction, diagnostic import, restart, capacity changes, extrema, time ranges, gaps, buffered panning and disk scale)")
    }
}
