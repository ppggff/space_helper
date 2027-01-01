import Foundation
import SpaceHelperCore

enum TimelineSelection: Hashable {
    case range(ClosedRange<Date>)
    case point(Date)
}

struct TimelineRequest: Equatable {
    let selection: TimelineSelection
    let directory: String
    let identity: [String]
    let source: DashboardStorageScope

    func effectiveSelection(page: HistoricalDirectoryPage?) -> TimelineSelection {
        // A volume sample can be between file index seconds or outside the
        // retained file history. Never round it back to an older disk sample.
        source == .disk ? selection : selection.resolved(in: page)
    }
}

struct TimelinePresentation {
    let request: TimelineRequest
    let page: HistoricalDirectoryPage?
    let occupancy: HistoricalOccupancy
    let diskReport: VolumeCapacityReport?
    /// By disk, with the one that holds the folder.
    var diskReports: [String: VolumeCapacityReport] = [:]
    let trend: ActivityTrendHistory?
    let analysis: HistoricalAnalysisPresentation?
    /// The disks without a known size at that time.
    var uncounted: [UncountedDisk] = []
    var ownerID: String?
    var lifetime: HistoricalPageLifetime?
    var quality: ReadingQuality?
    var effectiveSelection: TimelineSelection { request.effectiveSelection(page: page) }

    func matches(_ pending: TimelineRequest?) -> Bool {
        !Task.isCancelled && request == pending
    }
}

enum HistoricalOccupancy {
    case directory(Int64)
    case children(bytes: Int64, count: Int, total: Int)
    case unavailable

    init(_ page: HistoricalDirectoryPage?) {
        guard let page, page.estimateInterrupted != true else { self = .unavailable; return }
        if let bytes = page.directory.estimatedBytes {
            self = .directory(bytes)
            return
        }
        var subtotal: Int64 = 0
        var count = 0
        for row in page.children {
            guard let bytes = row.estimatedBytes else { continue }
            let (sum, overflow) = subtotal.addingReportingOverflow(bytes)
            guard !overflow else { self = .unavailable; return }
            subtotal = sum
            count += 1
        }
        self = count == 0 ? .unavailable : .children(bytes: subtotal, count: count, total: page.children.count)
    }
}

struct DirectoryAnalysisFilters: Equatable {
    let settings: AnalysisOptions
    let threshold: RapidChangeThreshold
    let direction: RapidChangeDirection

    func options(historical: Bool) -> AnalysisOptions {
        var options = settings
        options.reuse = true
        options.meetsMinimumOnly = !historical || threshold.bytes > 0
        switch direction {
        case .all: options.direction = .all
        case .growth: options.direction = .growth
        case .shrinkage: options.direction = .shrinkage
        }
        return options
    }
}

struct HistoricalAnalysisPresentation {
    let filters: DirectoryAnalysisFilters
    let value: DirectoryAnalysis
}

/// Capture the location and query inputs before any asynchronous reads.
@MainActor struct TimelineQuery {
    let queries: any DirectoryQueries
    let readVolume: @MainActor (Date, Date?) async -> VolumeCapacityReport?
    /// The first is the disk that holds the folder. `readVolume` answers for it.
    var disks: [DiskReading] = []
    let diskOnly: Bool
    let interval: TimeInterval
    let liveDirectory: String?
    let now: Date
    let filters: DirectoryAnalysisFilters?
    let previous: TimelinePresentation?

