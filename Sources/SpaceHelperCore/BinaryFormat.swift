import CryptoKit
import Darwin
import Foundation
import os

enum BinaryColumn: UInt32, CaseIterable {
    case names = 1
    case nameOffsets
    case nameLengths
    case parents
    case deviceIDs
    case fileIDs
    case physicalDeviceIDs
    case kinds
    case logicalSizes
    case allocatedSizes
    case dataAllocatedSizes
    case linkCounts
    case cloneIDs
    case cloneReferenceCounts
    case flags
    case extendedFlags
    case modificationSeconds
    case modificationNanoseconds
    case logicalTotals
    case allocatedTotals
    case fileCounts
    case directoryCounts
    case deleted
    case totalIndices
    // v3 起新增：去重后分配与可释放空间汇总，只有目录条目持有
    case uniqueAllocatedTotals
    case freeableTotals

    var stride: Int {
        switch self {
        case .names, .kinds, .deleted: 1
        case .nameOffsets, .nameLengths, .parents, .deviceIDs, .linkCounts, .cloneReferenceCounts, .flags, .totalIndices: 4
        default: 8
        }
    }

    var isTotals: Bool {
        switch self {
        case .logicalTotals, .allocatedTotals, .fileCounts, .directoryCounts, .uniqueAllocatedTotals, .freeableTotals: true
        default: false
        }
    }

    var isStored: Bool {
        switch self {
        case .nameOffsets, .deleted, .totalIndices: false
        default: true
        }
    }

    var usesBlockDeltas: Bool { self == .parents || self == .fileIDs }

    var usesBytePlanes: Bool {
        switch self {
        case .deviceIDs, .physicalDeviceIDs, .cloneIDs, .modificationSeconds: false
        default: stride > 1
        }
    }

    var xorReference: BinaryColumn? {
        switch self {
        case .dataAllocatedSizes: .allocatedSizes
        case .cloneIDs: .fileIDs
        default: nil
        }
    }

    var loadsAtOpen: Bool {
        switch self {
        case .nameLengths, .kinds, .parents, .deviceIDs, .fileIDs: true
        default: false
        }
    }

    var blockBytes: Int {
        switch self {
        case .names, .nameLengths, .parents, .deviceIDs, .fileIDs, .kinds: SnapshotBlock.byteLimit
        default: 64 * 1024
        }
    }

}

enum BinaryFormatError: Error, LocalizedError {
    case invalid(String)

    var errorDescription: String? {
        switch self {
        case let .invalid(message): message
        }
    }
}

struct SnapshotCoverage: Codable, Equatable {
    var excludedPaths: Set<String> = []
    var retryPaths: [String: Int32] = [:]
}

final class SnapshotSearchNames {
    let bytes: UnsafeBufferPointer<UInt8>
    private let allocation: UnsafeMutableRawPointer

    init(allocation: UnsafeMutableRawPointer, byteCount: Int) {
        self.allocation = allocation
        bytes = .init(start: allocation.assumingMemoryBound(to: UInt8.self), count: byteCount)
    }

    deinit { munmap(allocation, bytes.count) }

    func withName<R>(offset: Int, length: Int, _ body: (UnsafeBufferPointer<UInt8>) throws -> R) rethrows -> R {
        try body(UnsafeBufferPointer(rebasing: bytes[offset..<(offset + length)]))
    }
}

/// Navigation stays decoded. The packed inode column used to build the identity
/// table can give way to bounded block reads once monitoring becomes idle.
final class MappedBinaryBase {
    static let cachedBlocksPerColumn = 4
    static let currentVersion: UInt32 = 6
    static let headerSize = 128
    static let digestOffset = 96
    static let magic = Array("SHIDX001".utf8)
    static let storedColumns = BinaryColumn.allCases.filter(\.isStored)

    private let address: UnsafeRawPointer
    let byteCount: Int
    let header: Data
    let rootPath: String
    let lastEventID: UInt64
    let coverage: SnapshotCoverage
    let fsEventsUUID: String?
    let savedAt: Date
    let checkpointID: UUID?
    let calibrationDate: Date
    let recordCount: Int
    let directoryCount: Int
    let nameByteCount: Int
    let rootID: UInt32
    var logicalByteCount: Int {
        Self.storedColumns.reduce(0) { size, column in
            size + (column == .names ? nameByteCount : column.isTotals ? directoryCount : recordCount) * column.stride
        }
    }

    private let columns: [[SnapshotBlockLocation]]
    private let kinds: Data
    private let nameOffsets: SnapshotResidentColumn
    private let parents: SnapshotResidentColumn
    private let devices: SnapshotResidentColumn
    // Copies of the store can share this base while the live writer trims it.
    // Readers pin the value, never a pointer into a released buffer.
    private let inodeStorage: OSAllocatedUnfairLock<SnapshotResidentColumn?>
    private var inodes: SnapshotResidentColumn? { inodeStorage.withLock { $0 } }

