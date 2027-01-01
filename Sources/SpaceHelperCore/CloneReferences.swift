import Foundation

/// Corrections to the current view of the index. The snapshot, its incremental
/// journal and SpaceActivity all continue to use the observations as recorded.
/// File rows share a single count per family. Only affected directories need
/// sums. A frozen rapid-change read can retain these value types independently.
struct CloneProjection {
    // A clone is shared by inodes. Each inode may in turn have several
    // directory entries. The two counts must never be inferred from each other.
    enum Key: Hashable {
        case clones(SharedAllocation.Key)
        case links(FileIdentity)

        static func clones(of identity: FileIdentity, clone: UInt64) -> Key {
            .clones(.init(device: identity.deviceID, id: clone == 0 ? identity.fileID : clone))
        }
    }

    struct Estimate: Equatable {
        let count: UInt32
        // A sole survivor can still share extents after a partial copy-on-write.
        let sharedFlags: UInt64

        init(_ count: UInt32, flags: UInt64 = 0) {
            self.count = max(1, count)
            sharedFlags = count == 1 ? flags & FileMetadata.sharedBlockFlags : 0
        }
    }

    // The initial build can correct hundreds of thousands of directories.
    // Keep the immutable row membership separate from mutable signed amounts.
    // Zero clears an existing correction without renumbering later slots.
    struct DirectoryAdjustments {
        private var ranks = DirectoryRanks()
        private var amounts = ColumnBuffer<Int64>()
        private var additions: [UInt32: Int64] = [:]

        var payloadBytes: Int {
            ranks.payloadBytes + amounts.count * MemoryLayout<Int64>.stride
                + additions.count * (MemoryLayout<UInt32>.stride + MemoryLayout<Int64>.stride)
        }

        mutating func pack() {
            // Build once on the private index. Only allocate the bitmap when
            // its cost is lower than the keys alone, even for sparse IDs.
            guard ranks.count == 0, additions.count >= 32_768, let last = additions.keys.max(),
                  (Int(last) / 32 + 1) * 8 < additions.count * 4 else { return }
            let index = DirectoryRanks.covering(additions.keys, through: last)
            var values = ColumnBuffer(repeating: Int64(0), count: index.directoryCount)
            values.withUnsafeMutableBufferPointer { buffer in
                for (row, value) in additions { buffer[Int(index[Int(row)])] = value }
            }
            ranks = index
            amounts = values
            additions.removeAll()
        }

        private func position(_ row: UInt32) -> Int? {
            guard row < ranks.count else { return nil }
            let rank = ranks[Int(row)]
            return rank < 0 ? nil : Int(rank)
        }

        subscript(row: UInt32) -> Int64? {
            get {
                guard let index = position(row) else { return additions[row] }
                let amount = amounts[index]
                return amount == 0 ? nil : amount
            }
            set {
                if let index = position(row) { amounts[index] = newValue ?? 0 }
                else { additions[row] = newValue }
            }
        }

        mutating func removeValue(forKey row: UInt32) -> Int64? {
            let value = self[row]
            if value != nil { self[row] = nil }
            return value
        }
    }

    var estimates: [Key: Estimate] = [:]
    // A write may split the inode of several hard links from its old
    // clone family. Only the path that was written gets a new raw row.
    var aliasClones: [UInt32: UInt64] = [:]
    var allocated = DirectoryAdjustments()
    var freeable: [UInt32: Int64] = [:]

    func file(_ item: FileMetadata, row: UInt32) -> FileMetadata {
        guard !estimates.isEmpty, item.kind == .file else { return item }
        let alias = aliasClones[row]
        let family = estimates[.clones(of: item.identity, clone: alias ?? item.cloneID ?? 0)]
        let links = estimates[.links(item.identity)]
        guard family != nil || links != nil else { return item }
        return item.replacing(path: item.path, clones: family?.count ?? item.cloneReferenceCount, links: links?.count, clone: alias,
                              extendedFlags: item.extendedFlags | (family?.sharedFlags ?? 0) | (links?.sharedFlags ?? 0))
    }

