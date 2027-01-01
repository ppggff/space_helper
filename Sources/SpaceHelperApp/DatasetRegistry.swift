import Foundation
import SpaceHelperCore

/// `datasets.json` lists what is stored for which folder of which disk. The
/// process that holds the lock on the application data writes it, while
/// settings.json belongs to the window.
struct DatasetRegistry: Codable, Equatable {
    struct Dataset: Codable, Equatable {
        /// Names the index and history files.
        let id: UUID
        /// Nil for the startup disk, whose identifiers can change with a system update.
        let volumeUUID: String?
        /// Relative to the disk, with a leading slash.
        let root: String
        var mountPath: String
        var excludedPaths: [String]
        /// The locations that use it, or used it last.
        var locationIDs: [UUID]
        /// The folders of the locations that show only a part of it, by location ID and relative to the disk.
        var folders: [String: String]? = nil

        var path: String {
            if root == "/" { return mountPath }
            return mountPath == "/" ? root : mountPath + root
        }

        var excludedPathsOnVolume: [String] {
            excludedPaths.map { mountPath == "/" ? $0 : pathOnDisk($0, mountedAt: mountPath) ?? $0 }
        }

        func holds(_ location: MonitorLocation) -> Bool {
            guard volumeUUID == location.volumeUUID else { return false }
            if location.dataRoot != nil { return location.dataRoot == root }
            if location.datasetID == nil, let folder = folders?[location.id.uuidString] {
                return volumeUUID == nil ? folder == location.path : location.path.hasSuffix(folder)
            }
            if let known = location.volumeRoot { return known == root }
            // The version before this one also drops the folder on the disk,
            // which can have been mounted elsewhere since.
            return volumeUUID == nil ? path == location.path : root == "/" || location.path.hasSuffix(root)
        }
    }

    static let currentVersion = 1
    var version = currentVersion
    var datasets: [Dataset] = []

    static func url(settings: URL) -> URL {
        settings.deletingLastPathComponent().appendingPathComponent("datasets.json")
    }

    /// Throws for a file that this version cannot read. It must not be replaced.
    static func load(from url: URL) throws -> Self {
        let data: Data
        do { data = try Data(contentsOf: url) }
        catch CocoaError.fileReadNoSuchFile { return Self() }
        let stored = try JSONDecoder().decode(Self.self, from: data)
        guard stored.version <= currentVersion else { throw CocoaError(.fileReadUnknown) }
        return stored
    }

    /// The version before this one drops the dataset of a location when it saves
    /// the settings. The location ID finds it again. A location that was added
    /// by that version has its files under its own ID, even if an older dataset
    /// of the same folder is still listed.
    ///
    /// The service follows a disk to another path without the window, and only
    /// records that here. So the last path of the disk comes from here as well.
    func resolving(_ locations: [MonitorLocation]) -> [MonitorLocation] {
        locations.map { location in
            guard !location.isDisk else { return location }
            var result = location
            let known: Dataset?
            if let id = location.datasetID {
                known = datasets.first { $0.id == id && $0.holds(location) }
            } else {
                known = datasets.first { $0.locationIDs.contains(location.id) && $0.holds(location) }
                result.datasetID = known?.id ?? location.id
            }
            guard let known else { return result }
            let recorded = location.datasetID == nil ? known.folders?[location.id.uuidString] : nil
            let folder = recorded ?? (location.dataRoot == nil ? nil : location.volumeRoot)
            if let folder = recorded {
                result.dataRoot = known.root
                if location.volumeUUID != nil { result.volumeRoot = folder }
                result.excludedPathsOnVolume = Set(known.excludedPathsOnVolume)
            }
            guard location.volumeUUID != nil else { return result }
            result.volumeRoot = folder ?? known.root
            if result.mountPath != known.mountPath { result.follow(to: known.mountPath) }
            return result
        }
    }

    /// Datasets without a location stay listed until their removal is requested.
    mutating func update(_ locations: [MonitorLocation], removing: Set<UUID>) {
        // Without its folder on the disk, a location cannot be registered.
        let stored = locations.filter {
            !$0.isDisk && $0.groupedPaths?.isEmpty != false && ($0.volumeUUID == nil || $0.volumeRoot != nil)
        }
        for location in stored {
            let users = stored.filter { $0.storageID == location.storageID }
            let folders = Dictionary(uniqueKeysWithValues: users.filter { !$0.ownsData }.map { ($0.id.uuidString, $0.rootOnVolume) })
            let entry = Dataset(id: location.storageID, volumeUUID: location.volumeUUID, root: location.dataRootOnVolume,
                                mountPath: location.mountPath, excludedPaths: location.excludedPaths, locationIDs: users.map(\.id),
                                folders: folders.isEmpty ? nil : folders)
            if let index = datasets.firstIndex(where: { $0.id == entry.id }) { datasets[index] = entry }
            else { datasets.append(entry) }
        }
        for index in datasets.indices {
            let entry = datasets[index].id
            datasets[index].locationIDs.removeAll { id in stored.contains { $0.id == id && $0.storageID != entry } }
        }
        datasets.removeAll { entry in removing.contains(entry.id) && !stored.contains { $0.storageID == entry.id } }
    }
}

/// Writes the registry when it changes. An unreadable file is left alone.
@MainActor
final class DatasetRegistryFile {
    private let url: URL
    private var saved: DatasetRegistry?
    private(set) var registry: DatasetRegistry
    /// Otherwise a disk can have stored results that are not known.
    var isReadable: Bool { saved != nil }

    /// An included disk is registered when it is scanned, not when it is only mounted.
    func registered(_ included: [MonitorLocation], monitoring: Bool) -> [MonitorLocation] {
        included.filter { disk in monitoring || registry.datasets.contains { $0.id == disk.storageID } }
    }

    /// For the window while the service writes the file.
    func reload() {
        guard let current = try? DatasetRegistry.load(from: url) else { return }
        saved = current
        registry = current
    }

    init(settings: URL) {
        url = DatasetRegistry.url(settings: settings)
        saved = try? DatasetRegistry.load(from: url)
        registry = saved ?? DatasetRegistry()
    }

    /// While the file is unreadable, nothing is known about the datasets, so
    /// none is recorded for a location.
    func resolving(_ locations: [MonitorLocation]) -> [MonitorLocation] {
        saved == nil ? locations : registry.resolving(locations)
    }

    func update(_ locations: [MonitorLocation], removing: Set<UUID>) throws {
        guard saved != nil else { return }
        registry.update(locations, removing: removing)
        guard registry != saved else { return }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        try encoder.encode(registry).write(to: url, options: .atomic)
        saved = registry
    }
}
