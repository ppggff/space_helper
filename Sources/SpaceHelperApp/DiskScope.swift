import Foundation
import SpaceHelperCore
import SpaceHelperProtocol

/// Why the amounts of a disk are not part of a total.
enum UncountedReason: Hashable {
    case notConnected, notScanned
    /// For a time in the past.
    case notMonitoredYet, notConnectedThen, interrupted, unreadable

    var label: String.LocalizationValue {
        switch self {
        case .notConnected: "未连接"
        case .notScanned: "尚未扫描完"
        case .notMonitoredYet: "那时还没开始监控"
        case .notConnectedThen: "那时没接上"
        case .interrupted: "记录有中断，无法推算"
        case .unreadable: "暂时无法读取"
        }
    }
}

struct UncountedDisk: Hashable {
    let name: String
    let reason: UncountedReason

    static func note(_ disks: [UncountedDisk], in language: InterfaceLanguage) -> String? {
        guard !disks.isEmpty else { return nil }
        let names = disks.map { language.text("\($0.name)（\(language.text($0.reason.label))）") }.joined(separator: language.text("、"))
        return language.text("未计入：\(names)")
    }
}

/// Resolved independently for the requested folder and the last page that has finished loading.
@MainActor struct PageDisks {
    let own: DiskReading
    let others: [DiskReading]
    let counting: DiskScope
    /// After an eject the same path may be an ordinary folder on the enclosing disk.
    let locationDisk: DiskReading
    let owners: [DiskReading]

    var identity: [String] {
        // Include even a disconnected owner. Clearing its history must invalidate
        // a historical folder currently read from it.
        let sources = owners.flatMap { disk -> [String] in
            guard let model = disk.model else { return [disk.historyKey] }
            return [disk.historyKey, String(describing: ObjectIdentifier(model))] + model.trendIdentity
        }
        return ([own] + others).map(\.historyKey) + counting.identity + sources
    }

    func showingOwner(_ id: String?) -> Self {
        guard let id else { return self }
        var scope = counting
        if id == locationDisk.id {
            scope.holder = nil
            return Self(own: locationDisk, others: others, counting: scope, locationDisk: locationDisk, owners: owners)
        }
        guard let owner = owners.first(where: { $0.id == id }) else { return self }
        scope.holder = owner.model
        let reading = DiskReading(name: owner.name, path: owner.path, volumeUUID: owner.volumeUUID,
                                  history: owner.history, included: nil, model: owner.model, ownDiskAway: owner.isAway)
        return Self(own: reading, others: others, counting: scope, locationDisk: locationDisk, owners: owners)
    }

    /// The live disk at a reused path need not be the one on a historical page.
    /// If two volumes could own the folder, don't expose either one's contents.
    func forHistory(_ selection: TimelineSelection) async -> Self? {
        guard !owners.isEmpty else { return self }
        let time = switch selection {
        case .point(let at): at
        case .range(let range): range.upperBound
        }
        let mounts = Dictionary(grouping: owners, by: \.path)
        let window = counting.model.mergedPages.slots.window(.seconds(10))
        // Each mount point is a prefix of the folder. Work from the deepest one out.
        for path in mounts.keys.sorted(by: >) {
            var found: DiskReading?
            let candidates = mounts[path] ?? []
            guard let replies = try? await window.read(candidates, key: { $0.volumeUUID }, operation: {
                await counting.connections($0.volumeUUID)
            }) else { return nil }
            for (disk, entries) in zip(candidates, replies) {
                guard !Task.isCancelled, let connected = DiskConnection.wasConnected(in: entries, at: time) else { return nil }
                if connected {
                    guard found == nil, disk.model != nil else { return nil }
                    found = disk
                }
            }
            if let found { return showingOwner(found.id) }
        }
        return showingOwner(locationDisk.id)
    }
}

/// Which disks the page of a location counts. Merging only adds what each disk has recorded.
@MainActor
struct DiskScope {
    let model: IndexViewModel
    /// The disk answering for this folder, independently of the selected location.
    var holder: IndexViewModel?
    private let others: [DiskReading]
    /// Monitored disks below the open folder, also the ones that are away.
    let mergeable: [DiskReading]
    let connections: @MainActor (String) async -> [DiskConnection]

    init(model: IndexViewModel, others: [DiskReading], connections: @escaping @MainActor (String) async -> [DiskConnection] = { _ in [] }) {
        self.model = model
        self.others = others
        mergeable = others.filter { $0.included?.exception == nil && $0.included != nil }
        self.connections = connections
    }

