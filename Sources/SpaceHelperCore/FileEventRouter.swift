import CoreServices
import Foundation

/// Splits one volume-wide event batch by measured root. Roots may be nested:
/// an event is delivered to every root that contains it.
package enum FileEventRouter {
    package static func route(_ events: [FileSystemEvent], roots: Set<String>) -> [String: [FileSystemEvent]] {
        var result = [String: [FileSystemEvent]]()
        for event in events {
            let path = PathRules.canonicalEventPath(PathRules.normalize(event.path), under: "/")
            if event.uncertaintyFlags != 0 {
                // Lost events may span unrelated roots. Never pass names from
                // another tree when asking a root to rebuild.
                for root in roots {
                    result[root, default: []].append(.init(path: root, flags: event.flags, eventID: event.eventID))
                }
                continue
            }
            var cursor = path
            while true {
                if roots.contains(cursor) {
                    result[cursor, default: []].append(.init(path: path, flags: event.flags, eventID: event.eventID))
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
}
