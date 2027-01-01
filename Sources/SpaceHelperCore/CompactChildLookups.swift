/// A second level for wide directories. The names already live in the index.
/// A hit is only a candidate: the reader must verify the actual name. When
/// two indexed children have the same key, fall back to the sibling walk.
/// Keys are process-local and are never part of a checkpoint.
struct CompactChildLookups {
    /// A fingerprint only selects a candidate. Callers verify the indexed
    /// name, and a duplicate fingerprint invalidates the whole directory.
    struct Rows {
        // Keep a 40-bit candidate key and 24 low row bits in one word.
        // Large indexes add a byte per slot only to affected directories.
        private static let empty = UInt32.max
        private static let mask: UInt32 = 0x00ff_ffff
        private struct Slot: BitwiseCopyable {
            let bits: UInt64

            init(_ id: UInt32, key: UInt) {
                bits = UInt64(key) << 24 | UInt64(id & Rows.mask)
            }

            var low: UInt32 { UInt32(truncatingIfNeeded: bits) & Rows.mask }
            var key: UInt { UInt(bits >> 24) }
        }

        // For very wide directories keep the original 48-bit fingerprint.
        // Otherwise a collision could make a million-row table fall back
        // to a full walk. Growth preserves the original key width.
        fileprivate static let wideThreshold = 65_536
        private var upperKeys: ColumnBuffer<UInt8>?
        private var high: ColumnBuffer<UInt8>?
        var payloadBytes: Int { slots.count * Self.slotBytes + (high?.count ?? 0) + (upperKeys?.count ?? 0) }
        // The recency list charges units of narrow table capacity. Round up.
        var cost: Int {
            Self.charge(capacity, wideKeys: upperKeys != nil, wideIDs: high != nil)
        }

        fileprivate static func charge(_ capacity: Int, wideKeys: Bool, wideIDs: Bool) -> Int {
            let extra = (wideKeys ? 1 : 0) + (wideIDs ? 1 : 0)
            return capacity + (extra * capacity + slotBytes - 1) / slotBytes
        }

        private func storedKey(_ i: Int) -> UInt {
            slots[i].key | (UInt(upperKeys?[i] ?? 0) << 40)
        }

        private func row(_ i: Int) -> UInt32 {
            let low = slots[i].low
            if let high { return low | (UInt32(high[i]) << 24) }
            return low == Self.mask ? Self.empty : low
        }

        private mutating func write(_ id: UInt32, key: UInt, at i: Int) {
            // Promote before the first real row whose low bits could be
            // mistaken for an empty slot. Other rows still have high byte 0.
            if id >= Self.mask && high == nil {
                var bytes = ColumnBuffer<UInt8>(repeating: 0, count: slots.count)
                for j in slots.indices where slots[j].low == Self.mask { bytes[j] = .max }
                high = bytes
            }
            upperKeys?[i] = UInt8(truncatingIfNeeded: key >> 40)
            high?[i] = UInt8(truncatingIfNeeded: id >> 24)
            slots[i] = Slot(id, key: key)
        }

        static let slotBytes = MemoryLayout<Slot>.stride
        private var slots: ColumnBuffer<Slot>
        private(set) var count = 0
        let capacity: Int

        // Reserve at least one empty slot per ten to terminate probes,
        // including after deletion churn. Charge for complete groups.
        fileprivate static func rounded(_ requested: Int) -> Int {
            (requested + 8) / 9 * 9
        }

        fileprivate init(capacity requested: Int, wideKeys: Bool) {
            let capacity = Self.rounded(requested)
            self.capacity = capacity
            if wideKeys {
                upperKeys = .init(repeating: 0, count: capacity / 9 * 10)
            }
            slots = .init(repeating: Slot(Self.empty, key: 0), count: capacity / 9 * 10,
                          minimumMappingBytes: 64 * 1024)
        }

        // Fold the upper bits too. Probe, rehash and backward shift must
        // all compute the home slot from the same stored fingerprint.
        private func fingerprint(_ hash: Int) -> UInt {
            let bits = UInt(bitPattern: hash)
            let folded = (bits & 0xffff_ffff_ffff) ^ (bits >> 48)
            if upperKeys != nil { return folded }
            return (folded & 0xff_ffff_ffff) ^ ((folded >> 40) << 16)
        }

        private func slot(_ key: UInt) -> Int {
            slots.withUnsafeBufferPointer { buffer in
                let width = buffer.count
                var i = Int(key % UInt(width))
                while true {
                    let entry = buffer[i]
                    if entry.low == Self.mask && (high?[i] ?? .max) == .max { return i }
                    if entry.key == (key & 0xff_ffff_ffff), UInt(upperKeys?[i] ?? 0) == key >> 40 { return i }
                    i = i + 1 == width ? 0 : i + 1
                }
            }
        }

        subscript(_ key: Int) -> UInt32? {
            let id = row(slot(fingerprint(key)))
            return id == Self.empty ? nil : id
        }

