/// Stores a metadata pair whose two values ordinarily agree. A dense fallback
/// keeps unusual volumes from paying hash-table overhead for common differences.
struct RelativeColumn<Reference: FixedWidthInteger & UnsignedInteger & BitwiseCopyable> {
    private(set) var reference = ColumnBuffer<Reference>()
    private var differences: [Int: UInt64] = [:]
    private(set) var dense: ColumnBuffer<UInt64>?
    private var estimatedCount = 0

    var payloadBytes: Int {
        reference.count * MemoryLayout<Reference>.stride + (dense?.count ?? 0) * MemoryLayout<UInt64>.stride
            + differences.count * (MemoryLayout<Int>.stride + MemoryLayout<UInt64>.stride)
    }

    subscript(index: Int) -> UInt64 {
        if let dense { return dense[index] }
        return differences[index] ?? UInt64(reference[index])
    }

    mutating func reserveCapacity(_ count: Int) {
        reference.reserveCapacity(count)
        dense?.reserveCapacity(count)
    }

    mutating func beginBulkAppend(estimatedCount: Int) {
        self.estimatedCount = estimatedCount
    }

    mutating func finishBulkAppend() {
        guard estimatedCount > 0 else { return }
        estimatedCount = 0
        if dense == nil { promoteIfNeeded() }
    }

    mutating func append(reference value: Reference, paired: UInt64) {
        let index = reference.count
        reference.append(value)
        if dense != nil { dense!.append(paired) }
        else if UInt64(value) != paired {
            differences[index] = paired
            promoteIfNeeded()
        }
    }

    mutating func set(at index: Int, reference value: Reference, paired: UInt64) {
        reference[index] = value
        if dense != nil { dense![index] = paired }
        else if UInt64(value) == paired { differences.removeValue(forKey: index) }
        else {
            differences[index] = paired
            promoteIfNeeded()
        }
    }

    private mutating func promoteIfNeeded() {
        // A run of early exceptions may be sparse across the full column.
        let promotionCount = max(reference.count, estimatedCount) / 8
        guard differences.count > max(4096, promotionCount) else { return }
        var values = ColumnBuffer<UInt64>()
        values.reserveCapacity(reference.count)
        for value in reference { values.append(UInt64(value)) }
        for (index, value) in differences { values[index] = value }
        dense = values
        differences.removeAll()
    }
}

extension RelativeColumn where Reference == UInt64 {
    /// Emit differences from the reference column. Matching rows encode as zero.
    func writeDifferences(_ write: (UnsafeRawBufferPointer) throws -> Void) rethrows {
        let blockSize = SnapshotBlock.byteLimit / MemoryLayout<UInt64>.stride
        let rows = differences.keys.sorted()
        var change = 0
        try withUnsafeTemporaryAllocation(of: UInt64.self, capacity: blockSize) { buffer in
            for start in stride(from: 0, to: reference.count, by: blockSize) {
                let end = min(start + blockSize, reference.count)
                let block = UnsafeMutableBufferPointer(rebasing: buffer[..<(end - start)])
                block.initialize(repeating: 0)
                defer { block.deinitialize() }
                if let dense {
                    for row in start..<end { block[row - start] = dense[row] ^ reference[row] }
                } else {
                    while change < rows.count, rows[change] < end {
                        let row = rows[change]
                        block[row - start] = differences[row]! ^ reference[row]
                        change += 1
                    }
                }
                try write(UnsafeRawBufferPointer(block))
            }
        }
    }

}
