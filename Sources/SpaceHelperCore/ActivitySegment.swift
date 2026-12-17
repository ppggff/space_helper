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
    struct Node {
        var name: String
        var first: Int
        var count: Int
        var flags: UInt8
        var bytes: Int64
    }

    final class Tree {
        let nodes: [Node]
        let sources: [String: [Int: Int64]]
        let spellings: [Int: String]

        init(_ data: Data) throws {
            var input = Reader(data: data)
            let count = try input.size()
            guard count > 0, count <= data.count / 3 else { throw HistoryFormatError.invalidSegment }
            var table = [Node]()
            table.reserveCapacity(count)
            var first = 1
            var original = [Int: String]()
            for i in 0..<count {
                let flags = try input.byte()
                let children = try input.size()
                let name = try input.string()
                guard i < first, first + children <= count, flags < 32,
                      i == 0 ? name == "/" : !name.isEmpty && !name.utf8.contains(47)
                else { throw HistoryFormatError.invalidSegment }
                if flags & 16 != 0 { original[i] = try input.string() }
                let amount = flags & 1 == 0 ? 0 : try input.signed()
                table.append(Node(name: name, first: first, count: children, flags: flags, bytes: amount))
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
                    if nodes[mid].name < name { lo = mid + 1 } else { hi = mid }
                }
                guard lo < node.first + node.count, nodes[lo].name == name else { return nil }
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
                    stack.append((child, spellings[child] ?? PathRules.join(key, nodes[child].name)))
                }
            }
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

    private let lookupLock = NSLock()
    private var lastReading: (String, ActivityBucket.Reading)?
    private var lastAmount: (String, Int64?)?

    func amount(_ path: String) -> Int64? {
        if let hit = lookupLock.withLock({ lastReading }), hit.0 == path { return hit.1.amount }
        if let hit = lookupLock.withLock({ lastAmount }), hit.0 == path { return hit.1 }
        let table = tree()
        let value = table.find(path).flatMap { i -> Int64? in
            let row = table.nodes[i]
            return row.flags & 1 != 0 ? row.bytes : nil
        }
        lookupLock.withLock { lastAmount = (path, value) }
        return value
    }

    func reading(_ path: String) -> ActivityBucket.Reading {
        if let hit = lookupLock.withLock({ lastReading }), hit.0 == path { return hit.1 }
        let table = tree()
        var row = ActivityBucket.Reading()
        if let id = table.find(path) {
            let node = table.nodes[id]
            if node.flags & 1 != 0 { row.amount = node.bytes }
            row.owner = node.flags & 2 != 0
            row.folded = node.flags & 4 != 0
            row.sources = table.sources.mapValues { $0[id] ?? 0 }
            for index in node.first..<(node.first + node.count) {
                let child = table.nodes[index]
                guard child.flags & 8 != 0 else { continue }
                let key = table.spellings[index] ?? PathRules.join(path, child.name)
                let directory = child.flags & 2 != 0 || (child.first..<(child.first + child.count)).contains {
                    table.nodes[$0].flags & 8 != 0
                }
                row.children.append((key, child.bytes, directory))
            }
        } else {
            row.sources = table.sources.mapValues { _ in 0 }
        }
        if row.children.count <= 32 { lookupLock.withLock { lastReading = (path, row) } }
        return row
    }

    private struct Reader {
        let data: Data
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
        var data = Data()
        func number(_ n: UInt64) {
            var value = n
            while value >= 128 {
                data.append(UInt8(truncatingIfNeeded: value) | 128)
                value >>= 7
            }
            data.append(UInt8(value))
        }
        func signed(_ n: Int64) { number(UInt64(bitPattern: (n << 1) ^ (n >> 63))) }
        func string(_ value: String) {
            number(UInt64(value.utf8.count))
            data.append(contentsOf: value.utf8)
        }
        number(UInt64(linked.count + 1))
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
            data.append(flags)
            let list = children.removeValue(forKey: path) ?? []
            number(UInt64(list.count))
            string(name)
            if preserve { string(path) }
            if let amount { signed(amount) }
            let next = list.map { child -> (String, String, Bool) in
                let leaf = String(decoding: child.utf8.suffix(from: child.utf8.index(after: child.utf8.lastIndex(of: 47)!)), as: UTF8.self)
                return (child, leaf, !PathRules.join(path, leaf).utf8.elementsEqual(child.utf8))
            }
            pending.append(contentsOf: next.sorted { $0.1 < $1.1 })
            index += 1
        }
        number(UInt64(bucket.sources.count))
        for source in bucket.sources.keys.sorted() {
            let entries = bucket.sources[source]!
            string(source)
            number(UInt64(entries.count))
            for (id, amount) in entries.map({ (ids[$0.key]!, $0.value) }).sorted(by: { $0.0 < $1.0 }) {
                number(UInt64(id))
                signed(amount)
            }
        }
        return data
    }

    // Keep compressed, immutable bytes alive while readers hold a snapshot.
    // Unlinking an obsolete checkpoint cannot invalidate such readers.
    let bytes: Data
    let id: String
    let cost: Int
    let rootDelta: Int64

    private static func digest(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    convenience init(bucket: ActivityBucket) throws {
        let raw = try Self.pack(bucket)
        let compressed = try (raw as NSData).compressed(using: .lzfse) as Data
        var count = UInt64(raw.count).littleEndian
        var blob = Data(bytes: &count, count: 8)
        blob.append(compressed)
        try self.init(validating: blob, expected: nil)
    }

    init(validating data: Data, expected: String?) throws {
        let hash = Self.digest(data)
        guard data.count > 8, expected == nil || hash == expected else { throw HistoryFormatError.invalidSegment }
        bytes = data
        id = hash
        let tree = try Self.unpack(data)
        rootDelta = tree.nodes[0].bytes
        // Verify the entire block before accepting the checkpoint. Keep
        // only compressed bytes until a query actually uses this tree.
        let rawSize = data.withUnsafeBytes { UInt64(littleEndian: $0.loadUnaligned(as: UInt64.self)) }
        cost = Int(rawSize) + tree.nodes.count * 80 + tree.sources.values.reduce(0) { $0 + $1.count * 48 }
    }

    private static func unpack(_ data: Data) throws -> Tree {
        let count = data.withUnsafeBytes { UInt64(littleEndian: $0.loadUnaligned(as: UInt64.self)) }
        guard count > 0, count <= 512 * 1024 * 1024 else { throw HistoryFormatError.invalidSegment }
        var decoded = Data(count: Int(count) + 1)
        let n = decoded.withUnsafeMutableBytes { dst in
            data.withUnsafeBytes { src in
                compression_decode_buffer(dst.baseAddress!.assumingMemoryBound(to: UInt8.self), Int(count) + 1,
                                          src.baseAddress!.advanced(by: 8).assumingMemoryBound(to: UInt8.self),
                                          data.count - 8, nil, COMPRESSION_LZFSE)
            }
        }
        guard n == count else { throw HistoryFormatError.invalidSegment }
        decoded.removeLast()
        return try Tree(decoded)
    }

    // Decode outside the lock. Readers can temporarily retain evicted trees.
    final class Cache: @unchecked Sendable {
        private let lock = NSLock()
        private var entries: [String: (tree: Tree, cost: Int, tick: UInt64)] = [:]
        private var total = 0
        private var tick: UInt64 = 0
        let budget: Int
        init(budget: Int) { self.budget = budget }
        var usage: Int { lock.withLock { total } }
        func find(_ key: String) -> Tree? {
            lock.withLock {
                tick &+= 1
                entries[key]?.tick = tick
                return entries[key]?.tree
            }
        }
        func insert(_ tree: Tree, key: String, cost: Int) {
            guard cost <= budget else { return }
            lock.withLock {
                if entries[key] != nil { return }
                while total + cost > budget || entries.count >= 256 {
                    guard let oldest = entries.min(by: { $0.value.tick < $1.value.tick }) else { break }
                    total -= oldest.value.cost
                    entries.removeValue(forKey: oldest.key)
                }
                tick &+= 1
                entries[key] = (tree, cost, tick)
                total += cost
            }
        }
    }
    static let cache = Cache(budget: 48 * 1024 * 1024)
    func tree() -> Tree {
        if let hit = Self.cache.find(id) { return hit }
        // The exact immutable bytes were checked in init(validating:expected:).
        let result = try! Self.unpack(bytes)
        Self.cache.insert(result, key: id, cost: cost)
        return result
    }
}
