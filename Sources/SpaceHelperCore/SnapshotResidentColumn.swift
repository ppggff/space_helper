import CSpaceHelper
import Foundation

/// Read-mostly integer column. Each group of rows stores offsets from its
/// minimum, using the narrowest whole-byte integer that can hold the range.
struct SnapshotResidentColumn {
    private static let groupSize = Int(SHCompactIntegerGroupSize)
    struct Reader {
        fileprivate let groups: UnsafeBufferPointer<SHCompactIntegerGroup>
        fileprivate let bytes: UnsafeRawBufferPointer

        var packedNameOffsets: SHPackedNameOffsets {
            SHPackedNameOffsets(bytes: bytes.baseAddress, groups: groups.baseAddress)
        }

        subscript(row: Int) -> UInt64 {
            let group = groups[row / SnapshotResidentColumn.groupSize]
            let offset = group.offset + (row % SnapshotResidentColumn.groupSize) * group.width
            switch group.width {
            case 0: return group.minimum
            case 1: return group.minimum + UInt64(bytes[offset])
            case 2: return group.minimum + UInt64(bytes.loadUnaligned(fromByteOffset: offset, as: UInt16.self))
            case 4: return group.minimum + UInt64(bytes.loadUnaligned(fromByteOffset: offset, as: UInt32.self))
            default: return bytes.loadUnaligned(fromByteOffset: offset, as: UInt64.self)
            }
        }
    }

    // Anonymous pages for large payloads can be unmapped as soon as the
    // last reader lets go. Heap Data may remain charged after trimming.
    private var bytes = ColumnBuffer<UInt8>()
    private var groups = [SHCompactIntegerGroup]()

    var payloadBytes: Int { bytes.count + groups.count * MemoryLayout<SHCompactIntegerGroup>.stride }

    /// Only a complete snapshot block can precede more rows, so an
    /// unchanged prefix ends at a group boundary even when the tail changed.
    func prefix(rows: Int) -> Self {
        let end = rows / Self.groupSize
        precondition(rows.isMultiple(of: Self.groupSize) && end <= groups.count)
        if end == groups.count { return self }
        var result = Self()
        result.groups = Array(groups.prefix(end))
        // A short surviving prefix should not retain the old column's storage.
        bytes.withUnsafeBufferPointer {
            result.bytes.append(contentsOf: UnsafeBufferPointer(rebasing: $0.prefix(groups[end].offset)))
        }
        return result
    }

    mutating func reserveCapacity(_ rows: Int) {
        bytes.reserveCapacity(rows * 2)
        groups.reserveCapacity((rows + Self.groupSize - 1) / Self.groupSize)
    }

    /// Batches before the final one contain whole groups. All input values
    /// are unsigned bit patterns, including signed columns.
    mutating func append<Value: FixedWidthInteger & UnsignedInteger>(
        _ values: UnsafeRawBufferPointer, as _: Value.Type
    ) {
        let stride = MemoryLayout<Value>.stride
        let count = values.count / stride
        func value(_ row: Int) -> UInt64 {
            UInt64(values.loadUnaligned(fromByteOffset: row * stride, as: Value.self))
        }
        withUnsafeTemporaryAllocation(byteCount: Self.groupSize * 8, alignment: 8) { scratch in
            for start in Swift.stride(from: 0, to: count, by: Self.groupSize) {
                let end = min(start + Self.groupSize, count)
                var minimum = value(start)
                var maximum = minimum
                for row in (start + 1)..<end {
                    let element = value(row)
                    minimum = min(minimum, element)
                    maximum = max(maximum, element)
                }
                let span = maximum - minimum
                let width: Int
                switch span {
                case 0: width = 0
                case ...UInt64(UInt8.max): width = 1
                case ...UInt64(UInt16.max): width = 2
                case ...UInt64(UInt32.max): width = 4
                default: width = 8
                }
                groups.append(SHCompactIntegerGroup(offset: bytes.count, minimum: minimum, width: width))
                guard width > 0 else { continue }
                for row in start..<end {
                    let offset = (row - start) * width
                    let element = value(row)
                    switch width {
                    case 1: scratch[offset] = UInt8(element - minimum)
                    case 2: scratch.storeBytes(of: UInt16(element - minimum), toByteOffset: offset, as: UInt16.self)
                    case 4: scratch.storeBytes(of: UInt32(element - minimum), toByteOffset: offset, as: UInt32.self)
                    default: scratch.storeBytes(of: element, toByteOffset: offset, as: UInt64.self)
                    }
                }
                let payload = UnsafeRawBufferPointer(rebasing: scratch.prefix((end - start) * width))
                bytes.append(contentsOf: payload.bindMemory(to: UInt8.self))
            }
        }
    }

    func withReader<R>(_ body: (Reader) throws -> R) rethrows -> R {
        try groups.withUnsafeBufferPointer { groups in
            try bytes.withUnsafeBytes { try body(Reader(groups: groups, bytes: $0)) }
        }
    }

    subscript(row: Int) -> UInt64 { withReader { $0[row] } }
}
