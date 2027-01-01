import DiskArbitration
import Foundation
import IOKit
import SpaceHelperCore

enum DiskKind: Sendable {
    case regular, timeMachine, image
    /// Nothing reliable says what this is, for example a third-party file system.
    case unknown

    /// Time Machine gives its APFS volumes the role Backup, and keeps a folder
    /// with a fixed name on the older HFS+ ones.
    static func classify(transport: String?, model: String?, fileSystem: String, roles: [String], hasBackupFolder: Bool?) -> DiskKind {
        if transport == "Virtual Interface" || model == "Disk Image" { return .image }
        if roles.contains("Backup") || hasBackupFolder == true { return .timeMachine }
        // Passive discovery cannot rule out an HFS+ backup directory.
        if fileSystem == "hfs" && hasBackupFolder == nil { return .unknown }
        guard let transport, !transport.isEmpty else { return .unknown }
        return ["apfs", "hfs", "exfat", "msdos", "ntfs"].contains(fileSystem) ? .regular : .unknown
    }

    static func roles(of device: DADisk) -> [String] {
        let media = DADiskCopyIOMedia(device)
        guard media != 0 else { return [] }
        defer { IOObjectRelease(media) }
        return IORegistryEntryCreateCFProperty(media, "Role" as CFString, nil, 0)?.takeRetainedValue() as? [String] ?? []
    }
}

/// A local disk that is mounted below a monitored folder, or that was there
/// and has stored results. Disk images are left out.
struct IncludedDisk: Identifiable, Equatable {
    /// Why its files are not monitored as part of the location.
    enum Exception: Equatable {
        case timeMachine
        /// The user can allow it.
        case unknown
        /// Another disk with the same UUID is connected.
        case copy
        case skippedPath
        /// Explicitly excluded or not selected for file monitoring.
        case excluded, off
    }

    enum State: Equatable {
        case monitored
        case disconnected
        case capacityOnly(Exception)
    }

    let volumeUUID: String
    let name: String
    let path: String
    let isMounted: Bool
    let exception: Exception?

    /// Copies share the UUID, and a disk that is away can have had the path of another one.
    var id: String { volumeUUID + path }
    var state: State {
        if !isMounted { return .disconnected }
        return exception.map(State.capacityOnly) ?? .monitored
    }
}

extension IncludedDisk {
    var stateText: String.LocalizationValue {
        switch state {
        case .monitored: "监控中"
        case .disconnected: "未连接"
        case .capacityOnly(.timeMachine): "只记容量 · Time Machine 磁盘"
        case .capacityOnly(.unknown): "只记容量 · 无法识别磁盘类型"
        case .capacityOnly(.copy): "只记容量 · 另一块已连接的磁盘有相同的卷标识"
        case .capacityOnly(.skippedPath): "只记容量 · 在跳过路径内"
        case .capacityOnly(.excluded), .capacityOnly(.off): "只记容量"
        }
    }

    var canBeSwitched: Bool { [nil, .excluded, .unknown, .off].contains(exception) }
}

/// The add sheet edits a copy. No disk starts or stops until the location is saved.
struct LocationDiskOptions: Equatable {
    var selected: Set<String>
    var excluded: Set<String>

    init(_ location: MonitorLocation? = nil) {
        excluded = Set(location?.excludedDisks ?? [])
        selected = Set(location?.monitoredDisks ?? []).subtracting(excluded)
    }

    mutating func set(_ enabled: Bool, for uuid: String) {
        if enabled {
            excluded.remove(uuid)
            selected.insert(uuid)
        } else {
            selected.remove(uuid)
            excluded.insert(uuid)
        }
    }

    func apply(to location: inout MonitorLocation) {
        let grants = selected.subtracting(excluded)
        location.monitoredDisks = grants.isEmpty ? nil : grants.sorted()
        location.excludedDisks = excluded.isEmpty ? nil : excluded.sorted()
    }
}

/// A path on a disk, relative to it with a leading slash. Nil for the disk itself and for other paths.
func pathOnDisk(_ path: String, mountedAt mount: String) -> String? {
    path != mount && PathRules.contains(path, under: mount) ? String(path.dropFirst(mount.count)) : nil
}

/// Decides which disks belong to a location. The app and its service get the
/// same answer from the settings, the mounted disks and the registry.
struct DiskInclusion {
    var mounted: [MountedDisk]
    var datasets: [DatasetRegistry.Dataset]
    /// A mount point can have a different name from the volume.
    var lastNames: [String: String] = [:]
    /// The skipped paths on each included disk, by volume UUID and relative to the disk.
    /// The stored history covers one set of them. So they stay the same when the disk is
    /// mounted elsewhere or another location includes it, until the user changes them.
    var rules: [String: [String]] = [:]

