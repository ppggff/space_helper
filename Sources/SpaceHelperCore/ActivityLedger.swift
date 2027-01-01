import Foundation

/// One index transaction. The file budget never applies to directory
/// postings. In particular, an already folded posting cannot move up again.
struct ActivityBatch {
    private(set) var changes: [String: Int64] = [:]
    private(set) var possiblyShared: [String: Int64] = [:]
    private(set) var duplicate: [String: Int64] = [:]
    private(set) var owners: Set<String> = []
    private var fileCount = 0
    static let fileBudget = 8_192

    mutating func add(_ path: String, bytes: Int64, directory: Bool = false, possiblyShared shared: Int64 = 0, duplicate copies: Int64 = 0) {
        guard bytes != 0 || copies != 0 else { return }
        if directory {
            owners.insert(path)
        } else if changes[path] == nil {
            if fileCount >= Self.fileBudget, let parent = PathRules.parentOfNormalizedPath(path) {
                owners.insert(parent)
                changes[parent, default: 0] += bytes
                if shared != 0 { possiblyShared[parent, default: 0] += shared }
                if copies != 0 { duplicate[parent, default: 0] += copies }
                return
            }
            fileCount += 1
        }
        changes[path, default: 0] += bytes
        if shared != 0 { possiblyShared[path, default: 0] += shared }
        if copies != 0 { duplicate[path, default: 0] += copies }
    }
}

/// Inclusive balances, derived once from the two sides of a committed
/// operation. A directory is authoritative even when its net happens to be
/// zero. File names are optional drill-down detail.
struct ActivityPosting {
    /// The change in the space used on disk.
    var totals: [String: Int64] = [:]
    var possiblyShared: [String: Int64] = [:]
    /// What the sizes of the paths changed by beyond that, because blocks
    /// that several paths share are part of the size of each.
    var duplicate: [String: Int64] = [:]
    var directories: Set<String> = []
    var folded: Set<String> = []

    init(_ changes: [String: Int64], root: String, owners: Set<String>, possiblyShared: [String: Int64] = [:],
         duplicate: [String: Int64] = [:]) {
        folded = owners
        directories = owners
        if !possiblyShared.isEmpty {
            self.possiblyShared = ActivityPosting(possiblyShared, root: root, owners: owners).totals
        }
        // A wide calibration can change thousands of siblings. Walk their
        // common ancestry once, retaining even a cancelled directory balance.
        let group = changes.count >= 256
        var parents: [String: Int64] = [:]
        for (path, bytes) in changes where bytes != 0 && PathRules.contains(path, under: root) {
            totals[path, default: 0] += bytes
            if group, path != root, let parent = PathRules.parentOfNormalizedPath(path) {
                parents[parent, default: 0] += bytes
            } else {
                addAncestors(of: path, bytes: bytes, root: root)
            }
        }
        for (parent, bytes) in parents {
            directories.insert(parent)
            totals[parent, default: 0] += bytes
            addAncestors(of: parent, bytes: bytes, root: root)
        }
        guard !duplicate.isEmpty else { return }
        let copies = ActivityPosting(duplicate, root: root, owners: owners)
        self.duplicate = copies.totals.filter { $0.value != 0 }
        directories.formUnion(copies.directories)
        for (path, bytes) in self.duplicate { totals[path, default: 0] -= bytes }
    }

    private mutating func addAncestors(of path: String, bytes: Int64, root: String) {
        var current = path
        while current != root, let parent = PathRules.parentOfNormalizedPath(current) {
            directories.insert(parent)
            totals[parent, default: 0] += bytes
            current = parent
        }
    }
}

/// Direct directory deltas which the history has and the index does not. The
/// index still has to go through them again.
struct ActivityOverlap {
    var direct: [String: Int64] = [:]
    var duplicate: [String: Int64] = [:]

    var isEmpty: Bool { direct.isEmpty && duplicate.isEmpty }