    var isOffered: Bool { !mergeable.isEmpty }
    var isMerged: Bool { isOffered && model.includesOtherDisks }

    private static func reason(_ disk: DiskReading) -> UncountedReason? {
        if disk.isAway { return .notConnected }
        guard let model = disk.model, model.rootPath == disk.path, model.availability == .connected,
              model.recordsCount > 0, !model.isScanningFirstIndex else { return .notScanned }
        return nil
    }

    /// The disks that count now.
    var counted: [DiskReading] { isMerged ? mergeable.filter { Self.reason($0) == nil } : [] }
    var uncounted: [UncountedDisk] {
        isMerged ? mergeable.compactMap { disk in Self.reason(disk).map { UncountedDisk(name: disk.name, reason: $0) } } : []
    }

    /// Changes with the disks that count, for queries that have to run again.
    var identity: [String] {
        guard isMerged else { return [] }
        return ["merged"] + mergeable.flatMap { disk in
            let owner = disk.model.map { String(describing: ObjectIdentifier($0)) } ?? ""
            return [disk.historyKey, owner, String(Self.reason(disk) == nil)] + (disk.model?.trendIdentity ?? [])
        }
    }

    func disk(holding path: String) -> DiskReading? { mergeable.last { !$0.isAway && PathRules.contains(path, under: $0.path) } }

    // MARK: - Current values

    func totals(_ own: DirectoryTotals?) -> DirectoryTotals? {
        own.map { counted.reduce($0) { $0 + ($1.model?.totals ?? .zero) } }
    }

    /// Nil until the change of every disk is known.
    private var reports: [DiskSummary]? {
        let known = counted.compactMap { $0.model?.diskSummary }
        return known.count == counted.count ? known : nil
    }

    var changeAvailable: Bool { reports != nil }
    var change: Int64 { model.intervalChangeBytes + (reports ?? []).reduce(0) { $0 + $1.net } }
    var rate: Double { model.directoryRatePerSecond + (reports ?? []).reduce(0) { $0 + $1.rate } }
    private var missingSince: Date? {
        guard isMerged else { return nil }
        return mergeable.filter(\.isAway).compactMap { $0.model?.stoppedAt }.min()
    }
    var hasReplay: Bool { model.activityReplayed || (reports ?? []).contains(where: \.replayed) }
    var hasGap: Bool { model.activityGap || missingSince != nil || (reports ?? []).contains(where: \.gap) }
    var isIncomplete: Bool { model.pastCoverageIncomplete || (reports ?? []).contains(where: \.incomplete) }
    var isLimited: Bool { model.activityLimited || (reports ?? []).contains(where: \.limited) }
    var correction: Int64 { model.activityCorrection + (reports ?? []).reduce(0) { $0 + $1.correction } }
    var sources: [String: Int64] {
        (reports ?? []).reduce(model.activitySources) { $0.merging($1.sources, uniquingKeysWith: +) }
    }

    var trend: ActivityTrend? {
        guard let reports else { return nil }
        let own = model.directoryTrend
        return .sum([(own, own?.from ?? .distantPast)] + reports.map { ($0.trend, $0.from) }, missingSince: missingSince)
    }

    /// A disk contributes to the immediate child on the way to its mount.
    var changes: [String: Int64] {
        var result = model.directoryChanges
        for disk in counted {
            guard let child = PathRules.child(toward: disk.path, in: model.currentDirectoryPath),
                  let delta = disk.model?.summaryChangeBytes else { continue }
            result[child, default: 0] += delta
        }
        return result
    }

    /// Only mounted volumes appear as drives. After an eject an ordinary directory
    /// may occupy the very same path, even if several disks have used it before.
    var mounts: [String: DiskReading] {
        let direct = others.filter { !$0.isAway && PathRules.parent(of: $0.path) == model.currentDirectoryPath }
        return Dictionary(direct.map { ($0.path, $0) }, uniquingKeysWith: { first, _ in first })
    }

    /// The map only shows sizes included in the folder's total.
    func rows(_ own: [SearchResult]) -> [SearchResult] {
        projectedRows(own, mounts: [:])
    }

