import Foundation

/// One restored checkpoint. Workers see only immutable columns and their
/// private copy of the overlays. Neither the activity nor the event cursor
/// is writable by this job.
final class SharedAllocationPreparation: @unchecked Sendable {
    private(set) weak var source: IndexStore?
    let revision: UInt64
    let cursor: UInt64
    let journal: String
    let base: ObjectIdentifier?
    private let cancellation = ScanCancellation()
    private let condition = NSCondition()
    private var finished = false
    private var result: SharedAllocation?

    init(store: IndexStore, journal: String, queue: DispatchQueue, diagnostics: DiagnosticsRecorder?) {
        self.journal = journal
        source = store
        revision = store.revision
        cursor = store.lastEventID
        base = store.base.map(ObjectIdentifier.init)
        let input = UncheckedTransfer(store.copyForReadingMetadata())
        queue.async { [self] in
            guard !cancellation.isCancelled else { return }
            let start = ProcessInfo.processInfo.systemUptime
            let allocation = input.value.makeSharedAllocation(cancellation: cancellation)
            finish(allocation)
            diagnostics?.recordStage("shared_allocation_prepare", since: start)
        }
    }

    private func finish(_ allocation: SharedAllocation?) {
        condition.withLock {
            guard !finished else { return }
            result = allocation
            finished = true
            condition.broadcast()
        }
    }

    func cancel() {
        cancellation.cancel()
        finish(nil)
    }

    var isReady: Bool { condition.withLock { finished } }

    func wait() {
        condition.withLock { while !finished { condition.wait() } }
    }

    func take() -> SharedAllocation? {
        condition.withLock {
            defer { result = nil }
            return cancellation.isCancelled ? nil : result
        }
    }
}

/// Counts the known paths that share the same blocks, so that a change can be
/// charged with what it did to the disk. Clones have one clone ID, and hard
/// links one inode. The space is added with the first path and freed with the
/// last. A clone that was partly rewritten gets an ID of its own and counts in
/// full, because APFS does not say how much of it is still shared.
struct SharedAllocation: Equatable {
    struct Key: Hashable {
        let device: Int32
        let id: UInt64
    }

    /// One path to a file.
    struct Member: Equatable {
        let key: Key
        var bytes: Int64
        /// The metadata shows that other paths can use the same blocks. The
        /// original of a clone does not, unless it was read again since.
        var shares: Bool

        init?(kind: ItemKind, device: Int32, inode: UInt64, clone: UInt64, links: UInt32, clones: UInt32, allocated: UInt64) {
            guard kind == .file else { return nil }
            key = Key(device: device, id: clone == 0 ? inode : clone)
            bytes = Int64(clamping: allocated)
            shares = links > 1 || clones > 1 || key.id != inode
        }

        init?(_ file: FileMetadata) {
            self.init(kind: file.kind, device: file.identity.deviceID, inode: file.identity.fileID, clone: file.cloneID ?? 0,
                      links: file.linkCount, clones: file.cloneReferenceCount, allocated: file.allocatedSize)
        }
    }

    private struct Group: Equatable {
        var paths: UInt32
        var bytes: Int64

        mutating func load(bytes: Int64, isNewest: Bool) {
            paths += 1
            if isNewest { self.bytes = bytes }
        }
    }
    private var groups: [Key: Group] = [:]

    var count: Int { groups.count }
    func contains(_ key: Key) -> Bool { groups[key] != nil }
    func bytes(of key: Key) -> Int64? { groups[key]?.bytes }

    /// Returns the space the path added. `original` finds a path whose own
    /// metadata does not show yet that it shares its blocks.
    mutating func add(_ member: Member, original: (Key) -> Member?) -> Int64 {
        if groups[member.key] == nil {
            guard member.shares else { return member.bytes }
            guard let first = original(member.key) else {
                groups[member.key] = Group(paths: 1, bytes: member.bytes)
                return member.bytes
            }
            groups[member.key] = Group(paths: 1, bytes: first.bytes)
        }
        let before = groups[member.key]!.bytes
        groups[member.key]!.paths += 1
        groups[member.key]!.bytes = member.bytes
        return member.bytes - before
    }

    /// Returns the space the path freed.
    mutating func remove(_ member: Member) -> Int64 {
        guard let group = groups[member.key] else { return member.bytes }
        guard group.paths == 1 else {
            groups[member.key]!.paths -= 1
            return 0
        }
        groups[member.key] = nil
        return group.bytes
    }

    /// A path keeps its group when it moves, even as the only one left. The
    /// index may no longer find it by its inode.
    mutating func move(_ old: Member?, to new: Member?, original: (Key) -> Member?) -> (freed: Int64, added: Int64) {
        var new = new
        if let key = new?.key, key == old?.key, contains(key) { new?.shares = true }
        let freed = old.map { remove($0) } ?? 0
        return (freed, new.map { add($0, original: original) } ?? 0)
    }

    /// Returns the change in space after a path was read again. Its size also
    /// holds for the other paths, whose own rows may still have an older one.
    mutating func update(_ old: Member?, to new: Member?, original: (Key) -> Member?) -> Int64 {
        guard let old, let new, old.key == new.key else {
            let freed = old.map { remove($0) } ?? 0
            return (new.map { add($0, original: original) } ?? 0) - freed
        }
        guard let group = groups[new.key] else {
            if new.shares { groups[new.key] = Group(paths: 1, bytes: new.bytes) }
            return new.bytes - old.bytes
        }
        groups[new.key]!.bytes = new.bytes
        return new.bytes - group.bytes
    }

    /// Load every path that shows its sharing, and then the originals.
    /// The size comes from the path that was modified last.
    mutating func load(_ member: Member, isNewest: Bool) {
        groups[member.key, default: Group(paths: 0, bytes: 0)].load(bytes: member.bytes, isNewest: isNewest)
    }
}
