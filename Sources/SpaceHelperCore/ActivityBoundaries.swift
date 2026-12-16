import Foundation

/// Only the first hour of a rolling window needs splitting. Keep bounded
/// minute summaries for that edge and use full hour buckets everywhere else.
struct ActivityBoundaries: Codable, Sendable {
    private(set) var closed: [Int: [Int: ActivityBucket]] = [:]
    private var cache: [Int: (minute: Int, bucket: ActivityBucket)] = [:]
    private var pending: [Int: ActivityBucket] = [:]
    private var firstCompleteHour = Int.min
    private enum CodingKeys: CodingKey { case closed }

    mutating func resume(at hour: Int) {
        // Only the saved hour is guaranteed to have all its minutes. In
        // particular, equal net totals cannot prove that a prior tail is whole.
        firstCompleteHour = hour
        pending.removeAll()
        cache.removeAll()
    }

    mutating func finishMinute(_ key: Int, bucket: ActivityBucket, root: String) {
        var slice = bucket
        slice.compact(root: root, limit: 64)
        pending[key] = slice
    }

    mutating func seal(before hour: Int, minutes: [Int: ActivityBucket], hours: [Int: ActivityBucket], root: String) {
        let oldest = hour - 24
        if closed.keys.contains(where: { $0 < oldest }) {
            closed = closed.filter { $0.key >= oldest }
            cache = cache.filter { $0.key >= oldest }
        }
        // Normally only the last active minute remains. Also handle a
        // checkpoint restored after sleep without a live rollover.
        for key in Set(minutes.keys.map { $0 / 60 }) where key < hour && key >= max(oldest, firstCompleteHour) && closed[key] == nil {
            guard let whole = hours[key] else { continue }
            let slices = minutes.filter { $0.key / 60 == key }
            let net = slices.values.reduce(Int64(0)) { $0 + ($1.paths[root] ?? 0) }
            guard net == whole.paths[root, default: 0] else { continue }
            for (minute, bucket) in slices where pending[minute] == nil {
                finishMinute(minute, bucket: bucket, root: root)
            }
            closed[key] = pending.filter { $0.key / 60 == key }
        }
        pending = pending.filter { $0.key / 60 == hour }
    }

    mutating func invalidate(hour: Int) {
        closed[hour] = nil
        cache[hour] = nil
    }

    mutating func suffix(from minute: Int, whole: ActivityBucket) -> ActivityBucket? {
        let hour = minute / 60
        guard let slices = closed[hour] else { return nil }
        if let hit = cache[hour], hit.minute == minute { return hit.bucket }
        var result = ActivityBucket()
        for (key, slice) in slices where key >= minute {
            result.merge(slice)
        }
        // Rebase the retained extrema for the first hour. The line and
        // its reported total must exclude exactly the same leading minutes.
        if let original = whole.detail {
            var detail = HourDetail()
            detail.precision = original.precision
            for (path, series) in original.paths {
                guard let total = whole.paths[path], series.last?.level == total,
                      let included = result.paths[path] else { continue }
                let prefix = total - included
                let suffix = series.drop { $0.offset < minute % 60 * 60 }
                guard !suffix.isEmpty else { continue }
                detail.paths[path] = suffix.map { HourDetail.Sample(offset: $0.offset, level: $0.level - prefix) }
                detail.count += suffix.count
            }
            result.detail = detail
        }
        cache[hour] = (minute, result)
        return result
    }
}
