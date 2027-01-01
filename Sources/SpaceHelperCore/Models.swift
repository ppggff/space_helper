import CSpaceHelper
import Darwin
import Foundation
import System

public enum ItemKind: UInt8, Codable, Sendable {
    case file
    case directory
    case symlink
    case other

    init(objectType: UInt32) {
        switch objectType {
        case VREG.rawValue, UInt32(truncatingIfNeeded: S_IFREG): self = .file
        case VDIR.rawValue, UInt32(truncatingIfNeeded: S_IFDIR): self = .directory
        case VLNK.rawValue, UInt32(truncatingIfNeeded: S_IFLNK): self = .symlink
        default: self = .other
        }
    }
}

public struct FileIdentity: Hashable, Codable, Sendable {
    public let deviceID: Int32
    public let fileID: UInt64

    public init(deviceID: Int32, fileID: UInt64) {
        self.deviceID = deviceID
        self.fileID = fileID
    }
}

public struct FileMetadata: Codable, Equatable, Sendable {
    public let path: String
    public let identity: FileIdentity
    public let physicalDeviceID: UInt64
    public let kind: ItemKind
    public let logicalSize: UInt64
    public let allocatedSize: UInt64
    public let dataAllocatedSize: UInt64
    public let linkCount: UInt32
    public let cloneID: UInt64?
    public let cloneReferenceCount: UInt32
    public let flags: UInt32
    public let extendedFlags: UInt64
    public let modificationSeconds: Int64
    public let modificationNanoseconds: Int64

    public init(
        path: String,
        name: String = "",
        identity: FileIdentity,
        physicalDeviceID: UInt64,
        kind: ItemKind,
        logicalSize: UInt64,
        allocatedSize: UInt64,
        dataAllocatedSize: UInt64,
        linkCount: UInt32,
        cloneID: UInt64?,
        cloneReferenceCount: UInt32,
        flags: UInt32,
        extendedFlags: UInt64,
        modificationSeconds: Int64,
        modificationNanoseconds: Int64
    ) {
        self.path = path
        _ = name
        self.identity = identity
        self.physicalDeviceID = physicalDeviceID
        self.kind = kind
        self.logicalSize = logicalSize
        self.allocatedSize = allocatedSize
        self.dataAllocatedSize = dataAllocatedSize
        self.linkCount = linkCount
        self.cloneID = cloneID
        self.cloneReferenceCount = cloneReferenceCount
        self.flags = flags
        self.extendedFlags = extendedFlags
        self.modificationSeconds = modificationSeconds
        self.modificationNanoseconds = modificationNanoseconds
    }

    var mayShareAllocation: Bool {
        kind == .file && Self.mayShareAllocation(linkCount: linkCount, cloneCount: cloneReferenceCount, flags: extendedFlags)
    }

    static func mayShareAllocation(linkCount: UInt32, cloneCount: UInt32, flags: UInt64) -> Bool {
        linkCount > 1 || cloneCount > 1 || flags & sharedBlockFlags != 0
    }

    static let sharedBlockFlags = UInt64(EF_MAY_SHARE_BLOCKS | EF_SHARES_ALL_BLOCKS)

    public var name: String {
        String(decoding: nameBytes, as: UTF8.self)
    }

    var nameBytes: Substring.UTF8View {
        let bytes = path[...].utf8
        guard path != "/", let slash = bytes.lastIndex(of: 47) else { return bytes }
        return bytes.suffix(from: bytes.index(after: slash))
    }

    public init(entry: SHEntry, path: String, name: String = "") {
        let kind = ItemKind(objectType: entry.objectType)
        self.init(
            path: path,
            name: name,
            identity: FileIdentity(deviceID: entry.deviceID, fileID: entry.fileID),
            physicalDeviceID: entry.physicalDeviceID,
            kind: kind,
            logicalSize: kind == .directory ? 0 : entry.logicalSize,
            allocatedSize: kind == .directory ? 0 : entry.allocatedSize,
            dataAllocatedSize: kind == .directory ? 0 : entry.dataAllocatedSize,
            linkCount: max(entry.linkCount, 1),
            cloneID: entry.cloneID == 0 ? nil : entry.cloneID,
            cloneReferenceCount: entry.cloneReferenceCount,
            flags: entry.flags,
            extendedFlags: entry.extendedFlags,
            modificationSeconds: entry.modificationSeconds,
            modificationNanoseconds: entry.modificationNanoseconds
        )
    }

    func isSemanticallyEqual(to other: FileMetadata) -> Bool {
        if kind != .directory { return self == other }
        return path == other.path
            && identity == other.identity
            && physicalDeviceID == other.physicalDeviceID
            && kind == other.kind
            && logicalSize == other.logicalSize
            && allocatedSize == other.allocatedSize
            && dataAllocatedSize == other.dataAllocatedSize
            && cloneID == other.cloneID
            && cloneReferenceCount == other.cloneReferenceCount
            && flags == other.flags
            && extendedFlags == other.extendedFlags
            && modificationSeconds == other.modificationSeconds
            && modificationNanoseconds == other.modificationNanoseconds
    }