    func totals(_ raw: DirectoryTotals, row: UInt32) -> DirectoryTotals {
        var result = raw
        result.uniqueAllocatedSize += allocated[row] ?? 0
        result.freeableSize += freeable[row] ?? 0
        return result
    }
}

/// Membership is local to a store generation and never serialized. Track row
/// numbers, not paths. A directory rename therefore moves just its correction.
final class CloneReferences {
    typealias Key = CloneProjection.Key
    typealias Estimate = CloneProjection.Estimate
    typealias Lookup = (String) -> FileMetadata?

    // The common case is one row or a pair. Keep the two row IDs inline
    // and give larger families the same copy-on-write array as before.
    enum Members: RandomAccessCollection {
        case empty, one(UInt32), pair(UInt32, UInt32), many([UInt32])

        var startIndex: Int { 0 }
        var endIndex: Int {
            switch self {
            case .empty: 0
            case .one: 1
            case .pair: 2
            case .many(let rows): rows.count
            }
        }

        subscript(index: Int) -> UInt32 {
            switch self {
            case .one(let row) where index == 0: return row
            case .pair(let first, let second) where index == 0 || index == 1:
                return index == 0 ? first : second
            case .many(let rows): return rows[index]
            default: preconditionFailure("Invalid family index")
            }
        }

        mutating func append(_ row: UInt32) {
            switch consume self {
            case .empty: self = .one(row)
            case .one(let first): self = .pair(first, row)
            case .pair(let first, let second): self = .many([first, second, row])
            case .many(var rows):
                rows.append(row)
                self = .many(rows)
            }
        }

        // Preserve swap-with-last order, including which survivor gets sampled.
        mutating func detach(_ row: UInt32) -> Bool {
            switch consume self {
            case .empty:
                self = .empty
                return false
            case .one(let only):
                self = only == row ? .empty : .one(only)
                return only == row
            case .pair(let a, let b):
                if a == row { self = .one(b); return true }
                if b == row { self = .one(a); return true }
                self = .pair(a, b)
                return false
            case .many(var rows):
                guard let i = rows.firstIndex(of: row) else {
                    self = .many(rows)
                    return false
                }
                let last = rows.removeLast()
                if i < rows.count { rows[i] = last }
                self = rows.count == 2 ? .pair(rows[0], rows[1]) : .many(rows)
                return true
            }
        }
    }

    private struct Family {
        var rows = Members.empty
        var mixed = false
        var hardLinks = false
        var maximum: UInt32 = 0
        // A uniform clone family can be reweighted from its previous count
        // using just the resident parents. Keep uneven sizes and hard links
        // on the general path, where we evaluate each row independently.
        var uniformBytes: Int64 = -1

        mutating func append(_ row: UInt32, bytes: UInt64, links: UInt32) {
            let size = Int64(clamping: bytes)
            if rows.isEmpty { uniformBytes = size }
            if size != uniformBytes { uniformBytes = -1 }
            if links > 1 { hardLinks = true }
            rows.append(row)
        }

        mutating func load(row: UInt32, links: UInt32, clones: UInt32, in store: IndexStore) {
            let count = max(1, clones)
            if !rows.isEmpty && maximum != count { mixed = true }
            append(row, bytes: store.value(.allocatedSizes, row, as: UInt64.self), links: links)
            maximum = max(maximum, count)
        }

        var needsSample: Bool {
            // APFS counts inodes across the volume. A path count is only a
            // reason to recheck, never a substitute for the reported count.
            mixed || (hardLinks ? maximum > 1 : rows.count != Int(maximum))
        }
    }

    private var families: [Key: Family] = [:]
    private var changes: [Key: Estimate] = [:]
    private var pending = Set<Key>()
    private var inFlight = Set<Key>()
    private(set) var projection = CloneProjection()

    var familyCount: Int { families.count }
    var needsSamples: Bool { !pending.isEmpty }