    func disks(of location: MonitorLocation, below folder: String? = nil,
               sharing locations: [MonitorLocation] = []) -> [IncludedDisk] {
        let folder = folder ?? location.path
        func isBelow(_ path: String) -> Bool { path != folder && PathRules.contains(path, under: folder) }
        // Browsing may borrow an enabled, independently monitored disk.
        // Owner selection below never passes this list, so stopping that
        // location cannot silently create a replacement whole-disk writer.
        func reason(_ disk: MountedDisk, _ uuid: String) -> IncludedDisk.Exception? {
            let shared = location.includesDisks != false && locations.contains {
                $0.isEnabled && $0.isWholeDisk(uuid)
            }
            return exception(for: disk, uuid: uuid, in: location, shared: shared)
        }
        let connected = mounted.compactMap { disk -> IncludedDisk? in
            guard let uuid = disk.volumeUUID, disk.kind != .image, isBelow(disk.path) else { return nil }
            return IncludedDisk(volumeUUID: uuid, name: disk.name ?? PathRules.name(of: disk.path), path: disk.path,
                                isMounted: true, exception: reason(disk, uuid))
        }
        let away = datasets.compactMap { dataset -> IncludedDisk? in
            guard let uuid = dataset.volumeUUID, dataset.root == "/", isBelow(dataset.mountPath),
                  !mounted.contains(where: { $0.volumeUUID == uuid }) else { return nil }
            let disk = MountedDisk(path: dataset.mountPath, name: nil, volumeUUID: uuid)
            return IncludedDisk(volumeUUID: uuid, name: lastNames[uuid] ?? PathRules.name(of: disk.path), path: disk.path, isMounted: false,
                                exception: reason(disk, uuid))
        }
        return (connected + away).sorted { $0.path == $1.path ? $0.id < $1.id : $0.path < $1.path }
    }

    /// The disk that holds a folder of the location. It can be away.
    func ownDisk(of location: MonitorLocation, at folder: String) -> MountedDisk {
        if let uuid = location.volumeUUID, !mounted.contains(where: { $0.volumeUUID == uuid }) {
            return MountedDisk(path: location.mountPath, name: lastNames[uuid], volumeUUID: uuid)
        }
        return mounted.filter { PathRules.contains(folder, under: $0.path) }.max { $0.path.utf8.count < $1.path.utf8.count } ?? .startup
    }

    private func exception(for disk: MountedDisk, uuid: String, in location: MonitorLocation,
                           shared: Bool) -> IncludedDisk.Exception? {
        if disk.kind == .timeMachine { return .timeMachine }
        // Only the recorded path tells copies of a disk apart.
        if mounted.filter({ $0.volumeUUID == uuid }).count > 1,
           datasets.first(where: { $0.volumeUUID == uuid && $0.root == "/" })?.mountPath != disk.path { return .copy }
        if location.excludedPaths.contains(where: { PathRules.contains(disk.path, under: $0) }) { return .skippedPath }
        if location.excludedDisks?.contains(uuid) == true { return .excluded }
        if shared || location.monitoredDisks?.contains(uuid) == true { return nil }
        return disk.kind == .unknown ? .unknown : .off
    }

    static func includedID(_ volumeUUID: String) -> UUID { MonitorLocation.stableID(for: "space-helper-included-disk:" + volumeUUID) }

    /// What is monitored besides the locations themselves: the disks they include, and data that they share.
    func locations(for locations: [MonitorLocation], removing: Set<UUID> = []) -> [MonitorLocation] {
        let disks = includedDisks(for: locations, removing: removing)
        return (disks + keptData(for: locations, included: disks, removing: removing)).sorted { $0.path < $1.path }
    }

    /// The disks that are monitored because a location includes them, with the
    /// ones that are away. A disk that is a location itself is not repeated.
    func includedDisks(for locations: [MonitorLocation], removing: Set<UUID> = []) -> [MonitorLocation] {
        let folders = locations.filter { !$0.isDisk && $0.isEnabled && $0.groupedPaths?.isEmpty != false }
        var found: [String: MonitorLocation] = [:]
        for folder in folders {
            for disk in disks(of: folder) where disk.exception == nil && found[disk.volumeUUID] == nil {
                let own = locations.first { $0.isWholeDisk(disk.volumeUUID) }
                let id = Self.includedID(disk.volumeUUID)
                let dataset = own?.storageID ?? wholeDisk(volumeUUID: disk.volumeUUID, removing: removing)?.id ?? id
                guard own?.isEnabled != true, !removing.contains(dataset) else { continue }
                let skipped = knownSkippedPaths(on: disk, among: locations)
                    ?? Set(folders.flatMap(\.excludedPaths)).filter { pathOnDisk($0, mountedAt: disk.path) != nil }.sorted()
                found[disk.volumeUUID] = MonitorLocation(id: id, path: disk.path, kind: .customDirectory, isEnabled: true,
                                                 excludedPaths: skipped, name: disk.name,
                                                 volumeUUID: disk.volumeUUID, datasetID: dataset, volumeRoot: "/")
            }
        }
        return found.values.sorted { $0.path < $1.path }
    }

