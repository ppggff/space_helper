import Darwin
import Foundation

/// Failures of durable writes are independent of scan coverage and event
/// delivery. The two optional status fields remain readable by old clients.
public enum CheckpointIssue: String, Codable, Sendable {
    case lowSpace, writeFailed

    package init(_ error: Error) {
        var underlying: NSError? = error as NSError
        for _ in 0..<8 {
            guard let current = underlying else { break }
            if current.domain == NSPOSIXErrorDomain && [Int(ENOSPC), Int(EDQUOT)].contains(current.code)
                || current.domain == NSCocoaErrorDomain && current.code == CocoaError.fileWriteOutOfSpace.rawValue {
                self = .lowSpace
                return
            }
            underlying = current.userInfo[NSUnderlyingErrorKey] as? NSError
        }
        self = .writeFailed
    }
}

/// Inspect the destination, never the monitored tree. A preflight is a
/// best effort only. Normal atomic publication and error checking still apply.
package struct CheckpointSpace: Sendable {
    package static let system = Self { directory in
        var fs = statfs()
        guard statfs(directory.path, &fs) == 0, fs.f_bsize > 0 else { return nil }
        let (available, overflow) = fs.f_bavail.multipliedReportingOverflow(by: UInt64(fs.f_bsize))
        return overflow ? nil : Int64(clamping: available)
    }

    package static let reserve: Int64 = 8 * 1024 * 1024
    private let available: @Sendable (URL) -> Int64?

    package init(available: @escaping @Sendable (URL) -> Int64?) {
        self.available = available
    }

    package func check(_ destination: URL, bytes: Int64 = 0, optional: Bool = false) throws {
        guard let free = available(destination.deletingLastPathComponent()) else { return }
        let floor = optional ? 64 * 1024 * 1024 : Self.reserve
        guard free >= floor, free - floor >= bytes else { throw POSIXError(.ENOSPC) }
    }

    func checkReplacement(_ destination: URL) throws {
        var info = stat()
        let exists = lstat(destination.path, &info) == 0 && info.st_mode & S_IFMT == S_IFREG
        try check(destination, bytes: exists ? info.st_size : 0)
    }
}

struct CheckpointRetry {
    private(set) var after = Date.distantPast
    private var delay: TimeInterval = 5

    mutating func failed(at date: Date) {
        after = date.addingTimeInterval(delay)
        delay = min(300, delay * 2)
    }
}