    // A directory can alternate among more than four identity blocks. Retain
    // only touched groups in their packed representation, with FIFO eviction.
    private struct InodePages {
        static let limit = 8 * 1024 * 1024
        var bytes = 0
        var pages = [Int: SnapshotResidentColumn]()
        var order = [Int]()

        mutating func admit(_ page: SnapshotResidentColumn, at index: Int) {
            guard pages[index] == nil else { return }
            while bytes + page.payloadBytes > Self.limit, !order.isEmpty {
                bytes -= pages.removeValue(forKey: order.removeFirst())!.payloadBytes
            }
            order.append(index)
            pages[index] = page
            bytes += page.payloadBytes
        }
    }

    private let inodePages = OSAllocatedUnfairLock(initialState: InodePages())

    private func coldInode(_ row: Int) -> UInt64 {
        let rows = BinaryColumn.fileIDs.blockBytes / MemoryLayout<UInt64>.stride
        let index = row / rows
        if let page = inodePages.withLock({ $0.pages[index] }) { return page[row % rows] }
        var page = SnapshotResidentColumn()
        block(.fileIDs, at: index).withUnsafeBytes { page.append($0, as: UInt64.self) }
        inodePages.withLock { [page] in $0.admit(page, at: index) }
        return page[row % rows]
    }

    var columnBytes: [String: Int] {
        ["names": nameOffsets.payloadBytes, "parents": parents.payloadBytes, "devices": devices.payloadBytes,
         "directoryRanks": directoryRanks.payloadBytes,
         "inodePages": inodePages.withLock { $0.bytes },
         "inodes": inodes?.payloadBytes ?? 0, "kinds": kinds.count, "decoded": blockCache.payloadBytes]
    }

    func trimIdleBlocks() {
        let old = inodeStorage.withLock { column in
            let old = column
            column = nil
            return old
        }
        let cold = inodePages.withLock { pages in
            let prior = pages
            pages = InodePages()
            return prior
        }
        withExtendedLifetime((old, cold)) { blockCache.trim() }
    }
    let directoryRanks: DirectoryRanks
    private let blockCache = SnapshotBlockCache()