    // This pass runs only on a private snapshot. Read the columns in row
    // order, then visit just one representative per suspect family.
    func build(in store: IndexStore, cancellation: ScanCancellation, lookup: Lookup?) -> Bool {
        var linkFamilies = [FileIdentity: UInt64]()
        func loadLink(_ identity: FileIdentity, row: UInt32, links: UInt32, clone: UInt64) {
            let key = Key.links(identity)
            let family = clone == 0 ? identity.fileID : clone
            if let previous = linkFamilies[identity], previous != family {
                linkFamilies[identity] = 0
                families[key]!.mixed = true
            } else {
                linkFamilies[identity] = family
            }
            families[key, default: Family()].load(row: row, links: 1, clones: links, in: store)
        }
        guard store.forEachSharingFile(cancellation: cancellation, { row, identity, clone, links, clones in
            if clones > 1 || (clone != 0 && clone != identity.fileID) {
                let key = Key.clones(of: identity, clone: clone)
                families[key, default: Family()].load(row: row, links: links, clones: clones, in: store)
            }
            if links > 1 {
                loadLink(identity, row: row, links: links, clone: clone)
            }
        }) else { return false }
        guard !families.isEmpty else { return true }
        // A newly cloned original may still have its initial count of one.
        // A pass in storage order avoids cold inode lookups for every family.
        guard store.forEachLiveIdentity(cancellation: cancellation, { row, identity in
            let key = Key.clones(of: identity, clone: 0)
            if families[key] != nil, store.value(.cloneReferenceCounts, row, as: UInt32.self) <= 1,
               let member = store.sharedMember(of: row), Key.clones(member.key) == key {
                families[key]!.load(row: row, links: store.value(.linkCounts, row, as: UInt32.self), clones: 1, in: store)
            }
            if linkFamilies[identity] != nil, store.value(.linkCounts, row, as: UInt32.self) == 1,
               store.value(.kinds, row, as: UInt8.self) == ItemKind.file.rawValue {
                loadLink(identity, row: row, links: 1, clone: store.value(.cloneIDs, row, as: UInt64.self))
            }
        }) else { return false }
        let samples = families.compactMap { key, family in
            family.needsSample ? (key, family.rows[0]) : nil
        }.sorted { $0.1 < $1.1 }
        var splits = [FileMetadata]()
        for (key, row) in samples {
            guard !cancellation.isCancelled, !Task.isCancelled else { return false }
            let family = families[key]!
            guard let lookup else {
                if family.mixed { changes[key] = Estimate(family.maximum) }
                continue
            }
            let probe = request(key, row: row, in: store)
            if let item = lookup(probe.path), let observed = probe.estimate(for: item) {
                if case .links(let identity) = key, linkFamilies[identity] == 0 { splits.append(item) }
                if family.mixed || observed.count != family.maximum || observed.sharedFlags != 0 {
                    changes[key] = observed
                }
            } else {
                // One inaccessible or disappearing path must not turn all
                // siblings into exclusive files. Keep the strongest evidence.
                if family.mixed { changes[key] = Estimate(family.maximum) }
                if family.rows.count > 1 { pending.insert(key) }
            }
        }
        for item in splits { synchronizeAliases(of: item, in: store, checkingAll: true) }
        guard flush(in: store, cancellation: cancellation), !cancellation.isCancelled, !Task.isCancelled else {
            return false
        }
        projection.allocated.pack()
        return !cancellation.isCancelled && !Task.isCancelled
    }

    /// Store the difference against the immutable raw contributions. A joint
    /// roll-up keeps the cost of large families proportional to their members
    /// and affected directories, even for deep trees.
    private struct Delta: Equatable {
        var bytes: Int64 = 0
        var freeable: Int64 = 0
        var reversed: Delta { Delta(bytes: -bytes, freeable: -freeable) }

        mutating func add(_ other: Delta) {
            bytes += other.bytes
            freeable += other.freeable
        }
    }

    private enum Transition { case insert, update, remove }

