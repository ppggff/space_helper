import Compression
import CryptoKit
import Foundation

enum HistoryFormatError: Error {
    case invalidSegment, unsafeDirectory, invalidManifest
}

/// Breadth-first path table. A row's position is its integer ID. Consecutive
/// children share their parent prefix; source records reference IDs, and a
/// presence bit distinguishes an absent parent from an explicit zero.
final class ActivitySegment: @unchecked Sendable {
    // A decoded block is at most 512 MiB. Keep byte offsets and child
    // ranges in fixed-width storage, materializing only requested names.
    struct Node: Sendable, BitwiseCopyable {
        let start: UInt32
        let length: UInt32
        let childStart: UInt32
        let childCount: UInt32
        var flags: UInt8
        var bytes: Int64

        var first: Int { Int(childStart) }
        var count: Int { Int(childCount) }
    }

    final class Tree: Sendable {
        let nodes: ColumnBuffer<Node>
        private let contents: Data
        let sources: [String: [Int: Int64]]
        let spellings: [Int: String]

        private init(nodes: ColumnBuffer<Node>, contents: Data, sources: [String: [Int: Int64]], spellings: [Int: String]) {
            self.nodes = nodes
            self.contents = contents
            self.sources = sources
            self.spellings = spellings
        }

        func component(_ id: Int) -> String {
            let node = nodes[id]
            let start = Int(node.start)
            return contents.withUnsafeBytes { bytes in
                String(decoding: bytes.bindMemory(to: UInt8.self)[start..<(start + Int(node.length))], as: UTF8.self)
            }
        }

        /// Project just this table while a historical read visits it. Expanding
        /// every component into a full path is particularly costly for a range
        /// with a few shared files among hundreds of thousands of folders.
        func countingEachPath() -> Tree {
            guard let extra = sources[ActivityBucket.duplicateAllocationKey], !extra.isEmpty else { return self }
            var rows = nodes
            var needsParents = false
            for (id, amount) in extra {
                if rows[id].flags & 8 == 0 { needsParents = true }
                rows[id].bytes += amount
                rows[id].flags |= 1 | 8
            }
            if needsParents {
                // Equivalent to ActivityBucket.linkPath for an implicit parent.
                for i in rows.indices.reversed() where rows[i].flags & 8 == 0 {
                    let row = rows[i]
                    if (row.first..<(row.first + row.count)).contains(where: { rows[$0].flags & 8 != 0 }) {
                        rows[i].flags |= 8
                    }
                }
            }
            var totals = sources
            for (key, values) in sources where ActivityBucket.isSourceDuplicate(key) {
                let source = String(key.dropFirst(ActivityBucket.sourceDuplicatePrefix.count))
                totals[source, default: [:]].merge(values) { $0 + $1 }
            }
            return Tree(nodes: rows, contents: contents, sources: totals, spellings: spellings)
        }

        var hasOpaqueTimelineTotals: Bool {
            var hasOwner = false
            for node in nodes where node.flags & 2 != 0 {
                hasOwner = true
                guard node.flags & 4 == 0 else { continue }
                let sum = (node.first..<(node.first + node.count)).reduce(Int64(0)) { $0 &+ nodes[$1].bytes }
                if sum != node.bytes { return true }
            }
            return !hasOwner
        }

        fileprivate static func decode(_ data: Data) throws -> Tree {
            try data.withUnsafeBytes { bytes in
                var input = Reader(data: bytes.bindMemory(to: UInt8.self))
                return try Tree(data, input: &input)
            }
        }

