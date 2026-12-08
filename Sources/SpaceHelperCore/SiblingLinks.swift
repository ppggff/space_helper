/// A sibling normally points to the previous row or ends the chain.
struct SiblingLinks {
    private static let absent: UInt64 = 0
    private static let previous: UInt64 = 1
    private static let explicit: UInt64 = 2

    // Each word holds 32 links. The last unfinished word is kept inline
    // so appending only writes to the mapped column once per word.
    private var words = ColumnBuffer<UInt64>()
    private var tail: UInt64 = 0
    private var explicitRows: [Int: Int32] = [:]
    private var dense: ColumnBuffer<Int32>?
    private(set) var count = 0

    mutating func reserveCapacity(_ minimum: Int) {
        if dense != nil {
            dense!.reserveCapacity(minimum)
        } else {
            words.reserveCapacity((minimum + 31) / 32)
        }
    }

    subscript(row: Int) -> Int32 {
        get {
            if let dense { return dense[row] }
            switch code(at: row) {
            case Self.absent: return -1
            case Self.previous: return Int32(row) - 1
            default: return explicitRows[row]!
            }
        }
        set {
            if dense != nil {
                dense![row] = newValue
                return
            }
            let oldCode = code(at: row)
            let encoded = encode(newValue, at: row)
            if oldCode == Self.explicit && encoded != Self.explicit {
                explicitRows.removeValue(forKey: row)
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
        while count < rowCount && dense == nil {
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
        while count < rowCount {
            dense!.append(siblingAt(count))
            count += 1
        }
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
        explicitRows[row] = sibling
        return Self.explicit
    }

    private mutating func promoteIfNeeded() {
        // Keep the exception table bounded when many links are reordered.
        guard explicitRows.count > max(128, count / 16) else { return }
        var expanded = ColumnBuffer<Int32>()
        expanded.reserveCapacity(count)
        for row in 0..<count { expanded.append(self[row]) }
        dense = expanded
        explicitRows.removeAll()
        words.removeAll()
        tail = 0
    }
}