    private func delta(row: UInt32, _ transition: Transition, in store: IndexStore) -> Delta {
        let identity = store.identity(at: row)
        let group = Key.clones(of: identity, clone: projection.aliasClones[row] ?? store.value(.cloneIDs, row, as: UInt64.self))
        let inode = Key.links(identity)
        let rawClones = store.value(.cloneReferenceCounts, row, as: UInt32.self)
        let rawLinks = store.value(.linkCounts, row, as: UInt32.self)
        let bytes = store.value(.allocatedSizes, row, as: UInt64.self)
        let flags = store.value(.extendedFlags, row, as: UInt64.self)
        func contribution(_ family: Estimate?, _ links: Estimate?) -> DirectoryTotals {
            .file(kind: .file, logicalSize: 0, allocatedSize: bytes,
                  linkCount: links?.count ?? rawLinks, cloneReferenceCount: family?.count ?? rawClones,
                  extendedFlags: flags | (family?.sharedFlags ?? 0) | (links?.sharedFlags ?? 0))
        }
        let family = projection.estimates[group], hardLinks = projection.estimates[inode]
        let current = contribution(family, hardLinks)
        let difference: DirectoryTotals
        switch transition {
        case .insert: difference = current - contribution(nil, nil)
        case .remove: difference = contribution(nil, nil) - current
        case .update: difference = contribution(changes[group] ?? family, changes[inode] ?? hardLinks) - current
        }
        return Delta(bytes: difference.uniqueAllocatedSize, freeable: difference.freeableSize)
    }

    private func add(_ delta: Delta, at row: UInt32) {
        if delta.bytes != 0 {
            let sum = (projection.allocated[row] ?? 0) + delta.bytes
            projection.allocated[row] = sum == 0 ? nil : sum
        }
        if delta.freeable != 0 {
            let sum = (projection.freeable[row] ?? 0) + delta.freeable
            projection.freeable[row] = sum == 0 ? nil : sum
        }
    }

    private func propagate(_ delta: Delta, parent: Int32, in store: IndexStore) {
        guard delta != Delta() else { return }
        var next = parent
        while next >= 0 {
            let row = UInt32(next)
            add(delta, at: row)
            next = store.value(.parents, row, as: Int32.self)
        }
    }

    @discardableResult
    func flush(in store: IndexStore, cancellation: ScanCancellation? = nil) -> Bool {
        guard !changes.isEmpty else { return true }
        // A large family can be spread across thousands of compressed blocks.
        // Avoid repeatedly decoding each block in family order.
        var rows = [UInt32]()
        var level = [UInt32: Delta]()
        var updated = false
        for (key, target) in changes where projection.estimates[key] != target {
            guard let family = families[key] else { continue }
            updated = true
            if case .clones = key, !family.hardLinks, family.uniformBytes >= 0,
               let old = projection.estimates[key], old.count > 1, target.count > 1 {
                let delta = family.uniformBytes / Int64(target.count) - family.uniformBytes / Int64(old.count)
                guard delta != 0 else { continue }
                for row in family.rows {
                    let parent = store.value(.parents, row, as: Int32.self)
                    if parent >= 0 { level[UInt32(parent), default: Delta()].bytes += delta }
                }
            } else {
                rows.append(contentsOf: family.rows)
            }
        }
        guard updated else { changes.removeAll(); return true }
        rows.sort()
        var previous: UInt32?
        for (index, row) in rows.enumerated() {
            if index & 4095 == 0 && cancellation?.isCancelled == true { return false }
            // An inode and its family may have both changed in this batch.
            guard row != previous else { continue }
            previous = row
            let change = delta(row: row, .update, in: store)
            guard change != Delta() else { continue }
            let parent = store.value(.parents, row, as: Int32.self)
            if parent >= 0 { level[UInt32(parent), default: Delta()].add(change) }
        }
        while !level.isEmpty {
            if cancellation?.isCancelled == true { return false }
            var next = [UInt32: Delta]()
            for row in level.keys.sorted() {
                let change = level[row]!
                guard change != Delta() else { continue }
                add(change, at: row)
                let parent = store.value(.parents, row, as: Int32.self)
                if parent >= 0 { next[UInt32(parent), default: Delta()].add(change) }
            }
            level = next
        }
        for (key, estimate) in changes { projection.estimates[key] = estimate }
        changes.removeAll()
        store.invalidateCloneRows()
        return true
    }