    /// The list also lets the user enter a direct mount when counting only this disk.
    /// Sort the resulting rows by the same values that are drawn in the columns.
    func listing() -> (rows: [SearchResult], changes: [String: Int64], mounts: [String: DiskReading]) {
        let direct = mounts
        guard !direct.isEmpty || !counted.isEmpty else { return (model.tableResults, model.directoryChanges, [:]) }
        var deltas = changes
        for (path, disk) in direct where !isMerged {
            deltas[path] = disk.model?.summaryChangeBytes
        }
        let rows = projectedRows(model.results, mounts: direct)
        return (model.orderedRows(rows, changes: deltas), deltas, direct)
    }

    private func projectedRows(_ own: [SearchResult], mounts: [String: DiskReading]) -> [SearchResult] {
        var additions = [String: DirectoryTotals]()
        var replaced = Set(mounts.keys)
        for disk in counted {
            guard let child = PathRules.child(toward: disk.path, in: model.currentDirectoryPath),
                  let totals = disk.model?.totals else { continue }
            if child == disk.path { replaced.insert(child) }
            additions[child] = (additions[child] ?? .zero) + totals
        }
        if !isMerged {
            for (path, disk) in mounts {
                if Self.reason(disk) == nil { additions[path] = disk.model?.totals }
            }
        }
        var pending = replaced.union(additions.keys)
        guard !pending.isEmpty else { return own }
        var result = own.map { row in
            guard pending.remove(row.id) != nil else { return row }
            let extra = additions[row.id]
            let totals = replaced.contains(row.id) ? extra : (row.totals ?? .zero) + (extra ?? .zero)
            let folder = row.metadata.kind == .directory ? row.metadata : FileMetadata(folder: row.id)
            return SearchResult(metadata: folder, totals: totals)
        }
        for path in pending { result.append(SearchResult(metadata: FileMetadata(folder: path), totals: additions[path])) }
        return result
    }

    // MARK: - Queries

    var queries: any DirectoryQueries {
        let byPath = model.changesByPath, now = Date()
        let own = (holder ?? model).queries(byPath: byPath)
        guard isMerged else { return own }
        func part(_ disk: DiskReading) -> MergedDirectoryQueries.Disk? {
            disk.model.map {
                .init(path: disk.path, volumeUUID: disk.volumeUUID, name: disk.name, queries: $0.queries(byPath: byPath),
                      size: Self.reason(disk) == nil ? $0.totals.allocatedSize : nil,
                      earliest: $0.trendHistoryStart(now: now), lastReading: disk.isAway ? $0.stoppedAt : nil,
                      estimatedSize: $0.totals.uniqueAllocatedSize)
            }
        }
        return MergedDirectoryQueries(own: own, disks: mergeable.compactMap(part), pages: model.mergedPages,
                                      primaryKey: (holder ?? model).diskReadKey, connections: connections)
    }
}

extension FileMetadata {
    /// Stands for a folder with the results of another index.
    fileprivate init(folder path: String) {
        self.init(path: path, identity: .init(deviceID: 0, fileID: 0), physicalDeviceID: 0, kind: .directory, logicalSize: 0,
                  allocatedSize: 0, dataAllocatedSize: 0, linkCount: 1, cloneID: nil, cloneReferenceCount: 1, flags: 0,
                  extendedFlags: 0, modificationSeconds: 0, modificationNanoseconds: 0)
    }
}

/// The parts of a merged page in the past, by the ID of its analysis.
@MainActor final class MergedPages {
    let slots: DiskReadSlots

    init(slots: DiskReadSlots? = nil) { self.slots = slots ?? DiskReadSlots() }
    struct Part {
        let snapshot: UUID
        let size: Int64?
        let net: Int64
    }
    struct Entry {
        let id: UUID
        let parts: [String: Part]
        let uncounted: [UncountedDisk]
        // Point-in-time pages can contribute a size without a change token.
        var contributingVolumes = Set<String>()
        /// The enclosing index's share of the folders on the way to the mounts.
        var sizes: [String: Int64] = [:]
    }
    private var entries = [Entry]()

    func insert(_ entry: Entry) {
        if entries.count == 4 { entries.removeFirst() }
        entries.append(entry)
    }

    func release(_ id: UUID) { entries.removeAll { $0.id == id } }

    subscript(id: UUID?) -> Entry? { entries.last { $0.id == id } }
}

/// Asks each disk by itself and adds the answers. A folder on one of the disks is answered by that disk.
@MainActor struct MergedDirectoryQueries: DirectoryQueries {
    struct Disk {
        let path: String
        let volumeUUID: String
        let name: String
        let queries: any DirectoryQueries
        /// Nil if the disk does not count now.
        let size: Int64?
        let earliest: Date?
        /// The time of the stored results of a disk that is away.
        let lastReading: Date?
        var estimatedSize: Int64?
    }

