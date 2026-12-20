import Foundation

/// One index transaction. The file budget never applies to directory
/// postings. In particular, an already folded posting cannot move up again.
struct ActivityBatch {
    private(set) var changes: [String: Int64] = [:]
    private(set) var possiblyShared: [String: Int64] = [:]
    private(set) var owners: Set<String> = []
    private var fileCount = 0
    static let fileBudget = 8_192

    mutating func add(_ path: String, bytes: Int64, directory: Bool = false, possiblyShared shared: Int64 = 0) {
        guard bytes != 0 else { return }
        if directory {
            owners.insert(path)
        } else if changes[path] == nil {
            if fileCount >= Self.fileBudget, let parent = PathRules.parentOfNormalizedPath(path) {
                owners.insert(parent)
                changes[parent, default: 0] += bytes
                if shared != 0 { possiblyShared[parent, default: 0] += shared }
                return
            }
            fileCount += 1
        }
        changes[path, default: 0] += bytes
        if shared != 0 { possiblyShared[path, default: 0] += shared }
    }
}

/// Inclusive balances, derived once from the two sides of a committed
/// operation. A directory is authoritative even when its net happens to be
/// zero. File names are optional drill-down detail.
struct ActivityPosting {
    var totals: [String: Int64] = [:]
    var possiblyShared: [String: Int64] = [:]
    var directories: Set<String> = []
    var folded: Set<String> = []

    init(_ changes: [String: Int64], root: String, owners: Set<String>, possiblyShared: [String: Int64] = [:]) {
        folded = owners
        directories = owners
        if !possiblyShared.isEmpty {
            self.possiblyShared = ActivityPosting(possiblyShared, root: root, owners: owners).totals
        }
        for (path, bytes) in changes where bytes != 0 && PathRules.contains(path, under: root) {
            var current = path
            totals[path, default: 0] += bytes
            while current != root, let parent = PathRules.parentOfNormalizedPath(current) {
                directories.insert(parent)
                totals[parent, default: 0] += bytes
                current = parent
            }
        }
    }
}

/// The index and activity sidecar are written on different schedules. Keep
/// only direct directory deltas since the index freeze, never file names.
/// The previous anchor is retained during the next asynchronous write.
struct ActivityAnchor: Codable, Sendable {
    var savedAt: Date?
    var fallbackDate: Date?
    var eventID: UInt64
    var records: Int
    var allocated: Int64
    var direct: [String: Int64] = [:]
    var checkpointID: UUID?

    mutating func add(_ changes: [String: Int64], owners: Set<String>, root: String) {
        for (path, bytes) in changes where bytes != 0 {
            let owner = path == root || owners.contains(path) ? path : PathRules.parentOfNormalizedPath(path) ?? root
            direct[owner, default: 0] += bytes
            if direct[owner] == 0 { direct.removeValue(forKey: owner) }
        }
    }

    func matches(savedAt: Date?, checkpointID: UUID? = nil, eventID: UInt64, records: Int, allocated: Int64, archive: ActivityArchive) -> Bool {
        // A rejected delta reopens the validated base and sets only its
        // resume cursor to zero. Match that base by its own timestamp and
        // totals, without ever treating zero as a usable stream cursor.
        let sameCheckpoint = if let ownID = self.checkpointID { checkpointID == ownID }
            else { self.savedAt == savedAt || (savedAt != nil && fallbackDate == savedAt) }
        guard sameCheckpoint, self.eventID == eventID || (eventID == 0 && savedAt != nil),
              self.records == records, self.allocated == allocated else { return false }
        var total = allocated
        for (path, delta) in direct {
            guard PathRules.contains(path, under: archive.root), delta != Int64.min else { return false }
            let sum = total.addingReportingOverflow(delta)
            guard !sum.overflow else { return false }
            total = sum.partialValue
        }
        // A second interruption during replay can leave credit pending
        // against the current index as well as against an older freeze.
        if let pending = archive.pendingOverlap {
            for delta in pending.values {
                let difference = total.subtractingReportingOverflow(delta)
                guard !difference.overflow else { return false }
                total = difference.partialValue
            }
        }
        return total == archive.allocated
    }
}
