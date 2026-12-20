import CoreServices
import Foundation

struct EventJournal {
    static let defaultLimit = 4_096
    static let deepReplayLimit = 16_384

    struct Batch {
        var events: [FileSystemEvent] = []
        // Filtered events advance the stream without triggering path reconciliation.
        var filteredThrough: UInt64 = 0
        var earlierSliceFailed = false
    }

    private let rootPath: String
    private let rootPrefix: String?
    private let limit: Int
    private let prefersDescendantScopes: Bool
    private var eventsByPath: [String: FileSystemEvent] = [:]
    private(set) var slicingRemovals = false
    var earlierSliceFailed = false
    private var uncertaintyEvent: FileSystemEvent?
    private var historyDoneEvent: FileSystemEvent?
    private var oldestEventDate: Date?
    private(set) var latestEventID: UInt64 = 0
    private var filteredThrough: UInt64 = 0
    private(set) var didPrune = false
    private(set) var peakPathCount = 0
    private(set) var receivedRootScanHint = false
    private(set) var promotedRootToDeepScan = false

    init(rootPath: String, limit: Int = EventJournal.defaultLimit, pathsAreScoped: Bool = false,
         prefersDescendantScopes: Bool = false) {
        self.rootPath = PathRules.normalize(rootPath)
        rootPrefix = !pathsAreScoped && self.rootPath != "/" ? self.rootPath + "/" : nil
        self.limit = max(1, limit)
        self.prefersDescendantScopes = prefersDescendantScopes
    }

    static func deepReplay(at root: String) -> EventJournal {
        // This buffer can span an entire background scan. Preserve more exact
        // events before coalescing, then keep the active root as a last resort.
        EventJournal(rootPath: root, limit: deepReplayLimit, prefersDescendantScopes: true)
    }

    var receivedThrough: UInt64 { max(latestEventID, filteredThrough) }

    var isEmpty: Bool {
        eventsByPath.isEmpty && uncertaintyEvent == nil && historyDoneEvent == nil && filteredThrough == 0
    }

    var count: Int {
        eventsByPath.count + (uncertaintyEvent == nil ? 0 : 1) + (historyDoneEvent == nil ? 0 : 1)
    }

    func hasWork(through cursor: UInt64) -> Bool {
        eventsByPath.values.contains { $0.firstEventID <= cursor } ||
            uncertaintyEvent.map { $0.firstEventID <= cursor } == true ||
            historyDoneEvent.map { $0.firstEventID <= cursor } == true
    }

    var containsUncertainty: Bool {
        uncertaintyEvent != nil
    }

    var oldestEventAgeMilliseconds: Double {
        oldestEventDate.map { max(0, Date().timeIntervalSince($0) * 1000) } ?? 0
    }

    var events: [FileSystemEvent] {
        var result = eventsByPath.values.sorted { $0.path < $1.path }
        if let uncertaintyEvent {
            result.insert(uncertaintyEvent, at: 0)
        }
        if let historyDoneEvent {
            result.append(historyDoneEvent)
        }
        guard let first = result.first, !result.contains(where: { $0.eventID == latestEventID }) else { return result }
        result[0] = FileSystemEvent(path: first.path, flags: first.flags, eventID: latestEventID, firstEventID: first.firstEventID)
        return result
    }

    // Path events have already been normalized and filtered for the monitor.
    // A subtree journal can still receive paths outside its own root.
    @discardableResult
    mutating func append(contentsOf incoming: [FileSystemEvent], filteredThrough: UInt64 = 0) -> Bool {
        merge(incoming, filteredThrough: filteredThrough)
        guard eventsByPath.count > limit else { return false }
        if containsUncertainty {
            eventsByPath.removeAll(keepingCapacity: true)
        } else {
            compactToLimit()
        }
        didPrune = true
        return true
    }

