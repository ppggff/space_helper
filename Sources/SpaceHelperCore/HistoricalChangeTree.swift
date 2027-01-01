import Foundation

/// An immutable historical outline. Only a component and integer links are
/// stored per node. Materialize paths and presentation rows when requested.
/// The builder's lookup table is not part of the cached result.
struct HistoricalChangeTree: Sendable {
    typealias ID = Int32

    struct Flags: BitwiseCopyable, OptionSet, Hashable, Sendable {
        let rawValue: UInt8
        static let directory = Self(rawValue: 1)
        static let folded = Self(rawValue: 2)
        static let unavailable = Self(rawValue: 4)
        static let missing = Self(rawValue: 8)
        static let hasUnknown = Self(rawValue: 16)
        static let ownUnknown = Self(rawValue: 32)
        static let groupedFiles = Self(rawValue: 64)
    }

    struct Amounts: Hashable, Sendable {
        var net: Int64 = 0
        var up: Int64 = 0
        var down: Int64 = 0
        var peak: UInt64 = 0
        var flags: Flags = []
    }

    struct Row {
        let first: ID
        let next: ID
        let flags: Flags
        let amounts: Amounts
        var directory: Bool { flags.contains(.directory) }
        var net: Int64 { amounts.net }
        var up: Int64 { amounts.up }
        var down: Int64 { amounts.down }
        var peak: UInt64 { amounts.peak }
        var unknown: Int64 { net - (up + down) }
    }

    // Exact, immutable suffixes can share a link. A link never records the
    // owning path: readers supply the parent as they descend.
    struct Link: BitwiseCopyable, Hashable, Sendable {
        let name: ID
        let first: ID
        let next: ID
        let amounts: ID
    }

    private let links: Links
    private let names: Components
    private let amounts: [Amounts]
    private let spellings: [ID: String]
    let estimatedBytes: Int
    let deepFolderCount: Int

    var directory: String { names[0] }

    subscript(id: ID) -> Row {
        let link = links[Int(id)]
        let values = amounts[Int(link.amounts)]
        return Row(first: link.first, next: link.next, flags: values.flags,
                   amounts: values)
    }

    func component(_ id: ID) -> String { names[Int(links[Int(id)].name)] }

    func path(_ child: ID, under parent: String) -> String {
        spellings[child] ?? PathRules.join(parent, component(child))
    }

    func forEachChild(of id: ID, _ visit: (ID, Row) throws -> Void) rethrows {
        var child = links[Int(id)].first
        while child >= 0 {
            let row = self[child]
            try visit(child, row)
            child = row.next
        }
    }

    init(directory: String, history: TimelineHistory, blocked: Set<String>) throws {
        try self.init(directory: directory, root: history.root, buckets: history.buckets,
                      byPath: history.byPath, blocked: blocked, history: history)
    }

    init(directory: String, root: String, buckets: [ActivityBucket], byPath: Bool,
         blocked: Set<String>, history: TimelineHistory? = nil) throws {
        var builder = Builder(directory: directory, root: root, buckets: buckets, blocked: blocked,
                              timeline: history != nil)
        func projection(_ bucket: ActivityBucket) -> TimelineBucket.Projection {
            .init(bucket, byPath: byPath, history: history)
        }
        var ahead: ReadAhead?
        for i in buckets.indices {
            try Task.checkCancellation()
            let view = ahead?.read() ?? TimelineBucket(buckets[i], projection: projection(buckets[i]))
            ahead = nil
            try Task.checkCancellation()
            if directory == root, !builder.hidden, (view.table?.nodes.count ?? 0) >= 8192,
               i + 1 < buckets.count, let next = buckets[i + 1].cold,
               next.nodeCount >= 8192, next.cost <= ActivitySegment.cache.budget {
                ahead = ReadAhead(buckets[i + 1], projection: projection(buckets[i + 1]))
            }
            try builder.merge(view, root: root)
        }
        var output = try builder.finish()
        deepFolderCount = output.deepFolderCount
        builder.rows = .init()
        builder.deltas = .init()
        output.recent = .init()
        output.known = [:]
        if builder.names.count > 4096 && (history == nil || builder.names.count > output.links.count) {
            try output.compactNames(&builder.names)
        }
        links = try Links(output.links, compact: history != nil)
        output.links = .init()
        amounts = output.amounts
        spellings = output.spellings
        names = try Components(builder.names)
        estimatedBytes = links.cost + names.cost
            + amounts.capacity * MemoryLayout<Amounts>.stride + builder.extraBytes
    }
}