        private init(_ data: Data, input: inout Reader) throws {
            contents = data
            let count = try input.size()
            guard count > 0, count <= data.count / 3 else { throw HistoryFormatError.invalidSegment }
            var table = ColumnBuffer<Node>()
            table.reserveCapacity(count)
            var first = 1
            var original = [Int: String]()
            for i in 0..<count {
                let flags = try input.byte()
                let children = try input.size()
                let name = try input.component(root: i == 0)
                guard i < first, first + children <= count, flags < 32 else { throw HistoryFormatError.invalidSegment }
                if flags & 16 != 0 { original[i] = try input.string() }
                let amount = flags & 1 == 0 ? 0 : try input.signed()
                table.append(Node(start: UInt32(name.lowerBound), length: UInt32(name.count),
                                  childStart: UInt32(first), childCount: UInt32(children), flags: flags, bytes: amount))
                first += children
            }
            guard first == count else { throw HistoryFormatError.invalidSegment }
            var amounts = [String: [Int: Int64]]()
            for _ in 0..<(try input.size()) {
                let source = try input.string()
                var entries = [Int: Int64]()
                for _ in 0..<(try input.size()) {
                    let id = try input.size()
                    guard id < count, entries[id] == nil else { throw HistoryFormatError.invalidSegment }
                    entries[id] = try input.signed()
                }
                guard amounts[source] == nil else { throw HistoryFormatError.invalidSegment }
                amounts[source] = entries
            }
            guard input.position == data.count else { throw HistoryFormatError.invalidSegment }
            nodes = table
            sources = amounts
            spellings = original
        }

        func find(_ path: String) -> Int? {
            var id = 0
            for component in path.utf8.split(separator: 47) {
                let name = String(decoding: component, as: UTF8.self)
                let node = nodes[id]
                var lo = node.first, hi = node.first + node.count
                while lo < hi {
                    let mid = (lo + hi) / 2
                    if self.component(mid) < name { lo = mid + 1 } else { hi = mid }
                }
                guard lo < node.first + node.count, self.component(lo) == name else { return nil }
                id = lo
            }
            return id
        }

        func walk(from path: String, cancellable: Bool = false,
                  descend: (String) -> Bool = { _ in true }, _ visit: (Int, String, Node) -> Void) {
            guard let root = find(path) else { return }
            var stack = [(root, path)]
            while let (id, key) = stack.popLast() {
                if cancellable && Task.isCancelled { return }
                let row = nodes[id]
                visit(id, key, row)
                guard descend(key) else { continue }
                for child in row.first..<(row.first + row.count) {
                    stack.append((child, spellings[child] ?? PathRules.join(key, component(child))))
                }
            }
        }

        // Equivalent to expand().byPath.reading(path), without building the
        // other directories. A correction can link an implicit ancestor
        // even when no ordinary path in this subtree has a saved amount.
        fileprivate func lookup(_ path: String, at id: Int?) -> Lookup {
            let extras = sources[ActivityBucket.duplicateAllocationKey]
            func included(_ index: Int, byPath: Bool) -> Bool {
                if nodes[index].flags & 8 != 0 { return true }
                guard byPath, let extras, !extras.isEmpty else { return false }
                var stack = [index]
                while let i = stack.popLast() {
                    if extras[i] != nil { return true }
                    let node = nodes[i]
                    stack.append(contentsOf: node.first..<(node.first + node.count))
                }
                return false
            }

            func read(byPath: Bool) -> ActivityBucket.Reading {
                var row = ActivityBucket.Reading()
                for (key, values) in sources {
                    let amount = id.flatMap { values[$0] } ?? 0
                    if ActivityBucket.isSourceDuplicate(key) {
                        if byPath { row.sources[String(key.dropFirst(ActivityBucket.sourceDuplicatePrefix.count)), default: 0] += amount }
                    } else {
                        row.sources[key, default: 0] += amount
                    }
                }
                guard let id else { return row }
                let node = nodes[id]
                if node.flags & 1 != 0 { row.amount = node.bytes }
                if byPath, let extra = extras?[id] { row.amount = node.bytes + extra }
                row.owner = node.flags & 2 != 0
                row.folded = node.flags & 4 != 0
                for i in node.first..<(node.first + node.count) where included(i, byPath: byPath) {
                    let child = nodes[i]
                    let key = spellings[i] ?? PathRules.join(path, component(i))
                    let directory = child.flags & 2 != 0 || (child.first..<(child.first + child.count)).contains {
                        included($0, byPath: byPath)
                    }
                    row.children.append((key, child.bytes + (byPath ? extras?[i] ?? 0 : 0), directory))
                }
                return row
            }

            return Lookup(regular: read(byPath: false), paths: extras?.isEmpty == false ? read(byPath: true) : nil,
                          duplicate: id.flatMap { extras?[$0] })
        }


