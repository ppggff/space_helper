import CSpaceHelper
import Darwin
import Foundation
import os

private struct RecordFields {
    let nameBytes: UnsafeBufferPointer<UInt8>
    let identity: FileIdentity
    let physicalDeviceID: UInt64
    let kind: ItemKind
    let logicalSize: UInt64
    let allocatedSize: UInt64
    let dataAllocatedSize: UInt64
    let linkCount: UInt32
    let cloneID: UInt64?
    let cloneReferenceCount: UInt32
    let flags: UInt32
    let extendedFlags: UInt64
    let modificationSeconds: Int64
    let modificationNanoseconds: Int64

    init(_ record: FileMetadata, nameBytes: UnsafeBufferPointer<UInt8>) {
        self.nameBytes = nameBytes
        identity = record.identity
        physicalDeviceID = record.physicalDeviceID
        kind = record.kind
        logicalSize = record.logicalSize
        allocatedSize = record.allocatedSize
        dataAllocatedSize = record.dataAllocatedSize
        linkCount = record.linkCount
        cloneID = record.cloneID
        cloneReferenceCount = record.cloneReferenceCount
        flags = record.flags
        extendedFlags = record.extendedFlags
        modificationSeconds = record.modificationSeconds
        modificationNanoseconds = record.modificationNanoseconds
    }

    init(_ record: SHRecord, nameBytes: UnsafeBufferPointer<UInt8>) {
        self.nameBytes = nameBytes
        identity = FileIdentity(deviceID: record.deviceID, fileID: record.fileID)
        physicalDeviceID = record.physicalDeviceID
        kind = ItemKind(objectType: record.objectType)
        logicalSize = kind == .directory ? 0 : record.logicalSize
        allocatedSize = kind == .directory ? 0 : record.allocatedSize
        dataAllocatedSize = kind == .directory ? 0 : record.dataAllocatedSize
        linkCount = max(record.linkCount, 1)
        cloneID = record.cloneID == 0 ? nil : record.cloneID
        cloneReferenceCount = record.cloneReferenceCount
        flags = record.flags
        extendedFlags = record.extendedFlags
        modificationSeconds = record.modificationSeconds
        modificationNanoseconds = record.modificationNanoseconds
    }
}

private struct AppendedColumns {
    var names = ColumnBuffer<UInt8>()
    var nameOffsets = ColumnBuffer<UInt32>()
    var nameLengths = NarrowIntegerColumn<UInt32, UInt8>()
    var parents = ColumnBuffer<Int32>()
    var devices = DeviceColumn()
    var inodes = RelativeColumn<UInt64>()
    var kinds = ColumnBuffer<UInt8>()
    var logicalSizes = ColumnBuffer<UInt64>()
    var allocations = RelativeColumn<UInt64>()
    var linkCounts = NarrowIntegerColumn<UInt32, UInt8>()
    var cloneReferenceCounts = NarrowIntegerColumn<UInt32, UInt8>()
    var flags = ColumnBuffer<UInt32>()
    var extendedFlags = NarrowIntegerColumn<UInt64, UInt8>()
    var modificationSeconds = NarrowIntegerColumn<Int64, UInt32>()
    var modificationNanoseconds = NarrowIntegerColumn<Int64, UInt32>()
    var totalIndices = DirectoryRanks()
    var kindsChanged = false
    var logicalTotals = ColumnBuffer<Int64>()
    var allocatedTotals = ColumnBuffer<Int64>()
    var fileCounts = ColumnBuffer<Int64>()
    var directoryCounts = ColumnBuffer<Int64>()
    var uniqueAllocatedTotals = ColumnBuffer<Int64>()
    var freeableTotals = ColumnBuffer<Int64>()
    var deleted = ColumnBuffer<UInt8>()

    var count: Int { parents.count }

    mutating func reserveCapacity(_ count: Int, nameBytes: Int? = nil) {
        names.reserveCapacity(nameBytes ?? count * 16)
        nameOffsets.reserveCapacity(count)
        nameLengths.reserveCapacity(count)
        parents.reserveCapacity(count)
        devices.reserveCapacity(count)
        inodes.reserveCapacity(count)
        kinds.reserveCapacity(count)
        logicalSizes.reserveCapacity(count)
        allocations.reserveCapacity(count)
        linkCounts.reserveCapacity(count)
        cloneReferenceCounts.reserveCapacity(count)
        flags.reserveCapacity(count)
        extendedFlags.reserveCapacity(count)
        modificationSeconds.reserveCapacity(count)
        modificationNanoseconds.reserveCapacity(count)
        totalIndices.reserveCapacity(count)
        deleted.reserveCapacity(count)
    }

    mutating func reserveDirectoryTotals(_ count: Int) {
        logicalTotals.reserveCapacity(count)
        allocatedTotals.reserveCapacity(count)
        fileCounts.reserveCapacity(count)
        directoryCounts.reserveCapacity(count)
        uniqueAllocatedTotals.reserveCapacity(count)
        freeableTotals.reserveCapacity(count)
    }

    mutating func removeAll() {
        self = AppendedColumns()
    }

    mutating func rollUpDirectoryTotals() {
        // The scanner inserts each directory before its children. The direct
        // parent totals already include one count for each child directory.
        let ranks = totalIndices
        ranks.forEachDirectoryReversed { row, child in
            let parentRow = Int(parents[row])
            guard parentRow >= 0 else { return }
            let parent = Int(ranks[parentRow])
            logicalTotals[parent] += logicalTotals[child]
            allocatedTotals[parent] += allocatedTotals[child]
            fileCounts[parent] += fileCounts[child]
            directoryCounts[parent] += directoryCounts[child] - 1
            uniqueAllocatedTotals[parent] += uniqueAllocatedTotals[child]
            freeableTotals[parent] += freeableTotals[child]
        }
    }
}

public final class IndexStore {
    public let rootPath: String
    private var allocationProbeRows: Set<UInt32> = []
    private var allocationProbeBaseCursor = 0
    var activity: SpaceActivity? {
        didSet { if activity == nil { sharedAllocation = nil } }
    }
    // Only changes to the history need it. It is built from the rows before
    // the first change and then follows every later one.
    private var sharedAllocation: SharedAllocation?

    // The writer revision drives persistence. A better estimate invalidates
    // presentation caches without manufacturing a change or a checkpoint.
    private var projectionRevision: UInt64 = 0
    package var presentationRevision: UInt64 { revision &+ projectionRevision }
    private(set) var cloneReferences: CloneReferences?
    private var frozenProjection: CloneProjection?
    private var projection: CloneProjection? { cloneReferences?.projection ?? frozenProjection }
    private weak var referenceChanges: SaveChanges?
    private var replayingReferences = false
    var requestReferenceWork: (() -> Void)?

    func invalidateCloneRows() {
        projectionRevision &+= 1
        activeSearch?.renderedRevision = nil
        directoryPage = nil
        structuredSearch = nil
        activityResults.removeAll()
        activitySizes.removeAll()
        activityRows.removeAll()
    }

    private func resetCloneRows() {
        referenceChanges?.valid = false
        referenceChanges = nil
        frozenProjection = nil
        if cloneReferences != nil {
            cloneReferences = nil
            invalidateCloneRows()
        }
    }

    func observeUnchangedReferences(_ item: FileMetadata) {
        guard item.kind == .file, let references = cloneReferences else { return }
        references.observe(item, in: self)
        finishCloneChanges()
    }

    private func finishCloneChanges() {
        guard !replayingReferences, activityBatch == nil, let references = cloneReferences else { return }
        references.flush(in: self)
        if references.needsSamples { requestReferenceWork?() }
    }

    // Build on a private index. Keep a separate journal from checkpoint and
    // calibration so any of the three can finish first.
    func beginCloneBuild() -> (IndexStore, SaveChanges) {
        let changes = SaveChanges(limit: Self.checkpointWorkLimit(records: recordCount))
        referenceChanges = changes
        return (copyForSnapshot(), changes)
    }

    func buildCloneReferences(cancellation: ScanCancellation = ScanCancellation(),
                              lookup: @escaping CloneReferences.Lookup) -> Bool {
        let references = CloneReferences()
        guard references.build(in: self, cancellation: cancellation, lookup: lookup) else { return false }
        cloneReferences = references
        return true
    }

    /// An offline disk must not be sampled through its former mount path.
    /// Resolve conflicts from the saved evidence and drop the membership lists.
    package func prepareStoredAllocationEstimates() throws {
        let references = CloneReferences()
        let ticket = ScanCancellation()
        guard references.build(in: self, cancellation: ticket, lookup: nil) else { throw CancellationError() }
        frozenProjection = references.projection
    }

    func installCloneBuild(from prepared: IndexStore, changes: SaveChanges, queue: IndexQueue? = nil) -> Bool {
        guard referenceChanges === changes, changes.valid, let references = prepared.cloneReferences else { return false }
        referenceChanges = nil
        // Replaying into the private copy also reproduces the live row IDs.
        // Publication is atomic, including moves and whole subtree removals.
        if changes.count > 0 {
            let replay = {
                // Keep the mutation order, but reweight each family only once.
                // This copy is still private and has no active history batch.
                prepared.replayingReferences = true
                let failure = prepared.replayFailure(changes.mutations)
                prepared.replayingReferences = false
                if failure == nil { prepared.finishCloneChanges() }
                return failure
            }
            let failure = queue.map { $0.readable(replay) } ?? replay()
            guard failure == nil else { return false }
        }
        guard prepared.count == count, prepared.recordCount == recordCount else { return false }
        cloneReferences = references
        frozenProjection = nil
        if !references.projection.estimates.isEmpty { invalidateCloneRows() }
        if references.needsSamples { requestReferenceWork?() }
        return true
    }

    private func currentMetadata(_ id: UInt32, path: String? = nil) -> FileMetadata {
        let raw = metadata(id, path: path)
        return projection?.file(raw, row: id) ?? raw
    }

    private func currentTotals(_ id: UInt32, raw: DirectoryTotals? = nil) -> DirectoryTotals {
        let stored = raw ?? totals(of: id)
        return projection?.totals(stored, row: id) ?? stored
    }

    private var activityBatch: ActivityBatch?
    private var activitySource = ActivitySource.live
    private var activityLimitedBatch = false
    private var restoredAccess = Set<String>()

    func beginActivityBatch(source: ActivitySource) -> Bool {
        guard activity != nil, activityBatch == nil else { return false }
        activityBatch = ActivityBatch()
        activitySource = source
        activityLimitedBatch = false
        return true
    }

    func finishActivityBatch(_ owner: Bool, timing: EventTailTiming? = nil) {
        guard owner, let batch = activityBatch else { return }
        activityBatch = nil
        finishCloneChanges()
        timing?.clonesFinished = DispatchTime.now().uptimeNanoseconds
        var changes = batch.changes
        var owners = batch.owners
        var possiblyShared = batch.possiblyShared
        var duplicate = batch.duplicate
        defer { restoredAccess.removeAll() }
        guard let activity else { return }
        for path in restoredAccess where !accessDenied(at: path) {
            guard let item = record(at: path), item.kind == .directory,
                  let allocated = totals(at: path)?.allocatedSize,
                  let adjustment = activity.handoffAdjustment(path: path, inode: item.identity.fileID,
                      allocated: allocated, complete: uncoveredPaths(under: path).isEmpty) else { continue }
            // A supplement never attributed bytes to individual children.
            // Collapse newly discovered rows so the chart cannot show phantom
            // child growth balanced by an artificial negative parent entry.
            let key = path
            for child in changes.keys where child != path && PathRules.contains(child, under: path) {
                let delta = changes.removeValue(forKey: child) ?? 0
                changes[key, default: 0] += delta
                owners.remove(child)
            }
            // The amount previously supplied by the privileged service
            // did not carry block-sharing metadata.
            if !possiblyShared.isEmpty { possiblyShared = possiblyShared.filter { !PathRules.contains($0.key, under: key) } }
            if !duplicate.isEmpty { duplicate = duplicate.filter { !PathRules.contains($0.key, under: key) } }
            owners.insert(key)
            changes[key, default: 0] -= adjustment
        }
        activity.record(changes, source: activitySource, limited: activityLimitedBatch || !owners.isEmpty,
                        owners: owners, possiblyShared: possiblyShared, duplicate: duplicate, timing: timing)
    }

    /// `disk` is the part of `bytes` that changed the space used on disk.
    // Rules change the baseline, not the physical files. Keep the ordinary
    // mutation and clone bookkeeping but suppress postings for these removals.
    private var applyingExclusions = false
    func applyExclusions(_ paths: Set<String>) {
        applyingExclusions = true
        defer { applyingExclusions = false }
        for path in paths { remove(at: path) }
    }

    private func noteActivity(_ path: String, _ bytes: Int64, disk: Int64? = nil, subtree: Bool = false, possiblyShared: Int64 = 0) {
        let duplicate = bytes - (disk ?? bytes)
        guard !applyingExclusions, bytes != 0 || duplicate != 0, let activity else { return }
        guard activityBatch != nil else {
            activity.record([path: bytes], source: .live, limited: subtree, owners: subtree ? [path] : [],
                            possiblyShared: possiblyShared == 0 ? [:] : [path: possiblyShared],
                            duplicate: duplicate == 0 ? [:] : [path: duplicate])
            return
        }
        activityBatch!.add(path, bytes: bytes, directory: subtree, possiblyShared: possiblyShared, duplicate: duplicate)
    }

    /// Fallback for stores without a restored checkpoint, including private
    /// replays. A cancelled task must still account for every committed write.
    func prepareSharedAllocation() {
        guard activity != nil, sharedAllocation == nil else { return }
        sharedAllocation = makeSharedAllocation()
    }

    @discardableResult
    func installSharedAllocation(_ prepared: SharedAllocationPreparation) -> Bool {
        guard activity != nil, sharedAllocation == nil, prepared.source === self, prepared.revision == revision,
              prepared.cursor == lastEventID, prepared.base == base.map(ObjectIdentifier.init),
              let result = prepared.take() else { return false }
        sharedAllocation = result
        return true
    }

    func makeSharedAllocation(cancellation: ScanCancellation? = nil) -> SharedAllocation? {
        var shared = SharedAllocation()
        // Hard links can disagree on their size, because only the one that was
        // written is read again.
        var newest: [SharedAllocation.Key: (Int64, Int64)] = [:]
        let seconds = snapshotColumnValues(.modificationSeconds, as: Int64.self)
        let nanos = snapshotColumnValues(.modificationNanoseconds, as: Int64.self)
        let bytes = snapshotColumnValues(.allocatedSizes, as: UInt64.self)
        func load(_ member: SharedAllocation.Member, row: UInt32) {
            let modified = (seconds(row), nanos(row))
            let isNewest = newest[member.key].map { modified > $0 } ?? true
            if isNewest { newest[member.key] = modified }
            shared.load(member, isNewest: isNewest)
        }
        guard forEachSharingFile(cancellation: cancellation, { row, identity, clone, links, clones in
            if let member = SharedAllocation.Member(kind: .file, device: identity.deviceID, inode: identity.fileID,
                    clone: clone, links: links, clones: clones, allocated: bytes(row)) {
                load(member, row: row)
            }
        }) else { return nil }
        if shared.count == 0 { return shared }
        // Visit the originals in row order. Finding each by its inode would
        // unpack another part of the index every time.
        guard forEachLiveIdentity(cancellation: cancellation, { row, identity in
            let key = SharedAllocation.Key(device: identity.deviceID, id: identity.fileID)
            guard shared.contains(key), let member = sharedMember(of: row), member.key == key, !member.shares else { return }
            load(member, row: row)
        }) else { return nil }
        return shared
    }

    /// Sharing history and the clone projection have the same candidates.
    /// Visit in row order, including replacements that started or stopped
    /// sharing since the mapped base was written.
    func forEachSharingFile(cancellation: ScanCancellation?,
                            _ visit: (UInt32, FileIdentity, UInt64, UInt32, UInt32) -> Void) -> Bool {
        func check(_ row: UInt32, _ identity: FileIdentity, _ clone: UInt64, _ links: UInt32, _ clones: UInt32) {
            if links > 1 || clones > 1 || (clone != 0 && clone != identity.fileID) {
                visit(row, identity, clone, links, clones)
            }
        }
        if let base {
            let complete = base.withIdentities { identityAt in
                base.forEachSharingBlock { range, fields in
                    if cancelled(cancellation) { return false }
                    for i in range {
                        let row = UInt32(i)
                        if let file = overrides[row] {
                            if file.kind == .file, isLive(row) {
                                check(row, file.identity, file.cloneID ?? 0, file.linkCount, file.cloneReferenceCount)
                            }
                            continue
                        }
                        let (links, clones, mask) = fields(i)
                        guard links > 1 || clones > 1 || mask != 0, isLive(row),
                              base.value(.kinds, row, as: UInt8.self) == ItemKind.file.rawValue else { continue }
                        let identity = identityAt(i)
                        check(row, identity, mask ^ identity.fileID, links, clones)
                    }
                    return true
                }
            }
            if !complete { return false }
        }
        for row in UInt32(baseCount)..<UInt32(count) {
            if row & 4095 == 0, cancelled(cancellation) { return false }
            guard isLive(row), value(.kinds, row, as: UInt8.self) == ItemKind.file.rawValue else { continue }
            check(row, identity(at: row), value(.cloneIDs, row, as: UInt64.self),
                  value(.linkCounts, row, as: UInt32.self), value(.cloneReferenceCounts, row, as: UInt32.self))
        }
        return !cancelled(cancellation)
    }

    func forEachLiveIdentity(cancellation: ScanCancellation?, _ visit: (UInt32, FileIdentity) -> Void) -> Bool {
        if let base {
            let complete = base.withIdentities { identityAt in
                for i in 0..<base.recordCount {
                    if i & 4095 == 0, cancelled(cancellation) { return false }
                    let row = UInt32(i)
                    if isLive(row) { visit(row, overrides[row]?.identity ?? identityAt(i)) }
                }
                return true
            }
            if !complete { return false }
        }
        for row in UInt32(baseCount)..<UInt32(count) {
            if row & 4095 == 0, cancelled(cancellation) { return false }
            if isLive(row) { visit(row, identity(at: row)) }
        }
        return !cancelled(cancellation)
    }

    private func cancelled(_ cancellation: ScanCancellation?) -> Bool {
        guard let cancellation else { return false }
        return cancellation.isCancelled || Task.isCancelled
    }

    func sharedMember(of row: UInt32) -> SharedAllocation.Member? {
        guard value(.kinds, row, as: UInt8.self) == ItemKind.file.rawValue else { return nil }
        let identity = identity(at: row)
        return SharedAllocation.Member(kind: .file, device: identity.deviceID, inode: identity.fileID,
            clone: value(.cloneIDs, row, as: UInt64.self), links: value(.linkCounts, row, as: UInt32.self),
            clones: value(.cloneReferenceCounts, row, as: UInt32.self), allocated: value(.allocatedSizes, row, as: UInt64.self))
    }

    /// The first file of a group of clones has the group's ID as its inode.
    private func originalMember(_ key: SharedAllocation.Key, moving: UInt32? = nil) -> SharedAllocation.Member? {
        guard let row = identityID(for: FileIdentity(deviceID: key.device, fileID: key.id)), isLive(row), row != moving,
              let member = sharedMember(of: row), member.key == key else { return nil }
        return member
    }

    private func diskChange(from old: FileMetadata?, to new: FileMetadata?) -> Int64? {
        sharedAllocation?.update(old.flatMap { .init($0) }, to: new.flatMap { .init($0) }, original: { originalMember($0) })
    }

    private func possiblySharedAllocation(_ file: FileMetadata) -> Int64 {
        guard file.kind == .file else { return 0 }
        guard file.mayShareAllocation || SharedAllocation.Member(file).map({ sharedAllocation?.contains($0.key) == true }) == true
        else { return 0 }
        return Int64(clamping: file.allocatedSize)
    }

    typealias CloneReader = (UInt32, UInt64) -> UInt64

    private func subtreeCloneReader(count: Int) -> CloneReader? {
        guard count >= 4096, let base else { return nil }
        let read = base.subtreeCloneReader()
        return { row, inode in
            if row < base.recordCount, self.overrides[row] == nil { return read(row, inode) }
            return self.value(.cloneIDs, row, as: UInt64.self)
        }
    }

    /// The effect of removing the files, and of adding them again elsewhere.
    private func diskChanges(of rows: [UInt32], moved: Bool) -> [UInt32: (freed: Int64, added: Int64, shared: Int64)] {
        var changes: [UInt32: (freed: Int64, added: Int64, shared: Int64)] = [:]
        var members: [(UInt32, SharedAllocation.Member)] = []
        // Most files are private. For a large branch read only the flags
        // and (when groups exist) the group key until a row needs accounting.
        // Keep the original traversal order: the last link owns the release.
        let flags = rows.count > 256 ? snapshotColumnValues(.extendedFlags, as: UInt64.self) : nil
        let hasGroups = (sharedAllocation?.count ?? 0) > 0
        let clones = hasGroups ? subtreeCloneReader(count: rows.count) : nil
        for row in rows {
            if let flags {
                guard value(.kinds, row, as: UInt8.self) == ItemKind.file.rawValue else { continue }
                if flags(row) & FileMetadata.sharedBlockFlags == 0 {
                    guard hasGroups else { continue }
                    let identity = identity(at: row)
                    let clone = clones?(row, identity.fileID) ?? value(.cloneIDs, row, as: UInt64.self)
                    let key = SharedAllocation.Key(device: identity.deviceID, id: clone == 0 ? identity.fileID : clone)
                    guard sharedAllocation?.contains(key) == true else { continue }
                }
            }
            guard var member = sharedMember(of: row) else { continue }
            if let bytes = sharedAllocation?.bytes(of: member.key) {
                member.bytes = bytes
                member.shares = true
            } else if value(.extendedFlags, row, as: UInt64.self) & FileMetadata.sharedBlockFlags == 0 {
                continue
            }
            let size = Int64(clamping: value(.allocatedSizes, row, as: UInt64.self))
            changes[row] = (sharedAllocation?.remove(member) ?? member.bytes, 0, size)
            if moved { members.append((row, member)) }
        }
        guard moved else { return changes }
        for (row, member) in members {
            changes[row]!.added = sharedAllocation?.add(member, original: { _ in nil }) ?? member.bytes
        }
        return changes
    }

    /// Preserve small branches down to the files, including paths that no longer exist.
    /// For a large rename retain direct directory balances instead of file names.
    private func noteBranch(_ id: UInt32, at path: String, movedTo: String? = nil, removing: [UInt32]? = nil) {
        guard activity != nil else { return }
        let owner = beginActivityBatch(source: .live)
        defer { finishActivityBatch(owner) }
        var queue = [(id, "")]
        var cursor = 0
        let knownLarge = (removing?.count ?? 0) > 256
        while !knownLarge && cursor < queue.count && queue.count <= 256 {
            let (node, suffix) = queue[cursor]
            var child = firstChild(of: node)
            while child >= 0 && queue.count <= 256 {
                let row = UInt32(child)
                queue.append((row, suffix + "/" + name(of: row)))
                child = nextSiblings[Int(row)]
            }
            cursor += 1
        }
        if knownLarge || queue.count > 256 {
            // Walk directories, not full file paths. Charge the exclusive
            // amount at each owner so a later removal cancels nested growth.
            activityLimitedBatch = true
            var stack: [(UInt32, String)] = [(id, "")]
            let changes = diskChanges(of: removing ?? subtreeIDs(under: id), moved: movedTo != nil)
            while let (node, suffix) = stack.popLast() {
                var direct = totals(of: node).allocatedSize
                var shared: Int64 = 0, freed: Int64 = 0, added: Int64 = 0
                var child = firstChild(of: node)
                while child >= 0 {
                    let row = UInt32(child)
                    let kind = value(.kinds, row, as: UInt8.self)
                    if kind == ItemKind.directory.rawValue {
                        direct -= totals(of: row).allocatedSize
                        stack.append((row, suffix + "/" + name(of: row)))
                    } else if let change = changes[row] {
                        shared += change.shared
                        freed += change.freed
                        added += change.added
                    }
                    child = nextSiblings[Int(row)]
                }
                noteActivity(path + suffix, -direct, disk: shared - direct - freed, subtree: true, possiblyShared: -shared)
                if let movedTo {
                    noteActivity(movedTo + suffix, direct, disk: direct - shared + added, subtree: true, possiblyShared: shared)
                }
            }
        } else {
            let changes = diskChanges(of: queue.map(\.0), moved: movedTo != nil)
            for (node, suffix) in queue where value(.kinds, node, as: UInt8.self) == ItemKind.file.rawValue {
                let size = Int64(clamping: value(.allocatedSizes, node, as: UInt64.self))
                let change = changes[node]
                noteActivity(path + suffix, -size, disk: change.map { -$0.freed }, possiblyShared: -(change?.shared ?? 0))
                if let movedTo { noteActivity(movedTo + suffix, size, disk: change?.added, possiblyShared: change?.shared ?? 0) }
            }
        }
    }

    // Resolving scattered denied paths repeatedly evicts decoded snapshot
    // blocks. The mapped base is immutable until installStorage clears this
    // cache. Always prefer a current override, and read appended rows live.
    private var deniedRows: [String: (id: UInt32, totals: DirectoryTotals)] = [:]

    package func deniedDirectory(at path: String) -> (identity: FileIdentity, totals: DirectoryTotals)? {
        guard accessDenied(at: path) else { return nil }
        if let cached = deniedRows[path], isLive(cached.id) {
            let totals = cached.id < baseCount ? totalsOverrides[cached.id] ?? cached.totals : totals(of: cached.id)
            return (identity(at: cached.id), totals)
        }
        guard let row = id(for: path), value(.kinds, row, as: UInt8.self) == ItemKind.directory.rawValue else { return nil }
        let current = totals(of: row)
        deniedRows[path] = (row, current)
        return (identity(at: row), current)
    }

    var coverage = SnapshotCoverage() {
        didSet {
            if oldValue != coverage {
                revision &+= 1
                if oldValue.retryPaths != coverage.retryPaths {
                    deniedRows = deniedRows.filter { accessDenied(at: $0.key) }
                    if activityBatch != nil {
                        for (path, code) in oldValue.retryPaths where (code == EACCES || code == EPERM) && !accessDenied(at: path) {
                            restoredAccess.insert(path)
                        }
                    }
                    activity?.setIssues(Set(coverage.retryPaths.keys))
                }
            }
        }
    }
    package func accessDenied(at path: String) -> Bool {
        guard let code = coverage.retryPaths[path] else { return false }
        return code == EACCES || code == EPERM
    }

    public func uncoveredPaths(under directory: String) -> [String] {
        coverage.retryPaths.keys.filter {
            PathRules.contains($0, under: directory) || PathRules.contains(directory, under: $0)
        }.sorted()
    }

