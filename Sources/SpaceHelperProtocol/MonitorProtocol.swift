import Foundation
import CryptoKit

package enum ServiceID {
    package static let dailyClient = "com.spacehelper.SpaceHelper"
    package static let dailyHelper = dailyClient + ".privileged"
    package static let dailyIndexer = dailyClient + ".indexer"
    package static let version = 1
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

// Coarse states only. Neither child names nor error strings leave the daemon.
package enum RestrictedFailure: Int, Error, Codable, Sendable {
    case policy = 1, unreadable, incomplete, catchingUp, unavailable, subtreePolicy
}
