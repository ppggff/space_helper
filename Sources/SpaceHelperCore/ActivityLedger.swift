import Foundation

/// One index transaction. The file budget never applies to directory
/// postings. In particular, an already folded posting cannot move up again.
struct ActivityBatch {
    private(set) var changes: [String: Int64] = [:]
    private(set) var owners: Set<String> = []
    private var fileCount = 0
    static let fileBudget = 8_192

    mutating func add(_ path: String, bytes: Int64, directory: Bool = false) {
        guard bytes != 0 else { return }
        if directory {
            owners.insert(path)
        } else if changes[path] == nil {
            if fileCount >= Self.fileBudget, let parent = PathRules.parentOfNormalizedPath(path) {
                owners.insert(parent)
                changes[parent, default: 0] += bytes
                return
            }
            fileCount += 1
        }
        changes[path, default: 0] += bytes
    }
}

/// Inclusive balances, derived once from the two sides of a committed
/// operation. A directory is authoritative even when its net happens to be
/// zero. File names are optional drill-down detail.
struct ActivityPosting {
    var totals: [String: Int64] = [:]
    var directories: Set<String> = []
    var folded: Set<String> = []

    init(_ changes: [String: Int64], root: String, owners: Set<String>) {
        folded = owners
        directories = owners
        for (path, bytes) in changes where bytes != 0 && PathRules.contains(path, under: root) {
            var current = path
            totals[path, default: 0] += bytes
            while current != root, let parent = PathRules.parentOfNormalizedPath(current) {
                directories.insert(parent)
                totals[parent, default: 0] += bytes
                current = parent
            }
        }
    }
}
