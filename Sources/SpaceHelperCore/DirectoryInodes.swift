/// Exact directory membership with four-byte slots for low inode numbers.
struct DirectoryInodes {
    private var slots = ColumnBuffer(repeating: UInt32(0), count: 64)
    private var uncommon = Set<UInt64>()
    private var count = 0

    init(estimatedCount: Int) {
        var capacity = slots.count
        while estimatedCount > capacity - capacity / 4 { capacity *= 2 }
        if capacity > slots.count { slots = ColumnBuffer(repeating: 0, count: capacity) }
    }

    mutating func insert(_ inode: UInt64) -> Bool {
        // Zero marks an empty slot. Keep it and high inode IDs in the full-width set.
        guard let id = UInt32(exactly: inode), id != 0 else { return uncommon.insert(inode).inserted }
        let inserted = slots.withUnsafeMutableBufferPointer { Self.insert(id, into: $0) }
        guard inserted else { return false }
        count += 1
        if count > slots.count - slots.count / 4 {
            let previous = slots
            slots = ColumnBuffer(repeating: 0, count: previous.count * 2)
            slots.withUnsafeMutableBufferPointer { destination in
                for existing in previous where existing != 0 { _ = Self.insert(existing, into: destination) }
            }
        }
        return true
    }

    private static func insert(_ id: UInt32, into slots: UnsafeMutableBufferPointer<UInt32>) -> Bool {
        var hash = (id ^ (id >> 16)) &* 0x85ebca6b
        hash = (hash ^ (hash >> 13)) &* 0xc2b2ae35
        hash ^= hash >> 16
        let mask = slots.count - 1
        var index = Int(hash) & mask
        while slots[index] != 0 {
            if slots[index] == id { return false }
            index = (index + 1) & mask
        }
        slots[index] = id
        return true
    }
}
