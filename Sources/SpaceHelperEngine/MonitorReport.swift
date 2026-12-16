import Foundation
import SpaceHelperCore
import SpaceHelperProtocol

// A denied subtree may still have an old copy in the ordinary index. Replace
// its contribution exactly once, and hide all of its old file-level results.
package struct Overlay {
    package let values: [RestrictedRoot: TreeSize]
    private let boundaries: Set<String>
    private let ancestors: Set<String>

    package static func candidate(at path: String, in store: IndexStore, excluding exclusions: Set<String>) -> RestrictedRoot? {
        guard path != store.rootPath, PathRules.contains(path, under: store.rootPath), store.accessDenied(at: path),
              let item = store.deniedDirectory(at: path),
              !exclusions.contains(where: { PathRules.contains(path, under: $0) || PathRules.contains($0, under: path) })
        else { return nil }
        // Never query the retained descendants of an already denied parent.
        var parent = PathRules.parentOfNormalizedPath(path)
        while let p = parent {
            if store.accessDenied(at: p) { return nil }
            parent = PathRules.parentOfNormalizedPath(p)
        }
        return RestrictedRoot(path: path, inode: item.identity.fileID, device: item.identity.deviceID)
    }

    package static func candidates(in store: IndexStore, excluding exclusions: Set<String>) -> Set<RestrictedRoot> {
        Set(store.uncoveredPaths(under: store.rootPath).compactMap { candidate(at: $0, in: store, excluding: exclusions) })
    }

    package init(store: IndexStore, samples: [RestrictedRoot: TreeSize], excluding exclusions: Set<String> = [],
                 candidates: Set<RestrictedRoot>? = nil) {
        let eligible = candidates ?? Self.candidates(in: store, excluding: exclusions)
        values = samples.filter { tree, size in
            eligible.contains(tree) && size.bytes >= 0 && size.files >= 0
        }
        boundaries = Set(values.keys.map(\.path))
        var parents = Set<String>()
        for path in boundaries {
            var cursor: String? = path
            while let key = cursor, parents.insert(key).inserted {
                cursor = PathRules.parentOfNormalizedPath(key)
            }
        }
        ancestors = parents
    }

    // The daemon cannot identify hard links or clones shared across the
    // boundary. Only raw path accounting can be combined with the user index.
    package func adjusted(_ base: DirectoryTotals, at path: String, store: IndexStore) -> DirectoryTotals {
        let rollup = size(base, at: path, store: store)
        var result = base
        result.allocatedSize = rollup.bytes
        result.fileCount = rollup.files
        return result
    }

    package func rows(_ rows: [SearchResult], store: IndexStore) -> [SearchResult] {
        guard !values.isEmpty else { return rows }
        var hidden = [String: Bool]()
        func isHidden(_ parent: String) -> Bool {
            if let result = hidden[parent] { return result }
            var cursor: String? = parent
            while let key = cursor {
                if boundaries.contains(key) { hidden[parent] = true; return true }
                cursor = PathRules.parentOfNormalizedPath(key)
            }
            hidden[parent] = false
            return false
        }
        return rows.compactMap { row in
            if let parent = PathRules.parentOfNormalizedPath(row.id), isHidden(parent) { return nil }
            guard row.metadata.kind == .directory, ancestors.contains(row.id),
                  let base = row.totals ?? store.totals(at: row.id) else { return row }
            return SearchResult(metadata: row.metadata, totals: adjusted(base, at: row.id, store: store))
        }
    }

    func size(_ base: DirectoryTotals, at path: String, store: IndexStore) -> TreeSize {
        var bytes = base.allocatedSize
        var files = base.fileCount
        for (tree, measurement) in values where PathRules.contains(tree.path, under: path) {
            guard let denied = store.deniedDirectory(at: tree.path), denied.identity.fileID == tree.inode,
                  denied.identity.deviceID == tree.device else { continue }
            let old = denied.totals
            let (nextBytes, bytesOverflow) = bytes.addingReportingOverflow(measurement.bytes - old.allocatedSize)
            let (nextFiles, filesOverflow) = files.addingReportingOverflow(measurement.files - old.fileCount)
            guard !bytesOverflow, !filesOverflow, nextBytes >= 0, nextFiles >= 0 else { continue }
            bytes = nextBytes
            files = nextFiles
        }
        return TreeSize(bytes: bytes, files: files)
    }
}