    /// Nil for a disk that was never included. The locations around it decide then.
    private func knownSkippedPaths(on disk: IncludedDisk, among locations: [MonitorLocation]) -> [String]? {
        if let own = locations.first(where: { $0.isWholeDisk(disk.volumeUUID) }) {
            return own.excludedPaths.map(PathMove(from: own.path, to: disk.path).callAsFunction).sorted()
        }
        return rules(for: disk.volumeUUID)?.map { disk.path + $0 }.sorted()
    }

    func rules(for volumeUUID: String) -> [String]? {
        if let known = rules[volumeUUID] { return known }
        return wholeDisk(volumeUUID: volumeUUID, removing: []).map { stored in
            stored.excludedPaths.compactMap { pathOnDisk($0, mountedAt: stored.mountPath) }
        }
    }

    /// Without a disk that is away while another one is at its path.
    private func disksWithRules(in location: MonitorLocation, among locations: [MonitorLocation]) -> [(disk: IncludedDisk, paths: [String])] {
        disks(of: location).compactMap { disk in
            guard disk.isMounted || !mounted.contains(where: { $0.path == disk.path }), disk.exception != .copy, let paths = knownSkippedPaths(on: disk, among: locations) else { return nil }
            return (disk, paths)
        }
    }

    /// What is skipped below a location. The paths on another disk are those of that disk.
    func skippedPaths(of location: MonitorLocation, among locations: [MonitorLocation]) -> [String] {
        let known = disksWithRules(in: location, among: locations)
        let own = location.excludedPaths.filter { path in !known.contains { pathOnDisk(path, mountedAt: $0.disk.path) != nil } }
        // The location can use data that also covers other folders.
        return Set(own + known.flatMap(\.paths)).filter { location.ownsData || PathRules.contains($0, under: location.path) }.sorted()
    }

    /// Changes each path where it is kept.
    func changeSkippedPaths(of location: MonitorLocation, to paths: [String], locations: inout [MonitorLocation]) -> [String: [String]] {
        let shown = Set(skippedPaths(of: location, among: locations)), known = disksWithRules(in: location, among: locations)
        let removed = shown.subtracting(paths), added = Set(paths).subtracting(shown)
        /// Disks that are away can have had the same path. The change is for all of them.
        func owner(of path: String) -> String? {
            known.filter { pathOnDisk(path, mountedAt: $0.disk.path) != nil }.max { $0.disk.path.utf8.count < $1.disk.path.utf8.count }?.disk.path
        }
        func change(_ id: UUID, _ change: (Set<String>) -> Set<String>) {
            for index in locations.indices where locations[index].id == id {
                locations[index].excludedPaths = change(Set(locations[index].excludedPaths)).sorted()
            }
        }
        var rules = rules
        change(location.id) { $0.subtracting(removed).union(added.filter { owner(of: $0) == nil }) }
        if !location.ownsData, let changed = locations.first(where: { $0.id == location.id }) {
            if let index = locations.firstIndex(where: { $0.ownsData && $0.storageID == location.storageID }) {
                locations[index].excludedPathsOnVolume = changed.excludedPathsOnVolume
            } else if let uuid = location.volumeUUID, location.dataRoot == "/" {
                rules[uuid] = changed.excludedPathsOnVolume.sorted()
            }
        }
        for (disk, old) in known {
            let new = Set(old).subtracting(removed).union(added.filter { owner(of: $0) == disk.path })
            guard new != Set(old) else { continue }
            if let own = locations.first(where: { $0.isWholeDisk(disk.volumeUUID) }) {
                change(own.id) { _ in Set(new.map(PathMove(from: disk.path, to: own.path).callAsFunction)) }
            } else {
                rules[disk.volumeUUID] = new.compactMap { pathOnDisk($0, mountedAt: disk.path) }.sorted()
            }
        }
        return rules
    }

    /// What is stored for the disk, no matter whether it was added or included.
    func wholeDisk(volumeUUID: String, removing: Set<UUID>) -> DatasetRegistry.Dataset? {
        datasets.first { $0.volumeUUID == volumeUUID && $0.root == "/" && !removing.contains($0.id) }
    }
}
