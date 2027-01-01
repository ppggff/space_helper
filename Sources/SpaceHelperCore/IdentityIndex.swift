import Foundation

final class IdentityIndex {
    // Preserve open-addressing positions, including tombstones and the
    // winning row for hard links. A rank lookup skips untouched empty slots.
    private struct Packed {
        let capacity: Int
        var occupied = ColumnBuffer<UInt64>()
        var offsets = ColumnBuffer<UInt32>()
        var words = ColumnBuffer<UInt32>()
        var changes: [Int: UInt32] = [:]

        init(_ source: ColumnBuffer<UInt32>, filled: Int) {
            capacity = source.count
            occupied.reserveCapacity(capacity / 64)
            offsets.reserveCapacity(capacity / 64)
            words.reserveCapacity(filled)
            source.withUnsafeBufferPointer { slots in
                for start in stride(from: 0, to: slots.count, by: 64) {
                    offsets.append(UInt32(words.count))
                    var mask: UInt64 = 0
                    for offset in 0..<64 where slots[start + offset] != IdentityIndex.empty {
                        mask |= UInt64(1) << offset
                        words.append(slots[start + offset])
                    }
                    occupied.append(mask)
                }
            }
        }

        subscript(slot: Int) -> UInt32 {
            if let changed = changes[slot] { return changed }
            let group = slot / 64, bit = UInt64(1) << (slot % 64)
            let mask = occupied[group]
            guard mask & bit != 0 else { return IdentityIndex.empty }
            return words[Int(offsets[group]) + (mask & (bit - 1)).nonzeroBitCount]
        }

        var bytes: Int {
            occupied.count * 8 + offsets.count * 4 + words.count * 4 + changes.count * 12
        }
    }

    private var packed: Packed?
    private(set) var mutation: UInt64 = 0
    var bytes: Int { packed?.bytes ?? recordIDs.count * 4 }
    var canPack: Bool {
        packed == nil && capacity >= 131_072 && capacity <= Int(UInt32.max)
            && capacity.isMultiple(of: 64) && count + tombstones < capacity * 3 / 4
    }

    func pack() {
        guard canPack else { return }
        packed = Packed(recordIDs, filled: count + tombstones)
        recordIDs = ColumnBuffer()
    }

    private func expand() {
        guard let packed else { return }
        recordIDs = ColumnBuffer(repeating: Self.empty, count: packed.capacity)
        recordIDs.withUnsafeMutableBufferPointer { slots in
            var position = 0
            for group in 0..<packed.occupied.count {
                var mask = packed.occupied[group]
                while mask != 0 {
                    slots[group * 64 + mask.trailingZeroBitCount] = packed.words[position]
                    position += 1
                    mask &= mask - 1
                }
            }
            for (index, value) in packed.changes { slots[index] = value }
        }
        self.packed = nil
    }

    private func word(_ slot: Int) -> UInt32 { packed?[slot] ?? recordIDs[slot] }

    private var recordIDs: ColumnBuffer<UInt32>
    private var tombstones = 0
    private var rowMask = UInt32.max
    private static let compactRowMask: UInt32 = 0x00ff_ffff

    private static let empty = UInt32.max
    private static let deleted = UInt32.max - 1

    private(set) var count = 0

    init() {
        recordIDs = ColumnBuffer(repeating: Self.empty, count: 1024)
    }

    func copy() -> IdentityIndex {
        let copy = IdentityIndex()
        copy.recordIDs = recordIDs
        copy.packed = packed
        copy.mutation = mutation
        copy.count = count
        copy.tombstones = tombstones
        copy.rowMask = rowMask
        return copy
    }

    var capacity: Int { packed?.capacity ?? recordIDs.count }

    func id(for identity: FileIdentity, identityAt: (UInt32) -> FileIdentity) -> UInt32? {
        findSlot(for: identity, identityAt: identityAt).map { word($0) & rowMask }
    }