    init(url: URL, reusingValidationFrom previous: MappedBinaryBase? = nil, background: Bool = false) throws {
        let fd = open(url.path, O_RDONLY | O_CLOEXEC | O_NONBLOCK)
        guard fd >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        defer { close(fd) }
        var status = stat()
        guard fstat(fd, &status) == 0, status.st_mode & S_IFMT == S_IFREG, status.st_size >= Self.headerSize else {
            throw BinaryFormatError.invalid("Snapshot is not a regular index file")
        }
        let byteCount = Int(status.st_size)
        let raw = mmap(nil, byteCount, PROT_READ, MAP_PRIVATE, fd, 0)
        guard raw != MAP_FAILED, let raw else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .ENOMEM) }
        let address = UnsafeRawPointer(raw)
        do {
            let layout = try Layout(address: address, count: byteCount)
            var kinds = Data()
            var nameOffsets = SnapshotResidentColumn()
            var parents = SnapshotResidentColumn()
            var devices = SnapshotResidentColumn()
            var inodes = SnapshotResidentColumn()
            var ranks = DirectoryRanks()
            var end: UInt32 = 0
            try Self.validateColdBlocks(layout.columns, address: address, byteCount: byteCount,
                                        previous: previous, background: background)
            for column in Self.storedColumns where column.loadsAtOpen {
                let blocks = layout.columns[Int(column.rawValue)]
                var first = 0
                // Old parent IDs were validated against the old row count.
                // A smaller snapshot must recheck them against the new bound.
                if let previous, column != .parents || layout.records >= previous.recordCount {
                    let old = previous.columns[Int(column.rawValue)]
                    while first < blocks.count, first < old.count,
                          previous.matches(old[first], blocks[first], at: address) {
                        first += 1
                    }
                    if first > 0 {
                        let rows = first == blocks.count ? layout.records : first * (column.blockBytes / column.stride)
                        let complete = rows == previous.recordCount
                        switch column {
                        case .nameLengths:
                            nameOffsets = complete ? previous.nameOffsets : previous.nameOffsets.prefix(rows: rows)
                            end = previous.nameOffset(rows)
                        case .parents: parents = complete ? previous.parents : previous.parents.prefix(rows: rows)
                        case .deviceIDs: devices = complete ? previous.devices : previous.devices.prefix(rows: rows)
                        case .fileIDs:
                            if let retained = previous.inodes {
                                inodes = complete ? retained : retained.prefix(rows: rows)
                            } else { first = 0 }
                        case .kinds:
                            kinds = complete ? previous.kinds : previous.kinds.subdata(in: 0..<(rows / 4))
                            ranks = complete ? previous.directoryRanks : previous.directoryRanks.prefix(rows: rows)
                        default: preconditionFailure("Unexpected resident column")
                        }
                    }
                }
                guard first < blocks.count else { continue }
                switch column {
                case .nameLengths: nameOffsets.reserveCapacity(layout.records)
                case .parents: parents.reserveCapacity(layout.records)
                case .fileIDs: inodes.reserveCapacity(layout.records)
                case .kinds:
                    kinds.reserveCapacity((layout.records + 3) / 4)
                    ranks.reserveCapacity(layout.records)
                default: break
                }
                for block in blocks[first...] {
                    let data = try block.decode(from: address, column: column)
                    switch column {
                    case .nameLengths:
                        try data.withUnsafeBytes { bytes in
                            try withUnsafeTemporaryAllocation(of: UInt32.self, capacity: bytes.count / 4) { converted in
                                for row in converted.indices {
                                    converted[row] = end
                                    let length = bytes.loadUnaligned(fromByteOffset: row * 4, as: UInt32.self)
                                    let (next, overflow) = end.addingReportingOverflow(length)
                                    guard !overflow, next <= layout.names else {
                                        throw BinaryFormatError.invalid("Snapshot names exceed their arena")
                                    }
                                    end = next
                                }
                                nameOffsets.append(UnsafeRawBufferPointer(converted), as: UInt32.self)
                            }
                        }
                    case .kinds:
                        var packed: UInt8 = 0
                        // Nonfinal blocks have a multiple of four rows.
                        for (index, kind) in data.enumerated() {
                            guard kind < 4, ItemKind(rawValue: kind) != nil else {
                                throw BinaryFormatError.invalid("Snapshot item kind is invalid")
                            }
                            ranks.append(isDirectory: kind == ItemKind.directory.rawValue)
                            packed |= kind << ((index & 3) * 2)
                            if index & 3 == 3 {
                                kinds.append(packed)
                                packed = 0
                            }
                        }
                        if data.count & 3 != 0 { kinds.append(packed) }
                    case .parents:
                        try data.withUnsafeBytes { bytes in
                            for offset in stride(from: 0, to: bytes.count, by: 4) {
                                let parent = bytes.loadUnaligned(fromByteOffset: offset, as: Int32.self)
                                guard parent >= -1, parent < layout.records else {
                                    throw BinaryFormatError.invalid("Snapshot parent is out of range")
                                }
                            }
                            parents.append(bytes, as: UInt32.self)
                        }
                    case .deviceIDs: data.withUnsafeBytes { devices.append($0, as: UInt32.self) }
                    case .fileIDs: data.withUnsafeBytes { inodes.append($0, as: UInt64.self) }
                    default: break
                    }
                }
            }
            guard end == layout.names, ranks.directoryCount == layout.directories else {
                throw BinaryFormatError.invalid("Snapshot records do not match the header")
            }
            self.address = address
            self.byteCount = byteCount
            header = Data(bytes: address, count: Self.headerSize)
            rootPath = layout.rootPath
            lastEventID = layout.eventID
            coverage = layout.coverage
            checkpointID = layout.checkpointID
            fsEventsUUID = layout.uuid
            savedAt = layout.savedAt
            calibrationDate = layout.calibrationDate
            recordCount = layout.records
            directoryCount = layout.directories
            nameByteCount = layout.names
            rootID = layout.rootID
            columns = layout.columns
            self.kinds = kinds
            self.nameOffsets = nameOffsets
            self.parents = parents
            self.devices = devices
            inodeStorage = OSAllocatedUnfairLock(initialState: Optional(inodes))
            directoryRanks = ranks
        } catch {
            munmap(raw, byteCount)
            throw error
        }
    }

    private func matches(_ old: SnapshotBlockLocation, _ new: SnapshotBlockLocation, at source: UnsafeRawPointer) -> Bool {
        old.compressed == new.compressed && old.decodedBytes == new.decodedBytes && old.storedBytes == new.storedBytes
            && memcmp(address + old.offset, source + new.offset, new.storedBytes) == 0
    }

    private static func validateColdBlocks(
        _ columns: [[SnapshotBlockLocation]], address: UnsafeRawPointer, byteCount: Int,
        previous: MappedBinaryBase?, background: Bool
    ) throws {
        let blocks = storedColumns.filter { !$0.loadsAtOpen }.flatMap { column in
            let slot = Int(column.rawValue)
            let oldBlocks = previous?.columns[slot] ?? []
            return columns[slot].enumerated().compactMap { index, block -> (BinaryColumn, SnapshotBlockLocation)? in
                // Each distinct compressed block is still checked. The layout
                // has already compared every byte of any repeated full block.
                guard block.compressed, block.cacheIndex == index else { return nil }
                if let previous, index < oldBlocks.count {
                    let old = oldBlocks[index]
                    // The whole new file was authenticated above. Reuse the
                    // decode check only for identical bytes in this column.
                    if previous.matches(old, block, at: address) {
                        return nil
                    }
                }
                return (column, block)
            }
        }
        guard !blocks.isEmpty else { return }
        // Periodic checkpoints already run on a utility worker alongside
        // live events. Keep the same validation but reserve fan-out for open.
        let workerCount = !background && byteCount >= 16 * 1024 * 1024 ? min(4, blocks.count) : 1
        let failure = OSAllocatedUnfairLock<Error?>(initialState: nil)
        // The read-only mapping stays alive until all validators return.
        let input = UncheckedTransfer(address)
        let validate: @Sendable (Int) -> Void = { worker in
            do {
                var scratch = Data(count: SnapshotBlock.byteLimit + 1)
                try scratch.withUnsafeMutableBytes { buffer in
                    for index in stride(from: worker, to: blocks.count, by: workerCount) {
                        let (column, block) = blocks[index]
                        try block.validate(from: input.value, column: column, using: buffer)
                    }
                }
            } catch {
                failure.withLock { if $0 == nil { $0 = error } }
            }
        }
        if workerCount == 1 { validate(0) }
        else { DispatchQueue.concurrentPerform(iterations: workerCount, execute: validate) }
        if let error = failure.withLock({ $0 }) { throw error }
    }

    deinit {
        munmap(UnsafeMutableRawPointer(mutating: address), byteCount)
    }

    func withParentIDs<R>(_ body: ((Int) -> Int32) -> R) -> R {
        withParentColumn { reader in
            body { Int32(bitPattern: UInt32(reader[$0])) }
        }
    }

    func withParentColumn<R>(_ body: (SnapshotResidentColumn.Reader) throws -> R) rethrows -> R {
        try parents.withReader(body)
    }

    func withIdentities<R>(_ body: ((Int) -> FileIdentity) -> R) -> R {
        devices.withReader { devices in
            guard let inodes else {
                let read = sequentialStoredValues(.fileIDs, as: UInt64.self)
                return body { FileIdentity(deviceID: Int32(bitPattern: UInt32(devices[$0])), fileID: read(UInt32($0))) }
            }
            return inodes.withReader { inodes in
                body { FileIdentity(deviceID: Int32(bitPattern: UInt32(devices[$0])), fileID: inodes[$0]) }
            }
        }
    }

    /// The clone column stores clone ID XOR inode. A zero mask and two
    /// counts at most one rule out explicit sharing without reading the inode.
    /// Hold one decoded block per column for the whole range, not one lock
    /// acquisition per field per file. The final block may be short.
    func forEachSharingBlock(
        _ visit: (Range<Int>, (Int) -> (links: UInt32, clones: UInt32, mask: UInt64)) -> Bool
    ) -> Bool {
        let maskRows = BinaryColumn.cloneIDs.blockBytes / MemoryLayout<UInt64>.stride
        let countRows = BinaryColumn.linkCounts.blockBytes / MemoryLayout<UInt32>.stride
        precondition(countRows.isMultiple(of: maskRows) &&
                     BinaryColumn.linkCounts.blockBytes == BinaryColumn.cloneReferenceCounts.blockBytes)
        for start in stride(from: 0, to: recordCount, by: maskRows) {
            let range = start..<min(start + maskRows, recordCount)
            let first = start - start % countRows
            let more = block(.cloneIDs, at: start / maskRows).withUnsafeBytes { masks in
                block(.linkCounts, at: start / countRows).withUnsafeBytes { links in
                    block(.cloneReferenceCounts, at: start / countRows).withUnsafeBytes { clones in
                        visit(range) { row in
                            let offset = (row - first) * MemoryLayout<UInt32>.stride
                            return (links.loadUnaligned(fromByteOffset: offset, as: UInt32.self),
                                    clones.loadUnaligned(fromByteOffset: offset, as: UInt32.self),
                                    masks.loadUnaligned(fromByteOffset: (row - start) * MemoryLayout<UInt64>.stride, as: UInt64.self))
                        }
                    }
                }
            }
            if !more { return false }
        }
        return true
    }

    func withNameOffsets<R>(
        _ body: (SnapshotResidentColumn.Reader, (Int) -> UInt32) throws -> R
    ) rethrows -> R {
        try nameOffsets.withReader { reader in
            // The final offset is also needed for the last name.
            try body(reader) { $0 == recordCount ? UInt32(nameByteCount) : UInt32(reader[$0]) }
        }
    }

    private func nameOffset(_ row: Int) -> UInt32 {
        row == recordCount ? UInt32(nameByteCount) : UInt32(nameOffsets[row])
    }

    func value<T>(_ column: BinaryColumn, _ id: UInt32, as type: T.Type) -> T {
        let row = Int(id)
        switch column {
        case .nameOffsets: return nameOffset(row) as! T
        case .nameLengths: return (nameOffset(row + 1) - nameOffset(row)) as! T
        case .parents: return Int32(bitPattern: UInt32(parents[row])) as! T
        case .kinds: return ((kinds[row / 4] >> ((row & 3) * 2)) & 3) as! T
        case .deviceIDs: return Int32(bitPattern: UInt32(devices[row])) as! T
        case .fileIDs:
            if let inodes { return inodes[row] as! T }
            return coldInode(row) as! T
        case .totalIndices: return directoryRanks[row] as! T
        case .deleted: return UInt8(0) as! T
        default: break
        }
        let position = row * column.stride
        if let reference = column.xorReference {
            let stored: UInt64 = storedValue(column, position: position)
            return (stored ^ value(reference, id, as: UInt64.self)) as! T
        }
        return storedValue(column, position: position)
    }

    private func storedValue<T>(_ column: BinaryColumn, position: Int) -> T {
        block(column, at: position / column.blockBytes).withUnsafeBytes {
            $0.loadUnaligned(fromByteOffset: position % column.blockBytes, as: T.self)
        }
    }

    /// A single writer traverses a column in row order. Keep its current
    /// decoded block locally so it only visits the shared cache at block boundaries.
    func sequentialStoredValues<T>(_ column: BinaryColumn, as type: T.Type) -> (UInt32) -> T {
        let stride = column.stride
        let blockBytes = column.blockBytes
        var blockIndex = -1
        var bytes = Data()
        return { row in
            let position = Int(row) * stride
            let index = position / blockBytes
            if blockIndex != index {
                bytes = self.block(column, at: index)
                blockIndex = index
            }
            return bytes.withUnsafeBytes {
                $0.loadUnaligned(fromByteOffset: position % blockBytes, as: type)
            }
        }
    }

    /// Siblings of many directories can alternate in storage order. A depth
    /// first walk revisits these same blocks once per directory. Retain at
    /// most 32 decoded clone blocks (2 MiB) for one writer traversal.
    func subtreeCloneReader() -> (UInt32, UInt64) -> UInt64 {
        let width = BinaryColumn.cloneIDs.blockBytes
        var slots = [(index: Int, data: Data)?](repeating: nil, count: 32)
        return { row, inode in
            let offset = Int(row) * MemoryLayout<UInt64>.stride
            let index = offset / width
            let slot = index % slots.count
            if slots[slot]?.index != index {
                slots[slot] = (index, self.block(.cloneIDs, at: index))
            }
            return slots[slot]!.data.withUnsafeBytes {
                $0.loadUnaligned(fromByteOffset: offset % width, as: UInt64.self) ^ inode
            }
        }
    }

    /// A listing often compares thousands of adjacent rows. Keep one block
    /// per column for this pass only, instead of locking the shared cache
    /// for every field. As with sequentialStoredValues, use on one thread.
    func listingReader() -> (UInt32) -> FileMetadata {
        let physical = sequentialStoredValues(.physicalDeviceIDs, as: UInt64.self)
        let logical = sequentialStoredValues(.logicalSizes, as: UInt64.self)
        let allocated = sequentialStoredValues(.allocatedSizes, as: UInt64.self)
        let data = sequentialStoredValues(.dataAllocatedSizes, as: UInt64.self)
        let links = sequentialStoredValues(.linkCounts, as: UInt32.self)
        let clones = sequentialStoredValues(.cloneIDs, as: UInt64.self)
        let references = sequentialStoredValues(.cloneReferenceCounts, as: UInt32.self)
        let flags = sequentialStoredValues(.flags, as: UInt32.self)
        let extended = sequentialStoredValues(.extendedFlags, as: UInt64.self)
        let seconds = sequentialStoredValues(.modificationSeconds, as: Int64.self)
        let nanos = sequentialStoredValues(.modificationNanoseconds, as: Int64.self)
        return { row in
            let inode = self.value(.fileIDs, row, as: UInt64.self)
            let size = allocated(row)
            // The two relative columns refer to this same immutable row.
            let clone = clones(row) ^ inode
            return FileMetadata(path: "",
                identity: FileIdentity(deviceID: self.value(.deviceIDs, row, as: Int32.self), fileID: inode),
                physicalDeviceID: physical(row),
                kind: ItemKind(rawValue: self.value(.kinds, row, as: UInt8.self)) ?? .other,
                logicalSize: logical(row), allocatedSize: size, dataAllocatedSize: data(row) ^ size,
                linkCount: links(row), cloneID: clone == 0 ? nil : clone, cloneReferenceCount: references(row),
                flags: flags(row), extendedFlags: extended(row),
                modificationSeconds: seconds(row), modificationNanoseconds: nanos(row))
        }
    }

    func makeSearchNames(isCancelled: () -> Bool) -> SnapshotSearchNames? {
        guard nameByteCount > 0, nameByteCount <= 128 * 1024 * 1024, !isCancelled() else { return nil }
        // Release the decoded bytes promptly when the search ends.
        let mapped = mmap(nil, nameByteCount, PROT_READ | PROT_WRITE, MAP_ANON | MAP_PRIVATE, -1, 0)
        guard mapped != MAP_FAILED, let mapped else { return nil }
        var installed = false
        defer { if !installed { munmap(mapped, nameByteCount) } }
        let names = mapped.bindMemory(to: UInt8.self, capacity: nameByteCount)

        let namesOutput = UncheckedTransfer(names)
        let source = UncheckedTransfer(address)
        let blocks = columns[Int(BinaryColumn.names.rawValue)]
        let workers = nameByteCount >= 4 * 1024 * 1024 ? 4 : 1
        let failed = OSAllocatedUnfairLock(initialState: false)
        for start in stride(from: 0, to: blocks.count, by: 64) {
            guard !isCancelled() else { return nil }
            let end = min(start + 64, blocks.count)
            DispatchQueue.concurrentPerform(iterations: workers) { worker in
                for i in stride(from: start + worker, to: end, by: workers) {
                    let destination = namesOutput.value + i * SnapshotBlock.byteLimit
                    if !blocks[i].decodeNames(from: source.value, to: destination) {
                        failed.withLock { $0 = true }
                        return
                    }
                }
            }
            guard !failed.withLock({ $0 }) else { return nil }
        }

        guard !isCancelled() else { return nil }
        installed = true
        return SnapshotSearchNames(allocation: mapped, byteCount: nameByteCount)
    }

    /// Read only the name blocks touched by this sorted batch. At most
    /// eight blocks (2 MiB) are retained locally. Both workers read the
    /// immutable base, while all sibling-table mutations stay on the caller.
    func withOrderedNames(_ rows: some Sequence<UInt32>, _ visit: ((UInt32) -> String) -> Void) {
        nameOffsets.withReader { offsets in
            var indices: [Int] = []
            for row in rows {
                guard row < recordCount else { break }
                let index = Int(offsets[Int(row)]) / SnapshotBlock.byteLimit
                if indices.last != index, index < columns[Int(BinaryColumn.names.rawValue)].count {
                    indices.append(index)
                }
            }
            var remaining = indices[...]
            var window: [Int: Data] = [:]
            var current = -1
            var bytes = Data()
            visit { row in
                let start = Int(offsets[Int(row)])
                let next = Int(row) + 1
                let length = (next == recordCount ? nameByteCount : Int(offsets[next])) - start
                let index = start / SnapshotBlock.byteLimit
                let local = start % SnapshotBlock.byteLimit
                guard length > 0 else { return "" }
                if current != index {
                    if window[index] == nil {
                        window.removeAll(keepingCapacity: true)
                        remaining = remaining.drop(while: { $0 < index })
                        let group = remaining.prefix(8)
                        remaining = remaining.dropFirst(group.count)
                        if group.count >= 4 {
                            let decoded = OSAllocatedUnfairLock(initialState: [Int: Data]())
                            let input = UncheckedTransfer(self)
                            DispatchQueue.concurrentPerform(iterations: 2) { worker in
                                for i in stride(from: group.startIndex + worker, to: group.endIndex, by: 2) {
                                    let block = group[i]
                                    let data = input.value.block(.names, at: block)
                                    decoded.withLock { $0[block] = data }
                                }
                            }
                            window = decoded.withLock { $0 }
                        }
                    }
                    bytes = window[index] ?? self.block(.names, at: index)
                    current = index
                }
                if local + length > bytes.count {
                    // A name can straddle two blocks in this window. The
                    // smaller shared cache may already have evicted both.
                    let joined = self.joinName(first: bytes, offset: start, length: length) { next in
                        window[next] ?? self.block(.names, at: next)
                    }
                    return String(decoding: joined, as: UTF8.self)
                }
                return bytes.withUnsafeBytes { raw in
                    String(decoding: raw.bindMemory(to: UInt8.self)[local..<(local + length)], as: UTF8.self)
                }
            }
        }
    }

    func withNameBytes<R>(offset: Int, length: Int, _ body: (UnsafeBufferPointer<UInt8>) throws -> R) rethrows -> R {
        guard length > 0 else { return try body(.init(start: nil, count: 0)) }
        let first = offset / SnapshotBlock.byteLimit
        let localOffset = offset % SnapshotBlock.byteLimit
        let bytes = block(.names, at: first)
        if localOffset + length <= bytes.count {
            return try bytes.withUnsafeBytes { raw in
                try body(.init(start: raw.baseAddress!.assumingMemoryBound(to: UInt8.self) + localOffset, count: length))
            }
        }
        let joined = joinName(first: bytes, offset: offset, length: length) { block(.names, at: $0) }
        return try joined.withUnsafeBytes { try body($0.bindMemory(to: UInt8.self)) }
    }

    private func joinName(first: Data, offset: Int, length: Int, read: (Int) -> Data) -> Data {
        let limit = SnapshotBlock.byteLimit
        var joined = Data(capacity: length)
        joined.append(first[(offset % limit)...])
        for index in (offset / limit + 1)...((offset + length - 1) / limit) {
            joined.append(read(index).prefix(length - joined.count))
        }
        return joined
    }

    /// Copies complete blocks when the writer has a matching block boundary.
    /// A partial or shifted block is emitted as decoded bytes.
    func writeSnapshotBytes(
        _ range: Range<Int>, column: BinaryColumn,
        decoded: (UnsafeRawBufferPointer) throws -> Void,
        copyBlock: (UnsafeRawBufferPointer) throws -> Bool
    ) throws {
        let blockBytes = column.blockBytes
        let locations = columns[Int(column.rawValue)]
        var position = range.lowerBound
        while position < range.upperBound {
            let index = position / blockBytes
            let offset = position % blockBytes
            let blockLocation = locations[index]
            let count = min(range.upperBound - position, blockLocation.decodedBytes - offset)
            // A short final block may be followed by newly appended rows.
            let copied = offset == 0 && count == blockBytes
                ? try copyBlock(.init(start: address + blockLocation.offset - 4, count: blockLocation.storedBytes + 4))
                : false
            if !copied {
                try block(column, at: index).withUnsafeBytes { bytes in
                    try decoded(.init(rebasing: bytes[offset..<(offset + count)]))
                }
            }
            position += count
        }
    }

    // Partial spans generally left this block in cache. Never decompress a
    // block for the comparison, particularly after a deletion shifts the rows.
    func copyCachedBlock(_ column: BinaryColumn, at index: Int, matching bytes: UnsafeRawBufferPointer,
                         to write: (UnsafeRawBufferPointer) throws -> Void) rethrows -> Bool {
        let locations = columns[Int(column.rawValue)]
        guard locations.indices.contains(index) else { return false }
        let block = locations[index]
        guard block.compressed, block.decodedBytes == bytes.count,
              let data = blockCache.cached(column, index: block.cacheIndex),
              data.withUnsafeBytes({ memcmp($0.baseAddress!, bytes.baseAddress!, bytes.count) == 0 }) else { return false }
        try write(.init(start: address + block.offset - 4, count: block.storedBytes + 4))
        return true
    }

    private func block(_ column: BinaryColumn, at index: Int) -> Data {
        let location = columns[Int(column.rawValue)][index]
        return blockCache.data(for: column, index: location.cacheIndex) {
            // The immutable file was authenticated and every block decoded at open.
            try! location.decode(from: address, column: column)
        }
    }

    private struct Layout {
        let records: Int
        let names: Int
        let directories: Int
        let rootID: UInt32
        let rootPath: String
        let eventID: UInt64
        let uuid: String?
        let savedAt: Date
        let calibrationDate: Date
        let coverage: SnapshotCoverage
        let checkpointID: UUID?
        let columns: [[SnapshotBlockLocation]]

        init(address: UnsafeRawPointer, count: Int) throws {
            func read<T: FixedWidthInteger>(_ offset: Int) -> T {
                address.loadUnaligned(fromByteOffset: offset, as: T.self)
            }
            guard UnsafeRawBufferPointer(start: address, count: 8).elementsEqual(magic) else {
                throw BinaryFormatError.invalid("Snapshot magic does not match")
            }
            let version: UInt32 = read(8)
            guard version == currentVersion else { throw SnapshotError.unsupportedVersion(version) }
            let headerLength: UInt32 = read(12)
            let recordCount: UInt64 = read(16)
            let nameCount: UInt64 = read(24)
            let rootID: UInt32 = read(32)
            let rootLength: UInt32 = read(36)
            let uuidLength: UInt32 = read(48)
            let columnCount: UInt32 = read(52)
            let directoryCount: UInt64 = read(72)
            let coverageLength: UInt32 = read(88)
            guard headerLength == headerSize, recordCount > 0, recordCount <= Int32.max,
                  rootID < recordCount, directoryCount <= recordCount, nameCount <= UInt32.max,
                  rootLength > 0, rootLength <= 16 * 1024, uuidLength <= 1024, columnCount == storedColumns.count else {
                throw BinaryFormatError.invalid("Snapshot header values are invalid")
            }
            let uuidOffset = headerSize + Int(rootLength)
            let coverageOffset = uuidOffset + Int(uuidLength)
            let directoryOffset = coverageOffset + Int(coverageLength)
            var offset = directoryOffset + storedColumns.count * 8
            guard offset <= count else { throw BinaryFormatError.invalid("Snapshot directory is truncated") }
            var digest = SHA256()
            digest.update(bufferPointer: .init(start: address + headerSize, count: count - headerSize))
            digest.update(bufferPointer: .init(start: address, count: digestOffset))
            guard digest.finalize().elementsEqual(UnsafeRawBufferPointer(start: address + digestOffset, count: 32)) else {
                throw BinaryFormatError.invalid("Snapshot SHA-256 does not match")
            }
            func string(offset: Int, length: Int) throws -> String {
                let bytes = UnsafeRawBufferPointer(start: address + offset, count: length)
                guard let value = String(bytes: bytes, encoding: .utf8) else {
                    throw BinaryFormatError.invalid("Snapshot text is not valid UTF-8")
                }
                return value
            }
            records = Int(recordCount)
            names = Int(nameCount)
            directories = Int(directoryCount)
            self.rootID = rootID
            let normalizedRoot = PathRules.normalize(try string(offset: headerSize, length: Int(rootLength)))
            rootPath = normalizedRoot
            uuid = uuidLength == 0 ? nil : try string(offset: uuidOffset, length: Int(uuidLength))
            eventID = read(40)
            savedAt = Date(timeIntervalSince1970: TimeInterval(read(64) as Int64))
            calibrationDate = Date(timeIntervalSince1970: TimeInterval(read(80) as Int64))
            let coverageData = Data(bytes: address + coverageOffset, count: Int(coverageLength))
            coverage = try JSONDecoder().decode(SnapshotCoverage.self, from: coverageData)
            struct Identifier: Decodable { let generation: UUID? }
            checkpointID = (try? JSONDecoder().decode(Identifier.self, from: coverageData))?.generation
            guard coverage.retryPaths.keys.allSatisfy({ $0.hasPrefix("/") && PathRules.contains($0, under: normalizedRoot) }) else {
                throw BinaryFormatError.invalid("Invalid retry scope")
            }
            var blocks = [[SnapshotBlockLocation]](repeating: [], count: BinaryColumn.allCases.count + 1)
            for (index, column) in storedColumns.enumerated() {
                let storedLength: UInt64 = read(directoryOffset + index * 8)
                guard storedLength <= UInt64(count - offset) else {
                    throw BinaryFormatError.invalid("Snapshot column is truncated")
                }
                let columnEnd = offset + Int(storedLength)
                var remaining = (column == .names ? names : column.isTotals ? directories : records) * column.stride
                var repeated: [Data: Int] = [:]
                let slot = Int(column.rawValue)
                while remaining > 0 {
                    guard columnEnd - offset >= 4 else {
                        throw BinaryFormatError.invalid("Snapshot block header is truncated")
                    }
                    let field: UInt32 = read(offset)
                    let compressed = field & SnapshotBlock.compressedFlag != 0
                    let stored = Int(field & ~SnapshotBlock.compressedFlag)
                    let decoded = min(remaining, column.blockBytes)
                    offset += 4
                    guard stored > 0, stored <= columnEnd - offset,
                          compressed ? stored < decoded : stored == decoded else {
                        throw BinaryFormatError.invalid("Snapshot block length is invalid")
                    }
                    // Columns such as flags and clone IDs contain long runs of
                    // constants. Share validation and decoded cache entries, but
                    // retain original offsets for subsequent checkpoint writes.
                    var cacheIndex = blocks[slot].count
                    if !column.loadsAtOpen, compressed, decoded == column.blockBytes, stored <= 256 {
                        let payload = Data(bytes: address + offset, count: stored)
                        if let first = repeated[payload] { cacheIndex = first }
                        else if repeated.count < 1024 { repeated[payload] = cacheIndex }
                    }
                    blocks[slot].append(.init(offset: offset, storedBytes: stored, decodedBytes: decoded,
                                              compressed: compressed, cacheIndex: cacheIndex))
                    offset += stored
                    remaining -= decoded
                }
                guard offset == columnEnd else { throw BinaryFormatError.invalid("Snapshot column length does not match") }
            }
            guard offset == count else { throw BinaryFormatError.invalid("Snapshot has trailing bytes") }
            columns = blocks
        }
    }
}

