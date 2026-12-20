import Foundation

/// A read-only observation of one prefix of the index queue. Never saved as
/// the FSEvents resume cursor. All mutations happen on the index queue.
final class MinuteWork {
    let target: UInt64
    let generation: UInt64
    let stream: UInt64
    var pending: Bool
    var deferredPaths: Set<String>
    private(set) var roots: Set<String>
    var failures = 0
    var coverageDenials = 0

    init(target: UInt64, generation: UInt64, stream: UInt64, pending: Bool, deferredPaths: Set<String>, roots: [String]) {
        self.target = target
        self.generation = generation
        self.stream = stream
        self.pending = pending
        self.deferredPaths = deferredPaths
        self.roots = Set(roots)
    }

    var finished: Bool { !pending && deferredPaths.isEmpty && roots.isEmpty }

    func includeExisting(_ paths: Set<String>, queued: Set<String>) {
        guard !queued.isEmpty else { return }
        for path in paths {
            var parent: String? = path
            while let item = parent {
                if queued.contains(item) { roots.insert(item); break }
                parent = PathRules.parentOfNormalizedPath(item)
            }
        }
    }

    // A newer ancestor can supersede a queued scan. Transfer the obligation
    // even when that ancestor was scheduled by a later unrelated batch.
    func enqueue(_ additions: Set<String>, active: String?, tracked: Set<String> = []) {
        for path in Array(roots) where ReconciliationPlanner.covers(path, roots: additions) {
            if path != active { roots.remove(path) }
            var parent: String? = path
            while let item = parent {
                if additions.contains(item) { roots.insert(item); break }
                parent = PathRules.parentOfNormalizedPath(item)
            }
        }
        roots.formUnion(additions.intersection(tracked))
    }

    func complete(_ path: String) -> Bool { roots.remove(path) != nil }
}