    /// Register the original before inserting another hard link can change
    /// the identity lookup winner.
    func includeOriginal(of item: FileMetadata, excluding row: UInt32? = nil, in store: IndexStore) {
        guard let member = SharedAllocation.Member(item), member.shares else { return }
        func include(_ key: Key, identity: FileIdentity) {
            guard families[key] == nil, let original = store.identityID(for: identity),
                  original != row, store.isLive(original), let file = store.sharedMember(of: original) else { return }
            if case .clones(let group) = key {
                guard file.key == group else { return }
                // All hard links of the original inode join its first clone.
                if let links = families[.links(identity)] {
                    families[key, default: Family()].rows = links.rows
                    return
                }
            }
            families[key, default: Family()].append(original, bytes: UInt64(file.bytes), links: 1)
        }
        if item.cloneReferenceCount > 1 || member.key.id != item.identity.fileID {
            include(.clones(member.key), identity: .init(deviceID: member.key.device, fileID: member.key.id))
        }
        if item.linkCount > 1 { include(.links(item.identity), identity: item.identity) }
    }

    // An old row can already contain the newly observed count while a
    // previous sibling observation had temporarily overridden it.
    func observe(_ item: FileMetadata, in store: IndexStore) {
        guard let member = SharedAllocation.Member(item) else { return }
        synchronizeAliases(of: item, in: store)
        func update(_ key: Key, count: UInt32) {
            guard count > 0, families[key] != nil else { return }
            pending.remove(key)
            inFlight.remove(key)
            changes[key] = Estimate(count, flags: item.extendedFlags)
        }
        update(.clones(member.key), count: item.cloneReferenceCount)
        update(.links(item.identity), count: item.linkCount)
    }

    func insert(_ item: FileMetadata, row: UInt32, in store: IndexStore) {
        guard let member = SharedAllocation.Member(item) else { return }
        let family = Key.clones(member.key)
        let links = Key.links(item.identity)
        synchronizeAliases(of: item, in: store)
        func register(_ key: Key, count: UInt32, flags: UInt64 = 0) {
            families[key, default: Family()].append(row, bytes: item.allocatedSize, links: item.linkCount)
            inFlight.remove(key)
            guard count > 0 else { pending.insert(key); return }
            pending.remove(key)
            changes[key] = Estimate(count, flags: flags)
        }
        if item.cloneReferenceCount > 1 || member.key.id != item.identity.fileID || families[family] != nil {
            register(family, count: item.cloneReferenceCount, flags: item.extendedFlags)
        }
        if item.linkCount > 1 || families[links] != nil { register(links, count: item.linkCount, flags: item.extendedFlags) }
        if projection.estimates[family] != nil || projection.estimates[links] != nil {
            propagate(delta(row: row, .insert, in: store), parent: store.value(.parents, row, as: Int32.self), in: store)
        }
    }

    func remove(row: UInt32, subtree: Bool, in store: IndexStore, existing: FileMetadata? = nil,
                readClone: IndexStore.CloneReader? = nil) {
        guard !families.isEmpty else { return }
        let kind = store.value(.kinds, row, as: UInt8.self)
        if kind == ItemKind.directory.rawValue {
            let change = takeDirectory(row)
            if !subtree { propagate(change.reversed, parent: store.value(.parents, row, as: Int32.self), in: store) }
            return
        }
        // Detaching a descendant only needs the two family keys. Avoid
        // decoding sizes and reference counts for every row of a removed tree.
        guard kind == ItemKind.file.rawValue else { return }
        let identity = store.identity(at: row)
        let stored = existing.map { $0.cloneID ?? 0 } ?? readClone?(row, identity.fileID)
        let clone = projection.aliasClones[row] ?? stored
            ?? store.value(.cloneIDs, row, as: UInt64.self)
        let family = Key.clones(of: identity, clone: clone)
        let links = Key.links(identity)
        if !subtree, projection.estimates[family] != nil || projection.estimates[links] != nil {
            propagate(delta(row: row, .remove, in: store), parent: store.value(.parents, row, as: Int32.self), in: store)
        }
        projection.aliasClones[row] = nil
        detach(row, from: family)
        detach(row, from: links)
    }

