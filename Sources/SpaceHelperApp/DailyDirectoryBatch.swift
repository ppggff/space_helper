import Foundation
import SpaceHelperCore

/// Large, single-directory XPC replies only. Keep exact paths (including
/// Unicode spelling) and store integer fields as little-endian 64-bit words.
/// No dependency on the Swift layout of FileMetadata or Optional.
struct DailyDirectoryBatch: Codable {
    static let minimumCount = 4096
    let paths: [String]
    let fields: Data

    init(_ rows: [SearchResult]) {
        paths = rows.map(\.id)
        var words = [UInt64]()
        words.reserveCapacity(rows.count * 12)
        for row in rows {
            let m = row.metadata
            let tags = UInt64(m.kind.rawValue) | (m.cloneID == nil ? 0 : 256) | (row.totals == nil ? 0 : 512)
            words.append(tags)
            words.append(UInt64(UInt32(bitPattern: m.identity.deviceID)) | UInt64(m.flags) << 32)
            words.append(m.identity.fileID)
            words.append(m.physicalDeviceID)
            words.append(m.logicalSize)
            words.append(m.allocatedSize)
            words.append(m.dataAllocatedSize)
            words.append(UInt64(m.linkCount) | UInt64(m.cloneReferenceCount) << 32)
            if let clone = m.cloneID { words.append(clone) }
            words.append(m.extendedFlags)
            words.append(UInt64(bitPattern: m.modificationSeconds))
            words.append(UInt64(bitPattern: m.modificationNanoseconds))
            if let t = row.totals {
                words.append(UInt64(bitPattern: t.logicalSize))
                words.append(UInt64(bitPattern: t.allocatedSize))
                words.append(UInt64(bitPattern: t.fileCount))
                words.append(UInt64(bitPattern: t.directoryCount))
                words.append(UInt64(bitPattern: t.uniqueAllocatedSize))
                words.append(UInt64(bitPattern: t.freeableSize))
            }
        }
        #if _endian(big)
        words = words.map(\.littleEndian)
        #endif
        fields = words.withUnsafeBytes { Data($0) }
    }

    enum Failure: Error { case invalidBatch }

    func unpack() throws -> [SearchResult] {
        try fields.withUnsafeBytes { (bytes: UnsafeRawBufferPointer) in
            var offset = 0
            func read() throws -> UInt64 {
                guard offset <= bytes.count - 8 else { throw Failure.invalidBatch }
                defer { offset += 8 }
                return UInt64(littleEndian: bytes.loadUnaligned(fromByteOffset: offset, as: UInt64.self))
            }
            func signed() throws -> Int64 { Int64(bitPattern: try read()) }
            var rows = [SearchResult]()
            rows.reserveCapacity(paths.count)
            for path in paths {
                let tags = try read()
                guard tags < 1024, let kind = ItemKind(rawValue: UInt8(truncatingIfNeeded: tags)) else {
                    throw Failure.invalidBatch
                }
                let device = try read(), fileID = try read(), physical = try read()
                let logical = try read(), allocated = try read(), data = try read(), links = try read()
                let identity = FileIdentity(deviceID: Int32(truncatingIfNeeded: device), fileID: fileID)
                let metadata = try FileMetadata(path: path, identity: identity, physicalDeviceID: physical, kind: kind,
                    logicalSize: logical, allocatedSize: allocated, dataAllocatedSize: data,
                    linkCount: UInt32(truncatingIfNeeded: links), cloneID: tags & 256 == 0 ? nil : read(),
                    cloneReferenceCount: UInt32(links >> 32), flags: UInt32(device >> 32), extendedFlags: read(),
                    modificationSeconds: signed(), modificationNanoseconds: signed())
                let totals = tags & 512 == 0 ? nil : try DirectoryTotals(logicalSize: signed(), allocatedSize: signed(),
                    fileCount: signed(), directoryCount: signed(), uniqueAllocatedSize: signed(), freeableSize: signed())
                rows.append(SearchResult(metadata: metadata, totals: totals))
            }
            guard offset == bytes.count else { throw Failure.invalidBatch }
            return rows
        }
    }
}