    let own: any DirectoryQueries
    let disks: [Disk]
    let pages: MergedPages
    var primaryKey = "primary"
    let connections: @MainActor (String) async -> [DiskConnection]

    private struct Reader: Sendable {
        let key: String
        let path: String
        let queries: any DirectoryQueries
    }

    private func owner(of path: String) -> Disk? {
        disks.filter { $0.size != nil && PathRules.contains(path, under: $0.path) }
             .max { $0.path.count < $1.path.count }
    }

    private func reader(_ path: String) -> Reader {
        let disk = owner(of: path)
        return Reader(key: disk?.volumeUUID ?? primaryKey, path: path, queries: disk?.queries ?? own)
    }

    private func readers(_ directory: String, plus targets: [Disk]) -> [Reader] {
        [reader(directory)] + targets.map { Reader(key: $0.volumeUUID, path: $0.path, queries: $0.queries) }
    }

    private func counted(below directory: String) -> [Disk] { disks.filter { $0.size != nil && isBelow($0, directory) } }
    private func isBelow(_ disk: Disk, _ directory: String) -> Bool {
        disk.path != directory && PathRules.contains(disk.path, under: directory)
    }

    // MARK: - Current results

    /// Fixed-depth queries count from the open folder, not from every volume
    /// root. At the last level show the whole branch as a single directory.
    private func rapidLevels(_ disks: [Disk], below directory: String, depth: RapidDepth)
        -> (inside: [(disk: Disk, depth: RapidDepth)], boundary: [String: [Disk]]) {
        guard let limit = depth.limit else { return (disks.map { ($0, depth) }, [:]) }
        var inside = [(Disk, RapidDepth)](), boundary = [String: [Disk]]()
        for disk in disks {
            var path = directory, remaining = limit
            while remaining > 0, let next = PathRules.child(toward: disk.path, in: path) {
                path = next
                remaining -= 1
            }
            if remaining > 0, let depth = RapidDepth(rawValue: remaining) { inside.append((disk, depth)) }
            else { boundary[path, default: []].append(disk) }
        }
        return (inside, boundary)
    }

    func chartHistory(now: Date, directory: String) async -> ActivityTrendHistory? {
        let sources = readers(directory, plus: disks.filter { isBelow($0, directory) })
        guard let histories = try? await pages.slots.window(.seconds(5)).read(sources, key: { $0.key }, operation: { source in
            guard let history = await source.queries.chartHistory(now: now, directory: source.path) else {
                throw ServiceFailure.busy
            }
            return history
        }) else { return nil }
        return .sum(histories)
    }

    func rapidPage(directory: String, interval: TimeInterval, threshold: RapidChangeThreshold,
                   direction: RapidChangeDirection, depth: RapidDepth) async throws -> RapidChangePage {
        let window = pages.slots.window(.seconds(15))
        let levels = rapidLevels(counted(below: directory), below: directory, depth: depth)
        let sources = readers(directory, plus: levels.inside.map { $0.disk })
        let depths = [depth] + levels.inside.map { $0.depth }
        let results = try await window.read(Array(zip(sources, depths)), key: { $0.0.key }) { source, level in
            try await source.queries.rapidPage(directory: source.path, interval: interval, threshold: threshold,
                                                direction: direction, depth: level)
        }
        let first = results[0]
        var rows = first.rows, changes = first.changes, other = first.other, net = first.net
        for page in results.dropFirst() {
            rows += page.rows
            changes.merge(page.changes) { $0 + $1 }
            other.formUnion(page.other)
            net += page.net
        }
        // At fixed depth a branch can include a local share plus multiple
        // mounted volumes. Read each share once and apply the threshold to
        // the sum. No nested call gets a fresh deadline.
        let branches = levels.boundary.keys.sorted()
        let shares = branches.flatMap { path -> [(String, Reader, Bool)] in
            let parts = levels.boundary[path]!
            var items = parts.map { (path, Reader(key: $0.volumeUUID, path: $0.path, queries: $0.queries), true) }
            if !parts.contains(where: { $0.path == path }) { items.append((path, reader(path), false)) }
            return items
        }
        let reports = try await window.read(shares, key: { $0.1.key }) { _, source, _ in
            guard let report = await source.queries.activityReport(directory: source.path, interval: interval) else {
                throw ServiceFailure.busy
            }
            return report.net
        }
        var deltas = [String: Int64]()
        for ((path, _, external), delta) in zip(shares, reports) {
            deltas[path, default: 0] += delta
            if external { net += delta }
        }
        if !branches.isEmpty { rows.removeAll { levels.boundary[$0.id] != nil } }
        for path in branches {
            changes[path] = nil
            other.remove(path)
        }
        let visible = shares.filter { threshold.includes(deltas[$0.0]!, direction: direction) }
        let sizes = try await window.read(visible, key: { $0.1.key }) { _, source, _ in
            guard let total = await source.queries.directoryTotals(at: source.path) else { throw ServiceFailure.busy }
            return total
        }
        var totals = [String: DirectoryTotals]()
        for ((path, _, _), size) in zip(visible, sizes) { totals[path] = (totals[path] ?? .zero) + size }
        for path in branches where totals[path] != nil {
            rows.append(SearchResult(metadata: FileMetadata(folder: path), totals: totals[path]))
            changes[path] = deltas[path]
        }
        return RapidChangePage(rows: rows, changes: changes, other: other, net: net)
    }

