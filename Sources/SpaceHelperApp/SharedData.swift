import Darwin
import Foundation
import SpaceHelperCore

/// Several locations can use the same stored index and history. The owner is the
/// one whose folder is the root of the data. The others only read their part of it.
extension MonitorLocation {
    var ownsData: Bool { dataRoot == nil }
    /// Relative to the disk, like `rootOnVolume`.
    var dataRootOnVolume: String { dataRoot ?? rootOnVolume }
    var dataPath: String { dataRoot.map(pathOnThisDisk) ?? path }

    private func pathOnThisDisk(_ folder: String) -> String {
        let mount = mountPath
        if folder == "/" { return mount }
        return mount == "/" ? folder : mount + folder
    }

    /// Relative to the disk, so that they can be compared while a disk moves.
    var excludedPathsOnVolume: Set<String> {
        get {
            let mount = mountPath
            return Set(excludedPaths.map { mount == "/" ? $0 : pathOnDisk($0, mountedAt: mount) ?? $0 })
        }
        set { excludedPaths = newValue.map(pathOnThisDisk).sorted() }
    }

    fileprivate mutating func use(_ data: MonitorLocation) {
        datasetID = data.storageID
        dataRoot = data.dataRootOnVolume == rootOnVolume ? nil : data.dataRootOnVolume
        excludedPathsOnVolume = data.excludedPathsOnVolume
    }
}

/// Whether one of the paths contains the folder or is inside it.
private func reaches(_ paths: Set<String>, _ folder: String) -> Bool {
    paths.contains { PathRules.contains($0, under: folder) || PathRules.contains(folder, under: $0) }
}

/// An index does not follow symbolic links or enter other mounts, so it has a
/// folder only under its real path.
func isRealPath(_ path: String) -> Bool {
    guard !PathRules.contains(path, under: "/System/Volumes"), let resolved = realpath(path, nil) else { return false }
    defer { free(resolved) }
    return String(cString: resolved) == path
}

extension DiskInclusion {
    /// A child that borrowed a whole-volume index is not permission to
    /// keep scanning the volume. Both processes derive the same child ID,
    /// even when the agent sees the old settings before the app starts.
    func limitingWholeDiskShares(_ locations: [MonitorLocation], removing: Set<UUID>) -> [MonitorLocation] {
        guard locations.contains(where: { $0.volumeUUID != nil && $0.dataRoot == "/" }) else { return locations }
        let owners = (locations + includedDisks(for: locations, removing: removing)).filter { $0.isEnabled && $0.ownsData }
        return locations.map { location in
            guard let uuid = location.volumeUUID, location.dataRoot == "/",
                  let folder = location.volumeRoot, folder != "/",
                  !owners.contains(where: { $0.isWholeDisk(uuid) && $0.storageID == location.storageID })
            else { return location }
            var child = location
            let existing = datasets.first {
                $0.volumeUUID == uuid && $0.root == folder && $0.id != location.storageID && !removing.contains($0.id)
            }
            child.datasetID = existing?.id ?? MonitorLocation.stableID(
                for: "space-helper-folder:" + location.id.uuidString + ":" + location.storageID.uuidString)
            child.dataRoot = nil
            let skipped = location.excludedPathsOnVolume.union(existing?.excludedPathsOnVolume ?? [])
            child.excludedPathsOnVolume = skipped.filter { PathRules.contains($0, under: folder) || PathRules.contains(folder, under: $0) }
            return child
        }
    }

    /// Data that is in use although no enabled location has its root. It stays monitored as a whole.
    func keptData(for locations: [MonitorLocation], included: [MonitorLocation], removing: Set<UUID> = []) -> [MonitorLocation] {
        var kept: [MonitorLocation] = []
        for user in locations where user.isEnabled && !user.ownsData && !removing.contains(user.storageID) {
            guard !(locations.filter(\.isEnabled) + included + kept).contains(where: { $0.ownsData && $0.storageID == user.storageID }) else { continue }
            let root = user.dataRootOnVolume
            guard user.volumeUUID == nil || root != "/" else { continue }
            var data = MonitorLocation(id: MonitorLocation.stableID(for: "space-helper-kept-data:" + user.storageID.uuidString),
                                       path: user.dataPath, kind: .customDirectory, isEnabled: true, excludedPaths: [],
                                       volumeUUID: user.volumeUUID, datasetID: user.storageID, volumeRoot: user.volumeUUID == nil ? nil : root)
            data.excludedPathsOnVolume = skippedPaths(ofDataUsedBy: user, among: locations) ?? user.excludedPathsOnVolume
            kept.append(data)
        }
        return kept
    }

