import CSpaceHelper
import Darwin
import Foundation

public struct FileSpaceDetail: Sendable {
    public let allocated: UInt64
    public let privateBytes: UInt64
    public let links: UInt32
    public var freeable: UInt64 { links == 1 ? privateBytes : 0 }

    public static func read(_ record: FileMetadata) throws -> FileSpaceDetail {
        guard record.kind == .file else { throw POSIXError(.EINVAL) }
        var allocated: UInt64 = 0, own: UInt64 = 0
        var links: UInt32 = 0
        let code = record.path.withCString {
            SHReadPrivateAllocation($0, record.identity.deviceID, record.identity.fileID, &allocated, &own, &links)
        }
        guard code == 0 else { throw NSError(domain: NSPOSIXErrorDomain, code: Int(code)) }
        return FileSpaceDetail(allocated: allocated, privateBytes: own, links: links)
    }
}
