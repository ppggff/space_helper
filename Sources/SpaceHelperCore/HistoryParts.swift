import Foundation

extension CodingUserInfoKey {
    static let activityParts = CodingUserInfoKey(rawValue: "SpaceHelper.ActivityParts.v2")!
}

/// One encoder/decoder owns a context, confined to the change history queue.
/// A manifest only references immutable content-addressed files. Publish the
/// manifest last so an interrupted checkpoint never replaces part of a bucket.
final class HistoryParts {
    let directory: URL
    private(set) var used = Set<String>()
    private var loaded: [String: ActivitySegment] = [:]
    private var checked = false
    private var wroteParts = false

    let space: CheckpointSpace

    private let temporaryDirectory: URL?

    init(_ history: URL, space: CheckpointSpace = .system, temporaryDirectory: URL? = nil) {
        self.space = space
        self.temporaryDirectory = temporaryDirectory
        directory = history.appendingPathExtension("segments")
    }

    private func check(create: Bool) throws {
        if checked { return }
        var st = stat()
        if lstat(directory.path, &st) != 0 {
            guard errno == ENOENT, create else { throw HistoryFormatError.unsafeDirectory }
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false,
                                                    attributes: [.posixPermissions: 0o700])
            guard lstat(directory.path, &st) == 0 else { throw HistoryFormatError.unsafeDirectory }
        }
        guard st.st_mode & S_IFMT == S_IFDIR else { throw HistoryFormatError.unsafeDirectory }
        checked = true
    }

    private static func valid(_ id: String) -> Bool {
        id.utf8.count == 64 && id.utf8.allSatisfy { (48...57).contains($0) || (97...102).contains($0) }
    }

    private static let prefix = "space-v2-"
    static func isOwnedSegment(_ name: String) -> Bool {
        name.hasPrefix(prefix) && name.hasSuffix(".shb")
            && valid(String(name.dropFirst(prefix.count).dropLast(4)))
    }

    private func file(_ id: String) -> URL { directory.appendingPathComponent(Self.prefix + id + ".shb") }

    func discardTail(_ ids: Set<String>) {
        guard !ids.isEmpty, (try? check(create: false)) != nil else { return }
        for id in ids where Self.valid(id) { _ = unlink(file(id).path) }
    }

    // A private, unlinked clone keeps an immutable generation even when
    // the live segment is rewritten, truncated or removed. The mapping is
    // clean file memory, so the kernel can evict pages and fault them back.
    private func mappedCopy(of file: URL, size: Int) -> Data? {
        guard size >= 64 * 1024, let tmp = temporaryDirectory else { return nil }
        let source = open(file.path, O_RDONLY | O_CLOEXEC | O_NONBLOCK | O_NOFOLLOW)
        guard source >= 0 else { return nil }
        defer { close(source) }
        var st = stat(), fs = statfs()
        guard fstat(source, &st) == 0, st.st_mode & S_IFMT == S_IFREG, st.st_size == size,
              st.st_uid == geteuid(),
              st.st_flags & UInt32(UF_IMMUTABLE | SF_IMMUTABLE | UF_APPEND | SF_APPEND) == 0,
              fstatfs(source, &fs) == 0, fs.f_flags & UInt32(MNT_LOCAL) != 0 else { return nil }

        let dir = open(tmp.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard dir >= 0 else { return nil }
        defer { close(dir) }
        var folder = stat()
        guard fstat(dir, &folder) == 0, folder.st_dev == st.st_dev,
              folder.st_uid == geteuid(), folder.st_mode & 0o077 == 0 else { return nil }
        let name = ".space-history-" + UUID().uuidString
        guard fclonefileat(source, dir, name, UInt32(CLONE_NOOWNERCOPY)) == 0 else { return nil }
        let fd = openat(dir, name, O_RDONLY | O_CLOEXEC | O_NONBLOCK | O_NOFOLLOW)
        var removed: Int32
        repeat { removed = unlinkat(dir, name, 0) } while removed != 0 && errno == EINTR
        guard fd >= 0 else { return nil }
        defer { close(fd) }
        var copy = stat()
        guard removed == 0, fstat(fd, &copy) == 0, copy.st_mode & S_IFMT == S_IFREG,
              copy.st_nlink == 0, copy.st_size == size,
              let address = mmap(nil, size, PROT_READ, MAP_PRIVATE, fd, 0),
              address != MAP_FAILED else { return nil }
        return Data(bytesNoCopy: address, count: size, deallocator: .unmap)
    }

    // Only full periodic checkpoints can seal new hours. Skip active
    // minutes and the current hour, which are rewritten frequently.
    func releaseClosedBytes(in archive: ActivityArchive) {
        guard temporaryDirectory != nil else { return }
        func release(_ bucket: ActivityBucket) {
            guard let segment = bucket.cold ?? bucket.version.segment,
                  used.contains(segment.id), !segment.isFileBacked,
                  let data = mappedCopy(of: file(segment.id), size: segment.byteCount) else { return }
            segment.adoptMapping(data)
        }
        for (hour, bucket) in archive.hours where hour < archive.hour { release(bucket) }
        if let boundaries = archive.boundaries {
            for minutes in boundaries.closed.values { minutes.values.forEach(release) }
        }
    }

    func load(_ id: String) throws -> ActivitySegment {
        guard Self.valid(id) else { throw HistoryFormatError.invalidManifest }
        if let result = loaded[id] { return result }
        try check(create: false)
        let path = file(id)
        var st = stat()
        if lstat(path.path, &st) != 0 {
            if errno == EACCES || errno == EPERM {
                throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EACCES)
            }
            throw HistoryFormatError.invalidSegment
        }
        guard st.st_mode & S_IFMT == S_IFREG,
              st.st_size > 8, st.st_size <= 536_870_912 else { throw HistoryFormatError.invalidSegment }
        let mapping = mappedCopy(of: path, size: Int(st.st_size))
        let contents = try mapping ?? Data(contentsOf: path, options: .uncached)
        let segment = try ActivitySegment(validating: contents, expected: id, fileBacked: mapping != nil)
        loaded[id] = segment
        return segment
    }

    func save(_ segment: ActivitySegment) throws -> String {
        try check(create: true)
        let id = segment.id
        guard used.insert(id).inserted else { return id }
        let path = file(id)
        var st = stat()
        if lstat(path.path, &st) == 0 {
            guard st.st_mode & S_IFMT == S_IFREG else { throw HistoryFormatError.unsafeDirectory }
            if st.st_size == segment.byteCount, try Data(contentsOf: path) == segment.bytes { return id }
        }
        try space.check(path, bytes: Int64(segment.byteCount))
        try segment.bytes.write(to: path, options: .atomic)
        try Self.synchronizeFile(path)
        wroteParts = true
        return id
    }

    func synchronizeParts() throws {
        if wroteParts { try Self.synchronizeDirectory(directory) }
    }

    static func synchronizeFile(_ url: URL) throws {
        let file = try FileHandle(forWritingTo: url)
        defer { try? file.close() }
        try file.synchronize()
    }

    static func synchronizeDirectory(_ url: URL) throws {
        let fd = open(url.path, O_RDONLY | O_DIRECTORY | O_CLOEXEC | O_NOFOLLOW)
        guard fd >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        defer { close(fd) }
        guard fsync(fd) == 0 || errno == EINVAL || errno == ENOTSUP else {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
    }

    // Never recurse or follow a directory link. Leave foreign entries alone.
    func discardObsolete(keeping ids: Set<String>) {
        guard (try? check(create: false)) != nil,
              let files = try? FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil) else { return }
        for url in files where url.pathExtension == "shb" {
            let name = url.deletingPathExtension().lastPathComponent
            guard name.hasPrefix(Self.prefix) else { continue }
            let id = String(name.dropFirst(Self.prefix.count))
            guard Self.valid(id), !ids.contains(id) else { continue }
            _ = unlink(url.path)
        }
        if ids.isEmpty { _ = rmdir(directory.path) }
    }
}
