import Foundation
import CryptoKit

package enum ServiceID {
    package static let client = "com.spacehelper.MonitorPilot"
    package static let monitor = client + ".monitor"
    package static let helper = client + ".privileged"
    package static let dailyClient = "com.spacehelper.SpaceHelper"
    package static let dailyHelper = dailyClient + ".privileged"
    package static let dailyIndexer = dailyClient + ".indexer"
    package static let version = 1
    package static let engineBuild = 1
}

// The isolated pilot retains its fixed system trees. Never decode
// a privileged path, snapshot destination, exclusion list or query from IPC.
package enum SystemTree: Int, Codable, CaseIterable, Sendable {
    case audit = 1, diagnostics = 2

    package static let byPath = Dictionary(uniqueKeysWithValues: allCases.map { ($0.path, $0) })

    // Local builds pin both the account name and uid. Unlisted paths are root-only.
    package var serviceOwner: (name: String, uid: UInt32, components: UInt32)? {
        switch self {
        // LOCAL_SERVICE_OWNERS
        default: return nil
        }
    }

    package var path: String {
        switch self {
        case .audit: "/private/var/audit"
        case .diagnostics: "/private/var/db/diagnostics"
        }
    }
}

// A path is kept in the ordinary index only. The privileged service receives
// the inode and a proof of the already known name, never a path to open.
package struct RestrictedRoot: Hashable, Codable, Sendable {
    package let path: String
    package let inode: UInt64
    package let device: Int32
    package init(path: String, inode: UInt64, device: Int32) {
        self.path = path
        self.inode = inode
        self.device = device
    }
    package var proof: Data { Data(SHA256.hash(data: Data(path.utf8))) }
}

@objc(SHDailyAggregateV1) package protocol DailyAggregateAPI {
    func aggregate(_ inode: UInt64, device: Int32, proof: Data, version: Int,
                   reply: @escaping (Int64, Int64, UInt64, Int) -> Void)
}

package struct TreeSize: Codable, Equatable, Sendable {
    package let bytes: Int64
    package let files: Int64
    // Nonzero only for a partial result. Changes when the omitted set changes.
    package let partialGeneration: UInt64?
    package init(bytes: Int64, files: Int64, partialGeneration: UInt64? = nil) {
        self.partialGeneration = partialGeneration
        self.bytes = bytes
        self.files = files
    }
}

package struct Entry: Codable, Identifiable {
    package var id: String { path }
    package let path: String
    package let directory: Bool
    package let size: TreeSize
    package let restricted: Bool
    package let supplemented: Bool

    package init(path: String, directory: Bool, size: TreeSize, restricted: Bool, supplemented: Bool) {
        self.path = path
        self.directory = directory
        self.size = size
        self.restricted = restricted
        self.supplemented = supplemented
    }
}

package struct Request: Codable {
    package enum Action: String, Codable { case start, read, stop, calibrate, checkpoint }
    package let version: Int
    package let action: Action
    package let path: String
    package let search: String
    package let enhanced: Bool

    package init(_ action: Action, path: String = "", search: String = "", enhanced: Bool = false) {
        version = ServiceID.version
        self.action = action
        self.path = path
        self.search = search
        self.enhanced = enhanced
    }
}

package struct Report: Codable {
    package var version = ServiceID.version
    package var process = ProcessInfo.processInfo.processIdentifier
    package var root = ""
    package var directory = ""
    package var total = TreeSize(bytes: 0, files: 0)
    package var entries: [Entry] = []
    package var truncated = false
    package var pending = false
    package var calibrating = false
    package var issues = 0
    package var supplements: [SystemTree] = []
    package var enhanced = false
    package var helperUnavailable = false
    package var error: String?
    package var sessionBytes: Int64 = 0
    package var hourlyBytes: Int64 = 0
    package var cursor: UInt64 = 0
    // Optional additions keep older clients and older running agents readable.
    package var engineBuild: Int?
    package var session: UUID?
    package var recoveryCount: Int?
    package var restoredIndex: Bool?
    package var checkpointCursor: UInt64?
    package var bytesPerSecond: Double?
    package var historyGap: Bool?
    package var recentTrend: [Int: Int64]?

    package init() {}
}

@objc(SHMonitorV1) package protocol MonitorAPI {
    func perform(_ request: Data, reply: @escaping (Data) -> Void)
}

// Coarse states only. Neither child names nor error strings leave the daemon.
package enum RestrictedFailure: Int, Error, Codable, Sendable {
    case policy = 1, unreadable, incomplete, catchingUp, unavailable, subtreePolicy
}

@objc(SHRestrictedV2) package protocol RestrictedAPI {
    func measureStatus(_ tree: Int, version: Int, reply: @escaping (Int64, Int64, Int) -> Void)
}