    /// Without the coverage problems of other folders.
    public func status(_ status: MonitoringStatus, under directory: String) -> MonitoringStatus {
        guard directory != rootPath else { return status }
        var result = status
        let paths = uncoveredPaths(under: directory)
        result.totalIssueCount = paths.count
        result.issueCounts = Dictionary(grouping: paths) { coverage.retryPaths[$0]! }.mapValues(\.count)
        result.issues = status.issues.filter { paths.contains($0.path) }
        result.hasIncompleteSubtrees = status.hasIncompleteSubtrees && !paths.isEmpty
        if let issue = status.lastScanIssue, !paths.contains(issue.path) {
            result.lastScanIssue = nil
            result.lastError = nil
        }
        return result
    }

    /// Links and special files count only for the whole index.
    public func recordCount(under directory: String) -> Int {
        guard directory != rootPath else { return recordCount }
        return totals(at: directory).map { Int($0.fileCount + $0.directoryCount) + 1 } ?? 0
    }

    public private(set) var lastEventID: UInt64
    public private(set) var lastCalibrationDate: Date?
    public private(set) var revision: UInt64 = 0

    // Row IDs stay stable within one base. Keep spare matches for deletions at
    // the end of the visible page without retaining an index of every name.
    private enum NameSearchMethod: String {
        case full, pagePrefix, completePrefix, pathOrder
        case repeatQuery = "repeat"
    }

    private struct CompleteMatches {
        let text: String
        let revision: UInt64
        let ids: [UInt32]
    }

    private struct ActiveSearch {
        let text: String
        let fuzzy: Bool
        let ids: [UInt32]
        let nextID: Int
        let upperPath: String?
        var renamed: Set<UInt32> = []
        var complete: CompleteMatches?
        var renderedRevision: UInt64?
        var renderedPage: [SearchResult] = []
    }
    private var activeSearch: ActiveSearch?
    private struct StructuredSearch {
        let text: String
        let fuzzy: Bool
        let directory: String?
        let revision: UInt64
        let page: [SearchResult]
        let changes = SaveChanges(limit: 128)
    }
    private var structuredSearch: StructuredSearch?
    // A search creates the names while the index work may be reading one.
    private let searchNamesLock = OSAllocatedUnfairLock<SnapshotSearchNames?>(uncheckedState: nil)
    private var searchNames: SnapshotSearchNames? {
        get { searchNamesLock.withLockUnchecked { $0 } }
        set { searchNamesLock.withLockUnchecked { $0 = newValue } }
    }

    private(set) var base: MappedBinaryBase?
    private var appended = AppendedColumns()
    private var deletedOverlay: Set<UInt32> = []
    private var overrides: [UInt32: FileMetadata] = [:]
    private var changedColumns: Set<BinaryColumn> = []
    private var parentOverrides: [UInt32: Int32] = [:]
    private var totalsOverrides: [UInt32: DirectoryTotals] = [:]
    private var firstChildByParent = ColumnBuffer<Int32>()
    // A kind-changing move can make an original non-directory row a parent.
    private var firstChildOfOtherRows: [UInt32: Int32] = [:]
    private var nextSiblings = SiblingLinks()
    private var identityToID = IdentityIndex()
    // nil when the live tables cannot be reused. A mapped base starts in
    // disk order, where the last row wins for each hard-linked identity.
    private var savedIdentityWinners: [FileIdentity: UInt32]?
    private var liveCount = 0
    private struct ChildLookup {
        var slot = 0
        var rows: [String: UInt32] = [:]
        var hasDuplicateNames = false

        mutating func prepend(_ id: UInt32, named name: String) {
            if rows.updateValue(id, forKey: name) != nil { hasDuplicateNames = true }
        }

        mutating func remove(_ name: String) -> Bool {
            guard rows.removeValue(forKey: name) != nil else { return false }
            // A large listing can shrink into the small-directory cache.
            // Swift dictionaries retain their old allocation on removal.
            if rows.capacity > max(256, rows.count * 4) {
                var smaller = [String: UInt32](minimumCapacity: rows.count)
                for (name, id) in rows { smaller[name] = id }
                rows = smaller
            }
            return true
        }
    }
    // Presentation reads and update preparation can look up children at the
    // same time. Everything that changes rows runs alone and needs no lock.
    private let childLookupLock = NSLock()
    private var childLookupCache: [UInt32: ChildLookup] = [:]
    // Small directories are frequent ancestors in event paths. Give them a
    // separate bounded LRU so a burst of lookups can't evict every hot parent.
    // Two directories with up to eight entries each can share the budget
    // of one larger directory. Keep the same maximum of 24,576 small rows.
    private static func smallLookupWeight(_ count: Int) -> Int {
        if count <= 8 { return 1 }
        return count <= 32 ? 2 : 0
    }
    private var smallLookupUse = LookupRecency(limit: 1_536)
    // Charge one slot per 256 names. A complete listing may temporarily use
    // more than the budget, but does not keep the full table afterwards.
    private static let largeLookupLimit = 256
    private static let namesPerSlot = 256
    private static let fullLookupRows = largeLookupLimit * namesPerSlot
    private static func largeLookupWeight(_ count: Int) -> Int {
        min(largeLookupLimit, (count + namesPerSlot - 1) / namesPerSlot)
    }
    private var childLookupUse = LookupRecency(limit: largeLookupLimit)
    private var compactChildren = CompactChildLookups()
    private var listingParent: UInt32?
    // The children that the paths of one batch name, with nil for a missing
    // child. Says nothing about the other children of the directory.
    private var namedChildren: [UInt32: [String: UInt32?]] = [:]
    // The last bounded batch only. These are exact sibling results, including
    // misses. A structural change discards the affected parent's entire group.
    private var previousChildren: [UInt32: [String: UInt32?]] = [:]
    // Only immutable base rows enter these two bounded generations. Keep
    // paths out of the cache as an ancestor can move independently.
    private var recentComparisons: [UInt32: FileMetadata] = [:]
    private var priorComparisons: [UInt32: FileMetadata] = [:]
    // Two directories can alternate during a move. Keep at most two bounded
    // sets of immutable rows, without paths, separate from direct updates.
    private var listingComparisons: [(parent: UInt32, updates: PreparedUpdates)] = []
    private var initialDirectoryIDs: [String: UInt32] = [:]
    private var publishesPartialTotals = true
    public private(set) var peakScanDirectoryPaths = 0
    var pendingScanDirectoryPaths: Int { initialDirectoryIDs.count }
    private var root: UInt32 = 0

    public init(rootPath: String, records: [FileMetadata] = [], lastEventID: UInt64 = 0) {
        self.rootPath = PathRules.normalize(rootPath)
        self.lastEventID = lastEventID
        replaceAll(records)
    }

    // With unchanged row IDs, appending rows builds the same sibling links
    // and identity winners as loading that column sequence from disk. Capture
    // only these COW tables, never the live lookup caches or change journals.
    struct SavedIndexes {
        fileprivate let heads: ColumnBuffer<Int32>
        fileprivate let siblings: SiblingLinks
        fileprivate let identities: IdentityIndex
    }

    func savedIndexes() -> SavedIndexes? {
        guard let savedIdentityWinners, liveCount == count, firstChildOfOtherRows.isEmpty else { return nil }
        let identities = identityToID.copy()
        for (identity, winner) in savedIdentityWinners {
            // A newly appended link may already have superseded this row.
            guard let current = identityID(for: identity) else { return nil }
            if current < winner { identities.set(winner, for: identity, identityAt: self.identity(at:)) }
        }
        return SavedIndexes(heads: firstChildByParent, siblings: nextSiblings, identities: identities)
    }

    convenience init(mappedBase: MappedBinaryBase) {
        self.init(mappedBase: mappedBase, background: false, indexes: nil)
    }

    convenience init(backgroundSave result: SnapshotWriteResult) {
        self.init(mappedBase: result.base, background: true, indexes: result.indexes)
    }

    private init(mappedBase: MappedBinaryBase, background: Bool, indexes: SavedIndexes?) {
        base = mappedBase
        coverage = mappedBase.coverage
        rootPath = mappedBase.rootPath
        lastEventID = mappedBase.lastEventID
        lastCalibrationDate = mappedBase.calibrationDate
        root = mappedBase.rootID
        if mappedBase.logicalByteCount >= SnapshotDelta.minimumBaseBytes {
            checkpointJournal = CheckpointJournal(limit: Self.checkpointWorkLimit(records: mappedBase.recordCount))
        }
        if let indexes, indexes.siblings.count == mappedBase.recordCount, indexes.heads.count == mappedBase.directoryCount {
            firstChildByParent = indexes.heads
            nextSiblings = indexes.siblings
            identityToID = indexes.identities.copy()
            liveCount = mappedBase.recordCount
        } else {
            rebuildDerivedIndexes(from: mappedBase, background: background)
        }
        savedIdentityWinners = [:]

    }

    // Mutations after a save freezes its input are replayed in commit order.
    // If the baseline is replaced or too much work accumulates, keep the live
    // store: the file remains a valid checkpoint of the earlier revision.
    final class SaveChanges {
        private let limit: Int
        fileprivate let coalesceUpdates: Bool
        fileprivate var comparisonScope: ComparisonScope?

        init(limit: Int = 16_384, coalesceUpdates: Bool = false) {
            self.limit = limit
            self.coalesceUpdates = coalesceUpdates
        }

        enum Mutation: Codable {
            case insert(FileMetadata), update(FileMetadata), remove(String), move(String, FileMetadata)
        }
        enum CheckpointMerge {
            case fileUpdate, directoryUpdate, barrier
        }
        fileprivate var mutations: [Mutation] = []
        fileprivate var valid = true
        var isValid: Bool { valid }
        private(set) var work = 0
        fileprivate var overflowed: Bool { work > limit }
        var count: Int { mutations.count }
        private var recentUpdates: [FileIdentity: Int] = [:]

        // Published prefixes are immutable, even if a later write touches the
        // very same file. Start a new coalescing window for the suffix.
        fileprivate func sealPrefix() {
            recentUpdates.removeAll(keepingCapacity: true)
        }

        fileprivate func append(_ mutation: Mutation, cost: Int = 1, checkpointMerge: CheckpointMerge = .barrier) {
            guard valid else { return }
            // No structural changes intervene here. Repeated updates to the
            // same directory change its metadata, not the set of children.
            if checkpointMerge == .fileUpdate || checkpointMerge == .directoryUpdate,
               case .update(let item) = mutation {
                if let index = recentUpdates[item.identity],
                   case .update(let previous) = mutations[index],
                   previous.kind == item.kind, previous.path.utf8.elementsEqual(item.path.utf8) {
                    mutations[index] = mutation
                    return
                }
                recentUpdates[item.identity] = mutations.count
            } else if !recentUpdates.isEmpty {
                // Structural changes and updates that can affect shared file
                // identities preserve the replay order across this boundary.
                recentUpdates.removeAll(keepingCapacity: true)
            }
            work += cost
            if work > limit {
                valid = false
                mutations.removeAll()
                recentUpdates.removeAll()
            } else {
                mutations.append(mutation)
            }
        }
    }

    /// Changes to the mapped base that its delta log does not hold yet. Each
    /// checkpoint takes them along, so the log receives every change once.
    private final class CheckpointJournal {
        private let limit: Int
        private(set) var changes: NetChanges
        private var position: SnapshotDeltaLog.Position?
        private var loggedWork = 0
        private var inFlight: (delta: PendingDelta, changes: NetChanges)?

        init(limit: Int) {
            self.limit = limit
            changes = NetChanges(limit: limit)
        }

        func append(_ change: SaveChanges.Mutation, cost: Int) {
            changes.append(change, cost: cost)
        }

        /// The replayed changes came from this log and need no second copy.
        func adopt(_ position: SnapshotDeltaLog.Position) {
            self.position = position
            loggedWork += changes.addedWork
            changes = NetChanges(limit: limit)
        }

        // Saves run one at a time. When the next one starts, the previous
        // worker has either recorded its position or left the log unchanged.
        func settle() {
            guard let previous = inFlight else { return }
            inFlight = nil
            if let written = previous.delta.written {
                position = written
                loggedWork += previous.changes.work
            } else {
                changes.prepend(previous.changes)
            }
        }

        func freeze(_ make: ([SaveChanges.Mutation]) -> SnapshotDelta) -> PendingDelta? {
            settle()
            changes.reduce()
            guard changes.valid, loggedWork + changes.work <= limit else { return nil }
            let pending = PendingDelta(make(changes.changes), after: position)
            inFlight = (pending, changes)
            changes = NetChanges(limit: limit)
            return pending
        }
    }
    private var checkpointJournal: CheckpointJournal?

    /// The overlay that the delta log alone accounts for. Loading the log again
    /// cannot get below it.
    private(set) var loadedOverlayCount = 0
    private weak var saveChanges: SaveChanges?

    private weak var comparisonChanges: SaveChanges?

    /// Identifies a complete directory page read on this store. Only the store
    /// accesses its journal, on the same serial queue as the page read.
    public final class DirectoryPageToken: @unchecked Sendable {
        fileprivate let path: String
        private let prefix: String
        private let ancestors: Set<String>
        private var remaining = 128
        fileprivate private(set) var valid = true
        fileprivate private(set) var affected = Set<String>()

        fileprivate init(path: String) {
            self.path = path
            prefix = path == "/" ? path : path + "/"
            var ancestors: Set<String> = [path]
            var parent = path
            while let next = PathRules.parentOfNormalizedPath(parent) {
                ancestors.insert(next)
                parent = next
            }
            self.ancestors = ancestors
        }

        // Only changes beneath this page consume its budget. Moving either
        // endpoint across an ancestor invalidates the entire page.
        fileprivate func record(_ change: SaveChanges.Mutation, cost: Int) {
            guard valid else { return }
            let relevant: Bool
            switch change {
            case .insert(let item): relevant = include(item.path, structural: true)
            case .update(let item): relevant = include(item.path, structural: false)
            case .remove(let path): relevant = include(path, structural: true)
            case .move(let old, let item):
                let source = include(old, structural: true)
                let destination = include(item.path, structural: true)
                relevant = source || destination
            }
            if relevant {
                remaining -= cost
                if remaining < 0 || affected.count > 32 { valid = false }
            }
        }

        private func include(_ changed: String, structural: Bool) -> Bool {
            if structural && ancestors.contains(changed) { valid = false; return false }
            guard changed != path else { return false }
            // Slash is a byte separator even before a combining character.
            let bytes = changed.utf8
            guard bytes.starts(with: prefix.utf8) else {
                // Canonically equivalent components can have different byte lengths.
                // Check the slash separately in case the next name starts with
                // a combining mark. Re-read rather than slice at a wrong offset.
                if changed.hasPrefix(path), changed.dropFirst(path.count).utf8.first == 47 {
                    valid = false
                }
                return false
            }
            let suffix = bytes.dropFirst(prefix.utf8.count)
            if let slash = suffix.firstIndex(of: 47) {
                affected.insert(String(decoding: bytes[..<slash], as: UTF8.self))
            } else {
                affected.insert(changed)
            }
            return true
        }
    }
    private weak var directoryPage: DirectoryPageToken?

    // Only the index queue accesses these paths. A metadata-only update to
    // a common ancestor does not invalidate the contents of sibling directories.
    private(set) var cleanDeferredDirectories = Set<String>()

    func trackDeferredDirectories(_ paths: Set<String>) { cleanDeferredDirectories = paths }

    func noteDeferredDirectoryChange(at path: String, includingDescendants: Bool) {
        for directory in cleanDeferredDirectories where PathRules.contains(path, under: directory)
            || (includingDescendants && PathRules.contains(directory, under: path)) {
            cleanDeferredDirectories.remove(directory)
        }
    }


    private func recordMutation(_ mutation: @autoclosure () -> SaveChanges.Mutation, cost: Int = 1,
                                checkpointMerge: SaveChanges.CheckpointMerge = .barrier) {
        guard saveChanges != nil || comparisonChanges != nil || referenceChanges != nil || checkpointJournal?.changes.valid == true
                || directoryPage?.valid == true || structuredSearch?.changes.valid == true
                || !cleanDeferredDirectories.isEmpty else { return }
        let change = mutation()
        if let saveChanges {
            // Only the background save can collapse consecutive metadata
            // updates. Preserve every structural operation and subtree diff.
            let merge = saveChanges.coalesceUpdates && (checkpointMerge == .fileUpdate || checkpointMerge == .directoryUpdate)
            saveChanges.append(change, cost: cost, checkpointMerge: merge ? checkpointMerge : .barrier)
        }
        if let comparisonChanges, comparisonChanges.isValid, comparisonChanges.comparisonScope?.intersects(change) != false {
            comparisonChanges.append(change, cost: cost)
        }
        referenceChanges?.append(change, cost: cost)
        checkpointJournal?.append(change, cost: cost)
        directoryPage?.record(change, cost: cost)
        structuredSearch?.changes.append(change, cost: cost)
        if !cleanDeferredDirectories.isEmpty {
            switch change {
            case .insert(let item):
                noteDeferredDirectoryChange(at: item.path, includingDescendants: true)
            case .update(let item):
                noteDeferredDirectoryChange(at: item.path, includingDescendants: false)
            case .remove(let path):
                noteDeferredDirectoryChange(at: path, includingDescendants: true)
            case .move(let old, let item):
                noteDeferredDirectoryChange(at: old, includingDescendants: true)
                noteDeferredDirectoryChange(at: item.path, includingDescendants: true)
            }
        }
    }

    /// Paths that rows leave while a scan result is installed. The scan may be
    /// older than the move that put a row there, so each path is checked again.
    private var moveSources: [String]?

    func recordingMoveSources<T>(_ install: () throws -> T) rethrows -> (result: T, sources: [String]) {
        moveSources = []
        defer { moveSources = nil }
        let result = try install()
        return (result, moveSources ?? [])
    }

    func discardSubtreeComparison() {
        comparisonChanges = nil
    }

    /// A comparison publishes only paths below its roots. Structural changes
    /// above a root can invalidate it, and a move can cross either boundary.
    fileprivate struct ComparisonScope {
        let roots: Set<String>
        private(set) var ancestors = Set<String>()

        init(_ roots: Set<String>) {
            self.roots = roots
            for root in roots {
                var parent = PathRules.parentOfNormalizedPath(root)
                while let path = parent, ancestors.insert(path).inserted {
                    parent = PathRules.parentOfNormalizedPath(path)
                }
            }
        }

        func intersects(_ change: SaveChanges.Mutation) -> Bool {
            func touches(_ path: String) -> Bool {
                ancestors.contains(path) || ReconciliationPlanner.covers(path, roots: roots)
            }
            switch change {
            case .update(let item): return ReconciliationPlanner.covers(item.path, roots: roots)
            case .insert(let item): return touches(item.path)
            case .remove(let path): return touches(path)
            case .move(let path, let item): return touches(path) || touches(item.path)
            }
        }
    }

    func beginSubtreeComparison(covering roots: Set<String>? = nil) -> (baseline: IndexStore, concurrent: SaveChanges) {
        let concurrent = SaveChanges()
        concurrent.comparisonScope = roots.map(ComparisonScope.init)
        comparisonChanges = concurrent
        return (copyForSnapshot(), concurrent)
    }

    func beginSaveChanges(limit: Int = 16_384, coalesceUpdates: Bool = false) -> SaveChanges {
        let changes = SaveChanges(limit: limit, coalesceUpdates: coalesceUpdates)
        saveChanges = changes
        return changes
    }

    private func transferSearch(to prepared: IndexStore) {
        guard let cache = activeSearch, cache.nextID <= count,
              count - cache.nextID + cache.renamed.count <= 4096 else { return }
        var oldIDs = Set(cache.ids)
        oldIDs.formUnion(cache.renamed)
        oldIDs.formUnion((cache.nextID..<count).map(UInt32.init))
        var ids: [UInt32] = []
        for id in oldIDs where isLive(id) {
            guard let mapped = prepared.id(for: path(of: id)) else { return }
            ids.append(mapped)
        }
        prepared.activeSearch = ActiveSearch(text: cache.text, fuzzy: cache.fuzzy, ids: ids, nextID: prepared.count, upperPath: cache.upperPath)
    }

    // Capture a sealed COW prefix on the index queue. The worker reads only
    // this prefix and mutates only the unpublished destination.
    struct SaveReplay {
        fileprivate let source: SaveChanges
        fileprivate let destination: IndexStore
        fileprivate let prefix: [SaveChanges.Mutation]
        fileprivate let start: Int
        fileprivate(set) var succeeded = false
        var count: Int { prefix.count }

        mutating func run() {
            succeeded = destination.replayFailure(prefix.dropFirst(start)) == nil
        }
    }

    func prepareSaveReplay(onto prepared: IndexStore, changes: SaveChanges,
                           after previous: SaveReplay? = nil) -> SaveReplay? {
        // Even one path can span several cold name blocks in the new base.
        // The save worker is already running, so move every nonempty prefix off
        // the index queue. Later changes are still applied at publication.
        if let previous {
            guard previous.succeeded, previous.source === changes, previous.destination === prepared else { return nil }
        }
        let start = previous?.count ?? 0
        guard saveChanges === changes, changes.valid, changes.count > start else { return nil }
        changes.sealPrefix()
        return SaveReplay(source: changes, destination: prepared, prefix: changes.mutations, start: start)
    }

    enum SaveInstallFailure: String {
        case journalReplaced, journalOverflow, replayMismatch, backgroundReplayFailed, tailReplayFailed, recordCountMismatch
    }

    @discardableResult
    func installSavedBase(_ prepared: IndexStore, changes: SaveChanges? = nil, replayed: SaveReplay? = nil,
                          onFailure: ((SaveInstallFailure) -> Void)? = nil) -> Bool {
        func fail(_ reason: SaveInstallFailure) -> Bool {
            onFailure?(reason)
            return false
        }
        if let changes {
            guard !changes.overflowed else { return fail(.journalOverflow) }
            guard saveChanges === changes, changes.valid else { return fail(.journalReplaced) }
        }
        if let replayed {
            guard replayed.source === changes, replayed.destination === prepared else { return fail(.replayMismatch) }
            guard replayed.succeeded else { return fail(.backgroundReplayFailed) }
        }
        if let changes {
            let skip = replayed?.count ?? 0
            guard skip <= changes.count else { return fail(.replayMismatch) }
            guard prepared.replayFailure(changes.mutations.dropFirst(skip)) == nil else { return fail(.tailReplayFailed) }
        }
        guard liveCount == prepared.liveCount else { return fail(.recordCountMismatch) }
        if allocationProbeBaseCursor == baseCount {
            // A checkpoint preserves live records, but can renumber their rows.
            for row in allocationProbeRows {
                if let id = prepared.id(for: path(of: row)) { prepared.allocationProbeRows.insert(id) }
            }
            prepared.allocationProbeBaseCursor = prepared.baseCount
        }
        transferSearch(to: prepared)
        saveChanges?.valid = false
        saveChanges = nil
        // The same files, so the counts stay valid. They do not refer to rows.
        let shared = sharedAllocation
        installStorage(from: prepared)
        sharedAllocation = shared
        activeSearch = prepared.activeSearch
        if lastCalibrationDate == nil { lastCalibrationDate = prepared.lastCalibrationDate }
        revision &+= 1
        return true
    }

    /// `queue` runs the replay of an index that is already shown.
    private func replayFailure<Batch: Collection>(_ mutations: Batch, on queue: IndexQueue? = nil) -> SnapshotDelta.Failure?
        where Batch.Element == SaveChanges.Mutation {
        func prepare() -> PreparedUpdates? {
            if queue != nil { prepareSharedAllocation() }
            findNamedChildren(mutations.flatMap { mutation in
                switch mutation {
                case .insert(let record), .update(let record): [record.path]
                case .remove(let path): [path]
                case .move(let path, let record): [path, record.path]
                }
            })
            return prepareUpdates(mutations) { mutation in
                if case .update(let record) = mutation { return record }
                return nil
            }
        }
        let previous = queue.map { $0.readable(prepare) } ?? prepare()
        defer { forgetNamedChildren() }
        // A clone build or compacted snapshot can replay the very same
        // rename burst on a private copy. Preserve mutation order, but
        // collect predecessor hints in bounded windows of the current tree.
        var moves: MoveHints?
        for (index, position) in mutations.indices.enumerated() {
            queue?.pause()
            if index.isMultiple(of: Self.preparedRowLimit) {
                let window = mutations[position...].prefix(Self.preparedRowLimit)
                moves = replayMoveHints(window)
            }
            switch mutations[position] {
            case .insert(let record):
                guard insert(record) else { return .mutation(index, "insert") }
            case .update(let record):
                guard let id = id(for: record.path) else { return .mutation(index, "updateMissing") }
                guard apply(record, at: id, previous: previous) else { return .mutation(index, "update") }
            case .remove(let path):
                // Rebuilding the path from cold name blocks dominates the replay.
                guard let id = id(for: path), remove(id, path: path) else { return .mutation(index, "remove") }
            case .move(let path, let record):
                guard move(from: path, to: record.path, metadata: record, previous: nil, moves: moves) else {
                    return .mutation(index, "move")
                }
            }
        }
        return nil
    }

    /// The number of changes worth replaying instead of writing the whole index
    /// again. A larger index costs more to write, so it keeps a longer log.
    static func checkpointWorkLimit(records: Int) -> Int { max(16_384, records / 40) }

    /// Bounds memory. Created and deleted files stay in the overlay but not in
    /// the log, so leave the log room to reach its own limit first. Loading the
    /// base and its log again drops them.
    static func overlayLimit(records: Int) -> Int { max(100_000, 2 * checkpointWorkLimit(records: records)) }

    /// Takes the unsaved changes along. They return to the journal if the
    /// checkpoint is not written before the next one is frozen.
    func freezeCheckpointDelta(volumeUUID: String?) -> PendingDelta? {
        guard let base, base.fsEventsUUID == volumeUUID else { return nil }
        return checkpointJournal?.freeze { makeCheckpointDelta(base: base, mutations: $0) }
    }

    func settleCheckpointDelta() { checkpointJournal?.settle() }

    func checkpointDelta(after base: MappedBinaryBase, changes: SaveChanges, volumeUUID: String?) -> PendingDelta? {
        guard saveChanges === changes, changes.valid, base.logicalByteCount >= SnapshotDelta.minimumBaseBytes,
              base.fsEventsUUID == volumeUUID else { return nil }
        return PendingDelta(makeCheckpointDelta(base: base, mutations: changes.mutations))
    }

    private func makeCheckpointDelta(base: MappedBinaryBase, mutations: [SaveChanges.Mutation]) -> SnapshotDelta {
        SnapshotDelta(baseHeader: base.header, mutations: mutations, eventID: lastEventID,
                      calibrationDate: lastCalibrationDate, savedAt: Date(), coverage: coverage, recordCount: liveCount)
    }

