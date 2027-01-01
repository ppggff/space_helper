import Foundation

/// Where a calibration continues. Directories are visited by name, a parent
/// before its children, so a path is enough to find the rest after a restart.
package struct CalibrationCursor: Codable, Equatable, Sendable {
    package var path: String
    /// False when only the listing of `path` was checked and its children follow.
    package var includesChildren: Bool

    package init(path: String, includesChildren: Bool) {
        self.path = path
        self.includesChildren = includesChildren
    }
}

/// One bounded piece of a calibration.
struct CalibrationSegment: Equatable {
    static let recordLimit = 100_000

    enum Scope: Equatable {
        /// The direct children of a directory whose subtree is split further.
        case listing
        /// Complete subtrees of some children of the base directory.
        case children([String])
        case subtree
    }

    let base: String
    let scope: Scope
    let next: CalibrationCursor

    var roots: [String] {
        if case .children(let paths) = scope { return paths }
        return [base]
    }

    func covers(_ path: String, roots: Set<String>) -> Bool {
        guard scope == .listing else { return ReconciliationPlanner.covers(path, roots: roots) }
        return path == base || PathRules.parentOfNormalizedPath(path) == base
    }
}

package struct CalibrationSegmentResult: Sendable {
    package let next: CalibrationCursor
    package var isLast = false
    /// False when newer index work took over. The same segment can run again.
    package var installed = false
    /// False when part of the segment could not be read.
    package var covered = false
    package var directories = 0
    package var duration: TimeInterval = 0
    /// How far the indexed allocation was from the disk.
    package var deviation: Int64 = 0
    package var revision: UInt64 = 0
    package var error: Error?
}

package enum CalibrationStep: Sendable {
    /// Scans requested by events, saves and recovery go first.
    case waiting
    case segment(CalibrationSegmentResult)
    case finished
    /// The target cannot be read at all. The index keeps its contents.
    case failed(Error)
    case stopped
}

extension IndexStore {
    /// The piece after `cursor`, or nil when the subtree at `root` is complete.
    func nextCalibrationSegment(under root: String, after cursor: CalibrationCursor?, limit: Int) -> CalibrationSegment? {
        func isSplit(_ path: String, records: Int) -> Bool {
            records > limit && (childDirectories(at: path) ?? []).reduce(0) { $0 + $1.records } > limit
        }
        guard let cursor, PathRules.contains(cursor.path, under: root) else {
            guard let totals = totals(at: root) else { return nil }
            let split = isSplit(root, records: Int(totals.fileCount + totals.directoryCount))
            return CalibrationSegment(base: root, scope: split ? .listing : .subtree,
                                      next: CalibrationCursor(path: root, includesChildren: !split))
        }
        var directory = cursor.path
        var last: String?
        var isDone = cursor.includesChildren
        while true {
            if isDone {
                guard directory != root, let parent = PathRules.parent(of: directory) else { return nil }
                last = PathRules.name(of: directory)
                directory = parent
            }
            isDone = true
            let children = (childDirectories(at: directory) ?? []).filter { child in last.map { child.name > $0 } ?? true }
                .sorted { $0.name < $1.name }
            var group: [String] = []
            var records = 0
            for child in children {
                let path = PathRules.join(directory, child.name)
                let split = isSplit(path, records: child.records)
                if group.isEmpty, split {
                    return CalibrationSegment(base: path, scope: .listing, next: .init(path: path, includesChildren: false))
                }
                guard !split, group.isEmpty || records + child.records <= limit else { break }
                group.append(path)
                records += child.records
            }
            if let final = group.last {
                return CalibrationSegment(base: directory, scope: .children(group), next: .init(path: final, includesChildren: true))
            }
        }
    }
}