        mutating func updateValue(_ id: UInt32, forKey hash: Int) -> UInt32? {
            let key = fingerprint(hash)
            // Check for a duplicate before deciding whether to grow.
            var i = slot(key)
            let old = row(i)
            if old != Self.empty {
                write(id, key: key, at: i)
                return old
            }
            if count == capacity {
                // A modest burst across many parents must not grow every
                // table by half, evicting otherwise hot sibling lists.
                var new = Rows(capacity: capacity + capacity / 8, wideKeys: upperKeys != nil)
                for j in slots.indices {
                    let id = row(j)
                    guard id != Self.empty else { continue }
                    let key = storedKey(j)
                    new.place(id, key: key, at: new.slot(key))
                }
                self = new
                i = slot(key)
            }
            place(id, key: key, at: i)
            return nil
        }

        private mutating func place(_ id: UInt32, key: UInt, at i: Int) {
            write(id, key: key, at: i)
            count += 1
        }

        mutating func removeValue(forKey hash: Int) -> UInt32? {
            let key = fingerprint(hash)
            let i = slot(key)
            let id = row(i)
            guard id != Self.empty else { return nil }
            // Close the gap only for keys that probed through it.
            // Deleting and replacing files must not fill the table with
            // tombstones or force a resize when the row count is stable.
            let width = slots.count
            var gap = i, next = i
            while true {
                next = next + 1 == width ? 0 : next + 1
                if row(next) == Self.empty { break }
                let home = Int(storedKey(next) % UInt(width))
                let crosses = gap < next ? (home <= gap || home > next) : (home <= gap && home > next)
                if crosses {
                    slots[gap] = slots[next]
                    if let byte = upperKeys?[next] { upperKeys?[gap] = byte }
                    if let byte = high?[next] { high?[gap] = byte }
                    gap = next
                }
            }
            slots[gap] = Slot(Self.empty, key: 0)
            high?[gap] = .max
            count -= 1
            return id
        }
    }

    struct Entry {
        var rows: Rows
        var slot: Int
        var cost: Int { max(512, rows.cost) }
        // Rechecking a scattered row can mean decompressing a whole name block.
        // Remember a few exact matches; never use a hash alone to confirm a hit.
        private(set) var verified: [UInt32: String] = [:]

        mutating func remember(_ name: String, id: UInt32) {
            if verified[id] == name { return }
            if verified.count >= verifiedLimit { verified.removeAll(keepingCapacity: true) }
            verified[id] = name
        }

        mutating func remove(_ name: String) {
            if let id = rows.removeValue(forKey: name.hashValue) { verified[id] = nil }
        }
    }

    // Include empty slots and charge complete groups against the same 48 MiB.
    static let capacityLimit = (48 * 1024 * 1024 / (Rows.slotBytes * 10)) * 9
    static let minimumRows = 512
    static let verifiedLimit = 16
    private var entries: [UInt32: Entry] = [:]
    private var recency = LookupRecency(limit: capacityLimit)

    static func makeRows(count: Int, budget: Int = capacityLimit) -> Rows? {
        guard count <= budget else { return nil }
        let requested = max(minimumRows, count + count / 20)
        let capacity = Rows.rounded(requested)
        let wide = capacity >= Rows.wideThreshold
        guard Rows.charge(capacity, wideKeys: wide, wideIDs: false) <= budget else { return nil }
        return Rows(capacity: capacity, wideKeys: wide)
    }

    // Charge every slot, including empty space used to terminate probes.
    var payloadBytes: Int {
        entries.values.reduce(0) { $0 + $1.rows.payloadBytes }
    }

    func contains(_ parent: UInt32) -> Bool { entries[parent] != nil }

    mutating func lookup(_ parent: UInt32) -> Entry? {
        guard let entry = entries[parent] else { return nil }
        recency.touch(entry.slot)
        return entry
    }

    mutating func remember(_ name: String, id: UInt32, in parent: UInt32) {
        guard entries[parent]?.rows[name.hashValue] == id else { return }
        entries[parent]?.remember(name, id: id)
    }

    mutating func install(_ rows: Rows, for parent: UInt32) {
        remove(parent)
        guard rows.cost <= Self.capacityLimit else { return }
        var entry = Entry(rows: rows, slot: 0)
        entry.slot = recency.insert(parent, cost: entry.cost)
        entries[parent] = entry
        while let oldest = recency.victim { remove(oldest) }
    }

    mutating func retain(_ names: [String: UInt32], for parent: UInt32) {
        guard names.count >= Self.minimumRows, var rows = Self.makeRows(count: names.count) else { return }
        for (name, id) in names {
            guard rows.updateValue(id, forKey: name.hashValue) == nil else { return }
        }
        install(rows, for: parent)
    }

    mutating func insert(_ id: UInt32, named name: @autoclosure () -> String, in parent: UInt32) {
        guard let oldCost = entries[parent]?.cost else { return }
        if entries[parent]?.rows.updateValue(id, forKey: name().hashValue) != nil {
            if let entry = entries.removeValue(forKey: parent) { recency.remove(entry.slot, cost: oldCost) }
        } else if entries[parent]?.cost != oldCost, let entry = entries.removeValue(forKey: parent) {
            recency.remove(entry.slot, cost: oldCost)
            install(entry.rows, for: parent)
        }
    }

    mutating func remove(_ name: String, from parent: UInt32) {
        guard entries[parent] != nil else { return }
        entries[parent]?.remove(name)
        if let count = entries[parent]?.rows.count, count < Self.minimumRows / 2 { remove(parent) }
    }

    mutating func remove(_ parent: UInt32) {
        if let entry = entries.removeValue(forKey: parent) {
            recency.remove(entry.slot, cost: entry.cost)
        }
    }
}