    func restore(_ log: SnapshotDeltaLog, on queue: IndexQueue? = nil) throws {
        guard log.last.coverage.retryPaths.keys.allSatisfy({ $0.hasPrefix("/") && PathRules.contains($0, under: rootPath) })
        else { throw SnapshotDelta.Failure.invalidCoverage }
        var replayed = 0
        try log.forEachFrame(on: queue) { delta in
            switch replayFailure(delta.mutations, on: queue) {
            case .mutation(let index, let operation):
                throw SnapshotDelta.Failure.mutation(replayed + index, operation)
            case let failure?: throw failure
            case nil: break
            }
            guard liveCount == delta.recordCount else { throw SnapshotDelta.Failure.recordCountMismatch }
            replayed += delta.mutations.count
            if let position = log.position { checkpointJournal?.adopt(position) }
        }
        coverage = log.last.coverage
        lastEventID = log.last.eventID
        lastCalibrationDate = log.last.calibrationDate
        loadedOverlayCount = overlayMutationCount
    }

    /// The checkpoint just written beside `url`, loaded into a new index on the
    /// same mapped base. Returns nil when the log ends with another checkpoint.
    static func reload(_ delta: SnapshotDelta, onto base: MappedBinaryBase, beside url: URL) throws -> IndexStore? {
        guard let log = try SnapshotDeltaLog.read(beside: url), log.baseHeader == base.header,
              log.last.checkpointID == delta.checkpointID else { return nil }
        let store = IndexStore(mappedBase: base, background: true, indexes: nil)
        try store.restore(log)
        return store
    }

    /// Replay may have applied a prefix. Returns to the validated base and
    /// forces reconciliation before trusting any new cursor.
    func discardInvalidDelta(returningTo base: MappedBinaryBase) {
        let saved = IndexStore(mappedBase: base)
        // A search during the replay can hold rows that go away now.
        activeSearch = nil
        installStorage(from: saved)
        coverage = saved.coverage
        lastCalibrationDate = saved.lastCalibrationDate
        lastEventID = 0
        checkpointJournal = nil
        // Readers may have seen a part of the replay.
        revision &+= 1
    }

    func hasSameContent(as other: IndexStore, cancellation: ScanCancellation? = nil) -> Bool {
        guard recordCount == other.recordCount else { return false }
        guard recordCount > 0 else { return true }
        guard rootPath == other.rootPath, isLive(root), other.isLive(other.root),
              totals(of: root) == other.totals(of: other.root) else { return false }
        // Walk mapped rows in storage order. Resolve the parent once per run
        // of siblings and use the live name index in the replacement, whose
        // row numbers and child order can differ from the original.
        var lastParent: UInt32?
        var otherParent = other.root
        for raw in 0..<count {
            if raw.isMultiple(of: 1_024), cancellation?.isCancelled == true { return false }
            let id = UInt32(raw)
            guard isLive(id) else { continue }
            let match: UInt32
            if id == root {
                match = other.root
            } else {
                let row = value(.parents, id, as: Int32.self)
                guard row >= 0 else { return false }
                let parent = UInt32(row)
                if parent != lastParent {
                    guard isLive(parent), let found = other.id(for: path(of: parent)) else { return false }
                    otherParent = found
                    lastParent = parent
                }
                guard let child = other.childID(named: name(of: id), parent: otherParent) else { return false }
                match = child
            }
            // Parent and name already establish the path, even after an
            // ancestor move. Compare the remaining attributes as before.
            guard metadata(id, path: "").isSemanticallyEqual(to: other.metadata(match, path: "")) else { return false }
        }
        return true
    }

    // Tree order is unrelated to compressed block order. Decode the two
    // directory columns once in rank order instead of thrashing the shared
    // file-name and allocation caches when walking two large mapped trees.
    private struct MappedDirectories {
        var names: [String]
        var sizes: [Int64]
    }

    private func mappedDirectories(_ cancellation: ScanCancellation?) -> MappedDirectories? {
        guard let base, base.directoryCount > 4096 else { return nil }
        var names = [String](repeating: "", count: base.directoryCount)
        var sizes = [Int64](repeating: 0, count: base.directoryCount)
        let read = snapshotColumnValues(.allocatedTotals, as: Int64.self)
        var cancelled = false
        base.directoryRanks.forEachDirectoryReversed { row, rank in
            if rank.isMultiple(of: 1024), cancellation?.isCancelled == true { cancelled = true }
            let id = UInt32(row)
            guard !cancelled, isLive(id) else { return }
            names[rank] = name(of: id)
            sizes[rank] = read(id)
        }
        return MappedDirectories(names: names, sizes: sizes)
    }

    // Each direct allocation contributes exactly once. Walk directory pairs
    // even when their inclusive totals match (a move may cancel at the root).
    // Only directory names are decoded, never individual file metadata.
    func directoryCorrections(to other: IndexStore, cancellation: ScanCancellation? = nil) -> [String: Int64]? {
        typealias Pair = (old: UInt32?, new: UInt32?)
        var pending: [(String, Pair)] = [(rootPath, (recordCount > 0 ? root : nil,
                                                      other.recordCount > 0 ? other.root : nil))]
        var result: [String: Int64] = [:]
        let before = mappedDirectories(cancellation)
        let after = other.mappedDirectories(cancellation)
        while let (path, pair) = pending.popLast() {
            if cancellation?.isCancelled == true { return nil }
            // Do not carry a very wide sibling table into every small branch.
            var children: [String: Pair] = [:]
            var delta: Int64 = 0
            func collect(_ index: IndexStore, _ id: UInt32?, old: Bool) {
                guard let id else { return }
                let columns = old ? before : after
                let slot = index.firstChildSlot(of: id)
                var direct = slot.flatMap { slot in
                    id < index.baseCount ? columns?.sizes[slot] : nil
                } ?? index.value(.allocatedTotals, id, as: Int64.self)
                var next = index.firstChild(of: id)
                while next >= 0 {
                    let child = UInt32(next)
                    next = index.nextSiblings[Int(child)]
                    guard let rank = index.firstChildSlot(of: child) else { continue }
                    let name: String
                    if let columns, child < index.baseCount {
                        name = columns.names[rank]
                        direct -= columns.sizes[rank]
                    } else {
                        name = index.name(of: child)
                        direct -= index.value(.allocatedTotals, child, as: Int64.self)
                    }
                    if old { children[name] = (child, nil) }
                    else { children[name, default: (nil, nil)].new = child }
                }
                delta += old ? -direct : direct
            }
            collect(self, pair.old, old: true)
            collect(other, pair.new, old: false)
            if delta != 0 { result[path] = delta }
            for (name, child) in children {
                pending.append((PathRules.join(path, name), child))
            }
        }
        return result
    }

    struct ReplacementComparison: Sendable {
        fileprivate let original: ObjectIdentifier
        fileprivate let revision: UInt64
        fileprivate let replacement: ObjectIdentifier
        fileprivate let replacementRevision: UInt64
        fileprivate let changed: Bool
        fileprivate let corrections: [String: Int64]?
    }

    // Freeze under the index queue. The scanner owns the replacement until
    // this comparison completes. Neither lookup cache is shared with readers.
    func prepareComparison(with other: IndexStore, cancellation: ScanCancellation) -> (() -> ReplacementComparison)? {
        guard recordCount > 0, activity != nil || recordCount == other.recordCount else { return nil }
        let tracking = activity != nil
        let original = ObjectIdentifier(self)
        let frozen = copyForSnapshot()
        return {
            let changed = !frozen.hasSameContent(as: other, cancellation: cancellation)
            let corrections = tracking && changed ? frozen.directoryCorrections(to: other, cancellation: cancellation) : nil
            return ReplacementComparison(original: original, revision: frozen.revision,
                                  replacement: ObjectIdentifier(other), replacementRevision: other.revision,
                                  changed: changed, corrections: corrections)
        }
    }

    func takeContents(from other: IndexStore, discardingSource: Bool = false,
                      comparison: ReplacementComparison? = nil) {
        precondition(!discardingSource || self !== other)
        activeSearch = nil
        saveChanges?.valid = false
        comparisonChanges?.valid = false
        let valid = comparison.flatMap { result in
            result.original == ObjectIdentifier(self) && result.revision == revision &&
                result.replacement == ObjectIdentifier(other) && result.replacementRevision == other.revision ? result : nil
        }
        let contentChanged = valid?.changed ?? !hasSameContent(as: other)
        if contentChanged, activity != nil, recordCount > 0 {
            // A concurrent edit or preservation of an unreadable subtree
            // invalidates the worker result. Recompute from the final pair.
            let corrections = valid?.corrections ?? directoryCorrections(to: other)!
            let owner = beginActivityBatch(source: .recovery)
            for (path, bytes) in corrections { noteActivity(path, bytes, subtree: true) }
            finishActivityBatch(owner)
        }
        installStorage(from: other)
        lastCalibrationDate = other.lastCalibrationDate
        // A completed replacement can drop its references before replay
        // mutates the adopted columns.
        if discardingSource { other.beginReplaceAll() }
        if contentChanged { revision &+= 1 }
    }

    private func installStorage(from other: IndexStore) {
        resetCloneRows()
        requestReferenceWork?()
        directoryPage = nil
        structuredSearch = nil
        cleanDeferredDirectories = []
        sharedAllocation = nil
        checkpointJournal = other.checkpointJournal
        loadedOverlayCount = other.loadedOverlayCount
        if base !== other.base { searchNames = nil }
        base = other.base
        appended = other.appended
        deletedOverlay = other.deletedOverlay
        overrides = other.overrides
        changedColumns = other.changedColumns
        savedIdentityWinners = other.savedIdentityWinners
        parentOverrides = other.parentOverrides
        totalsOverrides = other.totalsOverrides
        firstChildByParent = other.firstChildByParent
        firstChildOfOtherRows = other.firstChildOfOtherRows
        nextSiblings = other.nextSiblings
        identityToID = other.identityToID
        liveCount = other.liveCount
        allocationProbeRows = other.allocationProbeRows
        allocationProbeBaseCursor = other.allocationProbeBaseCursor
        clearLookupCaches()
        root = other.root
    }

    func replaceSubtree(from replacement: IndexStore, at path: String) {
        let path = PathRules.normalize(path)
        guard path != rootPath else {
            takeContents(from: replacement)
            return
        }
        remove(at: path)
        var pending = [path]
        while let current = pending.popLast() {
            guard let metadata = replacement.indexedRecord(at: current) else { continue }
            apply(metadata)
            pending.append(contentsOf: replacement.childPaths(at: current))
        }
        revision &+= 1
    }

    // A warm, unambiguous lookup identifies missing rows without decoding
    // all sibling names. Fall back to the normal walk for large removals.
    private func missingChildren(of parent: UInt32, listedNames: Set<String>) -> Set<UInt32>? {
        let limit = 128
        guard let lookup = childLookupCache[parent], !lookup.hasDuplicateNames,
              lookup.rows.count <= listedNames.count + limit else { return nil }
        var missing = Set<UInt32>()
        for (name, id) in lookup.rows where !listedNames.contains(name) {
            missing.insert(id)
            if missing.count > limit { return nil }
        }
        return missing
    }

    /// Only sibling links are touched on the index queue. Do not read a
    /// compressed totals column just to decide whether to defer a listing.
    func hasWideMappedDirectory(at path: String, minimum: Int) -> Bool {
        guard base != nil, let parent = id(for: path) else { return false }
        var child = firstChild(of: parent), remaining = minimum
        while child >= 0, remaining > 0 {
            remaining -= 1
            child = nextSiblings[Int(child)]
        }
        return remaining == 0
    }

    /// A worker can decode these rows without retaining the live identity
    /// table or touching any lookup cache owned by the writer.
    struct ListingInput: @unchecked Sendable {
        fileprivate let base: MappedBinaryBase
        fileprivate let ids: [UInt32]
        var count: Int { ids.count }

        func prepare(cancellation: ScanCancellation) -> ListingRows? {
            guard !cancellation.isCancelled else { return nil }
            // All inputs are immutable base row IDs. Do not keep a generation
            // of live overlays alive while a slow disk reads the directory.
            let reader = IndexStore(rootPath: base.rootPath)
            reader.base = base
            guard let rows = reader.gatherRows(ids, cancellation: cancellation, pause: {}) else { return nil }
            return ListingRows(base: base, rows: rows)
        }
    }

    struct ListingRows {
        fileprivate let base: MappedBinaryBase
        fileprivate let rows: SubtreeRows
        var count: Int { rows.records.count }
    }

    /// The directory with which the batch is compared can change while the
    /// worker runs. Keep only immutable row contents, never an edit list.
    func listingInput(at path: String, limit: Int) -> ListingInput? {
        guard let base, limit > 0, let parent = id(for: path),
              !listingComparisons.contains(where: { $0.parent == parent }) else { return nil }
        let rowsPerBlock = UInt32(BinaryColumn.logicalSizes.blockBytes / MemoryLayout<UInt64>.stride)
        var blocks = Set<UInt32>(), rows: [UInt32] = []
        var child = firstChild(of: parent), remaining = min(count, limit)
        while child >= 0 {
            guard remaining > 0 else { return nil }
            remaining -= 1
            let id = UInt32(child)
            child = nextSiblings[Int(child)]
            guard id < baseCount, overrides[id] == nil, isLive(id) else { continue }
            rows.append(id)
            if blocks.count <= MappedBinaryBase.cachedBlocksPerColumn { blocks.insert(id / rowsPerBlock) }
        }
        guard blocks.count > MappedBinaryBase.cachedBlocksPerColumn else { return nil }
        return ListingInput(base: base, ids: rows)
    }

    // The caller supplies a complete, successful listing of this directory.
    func reconcileChildren(of path: String, with listing: [FileMetadata],
                           prepared: ListingRows? = nil,
                           didRemove: (String) -> Void, needsDeepScan: (String) -> Void) throws {
        guard let parent = id(for: path) else {
            throw ScanError.posix(operation: "find directory", path: path, code: ENOENT)
        }
        // A complete listing touches every sibling. Decode the names once,
        // rather than verifying thousands of individual hits in block order.
        listingParent = parent
        defer {
            listingParent = nil
            if let count = childLookupCache[parent]?.rows.count, count > Self.fullLookupRows {
                demoteChildLookup(parent)
            }
        }
        let gathered = prepared.flatMap { $0.base === base ? $0.rows : nil } ?? SubtreeRows()
        if !gathered.records.isEmpty || compactChildren.contains(parent) {
            _ = childLookup(for: parent, prepared: gathered)
        }
        let listedNames = Set(listing.lazy.map(\.name))
        let missing = missingChildren(of: parent, listedNames: listedNames)
        if missing?.isEmpty != true {
            var predecessor: UInt32?
            lazy var parentPath = self.path(of: parent)
            for child in childIDs(of: parent) where isLive(child) {
                if let missing, !missing.contains(child) {
                    predecessor = child
                    continue
                }
                let name = name(of: child, prepared: gathered)
                if listedNames.contains(name) {
                    predecessor = child
                } else {
                    let previous = overrides[child] == nil ? gathered[child] : nil
                    remove(child, following: predecessor, path: PathRules.join(parentPath, name), prepared: previous)
                    didRemove(PathRules.join(path, name))
                }
            }
        }
        // A directory that just shrank can now fit in the existing two-entry
        // comparison cache. Keep only live, unmodified rows within that limit.
        if let base, !gathered.records.isEmpty, listing.count <= Self.listingRowLimit {
            var rows: [UInt32: FileMetadata] = [:]
            for (id, offset) in gathered.positions where isLive(id) && overrides[id] == nil {
                guard rows.count < Self.listingRowLimit else { break }
                rows[id] = gathered.records[offset].replacing(path: "")
            }
            cacheListing(PreparedUpdates(base: base, rows: rows, sourceNames: [:], predecessors: [:]), parent: parent)
        }
        // Even very large listings can be sequential. Only gather when the
        // current batch touches more blocks than the widest columns can cache.
        let column = BinaryColumn.logicalSizes
        let rowsPerBlock = UInt32(column.blockBytes / column.stride)
        let capacity = MappedBinaryBase.cachedBlocksPerColumn
        if listingComparisons.count == 2, listingComparisons[1].parent == parent {
            listingComparisons.swapAt(0, 1)
        }
        let retained = listingComparisons.first?.parent == parent ? listingComparisons.first?.updates : nil
        let readBase = listing.count >= 512 ? base?.listingReader() : nil
        var remaining = listing[...]
        while !remaining.isEmpty {
            let batch = remaining.prefix(Self.listingRowLimit)
            var blocks = Set<UInt32>()
            var previous = retained
            for index in batch.indices {
                let record = batch[index]
                // Earlier inserts can relocate an existing identity. Consult the live
                // child lookup so the row still belongs to this directory.
                let existing = childID(named: record.name, parent: parent)
                if let id = existing, id < baseCount, blocks.count <= capacity,
                   overrides[id] == nil, gathered[id] == nil, previous?.rows[id] == nil,
                   blocks.insert(id / rowsPerBlock).inserted, blocks.count > capacity {
                    previous = prepareUpdates(batch, parent: parent) { $0 }
                    if listing.count <= Self.listingRowLimit, let previous {
                        cacheListing(previous, parent: parent)
                    }
                }
                let scan = record.kind == .directory &&
                    (existing.map { identity(at: $0) } != record.identity || coverage.retryPaths[record.path] != nil)
                // An earlier edit can replace or move a row during this
                // listing. Only use the cursor for live, untouched base rows
                // that weren't already gathered in storage order.
                var prepared: FileMetadata?
                if let id = existing, id < baseCount, overrides[id] == nil {
                    prepared = gathered[id] ?? previous?.rows[id] ?? readBase?(id)
                }
                guard existing.map({ apply(record, at: $0, previous: previous, preparedRow: prepared) })
                        ?? applyMissing(record, parent: parent) else {
                    throw ScanError.posix(operation: "insert child", path: record.path, code: ENOENT)
                }
                if scan { needsDeepScan(record.path) }
            }
            remaining = remaining.dropFirst(batch.count)
        }
    }

    private func cacheListing(_ updates: PreparedUpdates, parent: UInt32) {
        listingComparisons.removeAll { $0.parent == parent }
        if listingComparisons.count == 2 { listingComparisons.removeLast() }
        listingComparisons.insert((parent, updates), at: 0)
    }

    // Keep the large values dense. A dictionary of 100,000 FileMetadata
    // values would reserve space for more than twice that many rows.
    fileprivate struct SubtreeRows {
        var positions: [UInt32: Int] = [:]
        var records: [FileMetadata] = []

        subscript(id: UInt32) -> FileMetadata? {
            positions[id].map { records[$0] }
        }
    }

    // Neighboring directories can have old rows interleaved across the entire
    // file. Gather in storage order, bounded to one calibration segment.
    // Store just the leaf name as the path, so ancestor moves are immaterial.
    private func subtreeRows(under roots: [String], pause: () -> Void) -> SubtreeRows {
        let column = BinaryColumn.logicalSizes
        let rowsPerBlock = UInt32(column.blockBytes / column.stride)
        let capacity = MappedBinaryBase.cachedBlocksPerColumn
        guard baseCount > Int(rowsPerBlock) * capacity else { return SubtreeRows() }
        var blocks = Set<UInt32>()
        var ids: [UInt32] = []
        var parents = roots.compactMap { id(for: $0) }
        var remaining = CalibrationSegment.recordLimit
        while let parent = parents.popLast(), remaining > 0 {
            var next = firstChild(of: parent)
            while next >= 0, remaining > 0 {
                let child = UInt32(next)
                next = nextSiblings[Int(child)]
                remaining -= 1
                if remaining.isMultiple(of: 64) { pause() }
                if firstChild(of: child) >= 0 { parents.append(child) }
                guard child < baseCount, overrides[child] == nil else { continue }
                ids.append(child)
                if blocks.count <= capacity { blocks.insert(child / rowsPerBlock) }
            }
        }
        guard ids.count >= 32, blocks.count > capacity else { return SubtreeRows() }
        return gatherRows(ids, cancellation: nil, pause: pause) ?? SubtreeRows()
    }

    private func gatherRows(_ ids: [UInt32], cancellation: ScanCancellation?, pause: () -> Void) -> SubtreeRows? {
        var rows = SubtreeRows()
        rows.positions.reserveCapacity(ids.count)
        rows.records.reserveCapacity(ids.count)
        for id in ids.sorted() {
            rows.positions[id] = rows.records.count
            rows.records.append(metadata(id, path: name(of: id)))
            if rows.records.count.isMultiple(of: 64) {
                if cancelled(cancellation) { return nil }
                pause()
            }
        }
        return rows
    }

    private func name(of id: UInt32, prepared: SubtreeRows) -> String {
        if let row = prepared[id], overrides[id] == nil { return row.path }
        return name(of: id)
    }

    /// Calls `pause` now and then, between two complete changes.
    @discardableResult
    func reconcileSubtree(from replacement: IndexStore, at path: String, whileRecording changes: SaveChanges? = nil,
                          pause: () -> Void = {}) -> Bool {
        reconcileSubtrees(from: replacement, at: [path], whileRecording: changes, pause: pause)
    }

    /// Compare a frozen set of sibling subtrees with a freshly scanned segment.
    /// The replacement has one synthetic parent outside the selected roots.
    /// An ambiguous identity (e.g. hard links) or any difference takes the
    /// ordinary name-based reconciliation path, without having made edits.
    func matchesCalibrationChildren(_ replacement: IndexStore, roots: [String],
                                    cancellation: ScanCancellation) -> Bool {
        guard !cancellation.isCancelled, !roots.isEmpty,
              replacement.count == replacement.recordCount, replacement.count > 1,
              replacement.count <= CalibrationSegment.recordLimit + 1 else { return false }
        var rows: [(old: UInt32, parent: UInt32)] = []
        rows.reserveCapacity(replacement.count - 1)
        for path in roots {
            guard PathRules.parent(of: path) == replacement.rootPath,
                  let old = id(for: path), let new = replacement.id(for: path),
                  metadata(old, path: "").isSemanticallyEqual(to: replacement.metadata(new, path: "")) else {
                return false
            }
            rows.append((old, replacement.root))
        }

        // Keep only row numbers and the expected replacement parent. Read
        // mapped metadata in storage order without retaining a copy of every
        // file, decoded names or dictionaries for the entire segment.
        var next = 0
        while next < rows.count {
            let row = rows[next].old
            next += 1
            var child = firstChild(of: row)
            if child < 0 { continue }
            guard let parent = replacement.identityID(for: identity(at: row)) else { return false }
            while child >= 0 {
                let id = UInt32(child)
                guard rows.count < replacement.count - 1, isLive(id) else { return false }
                rows.append((id, parent))
                if rows.count.isMultiple(of: 256), cancellation.isCancelled { return false }
                child = nextSiblings[Int(id)]
            }
        }
        guard rows.count == replacement.count - 1 else { return false }
        rows.sort { $0.old < $1.old }
        var seen = [Bool](repeating: false, count: replacement.count)
        seen[Int(replacement.root)] = true
        for (offset, row) in rows.enumerated() {
            if offset.isMultiple(of: 256), cancellation.isCancelled { return false }
            let prior = metadata(row.old, path: "")
            guard let match = replacement.identityID(for: prior.identity), !seen[Int(match)],
                  replacement.value(.parents, match, as: Int32.self) == Int32(row.parent),
                  withNameBytes(row.old, { bytes in
                      replacement.withNameBytes(match) { bytes.elementsEqual($0) }
                  }),
                  prior.isSemanticallyEqual(to: replacement.metadata(match, path: "")) else { return false }
            seen[Int(match)] = true
        }
        return true
    }

    func reconcileSubtrees(from replacement: IndexStore, at roots: [String], whileRecording changes: SaveChanges? = nil,
                           pause: () -> Void = {}) -> Bool {
        let rows = replacement.recordCount >= 32 ? subtreeRows(under: roots, pause: pause) : SubtreeRows()
        return roots.allSatisfy {
            reconcileSubtree(from: replacement, at: $0, rows: rows, whileRecording: changes, pause: pause)
        }
    }

    private func reconcileSubtree(from replacement: IndexStore, at path: String, rows: SubtreeRows,
                                  whileRecording changes: SaveChanges?, pause: () -> Void) -> Bool {
        let path = PathRules.normalize(path)
        guard path == rootPath || PathRules.parent(of: path).flatMap({ kind(at: $0) }) == .directory else { return false }
        guard let newRoot = replacement.id(for: path) else { return false }
        var steps = 0
        func pauseIsDue() -> Bool {
            steps += 1
            return steps.isMultiple(of: 64)
        }
        if let oldRoot = id(for: path) {
            // Compare siblings before touching the live tree. Removing a missing
            // branch unlinks its descendants and updates ancestor totals once.
            var matched = [(oldRoot, newRoot)]
            while let (oldParent, newParent) = matched.popLast() {
                // The replacement is immutable here. Resolve its sibling
                // lookup once and keep live predecessor hints for removals.
                let counterparts = replacement.childLookup(for: newParent).rows
                var previous: UInt32?
                for child in childIDs(of: oldParent) where isLive(child) {
                    if let counterpart = counterparts[name(of: child, prepared: rows)] {
                        previous = child
                        if firstChild(of: child) >= 0 { matched.append((child, counterpart)) }
                    } else {
                        remove(child, following: previous)
                        if changes?.valid == false { return false }
                    }
                    if pauseIsDue() { pause() }
                }
            }
        }
        guard apply(replacement.metadata(newRoot, path: path)) else { return false }
        if changes?.valid == false { return false }
        var directories = [(newRoot, path)]
        while let (newParent, parentPath) = directories.popLast() {
            guard let oldParent = id(for: parentPath) else { return false }
            var insertedTotals = DirectoryTotals.zero
            func publishInsertedTotals() {
                guard insertedTotals != .zero else { return }
                propagate(insertedTotals, including: Int32(oldParent))
                insertedTotals = .zero
            }
            defer { publishInsertedTotals() }
            for child in replacement.childIDs(of: newParent) where replacement.isLive(child) {
                let name = replacement.name(of: child)
                let existing = childID(named: name, parent: oldParent, prepared: rows)
                // Sibling lookup already establishes the path. Compare all
                // metadata, including allocation, before building full names.
                let incoming = replacement.metadata(child, path: "")
                let prior = existing.map { id in
                    if let row = rows[id], overrides[id] == nil { return row.replacing(path: "") }
                    return metadata(id, path: "")
                }
                if pauseIsDue() {
                    publishInsertedTotals()
                    pause()
                }
                if prior?.isSemanticallyEqual(to: incoming) == true {
                    if incoming.kind == .directory { directories.append((child, PathRules.join(parentPath, name))) }
                    continue
                }
                let childPath = PathRules.join(parentPath, name)
                let record = incoming.replacing(path: childPath)
                if existing == nil, existingMoveSource(for: record) == nil, isLive(oldParent),
                   value(.kinds, oldParent, as: UInt8.self) == ItemKind.directory.rawValue {
                    insertedTotals = insertedTotals + appendInsertion(record, parent: Int32(oldParent))
                } else {
                    // A replacement or move can read the totals of a branch
                    // that already contains rows inserted in this pass.
                    publishInsertedTotals()
                    if let existing {
                        guard apply(record, at: existing, changedFrom: prior?.replacing(path: childPath)) else { return false }
                    } else {
                        guard apply(record) else { return false }
                    }
                }
                if changes?.valid == false { return false }
                if record.kind == .directory { directories.append((child, childPath)) }
            }
        }
        return true
    }

