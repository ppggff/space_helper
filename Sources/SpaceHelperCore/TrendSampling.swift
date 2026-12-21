import Foundation

/// Time bins stay anchored to the clock while the viewport moves. Preserve
/// real observations in chronological order, including a return to baseline.
package enum TrendSampling {
    package static func reduce<T>(_ input: [T], seconds: Int,
                                  time: (T) -> Int, value: (T) -> Int64) -> [T] {
        guard input.count > 4, seconds > 1 else { return input }
        var output: [T] = []
        var first = 0
        while first < input.count {
            let end = (time(input[first]) / seconds + 1) * seconds
            var low = first, high = first, next = first + 1
            while next < input.count, time(input[next]) < end {
                if value(input[next]) < value(input[low]) { low = next }
                if value(input[next]) > value(input[high]) { high = next }
                next += 1
            }
            output.append(input[first])
            let a = min(low, high), b = max(low, high)
            if a > first && a < next - 1 { output.append(input[a]) }
            if b > first && b < next - 1 && b != a { output.append(input[b]) }
            if next > first + 1 { output.append(input[next - 1]) }
            first = next
        }
        return output
    }

    package static func interval(span: TimeInterval, width: Double = 720) -> Int {
        if span <= 60 { return 1 }
        let groups = max(32, min(360, Int(width / 4)))
        if span < 3660 { return max(1, Int(ceil(span / Double(groups * 2)))) }
        return max(1, Int(ceil(span / Double(groups * 60)))) * 60
    }
}

extension ActivityTrend {
    package func sampled(width: Double = 720) -> Self {
        let step = TrendSampling.interval(span: through.timeIntervalSince(from), width: width)
        let kept = TrendSampling.reduce(points, seconds: step,
                                        time: { Int($0.date.timeIntervalSince1970) }, value: { $0.netBytes })
        guard kept.count < points.count else { return self }
        var previous: Int64 = 0
        let reduced = kept.map { point in
            defer { previous = point.netBytes }
            let delta = point.netBytes - previous
            return ActivityTrendPoint(date: point.date, deltaBytes: delta, netBytes: point.netBytes,
                                      originalDelta: delta == point.observationDelta ? nil : point.observationDelta)
        }
        return Self(from: from, through: through, resolution: resolution, points: reduced, gaps: gaps)
    }
}

/// Optional detail alongside authoritative hourly totals. A bounded number
/// of directory paths share a budget. Files never need their own chart.
struct HourDetail: Codable, Sendable {
    struct Sample: Sendable {
        var offset: Int
        var level: Int64
    }
    var paths: [String: [Sample]] = [:]
    var count = 0
    var precision = 1

    init() {}

    // Flat pairs avoid repeating JSON keys for every retained observation.
    private enum CodingKeys: CodingKey { case paths, precision }

    init(from decoder: Decoder) throws {
        let data = try decoder.container(keyedBy: CodingKeys.self)
        precision = try data.decode(Int.self, forKey: .precision)
        let packed = try data.decode([String: [Int64]].self, forKey: .paths)
        for (path, pairs) in packed {
            guard pairs.count.isMultiple(of: 2), count + pairs.count / 2 <= 8192 else { continue }
            var series: [Sample] = []
            series.reserveCapacity(pairs.count / 2)
            for i in stride(from: 0, to: pairs.count, by: 2) {
                let offset = Int(pairs[i])
                guard offset > (series.last?.offset ?? -1), offset < 3600 else { break }
                series.append(Sample(offset: offset, level: pairs[i + 1]))
            }
            if series.count == pairs.count / 2 {
                paths[path] = series
                count += series.count
            }
        }
    }

    func encode(to encoder: Encoder) throws {
        var data = encoder.container(keyedBy: CodingKeys.self)
        try data.encode(precision, forKey: .precision)
        try data.encode(paths.mapValues { series in
            var pairs: [Int64] = []
            pairs.reserveCapacity(series.count * 2)
            for point in series {
                pairs.append(Int64(point.offset))
                pairs.append(point.level)
            }
            return pairs
        }, forKey: .paths)
    }

    mutating func record(_ path: String, offset: Int, level: Int64) {
        guard paths.count < 128 || paths[path] != nil else { return }
        if count >= 8192 {
            if precision < 600 { compact(to: min(600, max(1, precision) * 10)) }
            if count >= 8192 { return }
        }
        if let last = paths[path]?.last {
            guard last.offset <= offset else { return }
            if last.offset == offset {
                let index = paths[path]!.count - 1
                paths[path]![index].level = level
                return
            }
        }
        paths[path, default: []].append(Sample(offset: offset, level: level))
        count += 1
    }

    mutating func compact(to step: Int) {
        guard step > precision else { return }
        precision = step
        count = 0
        for path in paths.keys {
            let series = TrendSampling.reduce(paths[path]!, seconds: step, time: { $0.offset }, value: { $0.level })
            paths[path] = series
            count += series.count
        }
    }
}

extension ActivityTrend {
    package static func empty(in domain: ClosedRange<Date>) -> Self {
        Self(from: domain.lowerBound, through: domain.upperBound, resolution: 1, points: [], gaps: [])
    }

    /// Snap only near an observation. Empty time and interruptions remain
    /// selectable at the pointer time, without jumping across a gap.
    package func observation(at date: Date, tolerance: TimeInterval) -> ActivityTrendPoint? {
        guard !points.isEmpty, from <= date, date <= through else { return nil }
        var low = 0, high = points.count
        while low < high {
            let mid = (low + high) / 2
            if points[mid].date < date { low = mid + 1 } else { high = mid }
        }
        let before = points[max(0, low - 1)]
        let after = points[min(low, points.count - 1)]
        let best = abs(date.timeIntervalSince(before.date)) <= abs(after.date.timeIntervalSince(date)) ? before : after
        guard abs(best.date.timeIntervalSince(date)) <= tolerance,
              !gaps.contains(where: { $0.lowerBound <= max(best.date, date) && $0.upperBound > min(best.date, date) })
        else { return nil }
        return best
    }
}
