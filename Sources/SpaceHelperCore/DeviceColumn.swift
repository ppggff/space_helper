/// Stores a row's logical and physical device IDs using a shared table of
/// pairs. Directory trees usually span only a few device pairs.
struct DeviceColumn {
    struct Pair: Equatable, Hashable {
        let logical: Int32
        let physical: UInt64
    }

    private var slots = NarrowIntegerColumn<Int, UInt8>()
    private var pairs: [Pair] = []
    private var pairIDs: [Pair: Int] = [:]
    private var lastPair: Pair?
    private var lastID = 0

    var payloadBytes: Int {
        slots.payloadBytes + pairs.count * MemoryLayout<Pair>.stride
            + pairIDs.count * (MemoryLayout<Pair>.stride + MemoryLayout<Int>.stride)
    }

    subscript(index: Int) -> Pair { pairs[slots[index]] }

    func writeValues<Value: FixedWidthInteger>(
        _ field: KeyPath<Pair, Value>, _ write: (UnsafeRawBufferPointer) throws -> Void
    ) rethrows {
        let values = pairs.map { $0[keyPath: field] }
        try slots.writeValues(mappedBy: { values[$0] }, write)
    }

    mutating func reserveCapacity(_ count: Int) { slots.reserveCapacity(count) }

    mutating func append(logical: Int32, physical: UInt64) {
        let id = id(for: Pair(logical: logical, physical: physical))
        slots.append(id)
    }

    mutating func set(at index: Int, logical: Int32, physical: UInt64) {
        let id = id(for: Pair(logical: logical, physical: physical))
        slots.set(id, at: index)
    }

    private mutating func id(for pair: Pair) -> Int {
        if lastPair == pair { return lastID }
        let id: Int
        if let stored = pairIDs[pair] {
            id = stored
        } else {
            id = pairs.count
            pairs.append(pair)
            pairIDs[pair] = id
        }
        lastPair = pair
        lastID = id
        return id
    }
}