    enum SubtreeInstallFallback: String {
        case comparisonReplaced, differencesOverflow, concurrentOverflow, ancestorMutation, applyFailed
    }

    // The background pass uses the same reconciliation and mutation rules as a
    // live install. Row IDs may change across a save, so publish by path.
    func installComparedSubtrees(from replacement: IndexStore, at roots: [String],
                                 differences: SaveChanges, concurrent: SaveChanges,
                                 on queue: IndexQueue? = nil,
                                 onFallback: ((SubtreeInstallFallback) -> Void)? = nil) -> Bool {
        func pause() { queue?.pause() }
        func reconcile(_ reason: SubtreeInstallFallback) -> Bool {
            onFallback?(reason)
            return reconcileSubtrees(from: replacement, at: roots, pause: pause)
        }
        guard comparisonChanges === concurrent else { return reconcile(.comparisonReplaced) }
        comparisonChanges = nil
        guard differences.valid else { return reconcile(.differencesOverflow) }
        guard concurrent.valid else { return reconcile(.concurrentOverflow) }
        guard roots.allSatisfy({ root in
            root == rootPath || PathRules.parent(of: root).flatMap { kind(at: $0) } == .directory
        }) else { return false }
        let scopes = Set(roots)
        let scope = concurrent.comparisonScope ?? ComparisonScope(scopes)
        guard scope.roots == scopes else { return reconcile(.comparisonReplaced) }
        var entries = Set<String>()
        var branches = Set<String>()
        for journal in [differences, concurrent] {
            for mutation in journal.mutations {
                switch mutation {
                case .update(let record): entries.insert(record.path)
                case .insert(let record): branches.insert(record.path)
                case .remove(let path): branches.insert(path)
                case .move(let path, let record):
                    branches.insert(path)
                    branches.insert(record.path)
                }
            }
        }
        if !scope.ancestors.isDisjoint(with: branches) {
            return reconcile(.ancestorMutation)
        }
        // A changed directory identity or a rename can affect every descendant.
        // Compare that whole branch. Mere directory metadata needs one update.
        let paths = entries.union(branches).filter { path in
            guard ReconciliationPlanner.covers(path, roots: scopes) else { return false }
            var ancestor = path
            while !scopes.contains(ancestor), let parent = PathRules.parent(of: ancestor) {
                if branches.contains(parent) { return false }
                ancestor = parent
            }
            return true
        }.sorted()
        // Resolve scattered names together, including misses. Mutations
        // update or invalidate these hints just as in a live event batch.
        let prepareNames = namedChildren.isEmpty && paths.count >= 32
        if prepareNames {
            if let queue { queue.readable { _ = findNamedChildren(paths) } }
            else { findNamedChildren(paths) }
        }
        defer { if prepareNames { forgetNamedChildren() } }
        var present: [(String, FileMetadata)] = []
        for path in paths {
            if let record = replacement.indexedRecord(at: path) {
                present.append((path, record))
            } else {
                _ = remove(at: path)
            }
            pause()
        }
        var siblings: EventParent?
        for (path, record) in present {
            let applied: Bool
            if branches.contains(path), record.kind == .directory || kind(at: path) == .directory {
                siblings = nil
                applied = reconcileSubtree(from: replacement, at: path, pause: pause)
            } else {
                // A leaf has no descendants to compare. Reuse the parent
                // across consecutive children, just like the event pass.
                applied = applyEvent(record, parentPath: PathRules.parentOfNormalizedPath(record.path),
                                     siblings: &siblings, previous: nil)
            }
            if !applied { return reconcile(.applyFailed) }
            pause()
        }
        return true
    }

    // Identity checks do not need the name, allocation, flags or timestamp columns.
    func identity(atPath path: String) -> FileIdentity? {
        id(for: path).map { identity(at: $0) }
    }

    func singleFileIdentity(at path: String) -> FileIdentity? {
        guard let row = id(for: path), value(.kinds, row, as: UInt8.self) == ItemKind.file.rawValue,
              value(.linkCounts, row, as: UInt32.self) == 1 else { return nil }
        return identity(at: row)
    }

    // Valid only for the duration of a single presentation-store read.
    // Walk retained activity edges without resolving every path from the root.
    struct ActivityNode {
        fileprivate let id: UInt32
        let kind: ItemKind
    }

    func activityRoot(at path: String) -> ActivityNode? {
        guard let id = id(for: path), value(.kinds, id, as: UInt8.self) == ItemKind.directory.rawValue else { return nil }
        return ActivityNode(id: id, kind: .directory)
    }

    // Base IDs are immutable until clearLookupCaches. Overrides and appended
    // rows always use live values. Group cold reads by compressed block.
    private var activitySizes: [UInt32: DirectoryTotals] = [:]

    func activityFileTotals(_ nodes: ArraySlice<ActivityNode>) -> DirectoryTotals {
        var result = DirectoryTotals.zero
        var cold = [UInt32]()
        for node in nodes {
            let id = node.id
            if let override = overrides[id] {
                result = result + .file(projection?.file(override, row: id) ?? override)
            } else if let cached = activitySizes[id] {
                result = result + cached
            } else {
                cold.append(id)
            }
        }
        for id in cold.sorted() {
            if Task.isCancelled { return .zero }
            let estimate: CloneProjection.Estimate?, links: CloneProjection.Estimate?
            if let projection, !projection.estimates.isEmpty {
                let identity = identity(at: id)
                let clone = projection.aliasClones[id] ?? value(.cloneIDs, id, as: UInt64.self)
                estimate = projection.estimates[.clones(of: identity, clone: clone)]
                links = projection.estimates[.links(identity)]
            } else {
                estimate = nil
                links = nil
            }
            let sizes = DirectoryTotals.file(kind: .file,
                logicalSize: value(.logicalSizes, id, as: UInt64.self),
                allocatedSize: value(.allocatedSizes, id, as: UInt64.self),
                linkCount: links?.count ?? value(.linkCounts, id, as: UInt32.self),
                cloneReferenceCount: estimate?.count ?? value(.cloneReferenceCounts, id, as: UInt32.self),
                extendedFlags: value(.extendedFlags, id, as: UInt64.self) | (estimate?.sharedFlags ?? 0) | (links?.sharedFlags ?? 0))
            if id < baseCount {
                if activitySizes.count >= 32_768 { activitySizes.removeAll() }
                activitySizes[id] = sizes
            }
            result = result + sizes
        }
        return result
    }

    var activityResults: [(query: DirectoryActivityWindow.Query, rows: [String: DirectoryActivityWindow.Entry])] = []
    private var activityRows: [UInt32: SearchResult] = [:]

    // Read scattered cold rows in storage order. Only cache immutable base
    // metadata. Resolve the current path and totals before applying overlays.
    package func activityDirectoryRows(_ paths: some Sequence<String>) -> [SearchResult] {
        activityDirectoryRows(paths) { path in
            guard let id = self.id(for: path, usingActivityEdges: true),
                  value(.kinds, id, as: UInt8.self) == ItemKind.directory.rawValue else { return nil }
            return (id, path)
        }
    }

    // These IDs are valid for this read only. Smart grouping can replace a
    // previously emitted child, so filter against the final ownership map.
    func activityDirectoryRows(located: [(path: String, node: ActivityNode)],
                               matching entries: [String: DirectoryActivityWindow.Entry]) -> [SearchResult] {
        activityDirectoryRows(located) { item in
            entries[item.path] == nil ? nil : (item.node.id, item.path)
        }
    }

    private func activityDirectoryRows<Items: Sequence>(_ items: Items,
        resolve: (Items.Element) -> (UInt32, String)?) -> [SearchResult] {
        var rows = [SearchResult]()
        var cold = [(id: UInt32, path: String)]()
        for item in items {
            if Task.isCancelled { return [] }
            guard let (id, path) = resolve(item) else { continue }
            if let row = activityRows[id], overrides[id] == nil, row.id.utf8.elementsEqual(path.utf8) {
                rows.append(SearchResult(metadata: row.metadata, totals: currentTotals(id, raw: totalsOverrides[id] ?? row.totals)))
            } else {
                cold.append((id, path))
            }
        }
        for (id, path) in cold.sorted(by: { $0.id < $1.id }) {
            if Task.isCancelled { return [] }
            // The lookup above already verified this path against the live
            // parent chain. Reconstructing it would decode names for each
            // ancestor, thrashing the snapshot block cache on scattered hits.
            let row = SearchResult(metadata: metadata(id, path: path), totals: totals(of: id))
            if id < baseCount, overrides[id] == nil {
                if activityRows.count >= 4096 { activityRows.removeAll() }
                activityRows[id] = row
            }
            rows.append(SearchResult(metadata: row.metadata, totals: currentTotals(id, raw: row.totals)))
        }
        return rows
    }

    // Retain only queried names. A day of changes can touch thousands of
    // parents and evict every complete child listing between refreshes.
    private var activityEdges: [UInt32: [String: UInt32]] = [:]
    private var activityEdgeCount = 0

    private func invalidateActivityEdges(_ parent: UInt32) {
        if !activityResults.isEmpty { activityResults.removeAll() }
        if !activityEdges.isEmpty, let old = activityEdges.removeValue(forKey: parent) {
            activityEdgeCount -= old.count
        }
    }

    private func cacheActivityEdge(_ id: UInt32, named name: String, parent: UInt32) {
        if activityEdgeCount >= 65_536 {
            activityEdges.removeAll()
            activityEdgeCount = 0
        }
        if activityEdges[parent, default: [:]].updateValue(id, forKey: name) == nil { activityEdgeCount += 1 }
    }

    private func activityName(_ path: String) -> String? {
        let bytes = path.utf8
        guard let slash = bytes.lastIndex(of: 47) else { return nil }
        return String(decoding: bytes[bytes.index(after: slash)...], as: UTF8.self)
    }

    /// Activity paths arrive in change order. Verify compact hits in index
    /// order instead, so nearby names share a decompressed block. Cache only
    /// the actual name of each live row, never the string that produced a hash.
    func prepareActivityChildren(_ paths: ArraySlice<String>, of parent: ActivityNode) {
        guard paths.count >= 32,
              let index = childLookupLock.withLock({ compactChildren.lookup(parent.id) }) else { return }
        var matches = [UInt32]()
        for path in paths {
            if Task.isCancelled { return }
            guard let name = activityName(path), activityEdges[parent.id]?[name] == nil, let id = index.rows[name.hashValue],
                  index.verified[id] == nil else { continue }
            matches.append(id)
        }
        for id in matches.sorted() {
            if Task.isCancelled { return }
            cacheActivityEdge(id, named: name(of: id), parent: parent.id)
        }
    }

    func activityChild(_ path: String, of parent: ActivityNode) -> ActivityNode? {
        guard let name = activityName(path) else { return nil }
        let id: UInt32
        if let cached = activityEdges[parent.id]?[name] {
            id = cached
        } else {
            id = childID(named: name, parent: parent.id) ?? .max
            cacheActivityEdge(id, named: name, parent: parent.id)
        }
        guard id != .max, isLive(id),
              let kind = ItemKind(rawValue: value(.kinds, id, as: UInt8.self)) else { return nil }
        return ActivityNode(id: id, kind: kind)
    }

    func kind(at path: String) -> ItemKind? {
        id(for: path).flatMap { ItemKind(rawValue: value(.kinds, $0, as: UInt8.self)) }
    }

    func setLastCalibrationDate(_ date: Date?) {
        guard lastCalibrationDate != date else { return }
        lastCalibrationDate = date
        revision &+= 1
    }

    /// These workers only read file metadata. Do not carry the live lookup
    /// caches, identity table, event journal or history into the worker.
    func copyForReadingMetadata() -> IndexStore {
        let copy = IndexStore(rootPath: rootPath)
        copy.base = base
        copy.appended = appended
        copy.deletedOverlay = deletedOverlay
        copy.overrides = overrides
        copy.liveCount = liveCount
        copy.root = root
        return copy
    }

    /// Only the path graph, metadata and raw totals are needed after the
    /// user selects a historical range. In particular, do not retain a
    /// generation of the identity table or the clone projection.
    func copyForHistoricalSizes() -> IndexStore {
        let copy = copyForReadingMetadata()
        copy.coverage = coverage
        copy.parentOverrides = parentOverrides
        copy.totalsOverrides = totalsOverrides
        copy.firstChildByParent = firstChildByParent
        copy.firstChildOfOtherRows = firstChildOfOtherRows
        copy.nextSiblings = nextSiblings
        copy.revision = revision
        return copy
    }

    func copyForSnapshot(includingEstimates: Bool = false) -> IndexStore {
        let copy = copyForHistoricalSizes()
        copy.changedColumns = changedColumns
        copy.savedIdentityWinners = savedIdentityWinners
        copy.identityToID = identityToID.copy()
        copy.allocationProbeRows = allocationProbeRows
        copy.allocationProbeBaseCursor = allocationProbeBaseCursor
        copy.lastEventID = lastEventID
        copy.lastCalibrationDate = lastCalibrationDate
        if includingEstimates {
            copy.frozenProjection = projection
            copy.projectionRevision = projectionRevision
        }
        return copy
    }

    var rootID: UInt32 { root }
    var baseCount: Int { base?.recordCount ?? 0 }
    var overlayCount: Int { appended.count }
    var count: Int { baseCount + appended.count }
    var liveRecordIDs: [Int] { (0..<count).filter { isLive(UInt32($0)) } }
    public var recordCount: Int { liveCount }

    func forEachDeletedSnapshotRow(_ body: (Int) -> Void) {
        for row in deletedOverlay { body(Int(row)) }
        let firstAppendedRow = baseCount
        appended.deleted.withUnsafeBufferPointer { deleted in
            for row in deleted.indices where deleted[row] != 0 { body(firstAppendedRow + row) }
        }
    }

    func mappedSnapshotRows() -> MappedSnapshotRows? {
        guard let base else { return nil }
        // An ordinary write changes cold attributes, not the parent, kind,
        // identity or name length. Compare against the resident columns so
        // those blocks can stay compressed all the way through a checkpoint.
        var structural = deletedOverlay.union(parentOverrides.keys)
        for (id, record) in overrides {
            if base.value(.fileIDs, id, as: UInt64.self) != record.identity.fileID ||
                base.value(.deviceIDs, id, as: Int32.self) != record.identity.deviceID ||
                base.value(.kinds, id, as: UInt8.self) != record.kind.rawValue ||
                base.value(.nameLengths, id, as: UInt32.self) != record.nameBytes.count {
                structural.insert(id)
            }
        }

        func spans(changed: Set<UInt32>, coordinate: (Int) -> Int, include: (UInt32) -> Bool) -> [MappedSnapshotRows.Span] {
            var start = 0
            var result: [MappedSnapshotRows.Span] = []
            for id in changed.sorted() {
                let end = coordinate(Int(id))
                if start < end { result.append(.unchanged(start..<end)) }
                if !deletedOverlay.contains(id) && include(id) { result.append(.materialized(id)) }
                start = coordinate(Int(id) + 1)
            }
            let end = coordinate(base.recordCount)
            if start < end { result.append(.unchanged(start..<end)) }
            return result
        }

        func isDirectory(_ id: UInt32) -> Bool {
            value(.kinds, id, as: UInt8.self) == ItemKind.directory.rawValue
        }

        let residentRows = spans(changed: structural, coordinate: { $0 }, include: { _ in true })
        let changed = structural.union(overrides.keys)
        let rows = changed.count == structural.count ? residentRows
            : spans(changed: changed, coordinate: { $0 }, include: { _ in true })
        let directories = spans(changed: structural.union(totalsOverrides.keys),
                                coordinate: base.directoryRanks.rank(before:), include: isDirectory)
        let appendedRows = appended.deleted.withUnsafeBufferPointer { deleted in
            deleted.indices.compactMap { deleted[$0] == 0 ? UInt32(base.recordCount + $0) : nil }
        }
        return MappedSnapshotRows(base: base, rows: rows, residentRows: residentRows,
                                  changedColumns: changedColumns, directories: directories,
                                  appendedRows: appendedRows, appendedDirectories: appendedRows.filter(isDirectory))
    }

    func snapshotNameLength(_ id: UInt32) -> UInt32 {
        if let override = overrides[id] { return UInt32(override.nameBytes.count) }
        return value(.nameLengths, id, as: UInt32.self)
    }

    func withSnapshotParentIDs<R>(_ body: ((Int) -> Int32) throws -> R) rethrows -> R {
        try appended.parents.withUnsafeBufferPointer { appendedParents in
            guard let base else { return try body { appendedParents[$0] } }
            return try base.withParentColumn { baseParents in
                let baseCount = base.recordCount
                let overrides = parentOverrides
                return try body { row in
                    if row >= baseCount { return appendedParents[row - baseCount] }
                    return overrides[UInt32(row)] ?? Int32(bitPattern: UInt32(baseParents[row]))
                }
            }
        }
    }

    /// Describes the columns that can be written as-is in a freshly built index.
    /// A rename can leave a hole in the name arena without creating deleted rows.
    func denseSnapshotLayout() -> DenseSnapshotLayout? {
        guard base == nil, liveCount == appended.count else { return nil }
        var nameBytes = 0
        var packedNames = true
        for row in appended.parents.indices {
            packedNames = packedNames && appended.nameOffsets[row] == nameBytes
            nameBytes += Int(appended.nameLengths[row])
        }
        let directoryCount = appended.kindsChanged
            ? appended.kinds.reduce(into: 0) { count, kind in
                if kind == ItemKind.directory.rawValue { count += 1 }
            }
            : appended.totalIndices.directoryCount
        let totalCounts = [
            appended.logicalTotals.count, appended.allocatedTotals.count, appended.fileCounts.count,
            appended.directoryCounts.count, appended.uniqueAllocatedTotals.count, appended.freeableTotals.count
        ]
        return DenseSnapshotLayout(nameBytes: nameBytes, directoryCount: directoryCount,
                                   packedNames: packedNames && nameBytes == appended.names.count,
                                   packedTotals: !appended.kindsChanged && totalCounts.allSatisfy { $0 == directoryCount })
    }

    func withDenseSnapshotColumn(
        _ column: BinaryColumn, layout: DenseSnapshotLayout,
        _ body: (UnsafeRawBufferPointer) throws -> Void
    ) rethrows -> Bool {
        switch column {
        case .names where layout.packedNames: try appended.names.withUnsafeBytes(body)
        case .nameLengths: try appended.nameLengths.writeValues(body)
        case .parents: try appended.parents.withUnsafeBytes(body)
        case .deviceIDs: try appended.devices.writeValues(\.logical, body)
        case .physicalDeviceIDs: try appended.devices.writeValues(\.physical, body)
        case .fileIDs: try appended.inodes.reference.withUnsafeBytes(body)
        case .cloneIDs: try appended.inodes.writeDifferences(body)
        case .kinds: try appended.kinds.withUnsafeBytes(body)
        case .logicalSizes: try appended.logicalSizes.withUnsafeBytes(body)
        case .allocatedSizes: try appended.allocations.reference.withUnsafeBytes(body)
        case .dataAllocatedSizes: try appended.allocations.writeDifferences(body)
        case .linkCounts: try appended.linkCounts.writeValues(body)
        case .cloneReferenceCounts: try appended.cloneReferenceCounts.writeValues(body)
        case .flags: try appended.flags.withUnsafeBytes(body)
        case .extendedFlags: try appended.extendedFlags.writeValues(body)
        case .modificationSeconds: try appended.modificationSeconds.writeValues(body)
        case .modificationNanoseconds: try appended.modificationNanoseconds.writeValues(body)
        case .logicalTotals where layout.packedTotals: try appended.logicalTotals.withUnsafeBytes(body)
        case .allocatedTotals where layout.packedTotals: try appended.allocatedTotals.withUnsafeBytes(body)
        case .fileCounts where layout.packedTotals: try appended.fileCounts.withUnsafeBytes(body)
        case .directoryCounts where layout.packedTotals: try appended.directoryCounts.withUnsafeBytes(body)
        case .uniqueAllocatedTotals where layout.packedTotals: try appended.uniqueAllocatedTotals.withUnsafeBytes(body)
        case .freeableTotals where layout.packedTotals: try appended.freeableTotals.withUnsafeBytes(body)
        default: return false
        }
        return true
    }

    /// Supplies on-disk scalar values for a snapshot column. The reader is
    /// confined to the writer and lives only for the duration of one column.
    func snapshotColumnValues<T>(_ column: BinaryColumn, as type: T.Type) -> (UInt32) -> T {
        let readStored = column.loadsAtOpen ? nil : base?.sequentialStoredValues(column, as: type)
        if let reference = column.xorReference {
            let baseCount = baseCount
            return { id in
                if let readStored, id < baseCount, self.overrides[id] == nil {
                    return readStored(id)
                }
                return (self.value(column, id, as: UInt64.self) ^ self.value(reference, id, as: UInt64.self)) as! T
            }
        }
        return { self.value(column, $0, as: type, readStored: readStored) }
    }

    public var mappedByteCount: Int { base?.byteCount ?? 0 }
    public var overlayRecordCount: Int { appended.count }
    public var overlayMutationCount: Int {
        appended.count + deletedOverlay.count + overrides.count + parentOverrides.count + totalsOverrides.count
    }

    public func forEachRecord(_ body: (FileMetadata) throws -> Void) rethrows {
        for rawID in 0..<count {
            let id = UInt32(rawID)
            if isLive(id) {
                try body(metadata(id))
            }
        }
    }

    public var records: [String: FileMetadata] {
        var result: [String: FileMetadata] = [:]
        for id in liveRecordIDs {
            let record = metadata(UInt32(id))
            result[record.path] = record
        }
        return result
    }

    public var orderedRecords: [FileMetadata] {
        liveRecordIDs.map { metadata(UInt32($0)) }.sorted { $0.path < $1.path }
    }

    public var totals: [String: DirectoryTotals] {
        var result: [String: DirectoryTotals] = [:]
        for id in liveRecordIDs where value(.kinds, UInt32(id), as: UInt8.self) == ItemKind.directory.rawValue {
            result[path(of: UInt32(id))] = totals(of: UInt32(id))
        }
        return result
    }

    public var children: [String: Set<String>] {
        var result: [String: Set<String>] = [:]
        for id in liveRecordIDs {
            let parent = value(.parents, UInt32(id), as: Int32.self)
            guard parent >= 0 else { continue }
            result[path(of: UInt32(parent)), default: []].insert(path(of: UInt32(id)))
        }
        return result
    }

    public var identityToPath: [FileIdentity: String] {
        var result: [FileIdentity: String] = [:]
        identityToID.forEach(identityAt: identity(at:)) { identity, id in
            if isLive(id) {
                result[identity] = path(of: id)
            }
        }
        return result
    }

    public func record(at path: String) -> FileMetadata? {
        guard let id = id(for: path) else { return nil }
        return currentMetadata(id)
    }

    func indexedRecord(at path: String) -> FileMetadata? {
        guard let id = id(for: path) else { return nil }
        return metadata(id)
    }

    // Existing mapped checkpoints already contain the required columns. Read
    // them in chunks on demand so reopening an index does not scan the disk.
    func discoverAllocationProbeRows() -> Bool {
        guard allocationProbeBaseCursor < baseCount else { return true }
        let end = min(baseCount, allocationProbeBaseCursor + 65_536)
        let logical = snapshotColumnValues(.logicalSizes, as: UInt64.self)
        for raw in allocationProbeBaseCursor..<end {
            let id = UInt32(raw)
            let length = logical(id)
            guard length >= Self.minimumProbeSize, isLive(id),
                  value(.kinds, id, as: UInt8.self) == ItemKind.file.rawValue else { continue }
            let flags = value(.flags, id, as: UInt32.self)
            let extended = value(.extendedFlags, id, as: UInt64.self)
            let allocated = value(.allocatedSizes, id, as: UInt64.self)
            if Self.shouldProbe(kind: .file, logical: length, allocated: allocated, flags: flags, extended: extended) {
                allocationProbeRows.insert(id)
            }
        }
        allocationProbeBaseCursor = end
        return end == baseCount
    }

    func allocationProbeCandidates() -> [FileMetadata] {
        allocationProbeRows.map { metadata($0) }
    }

    private static let minimumProbeSize: UInt64 = 1_073_741_824

    private static func shouldProbe(kind: ItemKind, logical: UInt64, allocated: UInt64,
                                    flags: UInt32, extended: UInt64) -> Bool {
        guard kind == .file, logical >= minimumProbeSize,
              flags & (UInt32(SF_DATALESS) | UInt32(UF_COMPRESSED)) == 0 else { return false }
        return extended & UInt64(EF_IS_SPARSE) != 0
            || (logical > allocated && logical - allocated >= 256 * 1024 * 1024)
    }

    func calibrationCandidates(in range: Range<Int>, maximumRecords: Int64 = .max)
        -> [(metadata: FileMetadata, allocatedSize: Int64)] {
        range.compactMap { id in
            let id = UInt32(id)
            guard isLive(id), value(.kinds, id, as: UInt8.self) == ItemKind.directory.rawValue else { return nil }
            let totals = totals(of: id)
            guard totals.fileCount + totals.directoryCount <= maximumRecords else { return nil }
            return (metadata(id), totals.allocatedSize)
        }
    }

    public func totals(at path: String) -> DirectoryTotals? {
        guard let id = id(for: path), value(.kinds, id, as: UInt8.self) == ItemKind.directory.rawValue else { return nil }
        return currentTotals(id)
    }

    public func childPaths(of parent: UInt32) -> Set<String> {
        Set(childIDs(of: parent).filter { isLive($0) }.map { path(of: $0) })
    }

    public func childPaths(at path: String) -> Set<String> {
        guard let id = id(for: path) else { return [] }
        return childPaths(of: id)
    }

    /// Subdirectories with the number of rows in each subtree. Nil unless `path` is an indexed directory.
    func childDirectories(at path: String) -> [(name: String, records: Int)]? {
        guard let parent = id(for: path), value(.kinds, parent, as: UInt8.self) == ItemKind.directory.rawValue else { return nil }
        return childIDs(of: parent).compactMap { child in
            guard firstChildSlot(of: child) != nil, value(.kinds, child, as: UInt8.self) == ItemKind.directory.rawValue else { return nil }
            let totals = totals(of: child)
            return (name(of: child), Int(totals.fileCount + totals.directoryCount))
        }
    }

