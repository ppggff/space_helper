import Foundation

enum ChangeInterval: String, CaseIterable, Codable {
    case minute = "1分钟"
    case hour = "1小时"
    case threeHours = "3小时"
    case sixHours = "6小时"
    case twelveHours = "12小时"
    case day = "24小时"
    case threeDays = "3天"
    case week = "7天"
    case session = "会话"

    var label: String.LocalizationValue { String.LocalizationValue(rawValue) }

    var seconds: TimeInterval? {
        switch self {
        case .minute: 60
        case .hour: 3600
        case .threeHours: 3 * 3600
        case .sixHours: 6 * 3600
        case .twelveHours: 12 * 3600
        case .day: 86400
        case .threeDays: 3 * 86400
        case .week: 604800
        case .session: nil
        }
    }

    var usesPersistentHistory: Bool {
        (seconds ?? 0) > 3600
    }

    func adjacent(_ offset: Int) -> Self? {
        let options = Self.allCases
        guard let index = options.firstIndex(of: self), options.indices.contains(index + offset) else { return nil }
        return options[index + offset]
    }
}

struct ChangeSample: Codable, Sendable {
    let date: Date
    let allocatedSize: Int64
    let directories: [String: Int64]
}

struct ChangeTracker {
    private var samples: [ChangeSample] = []
    private var sessionOrigin: ChangeSample?
    private let minimumSampleInterval: TimeInterval
    private let maximumSamples: Int
    private let maximumAge: TimeInterval?
    private let sparseDirectories: Bool

    init(
        minimumSampleInterval: TimeInterval = 5,
        maximumSamples: Int = 720,
        maximumAge: TimeInterval? = nil,
        sparseDirectories: Bool = false,
        samples: [ChangeSample] = []
    ) {
        self.minimumSampleInterval = minimumSampleInterval
        self.maximumSamples = maximumSamples
        self.maximumAge = maximumAge
        self.sparseDirectories = sparseDirectories
        self.samples = samples.sorted { $0.date < $1.date }
        if let last = self.samples.last { prune(now: last.date) }
        if maximumAge == nil { sessionOrigin = self.samples.first }
    }

    var storedSamples: [ChangeSample] {
        samples
    }

    @discardableResult
    mutating func record(_ sample: ChangeSample) -> Bool {
        if maximumAge == nil, sessionOrigin == nil { sessionOrigin = sample }
        // Keep the last completed bucket fixed while updating the provisional sample.
        let coalesce = samples.count >= 2 &&
            sample.date.timeIntervalSince(samples[samples.count - 1].date) < minimumSampleInterval &&
            samples[samples.count - 1].date.timeIntervalSince(samples[samples.count - 2].date) < minimumSampleInterval
        var storedSample = sample
        if sparseDirectories {
            let referenceIndex = coalesce && samples.count > 1 ? samples.count - 2 : samples.count - 1
            let previous = referenceIndex >= 0 ? directories(through: referenceIndex) : [:]
            var changes = [String: Int64]()
            for (path, value) in sample.directories where previous[path] != value {
                changes[path] = value
            }
            for path in previous.keys where sample.directories[path] == nil {
                changes[path] = -1
            }
            storedSample = ChangeSample(date: sample.date, allocatedSize: sample.allocatedSize, directories: changes)
        }
        if coalesce, samples.count > 1 {
            samples[samples.count - 1] = storedSample
        } else {
            samples.append(storedSample)
        }
        prune(now: sample.date)
        return true
    }

    private mutating func prune(now: Date) {
        var pruneCount = 0
        if let maximumAge {
            let cutoff = now.addingTimeInterval(-maximumAge)
            pruneCount = samples.lastIndex { $0.date <= cutoff } ?? 0
        }
        if samples.count > maximumSamples {
            pruneCount = max(pruneCount, samples.count - maximumSamples)
        }
        if pruneCount > 0 {
            if sparseDirectories, pruneCount < samples.count {
                let baseline = directories(through: pruneCount)
                let first = samples[pruneCount]
                samples[pruneCount] = ChangeSample(date: first.date, allocatedSize: first.allocatedSize, directories: baseline)
            }
            samples.removeFirst(pruneCount)
        }
    }

    func baseline(for interval: ChangeInterval, now: Date) -> ChangeSample? {
        if interval == .session, let sessionOrigin { return sessionOrigin }
        guard let index = baselineIndex(for: interval, now: now) else { return nil }
        return samples[index]
    }

    func hasFullHistory(for interval: ChangeInterval, now: Date) -> Bool {
        guard let first = samples.first else { return false }
        guard let seconds = interval.seconds else { return true }
        return first.date <= now.addingTimeInterval(-seconds)
    }

    func netChange(for interval: ChangeInterval, now: Date) -> Int64 {
        guard let baseline = baseline(for: interval, now: now), let latest = samples.last else { return 0 }
        return latest.allocatedSize - baseline.allocatedSize
    }

    func ratePerSecond(now: Date) -> Double {
        guard samples.count > 1,
              let baseline = baseline(for: .minute, now: now),
              let latest = samples.last else { return 0 }
        let elapsed = max(1, min(60, now.timeIntervalSince(baseline.date)))
        return Double(latest.allocatedSize - baseline.allocatedSize) / elapsed
    }

    func directoryChanges(for interval: ChangeInterval, now: Date) -> [String: Int64] {
        guard let baselineIndex = baselineIndex(for: interval, now: now), !samples.isEmpty else { return [:] }
        let retainedBaseline = interval == .session ? sessionOrigin?.directories : nil
        let baseline = retainedBaseline ?? directories(through: baselineIndex)
        let latest = sparseDirectories ? directories(through: samples.count - 1) : samples[samples.count - 1].directories
        var result: [String: Int64] = [:]
        for (path, value) in latest {
            result[path] = value - (baseline[path] ?? 0)
        }
        return result
    }

    func trend(for interval: ChangeInterval, now: Date) -> [Double] {
        guard let baseline = baseline(for: interval, now: now) else { return [] }
        return samples.filter { $0.date >= baseline.date }.map { Double($0.allocatedSize) }
    }

    private func baselineIndex(for interval: ChangeInterval, now: Date) -> Int? {
        guard !samples.isEmpty else { return nil }
        guard let seconds = interval.seconds else { return 0 }
        let cutoff = now.addingTimeInterval(-seconds)
        return samples.lastIndex { $0.date <= cutoff } ?? 0
    }

    private func directories(through index: Int) -> [String: Int64] {
        guard sparseDirectories else { return samples[index].directories }
        var values = [String: Int64]()
        for sample in samples.prefix(index + 1) {
            for (path, value) in sample.directories {
                if value < 0 {
                    values.removeValue(forKey: path)
                } else {
                    values[path] = value
                }
            }
        }
        return values
    }
}
