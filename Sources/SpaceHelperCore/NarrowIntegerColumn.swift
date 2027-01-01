/// Keeps common metadata values in a narrow integer array and retains the full
/// value for rows outside its range, including pre-epoch timestamps.
struct NarrowIntegerColumn<Value: FixedWidthInteger, Storage: FixedWidthInteger & UnsignedInteger & BitwiseCopyable> {
    private var packed = ColumnBuffer<Storage>()
    private var overflow: [Int: Value] = [:]

    var payloadBytes: Int {
        packed.count * MemoryLayout<Storage>.stride
            + overflow.count * (MemoryLayout<Int>.stride + MemoryLayout<Value>.stride)
    }

    mutating func reserveCapacity(_ count: Int) { packed.reserveCapacity(count) }

    subscript(index: Int) -> Value {
        let value = packed[index]
        if value == .max, let wide = overflow[index] { return wide }
        return Value(value)
    }

    mutating func append(_ value: Value) {
        if let narrow = Storage(exactly: value) {
            packed.append(narrow)
        } else {
            overflow[packed.count] = value
            packed.append(.max)
        }
    }

    mutating func set(_ value: Value, at index: Int) {
        let previous = packed[index]
        if let narrow = Storage(exactly: value) {
            if previous == .max { overflow.removeValue(forKey: index) }
            packed[index] = narrow
        } else {
            overflow[index] = value
            packed[index] = .max
        }
    }

    func writeValues(_ write: (UnsafeRawBufferPointer) throws -> Void) rethrows {
        try writeValues(mappedBy: { $0 }, write)
    }

    /// Widen a contiguous span at a time, consulting the exception table only
    /// when the column has overflow values and the slot contains the sentinel.
    func writeValues<Output: FixedWidthInteger>(
        mappedBy project: (Value) -> Output, _ write: (UnsafeRawBufferPointer) throws -> Void
    ) rethrows {
        let strideInBytes = MemoryLayout<Output>.stride
        let blockSize = (256 * 1024) / strideInBytes
        let hasOverflow = !overflow.isEmpty
        try packed.withUnsafeBufferPointer { values in
            guard let source = values.baseAddress else { return }
            try withUnsafeTemporaryAllocation(of: Output.self, capacity: min(blockSize, values.count)) { buffer in
                buffer.initialize(repeating: 0)
                defer { buffer.deinitialize() }
                for start in stride(from: 0, to: values.count, by: blockSize) {
                    let count = min(blockSize, values.count - start)
                    let input = source.advanced(by: start)
                    let output = buffer.baseAddress!
                    if hasOverflow {
                        for offset in 0..<count {
                            let narrow = input[offset]
                            let wide = narrow == .max ? overflow[start + offset] ?? Value(narrow) : Value(narrow)
                            output[offset] = project(wide)
                        }
                    } else {
                        for offset in 0..<count {
                            output[offset] = project(Value(input[offset]))
                        }
                    }
                    try write(UnsafeRawBufferPointer(start: output, count: count * strideInBytes))
                }
            }
        }
    }
}