    func analysisPage(directory: String, interval: TimeInterval, threshold: RapidChangeThreshold,
                      options: AnalysisOptions, snapshotID: UUID?) async throws -> DirectoryAnalysis {
        let window = pages.slots.window(.seconds(30))
        let source = reader(directory)
        let first = try await window.one(source.key) {
            try await source.queries.analysisPage(directory: directory, interval: interval, threshold: threshold,
                                                  options: options, snapshotID: snapshotID)
        }
        let entry = snapshotID.flatMap { pages[$0] }
        if snapshotID != nil, disks.contains(where: { isBelow($0, directory) }) {
            guard let entry, !entry.uncounted.contains(where: { $0.reason == .unreadable }) else { throw ServiceFailure.busy }
        }
        let matching = options.matching(depth: first.initialDepth)
        var parts = [DiskPart<DirectoryAnalysis>]()
        var estimates = [String: Int64]()
        let targets = snapshotID == nil ? counted(below: directory) : disks.filter {
            isBelow($0, directory) && entry?.parts[$0.volumeUUID] != nil
        }
        let analyses = try await window.read(targets, key: { $0.volumeUUID }) { disk in
            try await disk.queries.analysisPage(directory: disk.path, interval: interval, threshold: threshold,
                                                options: matching, snapshotID: entry?.parts[disk.volumeUUID]?.snapshot)
        }
        for (disk, page) in zip(targets, analyses) {
            let stored = entry?.parts[disk.volumeUUID]
            parts.append(.init(path: disk.path, bytes: snapshotID == nil ? disk.size : stored?.size, page: page))
            if snapshotID == nil { estimates[disk.path] = disk.estimatedSize }
        }
        var sizes = entry?.sizes ?? [:]
        if snapshotID == nil {
            // Unchanged folders have no analysis row, but still contribute space.
            let mounts = Set(parts.map(\.path))
            var visited = Set<String>()
            for disk in parts {
                var path = disk.path
                let contribution = estimates[path]
                while let parent = PathRules.parent(of: path), parent != directory, !mounts.contains(parent) {
                    visited.insert(parent)
                    if let contribution { estimates[parent, default: 0] += contribution }
                    path = parent
                }
            }
            let ancestors = visited.sorted().map(reader)
            let local = try await window.read(ancestors, key: { $0.key }) { source in
                guard let total = await source.queries.directoryTotals(at: source.path) else { throw ServiceFailure.busy }
                return total
            }
            for (ancestor, total) in zip(ancestors, local) {
                sizes[ancestor.path] = total.allocatedSize
                estimates[ancestor.path, default: 0] += total.uniqueAllocatedSize
            }
        } else if entry != nil && pages[snapshotID] == nil { throw ServiceFailure.busy }
        return first.adding(parts, under: directory, minimum: threshold.bytes, options: options, sizes: sizes, estimates: estimates)
    }

    // MARK: - A time in the past

    private struct HistoryReply: Sendable {
        let page: HistoricalDirectoryPage
        let connections: [DiskConnection]
        let lifetime: HistoricalPageLifetime
    }