    func set(_ recordID: UInt32, for identity: FileIdentity, identityAt: (UInt32) -> FileIdentity) {
        mutation &+= 1
        if let cold = packed, cold.changes.count < 8192, recordID <= rowMask,
           (count + tombstones + 1) * 10 < cold.capacity * 7 {
            let hash = Self.hash(identity), tag = Self.tag(hash, rowMask: rowMask)
            var index = Self.bucket(hash, capacity: cold.capacity)
            while true {
                let old = cold[index]
                if old == Self.empty { count += 1; break }
                if old != Self.deleted, old & ~rowMask == tag, identityAt(old & rowMask) == identity { break }
                index = index + 1 == cold.capacity ? 0 : index + 1
            }
            packed!.changes[index] = recordID | tag
            return
        }
        expand()
        prepareInsert(1, widen: recordID > rowMask, identityAt: identityAt)
        let mask = rowMask
        let inserted = recordIDs.withUnsafeMutableBufferPointer {
            Self.insert(recordID, for: identity, into: $0, rowMask: mask, identityAt: identityAt)
        }
        if inserted { count += 1 }
    }

    private func prepareInsert(_ incoming: Int, widen: Bool, identityAt: (UInt32) -> FileIdentity) {
        let live = count + incoming
        var capacity = recordIDs.count
        guard widen || (live + tombstones) * 10 >= capacity * 7 else { return }
        // Keep headroom after rebuilding, but never grow just to store deleted entries.
        while live * 10 >= capacity * 7 { capacity *= 2 }
        if !widen && capacity == recordIDs.count && live * 10 > capacity * 6 {
            capacity = Self.mappedCapacity(for: live)
        }
        rehash(capacity, identityAt: identityAt, widen: widen)
    }

    func set(_ rows: Range<UInt32>, identityAt: (UInt32) -> FileIdentity) {
        guard !rows.isEmpty else { return }
        if packed != nil, rows.count < 512 {
            for row in rows { set(row, for: identityAt(row), identityAt: identityAt) }
            return
        }
        mutation &+= 1
        expand()
        prepareInsert(rows.count, widen: rows.upperBound - 1 > rowMask, identityAt: identityAt)

        var added = 0
        let mask = rowMask
        recordIDs.withUnsafeMutableBufferPointer { slots in
            for row in rows {
                if Self.insert(row, for: identityAt(row), into: slots, rowMask: mask, identityAt: identityAt) { added += 1 }
            }
        }
        count += added
    }

    // Snapshot rows are immutable and their columns have already been validated.
    // Populate the final table directly, preserving the last live ID for hard links.
    func load(from base: MappedBinaryBase) {
        mutation &+= 1
        packed = nil
        // The checkpoint gives us the exact size. Aim for 60% occupancy,
        // leaving room for the delta and live events before the 70% rebuild.
        // Rounding several million rows to the next power of two could leave
        // nearly twice as many empty slots as necessary on every open disk.
        let capacity = Self.mappedCapacity(for: base.recordCount)
        rowMask = base.recordCount <= Int(Self.compactRowMask) + 1 ? Self.compactRowMask : UInt32.max
        recordIDs = ColumnBuffer(repeating: Self.empty, count: capacity)
        var occupied = 0
        let mask = rowMask
        base.withIdentities { identity in
            recordIDs.withUnsafeMutableBufferPointer { slots in
                for id in 0..<base.recordCount {
                    let key = identity(id)
                    if Self.insert(UInt32(id), for: key, into: slots, rowMask: mask, identityAt: { identity(Int($0)) }) {
                        occupied += 1
                    }
                }
            }
        }
        count = occupied
        tombstones = 0
    }

    private static func mappedCapacity(for rows: Int) -> Int {
        let target = (rows * 5 + 2) / 3
        return max(1024, (target + 1023) & ~1023)
    }

    func removeValue(forKey identity: FileIdentity, identityAt: (UInt32) -> FileIdentity) {
        guard let index = findSlot(for: identity, identityAt: identityAt) else { return }
        mutation &+= 1
        if let cold = packed, cold.changes.count < 8192 { packed!.changes[index] = Self.deleted }
        else { expand(); recordIDs[index] = Self.deleted }
        count -= 1
        tombstones += 1
    }