        func expand() -> ActivityBucket {
            var paths = [String: Int64](), owners = Set<String>(), folded = Set<String>()
            var values = sources.mapValues { _ in [String: Int64]() }
            walk(from: "/") { id, key, row in
                if row.flags & 1 != 0 { paths[key] = row.bytes }
                if row.flags & 2 != 0 { owners.insert(key) }
                if row.flags & 4 != 0 { folded.insert(key) }
                for (name, entries) in sources {
                    if let bytes = entries[id] { values[name, default: [:]][key] = bytes }
                }
            }
            return ActivityBucket(paths: paths, owners: owners, folded: folded, sources: values)
        }
    }

    // A report and its trend ask for both measures of the same directory.
    // Keep those scalar values with the immediate children, even after the
    // much larger decoded tree leaves the shared cache.
    fileprivate struct Lookup {
        let regular: ActivityBucket.Reading
        let paths: ActivityBucket.Reading?
        let duplicate: Int64?

        func reading(byPath: Bool) -> ActivityBucket.Reading {
            byPath ? paths ?? regular : regular
        }
    }

    // Large segments have already been decoded for validation. Remember a
    // bounded number of complete, shallow listings, including structural
    // names with no amount. Only a complete listing proves a name absent.
    private struct Head {
        var records = [String: Lookup]()
        var children = Set<String>()
        let missing: Lookup

        init(_ table: Tree) {
            missing = table.lookup("/", at: nil)
            var queue = [(0, "/")]
            var cursor = 0
            while cursor < queue.count && records.count < 16 {
                let (id, key) = queue[cursor]
                cursor += 1
                let node = table.nodes[id]
                guard node.count <= 96, children.count + node.count <= 192 else { continue }
                records[key] = table.lookup(key, at: id)
                for index in node.first..<(node.first + node.count) {
                    let child = table.nodes[index]
                    let name = table.spellings[index] ?? PathRules.join(key, table.component(index))
                    children.insert(name)
                    if child.count > 0 { queue.append((index, name)) }
                }
            }
        }

        func read(_ path: String) -> Lookup? {
            if let value = records[path] { return value }
            var key = path
            while let parent = PathRules.parentOfNormalizedPath(key) {
                if children.contains(key) { return nil }
                if records[parent] != nil { return missing }
                key = parent
            }
            return nil
        }
    }

    private let head: Head?
    private let lookupLock = NSLock()
    private var recent: [(String, Lookup)] = []
    private var lastAmounts: (path: String, amount: Int64?, duplicate: Int64?)?
    private var lastListing: TimelineBucket.Listing?

    /// Nearby time points roll back over many of the same closed hours.
    /// A single bounded listing avoids repeatedly decoding a large segment.
    /// Only segment-local observations may be reused across index revisions.
    func listing(_ key: TimelineBucket.Listing.Key, make: () -> TimelineBucket.Listing) -> TimelineBucket.Listing {
        guard head != nil else { return make() }
        if let old = lookupLock.withLock({ lastListing }), old.key == key { return old }
        let value = make()
        if value.fitsCache { lookupLock.withLock { lastListing = value } }
        return value
    }

    private func cached(_ path: String) -> Lookup? {
        if let match = head?.read(path) { return match }
        return lookupLock.withLock { recent.first { $0.0 == path }?.1 }
    }

    private func amounts(_ path: String) -> (Int64?, Int64?) {
        if let hit = cached(path) { return (hit.regular.amount, hit.duplicate) }
        if let hit = lookupLock.withLock({ lastAmounts }), hit.path == path { return (hit.amount, hit.duplicate) }
        let table = tree()
        let id = table.find(path)
        let amount = id.flatMap { table.nodes[$0].flags & 1 == 0 ? nil : table.nodes[$0].bytes }
        let duplicate = id.flatMap { table.sources[ActivityBucket.duplicateAllocationKey]?[$0] }
        lookupLock.withLock { lastAmounts = (path, amount, duplicate) }
        return (amount, duplicate)
    }

    func amount(_ path: String) -> Int64? { amounts(path).0 }
    func duplicate(_ path: String) -> Int64? { amounts(path).1 }