private final class SnapshotBlockCache {
    private struct Entry {
        let index: Int
        let data: Data
    }

    private let lock = NSLock()
    private var entries = [[Entry]](repeating: [], count: BinaryColumn.allCases.count + 1)

    var payloadBytes: Int { lock.withLock { entries.reduce(0) { sum, group in
        sum + group.reduce(0) { $0 + $1.data.count }
    } } }

    func trim() {
        lock.withLock { entries = Array(repeating: [], count: entries.count) }
    }

    func cached(_ column: BinaryColumn, index: Int) -> Data? {
        lock.withLock { entries[Int(column.rawValue)].first { $0.index == index }?.data }
    }

    func data(for column: BinaryColumn, index: Int, decode: () -> Data) -> Data {
        let key = Int(column.rawValue)
        if let cached = lock.withLock({ () -> Data? in
            guard let hit = entries[key].firstIndex(where: { $0.index == index }) else { return nil }
            if hit == 0 { return entries[key][0].data }
            let entry = entries[key].remove(at: hit)
            entries[key].insert(entry, at: 0)
            return entry.data
        }) { return cached }
        let decoded = decode()
        lock.withLock {
            if entries[key].contains(where: { $0.index == index }) { return }
            if entries[key].count == MappedBinaryBase.cachedBlocksPerColumn { entries[key].removeLast() }
            entries[key].insert(Entry(index: index, data: decoded), at: 0)
        }
        return decoded
    }
}