    func historicalDirectory(directory: String, at: Date, through: Date?,
                             lifetime: HistoricalPageLifetime?) async throws -> HistoricalDirectoryPage {
        let window = pages.slots.window(.seconds(10))
        let below = disks.filter { isBelow($0, directory) }
        let sources = readers(directory, plus: below)
        // A stalled worker must not retain the presentation or tokens from
        // healthy volumes. Transfer ownership only after accepting its result.
        let replies: [HistoryReply?] = try await window.read(Array(sources.enumerated()), key: { $0.element.key },
                                                             missing: { nil }) { index, source in
            let records = index == 0 ? [] : await connections(source.key)
            try Task.checkCancellation()
            let owner = HistoricalPageLifetime()
            let page = try await source.queries.historicalDirectory(directory: source.path, at: at, through: through,
                                                                     lifetime: owner)
            try Task.checkCancellation()
            return HistoryReply(page: page, connections: records, lifetime: owner)
        }
        guard let primary = replies[0] else { throw ServiceFailure.busy }
        let first = primary.page
        guard !below.isEmpty else {
            primary.lifetime.transfer(to: lifetime)
            return first
        }
        // A former mount point may now contain ordinary files. Preserve a nonempty
        // row from the containing index when there is no disk to replace it.
        let occupied = Set(first.children.filter { ($0.estimatedBytes ?? 0) > 0 }.map(\.path))
        var rows = [String: DiskPart<HistoricalDirectoryPage?>]()
        var parts = [String: MergedPages.Part](), uncounted = [UncountedDisk]()
        // Different disks may have occupied the same mount point. A snapshot belongs
        // to a volume, whereas a directory table can only show one row for a path.
        var accepted = [primary.lifetime]
        var contributors = Set<String>()
        for (disk, reply) in zip(below, replies.dropFirst()) {
            try Task.checkCancellation()
            let reason = Self.reason(reply?.page, at: through ?? at, earliest: disk.earliest, lastReading: disk.lastReading,
                                     connections: reply?.connections ?? [])
            if let reason {
                uncounted.append(.init(name: disk.name, reason: reason))
                if rows[disk.path] == nil, !occupied.contains(disk.path) {
                    rows[disk.path] = .init(path: disk.path, bytes: nil, page: nil)
                }
                continue
            }
            guard let reply, let size = reply.page.directory.estimatedBytes else { continue }
            let page = reply.page
            accepted.append(reply.lifetime)
            contributors.insert(disk.volumeUUID)
            // Without a unique owner, never assign either disk's changes to the other.
            guard rows[disk.path]?.bytes == nil else { throw ServiceFailure.busy }
            rows[disk.path] = .init(path: disk.path, bytes: size, page: page)
            if let id = page.analysisID, let change = page.change, change.coverage.from != nil {
                parts[disk.volumeUUID] = .init(snapshot: id, size: size, net: change.net)
            }
        }
        try Task.checkCancellation()
        let result = first.adding(Array(rows.values))
        if let id = first.analysisID {
            var sizes = [String: Int64]()
            for disk in rows.values {
                let owner = rows.values.filter { $0.path != disk.path && PathRules.contains(disk.path, under: $0.path) }
                    .max { $0.path.count < $1.path.count }?.page ?? first
                if let path = PathRules.child(toward: disk.path, in: owner.directory.path), path != disk.path {
                    sizes[path] = owner.children.first { $0.path == path }?.estimatedBytes
                }
            }
            pages.insert(.init(id: id, parts: parts, uncounted: uncounted, contributingVolumes: contributors, sizes: sizes))
            lifetime?.onRelease { [weak pages] in pages?.release(id) }
        }
        for owner in accepted { owner.transfer(to: lifetime) }
        return result
    }

    /// Nil if the size at that time is known.
    static func reason(_ page: HistoricalDirectoryPage?, at time: Date, earliest: Date?, lastReading: Date?,
                       connections: [DiskConnection]) -> UncountedReason? {
        if let earliest, time < earliest { return .notMonitoredYet }
        if DiskConnection.wasConnected(in: connections, at: time) == false { return .notConnectedThen }
        if let lastReading, time > lastReading { return .notConnectedThen }
        guard let page else { return .unreadable }
        return page.at == nil || page.estimateInterrupted == true || page.directory.estimatedBytes == nil ? .interrupted : nil
    }

