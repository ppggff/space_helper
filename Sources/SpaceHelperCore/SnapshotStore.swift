import CryptoKit
import Darwin
import Foundation

public final class IndexSnapshot {
    public let rootPath: String
    public let savedAt: Date
    public let checkpointID: UUID?
    public let baseCheckpointID: UUID?
    public let lastEventID: UInt64
    public let fsEventsUUID: String?
    public let excludedPaths: Set<String>
    let store: IndexStore

    init(store: IndexStore, savedAt: Date, fsEventsUUID: String?, checkpointID: UUID? = UUID(), baseCheckpointID: UUID? = nil) {
        self.rootPath = store.rootPath
        self.savedAt = savedAt
        self.checkpointID = checkpointID
        self.baseCheckpointID = baseCheckpointID ?? checkpointID
        self.lastEventID = store.lastEventID
        self.fsEventsUUID = fsEventsUUID
        self.excludedPaths = store.coverage.excludedPaths
        self.store = store
    }
}

public enum SnapshotError: Error, LocalizedError {
    case invalidRoot(expected: String, actual: String)
    case unsupportedVersion(UInt32)

    public var errorDescription: String? {
        switch self {
        case let .invalidRoot(expected, actual): "Snapshot root \(actual) does not match \(expected)"
        case let .unsupportedVersion(version): "Unsupported snapshot format \(version). Rebuild the index from the volume."
        }
    }
}

struct SnapshotWriteResult {
    let base: MappedBinaryBase
    let indexes: IndexStore.SavedIndexes?
    let writeMilliseconds: Double
    let mapMilliseconds: Double
}

public struct SnapshotStore {
    public init() {}

    public func makeSnapshot(from store: IndexStore, fsEventsUUID: String?) -> IndexSnapshot {
        IndexSnapshot(store: store, savedAt: Date(), fsEventsUUID: fsEventsUUID)
    }

    func makeFrozenSnapshot(from store: IndexStore, fsEventsUUID: String?) -> IndexSnapshot {
        IndexSnapshot(store: store.copyForSnapshot(), savedAt: Date(), fsEventsUUID: fsEventsUUID)
    }

    public func save(_ snapshot: IndexSnapshot, to url: URL) throws {
        let result = try write(snapshot, to: url)
        snapshot.store.installSavedBase(IndexStore(mappedBase: result.base))
    }

    func write(_ snapshot: IndexSnapshot, to url: URL, background: Bool = false) throws -> SnapshotWriteResult {
        let directory = url.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let temporary = directory.appendingPathComponent(".\(url.lastPathComponent).\(UUID().uuidString).tmp")
        do {
            let writeStarted = Date()
            let previous = try writeBinary(snapshot, to: temporary)
            let mapStarted = Date()
            let base = try MappedBinaryBase(url: temporary, reusingValidationFrom: previous, background: background)
            let mapMilliseconds = Date().timeIntervalSince(mapStarted) * 1000
            try withCheckpointDirectoryLock(url) {
                guard rename(temporary.path, url.path) == 0 else {
                    throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
                }
                // The new generation is sufficient to invalidate an older sidecar
                // even if the process stops between rename and unlink.
                _ = unlink(Self.deltaURL(for: url).path)
            }
            let writeMilliseconds = Date().timeIntervalSince(writeStarted) * 1000 - mapMilliseconds
            return SnapshotWriteResult(
                base: base,
                indexes: background ? snapshot.store.savedIndexes() : nil,
                writeMilliseconds: writeMilliseconds,
                mapMilliseconds: mapMilliseconds
            )
        } catch {
            try? FileManager.default.removeItem(at: temporary)
            throw error
        }
    }

    public static func deltaURL(for url: URL) -> URL { url.appendingPathExtension("delta") }

