import CSpaceHelper
import Darwin
import Foundation

/// The disk and the directory that an index was read from.
///
/// The device and file IDs do not identify a disk: another one mounted at the
/// same path can receive both. Only the volume UUID tells them apart.
package struct RootIdentity: Equatable, Sendable {
    package let volumeUUID: UUID?
    let directory: FileIdentity

    /// Returns nil when the path cannot be read or is no directory.
    package static func read(_ path: String) -> RootIdentity? {
        var info = stat()
        guard lstat(path, &info) == 0, info.st_mode & S_IFMT == S_IFDIR else { return nil }
        var uuid = uuid_t(0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0)
        let result = withUnsafeMutableBytes(of: &uuid) {
            SHReadVolumeUUID(path, $0.baseAddress?.assumingMemoryBound(to: UInt8.self))
        }
        // Some file systems have no UUID. A path that vanished has no identity.
        guard result == 0 || result == ENOTSUP || result == EINVAL else { return nil }
        return RootIdentity(volumeUUID: result == 0 ? UUID(uuid: uuid) : nil,
                            directory: FileIdentity(deviceID: info.st_dev, fileID: UInt64(info.st_ino)))
    }

    /// An index can cover just a folder on the expected disk. Check the actual
    /// mount point once at startup, falling back to folder semantics on error.
    static func isMountPoint(_ path: String) -> Bool {
        var volume = statfs()
        guard statfs(path, &volume) == 0 else { return false }
        return withUnsafeBytes(of: volume.f_mntonname) {
            String(bytes: $0.prefix { $0 != 0 }, encoding: .utf8) == path
        }
    }

    /// The same mount of the same disk, whatever directory is at the path now.
    func isOnSameMount(as other: RootIdentity) -> Bool {
        volumeUUID == other.volumeUUID && directory.deviceID == other.directory.deviceID
    }
}