    func load(_ request: TimelineRequest) async -> TimelinePresentation {
        async let trend = loadTimelineTrend(request)
        let lifetime = HistoricalPageLifetime()
        // Resolve uncertainty around the index read, before slower capacity
        // or analysis reads can observe a later verification pass.
        let pendingAtStart = disks.map { $0.model?.pendingVerificationSince }
        let page = diskOnly ? nil : await loadTimelinePage(request, lifetime: lifetime)
        let entry = (queries as? MergedDirectoryQueries)?.pages[page?.analysisID]
        let uncounted = entry?.uncounted ?? []
        // Freeze the provenance of this page, including a former owner of a
        // reused mount. Later live changes must not relabel a past selection.
        var quality = ReadingQuality.history(page, omitted: uncounted)
        if page != nil {
            for (index, disk) in disks.enumerated() where index == 0 || entry?.contributingVolumes.contains(disk.volumeUUID) == true {
                if let pending = disk.model?.pendingVerificationSince ?? pendingAtStart[index] {
                    quality.add(.anchorPending, source: disk.name, since: pending)
                }
            }
        }
        async let analysis = loadTimelineAnalysis(request, page: page)
        let occupancy: HistoricalOccupancy = queries is MergedDirectoryQueries && page?.directory.estimatedBytes == nil
            ? .unavailable : HistoricalOccupancy(page)
        let selection = request.effectiveSelection(page: page)
        let sources = disks.isEmpty ? [nil] : disks.map(Optional.some)
        let window = slots.window(.seconds(5))
        let values: [VolumeCapacityReport?] = (try? await window.read(Array(sources.enumerated()),
            key: { $0.element?.volumeUUID ?? "primary" }, missing: { nil }) { [readVolume] index, disk in
                let from: Date, through: Date?
                switch selection {
                case .point(let at): (from, through) = (at, nil)
                case .range(let range): (from, through) = (range.lowerBound, range.upperBound)
                }
                guard index > 0, let disk else { return await readVolume(from, through) }
                return await disk.history.historicalReport(from: from, through: through, stored: disk.isAway)
            }) ?? []
        let own = values.first ?? nil
        var reports: [String: VolumeCapacityReport] = [:]
        for (disk, value) in zip(disks, values) { reports[disk.id] = value }
        return await TimelinePresentation(request: request, page: page, occupancy: occupancy, diskReport: own,
                                          diskReports: reports, trend: trend, analysis: analysis, uncounted: uncounted,
                                          ownerID: disks.first?.id, lifetime: lifetime, quality: quality)
    }

    // The displayed folder can have a single owner even on a multi-disk
    // timeline. Merged readers already enforce their own per-volume deadlines.
    private func bounded<Value: Sendable>(_ duration: Duration,
                                          _ operation: @escaping @MainActor () async throws -> Value) async -> Value? {
        if queries is MergedDirectoryQueries { return try? await operation() }
        return try? await slots.window(duration).one(disks.first?.model?.diskReadKey ?? "primary", operation)
    }

    private func loadTimelinePage(_ request: TimelineRequest, lifetime: HistoricalPageLifetime) async -> HistoricalDirectoryPage? {
        let at: Date, through: Date?
        switch request.selection {
        case .point(let date): (at, through) = (date, nil)
        case .range(let range): (at, through) = (range.lowerBound, range.upperBound)
        }
        return await bounded(.seconds(10)) { [queries] in
            try await queries.historicalDirectory(directory: request.directory, at: at, through: through, lifetime: lifetime)
        }
    }

    private func loadTimelineAnalysis(_ request: TimelineRequest, page: HistoricalDirectoryPage?) async -> HistoricalAnalysisPresentation? {
        guard let id = page?.analysisID else { return nil }
        guard let filters else { return nil }
        guard let value = await bounded(.seconds(30), { [queries, interval] in
            try await queries.analysisPage(directory: request.directory, interval: interval,
                threshold: filters.threshold, options: filters.options(historical: true), snapshotID: id)
        }) else { return nil }
        return HistoricalAnalysisPresentation(filters: filters, value: value)
    }

    private var slots: DiskReadSlots {
        (queries as? MergedDirectoryQueries)?.pages.slots ?? disks.first?.model?.mergedPages.slots ?? DiskReadSlots()
    }

    private func loadTimelineTrend(_ request: TimelineRequest) async -> ActivityTrendHistory? {
        guard request.directory != liveDirectory else { return nil }
        if let previous, previous.request.directory == request.directory, previous.ownerID == disks.first?.id,
           previous.request.identity == request.identity, let trend = previous.trend { return trend }
        return await bounded(.seconds(5)) { [queries, now] in
            await queries.chartHistory(now: now, directory: request.directory)
        } ?? nil
    }
}

extension TimelineSelection {
    func resolved(in page: HistoricalDirectoryPage?) -> Self {
        switch self {
        case .point: return page?.at.map(Self.point) ?? self
        case .range:
            guard let from = page?.change?.coverage.from, let end = page?.change?.coverage.through,
                  from < end else { return self }
            return .range(from...end)
        }
    }
}