    public func load(from url: URL, expectedRoot: String? = nil, diagnostics: DiagnosticsRecorder? = nil) throws -> IndexSnapshot {
        let started = ProcessInfo.processInfo.systemUptime
        let base: MappedBinaryBase
        do {
            base = try MappedBinaryBase(url: url)
            diagnostics?.recordStage("snapshot_validate_map", since: started)
            if let expectedRoot {
                let expected = PathRules.normalize(expectedRoot)
                guard base.rootPath == expected else {
                    throw SnapshotError.invalidRoot(expected: expected, actual: base.rootPath)
                }
            }
        } catch {
            if let diagnostics, (error as? POSIXError)?.code != .ENOENT {
                diagnostics.record(Self.restoreFailure(error, stage: "base"))
            }
            throw error
        }
        let deriveStarted = ProcessInfo.processInfo.systemUptime
        let store = IndexStore(mappedBase: base)
        diagnostics?.recordStage("snapshot_derived_indexes", since: deriveStarted)
        let deltaStarted = ProcessInfo.processInfo.systemUptime
        defer { diagnostics?.recordStage("snapshot_delta_restore", since: deltaStarted) }
        var checkpoint: SnapshotDelta?
        do {
            checkpoint = try SnapshotDelta.read(beside: url)
            if let delta = checkpoint, delta.baseHeader == base.header {
                try store.restore(delta)
                return IndexSnapshot(store: store, savedAt: delta.savedAt, fsEventsUUID: base.fsEventsUUID,
                                     checkpointID: delta.checkpointID, baseCheckpointID: base.checkpointID)
            }
        } catch {
            if let diagnostics {
                var event = Self.restoreFailure(error, stage: "delta")
                event.eventID = base.lastEventID
                event.records = base.recordCount
                event.details["fallback"] = "baseAndRescan"
                if let checkpoint {
                    event.details["deltaEventID"] = String(checkpoint.eventID)
                    event.details["mutationCount"] = String(checkpoint.mutations.count)
                    event.details["expectedRecords"] = String(checkpoint.recordCount)
                    event.details["replayedRecords"] = String(store.recordCount)
                }
                diagnostics.record(event)
            }
            // Replay may have applied a prefix. Reopen the validated base in
            // memory and force reconciliation before trusting any new cursor.
            let previous = IndexStore(mappedBase: base)
            previous.requireRecoveryAfterInvalidDelta()
            return IndexSnapshot(store: previous, savedAt: base.savedAt, fsEventsUUID: base.fsEventsUUID, checkpointID: base.checkpointID)
        }
        return IndexSnapshot(store: store, savedAt: base.savedAt, fsEventsUUID: base.fsEventsUUID, checkpointID: base.checkpointID)
    }

    // Keep paths, file names and decoder payloads out of diagnostics.
    private static func restoreFailure(_ error: Error, stage: String) -> DiagnosticsEvent {
        var event = DiagnosticsEvent(category: "snapshot_restore_failed")
        event.details["stage"] = stage
        let reason: String
        switch error {
        case SnapshotDelta.Failure.mutation(let index, let operation):
            reason = "mutationFailed"
            event.details["mutationIndex"] = String(index)
            event.details["operation"] = operation
        case SnapshotDelta.Failure.invalidEnvelope: reason = "invalidEnvelope"
        case SnapshotDelta.Failure.checksumMismatch: reason = "checksumMismatch"
        case SnapshotDelta.Failure.invalidCoverage: reason = "invalidCoverage"
        case SnapshotDelta.Failure.mutationLimit: reason = "mutationLimit"
        case SnapshotDelta.Failure.recordCountMismatch: reason = "recordCountMismatch"
        case SnapshotError.invalidRoot: reason = "rootMismatch"
        case SnapshotError.unsupportedVersion: reason = "unsupportedVersion"
        case is BinaryFormatError: reason = "invalidFormat"
        case is DecodingError: reason = "decodeFailed"
        case let failure as POSIXError:
            reason = "ioError"
            event.details["errno"] = String(failure.code.rawValue)
        default: reason = "readFailed"
        }
        event.details["reason"] = reason
        return event
    }

    public func store(from snapshot: IndexSnapshot) -> IndexStore {
        snapshot.store
    }
}

private final class BinaryOutput {
    private let descriptor: Int32
    private let encoder = SnapshotBlockEncoder()
    private let previous: MappedBinaryBase?
    private var blockIndex = 0
    private var buffer = Data()
    private var offset = 0
    private var columnLengths = Data()

