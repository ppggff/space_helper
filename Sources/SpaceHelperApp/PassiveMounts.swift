import SpaceHelperCore
import Darwin
import DiskArbitration
import Foundation
import IOKit
import os

/// System mount records only. Never enumerate /Volumes, resolve a symlink,
/// stat a mount or request fresh capacity to find out whether it is present.
struct PassiveMounts {
    struct Key: Hashable, Sendable {
        let path: String
        let source: String
        let fsid: UInt64
        let media: UInt64
    }

    struct Space: Equatable, Sendable {
        let available: Int64
        let capacity: Int64

        init?(blocks: UInt64, free: UInt64, blockSize: UInt32) {
            guard blockSize != 0, blocks > 0, free <= blocks,
                  blocks <= UInt64(Int64.max) / UInt64(blockSize) else { return nil }
            capacity = Int64(blocks * UInt64(blockSize))
            available = Int64(free * UInt64(blockSize))
        }
    }

    private static let cache = OSAllocatedUnfairLock(initialState: [Key: MountedDisk]())

    private static func registryID(_ bsd: String) -> UInt64 {
        let service = IOServiceGetMatchingService(kIOMainPortDefault, IOBSDNameMatching(kIOMainPortDefault, 0, bsd))
        guard service != 0 else { return 0 }
        defer { IOObjectRelease(service) }
        var id: UInt64 = 0
        return IORegistryEntryGetRegistryEntryID(service, &id) == KERN_SUCCESS ? id : 0
    }

    private static func describe(_ key: Key, fileSystem: String) -> MountedDisk? {
        guard let session = DASessionCreate(nil),
              let device = DADiskCreateFromBSDName(nil, session, key.source),
              let info = DADiskCopyDescription(device) as? [CFString: Any],
              let mount = info[kDADiskDescriptionVolumePathKey] as? URL, mount.path == key.path,
              let value = info[kDADiskDescriptionVolumeUUIDKey],
              CFGetTypeID(value as CFTypeRef) == CFUUIDGetTypeID() else { return nil }
        let uuid = CFUUIDCreateString(nil, (value as! CFUUID)) as String
        let kind = DiskKind.classify(transport: info[kDADiskDescriptionDeviceProtocolKey] as? String,
                                     model: info[kDADiskDescriptionDeviceModelKey] as? String,
                                     fileSystem: fileSystem, roles: DiskKind.roles(of: device), hasBackupFolder: nil)
        return MountedDisk(path: key.path, name: info[kDADiskDescriptionVolumeNameKey] as? String,
                           volumeUUID: uuid, kind: kind,
                           attachment: key)
    }

    /// A nil result is an inconclusive system query, not a mass unmount.
    static func snapshot(only selected: String? = nil, includeHidden: Bool = false) -> [MountedDisk]? {
        var mounts: UnsafeMutablePointer<statfs>?
        let count = getmntinfo_r_np(&mounts, MNT_NOWAIT)
        defer { free(mounts) }
        guard let mounts, count > 0 else { return nil }
        let known = cache.withLock { $0 }
        var attached = [Key: MountedDisk]()
        for record in UnsafeBufferPointer(start: mounts, count: Int(count)) {
            guard record.f_flags & UInt32(MNT_LOCAL) != 0, record.f_flags & UInt32(MNT_SNAPSHOT) == 0 else { continue }
            let path = FolderPlacement.text(record.f_mntonname)
            // A sampler is already bound to a path and UUID, including a
            // private test mount. It must not republish a partial inventory.
            if let selected {
                guard path == selected else { continue }
            } else if !includeHidden, record.f_flags & UInt32(MNT_DONTBROWSE) != 0 { continue }
            let source = FolderPlacement.text(record.f_mntfromname)
            guard path != "/", source.hasPrefix("/dev/") else { continue }
            let media = registryID(String(source.dropFirst(5)))
            let fsid = withUnsafeBytes(of: record.f_fsid) { $0.loadUnaligned(as: UInt64.self) }
            let key = Key(path: path, source: source, fsid: fsid, media: media)
            let cached = media == 0 ? nil : known[key]
            guard var disk = cached ?? describe(key, fileSystem: FolderPlacement.text(record.f_fstypename)) else { continue }
            disk.space = Space(blocks: record.f_blocks, free: record.f_bavail, blockSize: record.f_bsize)
            attached[key] = disk
        }
        if selected == nil, !includeHidden { cache.withLock { [attached] in $0 = attached } }
        return attached.values.sorted { $0.path < $1.path }
    }