    func reserveCapacity(_ requestedCapacity: Int, identityAt: (UInt32) -> FileIdentity) {
        guard requestedCapacity > capacity else { return }
        mutation &+= 1
        expand()
        var capacity = 1024
        while capacity < requestedCapacity { capacity <<= 1 }
        rehash(capacity, identityAt: identityAt)
    }

    func removeAll() {
        mutation &+= 1
        packed = nil
        recordIDs = ColumnBuffer(repeating: Self.empty, count: 1024)
        count = 0
        tombstones = 0
        rowMask = UInt32.max
    }

    func forEach(identityAt: (UInt32) -> FileIdentity, _ body: (FileIdentity, UInt32) -> Void) {
        for index in 0..<capacity {
            let word = word(index)
            guard word != Self.empty && word != Self.deleted else { continue }
            let recordID = word & rowMask
            body(identityAt(recordID), recordID)
        }
    }

    private func findSlot(for identity: FileIdentity, identityAt: (UInt32) -> FileIdentity) -> Int? {
        let hash = Self.hash(identity)
        let capacity = self.capacity
        let idMask = rowMask
        let tag = Self.tag(hash, rowMask: idMask)
        var index = Self.bucket(hash, capacity: capacity)
        while true {
            let word = word(index)
            if word == Self.empty { return nil }
            if word != Self.deleted, word & ~idMask == tag, identityAt(word & idMask) == identity {
                return index
            }
            index = index + 1 == capacity ? 0 : index + 1
        }
    }

    private func rehash(_ capacity: Int, identityAt: (UInt32) -> FileIdentity, widen: Bool = false) {
        let oldRecordIDs = recordIDs
        let oldMask = rowMask
        if widen { rowMask = UInt32.max }
        let mask = rowMask
        recordIDs = ColumnBuffer(repeating: Self.empty, count: capacity)
        var occupied = 0
        recordIDs.withUnsafeMutableBufferPointer { slots in
            for word in oldRecordIDs where word != Self.empty && word != Self.deleted {
                let recordID = word & oldMask
                if Self.insert(recordID, for: identityAt(recordID), into: slots, rowMask: mask, identityAt: identityAt) {
                    occupied += 1
                }
            }
        }
        count = occupied
        tombstones = 0
    }

    private static func insert(_ recordID: UInt32, for identity: FileIdentity,
                               into slots: UnsafeMutableBufferPointer<UInt32>, rowMask: UInt32,
                               identityAt: (UInt32) -> FileIdentity) -> Bool {
        let hash = Self.hash(identity)
        let tag = Self.tag(hash, rowMask: rowMask)
        var index = Self.bucket(hash, capacity: slots.count)
        var previous = slots[index]
        while previous != Self.empty {
            if previous != Self.deleted, previous & ~rowMask == tag, identityAt(previous & rowMask) == identity {
                slots[index] = recordID | tag
                return false
            }
            index = index + 1 == slots.count ? 0 : index + 1
            previous = slots[index]
        }
        slots[index] = recordID | tag
        return true
    }

    private static func tag(_ hash: UInt64, rowMask: UInt32) -> UInt32 {
        // Keep the high bit clear so encoded rows cannot look like sentinels.
        UInt32(truncatingIfNeeded: hash) & ~rowMask & 0x7f00_0000
    }

    private static func bucket(_ hash: UInt64, capacity: Int) -> Int {
        // Scale the full hash into 0..<capacity. Low bits remain available
        // for collision tags even when the table size is a power of two.
        Int(hash.multipliedFullWidth(by: UInt64(capacity)).high)
    }

    private static func hash(_ identity: FileIdentity) -> UInt64 {
        var value = identity.fileID ^ UInt64(UInt32(bitPattern: identity.deviceID)) &* 0x9e3779b97f4a7c15
        value ^= value >> 30
        value &*= 0xbf58476d1ce4e5b9
        value ^= value >> 27
        value &*= 0x94d049bb133111eb
        value ^= value >> 31
        return value
    }
}
