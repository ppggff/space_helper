import CryptoKit
import Darwin
import Foundation
import os

/// The changes since the previous checkpoint on one immutable .shidx file,
/// with the complete state they lead to.
struct SnapshotDelta: Codable {
    enum Failure: Error {
        case invalidEnvelope, checksumMismatch, invalidCoverage, mutationLimit, recordCountMismatch
        case mutation(Int, String)
    }

    let baseHeader: Data
    let mutations: [IndexStore.SaveChanges.Mutation]
    let eventID: UInt64
    let calibrationDate: Date?
    let savedAt: Date
    let coverage: SnapshotCoverage
    let recordCount: Int
    var checkpointID: UUID? = UUID()

    static let minimumBaseBytes = 1024 * 1024
}

/// Checkpoints appended to the file beside a base. Every frame is a usable
/// checkpoint, so an append cut short by a crash falls back to the one before.
struct SnapshotDeltaLog {
    /// Where the next frame goes, and the file it has to go into.
    struct Position {
        fileprivate let device: dev_t
        fileprivate let inode: ino_t
        fileprivate let fileSize: off_t
        fileprivate let end: off_t
        fileprivate let digest: Data
    }

    /// Decoded changes take many times the space of a frame, so only the last
    /// one stays in memory.
    let last: SnapshotDelta
    private let earlier: [Data]
    /// nil for the cumulative format, which the next checkpoint replaces.
    let position: Position?
    let discardedBytes: Int

    var baseHeader: Data { last.baseHeader }
    var frameCount: Int { earlier.count + 1 }

    /// `queue` admits reads of the index while a frame is decoded.
    func forEachFrame(on queue: IndexQueue? = nil, _ body: (SnapshotDelta) throws -> Void) throws {
        for payload in earlier {
            try autoreleasepool {
                let decode = { try Self.decode(payload) }
                try body(queue.map { try $0.readable(decode) } ?? decode())
            }
        }
        try body(last)
    }

    private static func decode(_ payload: Data) throws -> SnapshotDelta {
        try autoreleasepool {
            try JSONDecoder().decode(SnapshotDelta.self, from: (payload as NSData).decompressed(using: .lzfse) as Data)
        }
    }

    static let cumulativeMutationLimit = 16_384
    private static let cumulativeMagic = Data("SHDELTA1".utf8)
    private static let magic = Data("SHDELTA2".utf8)
    private static let maximumBytes = 64 * 1024 * 1024
    private static let digestBytes = 32
    private static let frameHeaderBytes = 4 + digestBytes