private extension HistoricalChangeTree {
    /// A single helper decodes the next large closed hour. The caller can
    /// perform the decode itself if the worker is busy. Only the consumer
    /// merges results, in order. Cancelled requests leave no queued owners.
    final class ReadAhead: @unchecked Sendable {
        private static let queue = DispatchQueue(label: "space-helper.history.decode", qos: .userInitiated)
        private let bucket: ActivityBucket
        private let projection: TimelineBucket.Projection
        private let lock = NSLock()
        private var result: TimelineBucket?

        init(_ bucket: ActivityBucket, projection: TimelineBucket.Projection) {
            self.bucket = bucket
            self.projection = projection
            Self.queue.async { [weak self] in _ = self?.read() }
        }

        func read() -> TimelineBucket {
            lock.withLock {
                if let result { return result }
                let value = TimelineBucket(bucket, projection: projection)
                result = value
                return value
            }
        }
    }

    struct Input: BitwiseCopyable {
        let name: ID
        let parent: ID
        // The lookup chains are no longer needed during postorder reduction.
        // Reuse the same field for the first finalized child.
        var link: ID = -1
        // Nonnegative values index deltas. A negative value instead holds
        // the complemented ID of a still-unexpanded zero child list.
        var amount: ID = 0
        var flags: Flags = []
    }

    // Closed hours often contain large directory trees whose amounts are all
    // zero. The fold markers can still hide a file from another hour. Keep
    // these branches immutable until another bucket actually touches them.
    struct ZeroBranch: BitwiseCopyable, Hashable {
        let name: ID
        let first: ID
        let next: ID
        let folded: Bool
    }

    struct ZeroForest {
        var links = ColumnBuffer<ZeroBranch>()
        var recent = ColumnBuffer<ID>()

        mutating func append(_ item: ZeroBranch) -> ID {
            let slot = item.hashValue & (recent.count - 1)
            let candidate = recent[slot]
            if candidate >= 0 && links[Int(candidate)] == item { return candidate }
            let id = ID(links.count)
            links.append(item)
            recent[slot] = id
            return id
        }

        struct Visible: BitwiseCopyable {
            let first: ID
            let count: Int32
        }

        // Children and the next sibling always have smaller IDs. A fully
        // known zero disappears only after the last bucket has been read.
        mutating func project(_ rows: ColumnBuffer<Input>, into output: inout Output,
                              opaque: Bool, timeline: Bool) throws -> ColumnBuffer<Visible> {
            recent = .init()
            defer { links = .init() }
            guard timeline, !links.isEmpty else { return .init() }
            // A later hour can take over part or all of a shared branch.
            // Retain only lists that survived merging and access checks.
            var needed = ColumnBuffer<Bool>(repeating: false, count: links.count)
            for row in rows where row.amount < 0 { needed[Int(~row.amount)] = true }
            var count = 0
            for i in links.indices.reversed() {
                if i.isMultiple(of: 8192) { try Task.checkCancellation() }
                guard needed[i] else { continue }
                count += 1
                let item = links[i]
                if item.first >= 0 { needed[Int(item.first)] = true }
                if item.next >= 0 { needed[Int(item.next)] = true }
            }
            guard count > 0 else { return .init() }
            output.links.reserveCapacity(count)
            let unknown = output.intern(Amounts(flags: [.directory, .hasUnknown, .ownUnknown]))
            let ancestor = output.intern(Amounts(flags: [.directory, .hasUnknown]))
            var visible = ColumnBuffer<Visible>()
            visible.reserveCapacity(links.count)
            let empty = Visible(first: -1, count: 0)
            for (i, link) in links.enumerated() {
                if i.isMultiple(of: 4096) { try Task.checkCancellation() }
                guard needed[i] else { visible.append(empty); continue }
                let next = link.next < 0 ? empty : visible[Int(link.next)]
                let child = link.first < 0 ? empty : visible[Int(link.first)]
                guard opaque || link.folded || child.first >= 0 else {
                    visible.append(next)
                    continue
                }
                let node = Link(name: link.name, first: child.first, next: next.first,
                                amounts: opaque || link.folded ? unknown : ancestor)
                let first = output.append(node, spelling: nil)
                visible.append(Visible(first: first, count: next.count + child.count + 1))
            }
            return visible
        }
    }


