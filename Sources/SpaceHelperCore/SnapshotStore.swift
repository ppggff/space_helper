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

/// A complete index and the checkpoints written after it, not replayed yet.
package struct OpenedSnapshot {
    package let store: IndexStore
    fileprivate let base: MappedBinaryBase
    /// nil without a log that belongs to this base.
    fileprivate let log: Result<SnapshotDeltaLog?, Error>

    package var fsEventsUUID: String? { base.fsEventsUUID }
    package var excludedPaths: Set<String> {
        ((try? log.get())?.last.coverage ?? store.coverage).excludedPaths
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
    let space: CheckpointSpace
    public init() { space = .system }
    init(space: CheckpointSpace) { self.space = space }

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

    /// The same disk can be mounted under another device number or at another
    /// path later. Writes the index again with the current ones, as its records
    /// would otherwise differ from everything that is read from the disk. The
    /// file is replaced when it is complete. Returns nil if both are the same.
    package func relocating(_ opened: OpenedSnapshot, to root: String, at url: URL,
                            diagnostics: DiagnosticsRecorder? = nil) throws -> OpenedSnapshot? {
        let previous = opened.store.rootPath
        guard let saved = opened.store.record(at: previous), let current = try DirectoryScanner().metadata(at: root) else { return nil }
        let devices = saved.identity.deviceID == current.identity.deviceID ? nil : DeviceRenumbering(
            saved: saved.identity.deviceID, current: current.identity.deviceID,
            savedPhysical: saved.physicalDeviceID, currentPhysical: current.physicalDeviceID)
        guard devices != nil || previous != root else { return nil }
        let started = ProcessInfo.processInfo.systemUptime
        _ = try write(restore(opened, diagnostics: diagnostics), to: url, changes: SnapshotRelocation(
            devices: devices, move: PathMove(from: previous, to: root)))
        diagnostics?.recordStage("snapshot_relocate", since: started)
        return try open(url, expectedRoot: root, diagnostics: diagnostics)
    }

    /// Reads an index that was saved under another path. The file stays as it is.
    package func load(from url: URL, movedTo root: String, diagnostics: DiagnosticsRecorder? = nil) throws -> IndexSnapshot {
        let opened = try open(url, diagnostics: diagnostics)
        let previous = opened.store.rootPath
        let saved = restore(opened, diagnostics: diagnostics)
        guard previous != root else { return saved }
        let temporary = url.deletingLastPathComponent().appendingPathComponent(".\(url.lastPathComponent).\(UUID().uuidString).tmp")
        try space.checkReplacement(url)
        // The index stays mapped without the name.
        defer { _ = unlink(temporary.path) }
        try writeBinary(saved, to: temporary, changes: SnapshotRelocation(devices: nil, move: PathMove(from: previous, to: root)))
        let moved = try load(from: temporary, expectedRoot: root)
        return IndexSnapshot(store: moved.store, savedAt: saved.savedAt, fsEventsUUID: saved.fsEventsUUID,
                             checkpointID: saved.checkpointID, baseCheckpointID: saved.baseCheckpointID)
    }

    func write(_ snapshot: IndexSnapshot, to url: URL, background: Bool = false,
               changes: SnapshotRelocation? = nil) throws -> SnapshotWriteResult {
        let directory = url.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try space.checkReplacement(url)
        let temporary = directory.appendingPathComponent(".\(url.lastPathComponent).\(UUID().uuidString).tmp")
        do {
            let writeStarted = Date()
            let previous = try writeBinary(snapshot, to: temporary, changes: changes)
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
            _ = unlink(temporary.path)
            throw error
        }
    }

    public static func deltaURL(for url: URL) -> URL { url.appendingPathExtension("delta") }

    public func load(from url: URL, expectedRoot: String? = nil, diagnostics: DiagnosticsRecorder? = nil) throws -> IndexSnapshot {
        let opened = try open(url, expectedRoot: expectedRoot, diagnostics: diagnostics)
        return restore(opened, diagnostics: diagnostics)
    }

    /// Reads the last complete index. Replaying the later checkpoints can take
    /// much longer, so the index can be shown before `restore`.
    package func open(_ url: URL, expectedRoot: String? = nil, diagnostics: DiagnosticsRecorder? = nil) throws -> OpenedSnapshot {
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
        let log = Result { try SnapshotDeltaLog.read(beside: url) }.map { $0?.baseHeader == base.header ? $0 : nil }
        return OpenedSnapshot(store: store, base: base, log: log)
    }

    /// Reads of an index that is already shown are admitted through `queue`.
    func restore(_ opened: OpenedSnapshot, diagnostics: DiagnosticsRecorder? = nil, on queue: IndexQueue? = nil) -> IndexSnapshot {
        let store = opened.store, base = opened.base
        let started = ProcessInfo.processInfo.systemUptime
        defer { diagnostics?.recordStage("snapshot_delta_restore", since: started) }
        do {
            if let log = try opened.log.get() {
                try store.restore(log, on: queue)
                if log.discardedBytes > 0, let diagnostics {
                    var event = DiagnosticsEvent(category: "snapshot_delta_tail_discarded")
                    event.eventID = log.last.eventID
                    event.details = ["bytes": String(log.discardedBytes), "frames": String(log.frameCount)]
                    diagnostics.record(event, preserve: true)
                }
                return IndexSnapshot(store: store, savedAt: log.last.savedAt, fsEventsUUID: base.fsEventsUUID,
                                     checkpointID: log.last.checkpointID, baseCheckpointID: base.checkpointID)
            }
        } catch {
            if let diagnostics {
                var event = Self.restoreFailure(error, stage: "delta")
                event.eventID = base.lastEventID
                event.records = base.recordCount
                event.details["fallback"] = "baseAndRescan"
                if let log = try? opened.log.get() {
                    event.details["deltaEventID"] = String(log.last.eventID)
                    var mutations = 0
                    try? log.forEachFrame { mutations += $0.mutations.count }
                    event.details["mutationCount"] = String(mutations)
                    event.details["expectedRecords"] = String(log.last.recordCount)
                    event.details["replayedRecords"] = String(store.recordCount)
                }
                diagnostics.record(event)
            }
            store.discardInvalidDelta(returningTo: base)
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

struct DeviceRenumbering {
    let saved: Int32
    let current: Int32
    let savedPhysical: UInt64
    let currentPhysical: UInt64
}

struct SnapshotRelocation {
    let devices: DeviceRenumbering?
    let move: PathMove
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
        descriptor = open(url.path, O_RDWR | O_CREAT | O_EXCL | O_CLOEXEC | O_EXLOCK | O_NONBLOCK, 0o600)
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

    private var nextSpaceCheck = 8 * 1024 * 1024

    private func writeToDescriptor(_ bytes: UnsafeRawBufferPointer) throws {
        // The first snapshot can be much larger than expected. Stop a
        // growing staging file before it consumes the remaining headroom.
        if offset >= nextSpaceCheck {
            var fs = statfs()
            if fstatfs(descriptor, &fs) == 0, fs.f_bsize > 0,
               fs.f_bavail <= UInt64(CheckpointSpace.reserve) / UInt64(fs.f_bsize) {
                throw POSIXError(.ENOSPC)
            }
            nextSpaceCheck = offset + 8 * 1024 * 1024
        }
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
func writeBinary(_ snapshot: IndexSnapshot, to url: URL, changes: SnapshotRelocation? = nil) throws -> MappedBinaryBase? {
    let store = snapshot.store
    if store.recordCount == store.count {
        return try writeBinary(snapshot, to: url, liveIDs: 0..<store.count, liveCount: store.count, changes: changes)
    } else {
        let rows = SnapshotLiveRows(store: store)
        guard rows.count == store.recordCount else {
            throw BinaryFormatError.invalid("Snapshot live row count does not match the index")
        }
        return try writeBinary(snapshot, to: url, liveIDs: rows, liveCount: rows.count, remap: rows, changes: changes)
    }
}

private func writeBinary<Rows: Sequence>(
    _ snapshot: IndexSnapshot, to url: URL, liveIDs: Rows, liveCount: Int, remap: SnapshotLiveRows? = nil,
    changes: SnapshotRelocation?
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
    let devices = changes?.devices, move = changes?.move
    let rootPath = Data((move?(store.rootPath) ?? store.rootPath).utf8)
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
        excludedPaths: move?.paths(store.coverage.excludedPaths) ?? store.coverage.excludedPaths,
        retryPaths: move?.keys(store.coverage.retryPaths) ?? store.coverage.retryPaths, generation: snapshot.checkpointID ?? UUID()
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
            if let devices, kind == .deviceIDs {
                return try streamColumn(liveIDs, to: emit) { row -> Int32 in
                    let device = store.value(.deviceIDs, UInt32(row), as: Int32.self)
                    return device == devices.saved ? devices.current : device
                }
            }
            if let devices, kind == .physicalDeviceIDs {
                return try streamColumn(liveIDs, to: emit) { row -> UInt64 in
                    let device = store.value(.physicalDeviceIDs, UInt32(row), as: UInt64.self)
                    return device == devices.savedPhysical ? devices.currentPhysical : device
                }
            }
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
