import Foundation

// A path whose net reaches the requested minimum must reach at least
// ceil(minimum / bucketCount) in one bucket. Mark its ancestors.
// Direct amounts for all their children are still needed
// for small siblings, opposite signs, missing rows and scope-root files.
struct RapidProjection {
    let directory: String
    let minimum: UInt64
    let floor: UInt64
    var parents: Set<String>

    init(_ directory: String, minimum: UInt64, count: Int) {
        self.directory = directory
        self.minimum = minimum
        floor = (max(minimum, 1) - 1) / UInt64(max(count, 1)) + 1
        parents = [directory]
    }

    mutating func consider(_ bucket: ActivityBucket, byPath: Bool) {
        if let segment = bucket.cold {
            if floor >= RapidHints.floor, let hints = segment.hints {
                for (path, peak) in hints.parents where peak >= floor && PathRules.contains(path, under: directory) {
                    parents.insert(path)
                }
            } else {
                segment.tree().candidateParents(directory: directory, floor: floor, byPath: byPath, parents: &parents)
            }
        } else {
            let live = byPath ? bucket.byPath : bucket
            for (path, value) in live.paths where value.magnitude >= floor && path != directory {
                if Task.isCancelled { return }
                guard PathRules.contains(path, under: directory) else { continue }
                var cursor = PathRules.parentOfNormalizedPath(path)
                while let parent = cursor, parents.insert(parent).inserted {
                    cursor = PathRules.parentOfNormalizedPath(parent)
                }
            }
        }
    }
}

extension ActivitySegment.Tree {
    func candidateParents(directory: String, floor: UInt64, byPath: Bool, parents: inout Set<String>) {
        guard let root = find(directory), nodes[root].count != 0 else { return }
        let duplicates = byPath ? sources[ActivityBucket.duplicateAllocationKey] : nil
        var deeper = Array(repeating: false, count: nodes.count)
        // Keep a zero-net ancestor whenever any descendant can qualify.
        // Only this one bucket's bitmap is resident during the pass.
        for index in (root..<nodes.count).reversed() {
            if index & 4095 == 0 && Task.isCancelled { return }
            let parent = nodes[index]
            guard parent.count != 0 else { continue }
            for child in parent.first..<(parent.first + parent.count) where deeper[child] ||
                (nodes[child].bytes + (duplicates?[child] ?? 0)).magnitude >= floor {
                deeper[index] = true
                break
            }
        }
        var stack = [(root, directory)]
        while let (i, path) = stack.popLast() {
            if Task.isCancelled { return }
            let row = nodes[i]
            for child in row.first..<(row.first + row.count) where deeper[child] {
                let name = spellings[child] ?? PathRules.join(path, component(child))
                parents.insert(name)
                stack.append((child, name))
            }
        }
    }

    // Include the by-path correction before filtering. Some duplicate-only
    // paths have no ordinary amount and hence no ordinary child marker.
    func project(_ selection: RapidProjection, byPath: Bool, _ accept: (String, String?, Int64, Bool) -> Void) {
        let directory = selection.directory
        guard let root = find(directory) else { return }
        let duplicates = byPath ? sources[ActivityBucket.duplicateAllocationKey] : nil
        accept(directory, nil, nodes[root].bytes + (duplicates?[root] ?? 0), nodes[root].flags & 4 != 0)
        var pending = [(root, directory)]
        while let (index, parent) = pending.popLast() {
            if Task.isCancelled { return }
            let row = nodes[index]
            for i in row.first..<(row.first + row.count) {
                if i & 4095 == 0 && Task.isCancelled { return }
                let n = nodes[i]
                let delta = n.bytes + (duplicates?[i] ?? 0)
                guard n.count != 0 || delta != 0 else { continue }
                let path = spellings[i] ?? PathRules.join(parent, component(i))
                let descend = n.count != 0 && selection.parents.contains(path)
                if delta != 0 || descend { accept(path, parent, delta, false) }
                if descend { pending.append((i, path)) }
            }
        }
    }
}

/// A bounded set of upper bounds on descendant changes. Build it while
/// validating a segment, when all the names and amounts are already decoded.
/// If it would occupy too much space, the exact scan remains available.
struct RapidHints: Sendable {
    // Covers the 100 MB preset over a week. Lower cutoffs use
    // the regular scan and still see contributions of any size.
    static let floor: UInt64 = 512 * 1024
    let parents: [(String, UInt64)]

    init?(_ tree: ActivitySegment.Tree) {
        let nodes = tree.nodes
        guard nodes.count >= 8192 else { return nil }
        let extras = tree.sources[ActivityBucket.duplicateAllocationKey]
        var largest = Array(repeating: UInt64(0), count: nodes.count)
        for i in nodes.indices.reversed() {
            let node = nodes[i]
            guard node.count > 0 else { continue }
            var maxDelta: UInt64 = 0
            for j in node.first..<(node.first + node.count) {
                let delta = nodes[j].bytes
                maxDelta = max(maxDelta, largest[j], delta.magnitude)
                if let extra = extras?[j] {
                    let (full, overflow) = delta.addingReportingOverflow(extra)
                    maxDelta = max(maxDelta, overflow ? UInt64.max : full.magnitude)
                }
            }
            largest[i] = maxDelta
        }
        var result = [(String, UInt64)]()
        // Keep overhead proportional to this segment, with an absolute
        // ceiling even for a wide, busy directory.
        let limit = min(160 * 1024, 2 * nodes.count)
        var size = 0
        var stack = [(0, "/")]
        while let (i, path) = stack.popLast() {
            let node = nodes[i]
            for j in node.first..<(node.first + node.count) where largest[j] >= Self.floor {
                let name = tree.spellings[j] ?? PathRules.join(path, tree.component(j))
                size += name.utf8.count + 64
                guard size <= limit else { return nil }
                result.append((name, largest[j]))
                stack.append((j, name))
            }
        }
        parents = result
    }
}