    func reading(_ path: String, byPath: Bool = false) -> ActivityBucket.Reading {
        if let hit = cached(path) { return hit.reading(byPath: byPath) }
        let table = tree()
        let value = table.lookup(path, at: table.find(path))
        let count = value.paths?.children.count ?? value.regular.children.count
        if count <= 96 {
            lookupLock.withLock {
                guard !recent.contains(where: { $0.0 == path }) else { return }
                while recent.count >= 8 || recent.reduce(count, {
                    $0 + ($1.1.paths?.children.count ?? $1.1.regular.children.count)
                }) > 160 {
                    recent.removeFirst()
                }
                recent.append((path, value))
            }
        }
        return value.reading(byPath: byPath)
    }


    private struct Reader {
        let data: UnsafeBufferPointer<UInt8>
        var position = 0
        mutating func byte() throws -> UInt8 {
            guard position < data.count else { throw HistoryFormatError.invalidSegment }
            defer { position += 1 }
            return data[position]
        }
        mutating func number() throws -> UInt64 {
            var result: UInt64 = 0
            for shift in stride(from: 0, through: 63, by: 7) {
                let part = try byte()
                guard shift != 63 || part < 2 else { throw HistoryFormatError.invalidSegment }
                result |= UInt64(part & 127) << shift
                if part < 128 { return result }
            }
            throw HistoryFormatError.invalidSegment
        }
        mutating func size() throws -> Int {
            let n = try number()
            guard n <= UInt64(data.count) else { throw HistoryFormatError.invalidSegment }
            return Int(n)
        }
        mutating func signed() throws -> Int64 {
            let n = try number()
            return Int64(bitPattern: n >> 1) ^ -Int64(n & 1)
        }

        // Validate every component, even when no query needs its String.
        mutating func component(root: Bool) throws -> Range<Int> {
            let length = try size()
            guard length > 0, length <= data.count - position else { throw HistoryFormatError.invalidSegment }
            let range = position..<(position + length)
            if root {
                guard length == 1, data[position] == 47 else { throw HistoryFormatError.invalidSegment }
            } else {
                var ascii = true
                for byte in data[range] {
                    if byte == 47 { throw HistoryFormatError.invalidSegment }
                    if byte >= 128 { ascii = false }
                }
                if !ascii && String(bytes: data[range], encoding: .utf8) == nil {
                    throw HistoryFormatError.invalidSegment
                }
            }
            position += length
            return range
        }

        mutating func string() throws -> String {
            let length = try size()
            guard length <= data.count - position,
                  let text = String(bytes: data[position..<(position + length)], encoding: .utf8)
            else { throw HistoryFormatError.invalidSegment }
            position += length
            return text
        }
    }

    private static func pack(_ bucket: ActivityBucket) throws -> Data {
        var children = [String: [String]]()
        var keys = Set(bucket.paths.keys)
        keys.formUnion(bucket.folded)
        keys.formUnion(bucket.owners)
        for values in bucket.sources.values { keys.formUnion(values.keys) }
        var linked = Set<String>()
        for path in keys {
            guard path.utf8.first == 47 else { throw HistoryFormatError.invalidSegment }
            var current = path
            while let parent = PathRules.parentOfNormalizedPath(current), linked.insert(current).inserted {
                children[parent, default: []].append(current)
                current = parent
            }
        }
        var output = Writer()
        output.number(UInt64(linked.count + 1))
        var pending = [("/", "/", false)]
        var ids = [String: Int]()
        var index = 0
        while index < pending.count {
            let (path, name, preserve) = pending[index]
            ids[path] = index
            let amount = bucket.paths[path]
            var flags: UInt8 = amount == nil ? 0 : 1
            if bucket.owners.contains(path) { flags |= 2 }
            if bucket.folded.contains(path) { flags |= 4 }
            if amount != nil || !bucket.children(of: path).isEmpty { flags |= 8 }
            if preserve { flags |= 16 }
            let list = children.removeValue(forKey: path) ?? []
            output.row(flags, children: list.count, name: name, spelling: preserve ? path : nil, amount: amount)
            let next = list.map { child -> (String, String, Bool) in
                let leaf = String(decoding: child.utf8.suffix(from: child.utf8.index(after: child.utf8.lastIndex(of: 47)!)), as: UTF8.self)
                return (child, leaf, !PathRules.join(path, leaf).utf8.elementsEqual(child.utf8))
            }
            pending.append(contentsOf: next.sorted { $0.1 < $1.1 })
            index += 1
        }
        output.sources(bucket.sources.mapValues { entries in entries.map { (ids[$0.key]!, $0.value) } })
        return output.data
    }