    struct Builder {
        var zeros = ZeroForest()
        var rows = ColumnBuffer(repeating: Input(name: 0, parent: -1, flags: .directory), count: 1)
        var deltas = ColumnBuffer<Int64>(repeating: 0, count: 1)
        var names: [String]
        var symbols = [String: ID]()
        var spellings = [ID: String]()
        var extraBytes = 0
        var variants = [ID: String]()
        var heads: ColumnBuffer<ID>
        var blockedIDs = [ID]()
        let directory: String
        let hidden: Bool
        let merging: Bool
        let timeline: Bool
        var opaque = false

        init(directory: String, root: String, buckets: [ActivityBucket], blocked: Set<String>, timeline: Bool) {
            self.directory = directory
            self.timeline = timeline
            names = [directory]
            hidden = blocked.contains { PathRules.contains(directory, under: $0) }
            merging = buckets.count > 1
            let estimate = buckets.reduce(0) { $0 + ($1.cold?.nodeCount ?? $1.paths.count) }
            var capacity = 256
            if merging && !hidden {
                let target = min(directory == root ? 4_194_304 : 262_144, estimate / 2)
                while capacity < target { capacity *= 2 }
            }
            heads = ColumnBuffer(repeating: -1, count: capacity)
            if hidden { rows[0].flags.insert(.missing); return }
            if directory == root { rows.reserveCapacity(min(estimate + blocked.count, 4_194_304)) }
            for path in blocked where PathRules.contains(path, under: directory) {
                let id = internPath(path)
                rows[Int(id)].flags.insert(.unavailable)
                if timeline { blockedIDs.append(id) }
            }
        }

        mutating func add(_ delta: Int64, at i: Int) {
            guard delta != 0 else { return }
            if rows[i].amount == 0 {
                rows[i].amount = ID(deltas.count)
                deltas.append(delta)
            } else {
                deltas[Int(rows[i].amount)] += delta
            }
        }

        mutating func internPath(_ path: String) -> ID {
            var cursor = path, names = [String]()
            while cursor != directory, let parent = PathRules.parentOfNormalizedPath(cursor) {
                names.append(Self.name(cursor))
                cursor = parent
            }
            var parent: ID = 0
            for name in names.reversed() {
                parent = intern(name, parent: parent, remember: true)
            }
            return parent
        }

        static func name(_ path: String) -> String {
            let bytes = path.utf8
            guard let slash = bytes.lastIndex(of: 47) else { return path }
            return String(decoding: bytes[bytes.index(after: slash)...], as: UTF8.self)
        }

        // The root occupies index zero. Use that as the empty value so
        // Dictionary can look up or insert a component with one hash.
        private static func resolve(_ slot: inout ID, name: String, names: inout [String]) -> ID {
            if slot == 0 {
                slot = ID(names.count)
                names.append(name)
            }
            return slot
        }

        mutating func symbol(for name: String) -> ID {
            Self.resolve(&symbols[name, default: 0], name: name, names: &names)
        }

        private func sameSpelling(_ name: String, as symbol: ID) -> Bool {
            let existing = names[Int(symbol)]
            if let equal = existing.utf8.withContiguousStorageIfAvailable({ a in
                name.utf8.withContiguousStorageIfAvailable { b in
                    a.count == b.count && (a.isEmpty || memcmp(a.baseAddress!, b.baseAddress!, a.count) == 0)
                }
            }) ?? nil { return equal }
            return existing.utf8.elementsEqual(name.utf8)
        }

