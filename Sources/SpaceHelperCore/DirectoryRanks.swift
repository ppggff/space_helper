/// Each word holds a 32-row directory bitmap and the number of preceding
/// directory rows. A row's rank indexes the directory totals columns.
struct DirectoryRanks {
    private var words = ColumnBuffer<UInt64>()
    var payloadBytes: Int { words.count * MemoryLayout<UInt64>.stride }
    private var tail: UInt64 = 0
    private(set) var count = 0
    private(set) var directoryCount = 0

    /// Build the same rank table from unordered row IDs, without sorting
    /// or visiting every intervening file. Pad the last word with clear bits.
    static func covering(_ rows: some Collection<UInt32>, through last: UInt32) -> Self {
        var result = Self()
        let length = (Int(last) >> 5) + 1
        result.count = length * 32
        result.words = ColumnBuffer(repeating: 0, count: length)
        var preceding = 0
        result.words.withUnsafeMutableBufferPointer { words in
            for row in rows {
                words[Int(row) >> 5] |= UInt64(1) << (row & 31)
            }
            for i in words.indices {
                let bits = words[i]
                words[i] = bits | (UInt64(preceding) << 32)
                preceding += bits.nonzeroBitCount
            }
        }
        result.directoryCount = preceding
        result.tail = UInt64(preceding) << 32
        return result
    }

    func prefix(rows: Int) -> Self {
        precondition(rows.isMultiple(of: 32) && rows <= count)
        var result = Self()
        result.count = rows
        result.directoryCount = rank(before: rows)
        result.tail = UInt64(result.directoryCount) << 32
        words.withUnsafeBufferPointer {
            result.words.append(contentsOf: UnsafeBufferPointer(rebasing: $0.prefix(rows / 32)))
        }
        return result
    }

    mutating func reserveCapacity(_ minimum: Int) {
        words.reserveCapacity((minimum + 31) / 32)
    }

    mutating func append(isDirectory: Bool) {
        if isDirectory {
            tail |= UInt64(1) << (count & 31)
            directoryCount += 1
        }
        count += 1
        if count & 31 == 0 {
            words.append(tail)
            tail = UInt64(directoryCount) << 32
        }
    }

    subscript(row: Int) -> Int32 {
        precondition(row >= 0 && row < count)
        let word = word(at: row >> 5)
        let bit = UInt32(1) << (row & 31)
        let directories = UInt32(truncatingIfNeeded: word)
        guard directories & bit != 0 else { return -1 }
        return Int32(Self.rank(in: word, before: bit))
    }

    func rank(before row: Int) -> Int {
        precondition(row >= 0 && row <= count)
        return Self.rank(in: word(at: row >> 5), before: UInt32(1) << (row & 31))
    }

    private static func rank(in word: UInt64, before bit: UInt32) -> Int {
        Int(word >> 32) + (UInt32(truncatingIfNeeded: word) & (bit - 1)).nonzeroBitCount
    }

    func forEachDirectoryReversed(_ body: (Int, Int) -> Void) {
        var rank = directoryCount
        for index in (0..<wordCount).reversed() {
            var directories = UInt32(truncatingIfNeeded: word(at: index))
            while directories != 0 {
                let bit = 31 - directories.leadingZeroBitCount
                directories &= ~(UInt32(1) << bit)
                rank -= 1
                body(index * 32 + bit, rank)
            }
        }
    }

    private var wordCount: Int { (count + 31) / 32 }

    private func word(at index: Int) -> UInt64 {
        index == count >> 5 ? tail : words[index]
    }
}