    init(url: URL, previous: MappedBinaryBase?) throws {
        self.previous = previous
        descriptor = open(url.path, O_RDWR | O_CREAT | O_EXCL | O_CLOEXEC, 0o600)
        guard descriptor >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        buffer.reserveCapacity(SnapshotBlock.byteLimit)
    }

    deinit { close(descriptor) }

    func writeMetadata(_ data: Data) throws {
        try data.withUnsafeBytes(writeToDescriptor)
    }

    func writeColumn(_ column: BinaryColumn, _ emit: ((UnsafeRawBufferPointer) throws -> Void) throws -> Void) throws {
        let start = offset
        blockIndex = 0
        try emit { try self.write($0, column: column) }
        try flush(column)
        appendScalar(UInt64(offset - start), to: &columnLengths)
    }

    fileprivate func copyAlignedBlock(_ bytes: UnsafeRawBufferPointer) throws -> Bool {
        guard buffer.isEmpty else { return false }
        try writeToDescriptor(bytes)
        blockIndex += 1
        return true
    }

    func finish(header: Data, directoryOffset: Int) throws {
        try overwrite(columnLengths, at: directoryOffset)
        let mapped = mmap(nil, offset, PROT_READ, MAP_PRIVATE, descriptor, 0)
        guard mapped != MAP_FAILED, let mapped else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .ENOMEM) }
        defer { munmap(mapped, offset) }
        var hash = SHA256()
        hash.update(bufferPointer: .init(start: mapped + MappedBinaryBase.headerSize,
                                         count: offset - MappedBinaryBase.headerSize))
        hash.update(data: header.prefix(MappedBinaryBase.digestOffset))
        var authenticated = header
        authenticated.replaceSubrange(MappedBinaryBase.digestOffset..., with: Data(hash.finalize()))
        try overwrite(authenticated, at: 0)
        guard fsync(descriptor) == 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
    }

    private func write(_ bytes: UnsafeRawBufferPointer, column: BinaryColumn) throws {
        let limit = column.blockBytes
        var cursor = 0
        if !buffer.isEmpty {
            let take = min(limit - buffer.count, bytes.count)
            buffer.append(contentsOf: bytes.prefix(take))
            cursor = take
            if buffer.count == limit { try flush(column) }
        }
        while bytes.count - cursor >= limit {
            try writeBlock(UnsafeRawBufferPointer(rebasing: bytes[cursor..<(cursor + limit)]), column: column)
            cursor += limit
        }
        buffer.append(contentsOf: bytes[cursor...])
    }

    private func flush(_ column: BinaryColumn) throws {
        guard !buffer.isEmpty else { return }
        try buffer.withUnsafeBytes { try writeBlock($0, column: column) }
        buffer.removeAll(keepingCapacity: true)
    }

    private func writeBlock(_ bytes: UnsafeRawBufferPointer, column: BinaryColumn) throws {
        defer { blockIndex += 1 }
        // A changed row splits every column's span, even when only its size
        // or timestamp changed. Reuse an identical block without encoding it.
        if let previous, try previous.copyCachedBlock(column, at: blockIndex, matching: bytes, to: writeToDescriptor) {
            return
        }
        try encoder.encode(bytes, column: column) { word, data in
            try withUnsafeBytes(of: word, writeToDescriptor)
            try writeToDescriptor(data)
        }
    }

    private func overwrite(_ data: Data, at position: Int) throws {
        try data.withUnsafeBytes { bytes in
            try writeAll(bytes) { pwrite(descriptor, $0, $1, off_t(position + $2)) }
        }
    }

    private func writeToDescriptor(_ bytes: UnsafeRawBufferPointer) throws {
        try writeAll(bytes) { address, count, _ in Darwin.write(descriptor, address, count) }
        offset += bytes.count
    }

    private func writeAll(
        _ bytes: UnsafeRawBufferPointer, using write: (UnsafeRawPointer, Int, Int) -> Int
    ) throws {
        var cursor = 0
        while cursor < bytes.count {
            let written = write(bytes.baseAddress! + cursor, bytes.count - cursor, cursor)
            if written < 0, errno == EINTR { continue }
            guard written > 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
            cursor += written
        }
    }
}