        /// An uncompressed path can refer to a compressed list of children
        /// only while its own amount is zero. A second visit restores just
        /// one level before ordinary merging resumes.
        mutating func expand(_ parent: ID, first: ID) {
            rows[Int(parent)].amount = 0
            var cursor = first
            while cursor >= 0 {
                let link = zeros.links[Int(cursor)]
                let child = intern(names[Int(link.name)], parent: parent, remember: true)
                let index = Int(child)
                rows[index].flags.insert(.directory)
                if link.folded { rows[index].flags.insert(.folded) }
                if link.first >= 0 { rows[index].amount = ~link.first }
                cursor = link.next
            }
        }

        mutating func zeroGroups(_ table: ActivitySegment.Tree) throws -> [ID] {
            // -2 means ordinary merging, -1 an eligible leaf. A nonnegative
            // ID points at an immutable list of eligible children.
            let nodes = table.nodes
            guard nodes.count >= 16_384 && table.spellings.isEmpty else { return [] }
            if zeros.recent.isEmpty {
                zeros.recent = ColumnBuffer(repeating: -1, count: min(max(131_072, heads.count), 2_097_152))
            }
            var groups = [ID](repeating: -2, count: nodes.count)
            for i in nodes.indices.reversed() {
                if i.isMultiple(of: 4096) { try Task.checkCancellation() }
                let row = nodes[i]
                // Explicit zero with an owner and a link, optionally folded.
                // Source-only or implicit nodes still require normal merging.
                guard row.bytes == 0, row.flags & ~4 == (1 | 2 | 8) else { continue }
                let children = row.first..<(row.first + row.count)
                guard children.allSatisfy({ groups[$0] >= -1 }) else { continue }
                var first: ID = -1
                for j in children.reversed() {
                    if j.isMultiple(of: 8192) { try Task.checkCancellation() }
                    let name = table.component(j)
                    let next = names.count
                    var key = symbol(for: name)
                    if Int(key) != next && !sameSpelling(name, as: key) {
                        key = ID(names.count)
                        names.append(name)
                    }
                    first = zeros.append(ZeroBranch(name: key, first: groups[j], next: first,
                                                     folded: nodes[j].flags & 4 != 0))
                }
                groups[i] = first
            }
            return groups
        }


        mutating func intern(_ name: String, parent: ID, remember: Bool, spelling: String? = nil) -> ID {
            let next = names.count
            let symbol = symbol(for: name)
            let key = UInt64(UInt32(parent)) << 32 | UInt64(UInt32(symbol))
            let slot = key.hashValue & (heads.count - 1)
            var candidate = heads[slot]
            while candidate >= 0 {
                let existing = rows[Int(candidate)]
                if existing.parent == parent && existing.name == symbol {
                    if existing.amount < 0 { expand(candidate, first: ~existing.amount) }
                    return candidate
                }
                candidate = existing.link
            }
            let id = ID(rows.count)
            rows.append(Input(name: symbol, parent: parent, link: heads[slot]))
            if remember { heads[slot] = id }
            // Swift considers canonically equivalent strings equal. The
            // selected spelling can still differ between sibling subtrees.
            if Int(symbol) != next && !sameSpelling(name, as: symbol) { variants[id] = name }
            if let spelling {
                spellings[id] = spelling
                extraBytes += spelling.utf8.count + 96
            }
            return id
        }