    public func replacing(path: String, name: String = "") -> FileMetadata {
        replacing(path: path, clones: cloneReferenceCount, extendedFlags: extendedFlags)
    }

    func replacing(path: String, clones: UInt32, links: UInt32? = nil, clone: UInt64? = nil, extendedFlags: UInt64) -> FileMetadata {
        FileMetadata(
            path: path,
            name: name,
            identity: identity,
            physicalDeviceID: physicalDeviceID,
            kind: kind,
            logicalSize: logicalSize,
            allocatedSize: allocatedSize,
            dataAllocatedSize: dataAllocatedSize,
            linkCount: links ?? linkCount,
            cloneID: clone ?? cloneID,
            cloneReferenceCount: clones,
            flags: flags,
            extendedFlags: extendedFlags,
            modificationSeconds: modificationSeconds,
            modificationNanoseconds: modificationNanoseconds
        )
    }
}

public struct DirectoryTotals: Codable, Equatable, Sendable {
    /// 按路径累计的逻辑大小。hard link 的每个路径分别计数，clone 不去重。
    public var logicalSize: Int64
    /// 按路径累计的分配大小。语义同 `logicalSize`，是 raw per-path 口径。
    public var allocatedSize: Int64
    public var fileCount: Int64
    public var directoryCount: Int64
    /// 按硬链接和 APFS 克隆引用数均摊的分配大小估算。部分写时复制后，
    /// 系统不提供仍共享的区块数，不能视为精确的物理用量。
    public var uniqueAllocatedSize: Int64
    /// 保守估计的“删除该路径后真正能释放的分配大小”。
    /// 要求 linkCount == 1、cloneReferenceCount <= 1 且 `extendedFlags == 0`。
    /// 最后一项用于排除 partial clone：APFS 在部分 COW 之后会把 refcount 降为 1
    /// 并分配新的 clone ID，只有 `ATTR_CMNEXT_EXT_FLAGS` 还留着“仍有共享 extent”的痕迹。
    /// 这是启发式门槛，失败方向必须是低估，不能高估。
    public var freeableSize: Int64

    public static let zero = DirectoryTotals(logicalSize: 0, allocatedSize: 0, fileCount: 0, directoryCount: 0)

    public init(
        logicalSize: Int64,
        allocatedSize: Int64,
        fileCount: Int64,
        directoryCount: Int64,
        uniqueAllocatedSize: Int64 = 0,
        freeableSize: Int64 = 0
    ) {
        self.logicalSize = logicalSize
        self.allocatedSize = allocatedSize
        self.fileCount = fileCount
        self.directoryCount = directoryCount
        self.uniqueAllocatedSize = uniqueAllocatedSize
        self.freeableSize = freeableSize
    }

    /// raw 分配与去重后分配的差额，即多路径/共享块造成的重复计数。
    public var duplicateAllocatedSize: Int64 {
        max(0, allocatedSize - uniqueAllocatedSize)
    }

    public static func file(_ metadata: FileMetadata) -> DirectoryTotals {
        file(
            kind: metadata.kind,
            logicalSize: metadata.logicalSize,
            allocatedSize: metadata.allocatedSize,
            linkCount: metadata.linkCount,
            cloneReferenceCount: metadata.cloneReferenceCount,
            extendedFlags: metadata.extendedFlags
        )
    }

    /// 已知没有共享引用时的文件汇总。
    public static func file(kind: ItemKind, logicalSize: UInt64, allocatedSize: UInt64) -> DirectoryTotals {
        file(
            kind: kind,
            logicalSize: logicalSize,
            allocatedSize: allocatedSize,
            linkCount: 1,
            cloneReferenceCount: 1,
            extendedFlags: 0
        )
    }

    public static func file(
        kind: ItemKind,
        logicalSize: UInt64,
        allocatedSize: UInt64,
        linkCount: UInt32,
        cloneReferenceCount: UInt32,
        extendedFlags: UInt64
    ) -> DirectoryTotals {
        guard kind == .file else { return .zero }
        let allocated = Int64(clamping: allocatedSize)
        // 共享该文件块的不同 inode 数（clone 家族），以及每个 inode 的目录项数（hard link）。
        // 二者相乘才是共享这些块的路径总数，因此按该值均摊。
        let divisor = UInt64(max(1, linkCount)) * UInt64(max(1, cloneReferenceCount))
        // extendedFlags != 0 表示该文件仍可能持有共享 extent，此时一律不计入可释放
        let exclusive = divisor == 1 && extendedFlags == 0
        return DirectoryTotals(
            logicalSize: Int64(clamping: logicalSize),
            allocatedSize: allocated,
            fileCount: 1,
            directoryCount: 0,
            uniqueAllocatedSize: Int64(UInt64(allocated) / divisor),
            freeableSize: exclusive ? allocated : 0
        )
    }

