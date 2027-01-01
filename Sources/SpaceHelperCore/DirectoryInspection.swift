import CSpaceHelper
import Darwin
import Foundation

/// A read-only screen of direct entries, never proof of a calibrated subtree.
package enum DirectoryInspectionResult: Equatable, Sendable {
    case unchanged
    case needsCalibration
    case interrupted
}

/// The caller owns a single worker and only lends the comparison to the index
/// queue for bounded batches. No row ID is used after the store changes.
struct DirectoryInspection {
    static let minimumFiles = 1024
    static let limit = IndexController.maximumBrowsedDirectoryEntries

    let directory: FileMetadata
    let phase: Int
    private(set) var entries = [String: (inode: UInt64, directory: Bool)]()
    private var stride = 1
    private var files = 0
    private var largest: (id: UInt32, size: UInt64)?
    private var probes = [FileMetadata]()
    private var visited = 0
    var next: Int32?
    var probeCount: Int { probes.count }

    init(directory: FileMetadata, phase: Int) {
        self.directory = directory
        self.phase = phase
    }

    /// Only the directory itself is opened. Do not follow symlinks, visit
    /// child mounts, or infer any deletion from an interrupted enumeration.
    mutating func read(_ fd: Int32, scanner: DirectoryScanner, cancelled: () -> Bool) -> Bool {
        guard let dir = fdopendir(fd) else { close(fd); return false }
        defer { closedir(dir) }
        var stamp = stat()
        guard fstat(fd, &stamp) == 0, matchesDirectory(stamp) else { return false }
        var seen = 0
        while true {
            if seen % 256 == 0 && cancelled() { return false }
            errno = 0
            guard let entry = readdir(dir) else {
                guard errno == 0 else { return false }
                break
            }
            let name = withUnsafeBytes(of: &entry.pointee.d_name) {
                String(validatingUTF8: $0.baseAddress!.assumingMemoryBound(to: CChar.self))
            }
            guard let name else { return false }
            if name == "." || name == ".." { continue }
            seen += 1
            guard seen <= Self.limit else { return false }
            if scanner.isExcluded(PathRules.join(directory.path, name)) { continue }
            let type = Int32(entry.pointee.d_type)
            guard type == DT_REG || type == DT_DIR, entry.pointee.d_ino != 0,
                  entries.updateValue((entry.pointee.d_ino, type == DT_DIR), forKey: name) == nil else { return false }
        }
        guard entries.count >= Self.minimumFiles else { return false }
        stride = (entries.count + 95) / 96
        return true
    }

    func matchesDirectory(_ st: stat) -> Bool {
        st.st_dev == directory.identity.deviceID && st.st_ino == directory.identity.fileID &&
        st.st_mtimespec.tv_sec == directory.modificationSeconds &&
        st.st_mtimespec.tv_nsec == directory.modificationNanoseconds
    }

    mutating func compare(_ id: UInt32, name: String, store: IndexStore) -> Bool {
        visited += 1
        guard visited <= Self.limit, let i = entries.index(forKey: name),
              entries[i].key.utf8.elementsEqual(name.utf8) else { return false }
        let entry = entries.remove(at: i).value
        let identity = store.identity(at: id)
        guard identity.deviceID == directory.identity.deviceID, identity.fileID == entry.inode else { return false }
        let kind = store.value(.kinds, id, as: UInt8.self)
        if entry.directory { return kind == ItemKind.directory.rawValue }
        guard kind == ItemKind.file.rawValue else { return false }
        let extended = store.value(.extendedFlags, id, as: UInt64.self)
        guard !FileMetadata.mayShareAllocation(linkCount: store.value(.linkCounts, id, as: UInt32.self),
                                              cloneCount: store.value(.cloneReferenceCounts, id, as: UInt32.self),
                                              flags: extended),
              extended & UInt64(EF_IS_SPARSE) == 0,
              store.value(.flags, id, as: UInt32.self) & UInt32(SF_DATALESS | UF_COMPRESSED) == 0 else { return false }
        let bytes = store.value(.allocatedSizes, id, as: UInt64.self)
        if largest == nil || bytes > largest!.size { largest = (id, bytes) }
        if files % stride == phase % stride || bytes >= 128 * 1024 * 1024 {
            guard probes.count < 128 else { return false }
            probes.append(store.inspectionMetadata(id, parent: directory.path, name: name))
        }
        files += 1
        return true
    }

    mutating func finish(store: IndexStore) -> Bool {
        guard entries.isEmpty, files >= Self.minimumFiles, let largest else { return false }
        let id = largest.id
        if !probes.contains(where: { $0.identity == store.identity(at: id) }) {
            probes.append(store.inspectionMetadata(id, parent: directory.path))
        }
        return true
    }

    func verifyFiles(_ fd: Int32, cancelled: () -> Bool) -> Bool {
        for expected in probes {
            var entry = SHEntry()
            guard !cancelled(), expected.name.withCString({ SHInspectFile(fd, $0, &entry) }) == 0,
                  FileMetadata(entry: entry, path: expected.path) == expected else { return false }
        }
        return true
    }
}
