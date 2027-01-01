/// A sibling normally points to the previous row or ends the chain.
struct SiblingLinks {
    private static let absent: UInt64 = 0
    private static let previous: UInt64 = 1
    private static let explicit: UInt64 = 2

    // Each word holds 32 links. The last unfinished word is kept inline
    // so appending only writes to the mapped column once per word.
    private var words = ColumnBuffer<UInt64>()
    private var tail: UInt64 = 0
    private var explicitRows: [UInt32: Int32] = [:]
    // Interleaved directories can have very few adjacent siblings but
    // almost all links still fit a short backward distance. Zero ends
    // the chain. The sentinel keeps forward and far links exact.
    private var distances: ColumnBuffer<UInt16>?
    private var dense: ColumnBuffer<Int32>?
    private(set) var count = 0

    var payloadBytes: Int {
        words.count * MemoryLayout<UInt64>.stride + (dense?.count ?? 0) * MemoryLayout<Int32>.stride
            + (distances?.count ?? 0) * MemoryLayout<UInt16>.stride
            + explicitRows.count * (MemoryLayout<UInt32>.stride + MemoryLayout<Int32>.stride)
    }

    mutating func reserveCapacity(_ minimum: Int) {
        if dense != nil {
            dense!.reserveCapacity(minimum)
        } else if distances != nil {
            distances!.reserveCapacity(minimum)
        } else {
            words.reserveCapacity((minimum + 31) / 32)
        }
    }

    subscript(row: Int) -> Int32 {
        get {
            if let dense { return dense[row] }
            if let distances {
                let delta = distances[row]
                if delta == 0 { return -1 }
                if delta != .max { return Int32(row - Int(delta)) }
                return explicitRows[UInt32(row)]!
            }
            switch code(at: row) {
            case Self.absent: return -1
            case Self.previous: return Int32(row) - 1
            default: return explicitRows[UInt32(row)]!
            }
        }
        set {
            if dense != nil {
                dense![row] = newValue
                return
            }
            if distances != nil {
                let old = distances![row]
                let delta = Self.distance(to: newValue, from: row)
                distances![row] = delta
                if delta == .max {
                    explicitRows[UInt32(row)] = newValue
                    expandIfNeeded()
                } else if old == .max {
                    explicitRows.removeValue(forKey: UInt32(row))
                }
                return
            }
            let oldCode = code(at: row)
            let encoded = encode(newValue, at: row)
            if oldCode == Self.explicit && encoded != Self.explicit {
                explicitRows.removeValue(forKey: UInt32(row))
            }
            setCode(encoded, at: row)
            if encoded == Self.explicit { promoteIfNeeded() }
        }
    }

    mutating func append(_ sibling: Int32) {
        if dense != nil {
            dense!.append(sibling)
            count += 1
            return
        }
        if distances != nil {
            let delta = Self.distance(to: sibling, from: count)
            distances!.append(delta)
            count += 1
            if delta == .max {
                explicitRows[UInt32(count - 1)] = sibling
                expandIfNeeded()
            }
            return
        }
        let encoded = encode(sibling, at: count)
        tail |= encoded << ((count & 31) * 2)
        count += 1
        if count & 31 == 0 {
            words.append(tail)
            tail = 0
        }
        if encoded == Self.explicit { promoteIfNeeded() }
    }

    /// Rebuild packed links one word at a time when loading a snapshot.
    mutating func rebuild(rowCount: Int, siblingAt: (Int) -> Int32) {
        precondition(count == 0)
        reserveCapacity(rowCount)
        while count < rowCount && dense == nil && distances == nil {
            let start = count
            let end = min(start + 32, rowCount)
            var word: UInt64 = 0
            let previousExplicit = explicitRows.count
            for row in start..<end {
                let sibling = siblingAt(row)
                if sibling >= 0 { word |= encode(sibling, at: row) << ((row - start) * 2) }
            }
            count = end
            if end - start == 32 { words.append(word) }
            else { tail = word }
            if explicitRows.count != previousExplicit { promoteIfNeeded() }
        }
        if count < rowCount { reserveCapacity(rowCount) }
        while count < rowCount { append(siblingAt(count)) }
    }

    private func code(at row: Int) -> UInt64 {
        let wordIndex = row >> 5
        let value: UInt64
        if wordIndex == count >> 5 {
            precondition(row < count)
            value = tail
        } else {
            value = words[wordIndex]
        }
        return (value >> ((row & 31) * 2)) & 3
    }

    private mutating func setCode(_ code: UInt64, at row: Int) {
        let wordIndex = row >> 5
        let shift = (row & 31) * 2
        let mask = UInt64(3) << shift
        let encoded = code << shift
        if wordIndex == count >> 5 {
            tail = (tail & ~mask) | encoded
        } else {
            words[wordIndex] = (words[wordIndex] & ~mask) | encoded
        }
    }

    private mutating func encode(_ sibling: Int32, at row: Int) -> UInt64 {
        if sibling < 0 { return Self.absent }
        if sibling == Int32(row) - 1 { return Self.previous }
        explicitRows[UInt32(row)] = sibling
        return Self.explicit
    }

    private static func distance(to sibling: Int32, from row: Int) -> UInt16 {
        if sibling < 0 { return 0 }
        let distance = row - Int(sibling)
        return distance > 0 && distance < Int(UInt16.max) ? UInt16(distance) : .max
    }

    private mutating func promoteIfNeeded() {
        guard explicitRows.count > max(128, count / 16) else { return }
        var shorter = ColumnBuffer<UInt16>()
        shorter.reserveCapacity(count)
        var exceptions = [UInt32: Int32]()
        for row in 0..<count {
            let sibling = self[row]
            let delta = Self.distance(to: sibling, from: row)
            shorter.append(delta)
            if delta == .max { exceptions[UInt32(row)] = sibling }
        }
        distances = shorter
        explicitRows = exceptions
        words.removeAll()
        tail = 0
        expandIfNeeded()
    }

    private mutating func expandIfNeeded() {
        // Fall back once if long or forward links become common.
        guard explicitRows.count > max(128, count / 16) else { return }
        var expanded = ColumnBuffer<Int32>()
        expanded.reserveCapacity(count)
        for row in 0..<count { expanded.append(self[row]) }
        dense = expanded
        distances = nil
        explicitRows.removeAll()
    }
}