extension MonitoringEngine {
    package func report(_ request: Request, samples: [SystemTree: TreeSize] = [:]) throws -> Report {
        let path = request.path.isEmpty ? root : request.path
        guard path.hasPrefix("/"), !path.utf8.contains(0), PathRules.normalize(path) == path,
              PathRules.contains(path, under: root), request.search.utf8.count <= 256 else { throw ServiceFailure.invalid }
        let status = controller.currentStatus()
        var report = Report()
        report.session = session
        report.recoveryCount = status.recoveryCount
        report.restoredIndex = restoredIndex
        report.checkpointCursor = status.checkpointEventID
        report.root = root
        report.directory = path
        report.pending = !status.eventQueueCaughtUp
        report.calibrating = status.isRebuilding
        report.issues = status.totalIssueCount
        let result = controller.withStore { store -> Bool in
            let denied = Set(store.uncoveredPaths(under: root).filter { store.accessDenied(at: $0) })
            func hidden(_ item: String, includingSelf: Bool) -> Bool {
                var current = includingSelf ? item : PathRules.parent(of: item)
                while let key = current {
                    if denied.contains(key) { return true }
                    current = PathRules.parent(of: key)
                }
                return false
            }
            guard !hidden(path, includingSelf: true), let totals = store.totals(at: path) else { return false }
            let eligible = Overlay.candidates(in: store, excluding: [])
            var pilot = [RestrictedRoot: TreeSize]()
            for root in eligible {
                if let tree = SystemTree.byPath[root.path] { pilot[root] = samples[tree] }
            }
            let overlay = Overlay(store: store, samples: pilot, candidates: eligible)
            report.supplements = overlay.values.keys.compactMap { SystemTree.byPath[$0.path] }.sorted { $0.rawValue < $1.rawValue }
            report.total = overlay.size(totals, at: path, store: store)
            report.cursor = store.lastEventID
            let browsing = request.search.isEmpty
            let matches = browsing ? store.directoryContents(at: path) : store.search(request.search, limit: 201)
            var rows = matches.compactMap { match -> Entry? in
                let file = match.metadata
                if !browsing && hidden(file.path, includingSelf: false) { return nil }
                let isDirectory = file.kind == .directory
                // Search rows may carry an empty directory rollup even for a regular file.
                let base = isDirectory ? (match.totals ?? .zero) : DirectoryTotals.file(file)
                let size = overlay.size(base, at: file.path, store: store)
                let supplemented = overlay.values.keys.contains { $0.path == file.path }
                return Entry(path: file.path, directory: isDirectory && !denied.contains(file.path),
                             size: size, restricted: denied.contains(file.path), supplemented: supplemented)
            }
            if browsing {
                rows.sort { $0.size.bytes == $1.size.bytes ? $0.path < $1.path : $0.size.bytes > $1.size.bytes }
            }
            report.truncated = rows.count > 200
            report.entries = Array(rows.prefix(200))
            return true
        }
        guard result else { throw ServiceFailure.invalid }
        let now = Date()
        let changes = activity.report(directory: root, interval: 3600, now: now, includeTrend: false)
        let recent = activity.report(directory: root, interval: 60, now: now)
        report.bytesPerSecond = recent.rootRate
        report.historyGap = changes.gap
        report.recentTrend = Dictionary(uniqueKeysWithValues: (recent.trend?.points ?? []).map {
            (Int($0.date.timeIntervalSince1970), $0.deltaBytes)
        })
        report.sessionBytes = changes.rootSession
        report.hourlyBytes = changes.net
        return report
    }
}
