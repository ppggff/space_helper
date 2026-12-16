import CSpaceHelper
import CoreServices
import CryptoKit
import Darwin
import Foundation
import SpaceHelperCore
import SpaceHelperProtocol

/// File-level hints stay in the privileged process until the next query.
/// If a batch cannot be resolved unambiguously, remeasure the whole root.
struct RestrictedChanges {
    static let limit = 128
    private(set) var files = Set<String>()
    private var pathBytes = 0
    private(set) var rebuild = false
    var isEmpty: Bool { !rebuild && files.isEmpty }

    mutating func append(_ batch: [FileSystemEvent], under root: String) {
        guard !rebuild else { return }
        let prefix = root + "/"
        let allowed = UInt32(kFSEventStreamEventFlagItemIsFile | kFSEventStreamEventFlagItemCreated |
                             kFSEventStreamEventFlagItemRemoved | kFSEventStreamEventFlagItemModified |
                             kFSEventStreamEventFlagItemInodeMetaMod | kFSEventStreamEventFlagItemXattrMod |
                             kFSEventStreamEventFlagItemChangeOwner | kFSEventStreamEventFlagItemFinderInfoMod |
                             kFSEventStreamEventFlagOwnEvent | kFSEventStreamEventFlagItemCloned)
        for event in batch {
            guard event.flags & ~allowed == 0, event.flags & UInt32(kFSEventStreamEventFlagItemIsFile) != 0,
                  event.path.hasPrefix(prefix), event.path.utf8.count < PATH_MAX, !event.path.utf8.contains(0)
            else { requireRebuild(); return }
            let relative = String(event.path.dropFirst(prefix.count))
            if files.insert(relative).inserted { pathBytes += relative.utf8.count }
            if pathBytes > 16_384 || files.count > Self.limit { requireRebuild(); return }
        }
    }

    mutating func requireRebuild() {
        files.removeAll()
        rebuild = true
    }
}

/// One verified root, never serialized. A worker takes exclusive ownership
/// during a refresh. The service queue only holds the finished index.
final class RestrictedFileIndex {
    private struct Key: Hashable {
        let parent: UInt64
        let name: SHA256.Digest

        init(_ parent: UInt64, _ name: UnsafePointer<CChar>) {
            self.parent = parent
            self.name = SHA256.hash(data: Data(bytes: name, count: strlen(name)))
        }
    }

    private struct File {
        let inode: UInt64
        let bytes: Int64
        let linked: Bool
    }

    private let limit: Int
    private var entries = [Key: File]()
    private var directories = [Key: UInt64]()
    private var inodes = Set<UInt64>()
    private var valid = true
    private var bytes: Int64 = 0
    var count: Int { entries.count + directories.count }

    init(limit: Int) { self.limit = limit }

    private func record(_ parent: UInt64, _ name: UnsafePointer<CChar>, _ inode: UInt64,
                        _ size: Int64, _ links: UInt64, directory: Bool) {
        guard valid else { return }
        guard count < limit else { valid = false; return }
        let key = Key(parent, name)
        if directory {
            if directories.updateValue(inode, forKey: key) != nil { valid = false }
            return
        }
        if entries.updateValue(File(inode: inode, bytes: size, linked: links != 1), forKey: key) != nil {
            valid = false
        }
        inodes.insert(inode)
    }

    func build(_ root: RestrictedRoot, totals: inout SHPartialTotals, deadline: UInt64) -> Int32 {
        let code = SHMeasureIndexed(root.path, root.inode, &totals, { context, parent, name, inode, size, links, directory in
            guard let context, let name else { return }
            Unmanaged<RestrictedFileIndex>.fromOpaque(context).takeUnretainedValue()
                .record(parent, name, inode, size, links, directory: directory != 0)
        }, Unmanaged.passUnretained(self).toOpaque(), deadline)
        valid = code == 0 && valid && totals.missing == 0 && entries.count == totals.files
        bytes = totals.bytes
        return code
    }

    var usable: Bool { valid }

    /// A failure consumes this index. No half-applied result is ever published.
    func refresh(_ root: RestrictedRoot, files: Set<String>, deadline: UInt64) -> SHPartialTotals? {
        guard valid, !files.isEmpty else { return nil }
        valid = false
        for relative in files {
            var reading = SHFileReading()
            guard clock_gettime_nsec_np(CLOCK_MONOTONIC) < deadline,
                  !relative.utf8.contains(0) else { return nil }
            // A directory might have been moved or replaced before its own
            // event arrives. Match the entire indexed chain before applying.
            let components = relative.split(separator: "/")
            guard let leaf = components.last else { return nil }
            var ancestors = [UInt64]()
            var parent = root.inode
            for part in components.dropLast() {
                let name = part.withCString { Key(parent, $0) }
                guard let child = directories[name] else { return nil }
                ancestors.append(child)
                parent = child
            }
            guard SHReadMeasuredFile(root.path, root.inode, relative, ancestors, ancestors.count, &reading) == 0,
                  parent == reading.parent else { return nil }
            let key = leaf.withCString { Key(parent, $0) }
            guard directories[key] == nil else { return nil }
            let old = entries[key]
            // A changed hard link can also change another path. A replacement,
            // alias or rename needs a complete listing to settle both sides.
            if let old {
                guard !old.linked, reading.inode == 0 || reading.inode == old.inode else { return nil }
                bytes -= old.bytes
            } else {
                guard reading.inode != 0, !inodes.contains(reading.inode), count < limit else { return nil }
            }
            if reading.inode == 0 {
                guard let old else { return nil }
                entries[key] = nil
                inodes.remove(old.inode)
            } else {
                guard reading.bytes <= Int64.max - bytes else { return nil }
                entries[key] = File(inode: reading.inode, bytes: reading.bytes, linked: false)
                inodes.insert(reading.inode)
                bytes += reading.bytes
            }
        }
        valid = true
        return SHPartialTotals(bytes: bytes, files: Int64(entries.count), missing: 0, signature: 0)
    }
}