        mutating func merge(_ view: TimelineBucket, root: String) throws {
            let skip = timeline && (view.opaque || view.hasFoldedAncestor(of: directory, root: root))
            if !hidden && skip { opaque = true }
            if let table = view.table {
                guard let start = table.find(directory) else { return }
                add(table.nodes[start].bytes, at: 0)
                guard !hidden, !skip else { return }
                if table.nodes[start].flags & 4 != 0 { rows[0].flags.insert(.folded) }
                let groups = directory == root ? try zeroGroups(table) : []
                var stack = [(start, ID(0))]
                while let (i, parent) = stack.popLast() {
                    let node = table.nodes[i]
                    for child in node.first..<(node.first + node.count) {
                        if child.isMultiple(of: 2048) { try Task.checkCancellation() }
                        let item = table.nodes[child]
                        let linked = item.flags & 8 != 0
                        // A fold without a saved total can affect a different
                        // bucket, but cannot create a visible row by itself.
                        if !linked && !merging { continue }
                        let originalCount = rows.count
                        let id = intern(table.component(child), parent: parent, remember: merging, spelling: table.spellings[child])
                        let index = Int(id)
                        if item.flags & 4 != 0 { rows[index].flags.insert(.folded) }
                        if linked {
                            add(item.bytes, at: index)
                            if item.flags & 2 != 0 || (item.first..<(item.first + item.count)).contains(where: {
                                table.nodes[$0].flags & 8 != 0
                            }) { rows[index].flags.insert(.directory) }
                        }
                        if item.count > 0 && !rows[index].flags.contains(.unavailable) {
                            if index == originalCount, !groups.isEmpty, groups[child] >= 0 {
                                rows[index].amount = ~groups[child]
                            } else {
                                stack.append((child, id))
                            }
                        }
                    }
                }
            } else {
                let bucket = view.bucket
                add(bucket.paths[directory] ?? 0, at: 0)
                guard !hidden, !skip else { return }
                if bucket.folded.contains(directory) { rows[0].flags.insert(.folded) }
                if merging {
                    for path in bucket.folded where PathRules.contains(path, under: directory) {
                        let id = internPath(path)
                        rows[Int(id)].flags.insert(.folded)
                    }
                }
                var stack = [(directory, ID(0))]
                var visited = 0
                while let (path, parent) = stack.popLast() {
                    for child in bucket.children(of: path) {
                        visited += 1
                        if visited.isMultiple(of: 1024) { try Task.checkCancellation() }
                        let name = Self.name(child)
                        let spelling = PathRules.join(path, name).utf8.elementsEqual(child.utf8) ? nil : child
                        let id = intern(name, parent: parent, remember: merging, spelling: spelling)
                        let index = Int(id)
                        let descend = !bucket.children(of: child).isEmpty
                        add(bucket.paths[child] ?? 0, at: index)
                        if bucket.folded.contains(child) { rows[index].flags.insert(.folded) }
                        if descend || bucket.owners.contains(child) { rows[index].flags.insert(.directory) }
                        if descend && !rows[index].flags.contains(.unavailable) { stack.append((child, id)) }
                    }
                }
            }
        }