    // Keep mixed callbacks, stream loss and history fences atomic. Only pure
    // removals can yield between slices without separating the two sides of a move.
    mutating func appendLive(contentsOf incoming: [FileSystemEvent], filteredThrough: UInt64,
                             allowRemovalSlices: Bool = false) -> Batch? {
        merge(incoming, filteredThrough: filteredThrough)
        guard eventsByPath.count > limit else { return nil }
        if containsUncertainty { eventsByPath.removeAll(keepingCapacity: true) }
        let removed = UInt32(kFSEventStreamEventFlagItemRemoved)
        let allowed = removed | UInt32(kFSEventStreamEventFlagItemIsDir | kFSEventStreamEventFlagItemIsFile |
                                        kFSEventStreamEventFlagItemIsSymlink | kFSEventStreamEventFlagOwnEvent)
        // Under sustained pressure drain the backlog before accepting a second
        // oversized callback, rather than growing an unbounded queue.
        slicingRemovals = allowRemovalSlices && !slicingRemovals && historyDoneEvent == nil && !containsUncertainty
            && eventsByPath.values.allSatisfy { $0.flags & removed != 0 && $0.flags & ~allowed == 0 }
        return drainLive()
    }

    mutating func drainLive() -> Batch {
        guard slicingRemovals, eventsByPath.count > 512 else { return drain() }
        // Retaining work in this journal keeps the existing cursor, save and
        // recovery fences active. Only the final drain carries filteredThrough.
        let slice = Array(eventsByPath.values.prefix(512))
        for event in slice { eventsByPath.removeValue(forKey: event.path) }
        return Batch(events: slice, earlierSliceFailed: earlierSliceFailed)
    }

    private mutating func merge(_ incoming: [FileSystemEvent], filteredThrough: UInt64) {
        self.filteredThrough = max(self.filteredThrough, filteredThrough)
        if !incoming.isEmpty || filteredThrough > 0 {
            let now = Date()
            oldestEventDate = min(oldestEventDate ?? now, now)
        }
        for event in incoming {
            if event.uncertaintyFlags != 0 {
                latestEventID = max(latestEventID, event.eventID)
                uncertaintyEvent = FileSystemEvent(
                    path: rootPath,
                    flags: (uncertaintyEvent?.flags ?? 0) | event.uncertaintyFlags | UInt32(kFSEventStreamEventFlagMustScanSubDirs),
                    eventID: latestEventID,
                    firstEventID: min(uncertaintyEvent?.firstEventID ?? event.firstEventID, event.firstEventID)
                )
                continue
            }
            if event.flags & UInt32(kFSEventStreamEventFlagHistoryDone) != 0 {
                latestEventID = max(latestEventID, event.eventID)
                historyDoneEvent = event
                continue
            }
            let path = event.path
            if let rootPrefix, path != rootPath, !path.hasPrefix(rootPrefix) { continue }
            if path == rootPath, event.flags & UInt32(kFSEventStreamEventFlagMustScanSubDirs) != 0 {
                receivedRootScanHint = true
            }
            latestEventID = max(latestEventID, event.eventID)
            if let existing = eventsByPath[path] {
                eventsByPath[path] = FileSystemEvent(
                    path: path,
                    flags: existing.flags | event.flags,
                    eventID: max(existing.eventID, event.eventID),
                    firstEventID: min(existing.firstEventID, event.firstEventID)
                )
            } else {
                eventsByPath[path] = event
            }
        }
        peakPathCount = max(peakPathCount, eventsByPath.count)
    }