    func historicalRapid(directory: String, snapshotID: UUID, interval: TimeInterval, threshold: RapidChangeThreshold,
                         direction: RapidChangeDirection, depth: RapidDepth) async throws -> HistoricalRapidRows {
        let window = pages.slots.window(.seconds(15))
        let source = reader(directory)
        guard disks.contains(where: { isBelow($0, directory) }) else {
            return try await window.one(source.key) {
                try await source.queries.historicalRapid(directory: directory, snapshotID: snapshotID, interval: interval,
                                                         threshold: threshold, direction: direction, depth: depth)
            }
        }
        guard let entry = pages[snapshotID], !entry.uncounted.contains(where: { $0.reason == .unreadable }) else {
            throw ServiceFailure.busy
        }
        let participants = disks.filter { isBelow($0, directory) && entry.parts[$0.volumeUUID] != nil }
        let levels = rapidLevels(participants, below: directory, depth: depth)
        var requests = [(source, snapshotID, depth)]
        for (disk, level) in levels.inside {
            guard let part = entry.parts[disk.volumeUUID] else { throw ServiceFailure.busy }
            requests.append((Reader(key: disk.volumeUUID, path: disk.path, queries: disk.queries), part.snapshot, level))
        }
        let results = try await window.read(requests, key: { $0.0.key }) { source, id, level in
            try await source.queries.historicalRapid(directory: source.path, snapshotID: id, interval: interval,
                                                     threshold: threshold, direction: direction, depth: level)
        }
        var rows = results[0]
        for additions in results.dropFirst() { rows.merge(additions) { own, _ in own } }
        // Read the unfiltered share only once per enclosing disk, even
        // when many mounts meet the same display depth.
        var boundaryOwners = [String: String]()
        for (path, group) in levels.boundary where !group.contains(where: { $0.path == path }) {
            boundaryOwners[path] = requests.filter { PathRules.contains(path, under: $0.0.path) }
                .max { $0.0.path.count < $1.0.path.count }?.0.path
        }
        let owners = Set(boundaryOwners.values)
        let extra = requests.filter { owners.contains($0.0.path) }
        let raw = try await window.read(extra, key: { $0.0.key }) { reader, id, level in
            try await reader.queries.historicalRapid(directory: reader.path, snapshotID: id, interval: interval,
                threshold: RapidChangeThreshold(rawValue: 0)!, direction: .all, depth: level)
        }
        let unfiltered = Dictionary(uniqueKeysWithValues: zip(extra.map { $0.0.path }, raw))
        guard pages[snapshotID] != nil else { throw ServiceFailure.busy }
        for (path, group) in levels.boundary {
            let parts = group.compactMap { entry.parts[$0.volumeUUID] }
            var net = parts.reduce(Int64(0)) { $0 + $1.net }
            var size = parts.compactMap(\.size).reduce(0, +)
            if let root = boundaryOwners[path] {
                let local = unfiltered[root]?[path]
                net += local?.delta ?? 0
                size += local?.bytes ?? entry.sizes[path] ?? 0
            }
            rows[path] = threshold.includes(net, direction: direction) ? .init(delta: net, bytes: size, remainder: false) : nil
        }
        return rows
    }

    // MARK: - One path

    func coverageIssues() async -> [ScanIssue] {
        (try? await pages.slots.window(.seconds(5)).one(primaryKey) { await own.coverageIssues() }) ?? []
    }

    func directEntryCount(at path: String) async throws -> Int {
        let source = reader(path)
        return try await pages.slots.window(.seconds(5)).one(source.key) {
            try await source.queries.directEntryCount(at: path)
        }
    }

    func directoryTotals(at path: String) async -> DirectoryTotals? {
        let sources = readers(path, plus: counted(below: path))
        guard let totals = try? await pages.slots.window(.seconds(5)).read(sources, key: { $0.key }, operation: { source in
            guard let value = await source.queries.directoryTotals(at: source.path) else { throw ServiceFailure.busy }
            return value
        }) else { return nil }
        return totals.reduce(.zero, +)
    }

    func activityReport(directory: String, interval: TimeInterval) async -> ActivityReport? {
        let targets = counted(below: directory)
        let sources = readers(directory, plus: targets)
        guard let reports = try? await pages.slots.window(.seconds(5)).read(sources, key: { $0.key }, operation: { source in
            guard let value = await source.queries.activityReport(directory: source.path, interval: interval) else {
                throw ServiceFailure.busy
            }
            return value
        }) else { return nil }
        var result = reports[0]
        let parts = reports.dropFirst()
        for (disk, report) in zip(targets, parts) {
            result.net += report.net
            result.directoryRate += report.directoryRate
            if let child = PathRules.child(toward: disk.path, in: directory) {
                result.children[child, default: 0] += report.net
            }
            result.sources.merge(report.sources, uniquingKeysWith: +)
            result.correction += report.correction
            result.complete = result.complete && report.complete
            result.gap = result.gap || report.gap
            if report.replayed == true { result.replayed = true }
            result.limited = result.limited || report.limited
            result.incompleteCoverage = result.incompleteCoverage || report.incompleteCoverage
        }
        return result
    }