    func inspectionMetadata(_ row: UInt32, parent: String, name: String? = nil) -> FileMetadata {
        metadata(row, path: PathRules.join(parent, name ?? self.name(of: row)))
    }

    /// The controller validates the revision and mapped generation before each slice.
    func compareInspection(_ inspection: inout DirectoryInspection) -> Bool {
        guard let parent = id(for: inspection.directory.path) else { return false }
        var child = inspection.next ?? firstChild(of: parent)
        for _ in 0..<256 {
            guard child >= 0 else { break }
            let row = UInt32(child)
            child = nextSiblings[Int(row)]
            if isLive(row), !inspection.compare(row, name: name(of: row), store: self) { return false }
        }
        inspection.next = child
        return child >= 0 || inspection.finish(store: self)
    }

    func changedChildNames(at path: String, listing: [String: UInt64], limit: Int) -> [String]? {
        guard let parent = id(for: path) else { return nil }
        // A warm lookup already has the decoded names. Only a new name
        // requires another pass to find additions. Ambiguous rows use the
        // sibling-order comparison below.
        if let cached = childLookupCache[parent], !cached.hasDuplicateNames {
            guard cached.rows.count <= IndexController.maximumBrowsedDirectoryEntries else { return nil }
            var matchedNames = 0
            var changes: [String] = []
            for (name, id) in cached.rows {
                if let inode = listing[name] {
                    matchedNames += 1
                    if inode == value(.fileIDs, id, as: UInt64.self) { continue }
                }
                changes.append(name)
                if changes.count > limit { return nil }
            }
            guard listing.count - matchedNames <= limit - changes.count else { return nil }
            if matchedNames < listing.count {
                for name in listing.keys where cached.rows[name] == nil { changes.append(name) }
            }
            return changes
        }
        var remaining = listing
        var changes: [String] = []
        var child = firstChild(of: parent)
        var visited = 0
        while child >= 0 {
            guard visited < IndexController.maximumBrowsedDirectoryEntries else { return nil }
            visited += 1
            let id = UInt32(child)
            if isLive(id) {
                let name = name(of: id)
                if remaining.removeValue(forKey: name) != value(.fileIDs, id, as: UInt64.self) {
                    changes.append(name)
                    if changes.count > limit { return nil }
                }
            }
            child = nextSiblings[Int(id)]
        }
        guard remaining.count <= limit - changes.count else { return nil }
        changes.append(contentsOf: remaining.keys)
        return changes
    }

    /// Call within the same store read that produced the rows. An overlapping
    /// or cancelled refresh can supersede a token; the next reader falls back.
    public func trackDirectoryPage(at path: String) -> DirectoryPageToken {
        let token = DirectoryPageToken(path: path)
        directoryPage = token
        return token
    }

    public func directoryRowChanges(at path: String, since token: DirectoryPageToken)
        -> (paths: Set<String>, rows: [SearchResult])? {
        guard directoryPage === token, token.path == path, token.valid else { return nil }
        let affected = token.affected
        let rows: [SearchResult] = affected.compactMap { child in
            guard let id = id(for: child) else { return nil }
            let record = currentMetadata(id, path: child)
            return SearchResult(metadata: record, totals: record.kind == .directory ? currentTotals(id) : nil)
        }
        return (affected, rows)
    }

    /// Count indexed immediate children without allocating a listing or
    /// decoding child names, sizes, timestamps or descendant records.
    package func directEntryCount(at path: String) -> Int {
        guard let parent = activityRoot(at: path) else { return 0 }
        var child = firstChild(of: parent.id)
        var total = 0
        while child >= 0 {
            let id = UInt32(child)
            if isLive(id) { total += 1 }
            child = nextSiblings[Int(id)]
        }
        return total
    }

    public func directoryContents(at path: String) -> [SearchResult] {
        directoryContents(at: path, isCancelled: { false }) ?? []
    }

    package func historicalDirectorySizes(at path: String) -> [String: Int64] {
        guard let parent = id(for: path),
              value(.kinds, parent, as: UInt8.self) == ItemKind.directory.rawValue else { return [:] }
        var sizes = [path: totals(of: parent).allocatedSize]
        var next = firstChild(of: parent)
        while next >= 0 {
            if Task.isCancelled { return [:] }
            let child = UInt32(next)
            next = nextSiblings[Int(next)]
            if isLive(child), value(.kinds, child, as: UInt8.self) == ItemKind.directory.rawValue {
                sizes[PathRules.join(path, name(of: child))] = totals(of: child).allocatedSize
            }
        }
        return sizes
    }

    /// Intersect the selected history with a single index revision. A missing
    /// parent rules out the entire subtree. The direct children already have
    /// sizes on the historical page, including its missing-detail decisions.
    func historicalDescendantSizes(in tree: HistoricalChangeTree, limit: Int) throws -> [String: Int64]? {
        guard let start = id(for: tree.directory) else { return [:] }
        var sizes = [String: Int64]()
        var stack = [(HistoricalChangeTree.ID(0), start, tree.directory)]
        var visited = 0
        while let (id, parent, path) = stack.popLast() {
            if sizes.count >= limit { return nil }
            try tree.forEachChild(of: id) { child, row in
                guard sizes.count < limit else { return }
                visited += 1
                if visited.isMultiple(of: 512) { try Task.checkCancellation() }
                guard row.directory, id != 0 || row.first >= 0,
                      let live = childID(named: tree.component(child), parent: parent), isLive(live),
                      value(.kinds, live, as: UInt8.self) == ItemKind.directory.rawValue else { return }
                let full = tree.path(child, under: path)
                if id != 0 { sizes[full] = value(.allocatedTotals, live, as: Int64.self) }
                if row.first >= 0 { stack.append((child, live, full)) }
            }
        }
        return sizes.count >= limit ? nil : sizes
    }

    // Never let a partial listing become a tracked page.
    package func directoryContents(at path: String, isCancelled: () -> Bool) -> [SearchResult]? {
        guard !isCancelled() else { return nil }
        guard let id = id(for: path),
              value(.kinds, id, as: UInt8.self) == ItemKind.directory.rawValue else { return [] }
        let parentPath = self.path(of: id)
        var results: [SearchResult] = []
        let children = childIDs(of: id)
        results.reserveCapacity(children.count)
        for child in children where isLive(child) {
            if results.count.isMultiple(of: 256), isCancelled() { return nil }
            let childPath = PathRules.join(parentPath, name(of: child))
            let record = currentMetadata(child, path: childPath)
            results.append(SearchResult(metadata: record, totals: record.kind == .directory ? currentTotals(child) : nil))
        }
        return results
    }

    public func replaceAll(_ newRecords: [FileMetadata]) {
        beginReplaceAll(publishingPartialTotals: false)
        appended.reserveCapacity(newRecords.count)
        reserveIdentities(newRecords.count)
        firstChildByParent.reserveCapacity(min(newRecords.count, 10_000))
        nextSiblings.reserveCapacity(newRecords.count)
        var remaining = newRecords
        while !remaining.isEmpty {
            var deferred: [FileMetadata] = []
            for record in remaining where !appendInitial(record) {
                deferred.append(record)
            }
            if deferred.count == remaining.count { break }
            remaining = deferred
        }
        finishReplaceAll()
    }

    /// When partial totals are disabled, directory totals are complete after
    /// `finishReplaceAll()` rolls up the scanned tree.
    public func beginReplaceAll(publishingPartialTotals: Bool = true) {
        resetCloneRows()
        sharedAllocation = nil
        publishesPartialTotals = publishingPartialTotals
        directoryPage = nil
        cleanDeferredDirectories = []
        releaseNameSearchResources()
        saveChanges?.valid = false
        comparisonChanges?.valid = false
        checkpointJournal = nil
        base = nil
        appended.removeAll()
        deletedOverlay.removeAll()
        overrides.removeAll()
        changedColumns.removeAll()
        savedIdentityWinners = nil
        parentOverrides.removeAll()
        totalsOverrides.removeAll()
        firstChildByParent.removeAll()
        firstChildOfOtherRows.removeAll()
        nextSiblings = SiblingLinks()
        identityToID = IdentityIndex()
        liveCount = 0
        allocationProbeRows.removeAll()
        allocationProbeBaseCursor = 0
        clearLookupCaches()
        initialDirectoryIDs.removeAll()
        peakScanDirectoryPaths = 0
        lastCalibrationDate = nil
        root = 0
    }

    @discardableResult
    public func appendInitial(_ record: FileMetadata) -> Bool {
        sharedAllocation = nil
        resetCloneRows()
        directoryPage = nil
        structuredSearch = nil
        cleanDeferredDirectories = []
        checkpointJournal = nil
        saveChanges?.valid = false
        comparisonChanges?.valid = false
        guard PathRules.contains(record.path, under: rootPath) else { return false }
        let parentID: Int32
        if record.path == rootPath {
            parentID = -1
        } else {
            guard let parentPath = PathRules.parent(of: record.path),
                  let parent = initialDirectoryIDs[parentPath] else { return false }
            parentID = Int32(parent)
        }
        let id = append(record, parent: parentID)
        if record.kind == .directory {
            initialDirectoryIDs[record.path] = id
        }
        let contribution: DirectoryTotals = record.kind == .directory ? .directory : .file(record)
        if publishesPartialTotals {
            propagate(contribution, from: id)
        } else if parentID >= 0 {
            let parent = UInt32(parentID)
            setTotals(totals(of: parent) + contribution, for: parent)
        }
        return true
    }

    public func appendInitialBatch(_ records: [FileMetadata]) {
        let required = appended.count + records.count
        if appended.parents.capacity < required {
            appended.reserveCapacity(max(required, max(1024, appended.parents.capacity * 2)))
        }
        if identityToID.count * 2 < required {
            reserveIdentities(required * 2)
        }
        for record in records {
            _ = appendInitial(record)
        }
    }

    public func appendInitialBatch(_ batch: SHRecordBatch, parentPath: String) {
        guard let parent = initialDirectoryIDs[parentPath] else { return }
        appendInitialBatch(batch, parent: parent, parentPath: parentPath)
    }

    func appendInitialScanRoot(_ record: FileMetadata, estimatedRows: Int, indexIdentities: Bool = true) {
        precondition(count == 0 && record.path == rootPath && record.kind == .directory)
        if estimatedRows > 0 {
            appended.reserveCapacity(estimatedRows, nameBytes: estimatedRows * 24)
            appended.reserveDirectoryTotals(estimatedRows / 4)
            appended.inodes.beginBulkAppend(estimatedCount: estimatedRows)
            appended.allocations.beginBulkAppend(estimatedCount: estimatedRows)
            firstChildByParent.reserveCapacity(estimatedRows / 4)
            nextSiblings.reserveCapacity(estimatedRows)
            if indexIdentities {
                // IdentityIndex grows at a 70% load factor.
                reserveIdentities((estimatedRows * 10 + 6) / 7)
            }
        }
        _ = append(record, parent: -1)
    }

    func appendInitialIndexedBatch(_ batch: SHRecordBatch, parent: UInt32, indexIdentities: Bool = true) -> UInt32 {
        let firstRow = UInt32(count)
        prepareInitialBatch(for: batch.count, indexIdentities: indexIdentities)
        guard batch.count > 0, let records = batch.records, let names = batch.names else { return firstRow }

        // The scanner validates the records and packs the retained names. Row
        // and name offsets can be translated directly into the index.
        let nameStart = UInt32(appended.names.count)
        appended.names.append(contentsOf: UnsafeBufferPointer(start: names, count: batch.namesCount))
        let parentSlot = firstChildSlot(of: parent)
        var previousChild = firstChild(of: parent, slot: parentSlot)
        var contribution = DirectoryTotals.zero
        for index in 0..<batch.count {
            let record = records[index]
            let id = firstRow + UInt32(index)
            let nameBytes = UnsafeBufferPointer(start: names.advanced(by: Int(record.nameOffset)), count: Int(record.nameLength))
            let fields = RecordFields(record, nameBytes: nameBytes)
            appendColumns(fields, parent: Int32(parent), nameOffset: nameStart + record.nameOffset)
            nextSiblings.append(previousChild)
            previousChild = Int32(id)
            prependCachedChild(id, parent: parent, nameBytes: nameBytes)
            contribution = contribution + initialContribution(for: fields)
        }
        setFirstChild(previousChild, of: parent, slot: parentSlot)
        liveCount += batch.count
        if indexIdentities { identityToID.set(firstRow..<UInt32(count), identityAt: identity(at:)) }
        finishInitialBatch(contribution, parent: parent)
        return firstRow
    }

    private func prepareInitialBatch(for recordCount: Int, indexIdentities: Bool = true) {
        directoryPage = nil
        cleanDeferredDirectories = []
        checkpointJournal = nil
        saveChanges?.valid = false
        comparisonChanges?.valid = false
        guard recordCount > 0 else { return }
        // A scan can defer inserting identities until it finishes. A
        // checkpoint in between must rebuild the table from the new base.
        if !indexIdentities { savedIdentityWinners = nil }
        let required = appended.count + recordCount
        if appended.parents.capacity < required {
            appended.reserveCapacity(max(required, max(1024, appended.parents.capacity * 2)))
        }
        if indexIdentities && identityToID.count * 2 < required {
            reserveIdentities(required * 2)
        }
    }

    private func appendInitialBatch(_ batch: SHRecordBatch, parent: UInt32, parentPath: String) {
        prepareInitialBatch(for: batch.count)
        guard batch.count > 0, let records = batch.records, let names = batch.names else { return }
        let parentID = Int32(parent)
        var contribution = DirectoryTotals.zero
        for index in 0..<batch.count {
            let record = records[index]
            guard record.error == 0 else { continue }
            let nameBytes = UnsafeBufferPointer(
                start: names.advanced(by: Int(record.nameOffset)),
                count: Int(record.nameLength)
            )
            let fields = RecordFields(record, nameBytes: nameBytes)
            let id = append(fields, parent: parentID)
            if fields.kind == .directory {
                let path = PathRules.join(parentPath, String(decoding: nameBytes, as: UTF8.self))
                initialDirectoryIDs[path] = id
            }
            contribution = contribution + initialContribution(for: fields)
        }
        peakScanDirectoryPaths = max(peakScanDirectoryPaths, initialDirectoryIDs.count)
        finishInitialBatch(contribution, parent: parent)
    }

    private func initialContribution(for fields: RecordFields) -> DirectoryTotals {
        guard fields.kind != .directory else { return .directory }
        return .file(kind: fields.kind, logicalSize: fields.logicalSize, allocatedSize: fields.allocatedSize,
                     linkCount: fields.linkCount, cloneReferenceCount: fields.cloneReferenceCount,
                     extendedFlags: fields.extendedFlags)
    }

    private func finishInitialBatch(_ contribution: DirectoryTotals, parent: UInt32) {
        setTotals(totals(of: parent) + contribution, for: parent)
        if publishesPartialTotals { propagate(contribution, from: parent) }
        activeSearch = nil
        structuredSearch = nil
        revision &+= 1
    }

    /// Only the scan writer uses the mapping. Once the last batch for this
    /// directory has returned, descendants use their own mappings.
    public func finishScanningDirectory(_ path: String) {
        initialDirectoryIDs.removeValue(forKey: path)
    }

    public func finishReplaceAll() {
        appended.inodes.finishBulkAppend()
        appended.allocations.finishBulkAppend()
        if !publishesPartialTotals {
            appended.rollUpDirectoryTotals()
            publishesPartialTotals = true
        }
        initialDirectoryIDs.removeAll()
        structuredSearch = nil
        lastCalibrationDate = Date()
        revision &+= 1
    }

    func finishScanRebuildingIdentities() {
        finishReplaceAll()
        identityToID.set(0..<UInt32(count), identityAt: identity(at:))
    }

    public func recordScanCoverage(excludedPaths: Set<String>, issues: [ScanIssue], since eventID: UInt64) {
        coverage.excludedPaths = excludedPaths
        coverage.retryPaths = Dictionary(issues.map { ($0.path, $0.code) }, uniquingKeysWith: { _, latest in latest })
        if lastEventID != eventID {
            lastEventID = eventID
            revision &+= 1
        }
    }

    // An explicit checkpoint or shutdown during an unresolved stream loss
    // must take the existing zero-cursor startup recovery path on reopen.
    func invalidateEventCursor() {
        guard lastEventID != 0 else { return }
        lastEventID = 0
        revision &+= 1
    }

    public func setLastEventID(_ eventID: UInt64) {
        lastEventID = max(lastEventID, eventID)
    }

    /// Moves the checkpoint back in front of events that still have to be replayed.
    func limitEventCursor(to eventID: UInt64) {
        guard eventID < lastEventID else { return }
        lastEventID = eventID
        revision &+= 1
    }

    // The compressed base has a small per-column block cache. Interleaved
    // directory changes can evict a block before its next row is read. Gather
    // immutable rows in storage order without reordering any mutations.
    struct PreparedUpdates {
        fileprivate let base: MappedBinaryBase?
        fileprivate let rows: [UInt32: FileMetadata]
        fileprivate let sourceNames: [UInt32: String]
        fileprivate let predecessors: [UInt32: UInt32]

        func moveHints() -> MoveHints? {
            MoveHints(predecessors, base: base)
        }
    }

    // One writer turn only. Prepared rows can be shared by snapshots;
    // updating this separate table never mutates a reader's preparation.
    final class MoveHints {
        fileprivate var preceding: [UInt32: UInt32]
        fileprivate let base: MappedBinaryBase?
        fileprivate init?(_ preceding: [UInt32: UInt32], base: MappedBinaryBase?) {
            guard !preceding.isEmpty else { return nil }
            self.base = base
            self.preceding = preceding
        }
    }

    private func replayMoveHints(_ window: some Collection<SaveChanges.Mutation>) -> MoveHints? {
        guard window.count >= 8 else { return nil }
        var sources = [UInt32]()
        for case .move(let path, _) in window {
            if let source = id(for: path) { sources.append(source) }
        }
        return MoveHints(siblingPredecessors(sources), base: base)
    }

    private static let preparedRowLimit = 4096
    private static let listingRowLimit = 8192
    private static let comparisonWindow = 1024

    private func comparisonMetadata(_ id: UInt32, path: String) -> FileMetadata {
        guard id < baseCount, overrides[id] == nil else { return metadata(id, path: path) }
        if let saved = recentComparisons[id] ?? priorComparisons[id] {
            return saved.replacing(path: path)
        }
        let item = metadata(id, path: path)
        if recentComparisons.count == Self.comparisonWindow {
            priorComparisons = recentComparisons
            recentComparisons = [:]
        }
        recentComparisons[id] = item.replacing(path: "")
        return item
    }

    // Direct events are gathered in storage order. Their parents are visited
    // separately in set order, which can thrash the same compressed columns.
    // Warm only the immutable rows. The actual stat and live lookup stay in order.
    func prepareParentComparisons(_ paths: Set<String>) {
        guard base != nil, paths.count >= 32, paths.count <= Self.comparisonWindow else { return }
        var rows: [UInt32] = []
        for path in paths {
            guard let id = id(for: path), id < baseCount, overrides[id] == nil,
                  recentComparisons[id] == nil, priorComparisons[id] == nil else { continue }
            rows.append(id)
        }
        guard rows.count >= 32 else { return }
        for id in rows.sorted() { _ = comparisonMetadata(id, path: "") }
    }

    func prepareUpdates<Batch: Collection>(_ batch: Batch, parent: UInt32? = nil, movingFiles: Bool = false,
                                           record: (Batch.Element) -> FileMetadata?) -> PreparedUpdates? {
        guard batch.count >= 32, base != nil || movingFiles else { return nil }
        let limit = parent == nil ? Self.preparedRowLimit : Self.listingRowLimit
        var ids = Set<UInt32>()
        ids.reserveCapacity(min(batch.count, limit))
        var moves = Set<UInt32>()
        var lastParent: EventParent?
        // Event order interleaves siblings. Reuse successful resolutions
        // only during this read-only pass, never after the first mutation.
        var parents = [String: EventParent]()
        for element in batch {
            guard let item = record(element) else { continue }
            let row: UInt32?
            if let parent {
                guard let child = childID(named: item.name, parent: parent) else { continue }
                row = child
            } else {
                // Atomic replacement changes the inode, but applying the event
                // still needs the old row at the destination path. Resolve
                // sibling hints once while this pass is strictly read-only.
                if item.path != rootPath, let path = PathRules.parentOfNormalizedPath(item.path) {
                    if path != lastParent?.path {
                        if let known = parents[path] {
                            lastParent = known
                        } else {
                            lastParent = eventParent(path)
                            if let lastParent, parents.count < Self.comparisonWindow { parents[path] = lastParent }
                        }
                    }
                    row = lastParent.flatMap { childID(named: item.name, parent: $0.id) }
                } else {
                    row = id(for: item.path)
                }
            }
            guard let id = row ?? existingMoveSource(for: item) else { continue }
            // Appended and already-renamed rows still need to be unlinked.
            // Hints are checked against the live sibling chain in unlink().
            if row == nil, moves.count < limit { moves.insert(id) }
            guard id < baseCount, overrides[id] == nil else { continue }
            ids.insert(id)
            if ids.count == limit { break }
        }
        guard ids.count >= 32 || moves.count >= 8 else { return nil }
        // A sequential listing would evict the working set of direct events.
        let cacheComparisons = parent == nil && batch.count <= Self.comparisonWindow * 2
        var rows: [UInt32: FileMetadata] = [:]
        var sourceNames: [UInt32: String] = [:]
        rows.reserveCapacity(ids.count)
        for id in ids.sorted() {
            if moves.contains(id) { sourceNames[id] = name(of: id) }
            rows[id] = cacheComparisons ? comparisonMetadata(id, path: "") : metadata(id, path: "")
        }
        return PreparedUpdates(base: base, rows: rows, sourceNames: sourceNames,
                               predecessors: siblingPredecessors(moves))
    }

    struct EventParent {
        fileprivate let path: String
        fileprivate let id: UInt32
    }

    private func eventParent(_ path: String) -> EventParent? {
        guard let id = id(for: path), value(.kinds, id, as: UInt8.self) == ItemKind.directory.rawValue else { return nil }
        return EventParent(path: path, id: id)
    }

    // Consecutive direct children cannot replace their own parent. Discard the
    // hint as soon as the ordered event pass leaves this directory.
    func applyEvent(_ item: FileMetadata, parentPath: String?, siblings: inout EventParent?,
                    previous: PreparedUpdates?, moves: MoveHints? = nil) -> Bool {
        guard let path = parentPath, item.path != rootPath else {
            siblings = nil
            return apply(item, previous: previous)
        }
        if siblings?.path != path { siblings = eventParent(path) }
        guard let parent = siblings?.id else { return apply(item, previous: previous) }
        if let child = childID(named: item.name, parent: parent) {
            return apply(item, at: child, previous: previous, cacheComparison: true)
        }
        return applyMissing(item, parent: parent, previous: previous, moves: moves)
    }

    @discardableResult
    public func apply(_ metadata: FileMetadata) -> Bool {
        apply(metadata, previous: nil)
    }

    func apply(_ metadata: FileMetadata, previous: PreparedUpdates?) -> Bool {
        guard PathRules.contains(metadata.path, under: rootPath) else { return false }
        if let id = id(for: metadata.path) {
            return apply(metadata, at: id, previous: previous, cacheComparison: true)
        }

        return applyMissing(metadata, parent: nil, previous: previous)
    }

    // A complete listing has already resolved its parent and checked the live
    // child lookup. Still honor identity moves before appending a missing row.
    private func applyMissing(_ metadata: FileMetadata, parent: UInt32?, previous: PreparedUpdates? = nil,
                              moves: MoveHints? = nil) -> Bool {
        let previousID = existingMoveSource(for: metadata)
        if let previousID, isLive(previousID) {
            // A parent may have moved since preparation. Only the unmodified
            // leaf name is stable, and move still resolves both paths live.
            let sourceName = previous?.base === base && overrides[previousID] == nil
                ? previous?.sourceNames[previousID] : nil
            let previousPath = path(of: previousID, leafName: sourceName)
            if previousPath != metadata.path {
                return move(from: previousPath, to: metadata.path, metadata: metadata, previous: previous, moves: moves)
            }
        }
        if let parent {
            let parentID = Int32(parent)
            propagate(appendInsertion(metadata, parent: parentID), including: parentID)
            return true
        }
        return insert(metadata)
    }

    private func existingMoveSource(for metadata: FileMetadata) -> UInt32? {
        guard metadata.kind == .directory || metadata.linkCount == 1, let id = identityID(for: metadata.identity),
              // Some volumes reuse file IDs. A directory row cannot become a file.
              value(.kinds, id, as: UInt8.self) == metadata.kind.rawValue else { return nil }
        return id
    }

    @discardableResult
    private func apply(_ metadata: FileMetadata, at id: UInt32, previous batch: PreparedUpdates? = nil,
                       cacheComparison: Bool = false, changedFrom: FileMetadata? = nil,
                       preparedRow: FileMetadata? = nil) -> Bool {
        // Resolve the live path first. A move, hard link, earlier update or
        // base replacement can make an identity hint inapplicable.
        let previous: FileMetadata
        if let changedFrom {
            previous = changedFrom
        } else if let preparedRow, overrides[id] == nil {
            previous = preparedRow.replacing(path: metadata.path)
        } else if let batch, batch.base === base, overrides[id] == nil, let cached = batch.rows[id] {
            previous = cached.replacing(path: metadata.path)
        } else if cacheComparison {
            previous = comparisonMetadata(id, path: metadata.path)
        } else {
            previous = self.metadata(id, path: metadata.path)
        }
        if previous.kind != metadata.kind || (metadata.kind == .directory && previous.identity != metadata.identity) {
            remove(id)
            return insert(metadata)
        }
        if changedFrom == nil, previous.isSemanticallyEqual(to: metadata) {
            observeUnchangedReferences(metadata)
            return true
        }
        prepareSharedAllocation()
        let shared = previous.kind == .directory ? 0
            : max(possiblySharedAllocation(previous), possiblySharedAllocation(metadata))
        let disk = previous.kind == .directory ? nil : diskChange(from: previous, to: metadata)
        if previous.identity != metadata.identity, identityID(for: previous.identity) == id {
            removeIdentity(previous.identity)
        }
        // These updates change only the final metadata and additive totals
        // for one ordinary file.
        let checkpointMerge: SaveChanges.CheckpointMerge
        if metadata.kind == .directory {
            // This directory still has the same identity and children.
            checkpointMerge = .directoryUpdate
        } else if previous.isStandaloneFile, metadata.isStandaloneFile, previous.identity == metadata.identity,
                  previous.physicalDeviceID == metadata.physicalDeviceID,
                  previous.cloneID == metadata.cloneID {
            checkpointMerge = .fileUpdate
        } else {
            checkpointMerge = .barrier
        }
        recordMutation(.update(metadata), checkpointMerge: checkpointMerge)
        let current = previous.identity == metadata.identity ? identityID(for: metadata.identity) : nil
        if previous.kind == .file {
            cloneReferences?.remove(row: id, subtree: false, in: self)
            cloneReferences?.includeOriginal(of: metadata, excluding: id, in: self)
        }
        setMetadata(metadata, at: id, replacing: previous)
        if metadata.kind == .file {
            cloneReferences?.insert(metadata, row: id, in: self)
            finishCloneChanges()
        }
        if current != id {
            // A write to an earlier hard link changes the live lookup but
            // not the winner after reopening. Bound the saved corrections.
            if let current, let count = savedIdentityWinners?.count, count < 256 {
                if current > id {
                    let winner = max(current, savedIdentityWinners?[metadata.identity] ?? 0)
                    savedIdentityWinners?[metadata.identity] = winner
                }
            } else {
                savedIdentityWinners = nil
            }
            setIdentityID(id, for: metadata.identity)
        }
        if previous.kind != .directory {
            let delta = DirectoryTotals.file(metadata) - .file(previous)
            let possiblyShared = shared != 0 ? delta.allocatedSize : 0
            let duplicate = delta.allocatedSize - (disk ?? delta.allocatedSize)
            // A write during shutdown can reach FSEvents after HistoryDone.
            // Use the advancing modification time of the same file to keep
            // that allocation change out of the current live rate.
            if delta.allocatedSize != 0 || duplicate != 0, let activity, activityBatch == nil || activitySource == .live,
               previous.kind == .file, previous.identity == metadata.identity,
               (previous.modificationSeconds, previous.modificationNanoseconds) <
                   (metadata.modificationSeconds, metadata.modificationNanoseconds),
               activity.modificationPredatesSession(metadata) {
                activity.record([metadata.path: delta.allocatedSize], source: .replay,
                                possiblyShared: possiblyShared == 0 ? [:] : [metadata.path: possiblyShared],
                                duplicate: duplicate == 0 ? [:] : [metadata.path: duplicate])
            } else {
                noteActivity(metadata.path, delta.allocatedSize, disk: disk, possiblyShared: possiblyShared)
            }
            if delta != .zero { propagate(delta, from: id) }
        }
        revision &+= 1
        return true
    }

