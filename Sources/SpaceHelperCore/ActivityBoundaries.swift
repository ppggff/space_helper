import Foundation

/// Only the first hour of a rolling window needs splitting. Keep bounded
/// minute summaries for that edge and use full hour buckets everywhere else.
struct ActivityBoundaries: Codable, Sendable {
    private(set) var closed: [Int: [Int: ActivityBucket]] = [:]
    private final class SplitCache: @unchecked Sendable {
        private let lock = NSLock()
        private var entry: (minute: Int, bucket: ActivityBucket)?
        func get(_ minute: Int) -> ActivityBucket? {
            lock.withLock { entry?.minute == minute ? entry?.bucket : nil }
        }
        func set(_ minute: Int, _ bucket: ActivityBucket) {
            guard bucket.paths.count <= 65_536 else { return }
            lock.withLock { entry = (minute, bucket) }
        }
    }
    private var cache = SplitCache()
    private var pending: [Int: ActivityBucket] = [:]
    private var unavailableHours: Set<Int>?
    var invalidatedHours: Set<Int> { unavailableHours ?? [] }
    private var firstCompleteHour = Int.min
    private enum CodingKeys: CodingKey { case closed, unavailableHours }

    mutating func resume(at hour: Int) {
        // Only the saved hour is guaranteed to have all its minutes. In
        // particular, equal net totals cannot prove that a prior tail is whole.
        firstCompleteHour = hour
        pending.removeAll()
        cache = SplitCache()
    }

    func moved(by move: PathMove) -> ActivityBoundaries {
        var result = ActivityBoundaries()
        result.closed = closed.mapValues { $0.mapValues { $0.moved(by: move) } }
        result.unavailableHours = unavailableHours
        return result
    }

    mutating func finishMinute(_ key: Int, bucket: ActivityBucket, root: String) {
        var slice = bucket
        slice.compact(root: root, limit: 64)
        pending[key] = slice
    }

    mutating func postLate(_ posting: ActivityPosting, minute: Int, currentHour: Int,
                           source: ActivitySource, limited: Bool, root: String, minuteBucket: ActivityBucket?) {
        let hour = minute / 60
        if var slices = closed[hour] {
            var slice = slices[minute] ?? ActivityBucket()
            slice.post(posting, source: source, limited: limited)
            slice.compact(root: root, limit: 64)
            slices[minute] = slice
            closed[hour] = slices
            cache = SplitCache()
        } else if hour == currentHour, let minuteBucket {
            finishMinute(minute, bucket: minuteBucket, root: root)
        } else if hour >= currentHour - 24 {
            invalidate(hour: hour)
        }
    }

    mutating func seal(before hour: Int, minutes: [Int: ActivityBucket], hours: [Int: ActivityBucket], root: String) {
        for key in closed.keys {
            for minute in closed[key]!.keys where closed[key]![minute]!.cold == nil {
                closed[key]![minute]?.adoptSegment()
            }
        }
        let oldest = hour - 24
        unavailableHours = unavailableHours?.filter { $0 >= oldest }
        if closed.keys.contains(where: { $0 < oldest }) {
            closed = closed.filter { $0.key >= oldest }
            cache = SplitCache()
        }
        // Normally only the last active minute remains. Also handle a
        // checkpoint restored after sleep without a live rollover.
        let candidates = Set(minutes.keys.map { $0 / 60 }).union(pending.keys.map { $0 / 60 })
        for key in candidates where key < hour && key >= max(oldest, firstCompleteHour) &&
            closed[key] == nil && unavailableHours?.contains(key) != true {
            guard let whole = hours[key] else { continue }
            for (minute, bucket) in minutes where minute / 60 == key {
                finishMinute(minute, bucket: bucket, root: root)
            }
            let slices = pending.filter { $0.key / 60 == key }
            let net = slices.values.reduce(Int64(0)) { $0 + ($1.amount(root) ?? 0) }
            guard net == (whole.amount(root) ?? 0) else { continue }
            closed[key] = slices
        }
        pending = pending.filter { $0.key / 60 == hour }
    }

    mutating func invalidate(hour: Int) {
        if unavailableHours == nil { unavailableHours = [] }
        unavailableHours?.insert(hour)
        pending = pending.filter { $0.key / 60 != hour }
        if closed.removeValue(forKey: hour) != nil { cache = SplitCache() }
    }

    func suffix(from minute: Int, whole: ActivityBucket) -> ActivityBucket? {
        let hour = minute / 60
        guard let slices = closed[hour] else { return nil }
        if let hit = cache.get(minute) { return hit }
        var result = ActivityBucket()
        for (key, slice) in slices where key >= minute {
            result.merge(slice)
        }
        rebase(&result, from: minute, whole: whole, directory: nil)
        // Cache just the most recent split, never 24 expanded hours.
        cache.set(minute, result)
        return result
    }

    // A directory report adds immediate children directly from these same
    // minute slices. Only its own net and extrema need a clipped hour for
    // the chart. Full-tree readers keep the existing suffix above.
    func slices(from minute: Int) -> [ActivityBucket]? {
        guard let entries = closed[minute / 60] else { return nil }
        return entries.keys.filter { $0 >= minute }.sorted().compactMap { entries[$0] }
    }

    func trendSuffix(_ slices: [ActivityBucket], from minute: Int, whole: ActivityBucket, directory: String) -> ActivityBucket {
        var result = ActivityBucket()
        for slice in slices {
            if let value = slice.reading(directory).amount {
                result.add(directory, bytes: value, source: .live)
            }
            if let duplicate = slice.duplicate(directory) {
                result.sources[ActivityBucket.duplicateAllocationKey, default: [:]][directory, default: 0] += duplicate
            }
        }
        rebase(&result, from: minute, whole: whole, directory: directory)
        return result
    }

    private func rebase(_ result: inout ActivityBucket, from minute: Int, whole: ActivityBucket, directory: String?) {
        // Rebase the retained extrema for the first hour. The line and
        // its reported total must exclude exactly the same leading minutes.
        if let original = whole.detail {
            var detail = HourDetail()
            detail.precision = original.precision
            for (path, series) in original.paths where directory == nil || directory == path {
                guard let total = whole.amount(path), series.last?.level == total,
                      let included = result.paths[path] else { continue }
                let prefix = total - included
                let suffix = series.drop { $0.offset < minute % 60 * 60 }
                guard !suffix.isEmpty else { continue }
                detail.paths[path] = suffix.map { HourDetail.Sample(offset: $0.offset, level: $0.level - prefix) }
                detail.count += suffix.count
            }
            result.detail = detail
        }
    }
}
