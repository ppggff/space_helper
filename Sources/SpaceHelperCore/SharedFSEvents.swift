import CoreServices
import Foundation

/// One live stream for a fixed collection of non-overlapping, signed paths.
/// The owner verifies root identity on every measurement. WatchRoot would
/// allocate a kqueue and parent descriptors for each path in the stream.
package final class SharedFSEvents {
    typealias Handler = ([FileSystemEvent]) -> Void
    private let roots: Set<String>
    private let lifecycle = NSLock()
    private let routes = NSLock()
    private var registrations = [String: (UUID, Handler)]()
    private var generation = UUID()
    private var stream: FSEventsWatcher?

    package init(roots: [String]) {
        self.roots = Set(roots)
    }

    package var streamCount: Int { lifecycle.withLock { stream == nil ? 0 : 1 } }

    func subscription(_ root: String, handler: @escaping Handler) -> Subscription {
        Subscription(hub: self, root: root, handler: handler)
    }

    private func attach(_ root: String, id: UUID, handler: @escaping Handler) -> Bool {
        lifecycle.lock()
        defer { lifecycle.unlock() }
        guard roots.contains(root), root != "/", root.hasPrefix("/"), PathRules.normalize(root) == root else { return false }
        let token = routes.withLock { () -> UUID? in
            guard registrations[root] == nil else { return nil }
            registrations[root] = (id, handler)
            return generation
        }
        guard let token else { return false }
        if stream != nil { return true }
        let next = FSEventsWatcher(paths: roots.sorted(), sinceWhen: UInt64(kFSEventStreamEventIdSinceNow),
                                   latency: FSEventsWatcher.defaultLatency, watchRoots: false) { [weak self] events in
            self?.receive(events, generation: token)
        }
        guard next.start() else {
            routes.withLock { registrations[root] = nil; generation = UUID() }
            return false
        }
        stream = next
        return true
    }

    private func detach(_ root: String, id: UUID) {
        lifecycle.lock()
        defer { lifecycle.unlock() }
        let last = routes.withLock {
            guard registrations[root]?.0 == id else { return false }
            registrations[root] = nil
            guard registrations.isEmpty else { return false }
            generation = UUID()
            return true
        }
        if last { stream?.stop(); stream = nil }
    }

    private func receive(_ events: [FileSystemEvent], generation token: UUID) {
        let targets = routes.withLock { token == generation ? registrations : [:] }
        guard !targets.isEmpty else { return }
        let batches = Self.route(events, roots: Set(targets.keys))
        // The controller also checks its stream generation after enqueue.
        for (root, batch) in batches { targets[root]?.1(batch) }
    }

    package static func route(_ events: [FileSystemEvent], roots: Set<String>, includeAncestors: Bool = false) -> [String: [FileSystemEvent]] {
        var result = [String: [FileSystemEvent]]()
        for event in events {
            let path = PathRules.canonicalEventPath(PathRules.normalize(event.path), under: "/")
            if event.uncertaintyFlags != 0 {
                // Lost events may span unrelated roots. Never pass names from
                // another tree when asking the controllers to recover.
                for root in roots {
                    result[root, default: []].append(.init(path: root, flags: event.flags, eventID: event.eventID))
                }
                continue
            }
            var cursor = path
            while true {
                if roots.contains(cursor) {
                    result[cursor, default: []].append(.init(path: path, flags: event.flags, eventID: event.eventID))
                    if !includeAncestors { break }
                }
                guard let parent = PathRules.parentOfNormalizedPath(cursor) else { break }
                cursor = parent
            }
            if event.flags & UInt32(kFSEventStreamEventFlagMustScanSubDirs) != 0 {
                for root in roots where root != path && PathRules.contains(root, under: path) {
                    result[root, default: []].append(.init(path: root, flags: event.flags, eventID: event.eventID))
                }
            }
        }
        return result
    }

    final class Subscription: FileSystemWatching {
        private let hub: SharedFSEvents
        private let root: String
        private let handler: Handler
        private let id = UUID()
        private let lock = NSLock()
        private var latest: UInt64 = 0
        var latestEventID: UInt64 { lock.withLock { latest } }

        init(hub: SharedFSEvents, root: String, handler: @escaping Handler) {
            self.hub = hub
            self.root = root
            self.handler = handler
        }

        func start() -> Bool {
            hub.attach(root, id: id) { [weak self] events in
                guard let self else { return }
                self.lock.withLock { self.latest = max(self.latest, events.map(\.eventID).max() ?? 0) }
                self.handler(events)
            }
        }

        func stop() { hub.detach(root, id: id) }
        func flushPendingEvents() { hub.lifecycle.withLock { hub.stream?.flushPendingEvents() } }
    }
}