    static var lastKnown: [MountedDisk] { cache.withLock { Array($0.values) } }
}

/// Subfolder monitors need to notice a rename or recreation even if no
/// index is running. Watch the nearest existing ancestor in event-only
/// mode. A stable poll reads memory, never the watched directory.
final class FolderPresence: Sendable {
    private final class Watch: @unchecked Sendable {
        private let invalidated = OSAllocatedUnfairLock(initialState: false)
        private let source: DispatchSourceFileSystemObject
        var changed: Bool { invalidated.withLock { $0 } }

        init?(_ path: String, parent: Bool) {
            let fd = open(path, O_EVTONLY | O_CLOEXEC | O_DIRECTORY | O_NOFOLLOW)
            guard fd >= 0 else { return nil }
            var events: DispatchSource.FileSystemEvent = [.delete, .rename, .revoke]
            if parent { events.insert(.write) }
            source = DispatchSource.makeFileSystemObjectSource(fileDescriptor: fd, eventMask: events,
                                                               queue: .global(qos: .utility))
            source.setEventHandler { [invalidated] in invalidated.withLock { $0 = true } }
            source.setCancelHandler { close(fd) }
            source.resume()
        }
        deinit { source.cancel() }
    }

    private struct Entry: Sendable {
        let mount: MountedDisk
        let path: String
        let state: LocationAvailability
        let watch: Watch
    }
    private let entries = OSAllocatedUnfairLock(initialState: [UUID: Entry]())

    func retain(_ ids: Set<UUID>) {
        entries.withLock { $0 = $0.filter { ids.contains($0.key) } }
    }

    func state(_ location: MonitorLocation, mounted: [MountedDisk], allowsDiskImages: Bool) -> LocationState {
        guard let uuid = location.volumeUUID else {
            return location.state(allowsDiskImages: allowsDiskImages)
        }
        // Explicit test images can be attached with -nobrowse and are not
        // in the visible mount list. Legacy locations lack a relative path.
        if allowsDiskImages && !mounted.contains(where: { $0.volumeUUID == uuid }) {
            return location.state(allowsDiskImages: true)
        }
        let candidates = mounted.filter {
            $0.volumeUUID == uuid && (allowsDiskImages || $0.kind != .image) &&
                (location.volumeRoot != nil || PathRules.contains(location.path, under: $0.path))
        }
        guard let disk = candidates.first(where: { $0.path == location.mountPath }) ??
                (candidates.count == 1 ? candidates.first : nil) else {
            entries.withLock { $0[location.id] = nil }
            return LocationState(availability: .disconnected, mountPath: nil)
        }
        let move = location.volumeRoot == nil || disk.path == location.mountPath ? nil : disk.path
        if location.volumeRoot == "/" || location.path == disk.path { return LocationState(availability: .connected, mountPath: move) }
        var target = location
        if let move { target.follow(to: move) }
        if let entry = entries.withLock({ $0[location.id] }), entry.mount.sameMount(as: disk),
           entry.path == target.path, !entry.watch.changed {
            return LocationState(availability: entry.state, mountPath: move)
        }
        // Register before testing existence. A creation during registration
        // either appears in the check or invalidates the parent watch.
        var path = target.path
        while PathRules.contains(path, under: disk.path) {
            if let watch = Watch(path, parent: path != target.path) {
                let state = target.availability(allowsDiskImages: allowsDiskImages)
                if state == .missing || path == target.path {
                    let entry = Entry(mount: disk, path: target.path, state: state, watch: watch)
                    entries.withLock { $0[location.id] = entry }
                }
                return LocationState(availability: state, mountPath: move)
            }
            guard path != disk.path, let parent = PathRules.parent(of: path) else { break }
            path = parent
        }
        return LocationState(availability: target.availability(allowsDiskImages: allowsDiskImages), mountPath: move)
    }
}
