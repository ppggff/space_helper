import Darwin
import Foundation

final class ApplicationDataLock {
    private let descriptor: Int32

    private init(descriptor: Int32) {
        self.descriptor = descriptor
    }

    static func acquire(in directory: URL, name: String = "instance.lock") throws -> ApplicationDataLock? {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        // Keep the file after exit so every launcher locks the same inode.
        let path = directory.appendingPathComponent(name).path
        let mode = mode_t(S_IRUSR | S_IWUSR)
        let descriptor = open(path, O_CREAT | O_RDWR | O_CLOEXEC | O_NOFOLLOW, mode)
        guard descriptor >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }

        while flock(descriptor, LOCK_EX | LOCK_NB) != 0 {
            let failure = errno
            if failure == EINTR { continue }
            close(descriptor)
            if failure == EWOULDBLOCK { return nil }
            throw POSIXError(POSIXErrorCode(rawValue: failure) ?? .EIO)
        }
        return ApplicationDataLock(descriptor: descriptor)
    }

    deinit { close(descriptor) }
}