    mutating func take(_ owner: String) -> (bytes: Int64, duplicate: Int64)? {
        let bytes = direct.removeValue(forKey: owner), copies = duplicate.removeValue(forKey: owner)
        return bytes == nil && copies == nil ? nil : (bytes ?? 0, copies ?? 0)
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
    /// The part of `direct` that did not change the space used on disk.
    var duplicate: [String: Int64] = [:]
    var checkpointID: UUID?

    var overlap: ActivityOverlap { ActivityOverlap(direct: direct, duplicate: duplicate) }

    private enum CodingKeys: String, CodingKey {
        case savedAt, fallbackDate, eventID, records, allocated, direct, duplicate, segment, checkpointID
    }

    /// Changes accumulate for as long as the index keeps its base, and every
    /// history checkpoint repeats them. Beyond this many, store them packed.
    static let inlineLimit = 64

    init(savedAt: Date? = nil, fallbackDate: Date? = nil, eventID: UInt64, records: Int, allocated: Int64,
         direct: [String: Int64] = [:], duplicate: [String: Int64] = [:], checkpointID: UUID? = nil) {
        self.savedAt = savedAt
        self.fallbackDate = fallbackDate
        self.eventID = eventID
        self.records = records
        self.allocated = allocated
        self.direct = direct
        self.duplicate = duplicate
        self.checkpointID = checkpointID
    }

    init(from decoder: Decoder) throws {
        let data = try decoder.container(keyedBy: CodingKeys.self)
        savedAt = try data.decodeIfPresent(Date.self, forKey: .savedAt)
        fallbackDate = try data.decodeIfPresent(Date.self, forKey: .fallbackDate)
        eventID = try data.decode(UInt64.self, forKey: .eventID)
        records = try data.decode(Int.self, forKey: .records)
        allocated = try data.decode(Int64.self, forKey: .allocated)
        checkpointID = try data.decodeIfPresent(UUID.self, forKey: .checkpointID)
        if let id = try data.decodeIfPresent(String.self, forKey: .segment) {
            guard let parts = decoder.userInfo[.activityParts] as? HistoryParts else {
                throw HistoryFormatError.invalidManifest
            }
            let bucket = try parts.load(id).tree().expand()
            direct = bucket.paths
            duplicate = bucket.sources[ActivityBucket.duplicateAllocationKey] ?? [:]
        } else {
            direct = try data.decode([String: Int64].self, forKey: .direct)
            duplicate = try data.decodeIfPresent([String: Int64].self, forKey: .duplicate) ?? [:]
        }
    }

    func encode(to encoder: Encoder) throws {
        var data = encoder.container(keyedBy: CodingKeys.self)
        try data.encodeIfPresent(savedAt, forKey: .savedAt)
        try data.encodeIfPresent(fallbackDate, forKey: .fallbackDate)
        try data.encode(eventID, forKey: .eventID)
        try data.encode(records, forKey: .records)
        try data.encode(allocated, forKey: .allocated)
        try data.encodeIfPresent(checkpointID, forKey: .checkpointID)
        // An older version may have written its placeholder back. It cannot be
        // packed, and failing here would also block every index checkpoint.
        let sources = duplicate.isEmpty ? [:] : [ActivityBucket.duplicateAllocationKey: duplicate]
        guard direct.count + duplicate.count > Self.inlineLimit, let parts = encoder.userInfo[.activityParts] as? HistoryParts,
              let segment = try? ActivitySegment(bucket: ActivityBucket(paths: direct, owners: [], folded: [], sources: sources)) else {
            if !duplicate.isEmpty { try data.encode(duplicate, forKey: .duplicate) }
            return try data.encode(direct, forKey: .direct)
        }
        try data.encode(parts.save(segment), forKey: .segment)
        // Older versions require the key and do not know the segment. This
        // amount never matches, so they reject the anchor.
        try data.encode(["": Int64.min], forKey: .direct)
    }

    mutating func add(_ changes: [String: Int64], duplicate copies: [String: Int64], owners: Set<String>, root: String) {
        func add(_ changes: [String: Int64], to amounts: inout [String: Int64]) {
            for (path, bytes) in changes where bytes != 0 {
                let owner = path == root || owners.contains(path) ? path : PathRules.parentOfNormalizedPath(path) ?? root
                amounts[owner, default: 0] += bytes
                if amounts[owner] == 0 { amounts.removeValue(forKey: owner) }
            }
        }
        add(changes, to: &direct)
        add(copies, to: &duplicate)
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