    @discardableResult
    public func insert(_ metadata: FileMetadata) -> Bool {
        let parentID: Int32
        if metadata.path == rootPath {
            parentID = -1
        } else {
            guard let parentPath = PathRules.parent(of: metadata.path),
                  let parent = id(for: parentPath),
                  value(.kinds, parent, as: UInt8.self) == ItemKind.directory.rawValue else { return false }
            parentID = Int32(parent)
        }
        propagate(appendInsertion(metadata, parent: parentID), including: parentID)
        return true
    }

    private func appendInsertion(_ metadata: FileMetadata, parent: Int32) -> DirectoryTotals {
        prepareSharedAllocation()
        let disk = diskChange(from: nil, to: metadata)
        recordMutation(.insert(metadata))
        cloneReferences?.includeOriginal(of: metadata, in: self)
        let id = append(metadata, parent: parent)
        cloneReferences?.insert(metadata, row: id, in: self)
        finishCloneChanges()
        if parent == -1 { root = id }
        let contribution: DirectoryTotals = metadata.kind == .directory ? .directory : .file(metadata)
        noteActivity(metadata.path, contribution.allocatedSize, disk: disk, possiblyShared: possiblySharedAllocation(metadata))
        revision &+= 1
        return contribution
    }

    @discardableResult
    public func remove(at path: String) -> Bool {
        guard let id = id(for: path) else { return false }
        return remove(id)
    }

    /// Walk each busy sibling chain once. Unlink checks the live link before
    /// using a hint, since earlier operations may have reordered siblings.
    private func siblingPredecessors(_ ids: some Collection<UInt32>) -> [UInt32: UInt32] {
        let threshold = 8
        guard ids.count >= threshold else { return [:] }
        var groups: [UInt32: [UInt32]] = [:]
        for id in ids {
            let parent = value(.parents, id, as: Int32.self)
            if parent >= 0 { groups[UInt32(parent), default: []].append(id) }
        }
        var predecessors: [UInt32: UInt32] = [:]
        for (parent, group) in groups where group.count >= threshold {
            var targets = Set(group)
            var previous: UInt32?
            var child = firstChild(of: parent)
            var remaining = count
            while child >= 0, !targets.isEmpty, remaining > 0 {
                let current = UInt32(child)
                if targets.remove(current) != nil { predecessors[current] = previous }
                previous = current
                child = nextSiblings[Int(current)]
                remaining -= 1
            }
        }
        return predecessors
    }

    /// Keep the original event order for activity, identity and save journals.
    func removeBatch(_ paths: [String], afterEach: () -> Void = {}) {
        guard paths.count >= 8 else {
            for path in paths {
                remove(at: path)
                afterEach()
            }
            return
        }
        let ids = paths.map { id(for: $0) }
        var predecessors = siblingPredecessors(ids.compactMap { $0 })
        for (path, candidate) in zip(paths, ids) {
            defer { afterEach() }
            // Removing an ancestor or a shadowing name can expose another row.
            guard let id = candidate, isLive(id) else {
                remove(at: path)
                continue
            }
            let previous = predecessors[id]
            let next = nextSiblings[Int(id)]
            if next >= 0, predecessors[UInt32(next)] == id { predecessors[UInt32(next)] = previous }
            remove(id, following: previous, path: path)
        }
    }

    @discardableResult
    private func remove(_ id: UInt32, following predecessor: UInt32? = nil, path: String? = nil,
                        prepared: FileMetadata? = nil) -> Bool {
        let existing: FileMetadata
        if let path, let prepared, overrides[id] == nil {
            existing = prepared.replacing(path: path)
        } else {
            existing = metadata(id, path: path)
        }
        let subtree = subtreeIDs(under: id)
        prepareSharedAllocation()
        recordMutation(.remove(existing.path), cost: subtree.count)
        let delta = existing.kind == .directory ? totals(of: id) : .file(existing)
        if existing.kind == .directory { noteBranch(id, at: existing.path, removing: subtree) }
        else {
            let shared = possiblySharedAllocation(existing)
            noteActivity(existing.path, -delta.allocatedSize, disk: diskChange(from: existing, to: nil), possiblyShared: -shared)
        }
        removeCachedName(existing.name, parent: value(.parents, id, as: Int32.self))
        // Only the subtree root has a surviving parent. Its descendants can
        // drop their links directly instead of scanning a shrinking sibling list.
        unlink(id, following: predecessor)
        let clones = (cloneReferences?.familyCount ?? 0) > 0 ? subtreeCloneReader(count: subtree.count) : nil
        for current in subtree {
            cloneReferences?.remove(row: current, subtree: current != id, in: self,
                                    existing: current == id ? existing : nil, readClone: clones)
            let identity = self.identity(at: current)
            if identityID(for: identity) == current {
                removeIdentity(identity)
            }
            invalidateActivityEdges(current)
            discardChildLookup(current)
            if !previousChildren.isEmpty { previousChildren[current] = nil }
            if !namedChildren.isEmpty { namedChildren[current] = nil }
            markDeleted(current)
            if current != id { nextSiblings[Int(current)] = -1 }
            overrides.removeValue(forKey: current)
            if let slot = firstChildSlot(of: current) {
                firstChildByParent[slot] = -1
                setTotals(.zero, for: current)
            } else if !firstChildOfOtherRows.isEmpty {
                firstChildOfOtherRows.removeValue(forKey: current)
            }
        }
        propagate(.zero - delta, from: id)
        finishCloneChanges()
        revision &+= 1
        return true
    }

    @discardableResult
    public func move(from oldPath: String, to newPath: String, metadata: FileMetadata) -> Bool {
        move(from: oldPath, to: newPath, metadata: metadata, previous: nil)
    }

    private func move(from oldPath: String, to newPath: String, metadata: FileMetadata,
                      previous: PreparedUpdates?, moves: MoveHints? = nil) -> Bool {
        guard oldPath != newPath,
              PathRules.contains(newPath, under: rootPath),
              !PathRules.contains(newPath, under: oldPath),
              let oldID = id(for: oldPath),
              let newParent = PathRules.parent(of: newPath),
              let parent = id(for: newParent),
              value(.kinds, parent, as: UInt8.self) == ItemKind.directory.rawValue else { return false }
        let parentID = Int32(parent)
        // A prepared row is keyed by its immutable ID, but the event path is
        // the destination. Use the current source for history and replay.
        let existing: FileMetadata
        if let previous, previous.base === base, overrides[oldID] == nil, let row = previous.rows[oldID] {
            existing = row.replacing(path: oldPath)
        } else {
            existing = self.metadata(oldID)
        }
        prepareSharedAllocation()
        let delta = existing.kind == .directory ? totals(of: oldID) : .file(existing)
        let ownsBatch = beginActivityBatch(source: .live)
        defer { finishActivityBatch(ownsBatch) }
        if existing.kind == .directory { noteBranch(oldID, at: oldPath, movedTo: newPath) }
        else {
            let inserted = DirectoryTotals.file(metadata)
            let shared = (possiblySharedAllocation(existing), possiblySharedAllocation(metadata))
            let disk = sharedAllocation?.move(.init(existing), to: .init(metadata), original: { originalMember($0, moving: oldID) })
            noteActivity(oldPath, -delta.allocatedSize, disk: disk.map { -$0.freed }, possiblyShared: -shared.0)
            noteActivity(newPath, inserted.allocatedSize, disk: disk?.added, possiblyShared: shared.1)
        }
        let previousParent = value(.parents, oldID, as: Int32.self)
        if existing.kind == .directory, !deniedRows.isEmpty {
            // Moving a directory changes the paths of live descendants too.
            deniedRows = deniedRows.filter { !PathRules.contains($0.key, under: oldPath) }
        }
        if previousParent != parentID {
            propagate(.zero - delta, from: oldID)
        }
        removeCachedName(existing.name, parent: previousParent)
        prependCachedChild(oldID, parent: parent, name: PathRules.name(of: newPath))
        savedIdentityWinners = nil
        // Removing a sibling changes the predecessor of the next source.
        // Keep its hint current instead of walking the same chain again.
        // Unlink still validates every hint against the live sibling link.
        let hints = moves?.base === base ? moves : nil
        let prior = hints?.preceding[oldID] ?? (previous?.base === base ? previous?.predecessors[oldID] : nil)
        if let hints {
            let next = nextSiblings[Int(oldID)]
            if next >= 0, hints.preceding[UInt32(next)] == oldID {
                hints.preceding[UInt32(next)] = prior
            }
        }
        unlink(oldID, following: prior)
        if existing.kind == .directory {
            cloneReferences?.moveDirectory(oldID, from: previousParent, to: parentID, in: self)
        } else {
            cloneReferences?.remove(row: oldID, subtree: false, in: self)
            cloneReferences?.includeOriginal(of: metadata, excluding: oldID, in: self)
        }
        setParent(parentID, for: oldID)
        let parentSlot = firstChildSlot(of: parent)
        let head = firstChild(of: parent, slot: parentSlot)
        if head >= 0 { hints?.preceding[UInt32(head)] = oldID }
        nextSiblings[Int(oldID)] = head
        setFirstChild(Int32(oldID), of: parent, slot: parentSlot)
        let updated = metadata.replacing(path: newPath, name: PathRules.name(of: newPath))
        recordMutation(.move(oldPath, updated))
        moveSources?.append(oldPath)
        let replaced = existing.identity != updated.identity
        if replaced, identityID(for: existing.identity) == oldID { removeIdentity(existing.identity) }
        setMetadata(updated, at: oldID, replacing: existing)
        cloneReferences?.insert(updated, row: oldID, in: self)
        finishCloneChanges()
        if replaced { setIdentityID(oldID, for: updated.identity) }
        setName(updated.name, for: oldID)
        // A moved directory can bring previously omitted descendants into
        // the lexical page, even when its own name does not match.
        if existing.kind == .directory, let bound = activeSearch?.upperPath, newPath <= bound {
            activeSearch = nil
        } else if let nextID = activeSearch?.nextID, oldID < nextID {
            if activeSearch?.renamed.count == 4096 {
                activeSearch = nil
            } else {
                activeSearch?.renamed.insert(oldID)
            }
        }
        if previousParent != parentID {
            propagate(existing.kind == .directory ? delta : .file(updated), from: oldID)
        } else if existing.kind != .directory {
            let change = DirectoryTotals.file(updated) - delta
            if change != .zero { propagate(change, from: oldID) }
        }
        revision &+= 1
        return true
    }

    func preserveSubtree(from other: IndexStore, at path: String) {
        guard let rootID = other.id(for: path) else { return }
        var pending = [rootID]
        while let id = pending.popLast() {
            let old = other.metadata(id)
            if let current = record(at: old.path) {
                guard current.kind == .directory && current.identity == old.identity else { continue }
            } else {
                // A readable sibling may already prove that this identity moved.
                if old.kind == .directory || old.linkCount == 1,
                   let found = identityID(for: old.identity), isLive(found) { continue }
                guard insert(old) else { continue }
            }
            if old.kind == .directory { pending.append(contentsOf: other.childIDs(of: id)) }
        }
    }

    /// Replaces the subtree at `path` with the one in a newer index, even if it was elsewhere in this one.
    func adoptSubtree(from newer: IndexStore, at path: String) {
        guard let identity = newer.identity(atPath: path) else { return }
        remove(at: path)
        if let found = identityID(for: identity), isLive(found), found != root { remove(found) }
        preserveSubtree(from: newer, at: path)
    }

    public func subtreePaths(under rootPath: String) -> [String] {
        guard let id = id(for: rootPath) else { return [] }
        return subtreeIDs(under: id).map { path(of: $0) }
    }

    public func search(
        _ text: String = "",
        kind: ItemKind? = nil,
        minimumAllocatedSize: UInt64 = 0,
        limit: Int = 100
    ) -> [SearchResult] {
        guard limit > 0 else { return [] }
        let matches = rankedMatches(text, kind: kind, minimumAllocatedSize: minimumAllocatedSize, limit: limit)
        return renderSearchPage(matches[...])
    }

    func releaseNameSearchResources() {
        activeSearch = nil
        structuredSearch = nil
        searchNames = nil
    }

    public static let activeSearchLimit = 100

    /// The UI displays the first page of paths. New rows are append-only between
    /// rebases; existing rows can change their name only through a move.
    public func activeNameSearch(_ text: String, fuzzy: Bool = false) -> (results: [SearchResult], scannedIndex: Bool) {
        let result = activeNameSearch(text, fuzzy: fuzzy, isCancelled: { false })!
        return (result.results, result.scannedIndex)
    }

    public func activeNameSearch(_ text: String, fuzzy: Bool = false, isCancelled: @escaping () -> Bool)
        -> (results: [SearchResult], scannedIndex: Bool, strategy: String)? {
        let page = Self.activeSearchLimit
        let capacity = 2 * page
        let limit = capacity + 1
        let ascii = !text.isEmpty && text.utf8.allSatisfy { $0 < 128 }
        let saved = activeSearch
        let previous = saved.flatMap { $0.fuzzy == fuzzy ? $0 : nil }
        var complete = previous?.complete
        if complete?.revision != revision { complete = nil }
        var candidates: [RankedMatch] = []
        var upperPath: String?
        var strategy = NameSearchMethod.full
        let same = previous?.text.utf8.elementsEqual(text.utf8) == true
        if same, let previous, previous.renderedRevision == revision {
            return isCancelled() ? nil : (previous.renderedPage, false, NameSearchMethod.repeatQuery.rawValue)
        }
        let narrower = ascii && previous.map {
            !$0.text.isEmpty && text.utf8.count > $0.text.utf8.count && text.utf8.starts(with: $0.text.utf8)
        } == true

        if let cache = previous, same || narrower {
            upperPath = cache.upperPath
            candidates = rankedMatches(text, limit: limit, fuzzy: fuzzy, upperPath: upperPath, isCancelled: isCancelled, enumerate: { visit in
                for id in cache.ids where !cache.renamed.contains(id) { visit(id) }
                for id in cache.renamed { visit(id) }
                for row in cache.nextID..<self.count {
                    if row.isMultiple(of: 256), isCancelled() { break }
                    visit(UInt32(row))
                }
            })
            if upperPath == nil || candidates.count >= page { strategy = same ? .repeatQuery : .pagePrefix }
        }
        if isCancelled() { return nil }
        if strategy == .full {
            upperPath = nil
            if ascii, text.utf8.count == 1,
               let ordered = orderedNameMatches(byte: Self.asciiLower(text.utf8.first!), limit: limit, isCancelled: isCancelled) {
                candidates = ordered
                strategy = .pathOrder
                complete = nil
            } else {
                if isCancelled() { return nil }
                let prior = complete
                var allIDs: [UInt32]? = ascii ? [] : nil
                let collect: (UInt32) -> Void = { id in
                    if allIDs?.count == 65_536 { allIDs = nil }
                    allIDs?.append(id)
                }
                if !same, ascii, let prior, text.utf8.starts(with: prior.text.utf8) {
                    strategy = .completePrefix
                    candidates = rankedMatches(text, limit: limit, fuzzy: fuzzy, collect: collect, isCancelled: isCancelled, enumerate: { visit in
                        for (index, id) in prior.ids.enumerated() {
                            if index.isMultiple(of: 256), isCancelled() { break }
                            visit(id)
                        }
                    })
                } else {
                    candidates = rankedMatches(text, limit: limit, fuzzy: fuzzy, collect: ascii ? collect : nil, isCancelled: isCancelled)
                }
                complete = allIDs.map { CompleteMatches(text: text, revision: revision, ids: $0) }
            }
        }
        guard !isCancelled() else { return nil }
        if candidates.count > capacity {
            candidates.removeLast()
            upperPath = candidates.last?.path
        }
        let reused = saved.flatMap { cached in
            cached.renderedRevision == revision
                ? Dictionary(zip(cached.ids, cached.renderedPage), uniquingKeysWith: { first, _ in first })
                : nil
        } ?? [:]
        let results = renderSearchPage(candidates.prefix(page), reusing: reused)
        guard !isCancelled() else { return nil }
        activeSearch = ActiveSearch(text: text, fuzzy: fuzzy, ids: candidates.map(\.id), nextID: count,
                                   upperPath: upperPath, complete: complete, renderedRevision: revision, renderedPage: results)
        return (results, strategy == .full, strategy.rawValue)
    }

    public func activeFileSearch(_ query: FileSearchQuery, inDirectory directory: String? = nil,
                                 isCancelled: @escaping () -> Bool)
        -> (results: [SearchResult], scannedIndex: Bool, strategy: String)? {
        if isCancelled() { return nil }
        guard !query.isEmpty else { return ([], false, "empty") }
        let directory = directory.map(PathRules.normalize)
        let singleName = query.singleName
        if directory == nil, let term = singleName {
            structuredSearch = nil
            return activeNameSearch(term.text, fuzzy: term.fuzzy, isCancelled: isCancelled)
        }
        if let cached = structuredSearch, cached.directory == directory, cached.fuzzy == query.fuzzy,
           cached.text.utf8.elementsEqual(query.text.utf8),
           cached.revision == revision || canReuseStructuredSearch(cached, query: query) {
            if cached.revision != revision {
                structuredSearch = StructuredSearch(text: query.text, fuzzy: query.fuzzy,
                                                    directory: directory, revision: revision, page: cached.page)
            }
            return (cached.page, false, NameSearchMethod.repeatQuery.rawValue)
        }
        structuredSearch = nil

        let scope: UInt32?
        if let directory {
            guard let id = id(for: directory),
                  value(.kinds, id, as: UInt8.self) == ItemKind.directory.rawValue else { return ([], false, "subtree") }
            scope = id
        } else { scope = nil }

        let page = Self.activeSearchLimit
        let seeds = query.nameSeeds
        let subtree = scope.flatMap { $0 == root ? nil : $0 }
        let parents = singleName == nil ? 1024 : 0
        var parentCache = Array<(id: UInt32, matches: FileSearchQuery.ParentMatches)?>(repeating: nil, count: parents)

        func parentMatches(of id: UInt32) -> FileSearchQuery.ParentMatches {
            let parent = id == root ? root : UInt32(value(.parents, id, as: Int32.self))
            let slot = Int(parent) % parents
            if let cached = parentCache[slot], cached.id == parent { return cached.matches }
            var ancestors: [String] = []
            var current = parent
            while current != root, ancestors.count < count {
                ancestors.append(name(of: current))
                current = UInt32(value(.parents, current, as: Int32.self))
            }
            let matches = query.parentMatches(ancestors.reversed())
            parentCache[slot] = (parent, matches)
            return matches
        }

        func accepts(_ id: UInt32) -> Bool {
            if id == scope { return false }
            if singleName != nil { return true }
            if seeds.isEmpty { return parentMatches(of: id).pathsMatch }
            return withNameBytes(id) { bytes in query.matches(name: bytes) { parentMatches(of: id) } }
        }

        let candidates: [RankedMatch]
        let strategy: String
        if let subtree {
            strategy = "subtree"
            let seed = seeds.count == 1 ? seeds.first : nil
            candidates = rankedMatches(seed?.text ?? "", limit: page, fuzzy: seed?.fuzzy ?? false,
                                       isCancelled: isCancelled, accept: accepts) { visit in
                self.visitSearchDescendants(of: subtree, isCancelled: isCancelled, visit)
            }
        } else if seeds.isEmpty, let seed = query.directorySeed,
                  let roots = searchDirectoryRoots(matching: seed, isCancelled: isCancelled) {
            strategy = "directory-tree"
            candidates = rankedMatches("", limit: page, isCancelled: isCancelled,
                                       accept: query.isSingleDirectoryTerm ? nil : accepts) { visit in
                for root in roots {
                    if isCancelled() { break }
                    self.visitSearchDescendants(of: root, isCancelled: isCancelled, visit)
                }
            }
        } else if seeds.isEmpty || seeds.count > 4 {
            strategy = "structured"
            guard !isCancelled() else { return nil }
            candidates = rankedMatches("", limit: page, isCancelled: isCancelled, accept: accepts)
        } else {
            strategy = "structured"
            // Every hit matches at least one seed in its name. The first page
            // of their union fits within the union of their individual pages.
            var byID: [UInt32: RankedMatch] = [:]
            for seed in seeds {
                for match in rankedMatches(seed.text, limit: page, fuzzy: seed.fuzzy,
                                           isCancelled: isCancelled, accept: accepts) {
                    byID[match.id] = match
                }
                if isCancelled() { return nil }
            }
            candidates = Array(byID.values.sorted { $0.path < $1.path }.prefix(page))
        }
        guard !isCancelled() else { return nil }
        let results = renderSearchPage(candidates[...])
        guard !isCancelled() else { return nil }
        structuredSearch = StructuredSearch(text: query.text, fuzzy: query.fuzzy, directory: directory,
                                            revision: revision, page: results)
        return (results, subtree == nil, strategy)
    }

    private func canReuseStructuredSearch(_ cached: StructuredSearch, query: FileSearchQuery) -> Bool {
        guard cached.changes.valid else { return false }

        func affectsPage(_ path: String, structural: Bool = false) -> Bool {
            cached.page.contains { row in
                row.id == path || (row.metadata.kind == .directory && PathRules.contains(path, under: row.id))
                    || (structural && PathRules.contains(row.id, under: path))
            }
        }

        func insideScope(_ path: String) -> Bool {
            cached.directory.map { PathRules.contains(path, under: $0) } ?? true
        }

        func touchesScope(_ path: String) -> Bool {
            cached.directory.map { PathRules.contains($0, under: path) } ?? false
        }

        for change in cached.changes.mutations {
            switch change {
            case .insert(let item):
                if affectsPage(item.path, structural: true) || touchesScope(item.path)
                    || (insideScope(item.path) && query.matchesInsertedPath(item.path, relativeTo: rootPath)) { return false }
            case .update(let item):
                if affectsPage(item.path) { return false }
            case .remove(let path):
                if affectsPage(path, structural: true) || touchesScope(path) { return false }
            case .move(let old, let item):
                // A moved directory changes the match of its descendants.
                if insideScope(old) || insideScope(item.path) || touchesScope(old) || touchesScope(item.path)
                    || affectsPage(old, structural: true) || affectsPage(item.path, structural: true) { return false }
            }
        }
        return true
    }

    private func searchDirectoryRoots(matching seed: FileSearchQuery.Term, isCancelled: () -> Bool) -> [UInt32]? {
        // Each hit has a matching ancestor. Find those directory names with
        // the packed name scan, then enumerate only their descendant rows.
        let limit = 16_384
        var directories = Set<UInt32>()
        _ = rankedMatches(seed.text, kind: .directory, limit: 1, fuzzy: seed.fuzzy, collect: { id in
            if id != self.root, directories.count <= limit { directories.insert(id) }
        }, isCancelled: isCancelled)
        guard !isCancelled(), directories.count <= limit else { return nil }
        var roots: [UInt32] = []
        for (index, id) in directories.enumerated() {
            if index.isMultiple(of: 256), isCancelled() { return nil }
            var parent = value(.parents, id, as: Int32.self)
            var remaining = count
            while parent >= 0, !directories.contains(UInt32(parent)), remaining > 0 {
                parent = value(.parents, UInt32(parent), as: Int32.self)
                remaining -= 1
            }
            if parent < 0 { roots.append(id) }
        }
        return roots
    }

    private func visitSearchDescendants(of scope: UInt32, isCancelled: () -> Bool, _ visit: (UInt32) -> Void) {
        var next = firstChild(of: scope)
        var pendingSiblings: [Int32] = []
        var visited = 0
        while next >= 0, visited < count {
            if visited.isMultiple(of: 256), isCancelled() { break }
            let id = UInt32(next)
            let sibling = nextSiblings[Int(id)]
            visited += 1
            visit(id)
            let child = isLive(id) ? firstChild(of: id) : -1
            if child >= 0 {
                if sibling >= 0 { pendingSiblings.append(sibling) }
                next = child
            } else {
                next = sibling >= 0 ? sibling : pendingSiblings.popLast() ?? -1
            }
        }
    }

    private struct RankedMatch {
        let id: UInt32
        let path: String
    }

    // Ranking retains the largest path at the root; ordered traversal visits
    // the smallest first. Both heaps compare exactly as the returned page does.
    private struct PathHeap {
        let minimumFirst: Bool
        var items: [RankedMatch] = []

        private func precedes(_ lhs: RankedMatch, _ rhs: RankedMatch) -> Bool {
            minimumFirst ? lhs.path < rhs.path : lhs.path > rhs.path
        }

        mutating func insert(_ item: RankedMatch) {
            var index = items.count
            items.append(item)
            while index > 0 {
                let parent = (index - 1) / 2
                guard precedes(item, items[parent]) else { break }
                items[index] = items[parent]
                index = parent
            }
            items[index] = item
        }