    private func detach(_ row: UInt32, from key: Key) {
        guard families[key]?.rows.detach(row) == true else { return }
        inFlight.remove(key)
        changes[key] = nil
        if families[key]!.rows.isEmpty {
            families[key] = nil
            projection.estimates[key] = nil
            pending.remove(key)
        } else {
            pending.insert(key)
        }
    }

    // One COW event moves every name of this inode. Reassign the other
    // rows without creating synthetic writes, moves or history entries.
    private func synchronizeAliases(of item: FileMetadata, in store: IndexStore, checkingAll: Bool = false) {
        guard let clone = item.cloneID, let aliases = families[.links(item.identity)]?.rows,
              let first = aliases.first else { return }
        let next = Key.clones(of: item.identity, clone: clone)
        if !checkingAll {
            let known = projection.aliasClones[first] ?? store.value(.cloneIDs, first, as: UInt64.self)
            if Key.clones(of: item.identity, clone: known) == next { return }
        }
        var moved = false
        for row in aliases {
            let raw = store.value(.cloneIDs, row, as: UInt64.self)
            let previous = Key.clones(of: item.identity, clone: projection.aliasClones[row] ?? raw)
            guard previous != next else { continue }
            let parent = store.value(.parents, row, as: Int32.self)
            propagate(delta(row: row, .remove, in: store), parent: parent, in: store)
            detach(row, from: previous)
            projection.aliasClones[row] = raw == clone ? nil : clone
            let bytes = store.value(.allocatedSizes, row, as: UInt64.self)
            families[next, default: Family()].append(row, bytes: bytes, links: max(2, item.linkCount))
            propagate(delta(row: row, .insert, in: store), parent: parent, in: store)
            moved = true
        }
        if moved {
            changes[next] = Estimate(item.cloneReferenceCount, flags: item.extendedFlags)
            pending.remove(next)
            inFlight.remove(next)
            store.invalidateCloneRows()
        }
    }

    private func takeDirectory(_ row: UInt32) -> Delta {
        Delta(bytes: projection.allocated.removeValue(forKey: row) ?? 0,
              freeable: projection.freeable.removeValue(forKey: row) ?? 0)
    }

    func moveDirectory(_ row: UInt32, from old: Int32, to new: Int32, in store: IndexStore) {
        guard old != new else { return }
        let change = Delta(bytes: projection.allocated[row] ?? 0, freeable: projection.freeable[row] ?? 0)
        propagate(change.reversed, parent: old, in: store)
        propagate(change, parent: new, in: store)
    }

    struct Request {
        let key: Key
        let identity: FileIdentity
        let path: String

        func read(_ lookup: Lookup) -> Estimate? {
            lookup(path).flatMap(estimate(for:))
        }

        func estimate(for item: FileMetadata) -> Estimate? {
            guard item.kind == .file, item.path == path, item.identity == identity else { return nil }
            switch key {
            case .clones(let group):
                guard SharedAllocation.Member(item)?.key == group, item.cloneReferenceCount > 0 else { return nil }
                return Estimate(item.cloneReferenceCount, flags: item.extendedFlags)
            case .links:
                return item.linkCount > 0 ? Estimate(item.linkCount, flags: item.extendedFlags) : nil
            }
        }
    }

    private func request(_ key: Key, row: UInt32, in store: IndexStore) -> Request {
        Request(key: key, identity: store.identity(at: row), path: store.path(of: row))
    }

    /// A removal or a COW split leaves no fresh count for the old family.
    /// Read one survivor outside the writer queue and discard stale replies.
    func retryInFlight() {
        pending.formUnion(inFlight)
        inFlight.removeAll()
    }

    func requests(in store: IndexStore, limit: Int) -> [Request] {
        var result = [Request]()
        while result.count < limit, let key = pending.popFirst() {
            guard let rows = families[key]?.rows, let row = rows.last else { continue }
            inFlight.insert(key)
            result.append(request(key, row: row, in: store))
        }
        return result
    }

    func accept(_ samples: [(Request, Estimate?)], in store: IndexStore) {
        for (request, estimate) in samples {
            guard inFlight.remove(request.key) != nil, let estimate else { continue }
            changes[request.key] = estimate
        }
        flush(in: store)
    }
}
