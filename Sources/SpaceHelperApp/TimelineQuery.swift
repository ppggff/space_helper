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
    let trend: ActivityTrendHistory?
    let analysis: HistoricalAnalysisPresentation?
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
    let queries: DirectoryQueries
    let readVolume: @MainActor (Date, Date?) async -> VolumeCapacityReport?
    let diskOnly: Bool
    let interval: TimeInterval?
    let liveDirectory: String
    let now: Date
    let filters: DirectoryAnalysisFilters?
    let previous: TimelinePresentation?

    func load(_ request: TimelineRequest) async -> TimelinePresentation {
        async let trend = loadTimelineTrend(request)
        let page = diskOnly ? nil : await loadTimelinePage(request)
        async let diskReport = loadTimelineDiskReport(request, page: page)
        async let analysis = loadTimelineAnalysis(request, page: page)
        let occupancy = HistoricalOccupancy(page)
        return await TimelinePresentation(request: request, page: page, occupancy: occupancy,
                                                diskReport: diskReport, trend: trend, analysis: analysis)
    }

    private func loadTimelinePage(_ request: TimelineRequest) async -> HistoricalDirectoryPage? {
        switch request.selection {
        case .point(let at):
            return try? await queries.historicalDirectory(directory: request.directory, at: at)
        case .range(let range):
            return try? await queries.historicalDirectory(directory: request.directory, at: range.lowerBound,
                                                        through: range.upperBound)
        }
    }

    private func loadTimelineAnalysis(_ request: TimelineRequest, page: HistoricalDirectoryPage?) async -> HistoricalAnalysisPresentation? {
        guard let id = page?.analysisID else { return nil }
        guard let filters else { return nil }
        guard let value = try? await queries.analysisPage(directory: request.directory, interval: interval,
            threshold: filters.threshold, options: filters.options(historical: true), snapshotID: id) else { return nil }
        return HistoricalAnalysisPresentation(filters: filters, value: value)
    }

    private func loadTimelineDiskReport(_ request: TimelineRequest, page: HistoricalDirectoryPage?) async -> VolumeCapacityReport? {
        switch request.effectiveSelection(page: page) {
        case .point(let at):
            return await readVolume(at, nil)
        case .range(let range):
            return await readVolume(range.lowerBound, range.upperBound)
        }
    }

    private func loadTimelineTrend(_ request: TimelineRequest) async -> ActivityTrendHistory? {
        guard request.directory != liveDirectory else { return nil }
        if let previous, previous.request.directory == request.directory,
           previous.request.identity == request.identity, let trend = previous.trend { return trend }
        return await queries.chartHistory(now: now, directory: request.directory)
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