        mutating func finish() throws -> Output {
            heads = .init()
            symbols.removeAll()
            for blocked in blockedIDs {
                var i = Int(blocked)
                while i > 0 && !rows[i].flags.contains(.directory) { i = Int(rows[i].parent) }
                rows[i].flags.insert(.missing)
            }
            for i in rows.indices {
                if i.isMultiple(of: 16_384) { try Task.checkCancellation() }
                rows[i].link = -1
            }
            var output = Output(count: rows.count + zeros.links.count)
            let projected = try zeros.project(rows, into: &output, opaque: opaque, timeline: timeline)
            var files = [ID: FileGroups]()
            for i in rows.indices.reversed() {
                if i.isMultiple(of: 2048) { try Task.checkCancellation() }
                let row = rows[i]
                var flags = row.flags
                let parent = Int(row.parent)
                let net = row.amount < 0 ? 0 : deltas[Int(row.amount)]
                var first = row.link
                if row.amount < 0 && timeline {
                    let group = projected[Int(~row.amount)]
                    first = group.first
                    output.deepFolderCount += Int(group.count)
                }
                var sums = Amounts(net: net, peak: net.magnitude)
                if !flags.contains(.directory) {
                    guard net != 0, !opaque, !rows[parent].flags.contains(.folded) else { continue }
                    // Across a rolling interval each file contributes its
                    // net exactly once. Group only after all buckets merge.
                    if !timeline {
                        files[row.parent, default: FileGroups()].add(net)
                        continue
                    }
                    sums.up = max(net, 0)
                    sums.down = min(net, 0)
                } else {
                    if !timeline, let group = files.removeValue(forKey: ID(i)) {
                        if group.down < 0 { first = output.group(group.down, next: first) }
                        if group.up > 0 { first = output.group(group.up, next: first) }
                    }
                    var children: Int64 = 0
                    var child = first
                    while child >= 0 {
                        let item = output.links[Int(child)]
                        let values = output.amounts[Int(item.amounts)]
                        children += values.net
                        sums.up += values.up
                        sums.down += values.down
                        sums.peak = max(sums.peak, values.peak)
                        if values.flags.contains(.hasUnknown) { flags.insert(.hasUnknown) }
                        child = item.next
                    }
                    if net != children || (timeline && (flags.contains(.folded) || flags.contains(.missing) || opaque)) {
                        flags.formUnion([.hasUnknown, .ownUnknown])
                    }
                }
                guard parent < 0 || sums.peak > 0 || flags.contains(.hasUnknown) else { continue }
                if flags.contains(.directory) && parent > 0 { output.deepFolderCount += 1 }
                sums.flags = flags.intersection([.directory, .ownUnknown, .hasUnknown])
                var symbol = row.name
                if let variant = variants[ID(i)] {
                    symbol = ID(names.count)
                    names.append(variant)
                }
                let item = Link(name: symbol, first: first, next: parent < 0 ? -1 : rows[parent].link,
                                amounts: output.intern(sums))
                if parent < 0 {
                    output.links[0] = item
                } else {
                    rows[parent].link = output.append(item, spelling: spellings[ID(i)])
                }
            }
            return output
        }
    }

    struct FileGroups {
        var up: Int64 = 0
        var down: Int64 = 0

        mutating func add(_ amount: Int64) {
            if amount > 0 { up += amount } else { down += amount }
        }
    }

    /// A small direct-mapped reuse table. A collision only forgoes sharing;
    /// neither name equality nor row equality relies on a hash alone.
    struct Output {
        var deepFolderCount = 0
        var links = ColumnBuffer(repeating: Link(name: 0, first: -1, next: -1, amounts: 0), count: 1)
        var amounts = [Amounts()]
        var spellings = [ID: String]()
        var recent: ColumnBuffer<ID>
        var known = [Amounts: ID]()

        init(count: Int) {
            var size = 128
            while size < min(2_097_152, count) { size *= 2 }
            recent = ColumnBuffer(repeating: -1, count: size)
        }

        mutating func compactNames(_ names: inout [String]) throws {
            var index = [ID](repeating: -1, count: names.count)
            var kept = [String]()
            for i in links.indices {
                if i.isMultiple(of: 4096) { try Task.checkCancellation() }
                let link = links[i]
                let old = Int(link.name)
                if index[old] < 0 {
                    index[old] = ID(kept.count)
                    kept.append(names[old])
                }
                links[i] = Link(name: index[old], first: link.first, next: link.next, amounts: link.amounts)
            }
            names = kept
        }

        mutating func intern(_ value: Amounts) -> ID {
            if value == Amounts() { return 0 }
            if let id = known[value] { return id }
            let index = ID(amounts.count)
            amounts.append(value)
            if known.count < 262_144 { known[value] = index }
            return index
        }

        mutating func group(_ net: Int64, next: ID) -> ID {
            let value = Amounts(net: net, up: max(net, 0), down: min(net, 0), peak: net.magnitude, flags: .groupedFiles)
            let link = Link(name: 0, first: -1, next: next, amounts: intern(value))
            return append(link, spelling: nil)
        }

        mutating func append(_ link: Link, spelling: String?) -> ID {
            let slot = link.hashValue & (recent.count - 1)
            if spelling == nil {
                let id = recent[slot]
                if id >= 0 && links[Int(id)] == link { return id }
            }
            let id = ID(links.count)
            links.append(link)
            if let spelling { spellings[id] = spelling }
            else { recent[slot] = id }
            return id
        }
    }
}
