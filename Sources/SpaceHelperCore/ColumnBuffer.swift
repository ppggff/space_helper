import Darwin

/// Keeps small fixed-size columns in an Array. Large columns use an anonymous
/// mapping so their pages can be returned when the last snapshot releases them.
struct ColumnBuffer<Element: BitwiseCopyable>: RandomAccessCollection, MutableCollection {
    private final class Mapping {
        let pointer: UnsafeMutablePointer<Element>
        let capacity: Int
        private let byteCount: Int
        var count = 0

        init?(capacity: Int) {
            let (bytes, overflow) = capacity.multipliedReportingOverflow(by: MemoryLayout<Element>.stride)
            guard !overflow, bytes > 0,
                  let address = mmap(nil, bytes, PROT_READ | PROT_WRITE, MAP_PRIVATE | MAP_ANON, -1, 0),
                  address != MAP_FAILED else { return nil }
            pointer = address.bindMemory(to: Element.self, capacity: capacity)
            self.capacity = capacity
            byteCount = bytes
        }

        /// Give the writer a private view of the frozen column. The kernel
        /// can keep untouched pages shared while the snapshot reads its view.
        init?(copying source: Mapping) {
            var address: mach_vm_address_t = 0
            var currentProtection: vm_prot_t = 0
            var maximumProtection: vm_prot_t = 0
            let result = mach_vm_remap(mach_task_self_, &address, mach_vm_size_t(source.byteCount),
                                       0, VM_FLAGS_ANYWHERE, mach_task_self_,
                                       mach_vm_address_t(UInt(bitPattern: source.pointer)), 1,
                                       &currentProtection, &maximumProtection, VM_INHERIT_NONE)
            guard result == KERN_SUCCESS else { return nil }
            pointer = UnsafeMutableRawPointer(bitPattern: UInt(address))!
                .bindMemory(to: Element.self, capacity: source.capacity)
            byteCount = source.byteCount
            capacity = source.capacity
            count = source.count
        }

        deinit {
            pointer.deinitialize(count: count)
            munmap(pointer, byteCount)
        }
    }

    private static var defaultMappingBytes: Int { 512 * 1024 }
    private static var mappingThreshold: Int { defaultMappingBytes / MemoryLayout<Element>.stride }
    private var array: [Element] = []
    private var mapping: Mapping?

    init() {}

    init(repeating value: Element, count: Int, minimumMappingBytes: Int = Self.defaultMappingBytes) {
        if count >= minimumMappingBytes / MemoryLayout<Element>.stride,
           let destination = Mapping(capacity: count) {
            destination.pointer.initialize(repeating: value, count: count)
            destination.count = count
            mapping = destination
        } else {
            array = Array(repeating: value, count: count)
        }
    }

    var count: Int { mapping?.count ?? array.count }
    var capacity: Int { mapping?.capacity ?? array.capacity }
    var startIndex: Int { 0 }
    var endIndex: Int { count }

    subscript(index: Int) -> Element {
        get {
            guard let mapping else { return array[index] }
            precondition(index >= 0 && index < mapping.count)
            return mapping.pointer[index]
        }
        set {
            if mapping != nil {
                prepareWrite(required: count)
                if let mapping {
                    precondition(index >= 0 && index < mapping.count)
                    mapping.pointer[index] = newValue
                    return
                }
            }
            array[index] = newValue
        }
    }

    mutating func reserveCapacity(_ minimum: Int) {
        guard minimum > capacity else { return }
        if mapping != nil || minimum >= Self.mappingThreshold {
            replaceMapping(capacity: minimum)
        } else {
            array.reserveCapacity(minimum)
        }
    }

    mutating func append(_ value: Element) {
        let required = count + 1
        if mapping != nil || required >= Self.mappingThreshold {
            prepareWrite(required: required)
            if let mapping {
                mapping.pointer.advanced(by: mapping.count).initialize(to: value)
                mapping.count = required
                return
            }
        }
        array.append(value)
    }

    mutating func append(contentsOf values: UnsafeBufferPointer<Element>) {
        guard let source = values.baseAddress, !values.isEmpty else { return }
        let required = count + values.count
        if mapping != nil || required >= Self.mappingThreshold {
            prepareWrite(required: required)
            if let mapping {
                mapping.pointer.advanced(by: mapping.count).initialize(from: source, count: values.count)
                mapping.count = required
                return
            }
        }
        array.append(contentsOf: values)
    }

    mutating func removeAll() {
        mapping = nil
        array.removeAll()
    }

    func withUnsafeBufferPointer<Result>(_ body: (UnsafeBufferPointer<Element>) throws -> Result) rethrows -> Result {
        if let mapping {
            return try withExtendedLifetime(mapping) {
                try body(UnsafeBufferPointer(start: mapping.pointer, count: mapping.count))
            }
        }
        return try array.withUnsafeBufferPointer(body)
    }

    mutating func withUnsafeMutableBufferPointer<Result>(
        _ body: (UnsafeMutableBufferPointer<Element>) throws -> Result
    ) rethrows -> Result {
        if mapping != nil {
            prepareWrite(required: count)
            if let mapping {
                return try withExtendedLifetime(mapping) {
                    try body(UnsafeMutableBufferPointer(start: mapping.pointer, count: mapping.count))
                }
            }
        }
        return try array.withUnsafeMutableBufferPointer { try body($0) }
    }

    func withUnsafeBytes<Result>(_ body: (UnsafeRawBufferPointer) throws -> Result) rethrows -> Result {
        try withUnsafeBufferPointer { try body(UnsafeRawBufferPointer($0)) }
    }

    private mutating func prepareWrite(required: Int) {
        let currentCapacity = capacity
        if required > currentCapacity {
            replaceMapping(capacity: Swift.max(required, currentCapacity * 2))
        } else if !isKnownUniquelyReferenced(&mapping) {
            if let mapping, let copy = Mapping(copying: mapping) {
                self.mapping = copy
            } else {
                replaceMapping(capacity: currentCapacity)
            }
        }
    }

    private mutating func replaceMapping(capacity: Int) {
        if let destination = Mapping(capacity: capacity) {
            withUnsafeBufferPointer { source in
                if let address = source.baseAddress, !source.isEmpty {
                    destination.pointer.initialize(from: address, count: source.count)
                }
                destination.count = source.count
            }
            mapping = destination
            array.removeAll()
        } else {
            if let mapping {
                array = Array(UnsafeBufferPointer(start: mapping.pointer, count: mapping.count))
                self.mapping = nil
            }
            array.reserveCapacity(capacity)
        }
    }
}

// As with Array, a writer must detach a shared mapping before changing it.
extension ColumnBuffer: @unchecked Sendable where Element: Sendable {}
