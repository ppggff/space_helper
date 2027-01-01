import Darwin
import DiskArbitration
import Foundation
import SpaceHelperCore

/// Whether the disk and the folder of a location can be read right now.
enum LocationAvailability: Sendable {
    case connected
    /// The disk is not at the path where it was when the location was added.
    case disconnected
    /// The disk is there, but not the folder.
    case missing

    var statusMessage: String.LocalizationValue? {
        switch self {
        case .connected: nil
        case .disconnected: "未连接"
        case .missing: "位置不存在"
        }
    }

    func stopMessage(at time: String) -> String.LocalizationValue {
        switch self {
        case .connected: "已停止 · \(time)"
        case .disconnected: "未连接 · 更新于 \(time)"
        case .missing: "位置不存在 · 更新于 \(time)"
        }
    }
}

extension MonitorLocation {
    /// Compares the volume UUID, as another disk can be mounted at the same path.
    /// A disk whose UUID cannot be read counts as disconnected.
    /// So does an image of the disk, as a disk image cannot be added either.
    func availability(allowsDiskImages: Bool) -> LocationAvailability {
        // The folder on the disk is unknown while the registry cannot be read.
        if let volumeUUID, UUID(uuidString: volumeUUID) != RootIdentity.read(volumeRoot == nil ? path : mountPath)?.volumeUUID {
            return .disconnected
        }
        if volumeUUID != nil, !allowsDiskImages, FolderPlacement.isOnDiskImage(path) { return .disconnected }
        var info = stat()
        guard lstat(path, &info) == 0 else { return errno == ENOENT || errno == ENOTDIR ? .missing : .connected }
        return .connected
    }
}

/// What a look at the disk of a location found.
struct LocationState: Sendable {
    let availability: LocationAvailability
    /// Set when the disk is mounted at another path than the recorded one.
    let mountPath: String?
}

extension MonitorLocation {
    /// Can wait for a failing disk.
    func state(allowsDiskImages: Bool) -> LocationState {
        guard let mount = otherMountPath(allowsDiskImages: allowsDiskImages) else { return LocationState(availability: availability(allowsDiskImages: allowsDiskImages), mountPath: nil) }
        var moved = self
        moved.follow(to: mount)
        return LocationState(availability: moved.availability(allowsDiskImages: allowsDiskImages), mountPath: mount)
    }

    /// A disk at the recorded path is always the one that is meant. Elsewhere,
    /// several copies with the same UUID cannot be told apart.
    private func otherMountPath(allowsDiskImages: Bool) -> String? {
        guard volumeRoot != nil, let volumeUUID, let expected = UUID(uuidString: volumeUUID),
              RootIdentity.read(mountPath)?.volumeUUID != expected else { return nil }
        let mounts = FolderPlacement.mountPaths(of: volumeUUID, allowsDiskImages: allowsDiskImages)
        return mounts.count == 1 ? mounts[0] : nil
    }

    /// Returns the move of the paths on the disk.
    @discardableResult
    mutating func follow(to mount: String) -> PathMove {
        let move = PathMove(from: mountPath, to: mount)
        path = move(path)
        excludedPaths = excludedPaths.map(move.callAsFunction).sorted()
        return move
    }
}

extension LocationViewPreferences {
    mutating func follow(_ move: PathMove) {
        directoryPath = directoryPath.map(move.callAsFunction)
        guard var history = directoryHistory else { return }
        history.back = history.back.map(move.callAsFunction)
        history.forward = history.forward.map(move.callAsFunction)
        history.trail = DirectoryTrail()
        directoryHistory = history
    }
}

/// Where a folder is stored. The startup disk has no volume UUID here.
struct FolderPlacement {
    let path: String
    var volumeUUID: String?
    var volumeRoot: String?

    /// Throws the reason why the folder cannot be monitored.
    init(of selected: String, allowsDiskImages: Bool) throws {
        var folder = stat(), startup = stat(), disk = statfs()
        guard selected.hasPrefix("/"), stat(selected, &folder) == 0, folder.st_mode & S_IFMT == S_IFDIR,
              stat("/", &startup) == 0, statfs(selected, &disk) == 0 else { throw MonitorLocationError.invalidDirectory }
        guard folder.st_dev != startup.st_dev || PathRules.contains(selected, under: "/Volumes") else {
            path = selected
            return
        }
        guard let resolved = realpath(selected, nil) else { throw MonitorLocationError.invalidDirectory }
        defer { free(resolved) }
        path = PathRules.normalize(String(cString: resolved))
        // The startup disk also has a link in /Volumes.
        guard folder.st_dev != startup.st_dev else { return }
        guard disk.f_flags & UInt32(MNT_LOCAL) != 0 else { throw MonitorLocationError.networkVolume }
        let source = Self.text(disk.f_mntfromname), mount = Self.text(disk.f_mntonname)
        if !allowsDiskImages {
            guard !Self.isDiskImage(source) else { throw MonitorLocationError.diskImage }
            guard disk.f_flags & Self.hidden == 0 else { throw MonitorLocationError.hiddenVolume }
        }
        guard let uuid = RootIdentity.read(mount)?.volumeUUID, PathRules.contains(path, under: mount) else {
            throw MonitorLocationError.unidentifiedVolume
        }
        volumeUUID = uuid.uuidString
        volumeRoot = path == mount ? "/" : String(path.dropFirst(mount.count))
    }

    private static let hidden = UInt32(MNT_DONTBROWSE | MNT_SNAPSHOT)

    static func isOnDiskImage(_ path: String) -> Bool {
        var disk = statfs()
        return statfs(path, &disk) == 0 && isDiskImage(text(disk.f_mntfromname))
    }

    private static func isDiskImage(_ device: String) -> Bool {
        guard let session = DASessionCreate(nil), let disk = DADiskCreateFromBSDName(nil, session, device),
              let description = DADiskCopyDescription(disk) as? [CFString: Any] else { return false }
        return description[kDADiskDescriptionDeviceModelKey] as? String == "Disk Image"
    }

    /// Copies of a disk have the same UUID. Only volumes that can be added count. Network volumes are not read, as a
    /// server that is gone would block this.
    static func mountPaths(of volumeUUID: String, allowsDiskImages: Bool) -> [String] {
        // Duplicate detection and legacy relocation must not open every
        // local mount just to find one UUID. The chosen root is still
        // verified against the file system before starting a writer.
        let disks = PassiveMounts.snapshot(includeHidden: allowsDiskImages) ?? []
        return disks.filter { $0.volumeUUID == volumeUUID && (allowsDiskImages || $0.kind != .image) }
            .map(\.path)
    }

    static func text<T>(_ field: T) -> String {
        withUnsafeBytes(of: field) { String(decoding: $0.prefix { $0 != 0 }, as: UTF8.self) }
    }
}
