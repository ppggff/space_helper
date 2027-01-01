import Foundation
import SpaceHelperCore

extension MonitoringFiles {
    private func checkDirectories() throws {
        for directory in [snapshot.deletingLastPathComponent(), delivery.deletingLastPathComponent()] {
            var info = stat()
            if lstat(directory.path, &info) != 0 {
                if errno == ENOENT { continue }
                throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
            }
            guard info.st_mode & S_IFMT == S_IFDIR else { throw POSIXError(.ENOTDIR) }
        }
    }

    /// The size of this dataset alone. The volume-capacity history and
    /// diagnostics do not belong to its last file-monitoring reference.
    package func storedBytes() throws -> Int64 {
        try checkDirectories()
        let inventory = try ChangeHistoryStore.Inventory(history)
        let files = Set(removalFiles + inventory.files)
        var bytes: Int64 = 0
        for file in files {
            try Task.checkCancellation()
            var info = stat()
            guard lstat(file.path, &info) == 0 else {
                if errno == ENOENT { continue }
                throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
            }
            if info.st_mode & S_IFMT == S_IFREG { bytes += info.st_size }
        }
        return bytes
    }

    /// Called after the last writer has drained. Do not acknowledge the
    /// request until all owned segments and recovery generations are gone.
    package func removeStoredData() throws {
        try checkDirectories()
        try ChangeHistoryStore.removeOwnedHistory(at: history)
        for file in removalFiles where file != history && file != ChangeHistoryStore.recentURL(for: history) {
            if unlink(file.path) != 0, errno != ENOENT { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        }
    }

    /// Only regular single-link files matching a checkpoint writer's
    /// complete staging name. Never touch anonymous Foundation temp files,
    /// the checkpoint itself, or live files held by a writer.
    @discardableResult
    package static func reapStaging(in directory: URL, datasets: Set<UUID>, before cutoff: Date) -> Int {
        guard !datasets.isEmpty else { return 0 }
        let fd = open(directory.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard fd >= 0 else { return 0 }
        defer { close(fd) }
        guard let names = try? FileManager.default.contentsOfDirectory(atPath: directory.path) else { return 0 }
        var removed = 0
        for name in names where name.first == "." && name.hasSuffix(".tmp") {
            let fields = name.split(separator: ".", omittingEmptySubsequences: false)
            guard fields.count == 5 || (fields.count == 6 && fields[3] == "delta"),
                  fields[2] == "shidx", let id = UUID(uuidString: String(fields[1])), datasets.contains(id),
                  UUID(uuidString: String(fields[fields.count - 2])) != nil else { continue }
            var info = stat()
            guard fstatat(fd, name, &info, AT_SYMLINK_NOFOLLOW) == 0, info.st_mode & S_IFMT == S_IFREG,
                  info.st_nlink == 1, info.st_uid == geteuid(),
                  Double(info.st_mtimespec.tv_sec) < cutoff.timeIntervalSince1970 else { continue }
            let staging = openat(fd, name, O_RDONLY | O_NOFOLLOW | O_CLOEXEC | O_NONBLOCK | O_EXLOCK)
            guard staging >= 0 else { continue }
            defer { close(staging) }
            var locked = stat()
            guard fstat(staging, &locked) == 0, locked.st_ino == info.st_ino, locked.st_dev == info.st_dev,
                  locked.st_nlink == 1, locked.st_mtimespec.tv_sec == info.st_mtimespec.tv_sec else { continue }
            if unlinkat(fd, name, 0) == 0 { removed += 1 }
        }
        return removed
    }
}
