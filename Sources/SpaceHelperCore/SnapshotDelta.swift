import CryptoKit
import Darwin
import Foundation

/// A bounded cumulative checkpoint relative to one immutable .shidx file.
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
    private static let magic = Data("SHDELTA1".utf8)
    private static let maximumBytes = 8 * 1024 * 1024

    static func read(beside baseURL: URL) throws -> SnapshotDelta? {
        let url = SnapshotStore.deltaURL(for: baseURL)
        let fd = open(url.path, O_RDONLY | O_CLOEXEC | O_NOFOLLOW | O_NONBLOCK)
        guard fd >= 0 else {
            if errno == ENOENT { return nil }
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
        let file = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        var info = stat()
        guard fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFREG,
              info.st_size >= magic.count + 32, info.st_size <= maximumBytes,
              let bytes = try file.read(upToCount: Int(info.st_size)), bytes.count == info.st_size,
              bytes.starts(with: magic) else { throw Failure.invalidEnvelope }
        let payload = bytes.dropFirst(magic.count + 32)
        guard SHA256.hash(data: payload).elementsEqual(bytes.dropFirst(magic.count).prefix(32)) else {
            throw Failure.checksumMismatch
        }
        return try JSONDecoder().decode(Self.self, from: payload)
    }

    /// Returns false when a full checkpoint is smaller or the base has changed.
    func write(beside baseURL: URL) throws -> Bool {
        let payload = try JSONEncoder().encode(self)
        let size = payload.count + Self.magic.count + 32
        guard size <= Self.maximumBytes else { return false }
        let url = SnapshotStore.deltaURL(for: baseURL)
        let temporary = url.deletingLastPathComponent().appendingPathComponent(".\(url.lastPathComponent).\(UUID().uuidString).tmp")
        let fd = open(temporary.path, O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC, 0o600)
        guard fd >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        defer { unlink(temporary.path) }
        let file = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        try file.write(contentsOf: Self.magic)
        try file.write(contentsOf: Data(SHA256.hash(data: payload)))
        try file.write(contentsOf: payload)
        try file.synchronize()
        try file.close()
        return try withCheckpointDirectoryLock(baseURL) {
            guard let current = FileHandle(forReadingAtPath: baseURL.path) else { return false }
            defer { try? current.close() }
            guard try current.read(upToCount: baseHeader.count) == baseHeader,
                  UInt64(size) <= (try current.seekToEnd()) / 4 else { return false }
            guard rename(temporary.path, url.path) == 0 else {
                throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
            }
            return true
        }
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
