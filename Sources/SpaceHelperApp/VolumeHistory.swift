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
        guard statfs("/", &root) == 0, name(root.f_mntonname) == "/" else { return nil }
        let source = name(root.f_mntfromname)
        let used = volumeUsage(source: source)
        let available = Int64(clamping: root.f_bavail * UInt64(root.f_bsize))
        let total = Int64(clamping: root.f_blocks * UInt64(root.f_bsize))
        return (Self(date: Date(), available: available, used: used, capacity: total), source)
    }

    /// Only called for a recent change that the cached mount table did not reflect.
    /// Read identity and capacity together, without resolving a URL or following
    /// a replacement symlink. A missing attribute is not a zero-byte reading.
    static func refresh(_ disk: MountedDisk) -> (sample: Self, startupDevice: String)? {
        guard let key = disk.attachment, key.path == disk.path, let uuid = disk.volumeUUID else { return nil }
        var request = attrlist()
        request.bitmapcount = UInt16(ATTR_BIT_MAP_COUNT)
        request.commonattr = UInt32(ATTR_CMN_RETURNED_ATTRS) | UInt32(ATTR_CMN_FSID)
        let required = UInt32(ATTR_VOL_SIZE | ATTR_VOL_SPACEAVAIL | ATTR_VOL_UUID)
        request.volattr = UInt32(ATTR_VOL_INFO) | required | UInt32(ATTR_VOL_SPACEUSED)
        // Packed Darwin layout: length, returned masks, fsid, size, available,
        // optional used, UUID. SPACEUSED precedes UUID despite its higher bit.
        var buffer = [UInt8](repeating: 0, count: 72)
        let rc = buffer.withUnsafeMutableBytes {
            getattrlist(key.path, &request, $0.baseAddress, $0.count, UInt32(FSOPT_NOFOLLOW))
        }
        guard rc == 0 else { return nil }
        return buffer.withUnsafeBytes { bytes in
            let length = bytes.loadUnaligned(as: UInt32.self)
            let mask = bytes.loadUnaligned(fromByteOffset: 4, as: attribute_set_t.self)
            let hasUsed = mask.volattr & UInt32(ATTR_VOL_SPACEUSED) != 0
            guard length == (hasUsed ? 72 : 64), mask.commonattr & UInt32(ATTR_CMN_FSID) != 0,
                  mask.volattr & required == required,
                  bytes.loadUnaligned(fromByteOffset: 24, as: UInt64.self) == key.fsid,
                  UUID(uuid: bytes.loadUnaligned(fromByteOffset: hasUsed ? 56 : 48, as: uuid_t.self)) == UUID(uuidString: uuid)
            else { return nil }
            let capacity = bytes.loadUnaligned(fromByteOffset: 32, as: Int64.self)
            let available = bytes.loadUnaligned(fromByteOffset: 40, as: Int64.self)
            guard capacity > 0, available >= 0, available <= capacity else { return nil }
            let own = hasUsed ? bytes.loadUnaligned(fromByteOffset: 48, as: Int64.self) : nil
            let used = volumeUsage(source: key.source, sampledPath: key.path, sampledBytes: own)
            return (Self(date: Date(), available: available, used: used, capacity: capacity), key.source)
        }
    }

    private static func volumeUsage(source: String, sampledPath: String? = nil,
                                    sampledBytes: Int64? = nil) -> [String: Int64] {
        // APFS shares available blocks. Reuse the measured volume's allocation.
        guard let container = containerDevice(of: source) else { return [:] }
        var mounts: UnsafeMutablePointer<statfs>?
        let count = getmntinfo_r_np(&mounts, MNT_NOWAIT)
        defer { free(mounts) }
        guard let mounts, count > 0 else { return [:] }
        var used: [String: Int64] = [:]
        for mount in UnsafeBufferPointer(start: mounts, count: Int(count)) {
            guard name(mount.f_fstypename) == "apfs",
                  containerDevice(of: name(mount.f_mntfromname)) == container else { continue }
            let path = name(mount.f_mntonname)
            if let bytes = path == sampledPath ? sampledBytes : usedBytes(at: path), bytes >= 0 {
                used[path] = bytes
            }
        }
        return used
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
    var availableBytes: Int64?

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
        return VolumeChartPoint(date: date, occupiedBytes: max(0, capacity - max(0, available)), availableBytes: available)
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

    /// `stored` reads the files instead of asking the service, which has no history of a disk that is away.
    func trend(in range: ClosedRange<Date>, stored: Bool = false) async -> VolumeCapacityTrend? {
        if DailyConnection.connected, !stored {
            return try? await DailyConnection.send(.init(op: .capacity, id: remoteID, from: range.lowerBound,
                                                        through: range.upperBound)).volumeTrend
        }
        return await diagnostics.trend(in: range)
    }

    /// Shows the last samples of a disk that is away.
    func loadStored() async {
        guard let (stored, start) = await diagnostics.storedReports(), reports.isEmpty else { return }
        update(stored, historyStart: start)
    }

    func historicalReport(from: Date, through: Date?, stored: Bool = false) async -> VolumeCapacityReport? {
        if DailyConnection.connected, !stored {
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
    var space = CheckpointSpace.system
    private var retryAfter: TimeInterval = 0
    private var retryDelay: TimeInterval = 5
    private var pendingError: Error?
    private var connections: [DiskConnection] = []
    private var disconnections: [Date] = []
    private var lastPruneDay: Int?
    private var latestCapacity: (date: Date, bytes: Int64)?

    init(directory: URL, retentionDays: Int, now: Date = Date()) {
        self.directory = directory
        self.retentionDays = min(30, max(1, retentionDays))
        sessionStart = now
    }

    /// Reads what is stored and never changes the files.
    init(reading directory: URL, now: Date = Date()) {
        self.directory = directory
        retentionDays = 30
        sessionStart = now
        readFiles()
    }

    /// When the files last changed.
    static func version(of directory: URL) -> Date? {
        let files = (try? FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: [.contentModificationDateKey])) ?? []
        return files.compactMap { try? $0.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate }.max()
    }

    func restore(diagnostics: [URL]) {
        prune(at: sessionStart)
        readFiles()
        guard minutes.isEmpty else { return }
        importDiagnostics(diagnostics)
        flush()
    }

    private func readFiles() {
        connections = DiskConnectionLog.read(in: directory)
        disconnections = connections.filter { $0.event == .disconnected }.map(\.time).sorted()
        for (day, url) in historyFiles() where day >= dayKey(sessionStart) - retentionDays {
            guard let data = try? Data(contentsOf: url) else { continue }
            let decoder = JSONDecoder()
            for line in data.split(separator: 10) {
                if let minute = try? decoder.decode(VolumeMinute.self, from: line) {
                    merge(minute)
                }
            }
        }
    }

    func setRetention(_ days: Int) {
        retentionDays = min(30, max(1, days))
        lastPruneDay = nil
        prune(at: Date())
    }

    func record(_ sample: VolumeCapacitySample) {
        if lastPruneDay != dayKey(sample.date) { prune(at: sample.date) }
        let key = minuteKey(sample.date)
        if recent[key] == nil { recent = recent.filter { $0.key >= key - 62 } }
        recent[key, default: []].append(sample)
        merge(VolumeMinute(sample))
        pending.insert(key)
        retryPending(at: sample.date)
    }

    func retryPending(at now: Date) {
        guard !pending.isEmpty, ProcessInfo.processInfo.systemUptime >= retryAfter else { return }
        flush(through: minuteKey(now) - 1)
    }

    func flush() {
        flush(through: Int.max)
    }

    func commit() throws {
        flush()
        if !pending.isEmpty { throw pendingError ?? CocoaError(.fileWriteUnknown) }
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
                try space.check(url, bytes: Int64(bytes.count))
                if FileManager.default.fileExists(atPath: url.path) {
                    let handle = try FileHandle(forWritingTo: url)
                    defer { try? handle.close() }
                    let original = try handle.seekToEnd()
                    do { try handle.write(contentsOf: bytes) }
                    catch {
                        // A short write can include valid lines. Rewind only
                        // our own failed append before replaying the batch.
                        try? handle.truncate(atOffset: original)
                        throw error
                    }
                } else {
                    try bytes.write(to: url, options: .atomic)
                }
                pending.subtract(keys)
            } catch {
                pendingError = error
                retryAfter = ProcessInfo.processInfo.systemUptime + retryDelay
                retryDelay = min(300, retryDelay * 2)
                return
            }
        }
        pendingError = nil
        retryAfter = 0
        retryDelay = 5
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
            // A foreign directory named like a daily log is never ours.
            _ = unlink(url.path)
        }
    }

    private func minuteKey(_ date: Date) -> Int { Int(date.timeIntervalSince1970 / 60) }
    private func dayKey(_ date: Date) -> Int { minuteKey(date) / 1_440 }

    var newestSample: VolumeCapacitySample? { minuteKeys.last.flatMap { minutes[$0]?.last } }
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
        guard from <= end, DiskConnection.wasConnected(in: connections, at: end) != false else { return nil }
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
        guard let latest, !disconnections.contains(where: { $0 > latest.date && $0 <= end }) else { return nil }
        let start = through == nil ? latest.date : from
        let series = (minuteKey(start)...lastMinute).compactMap { minutes[$0] }
        return report(from: start, latest: latest, history: series, historicalEnd: end)
    }

    func reports(at latest: VolumeCapacitySample) -> [ChangeInterval: VolumeCapacityReport] {
        let firstVisible = minuteKey(latest.date - 7 * 86_400 - 90)
        let lastVisible = minuteKey(latest.date)
        let history = minuteKeys.compactMap { firstVisible <= $0 && $0 <= lastVisible ? minutes[$0] : nil }
        return Dictionary(uniqueKeysWithValues: ChangeInterval.allCases.map { interval in
            let cutoff = latest.date.addingTimeInterval(-interval.seconds)
            // Folder reports use whole minutes for these ranges too.
            let from = interval.seconds > 60 && interval.seconds <= 86400
                ? Date(timeIntervalSince1970: Double(minuteKey(cutoff) * 60)) : cutoff
            return (interval, report(from: from, latest: latest, history: history))
        })
    }

    private func report(from: Date, latest: VolumeCapacitySample,
                        history: [VolumeMinute], historicalEnd: Date? = nil) -> VolumeCapacityReport {
        func firstIndex(endingAtOrAfter date: Date) -> Int {
            var lo = 0, hi = history.count
            while lo < hi {
                let mid = (lo + hi) / 2
                if history[mid].last.date < date { lo = mid + 1 } else { hi = mid }
            }
            return lo
        }
        // Use the first observed sample inside the window for the chart and all readouts.
        // A jump just before the window must not change the sign of the reported delta.
        let visible = history[firstIndex(endingAtOrAfter: from)...]
        let baseline = visible.first.flatMap { minute in
            observations(minute).filter { $0.date >= from && $0.date <= latest.date }.min { $0.date < $1.date }
        }
        let hasBaseline = baseline.map { $0.date < latest.date } ?? false
        let changes = latest.used.reduce(into: [String: Int64]()) { output, item in
            if hasBaseline, let old = baseline?.used[item.key] { output[item.key] = item.value - old }
        }

        let window = from...max(from, latest.date)
        let trend = chartTrend(in: window, context: window, history: visible, useLatestCapacity: historicalEnd == nil)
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
        var nextBreak = disconnections.startIndex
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
            guard !points.isEmpty else { continue }
            if raw != nil { collect() }
            for point in points {
                // A short unplug can fit entirely inside one minute, even within one chart bin.
                let before = nextBreak
                while nextBreak < disconnections.endIndex, disconnections[nextBreak] <= point.date { nextBreak += 1 }
                if let previous, point.date.timeIntervalSince(previous) > VolumeCapacityTrend.maximumSampleGap || before != nextBreak {
                    collect()
                    if !segment.isEmpty { segments.append(segment) }
                    segment = []
                }
                if raw != nil {
                    if segment.last != point { segment.append(point) }
                } else { bin.append(point) }
                previous = point.date
            }
        }
        collect()
        if !segment.isEmpty { segments.append(segment) }
        return VolumeCapacityTrend(range: context, segments: segments, complete: false).showing(window)
    }
}