    /// The same changes under another path. The rows are copied, which is much
    /// faster than building the table from all paths. Returns nil if the table
    /// also has something outside the moved folder.
    func moved(by move: PathMove) throws -> ActivitySegment? {
        let tree = try Self.unpack(bytes)
        let old = move.from.utf8.split(separator: 47).count
        let parents = move.to.utf8.split(separator: 47).map { String(decoding: $0, as: UTF8.self) }
        // Above the folder there is one row for each parent.
        guard let root = tree.find(move.from), root == old,
              tree.nodes[..<root].allSatisfy({ $0.count == 1 && $0.flags & ~8 == 0 }),
              tree.sources.values.allSatisfy({ $0.keys.allSatisfy { $0 >= root } }) else { return nil }
        var output = Writer()
        output.number(UInt64(tree.nodes.count - old + parents.count))
        for index in parents.indices {
            output.row(tree.nodes[root].flags & 8, children: 1, name: index == 0 ? "/" : parents[index - 1], spelling: nil, amount: nil)
        }
        for index in root..<tree.nodes.count {
            let row = tree.nodes[index]
            let name = index == root ? parents.last ?? "/" : tree.component(index)
            let spelling = index == root ? nil : tree.spellings[index].map(move.callAsFunction)
            output.row(spelling == nil ? row.flags & ~16 : row.flags, children: row.count, name: name, spelling: spelling,
                       amount: row.flags & 1 == 0 ? nil : row.bytes)
        }
        output.sources(tree.sources.mapValues { entries in entries.map { ($0.key - old + parents.count, $0.value) } })
        return try ActivitySegment(raw: output.data)
    }

    private struct Writer {
        var data = Data()

        mutating func number(_ n: UInt64) {
            var value = n
            while value >= 128 {
                data.append(UInt8(truncatingIfNeeded: value) | 128)
                value >>= 7
            }
            data.append(UInt8(value))
        }
        mutating func signed(_ n: Int64) { number(UInt64(bitPattern: (n << 1) ^ (n >> 63))) }
        mutating func string(_ value: String) {
            number(UInt64(value.utf8.count))
            data.append(contentsOf: value.utf8)
        }
        mutating func row(_ flags: UInt8, children: Int, name: String, spelling: String?, amount: Int64?) {
            data.append(flags)
            number(UInt64(children))
            string(name)
            if let spelling { string(spelling) }
            if let amount { signed(amount) }
        }
        mutating func sources(_ sources: [String: [(Int, Int64)]]) {
            number(UInt64(sources.count))
            for source in sources.keys.sorted() {
                let entries = sources[source]!
                string(source)
                number(UInt64(entries.count))
                for (id, amount) in entries.sorted(by: { $0.0 < $1.0 }) {
                    number(UInt64(id))
                    signed(amount)
                }
            }
        }
    }

    // Keep compressed, immutable bytes alive while readers hold a snapshot.
    // Unlinking an obsolete checkpoint cannot invalidate such readers.
    private var storage: Data
    private var mapped: Bool
    let byteCount: Int
    var bytes: Data { lookupLock.withLock { storage } }
    var isFileBacked: Bool { lookupLock.withLock { mapped } }

    // Only backing ownership changes. Readers retain their Data value and
    // the writer compares outside the lock, including any page faults.
    func adoptMapping(_ data: Data) {
        guard data.count == byteCount, data == bytes else { return }
        lookupLock.withLock {
            storage = data
            mapped = true
        }
    }

    let id: String
    let cost: Int
    let hints: RapidHints?
    let nodeCount: Int
    let rootDelta: Int64
    let hasDuplicateAllocation: Bool
    let hasOpaqueTimelineTotals: Bool