        mutating func replaceRoot(_ item: RankedMatch) {
            var index = 0
            while index * 2 + 1 < items.count {
                var child = index * 2 + 1
                if child + 1 < items.count, precedes(items[child + 1], items[child]) { child += 1 }
                guard precedes(items[child], item) else { break }
                items[index] = items[child]
                index = child
            }
            items[index] = item
        }

        mutating func pop() -> RankedMatch? {
            guard let first = items.first else { return nil }
            let last = items.removeLast()
            if !items.isEmpty { replaceRoot(last) }
            return first
        }
    }

    private func orderedNameMatches(byte: UInt8, limit: Int, isCancelled: () -> Bool) -> [RankedMatch]? {
        guard count > 0, isLive(root) else { return [] }
        var frontier = PathHeap(minimumFirst: true)
        frontier.insert(RankedMatch(id: root, path: rootPath))
        var matches: [RankedMatch] = []
        var visited = 0
        while let node = frontier.pop() {
            if isCancelled() { return nil }
            if withNameBytes(node.id, { $0.contains { Self.asciiLower($0) == byte } }) {
                matches.append(node)
                if matches.count == limit { return matches }
            }
            var child = firstChild(of: node.id)
            while child >= 0 {
                visited += 1
                if visited > 32_768 || (visited.isMultiple(of: 256) && isCancelled()) { return nil }
                let id = UInt32(child)
                child = nextSiblings[Int(id)]
                if isLive(id) {
                    frontier.insert(RankedMatch(id: id, path: PathRules.join(node.path, name(of: id))))
                }
            }
        }
        return matches
    }

    private func searchResult(_ match: RankedMatch) -> SearchResult {
        SearchResult(metadata: currentMetadata(match.id, path: match.path), totals: currentTotals(match.id))
    }

    private func renderSearchPage(
        _ matches: ArraySlice<RankedMatch>, reusing previous: [UInt32: SearchResult] = [:]
    ) -> [SearchResult] {
        var values = matches.map { previous[$0.id] }
        let remaining = values.indices.filter { values[$0] == nil }
        let start = matches.startIndex
        guard baseCount >= 100_000, remaining.count >= 16 else {
            for offset in remaining { values[offset] = searchResult(matches[start + offset]) }
            return values.map { $0! }
        }
        // Neighboring rows tend to use the same decoded blocks. Each worker
        // reads the immutable search inputs and writes separate output slots.
        let ordered = remaining.sorted { matches[start + $0].id < matches[start + $1].id }
        let input = UncheckedTransfer(self)
        values.withUnsafeMutableBufferPointer { buffer in
            let output = UncheckedTransfer(buffer)
            let workers = 4
            let count = (ordered.count + workers - 1) / workers
            DispatchQueue.concurrentPerform(iterations: workers) { worker in
                let first = worker * count
                for position in first..<min(first + count, ordered.count) {
                    let offset = ordered[position]
                    output.value.baseAddress![offset] = input.value.searchResult(matches[start + offset])
                }
            }
        }
        return values.map { $0! }
    }

    static func containsInOrder<S: Sequence>(_ name: S, query: [S.Element]) -> Bool where S.Element: Equatable {
        guard !query.isEmpty else { return true }
        var position = 0
        for element in name where element == query[position] {
            position += 1
            if position == query.count { return true }
        }
        return false
    }

    static func foldedScalars(_ text: String) -> String.UnicodeScalarView {
        text.folding(options: .caseInsensitive, locale: nil).precomposedStringWithCanonicalMapping.unicodeScalars
    }

    // A direct-mapped, query-local cache bounds retained paths even for a
    // common name. A rejected directory remains outside the page as the
    // heap's upper bound can only decrease.
    private struct DirectoryPrefix {
        let id: UInt32
        let path: String?
    }

    private func rankedMatches(
        _ text: String, kind: ItemKind? = nil, minimumAllocatedSize: UInt64 = 0, limit: Int,
        fuzzy: Bool = false, upperPath: String? = nil, collect: ((UInt32) -> Void)? = nil,
        isCancelled: () -> Bool = { false }, accept: ((UInt32) -> Bool)? = nil,
        enumerate: ((_ visit: (UInt32) -> Void) -> Void)? = nil
    ) -> [RankedMatch] {
        if enumerate == nil, !text.isEmpty, searchNames == nil {
            searchNames = base?.makeSearchNames(isCancelled: isCancelled)
            if isCancelled() { return [] }
        }
        let asciiQuery = text.utf8.map(Self.asciiLower)
        let useASCIIPath = !asciiQuery.isEmpty && asciiQuery.allSatisfy { $0 < 128 }
        // Case-insensitive matching preserves Latin-1 diacritics. Use NFC
        // only to select candidates; Foundation still receives the original
        // query. Other non-ASCII scalars may match ASCII (e.g. ß matches ss).
        let requiresNonASCII = !useASCIIPath && text.precomposedStringWithCanonicalMapping.unicodeScalars.contains {
            (0x4E00...0x9FFF).contains($0.value) ||
                ((0xC0...0xFF).contains($0.value) && String($0).decomposedStringWithCanonicalMapping.unicodeScalars.count > 1)
        }
        let fuzzyScalars = fuzzy && !useASCIIPath ? Array(Self.foldedScalars(text)) : []
        var heap = PathHeap(minimumFirst: false)
        heap.items.reserveCapacity(min(limit, 1000))
        var lastParent: UInt32?
        var parentPath: String?
        var prefixes: [DirectoryPrefix?] = []
        var ancestors: [UInt32] = []

        func prefix(of parent: UInt32) -> String? {
            if parent == root { return rootPath }
            if prefixes.isEmpty { prefixes = Array(repeating: nil, count: 512) }
            ancestors.removeAll(keepingCapacity: true)
            var current = parent
            var prefix = rootPath
            while current != root {
                guard ancestors.count < count else { return nil }
                if let entry = prefixes[Int(current) % prefixes.count], entry.id == current {
                    guard let cached = entry.path else { return nil }
                    prefix = cached
                    break
                }
                ancestors.append(current)
                guard let next = UInt32(exactly: value(.parents, current, as: Int32.self)) else { return nil }
                current = next
            }
            let bound = heap.items.count == limit ? heap.items[0].path : upperPath
            for id in ancestors.reversed() {
                prefix = PathRules.join(prefix, name(of: id))
                if let bound, prefix > bound {
                    prefixes[Int(id) % prefixes.count] = DirectoryPrefix(id: id, path: nil)
                    return nil
                }
                prefixes[Int(id) % prefixes.count] = DirectoryPrefix(id: id, path: prefix)
            }
            return prefix
        }

        func rank(_ id: UInt32) {
            guard isLive(id) else { return }
            if let kind, value(.kinds, id, as: UInt8.self) != kind.rawValue { return }
            if minimumAllocatedSize > 0, value(.allocatedSizes, id, as: UInt64.self) < minimumAllocatedSize { return }
            if let accept, !accept(id) { return }
            collect?(id)
            let path: String
            if id == root {
                path = rootPath
            } else {
                guard let parent = UInt32(exactly: value(.parents, id, as: Int32.self)) else { return }
                if lastParent != parent {
                    lastParent = parent
                    parentPath = prefix(of: parent)
                }
                guard let parentPath else { return }
                path = PathRules.join(parentPath, name(of: id))
            }
            if let upperPath, path > upperPath { return }
            if heap.items.count < limit {
                heap.insert(RankedMatch(id: id, path: path))
            } else if path < heap.items[0].path {
                heap.replaceRoot(RankedMatch(id: id, path: path))
            }
        }
        func matchAndRank(_ id: UInt32) {
            guard isLive(id) else { return }
            if fuzzy && !text.isEmpty {
                let matches = withNameBytes(id) { bytes in
                    if useASCIIPath {
                        return Self.containsInOrder(bytes.lazy.map(Self.asciiLower), query: asciiQuery)
                    }
                    if requiresNonASCII && !bytes.contains(where: { $0 >= 128 }) { return false }
                    let name = String(decoding: bytes, as: UTF8.self)
                    return Self.containsInOrder(Self.foldedScalars(name), query: fuzzyScalars)
                }
                guard matches else { return }
            } else if useASCIIPath {
                guard withNameBytes(id, { Self.containsASCIIFolded($0, query: asciiQuery) }) else { return }
            } else if !text.isEmpty {
                let matches = withNameBytes(id) { bytes in
                    if requiresNonASCII && !bytes.contains(where: { $0 >= 128 }) { return false }
                    return String(decoding: bytes, as: UTF8.self).range(of: text, options: .caseInsensitive) != nil
                }
                guard matches else { return }
            }
            rank(id)
        }
        if let enumerate {
            enumerate(matchAndRank)
        } else if (useASCIIPath || requiresNonASCII), let base {
            let batchSize = min(4096, base.recordCount)
            var output = [UInt32](repeating: 0, count: batchSize)
            func consume(
                names: UnsafePointer<UInt8>, offsets: SHPackedNameOffsets, endByte: Int,
                first: UInt32, end: UInt32, rowBase: UInt32
            ) {
                let found: Int
                if requiresNonASCII {
                    found = SHNonASCIIPackedNames(names, offsets, endByte, first, end, &output)
                } else if fuzzy {
                    found = SHMatchPackedNameSubsequences(names, offsets, endByte, first, end, asciiQuery,
                                                          asciiQuery.count, &output)
                } else {
                    found = SHMatchPackedNames(names, offsets, endByte, first, end, asciiQuery, asciiQuery.count, &output)
                }
                for row in output.prefix(found) {
                    let id = rowBase + row
                    if overrides[id] != nil { continue }
                    if requiresNonASCII { matchAndRank(id) }
                    else { rank(id) }
                }
            }
            let completed = base.withNameOffsets { column, offsetAt in
                if let searchNames {
                    let offsets = column.packedNameOffsets
                    for start in stride(from: 0, to: base.recordCount, by: batchSize) {
                        if isCancelled() { return false }
                        let end = min(start + batchSize, base.recordCount)
                        consume(names: searchNames.bytes.baseAddress!, offsets: offsets, endByte: Int(offsetAt(end)),
                                first: UInt32(start), end: UInt32(end), rowBase: 0)
                    }
                } else {
                    var offsets = [UInt32](repeating: 0, count: batchSize)
                    for start in stride(from: 0, to: base.recordCount, by: batchSize) {
                        if isCancelled() { return false }
                        let end = min(start + batchSize, base.recordCount)
                        let startByte = offsetAt(start)
                        let length = Int(offsetAt(end) - startByte)
                        if length == 0 { continue }
                        for row in start..<end { offsets[row - start] = offsetAt(row) - startByte }
                        base.withNameBytes(offset: Int(startByte), length: length) { names in
                            offsets.withUnsafeBytes {
                                consume(names: names.baseAddress!,
                                        offsets: SHPackedNameOffsets(bytes: $0.baseAddress!, groups: nil), endByte: length,
                                        first: 0, end: UInt32(end - start), rowBase: UInt32(start))
                            }
                        }
                    }
                }
                return true
            }
            if !completed { return [] }
            for (index, id) in overrides.keys.enumerated() {
                if index.isMultiple(of: 256), isCancelled() { return [] }
                matchAndRank(id)
            }
            for row in base.recordCount..<count {
                if row.isMultiple(of: 256), isCancelled() { return [] }
                matchAndRank(UInt32(row))
            }
        } else {
            for row in 0..<count {
                if row.isMultiple(of: 256), isCancelled() { return [] }
                matchAndRank(UInt32(row))
            }
        }
        return heap.items.sorted { $0.path < $1.path }
    }

    func identity(at id: UInt32) -> FileIdentity {
        if let base, id < base.recordCount {
            if let override = overrides[id] { return override.identity }
            return FileIdentity(deviceID: base.value(.deviceIDs, id, as: Int32.self),
                                fileID: base.value(.fileIDs, id, as: UInt64.self))
        }
        let index = Int(id) - baseCount
        return FileIdentity(deviceID: appended.devices[index].logical, fileID: appended.inodes.reference[index])
    }

    func identityID(for identity: FileIdentity) -> UInt32? {
        identityToID.id(for: identity, identityAt: identity(at:))
    }

    private func setIdentityID(_ id: UInt32, for identity: FileIdentity) {
        identityToID.set(id, for: identity, identityAt: identity(at:))
    }

    private func removeIdentity(_ identity: FileIdentity) {
        identityToID.removeValue(forKey: identity, identityAt: identity(at:))
    }

    private func reserveIdentities(_ capacity: Int) {
        identityToID.reserveCapacity(capacity, identityAt: identity(at:))
    }

    func value<T>(_ column: BinaryColumn, _ id: UInt32, as type: T.Type, readStored: ((UInt32) -> T)? = nil) -> T {
        if let base, id < base.recordCount {
            if column.isTotals {
                if let totals = totalsOverrides[id] {
                    switch column {
                    case .logicalTotals: return totals.logicalSize as! T
                    case .allocatedTotals: return totals.allocatedSize as! T
                    case .fileCounts: return totals.fileCount as! T
                    case .directoryCounts: return totals.directoryCount as! T
                    case .uniqueAllocatedTotals: return totals.uniqueAllocatedSize as! T
                    case .freeableTotals: return totals.freeableSize as! T
                    default: preconditionFailure("Unexpected totals column")
                    }
                }
                let totalIndex = base.value(.totalIndices, id, as: Int32.self)
                guard totalIndex >= 0 else { return Int64(0) as! T }
                let row = UInt32(totalIndex)
                return readStored?(row) ?? base.value(column, row, as: type)
            }
            if column == .parents, let parent = parentOverrides[id] { return parent as! T }
            if let override = overrides[id], let value = override.value(column) as? T { return value }
            return readStored?(id) ?? base.value(column, id, as: type)
        }
        let index = Int(id) - baseCount
        switch column {
        case .nameOffsets: return appended.nameOffsets[index] as! T
        case .nameLengths: return appended.nameLengths[index] as! T
        case .parents: return appended.parents[index] as! T
        case .deviceIDs: return appended.devices[index].logical as! T
        case .fileIDs: return appended.inodes.reference[index] as! T
        case .physicalDeviceIDs: return appended.devices[index].physical as! T
        case .kinds: return appended.kinds[index] as! T
        case .logicalSizes: return appended.logicalSizes[index] as! T
        case .allocatedSizes: return appended.allocations.reference[index] as! T
        case .dataAllocatedSizes: return appended.allocations[index] as! T
        case .linkCounts: return appended.linkCounts[index] as! T
        case .cloneIDs: return appended.inodes[index] as! T
        case .cloneReferenceCounts: return appended.cloneReferenceCounts[index] as! T
        case .flags: return appended.flags[index] as! T
        case .extendedFlags: return appended.extendedFlags[index] as! T
        case .modificationSeconds: return appended.modificationSeconds[index] as! T
        case .modificationNanoseconds: return appended.modificationNanoseconds[index] as! T
        case .totalIndices: return appended.totalIndices[index] as! T
        case .logicalTotals, .allocatedTotals, .fileCounts, .directoryCounts, .uniqueAllocatedTotals, .freeableTotals:
            let totalIndex = Int(appended.totalIndices[index])
            guard totalIndex >= 0 else { return Int64(0) as! T }
            switch column {
            case .logicalTotals: return appended.logicalTotals[totalIndex] as! T
            case .allocatedTotals: return appended.allocatedTotals[totalIndex] as! T
            case .fileCounts: return appended.fileCounts[totalIndex] as! T
            case .directoryCounts: return appended.directoryCounts[totalIndex] as! T
            case .uniqueAllocatedTotals: return appended.uniqueAllocatedTotals[totalIndex] as! T
            case .freeableTotals: return appended.freeableTotals[totalIndex] as! T
            default: fatalError("Unexpected totals column")
            }
        case .deleted: return appended.deleted[index] as! T
        case .names: fatalError("Names are accessed through withNameBytes")
        }
    }

    func withNameBytes<R>(_ id: UInt32, _ body: (UnsafeBufferPointer<UInt8>) throws -> R) rethrows -> R {
        if id < baseCount, let override = overrides[id] {
            let bytes = Array(override.name.utf8)
            return try bytes.withUnsafeBufferPointer(body)
        }
        if let base, id < base.recordCount {
            return try base.withNameOffsets { _, offsetAt in
                let offset = Int(offsetAt(Int(id)))
                let length = Int(offsetAt(Int(id) + 1)) - offset
                if let searchNames { return try searchNames.withName(offset: offset, length: length, body) }
                return try base.withNameBytes(offset: offset, length: length, body)
            }
        }
        let offset = Int(value(.nameOffsets, id, as: UInt32.self))
        let length = Int(value(.nameLengths, id, as: UInt32.self))
        return try appended.names.withUnsafeBufferPointer { buffer in
            try body(UnsafeBufferPointer(start: buffer.baseAddress!.advanced(by: offset), count: length))
        }
    }

    private func metadata(_ id: UInt32, path: String? = nil) -> FileMetadata {
        if let override = overrides[id] {
            // An override can predate a move of its ancestor.
            let livePath = path ?? self.path(of: id, leafName: override.name)
            return livePath.utf8.elementsEqual(override.path.utf8) ? override : override.replacing(path: livePath)
        }
        // A page read often follows reconciliation. These immutable row IDs
        // remain valid until installStorage clears the listing caches.
        for listing in listingComparisons {
            if let row = listing.updates.rows[id] {
                return row.replacing(path: path ?? self.path(of: id))
            }
        }
        return FileMetadata(
            path: path ?? self.path(of: id),
            identity: FileIdentity(
                deviceID: value(.deviceIDs, id, as: Int32.self),
                fileID: value(.fileIDs, id, as: UInt64.self)
            ),
            physicalDeviceID: value(.physicalDeviceIDs, id, as: UInt64.self),
            kind: ItemKind(rawValue: value(.kinds, id, as: UInt8.self)) ?? .other,
            logicalSize: value(.logicalSizes, id, as: UInt64.self),
            allocatedSize: value(.allocatedSizes, id, as: UInt64.self),
            dataAllocatedSize: value(.dataAllocatedSizes, id, as: UInt64.self),
            linkCount: value(.linkCounts, id, as: UInt32.self),
            cloneID: {
                let value = value(.cloneIDs, id, as: UInt64.self)
                return value == 0 ? nil : value
            }(),
            cloneReferenceCount: value(.cloneReferenceCounts, id, as: UInt32.self),
            flags: value(.flags, id, as: UInt32.self),
            extendedFlags: value(.extendedFlags, id, as: UInt64.self),
            modificationSeconds: value(.modificationSeconds, id, as: Int64.self),
            modificationNanoseconds: value(.modificationNanoseconds, id, as: Int64.self)
        )
    }

    private func name(of id: UInt32) -> String {
        withNameBytes(id) { String(decoding: $0, as: UTF8.self) }
    }

    func path(of id: UInt32, leafName: String? = nil) -> String {
        if id == root { return rootPath }
        var components: [String] = []
        var current = id
        var guardCount = 0
        while current != root && guardCount <= count {
            components.append(current == id ? leafName ?? name(of: current) : name(of: current))
            current = UInt32(value(.parents, current, as: Int32.self))
            guardCount += 1
        }
        return components.reversed().reduce(rootPath) { PathRules.join($0, $1) }
    }

    private func id(for path: String, usingActivityEdges: Bool = false) -> UInt32? {
        let normalized = PathRules.normalize(path)
        guard PathRules.contains(normalized, under: rootPath) else { return nil }
        if normalized == rootPath { return isLive(root) ? root : nil }
        let relative = normalized.dropFirst(rootPath == "/" ? 0 : rootPath.count)
        var current = root
        // Slash is a byte delimiter even when the next scalar is a combining mark.
        for component in relative.utf8.split(separator: 47) {
            let name = String(decoding: component, as: UTF8.self)
            let cached = usingActivityEdges ? activityEdges[current]?[name] : nil
            guard let next = cached ?? childID(named: name, parent: current), next != .max else { return nil }
            current = next
        }
        return isLive(current) ? current : nil
    }

    private func childID(named name: String, parent: UInt32, prepared: SubtreeRows = SubtreeRows()) -> UInt32? {
        let (known, compact) = childLookupLock.withLock { () -> (UInt32??, CompactChildLookups.Entry?) in
            if let hit = namedChildren[parent]?[name] { return (.some(hit), nil) }
            if let full = cachedChildLookup(for: parent) { return (.some(full.rows[name]), nil) }
            return (nil, compactChildren.lookup(parent))
        }
        if let known { return known }
        if let compact {
            guard let candidate = compact.rows[name.hashValue] else { return nil }
            if let verified = compact.verified[candidate] { return verified == name ? candidate : nil }
            guard self.name(of: candidate, prepared: prepared) == name else { return nil }
            childLookupLock.withLock { compactChildren.remember(name, id: candidate, in: parent) }
            return candidate
        }
        let children = childIDs(of: parent)
        guard children.count > Self.fullLookupRows, listingParent != parent else {
            return childLookup(for: parent, children: children, prepared: prepared).rows[name]
        }
        // A point query must not materialize all names of a giant folder.
        // Even when the table will not fit, the first matching sibling wins.
        var rows = CompactChildLookups.makeRows(count: children.count)
        var match: UInt32?
        for id in children where isLive(id) {
            let child = self.name(of: id, prepared: prepared)
            if match == nil, child == name { match = id }
            if rows?.updateValue(id, forKey: child.hashValue) != nil { rows = nil }
            if match != nil, rows == nil { break }
        }
        if let rows {
            childLookupLock.withLock {
                if childLookupCache[parent] == nil { compactChildren.install(rows, for: parent) }
            }
        }
        return match
    }

    struct NameLookupWork {
        var coldDirectories = 0
        var coldRows = 0
        var compactDirectories = 0
    }

    /// Finds the rows of `paths` and their ancestors one level at a time, and
    /// reads the names of a level in row order. The children of many directories
    /// share the same blocks, which separate lookups would decode repeatedly.
    /// The rows stay known until `forgetNamedChildren`.
    @discardableResult
    func findNamedChildren(_ paths: [String]) -> NameLookupWork {
        var work = NameLookupWork()
        guard let base, paths.count > 1 else { return work }
        let prefix = rootPath == "/" ? 0 : rootPath.utf8.count
        if paths.count < 32 {
            // One sibling lookup already warms a single directory. Even a
            // handful of different parents can span the same hundreds of
            // compressed name blocks. Read those blocks once per level.
            guard base.nameByteCount > BinaryColumn.names.blockBytes * MappedBinaryBase.cachedBlocksPerColumn else { return work }
            let parent = PathRules.parentOfNormalizedPath(paths[0])
            guard paths.dropFirst().contains(where: { PathRules.parentOfNormalizedPath($0) != parent }),
                  hasColdParents(paths, prefix: prefix) else { return work }
        }
        // Most event batches repeat the same ancestors for many siblings.
        // Split each parent once. Resolve all leaves at their original level
        // so a directory requested both directly and as an ancestor shares
        // the same exact lookup (including a negative result).
        var leaves: [String: [String]] = [:]
        for path in paths where PathRules.contains(path, under: rootPath) {
            var suffix = path.utf8.dropFirst(prefix)
            while suffix.last == 47 { suffix.removeLast() }
            guard !suffix.isEmpty else { continue }
            let split = suffix.lastIndex(of: 47)
            let start = split.map { suffix.index(after: $0) } ?? suffix.startIndex
            let parent = String(decoding: suffix[..<(split ?? suffix.startIndex)], as: UTF8.self)
            leaves[parent, default: []].append(String(decoding: suffix[start...], as: UTF8.self))
        }
        var pending = leaves.map { parent, names in
            (parent: root, ancestors: parent.utf8.split(separator: 47).map { String(decoding: $0, as: UTF8.self) }[...],
             names: names)
        }
        leaves.removeAll()
        var found: [UInt32: [String: UInt32?]] = [:]
        while !pending.isEmpty {
            var level: [UInt32: [String: UInt32?]] = [:]
            for (parent, ancestors, names) in pending {
                if let next = ancestors.first {
                    level[parent, default: [:]].updateValue(nil, forKey: next)
                } else {
                    for name in names { level[parent, default: [:]].updateValue(nil, forKey: name) }
                }
            }
            var reused: [UInt32: [String: UInt32?]] = [:]
            if !previousChildren.isEmpty {
                for (parent, names) in level {
                    guard let prior = previousChildren[parent], names.keys.allSatisfy({ prior[$0] != nil }) else { continue }
                    for name in names.keys { reused[parent, default: [:]][name] = prior[name] }
                }
                for parent in reused.keys { level[parent] = nil }
            }
            if !level.isEmpty { readNamedChildren(&level, work: &work) }
            for (parent, names) in reused { level[parent] = names }
            pending = pending.compactMap { parent, ancestors, names in
                guard let next = ancestors.first, let child = level[parent]?[next] ?? nil else { return nil }
                return (child, ancestors.dropFirst(), names)
            }
            found.merge(level) { $0.merging($1) { $1 } }
        }
        childLookupLock.withLock { namedChildren = found }
        return work
    }

    /// A hint only. Never warm a table or resolve a compact hash just to
    /// decide whether a short burst benefits from a grouped read.
    private func hasColdParents(_ paths: [String], prefix: Int) -> Bool {
        childLookupLock.withLock {
            var cold: UInt32?
            for path in paths {
                var parent = root
                for component in path.utf8.dropFirst(prefix).split(separator: 47).dropLast() {
                    guard let next = childLookupCache[parent]?.rows[String(decoding: component, as: UTF8.self)] else { return true }
                    parent = next
                }
                if childLookupCache[parent] != nil || compactChildren.contains(parent) { continue }
                if let cold, cold != parent { return true }
                cold = parent
            }
            return false
        }
    }

    func forgetNamedChildren() {
        defer { namedChildren = [:] }
        guard !namedChildren.isEmpty else { return }
        previousChildren = [:]
        var remaining = 4096
        for names in namedChildren.values {
            remaining -= names.count
            if remaining < 0 { return }
        }
        previousChildren = namedChildren
    }

