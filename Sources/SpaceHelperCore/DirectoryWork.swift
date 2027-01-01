import Darwin
import Foundation

final class ScanFocus: @unchecked Sendable {
    private let lock = NSLock()
    private var path: String?
    func select(_ value: String?) { lock.withLock { path = value } }
    func current() -> String? { lock.withLock { path } }
}

struct ScanDirectory: Sendable {
    let path: String
    let identity: FileIdentity
    let flags: UInt32
    // The offset within a batch becomes an absolute row when enqueued.
    var row: UInt32
}

/// Workers publish a parent batch before exposing any of its children to this queue.
final class DirectoryWork: @unchecked Sendable {
    private let condition = NSCondition()
    private let device: Int32
    private let focus: ScanFocus?
    private var selected: String?
    private static let localCapacity = 64
    private var local: [[ScanDirectory]]
    private var waiters = 0
    // All admitted directories are on the root device.
    private var visitedInodes: DirectoryInodes
    private var pending: [ScanDirectory]
    private var priority: [ScanDirectory] = []
    private var active = 0
    private(set) var visitedCount = 0
    private(set) var issues: [ScanIssue] = []

    init(root: FileMetadata, focus: ScanFocus?, estimatedDirectories: Int = 0, workers: Int) {
        pending = [ScanDirectory(path: root.path, identity: root.identity, flags: root.flags, row: 0)]
        visitedInodes = DirectoryInodes(estimatedCount: estimatedDirectories)
        device = root.identity.deviceID
        self.focus = focus
        // Keep a small part of each subtree on the reader that found it.
        // Focused and serial scans take every task from the shared queues.
        local = focus == nil && workers > 1 ? Array(repeating: [], count: workers) : []
        _ = visitedInodes.insert(root.identity.fileID)
    }

    // Called after the root finishes and before the child workers start.
    // Only directories admitted by add() are eligible for grouped reads.
    func pendingChildren() -> [ScanDirectory] {
        condition.lock()
        defer { condition.unlock() }
        return pending + priority + local.flatMap { $0 }
    }

    func take(worker: Int) -> ScanDirectory? {
        condition.lock()
        defer { condition.unlock() }
        return takeLocked(worker: worker)
    }

    private func takeLocked(worker: Int) -> ScanDirectory? {
        while true {
            if let focus {
                let path = focus.current()
                if path != selected {
                    selected = path
                    pending.append(contentsOf: priority)
                    priority.removeAll()
                    if let path {
                        pending.removeAll { item in
                            guard PathRules.contains(item.path, under: path) else { return false }
                            priority.append(item)
                            return true
                        }
                    }
                }
            }
            if let item = priority.popLast() ?? takePending(worker: worker) {
                active += 1
                visitedCount += 1
                return item
            }
            if active == 0 { return nil }
            waiters += 1
            condition.wait()
            waiters -= 1
        }
    }

    private func takePending(worker: Int) -> ScanDirectory? {
        if !local.isEmpty, let task = local[worker].popLast() { return task }
        if let task = pending.popLast() { return task }
        guard !local.isEmpty,
              let donor = local.indices.max(by: { local[$0].count < local[$1].count }),
              !local[donor].isEmpty else { return nil }
        return local[donor].removeFirst()
    }

    func add(_ children: [ScanDirectory], firstRow: UInt32, worker: Int) {
        guard !children.isEmpty else { return }
        condition.lock()
        defer { condition.unlock() }
        var added = 0
        for var child in children.reversed() where child.flags & UInt32(SF_DATALESS) == 0 &&
                child.identity.deviceID == device && visitedInodes.insert(child.identity.fileID) {
            child.row += firstRow
            if let selected, PathRules.contains(child.path, under: selected) { priority.append(child) }
            else if !local.isEmpty {
                if local[worker].count == Self.localCapacity {
                    pending.append(local[worker].removeFirst())
                }
                local[worker].append(child)
            } else { pending.append(child) }
            added += 1
        }
        if added > 0 && waiters > 0 { condition.broadcast() }
    }

    func finish(_ issue: ScanIssue?, takingNext: Bool, worker: Int) -> ScanDirectory? {
        condition.lock()
        defer { condition.unlock() }
        if let issue { issues.append(issue) }
        active -= 1
        if active == 0 { condition.broadcast() }
        return takingNext ? takeLocked(worker: worker) : nil
    }
}