private struct StoredCoverage: Encodable {
    let excludedPaths: Set<String>
    let retryPaths: [String: Int32]
    let generation: UUID
}

struct DenseSnapshotLayout {
    let nameBytes: Int
    let directoryCount: Int
    let packedNames: Bool
    let packedTotals: Bool
}

struct MappedSnapshotRows {
    enum Span {
        /// Locations in the base column. Totals columns use directory ranks.
        case unchanged(Range<Int>)
        /// An index row whose current value must be read from the store.
        case materialized(UInt32)
    }

    let base: MappedBinaryBase
    let rows: [Span]
    let residentRows: [Span]
    let changedColumns: Set<BinaryColumn>
    let directories: [Span]
    let appendedRows: [UInt32]
    let appendedDirectories: [UInt32]

    var directoryCount: Int {
        directories.reduce(into: appendedDirectories.count) { count, span in
            switch span {
            case .unchanged(let ranks): count += ranks.count
            case .materialized: count += 1
            }
        }
    }

    func nameByteCount(materializedLength: (UInt32) -> UInt32) -> Int {
        base.withNameOffsets { _, offset in
            let appendedBytes = appendedRows.reduce(0) { $0 + Int(materializedLength($1)) }
            return residentRows.reduce(into: appendedBytes) { count, span in
                switch span {
                case .unchanged(let rows): count += Int(offset(rows.upperBound) - offset(rows.lowerBound))
                case .materialized(let id): count += Int(materializedLength(id))
                }
            }
        }
    }

    fileprivate func writeColumn(
        _ column: BinaryColumn, to output: BinaryOutput,
        decoded: (UnsafeRawBufferPointer) throws -> Void, materialize: (UInt32) throws -> Void
    ) throws {
        let stride = column.stride
        // The name bytes themselves may differ even at identical lengths.
        let hasOverrides = column == .names || changedColumns.contains(column)
        let spans = column.isTotals ? directories : (hasOverrides ? rows : residentRows)
        for span in spans {
            switch span {
            case .unchanged(let rows):
                let bytes = column == .names
                    ? base.withNameOffsets { _, offset in Int(offset(rows.lowerBound))..<Int(offset(rows.upperBound)) }
                    : (rows.lowerBound * stride)..<(rows.upperBound * stride)
                try base.writeSnapshotBytes(bytes, column: column, decoded: decoded, copyBlock: output.copyAlignedBlock)
            case .materialized(let id):
                try materialize(id)
            }
        }
    }
}

/// Streams live rows in their original order. One bitmap word and one
/// cumulative deletion count cover 64 input rows.
private struct SnapshotLiveRows: Sequence {
    private let deleted: [UInt64]
    private let removedBeforeWord: [Int]
    let count: Int

    init(store: IndexStore) {
        let rowCount = store.count
        var words = [UInt64](repeating: 0, count: (rowCount + 63) / 64)
        store.forEachDeletedSnapshotRow { row in
            words[row / 64] |= UInt64(1) << (row % 64)
        }
        let tail = rowCount % 64
        if tail != 0 { words[words.count - 1] |= UInt64.max << tail }
        var prefix = [Int]()
        prefix.reserveCapacity(words.count)
        var removed = 0
        for word in words {
            prefix.append(removed)
            removed += word.nonzeroBitCount
        }
        deleted = words
        removedBeforeWord = prefix
        count = words.count * 64 - removed
    }

    func compactID(_ row: Int) -> Int32 {
        let index = row / 64
        let bit = UInt64(1) << (row % 64)
        let word = deleted[index]
        guard word & bit == 0 else { return -1 }
        let removed = removedBeforeWord[index] + (word & (bit - 1)).nonzeroBitCount
        return Int32(row - removed)
    }

    struct Iterator: IteratorProtocol {
        fileprivate let deleted: [UInt64]
        fileprivate var word = 0
        fileprivate var live: UInt64

        mutating func next() -> Int? {
            while live == 0 {
                guard word + 1 < deleted.count else { return nil }
                word += 1
                live = ~deleted[word]
            }
            let row = word * 64 + live.trailingZeroBitCount
            live &= live - 1
            return row
        }
    }