    private func readNamedChildren(_ level: inout [UInt32: [String: UInt32?]], work: inout NameLookupWork) {
        // Keep the group number next to the row. Cold batches can visit
        // millions of siblings, so avoid hashing the parent on every row.
        struct Group {
            let parent: UInt32
            var full: ChildLookup?
            var compact: CompactChildLookups.Rows?
        }
        // A cold batch can visit millions of rows. Release the large
        // scratch buffer at the end of this read, even with a warm heap.
        struct Visit: BitwiseCopyable {
            let id: UInt32
            let group: UInt32
        }
        var groups: [Group] = []
        var rows = ColumnBuffer<Visit>()
        var remaining = CompactChildLookups.capacityLimit
        for (parent, names) in level {
            if let lookup = childLookupLock.withLock({ cachedChildLookup(for: parent) }) {
                if lookup.hasDuplicateNames { level[parent] = nil }
                else { for name in names.keys { level[parent]?.updateValue(lookup.rows[name], forKey: name) } }
            } else if let candidates = childLookupLock.withLock({ compactChildren.lookup(parent) }) {
                work.compactDirectories += 1
                let slot = UInt32(groups.count)
                groups.append(Group(parent: parent))
                // Check each hit against the real name in the ordered read below.
                for name in names.keys {
                    guard let id = candidates.rows[name.hashValue] else { continue }
                    if let verified = candidates.verified[id] {
                        if verified == name { level[parent]?.updateValue(id, forKey: name) }
                    } else {
                        rows.append(Visit(id: id, group: slot))
                    }
                }
            } else {
                let slot = UInt32(groups.count)
                // Append directly to the ordered read. A cold burst can
                // otherwise copy millions of IDs through two temporary arrays.
                let start = rows.count
                var child = firstChild(of: parent), remainingLinks = count
                while child >= 0, remainingLinks > 0 {
                    let id = UInt32(child)
                    if isLive(id) { rows.append(Visit(id: id, group: slot)) }
                    child = nextSiblings[Int(id)]
                    remainingLinks -= 1
                }
                let childCount = rows.count - start
                work.coldDirectories += 1
                work.coldRows += childCount
                var group = Group(parent: parent)
                if childCount < CompactChildLookups.minimumRows {
                    group.full = ChildLookup()
                } else if let index = CompactChildLookups.makeRows(count: childCount, budget: remaining) {
                    remaining -= index.cost
                    group.compact = index
                }
                groups.append(group)
            }
        }
        rows.withUnsafeMutableBufferPointer { buffer in
            var ordered = buffer
            ordered.sort { $0.id < $1.id }
        }
        var ambiguous: [(parent: UInt32, name: String)] = []
        // Filter obvious misses with the hash already needed by the compact
        // table. Only an exact name in the correct parent can become a hit.
        var wanted = Set<Int>()
        if rows.count > 1024 {
            for names in level.values { for name in names.keys { wanted.insert(name.hashValue) } }
        }
        func resolve(_ visits: UnsafeBufferPointer<Visit>, _ read: (UInt32) -> String) {
            for row in visits {
                let id = row.id
                let name = read(id)
                let i = Int(row.group)
                if groups[i].full != nil {
                    if groups[i].full?.rows.updateValue(id, forKey: name) != nil { groups[i].full = nil }
                } else {
                    let hash = name.hashValue
                    if groups[i].compact?.updateValue(id, forKey: hash) != nil { groups[i].compact = nil }
                    if !wanted.isEmpty && !wanted.contains(hash) { continue }
                }
                let parent = groups[i].parent
                guard let known = level[parent]?[name] else { continue }
                if known == nil { level[parent]?.updateValue(id, forKey: name) }
                else { ambiguous.append((parent, name)) }
            }
        }
        rows.withUnsafeBufferPointer { visits in
            if let base, searchNames == nil, visits.count >= 32 {
                base.withOrderedNames(visits.lazy.map(\.id)) { read in
                    resolve(visits) { id in
                        id < baseCount && overrides[id] == nil ? read(id) : name(of: id)
                    }
                }
            } else {
                resolve(visits) { name(of: $0) }
            }
        }
        // The first sibling wins, which only a complete lookup tells.
        for (parent, name) in ambiguous { level[parent]?.removeValue(forKey: name) }
        childLookupLock.withLock {
            for group in groups where childLookupCache[group.parent] == nil {
                let parent = group.parent
                if var lookup = group.full {
                    compactChildren.remove(parent)
                    lookup.slot = trackChildLookup(parent, count: lookup.rows.count)
                    childLookupCache[parent] = lookup
                } else if let index = group.compact {
                    compactChildren.install(index, for: parent)
                }
            }
            for (parent, names) in level where names.count <= CompactChildLookups.verifiedLimit && compactChildren.contains(parent) {
                for (name, id) in names {
                    if let id { compactChildren.remember(name, id: id, in: parent) }
                }
            }
        }
    }

    private func cachedChildLookup(for parent: UInt32) -> ChildLookup? {
        guard let cached = childLookupCache[parent] else { return nil }
        if Self.smallLookupWeight(cached.rows.count) > 0 { smallLookupUse.touch(cached.slot) }
        else { childLookupUse.touch(cached.slot) }
        return cached
    }

    private func childLookup(for parent: UInt32, children: [UInt32]? = nil,
                             prepared: SubtreeRows = SubtreeRows()) -> ChildLookup {
        if let cached = childLookupLock.withLock({ cachedChildLookup(for: parent) }) { return cached }
        var lookup = ChildLookup()
        for id in children ?? childIDs(of: parent) where isLive(id) {
            let childName = name(of: id, prepared: prepared)
            if lookup.rows[childName] == nil {
                lookup.rows[childName] = id
            } else {
                lookup.hasDuplicateNames = true
            }
        }
        return childLookupLock.withLock {
            if let cached = cachedChildLookup(for: parent) { return cached }
            if lookup.rows.count > Self.fullLookupRows, listingParent != parent { return lookup }
            compactChildren.remove(parent)
            lookup.slot = trackChildLookup(parent, count: lookup.rows.count)
            childLookupCache[parent] = lookup
            return lookup
        }
    }

    private func trackChildLookup(_ parent: UInt32, count: Int) -> Int {
        let cost = Self.smallLookupWeight(count)
        if cost > 0 {
            let slot = smallLookupUse.insert(parent, cost: cost)
            while let oldest = smallLookupUse.victim { discardChildLookup(oldest) }
            return slot
        }
        let slot = childLookupUse.insert(parent, cost: Self.largeLookupWeight(count))
        while let oldest = childLookupUse.victim { demoteChildLookup(oldest) }
        return slot
    }

    private func demoteChildLookup(_ parent: UInt32) {
        guard let lookup = childLookupCache.removeValue(forKey: parent) else { return }
        stopTrackingLookup(slot: lookup.slot, count: lookup.rows.count)
        if !lookup.hasDuplicateNames { compactChildren.retain(lookup.rows, for: parent) }
    }

    private func discardChildLookup(_ parent: UInt32) {
        compactChildren.remove(parent)
        guard let lookup = childLookupCache.removeValue(forKey: parent) else { return }
        stopTrackingLookup(slot: lookup.slot, count: lookup.rows.count)
    }

    private func stopTrackingLookup(slot: Int, count: Int) {
        let cost = Self.smallLookupWeight(count)
        if cost > 0 { smallLookupUse.remove(slot, cost: cost) }
        else { childLookupUse.remove(slot, cost: Self.largeLookupWeight(count)) }
    }

    private func resizeLookup(_ parent: UInt32, from old: Int, to new: Int) {
        if new > Self.fullLookupRows, listingParent != parent {
            demoteChildLookup(parent)
            return
        }
        guard Self.smallLookupWeight(old) != Self.smallLookupWeight(new) ||
                Self.largeLookupWeight(old) != Self.largeLookupWeight(new),
              let slot = childLookupCache[parent]?.slot else { return }
        stopTrackingLookup(slot: slot, count: old)
        let replacement = trackChildLookup(parent, count: new)
        childLookupCache[parent]?.slot = replacement
    }

    private func removeCachedName(_ name: String, parent: Int32) {
        if parent >= 0 {
            invalidateActivityEdges(UInt32(parent))
            compactChildren.remove(name, from: UInt32(parent))
            if !previousChildren.isEmpty { previousChildren[UInt32(parent)] = nil }
            if !namedChildren.isEmpty { namedChildren[UInt32(parent)]?.removeValue(forKey: name) }
        }
        guard parent >= 0, let ambiguous = childLookupCache[UInt32(parent)]?.hasDuplicateNames else { return }
        let parent = UInt32(parent)
        if ambiguous {
            // Unlinking the first row can expose a second row with the same name.
            discardChildLookup(parent)
        } else if childLookupCache[parent]?.remove(name) == true,
                  let count = childLookupCache[parent]?.rows.count {
            resizeLookup(parent, from: count + 1, to: count)
        }
    }

    /// Payload counts, excluding allocator slack, VM residency and dictionary overhead.
    /// The mapped file length is deliberately separate from the in-memory tables.
    package var residentIndexUsage: [String: Int] {
        var bytes = base?.columnBytes ?? [:]
        bytes["mappedFileLength"] = base?.byteCount ?? 0
        bytes["identitySlots"] = identityToID.bytes
        bytes["childHeads"] = firstChildByParent.count * MemoryLayout<Int32>.stride
        bytes["siblingLinks"] = nextSiblings.payloadBytes
        bytes["searchNames"] = searchNames?.bytes.count ?? 0
        // Live payloads only. Dictionary buckets, heap strings and allocator
        // slack are not included. Never add the file mapping to this sum.
        bytes["overrideValues"] = overrides.count * MemoryLayout<FileMetadata>.stride
        bytes["changedTotals"] = totalsOverrides.count * MemoryLayout<DirectoryTotals>.stride
        bytes["deletedIDs"] = deletedOverlay.count * MemoryLayout<UInt32>.stride
        bytes["appendedNames"] = appended.names.count + appended.nameLengths.payloadBytes
        bytes["appendedIdentities"] = appended.devices.payloadBytes + appended.inodes.payloadBytes
        bytes["appendedAttributes"] = appended.allocations.payloadBytes + appended.logicalSizes.count * 8
            + appended.flags.count * 4 + appended.extendedFlags.payloadBytes
            + appended.linkCounts.payloadBytes + appended.cloneReferenceCounts.payloadBytes
            + appended.modificationSeconds.payloadBytes + appended.modificationNanoseconds.payloadBytes
        bytes["overlayLinks"] = (parentOverrides.count + firstChildOfOtherRows.count) * 8
        childLookupLock.withLock {
            bytes["compactLookups"] = compactChildren.payloadBytes
            bytes["fullLookupEntries"] = childLookupCache.values.reduce(0) {
                $0 + $1.rows.count * (MemoryLayout<String>.stride + MemoryLayout<UInt32>.stride)
            }
        }
        bytes["appendedTotals"] = appended.logicalTotals.count * 6 * MemoryLayout<Int64>.stride
        bytes["appendedNavigation"] = appended.nameOffsets.count * 4 + appended.parents.count * 4
            + appended.kinds.count + appended.deleted.count + appended.totalIndices.payloadBytes
        return bytes
    }

    /// Obtain a COW view under the writer; build the bitmap without its lock.
    struct IdentityPacking: @unchecked Sendable {
        fileprivate let original: IdentityIndex
        fileprivate let candidate: IdentityIndex
        func prepare() { candidate.pack() }
    }

    func idlePacking() -> IdentityPacking? {
        guard identityToID.canPack else { return nil }
        return .init(original: identityToID, candidate: identityToID.copy())
    }

    @discardableResult
    func installPacking(_ work: IdentityPacking) -> Bool {
        guard identityToID === work.original, identityToID.mutation == work.candidate.mutation else { return false }
        identityToID = work.candidate
        return true
    }

    package func trimIdleIndex(pack: Bool = true) {
        if pack { identityToID.pack() }
        releaseNameSearchResources()
        clearLookupCaches()
        base?.trimIdleBlocks()
    }

    private func clearLookupCaches() {
        deniedRows.removeAll()
        activityEdges.removeAll()
        activityEdgeCount = 0
        activitySizes.removeAll()
        activityResults.removeAll()
        activityRows.removeAll()
        childLookupCache.removeAll()
        compactChildren = CompactChildLookups()
        namedChildren.removeAll()
        previousChildren.removeAll()
        smallLookupUse.removeAll()
        childLookupUse.removeAll()
        recentComparisons.removeAll()
        priorComparisons.removeAll()
        listingComparisons.removeAll()
    }

    private func append(_ record: FileMetadata, parent: Int32) -> UInt32 {
        var path = record.path
        return path.withUTF8 { pathBytes in
            let nameBytes = UnsafeBufferPointer(
                start: pathBytes.baseAddress!.advanced(by: pathBytes.count - record.nameBytes.count),
                count: record.nameBytes.count
            )
            return append(RecordFields(record, nameBytes: nameBytes), parent: parent)
        }
    }

    private func append(_ fields: RecordFields, parent: Int32) -> UInt32 {
        let id = UInt32(count)
        let nameOffset = UInt32(appended.names.count)
        appended.names.append(contentsOf: fields.nameBytes)
        appendColumns(fields, parent: parent, nameOffset: nameOffset)
        liveCount += 1
        if parent >= 0 {
            let parentID = UInt32(parent)
            let parentSlot = firstChildSlot(of: parentID)
            nextSiblings.append(firstChild(of: parentID, slot: parentSlot))
            setFirstChild(Int32(id), of: parentID, slot: parentSlot)
            prependCachedChild(id, parent: parentID, nameBytes: fields.nameBytes)
        } else {
            nextSiblings.append(-1)
        }
        setIdentityID(id, for: fields.identity)
        return id
    }

    private func prependCachedChild(_ id: UInt32, parent: UInt32, nameBytes: UnsafeBufferPointer<UInt8>) {
        prependCachedChild(id, parent: parent, name: String(decoding: nameBytes, as: UTF8.self))
    }

    private func prependCachedChild(_ id: UInt32, parent: UInt32, name: @autoclosure () -> String) {
        invalidateActivityEdges(parent)
        if !previousChildren.isEmpty { previousChildren[parent] = nil }
        if !namedChildren.isEmpty { namedChildren[parent]?.updateValue(id, forKey: name()) }
        compactChildren.insert(id, named: name(), in: parent)
        guard !childLookupCache.isEmpty, let count = childLookupCache[parent]?.rows.count else { return }
        // The new row becomes the first child, including duplicate names.
        childLookupCache[parent]?.prepend(id, named: name())
        if let newCount = childLookupCache[parent]?.rows.count {
            resizeLookup(parent, from: count, to: newCount)
        }
    }

    private func appendColumns(_ fields: RecordFields, parent: Int32, nameOffset: UInt32) {
        if Self.shouldProbe(kind: fields.kind, logical: fields.logicalSize, allocated: fields.allocatedSize,
                            flags: fields.flags, extended: fields.extendedFlags) {
            allocationProbeRows.insert(UInt32(count))
        }
        appended.nameOffsets.append(nameOffset)
        appended.nameLengths.append(UInt32(fields.nameBytes.count))
        appended.parents.append(parent)
        appended.devices.append(logical: fields.identity.deviceID, physical: fields.physicalDeviceID)
        appended.inodes.append(reference: fields.identity.fileID, paired: fields.cloneID ?? 0)
        appended.kinds.append(fields.kind.rawValue)
        appended.logicalSizes.append(fields.logicalSize)
        appended.allocations.append(reference: fields.allocatedSize, paired: fields.dataAllocatedSize)
        appended.linkCounts.append(fields.linkCount)
        appended.cloneReferenceCounts.append(fields.cloneReferenceCount)
        appended.flags.append(fields.flags)
        appended.extendedFlags.append(fields.extendedFlags)
        appended.modificationSeconds.append(fields.modificationSeconds)
        appended.modificationNanoseconds.append(fields.modificationNanoseconds)
        let isDirectory = fields.kind == .directory
        appended.totalIndices.append(isDirectory: isDirectory)
        if isDirectory {
            firstChildByParent.append(-1)
            appended.logicalTotals.append(0)
            appended.allocatedTotals.append(0)
            appended.fileCounts.append(0)
            appended.directoryCounts.append(1)
            appended.uniqueAllocatedTotals.append(0)
            appended.freeableTotals.append(0)
        }
        appended.deleted.append(0)
    }

    private func setMetadata(_ record: FileMetadata, at id: UInt32, replacing old: FileMetadata) {
        if Self.shouldProbe(kind: record.kind, logical: record.logicalSize, allocated: record.allocatedSize,
                            flags: record.flags, extended: record.extendedFlags) {
            allocationProbeRows.insert(id)
        } else if !allocationProbeRows.isEmpty {
            allocationProbeRows.remove(id)
        }
        if id < baseCount {
            // Track a conservative union over this base. Unchanged columns can
            // skip the decode/compare pass even when many rows were updated.
            // The two paired columns contain XORs, not their logical values.
            if record.physicalDeviceID != old.physicalDeviceID { changedColumns.insert(.physicalDeviceIDs) }
            if record.logicalSize != old.logicalSize { changedColumns.insert(.logicalSizes) }
            if record.allocatedSize != old.allocatedSize { changedColumns.insert(.allocatedSizes) }
            if record.allocatedSize ^ record.dataAllocatedSize != old.allocatedSize ^ old.dataAllocatedSize {
                changedColumns.insert(.dataAllocatedSizes)
            }
            if record.linkCount != old.linkCount { changedColumns.insert(.linkCounts) }
            if record.identity.fileID ^ (record.cloneID ?? 0) != old.identity.fileID ^ (old.cloneID ?? 0) {
                changedColumns.insert(.cloneIDs)
            }
            if record.cloneReferenceCount != old.cloneReferenceCount { changedColumns.insert(.cloneReferenceCounts) }
            if record.flags != old.flags { changedColumns.insert(.flags) }
            if record.extendedFlags != old.extendedFlags { changedColumns.insert(.extendedFlags) }
            if record.modificationSeconds != old.modificationSeconds { changedColumns.insert(.modificationSeconds) }
            if record.modificationNanoseconds != old.modificationNanoseconds { changedColumns.insert(.modificationNanoseconds) }
            overrides[id] = record
            return
        }
        let index = Int(id) - baseCount
        appended.devices.set(at: index, logical: record.identity.deviceID, physical: record.physicalDeviceID)
        appended.inodes.set(at: index, reference: record.identity.fileID, paired: record.cloneID ?? 0)
        if appended.kinds[index] != record.kind.rawValue { appended.kindsChanged = true }
        appended.kinds[index] = record.kind.rawValue
        appended.logicalSizes[index] = record.logicalSize
        appended.allocations.set(at: index, reference: record.allocatedSize, paired: record.dataAllocatedSize)
        appended.linkCounts.set(record.linkCount, at: index)
        appended.cloneReferenceCounts.set(record.cloneReferenceCount, at: index)
        appended.flags[index] = record.flags
        appended.extendedFlags.set(record.extendedFlags, at: index)
        appended.modificationSeconds.set(record.modificationSeconds, at: index)
        appended.modificationNanoseconds.set(record.modificationNanoseconds, at: index)
    }

    private func setParent(_ parent: Int32, for id: UInt32) {
        if id < baseCount {
            parentOverrides[id] = parent
        } else {
            appended.parents[Int(id) - baseCount] = parent
        }
    }

    private func setName(_ name: String, for id: UInt32) {
        guard id >= baseCount else { return }
        let index = Int(id) - baseCount
        let bytes = Array(name.utf8)
        appended.nameOffsets[index] = UInt32(appended.names.count)
        appended.nameLengths.set(UInt32(bytes.count), at: index)
        bytes.withUnsafeBufferPointer { appended.names.append(contentsOf: $0) }
    }

    private func totals(of id: UInt32) -> DirectoryTotals {
        DirectoryTotals(
            logicalSize: value(.logicalTotals, id, as: Int64.self),
            allocatedSize: value(.allocatedTotals, id, as: Int64.self),
            fileCount: value(.fileCounts, id, as: Int64.self),
            directoryCount: value(.directoryCounts, id, as: Int64.self),
            uniqueAllocatedSize: value(.uniqueAllocatedTotals, id, as: Int64.self),
            freeableSize: value(.freeableTotals, id, as: Int64.self)
        )
    }

    private func setTotals(_ totals: DirectoryTotals, for id: UInt32) {
        if id < baseCount {
            totalsOverrides[id] = totals
            return
        }
        let index = Int(id) - baseCount
        let totalIndex = Int(appended.totalIndices[index])
        guard totalIndex >= 0 else { return }
        appended.logicalTotals[totalIndex] = totals.logicalSize
        appended.allocatedTotals[totalIndex] = totals.allocatedSize
        appended.fileCounts[totalIndex] = totals.fileCount
        appended.directoryCounts[totalIndex] = totals.directoryCount
        appended.uniqueAllocatedTotals[totalIndex] = totals.uniqueAllocatedSize
        appended.freeableTotals[totalIndex] = totals.freeableSize
    }

    private func propagate(_ delta: DirectoryTotals, from id: UInt32) {
        propagate(delta, including: value(.parents, id, as: Int32.self))
    }

    private func propagate(_ delta: DirectoryTotals, including ancestor: Int32) {
        var parent = ancestor
        while parent >= 0 {
            let id = UInt32(parent)
            setTotals(totals(of: id) + delta, for: id)
            parent = value(.parents, id, as: Int32.self)
        }
    }

    private func subtreeIDs(under root: UInt32) -> [UInt32] {
        var result: [UInt32] = []
        var pending = [root]
        while let current = pending.popLast() {
            guard isLive(current) else { continue }
            result.append(current)
            var child = firstChild(of: current), remaining = count
            while child >= 0, remaining > 0 {
                pending.append(UInt32(child))
                child = nextSiblings[Int(child)]
                remaining -= 1
            }
        }
        return result
    }

    private func markDeleted(_ id: UInt32) {
        guard isLive(id) else { return }
        liveCount -= 1
        if !allocationProbeRows.isEmpty { allocationProbeRows.remove(id) }
        if id < baseCount {
            deletedOverlay.insert(id)
        } else {
            appended.deleted[Int(id) - baseCount] = 1
        }
    }

    func isLive(_ id: UInt32) -> Bool {
        guard id < count else { return false }
        if id < baseCount {
            return !deletedOverlay.contains(id)
        }
        return appended.deleted[Int(id) - baseCount] == 0
    }

    private func rebuildDerivedIndexes(from base: MappedBinaryBase, background: Bool) {
        let count = base.recordCount
        let identityBuild: DispatchGroup?
        if !background && count >= 1_048_576 {
            let group = DispatchGroup()
            // The background task owns the identity table until the join.
            // Both builders read the same immutable mapped columns.
            let input = UncheckedTransfer((identityToID, base))
            DispatchQueue.global(qos: .userInitiated).async(group: group) {
                input.value.0.load(from: input.value.1)
            }
            identityBuild = group
        } else {
            identityBuild = nil
        }
        let ranks = base.directoryRanks
        firstChildByParent = ColumnBuffer(repeating: -1, count: base.directoryCount)
        nextSiblings = SiblingLinks()
        var otherHeads: [UInt32: Int32] = [:]
        base.withParentIDs { parentAt in
            firstChildByParent.withUnsafeMutableBufferPointer { children in
                nextSiblings.rebuild(rowCount: count) { id in
                    let parent = parentAt(id)
                    guard parent >= 0 else { return -1 }
                    let slot = ranks[Int(parent)]
                    if slot < 0 {
                        return otherHeads.updateValue(Int32(id), forKey: UInt32(parent)) ?? -1
                    }
                    let sibling = children[Int(slot)]
                    children[Int(slot)] = Int32(id)
                    return sibling
                }
            }
        }
        firstChildOfOtherRows = otherHeads
        liveCount = count
        if let identityBuild { identityBuild.wait() }
        else { identityToID.load(from: base) }
    }

    // Reuse the immutable directory totals ranks for mapped and appended rows.
    private func firstChildSlot(of parent: UInt32) -> Int? {
        let row = Int(parent)
        if let base {
            if row < base.recordCount {
                let rank = base.value(.totalIndices, parent, as: Int32.self)
                return rank >= 0 ? Int(rank) : nil
            }
            let rank = appended.totalIndices[row - base.recordCount]
            return rank >= 0 ? base.directoryCount + Int(rank) : nil
        }
        let rank = appended.totalIndices[row]
        return rank >= 0 ? Int(rank) : nil
    }

    private func firstChild(of parent: UInt32) -> Int32 {
        firstChild(of: parent, slot: firstChildSlot(of: parent))
    }

    private func firstChild(of parent: UInt32, slot: Int?) -> Int32 {
        if let slot { return firstChildByParent[slot] }
        return firstChildOfOtherRows[parent] ?? -1
    }

    private func setFirstChild(_ child: Int32, of parent: UInt32, slot: Int?) {
        if let slot {
            firstChildByParent[slot] = child
        } else {
            firstChildOfOtherRows[parent] = child >= 0 ? child : nil
        }
    }

    private func childIDs(of parent: UInt32) -> [UInt32] {
        guard parent < count else { return [] }
        var result: [UInt32] = []
        var current = firstChild(of: parent)
        var remaining = count + 1
        while current >= 0, remaining > 0 {
            let id = UInt32(current)
            result.append(id)
            current = nextSiblings[Int(current)]
            remaining -= 1
        }
        return result
    }

    private func unlink(_ id: UInt32, following predecessor: UInt32? = nil) {
        if let predecessor, nextSiblings[Int(predecessor)] == Int32(id) {
            nextSiblings[Int(predecessor)] = nextSiblings[Int(id)]
            nextSiblings[Int(id)] = -1
            return
        }
        let parentRow = value(.parents, id, as: Int32.self)
        guard parentRow >= 0 else { return }
        let parent = UInt32(parentRow)
        let parentSlot = firstChildSlot(of: parent)
        let first = firstChild(of: parent, slot: parentSlot)
        let next = nextSiblings[Int(id)]
        if first == Int32(id) {
            setFirstChild(next, of: parent, slot: parentSlot)
        } else {
            var previous = first
            while previous >= 0, nextSiblings[Int(previous)] != Int32(id) {
                previous = nextSiblings[Int(previous)]
            }
            if previous >= 0 {
                nextSiblings[Int(previous)] = next
            }
        }
        nextSiblings[Int(id)] = -1
    }

    static func containsASCIIFolded(_ text: UnsafeBufferPointer<UInt8>, query: [UInt8]) -> Bool {
        guard query.count <= text.count else { return false }
        for start in 0...(text.count - query.count) {
            var matched = true
            for offset in query.indices {
                let textByte = text[start + offset]
                if asciiLower(textByte) != query[offset] {
                    matched = false
                    break
                }
            }
            if matched { return true }
        }
        return false
    }

    static func asciiLower(_ byte: UInt8) -> UInt8 {
        byte >= 65 && byte <= 90 ? byte + 32 : byte
    }
}

private extension FileMetadata {
    var isStandaloneFile: Bool {
        kind == .file && linkCount == 1 && cloneReferenceCount <= 1
    }

    func value(_ column: BinaryColumn) -> Any? {
        switch column {
        case .deviceIDs: identity.deviceID
        case .fileIDs: identity.fileID
        case .physicalDeviceIDs: physicalDeviceID
        case .kinds: kind.rawValue
        case .logicalSizes: logicalSize
        case .allocatedSizes: allocatedSize
        case .dataAllocatedSizes: dataAllocatedSize
        case .linkCounts: linkCount
        case .cloneIDs: cloneID ?? 0
        case .cloneReferenceCounts: cloneReferenceCount
        case .flags: flags
        case .extendedFlags: extendedFlags
        case .modificationSeconds: modificationSeconds
        case .modificationNanoseconds: modificationNanoseconds
        default: nil
        }
    }
}