    static func read(beside baseURL: URL) throws -> SnapshotDeltaLog? {
        let url = SnapshotStore.deltaURL(for: baseURL)
        let fd = open(url.path, O_RDONLY | O_CLOEXEC | O_NOFOLLOW | O_NONBLOCK)
        guard fd >= 0 else {
            if errno == ENOENT { return nil }
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
        let file = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        var info = stat()
        guard fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFREG,
              info.st_size >= magic.count + digestBytes, info.st_size <= maximumBytes,
              let bytes = try file.read(upToCount: Int(info.st_size)), bytes.count == info.st_size
        else { throw SnapshotDelta.Failure.invalidEnvelope }
        if bytes.starts(with: cumulativeMagic) {
            let payload = bytes.dropFirst(cumulativeMagic.count + digestBytes)
            guard SHA256.hash(data: payload).elementsEqual(bytes.dropFirst(cumulativeMagic.count).prefix(digestBytes)) else {
                throw SnapshotDelta.Failure.checksumMismatch
            }
            let delta = try JSONDecoder().decode(SnapshotDelta.self, from: payload)
            guard delta.mutations.count <= cumulativeMutationLimit else { throw SnapshotDelta.Failure.mutationLimit }
            return SnapshotDeltaLog(last: delta, earlier: [], position: nil, discardedBytes: 0)
        }
        guard bytes.starts(with: magic) else { throw SnapshotDelta.Failure.invalidEnvelope }
        var frames: [Data] = []
        var end = magic.count
        var digest = magic
        while end < bytes.count {
            let failure: SnapshotDelta.Failure
            if bytes.count - end > frameHeaderBytes,
               case let length = bytes[end..<end + 4].enumerated().reduce(0, { $0 | Int($1.element) << ($1.offset * 8) }),
               length > 0, length <= bytes.count - end - frameHeaderBytes {
                let start = end + frameHeaderBytes
                let payload = bytes[start..<start + length]
                let expected = checksum(payload, after: digest)
                if expected == bytes[end + 4..<start] {
                    frames.append(payload)
                    digest = expected
                    end = start + length
                    continue
                }
                failure = .checksumMismatch
            } else {
                failure = .invalidEnvelope
            }
            // Only the first frame is published atomically with its file.
            guard !frames.isEmpty else { throw failure }
            break
        }
        guard let last = frames.popLast() else { throw SnapshotDelta.Failure.invalidEnvelope }
        return SnapshotDeltaLog(last: try decode(last), earlier: frames, position: Position(
            device: info.st_dev, inode: info.st_ino, fileSize: info.st_size, end: off_t(end), digest: digest
        ), discardedBytes: bytes.count - end)
    }

    /// Returns nil when a full checkpoint is due or either file has been replaced.
    static func append(_ delta: SnapshotDelta, at position: Position?, beside baseURL: URL, space: CheckpointSpace = .system) throws -> Position? {
        let payload = try (JSONEncoder().encode(delta) as NSData).compressed(using: .lzfse) as Data
        let digest = checksum(payload, after: position?.digest ?? magic)
        var frame = Data((0..<4).map { UInt8(truncatingIfNeeded: payload.count >> ($0 * 8)) })
        frame.append(digest)
        frame.append(payload)
        if position == nil { frame.insert(contentsOf: magic, at: 0) }
        let end = Int(position?.end ?? 0) + frame.count
        guard end <= maximumBytes else { return nil }

        func fits() throws -> Bool {
            guard let base = FileHandle(forReadingAtPath: baseURL.path) else { return false }
            defer { try? base.close() }
            return try base.read(upToCount: delta.baseHeader.count) == delta.baseHeader
                && UInt64(end) <= base.seekToEnd() / 4
        }
        func failure() -> POSIXError { POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        func info(_ fd: Int32) throws -> stat {
            var info = stat()
            guard fstat(fd, &info) == 0 else { throw failure() }
            return info
        }

        let url = SnapshotStore.deltaURL(for: baseURL)
        try space.check(url, bytes: Int64(frame.count))
        guard let position else {
            let temporary = url.deletingLastPathComponent().appendingPathComponent(".\(url.lastPathComponent).\(UUID().uuidString).tmp")
            let fd = open(temporary.path, O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC | O_EXLOCK | O_NONBLOCK, 0o600)
            guard fd >= 0 else { throw failure() }
            defer { unlink(temporary.path) }
            let file = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
            try file.write(contentsOf: frame)
            try file.synchronize()
            let written = try info(fd)
            return try withCheckpointDirectoryLock(baseURL) {
                guard try fits() else { return nil }
                guard rename(temporary.path, url.path) == 0 else { throw failure() }
                return Position(device: written.st_dev, inode: written.st_ino,
                                fileSize: off_t(end), end: off_t(end), digest: digest)
            }
        }
        return try withCheckpointDirectoryLock(baseURL) {
            guard try fits() else { return nil }
            let fd = open(url.path, O_WRONLY | O_CLOEXEC | O_NOFOLLOW | O_NONBLOCK)
            guard fd >= 0 else {
                if errno == ENOENT { return nil }
                throw failure()
            }
            let file = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
            let current = try info(fd)
            guard current.st_dev == position.device, current.st_ino == position.inode,
                  // A failed append may already have cut the file back to `end`.
                  current.st_size == position.fileSize || current.st_size == position.end else { return nil }
            do {
                // Drop what an interrupted append left behind the last valid frame.
                try file.truncate(atOffset: UInt64(position.end))
                try file.write(contentsOf: frame)
                try file.synchronize()
            } catch {
                try? file.truncate(atOffset: UInt64(position.end))
                throw error
            }
            return Position(device: position.device, inode: position.inode,
                            fileSize: off_t(end), end: off_t(end), digest: digest)
        }
    }

    // Chaining keeps a stale frame from being accepted behind a different prefix.
    private static func checksum(_ payload: Data, after previous: Data) -> Data {
        var hash = SHA256()
        hash.update(data: previous)
        hash.update(data: payload)
        return Data(hash.finalize())
    }
}

/// A checkpoint frozen on the index queue and written by one worker. The
/// journal reads the outcome before it freezes the next one.
final class PendingDelta: @unchecked Sendable {
    let delta: SnapshotDelta
    private let position: SnapshotDeltaLog.Position?
    private let result = OSAllocatedUnfairLock<SnapshotDeltaLog.Position?>(initialState: nil)

    init(_ delta: SnapshotDelta, after position: SnapshotDeltaLog.Position? = nil) {
        self.delta = delta
        self.position = position
    }

    /// Set once the checkpoint is durable.
    var written: SnapshotDeltaLog.Position? { result.withLock { $0 } }

    /// What this checkpoint added to the log.
    var byteCount: Int { written.map { Int($0.end - (position?.end ?? 0)) } ?? 0 }

    /// Returns false when a full checkpoint has to replace it.
    func write(beside baseURL: URL, space: CheckpointSpace = .system) throws -> Bool {
        guard let next = try SnapshotDeltaLog.append(delta, at: position, beside: baseURL, space: space) else { return false }
        result.withLock { $0 = next }
        return true
    }
}

// Serialize just the publication of a checkpoint pair, including directory sync.
// Readers keep their validated immutable mapping across a concurrent replacement.
func withCheckpointDirectoryLock<T>(_ url: URL, _ publish: () throws -> T) throws -> T {
    let fd = open(url.deletingLastPathComponent().path, O_RDONLY | O_DIRECTORY | O_CLOEXEC)
    guard fd >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
    defer { close(fd) }
    while flock(fd, LOCK_EX) != 0 {
        if errno != EINTR { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
    }
    let result = try publish()
    guard fsync(fd) == 0 || errno == EINVAL || errno == ENOTSUP else {
        throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
    }
    return result
}