    func activityPaths(_ paths: [String], includeHistory: Bool, interval: TimeInterval) async -> [String: ActivityPathStatus] {
        // An included disk answers for its own root as well as its children.
        let groups = Dictionary(grouping: paths) { owner(of: $0)?.path }
        let replies = try? await pages.slots.window(.seconds(5)).read(Array(groups.values), key: { reader($0[0]).key },
                                                                     missing: { [String: ActivityPathStatus]() }) { group in
            await reader(group[0]).queries.activityPaths(group, includeHistory: includeHistory, interval: interval)
        }
        return replies?.reduce(into: [:]) { $0.merge($1) { first, _ in first } } ?? [:]
    }

    func preview(directory: String, interval: ChangeInterval, order: DirectoryRowOrder,
                 cached: DirectoryPresentation?) async -> DirectoryPreview? {
        let source = reader(directory)
        return try? await pages.slots.window(.seconds(5)).one(source.key) {
            await source.queries.preview(directory: directory, interval: interval, order: order, cached: cached)
        }
    }
}

/// The change of a whole disk in the range of the page.
struct DiskSummary: Equatable, Sendable {
    let net: Int64
    var rate = 0.0
    var trend: ActivityTrend?
    var from = Date.distantPast
    var gap = false, replayed = false, incomplete = false, limited = false
    var correction: Int64 = 0
    var sources: [String: Int64] = [:]

    /// Everything but the net amount changes often, and only a merged page shows it.
    init(_ report: ActivityReport, complete: Bool) {
        net = report.net
        guard complete else { return }
        rate = report.directoryRate
        trend = report.trend
        from = report.from
        gap = report.gap
        replayed = report.replayed == true
        incomplete = report.incompleteCoverage
        limited = report.limited
        correction = report.correction
        sources = report.sources
    }
}

/// The results of the other disks for the search in the window.
@MainActor @Observable final class DiskSearch {
    struct Request: Equatable {
        let text: String
        let fuzzy: Bool
        let disks: [String]
    }
    private(set) var results: [SearchResult] = []
    private(set) var highlights: [String: FileSearchHighlight] = [:]
    /// A disk has more matches than it lists.
    private(set) var isLimited = false
    private(set) var unreadable: [UncountedDisk] = []
    private(set) var isLoading = false
    @ObservationIgnored private var shown: Request?

    static func request(_ counting: DiskScope) -> Request? {
        guard !counting.model.query.isEmpty, !counting.counted.isEmpty else { return nil }
        return Request(text: counting.model.query, fuzzy: counting.model.fuzzySearch, disks: counting.identity)
    }

    /// Each disk gives its first matches by path, so the first ones of the whole list are always there.
    func follow(_ request: Request?, counting: DiskScope) async {
        if shown != request { results = []; highlights = [:]; isLimited = false; unreadable = [] }
        shown = request
        isLoading = request != nil
        guard let request else { return }
        let query = FileSearchQuery(request.text, fuzzy: request.fuzzy), root = counting.model.rootPath
        while !Task.isCancelled {
            var rows = [SearchResult](), limited = false, failures = [UncountedDisk]()
            let targets = counting.counted
            let window = counting.model.mergedPages.slots.window(.seconds(5))
            guard let matches: [[SearchResult]?] = try? await window.read(targets, key: { $0.volumeUUID }, missing: { nil },
                operation: { try await $0.model?.search(request.text, fuzzy: request.fuzzy) }) else { return }
            for (disk, match) in zip(targets, matches) {
                guard let found = match else {
                    failures.append(.init(name: disk.name, reason: .unreadable))
                    continue
                }
                rows += found
                limited = limited || found.count >= IndexStore.activeSearchLimit
            }
            guard !Task.isCancelled, shown == request, Self.request(counting) == request else { return }
            unreadable = failures
            if results != rows {
                results = rows
                highlights = Dictionary(rows.map { ($0.id, query.highlight(for: $0.metadata, relativeTo: root)) },
                                        uniquingKeysWith: { first, _ in first })
            }
            isLimited = limited
            isLoading = false
            do { try await Task.sleep(for: .seconds(4)) } catch { return }
        }
    }
}