    private static func digest(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    convenience init(bucket: ActivityBucket) throws {
        try self.init(raw: Self.pack(bucket))
    }

    private convenience init(raw: Data) throws {
        let compressed = try (raw as NSData).compressed(using: .lzfse) as Data
        var count = UInt64(raw.count).littleEndian
        var blob = Data(bytes: &count, count: 8)
        blob.append(compressed)
        try self.init(validating: blob, expected: nil)
    }

    init(validating data: Data, expected: String?, fileBacked: Bool = false) throws {
        let hash = Self.digest(data)
        guard data.count > 8, expected == nil || hash == expected else { throw HistoryFormatError.invalidSegment }
        storage = data
        mapped = fileBacked
        byteCount = data.count
        id = hash
        let tree = try Self.unpack(data)
        hints = RapidHints(tree)
        head = tree.nodes.count >= 8192 ? Head(tree) : nil
        nodeCount = tree.nodes.count
        rootDelta = tree.nodes[0].bytes
        hasDuplicateAllocation = tree.sources[ActivityBucket.duplicateAllocationKey]?.isEmpty == false
        hasOpaqueTimelineTotals = tree.hasOpaqueTimelineTotals
        // Verify the entire block before accepting the checkpoint. Only
        // compressed bytes and bounded summaries outlive this decode.
        let rawSize = data.withUnsafeBytes { UInt64(littleEndian: $0.loadUnaligned(as: UInt64.self)) }
        cost = Int(rawSize) + tree.nodes.count * 80 + tree.sources.values.reduce(0) { $0 + $1.count * 48 }
    }

    private static func unpack(_ data: Data) throws -> Tree {
        let count = data.withUnsafeBytes { UInt64(littleEndian: $0.loadUnaligned(as: UInt64.self)) }
        guard count > 0, count <= 512 * 1024 * 1024 else { throw HistoryFormatError.invalidSegment }
        // Allow one extra byte so an understated length cannot look valid.
        // Anonymous storage lets a large block leave the footprint with its
        // last reader, independently of the allocator's large-object cache.
        let capacity = Int(count) + 1
        var decoded: Data
        if capacity >= 512 * 1024,
           let address = mmap(nil, capacity, PROT_READ | PROT_WRITE, MAP_ANON | MAP_PRIVATE, -1, 0),
           address != MAP_FAILED {
            decoded = Data(bytesNoCopy: address, count: capacity, deallocator: .unmap)
        } else {
            decoded = Data(count: capacity)
        }
        let n = decoded.withUnsafeMutableBytes { dst in
            data.withUnsafeBytes { src in
                compression_decode_buffer(dst.baseAddress!.assumingMemoryBound(to: UInt8.self), Int(count) + 1,
                                          src.baseAddress!.advanced(by: 8).assumingMemoryBound(to: UInt8.self),
                                          data.count - 8, nil, COMPRESSION_LZFSE)
            }
        }
        guard n == count else { throw HistoryFormatError.invalidSegment }
        return try Tree.decode(decoded.prefix(n))
    }

    // Decode outside the lock. Readers can temporarily retain evicted trees.
    final class Cache: @unchecked Sendable {
        private let lock = NSLock()
        private var entries: [String: (tree: Tree, cost: Int, tick: UInt64)] = [:]
        private var total = 0
        private var tick: UInt64 = 0
        private let resources: WorkBudget
        var budget: Int { resources.limits.decodedBytes }
        init(resources: WorkBudget) {
            self.resources = resources
            resources.observeLimits(self) { cache in
                cache.lock.withLock { cache.trim(to: cache.budget, count: 256) }
            }
        }
        private func trim(to bytes: Int, count: Int) {
            while total > bytes || entries.count > count {
                guard let oldest = entries.min(by: { $0.value.tick < $1.value.tick }) else { break }
                total -= oldest.value.cost
                entries.removeValue(forKey: oldest.key)
            }
        }
        var usage: Int { lock.withLock { total } }
        func find(_ key: String) -> Tree? {
            lock.withLock {
                tick &+= 1
                entries[key]?.tick = tick
                return entries[key]?.tree
            }
        }
        func insert(_ tree: Tree, key: String, cost: Int) {
            lock.withLock {
                let limit = budget
                guard entries[key] == nil, cost <= limit else { return }
                trim(to: limit - cost, count: 255)
                tick &+= 1
                entries[key] = (tree, cost, tick)
                total += cost
            }
        }
    }
    static let cache = Cache(resources: .shared)
    func tree() -> Tree {
        if let hit = Self.cache.find(id) { return hit }
        // The exact immutable bytes were checked in init(validating:expected:).
        let result = try! Self.unpack(bytes)
        Self.cache.insert(result, key: id, cost: cost)
        return result
    }
}
