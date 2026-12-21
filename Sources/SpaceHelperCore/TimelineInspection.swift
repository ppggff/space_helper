import Foundation

package struct TimelineCoverage: Codable, Equatable, Sendable {
    package let from: Date?
    package let through: Date?
    package let incomplete: Bool
    package let limited: Bool
}

package struct HistoricalDirectoryPage: Codable, Sendable {
    package struct Row: Codable, Equatable, Identifiable, Sendable {
        package let path: String
        package let estimatedBytes: Int64?
        package let detailsMissing: Bool
        package var id: String { path }

        package init(path: String, estimatedBytes: Int64?, detailsMissing: Bool) {
            self.path = path
            self.estimatedBytes = estimatedBytes
            self.detailsMissing = detailsMissing
        }
    }

    package let at: Date?
    package let directory: Row
    package let children: [Row]
    package var change: TimelineDirectoryChange?
    package var analysisID: UUID?
    package var coverageSummarized: Bool?
    package var estimateInterrupted: Bool?
}

package struct TimelineDirectoryChange: Codable, Sendable {
    package let coverage: TimelineCoverage
    package let net: Int64
    package let children: [String: Int64]
    package let unknownChildren: Set<String>
    package let directories: Set<String>?
}

package struct TimelineHistory: Sendable {
    let from: Int?
    let through: Int?
    let buckets: [ActivityBucket]
    let gap: Bool
    let unavailable: Set<String>
    let root: String
    package var pointResolution: Int?
    var opaqueBuckets: Set<ObjectIdentifier> = []
    var coverageSummarized = false
    var rollbackInterrupted: Bool?
    var bridgedReplayBuckets: Set<ObjectIdentifier> = []

    package var start: Date? { from.map { Date(timeIntervalSince1970: Double($0)) } }
    package var end: Date? { through.map { Date(timeIntervalSince1970: Double($0)) } }

    func overlapsUnavailable(_ path: String) -> Bool {
        unavailable.contains { PathRules.contains(path, under: $0) || PathRules.contains($0, under: path) }
    }

    func coverage(for path: String) -> TimelineCoverage {
        TimelineCoverage(from: start, through: end, incomplete: gap || coverageSummarized || overlapsUnavailable(path),
                         limited: buckets.contains(where: \.limited))
    }

    func isOpaque(_ bucket: ActivityBucket) -> Bool {
        opaqueBuckets.contains(ObjectIdentifier(bucket.version)) || bucket.hasOpaqueTimelineTotals
    }

    package func changes(in directory: String) throws -> TimelineDirectoryChange {
        try analysisSnapshot(directory: directory).summary
    }

    package func distribution(directory: String, sizes: [String: Int64], indexIssues: Set<String>) throws -> HistoricalDirectoryPage {
        var net: Int64 = 0
        var children = [String: Int64]()
        var directories = Set(sizes.keys.filter { $0 != directory })
        var hiddenChildren = false
        var ancestorMissing = false
        var folded = Set<String>()
        var uncertain = Set<String>()
        var uncertainParent = false
        var opaque = false

        for bucket in buckets {
            try Task.checkCancellation()
            opaque = opaque || isOpaque(bucket)
            ancestorMissing = ancestorMissing || bucket.hasFoldedTimelineAncestor(of: directory, root: root)
            let reading = bucket.reading(directory)
            let replayBridged = bridgedReplayBuckets.contains(ObjectIdentifier(bucket.version))
            net += reading.amount ?? 0
            hiddenChildren = hiddenChildren || reading.folded
            uncertainParent = uncertainParent || Self.uncertainTiming(reading, replayBridged: replayBridged)
            let directFolds = bucket.directTimelineFolds(at: directory)
            folded.formUnion(directFolds)
            directories.formUnion(directFolds)
            for child in reading.children {
                children[child.path, default: 0] += child.amount
                if child.directory {
                    directories.insert(child.path)
                    let detail = bucket.reading(child.path)
                    if Self.uncertainTiming(detail, replayBridged: replayBridged) { uncertain.insert(child.path) }
                }
                // A former directory and a file at the same path cannot be
                // separated unless the ledger retained their directory node.
                else if child.amount != 0 { uncertain.insert(child.path) }
            }
        }
        let coverage = unavailable.union(indexIssues)
        let interrupted = rollbackInterrupted ?? gap
        func row(_ path: String, delta: Int64, missing: Bool, uncertain: Bool) -> HistoricalDirectoryPage.Row {
            let inaccessible = coverage.contains { PathRules.contains(path, under: $0) || PathRules.contains($0, under: path) }
            let unknown = from == nil || interrupted || inaccessible || uncertain || opaque
            let (estimate, overflow) = (sizes[path] ?? 0).subtractingReportingOverflow(delta)
            let valid = !unknown && !overflow && estimate >= 0 && sizes[path] != nil
            return .init(path: path, estimatedBytes: valid ? estimate : nil,
                         detailsMissing: missing || inaccessible || opaque || (from == nil && !interrupted))
        }
        let parent = row(directory, delta: net, missing: hiddenChildren || ancestorMissing,
                         uncertain: ancestorMissing || uncertainParent)
        let rows = directories.map { path in
            row(path, delta: children[path] ?? 0, missing: ancestorMissing || hiddenChildren || folded.contains(path),
                uncertain: ancestorMissing || hiddenChildren || uncertain.contains(path))
        }.sorted {
            if $0.estimatedBytes != $1.estimatedBytes { return ($0.estimatedBytes ?? -1) > ($1.estimatedBytes ?? -1) }
            let order = $0.path.localizedStandardCompare($1.path)
            return order == .orderedSame ? $0.path < $1.path : order == .orderedAscending
        }
        return .init(at: start, directory: parent, children: rows,
                     coverageSummarized: coverageSummarized ? true : nil,
                     estimateInterrupted: interrupted ? true : nil)
    }

    private static func uncertainTiming(_ reading: ActivityBucket.Reading, replayBridged: Bool) -> Bool {
        reading.sources.contains { source, bytes in
            guard bytes != 0, !(replayBridged && source == ActivitySource.replay.rawValue) else { return false }
            return ActivityBucket.isCorrection(source) || source == ActivitySource.restricted.rawValue
        }
    }
}