    private mutating func compactToLimit() {
        let mustScan = UInt32(kFSEventStreamEventFlagMustScanSubDirs)
        let leafFlags = UInt32(kFSEventStreamEventFlagItemIsFile | kFSEventStreamEventFlagItemIsSymlink)
        let target = max(1, limit - limit / 8)
        while eventsByPath.count > limit {
            let covered = Set(eventsByPath.values.filter { $0.flags & mustScan != 0 }.map(\.path))
            var coverageByParent: [String: Bool] = [:]
            func isCovered(_ path: String) -> Bool {
                if let cached = coverageByParent[path] { return cached }
                let result = covered.contains(path) || (path != rootPath && PathRules.parentOfNormalizedPath(path).map(isCovered) == true)
                coverageByParent[path] = result
                return result
            }
            var groups: [String: [FileSystemEvent]] = [:]
            for event in eventsByPath.values where event.path != rootPath {
                let parent = PathRules.parentOfNormalizedPath(event.path) ?? rootPath
                if !covered.isEmpty && isCovered(parent) {
                    var ancestor: String? = parent
                    while let key = ancestor {
                        if let owner = eventsByPath[key], covered.contains(key) {
                            eventsByPath[key] = FileSystemEvent(path: key, flags: owner.flags, eventID: max(owner.eventID, event.eventID),
                                                                firstEventID: min(owner.firstEventID, event.firstEventID))
                            break
                        }
                        ancestor = key == rootPath ? nil : PathRules.parentOfNormalizedPath(key)
                    }
                    eventsByPath.removeValue(forKey: event.path)
                } else {
                    groups[parent, default: []].append(event)
                }
            }
            if eventsByPath.count <= limit { return }

            // An active subtree scan is much more expensive to repeat than a
            // follow-up beneath it. Compact deeper groups before considering
            // the scan root itself, even if that takes more than one pass.
            let eligible = prefersDescendantScopes && groups.keys.contains(where: { $0 != rootPath })
                ? groups.keys.filter { $0 != rootPath } : Array(groups.keys)
            var candidates: [(path: String, count: Int, length: Int)] = eligible.compactMap { path in
                let siblings = groups[path]!
                return siblings.count > 1 ? (path: path, count: siblings.count, length: path.count) : nil
            }
            candidates.sort {
                $0.count == $1.count ? $0.length > $1.length : $0.count > $1.count
            }
            var parents = candidates.map(\.path)
            if parents.isEmpty {
                // Disjoint branches must eventually meet. Advance the deepest
                // ones first so an unrelated shallow scope need not become "/".
                let depths = eligible.map { ($0, $0 == "/" ? 0 : $0.utf8.filter { $0 == 47 }.count) }
                let deepest = depths.map(\.1).max()
                parents = depths.filter { $0.1 == deepest }.map(\.0)
            }
            var projected = eventsByPath.count
            var promoted: [FileSystemEvent] = []
            for path in parents {
                let siblings = groups[path]!
                for event in siblings { eventsByPath.removeValue(forKey: event.path) }
                let onlyLeaves = siblings.allSatisfy { $0.flags & (mustScan | UInt32(kFSEventStreamEventFlagItemIsDir)) == 0 && $0.flags & leafFlags != 0 }
                if path == rootPath, !onlyLeaves { promotedRootToDeepScan = true }
                promoted.append(FileSystemEvent(path: path, flags: onlyLeaves ? 0 : mustScan, eventID: siblings.map(\.eventID).max()!, firstEventID: siblings.map(\.firstEventID).min()!))
                projected -= siblings.count - 1
                if projected <= target { break }
            }
            for event in promoted {
                let existing = eventsByPath[event.path]
                // The promoted entry covers a directory listing. A stale file
                // kind at the same path must not make a later pass treat it as
                // a leaf, but the original structural flags still matter.
                let existingFlags = (existing?.flags ?? 0) & ~leafFlags
                eventsByPath[event.path] = FileSystemEvent(path: event.path, flags: event.flags | existingFlags,
                    eventID: max(existing?.eventID ?? 0, event.eventID),
                    firstEventID: min(existing?.firstEventID ?? event.firstEventID, event.firstEventID))
            }
        }
    }

    mutating func drain() -> Batch {
        let result = Batch(events: events, filteredThrough: filteredThrough, earlierSliceFailed: earlierSliceFailed)
        removeAll()
        return result
    }

    mutating func removeAll() {
        eventsByPath.removeAll(keepingCapacity: true)
        uncertaintyEvent = nil
        historyDoneEvent = nil
        oldestEventDate = nil
        latestEventID = 0
        filteredThrough = 0
        didPrune = false
        peakPathCount = 0
        receivedRootScanHint = false
        promotedRootToDeepScan = false
        slicingRemovals = false
        earlierSliceFailed = false
    }

}
