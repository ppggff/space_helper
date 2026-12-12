import Foundation

final class IdentityIndex {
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
        copy.count = count
        copy.tombstones = tombstones
        copy.rowMask = rowMask
        return copy
    }

    var capacity: Int { recordIDs.count }

    func id(for identity: FileIdentity, identityAt: (UInt32) -> FileIdentity) -> UInt32? {
        findSlot(for: identity, identityAt: identityAt).map { recordIDs[$0] & rowMask }
    }

    func set(_ recordID: UInt32, for identity: FileIdentity, identityAt: (UInt32) -> FileIdentity) {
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
        if !widen && capacity == recordIDs.count && live * 10 > capacity * 6 { capacity *= 2 }
        rehash(capacity, identityAt: identityAt, widen: widen)
    }

    func set(_ rows: Range<UInt32>, identityAt: (UInt32) -> FileIdentity) {
        guard !rows.isEmpty else { return }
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
        var sparseCapacity = 1024
        while sparseCapacity < base.recordCount * 2 { sparseCapacity <<= 1 }
        var compactCapacity = 1024
        while base.recordCount * 10 >= compactCapacity * 7 { compactCapacity <<= 1 }
        // Keep the usual load limit when a smaller table is possible. Tags
        // avoid fetching the mapped identity for most collisions.
        let compact = compactCapacity < sparseCapacity && base.recordCount <= Int(Self.compactRowMask) + 1
        rowMask = compact ? Self.compactRowMask : UInt32.max
        let capacity = compact ? compactCapacity : sparseCapacity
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

    func removeValue(forKey identity: FileIdentity, identityAt: (UInt32) -> FileIdentity) {
        guard let index = findSlot(for: identity, identityAt: identityAt) else { return }
        recordIDs[index] = Self.deleted
        count -= 1
        tombstones += 1
    }

    func reserveCapacity(_ requestedCapacity: Int, identityAt: (UInt32) -> FileIdentity) {
        var capacity = 1024
        while capacity < requestedCapacity { capacity <<= 1 }
        if capacity > recordIDs.count {
            rehash(capacity, identityAt: identityAt)
        }
    }

    func removeAll() {
        recordIDs = ColumnBuffer(repeating: Self.empty, count: 1024)
        count = 0
        tombstones = 0
        rowMask = UInt32.max
    }

    func forEach(identityAt: (UInt32) -> FileIdentity, _ body: (FileIdentity, UInt32) -> Void) {
        for word in recordIDs where word != Self.empty && word != Self.deleted {
            let recordID = word & rowMask
            body(identityAt(recordID), recordID)
        }
    }

    private func findSlot(for identity: FileIdentity, identityAt: (UInt32) -> FileIdentity) -> Int? {
        let hash = Self.hash(identity)
        let capacityMask = recordIDs.count - 1
        let idMask = rowMask
        let tag = Self.tag(hash, rowMask: idMask)
        var index = Self.bucket(hash, capacityMask: capacityMask)
        while recordIDs[index] != Self.empty {
            let word = recordIDs[index]
            if word != Self.deleted, word & ~idMask == tag, identityAt(word & idMask) == identity {
                return index
            }
            index = (index + 1) & capacityMask
        }
        return nil
    }

    private func rehash(_ requestedCapacity: Int, identityAt: (UInt32) -> FileIdentity, widen: Bool = false) {
        var capacity = 1024
        while capacity < requestedCapacity { capacity <<= 1 }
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
        let capacityMask = slots.count - 1
        let tag = Self.tag(hash, rowMask: rowMask)
        var index = Self.bucket(hash, capacityMask: capacityMask)
        var previous = slots[index]
        while previous != Self.empty {
            if previous != Self.deleted, previous & ~rowMask == tag, identityAt(previous & rowMask) == identity {
                slots[index] = recordID | tag
                return false
            }
            index = (index + 1) & capacityMask
            previous = slots[index]
        }
        slots[index] = recordID | tag
        return true
    }

    private static func tag(_ hash: UInt64, rowMask: UInt32) -> UInt32 {
        // Keep the high bit clear so encoded rows cannot look like sentinels.
        UInt32(truncatingIfNeeded: hash >> 32) & ~rowMask & 0x7f00_0000
    }

    private static func bucket(_ hash: UInt64, capacityMask: Int) -> Int {
        Int(hash & 0x7fff_ffff) & capacityMask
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