    /// Nil if only the locations that use the data know them.
    private func skippedPaths(ofDataUsedBy user: MonitorLocation, among locations: [MonitorLocation]) -> Set<String>? {
        if let owner = locations.first(where: { $0.ownsData && $0.storageID == user.storageID }) { return owner.excludedPathsOnVolume }
        guard let uuid = user.volumeUUID, user.dataRootOnVolume == "/" else { return nil }
        return rules(for: uuid).map(Set.init)
    }

    /// The data for a folder: the deepest that is in use and covers all of it, then what is
    /// already stored for the same folder. Otherwise it gets data of its own.
    func choosingData(for location: MonitorLocation, among others: [MonitorLocation], new: UUID, removing: Set<UUID> = []) -> MonitorLocation {
        var result = location
        let folder = location.rootOnVolume
        func isUsable(_ data: MonitorLocation) -> Bool {
            !data.isDisk && data.ownsData && data.volumeUUID == location.volumeUUID && !removing.contains(data.storageID)
        }
        let inUse = (others.filter(\.isEnabled) + self.locations(for: others, removing: removing)).filter(isUsable)
        let covering = inUse.filter {
            PathRules.contains(folder, under: $0.rootOnVolume) && !reaches($0.excludedPathsOnVolume, folder)
        }.max { $0.rootOnVolume.utf8.count < $1.rootOnVolume.utf8.count }
        if let data = covering ?? (inUse + others.filter(isUsable)).first(where: { $0.rootOnVolume == folder }) {
            result.use(data)
        } else if let stored = datasets.first(where: { $0.volumeUUID == location.volumeUUID && $0.root == folder && !removing.contains($0.id) }) {
            result.datasetID = stored.id
            result.dataRoot = nil
            let known = folder == "/" ? location.volumeUUID.flatMap(rules(for:)) : nil
            result.excludedPathsOnVolume = Set(known ?? stored.excludedPathsOnVolume)
        } else {
            result.datasetID = new
            result.dataRoot = nil
            result.excludedPaths = []
        }
        return result
    }

    /// Locations that share data follow its skipped paths. One that a new skipped path reaches
    /// gets other data. `source` has the current paths of data that no location has the root of.
    func settled(_ locations: [MonitorLocation], source: UUID? = nil, removing: Set<UUID> = []) -> [MonitorLocation] {
        var result = locations
        let users = result.indices.filter { !result[$0].ownsData && result[$0].id != source }
            .sorted { result[$0].path.utf8.count < result[$1].path.utf8.count }
        for index in users {
            let user = result[index]
            guard let current = skippedPaths(ofDataUsedBy: user, among: result)
                ?? result.first(where: { $0.id == source && $0.storageID == user.storageID })?.excludedPathsOnVolume,
                current != user.excludedPathsOnVolume else { continue }
            if reaches(current.subtracting(user.excludedPathsOnVolume), user.rootOnVolume) {
                result[index] = choosingData(for: user, among: result.filter { $0.id != user.id }, new: UUID(), removing: removing)
            } else {
                result[index].excludedPathsOnVolume = current
            }
        }
        return result
    }

    /// The enabled locations that keep the whole data of a location, or of a disk it includes,
    /// monitored once the location is gone.
    func users(ofDataLeftBy id: UUID, among locations: [MonitorLocation]) -> [MonitorLocation] {
        func owners(_ locations: [MonitorLocation]) -> Set<UUID> {
            Set(keptData(for: locations, included: includedDisks(for: locations)).map(\.storageID))
        }
        let others = locations.filter { $0.id != id }
        let left = owners(others).subtracting(owners(locations))
        return others.filter { $0.isEnabled && !$0.ownsData && left.contains($0.storageID) }
    }

    /// Gives these locations other data than they have now.
    func separated(_ users: [MonitorLocation], in locations: [MonitorLocation], removing: Set<UUID> = []) -> [MonitorLocation] {
        var result = locations
        let left = removing.union(users.map(\.storageID))
        var pending = users.sorted { $0.path.utf8.count < $1.path.utf8.count }
        while !pending.isEmpty {
            let user = pending.removeFirst(), waiting = Set(pending.map(\.id)).union([user.id])
            guard let index = result.firstIndex(where: { $0.id == user.id }) else { continue }
            result[index] = choosingData(for: user, among: result.filter { !waiting.contains($0.id) }, new: UUID(), removing: left)
        }
        return result
    }
}
