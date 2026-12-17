import Foundation
@testable import SpaceHelperCore

/// Evidence about an inclusive directory, or its balance after the nearest
/// separately listed subtrees have been subtracted. No disk reads or paths
/// are emitted by the classifier.
struct DirectoryAuditEvidence {
    enum Reason: String, CaseIterable {
        case restricted, coverage, laterMinutes, sameMinute, beforeLedger, beforeGap, unresolved
    }

    let excess: Int64
    let restricted: Int64
    let affectedByCoverage: Bool
    let later: Int64
    let boundary: Int64
    let beforeLedger: Int64?
    let beforeGap: Int64?
    let crossesGap: Bool

    var reason: Reason {
        if restricted != 0 { return .restricted }
        if affectedByCoverage { return .coverage }
        if later >= excess && boundary == 0 { return .laterMinutes }
        if boundary != 0 { return .sameMinute }
        // Earlier activity is context, not proof of the cause. In particular
        // a gap alone cannot account for an excess.
        let remaining = excess - later
        if let beforeLedger, beforeLedger >= remaining { return .beforeLedger }
        if let beforeGap, beforeGap >= remaining { return .beforeGap }
        return .unresolved
    }

    struct Scope {
        let path: String
        let excluded: [String]

        init(_ path: String, listed: Set<String> = []) {
            self.path = path
            excluded = listed.filter { child in
                guard child != path, PathRules.contains(child, under: path) else { return false }
                var cursor = PathRules.parentOfNormalizedPath(child)
                while let parent = cursor, parent != path {
                    if listed.contains(parent) { return false }
                    cursor = PathRules.parentOfNormalizedPath(parent)
                }
                return true
            }
        }

        func value(_ totals: [String: Int64]) -> Int64 {
            (totals[path] ?? 0) - excluded.reduce(0) { $0 + (totals[$1] ?? 0) }
        }

        func intersects(_ issue: String) -> Bool {
            if PathRules.contains(path, under: issue) { return true }
            return PathRules.contains(issue, under: path) &&
                !excluded.contains { PathRules.contains(issue, under: $0) }
        }
    }

    init(scope: Scope, delta: Int64, indexed: Int64, checkpoint: Date, from: Date,
         history: ActivityArchive, selected: [ActivityBucket], unavailable: Set<String>,
         ledgerSince: Date? = nil) {
        excess = delta - indexed
        restricted = selected.reduce(0) { $0 + scope.value($1.expanded().sources[ActivitySource.restricted.rawValue] ?? [:]) }
        affectedByCoverage = unavailable.contains(where: scope.intersects)
        let end = Int(checkpoint.timeIntervalSince1970) / 60
        let minute = history.minutes[end]
        boundary = history.saved > checkpoint ? scope.value(minute?.expanded().paths ?? [:]) : 0
        later = history.minutes.reduce(0) { sum, pair in
            guard pair.key > end, pair.key <= Int(history.saved.timeIntervalSince1970) / 60 else { return sum }
            return sum + scope.value(pair.value.expanded().paths)
        }
        let lastGap = history.gaps.filter { $0.end > from && $0.start <= history.saved }
            .map(\.start).max()
        crossesGap = lastGap != nil

        // Only use whole buckets contained within the requested interval.
        // Never extrapolate a partial hour or add a minute twice.
        func earlier(_ cutoff: Date?) -> Int64? {
            guard let cutoff, cutoff > from, cutoff <= history.saved else { return nil }
            let first = Int(ceil(from.timeIntervalSince1970 / 3600))
            let stop = Int(cutoff.timeIntervalSince1970 / 3600)
            let hours = history.hours.reduce(Int64(0)) { sum, pair in
                guard pair.key >= first && pair.key < stop else { return sum }
                return sum + scope.value(pair.value.expanded().paths)
            }
            return history.minutes.reduce(hours) { sum, pair in
                guard pair.key / 60 < first || pair.key / 60 >= stop,
                      Double(pair.key * 60) >= from.timeIntervalSince1970,
                      Double((pair.key + 1) * 60) <= cutoff.timeIntervalSince1970 else { return sum }
                return sum + scope.value(pair.value.expanded().paths)
            }
        }
        beforeLedger = earlier(ledgerSince)
        beforeGap = earlier(lastGap)
    }
}