    public static let directory = DirectoryTotals(logicalSize: 0, allocatedSize: 0, fileCount: 0, directoryCount: 1)

    public static func + (lhs: DirectoryTotals, rhs: DirectoryTotals) -> DirectoryTotals {
        DirectoryTotals(
            logicalSize: lhs.logicalSize + rhs.logicalSize,
            allocatedSize: lhs.allocatedSize + rhs.allocatedSize,
            fileCount: lhs.fileCount + rhs.fileCount,
            directoryCount: lhs.directoryCount + rhs.directoryCount,
            uniqueAllocatedSize: lhs.uniqueAllocatedSize + rhs.uniqueAllocatedSize,
            freeableSize: lhs.freeableSize + rhs.freeableSize
        )
    }

    public static func - (lhs: DirectoryTotals, rhs: DirectoryTotals) -> DirectoryTotals {
        DirectoryTotals(
            logicalSize: lhs.logicalSize - rhs.logicalSize,
            allocatedSize: lhs.allocatedSize - rhs.allocatedSize,
            fileCount: lhs.fileCount - rhs.fileCount,
            directoryCount: lhs.directoryCount - rhs.directoryCount,
            uniqueAllocatedSize: lhs.uniqueAllocatedSize - rhs.uniqueAllocatedSize,
            freeableSize: lhs.freeableSize - rhs.freeableSize
        )
    }
}

public struct SearchResult: Codable, Sendable, Identifiable, Equatable {
    public var id: String { metadata.path }
    public let metadata: FileMetadata
    public let totals: DirectoryTotals?

    public init(metadata: FileMetadata, totals: DirectoryTotals?) {
        self.metadata = metadata
        self.totals = totals
    }
}

public enum PathRules {
    public static func normalize(_ path: String) -> String {
        guard !path.isEmpty else { return path }
        // Index keys must have the same spelling before creation and after deletion.
        // NSString.standardizingPath consults the disk and can drop "/private".
        let expanded = path.hasPrefix("~") ? (path as NSString).expandingTildeInPath : path
        let normalized = FilePath(expanded).lexicallyNormalized().string
        return normalized.isEmpty ? "." : normalized
    }

    package static func parentOfNormalizedPath(_ path: String) -> String? {
        // The caller has already normalized the path. Keep parent keys in
        // native UTF-8 so lookups do not repeatedly bridge through NSString.
        guard path != "/" else { return nil }
        let bytes = path.utf8
        guard let separator = bytes.lastIndex(of: 47), separator != bytes.startIndex else { return "/" }
        return String(decoding: bytes[..<separator], as: UTF8.self)
    }

    public static func parent(of path: String) -> String? {
        guard path != "/" else { return nil }
        let parent = NSString(string: path).deletingLastPathComponent
        return parent.isEmpty ? "/" : parent
    }

    public static func name(of path: String) -> String {
        path == "/" ? "/" : NSString(string: path).lastPathComponent
    }

    public static func join(_ parent: String, _ name: String) -> String {
        parent == "/" ? "/" + name : parent + "/" + name
    }

    /// The single row through which a descendant is reached in a directory listing.
    package static func child(toward path: String, in directory: String) -> String? {
        guard path != directory, contains(path, under: directory) else { return nil }
        let remainder = path.dropFirst(directory == "/" ? 1 : directory.count + 1)
        guard let name = remainder.split(separator: "/", maxSplits: 1).first else { return nil }
        return join(directory, String(name))
    }

    public static func canonicalEventPath(_ path: String, under root: String) -> String {
        if root != "/", contains(path, under: root) { return path }
        let physical = startupPath(path)
        if root == "/" { return physical }
        let physicalRoot = startupPath(root)
        guard contains(physical, under: physicalRoot) else { return path }
        return root + physical.dropFirst(physicalRoot.count)
    }

    private static func startupPath(_ path: String) -> String {
        var visible = StartupLayout.logical(path)
        // Device events for the temporary directory can combine the mount
        // prefix with a logical /var, /tmp or /etc alias.
        if visible.hasPrefix(StartupLayout.data + "/var/") ||
            visible.hasPrefix(StartupLayout.data + "/tmp/") ||
            visible.hasPrefix(StartupLayout.data + "/etc/") {
            visible = String(visible.dropFirst(StartupLayout.data.count))
        }
        // /var, /tmp and /etc themselves are symlink records. Only their
        // descendants have corresponding records under /private in a root scan.
        if visible.hasPrefix("/var/") || visible.hasPrefix("/tmp/") || visible.hasPrefix("/etc/") {
            return "/private" + visible
        }
        return visible
    }

    public static func contains(_ path: String, under root: String) -> Bool {
        root == "/" || path == root || path.hasPrefix(root + "/")
    }
}
