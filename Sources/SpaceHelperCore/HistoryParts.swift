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

    init(_ history: URL) {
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
    private func file(_ id: String) -> URL { directory.appendingPathComponent(Self.prefix + id + ".shb") }

    func discardTail(_ ids: Set<String>) {
        guard !ids.isEmpty, (try? check(create: false)) != nil else { return }
        for id in ids where Self.valid(id) { _ = unlink(file(id).path) }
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
        let segment = try ActivitySegment(validating: Data(contentsOf: path, options: .uncached), expected: id)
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
            if st.st_size == segment.bytes.count, try Data(contentsOf: path) == segment.bytes { return id }
        }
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