    func makeIterator() -> Iterator {
        Iterator(deleted: deleted, live: deleted.first.map { ~$0 } ?? 0)
    }
}

@discardableResult
func writeBinary(_ snapshot: IndexSnapshot, to url: URL) throws -> MappedBinaryBase? {
    let store = snapshot.store
    if store.recordCount == store.count {
        return try writeBinary(snapshot, to: url, liveIDs: 0..<store.count, liveCount: store.count)
    } else {
        let rows = SnapshotLiveRows(store: store)
        guard rows.count == store.recordCount else {
            throw BinaryFormatError.invalid("Snapshot live row count does not match the index")
        }
        return try writeBinary(snapshot, to: url, liveIDs: rows, liveCount: rows.count, remap: rows)
    }
}

private func writeBinary<Rows: Sequence>(
    _ snapshot: IndexSnapshot, to url: URL, liveIDs: Rows, liveCount: Int, remap: SnapshotLiveRows? = nil
) throws -> MappedBinaryBase? where Rows.Element == Int {
    let store = snapshot.store
    guard liveCount > 0, store.rootID < store.count else {
        throw BinaryFormatError.invalid("Cannot save an empty index")
    }
    let columns = MappedBinaryBase.storedColumns
    let dense = remap == nil ? store.denseSnapshotLayout() : nil
    let mapped = store.mappedSnapshotRows()
    var nameByteCount = dense?.nameBytes ?? mapped?.nameByteCount(materializedLength: store.snapshotNameLength) ?? 0
    var directories: [UInt32] = []
    if mapped == nil && (dense == nil || dense?.packedTotals == false) {
        for oldID in liveIDs {
            if dense == nil { nameByteCount += Int(store.snapshotNameLength(UInt32(oldID))) }
            if store.value(.kinds, UInt32(oldID), as: UInt8.self) == ItemKind.directory.rawValue {
                directories.append(UInt32(oldID))
            }
        }
    }
    let directoryCount = dense?.directoryCount ?? mapped?.directoryCount ?? directories.count
    guard nameByteCount <= UInt32.max else {
        throw BinaryFormatError.invalid("Snapshot name arena exceeds UInt32 offsets")
    }
    let mappedRootID = remap?.compactID(Int(store.rootID)) ?? Int32(store.rootID)
    guard mappedRootID >= 0 else { throw BinaryFormatError.invalid("Snapshot root is not live") }

    let output = try BinaryOutput(url: url, previous: mapped?.base)
    var header = Data()
    header.append(contentsOf: MappedBinaryBase.magic)
    appendScalar(MappedBinaryBase.currentVersion, to: &header)
    appendScalar(UInt32(MappedBinaryBase.headerSize), to: &header)
    appendScalar(UInt64(liveCount), to: &header)
    appendScalar(UInt64(nameByteCount), to: &header)
    appendScalar(UInt32(mappedRootID), to: &header)
    let rootPath = Data(store.rootPath.utf8)
    let uuid = snapshot.fsEventsUUID.map { Data($0.utf8) } ?? Data()
    appendScalar(UInt32(rootPath.count), to: &header)
    appendScalar(store.lastEventID, to: &header)
    appendScalar(UInt32(uuid.count), to: &header)
    appendScalar(UInt32(columns.count), to: &header)
    appendScalar(UInt64(0), to: &header)
    appendScalar(Int64(snapshot.savedAt.timeIntervalSince1970), to: &header)
    appendScalar(UInt64(directoryCount), to: &header)
    appendScalar(Int64((store.lastCalibrationDate ?? snapshot.savedAt).timeIntervalSince1970), to: &header)
    let coverage = try JSONEncoder().encode(StoredCoverage(
        excludedPaths: store.coverage.excludedPaths, retryPaths: store.coverage.retryPaths, generation: snapshot.checkpointID ?? UUID()
    ))
    appendScalar(UInt32(coverage.count), to: &header)
    header.count = MappedBinaryBase.headerSize
    try output.writeMetadata(header)
    try output.writeMetadata(rootPath)
    try output.writeMetadata(uuid)
    try output.writeMetadata(coverage)
    let directoryOffset = header.count + rootPath.count + uuid.count + coverage.count
    try output.writeMetadata(Data(count: columns.count * 8))

    for kind in columns {
        try output.writeColumn(kind) { emit in
            if let dense, try store.withDenseSnapshotColumn(kind, layout: dense, emit) { return }

            func writeRows<Scalar: FixedWidthInteger>(_ value: (UInt32) -> Scalar) throws {
                if let mapped, kind != .parents || remap == nil {
                    try mapped.writeColumn(kind, to: output, decoded: emit) { id in
                        try withUnsafeBytes(of: value(id), emit)
                    }
                    let appended = kind.isTotals ? mapped.appendedDirectories : mapped.appendedRows
                    if !appended.isEmpty { try streamColumn(appended, to: emit, value: value) }
                } else if kind.isTotals {
                    try streamColumn(directories, to: emit, value: value)
                } else {
                    try streamColumn(liveIDs, to: emit) { value(UInt32($0)) }
                }
            }

            switch kind {
            case .names:
                func writeName(_ id: UInt32) throws {
                    try store.withNameBytes(id) { try emit(UnsafeRawBufferPointer($0)) }
                }
                if let mapped {
                    try mapped.writeColumn(kind, to: output, decoded: emit, materialize: writeName)
                    try mapped.appendedRows.forEach(writeName)
                } else {
                    for oldID in liveIDs { try writeName(UInt32(oldID)) }
                }
            case .nameLengths:
                try writeRows(store.snapshotNameLength)
            case .parents:
                try store.withSnapshotParentIDs { parentAt in
                    try writeRows { id -> Int32 in
                        let parent = parentAt(Int(id))
                        guard parent >= 0 else { return -1 }
                        return remap?.compactID(Int(parent)) ?? parent
                    }
                }
            case .deviceIDs:
                try writeRows { store.value(kind, $0, as: Int32.self) }
            case .kinds:
                try writeRows { store.value(kind, $0, as: UInt8.self) }
            case .linkCounts, .cloneReferenceCounts, .flags:
                try writeRows(store.snapshotColumnValues(kind, as: UInt32.self))
            case .fileIDs, .physicalDeviceIDs, .logicalSizes, .allocatedSizes, .extendedFlags, .dataAllocatedSizes, .cloneIDs:
                try writeRows(store.snapshotColumnValues(kind, as: UInt64.self))
            case .modificationSeconds, .modificationNanoseconds:
                try writeRows(store.snapshotColumnValues(kind, as: Int64.self))
            case .logicalTotals, .allocatedTotals, .fileCounts, .directoryCounts, .uniqueAllocatedTotals, .freeableTotals:
                try writeRows(store.snapshotColumnValues(kind, as: Int64.self))
            case .nameOffsets, .deleted, .totalIndices:
                preconditionFailure("Derived snapshot columns are rebuilt at load")
            }
        }
    }
    try output.finish(header: header, directoryOffset: directoryOffset)
    return mapped?.base
}

private func streamColumn<Rows: Sequence, Scalar: FixedWidthInteger>(
    _ rows: Rows, to emit: (UnsafeRawBufferPointer) throws -> Void, value: (Rows.Element) -> Scalar
) throws {
    try withUnsafeTemporaryAllocation(of: Scalar.self, capacity: SnapshotBlock.byteLimit / MemoryLayout<Scalar>.stride) { buffer in
        buffer.initialize(repeating: 0)
        defer { buffer.deinitialize() }
        var count = 0
        for row in rows {
            buffer[count] = value(row)
            count += 1
            if count == buffer.count {
                try emit(UnsafeRawBufferPointer(buffer))
                count = 0
            }
        }
        if count > 0 {
            try emit(UnsafeRawBufferPointer(rebasing: UnsafeRawBufferPointer(buffer).prefix(count * MemoryLayout<Scalar>.stride)))
        }
    }
}

private func appendScalar<T>(_ value: T, to data: inout Data) {
    withUnsafeBytes(of: value) { bytes in
        data.append(contentsOf: bytes)
    }
}
