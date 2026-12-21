import AppKit
import Combine
import SwiftUI
import SpaceHelperCore

private struct QueryTimingLabel: View {
    @Environment(\.interfaceLanguage) private var language
    @State private var milliseconds: Double = 0
    let updates: AnyPublisher<Double, Never>

    var body: some View {
        let duration = milliseconds > 0 ? UIFormat.milliseconds(milliseconds) : "—"
        let title = language.text("查询 \(duration)")
        Text(title).lineLimit(1).minimumScaleFactor(0.8)
            .help(title)
            .onReceive(updates) { if milliseconds != $0 { milliseconds = $0 } }
    }
}

private struct AllocationProbeCountButton: View {
    @Environment(\.interfaceLanguage) private var language
    @ObservedObject var probes: AllocationProbes
    let locationID: UUID
    let isMonitoring: Bool
    let open: () -> Void

    var body: some View {
        let count = isMonitoring && probes.discoveredLocations.contains(locationID)
            ? (probes.rows[locationID]?.count ?? 0).formatted(.number.locale(language.locale))
            : "—"
        let title = language.text("复测文件 \(count)")
        Button(action: open) {
            Text(title).lineLimit(1).minimumScaleFactor(0.85)
        }
        .buttonStyle(BrowseButtonStyle())
        .help(language.text("查看复测文件清单"))
        .accessibilityIdentifier("allocation-probe-count")
    }
}

struct ContentView: View {
    @Environment(\.interfaceScale) private var zoom
    @Environment(\.interfaceLanguage) private var language
    @ObservedObject var catalog: MonitoringCatalog
    let model: IndexViewModel
    let openSettings: (MonitoringSettingsTarget) -> Void
    @State private var pendingSettings: MonitoringSettingsTarget?
    @State private var issueDetail: ScanIssueCategory?
    @State private var probeLocation: MonitorLocation?
    @State private var timelineSelection: TimelineSelection?
    @State private var timelineDirectory: TimelineDirectoryNavigation?
    @State private var timelineMode: DirectoryTableMode?
    @State private var analysisSettings = AnalysisOptions()
    @State private var timelineResult: TimelinePresentation?

    private struct TimelineRequest: Equatable {
        let selection: TimelineSelection
        let directory: String
        let identity: [String]
    }

    private struct TimelinePresentation {
        let request: TimelineRequest
        let page: HistoricalDirectoryPage?
        let occupancy: HistoricalOccupancy
        let diskReport: VolumeCapacityReport?
        let trend: ActivityTrendHistory?
        let analysis: HistoricalAnalysisPresentation?
    }

    private var historicalDirectory: TimelineDirectoryNavigation {
        timelineDirectory ?? TimelineDirectoryNavigation(path: model.currentDirectoryPath, history: model.directoryNavigationHistory)
    }

    private var historicalNavigation: HistoricalDirectoryActions? {
        guard timelineSelection != nil else { return nil }
        let directory = historicalDirectory
        let path = timelinePresentation?.request.directory ?? model.currentDirectoryPath
        let ready = directory.path == path
        return HistoricalDirectoryActions(path: path, trail: directory.history.trail,
                                          canGoBack: ready && !directory.history.back.isEmpty,
                                          canGoForward: ready && !directory.history.forward.isEmpty,
            open: { destination in
                navigateHistory(from: path) { $0.open(destination, under: model.rootPath) }
            }, follow: { direction in
                navigateHistory(from: path) { $0.follow(direction) }
            }, swipe: { direction, usingHistory in
                navigateHistory(from: path) { $0.swipe(direction, under: model.rootPath, usingHistory: usingHistory) }
            })
    }

    private func navigateHistory(from presentedPath: String, update: (inout TimelineDirectoryNavigation) -> Void) {
        guard timelineSelection != nil else { return }
        var directory = historicalDirectory
        guard directory.path == presentedPath else { return }
        let previous = directory.path
        update(&directory)
        if directory.path != previous { timelineDirectory = directory }
    }

    private var timelineRequest: TimelineRequest? {
        timelineSelection.map {
            TimelineRequest(selection: $0, directory: historicalDirectory.path, identity: model.trendIdentity)
        }
    }

    private var timelinePresentation: TimelinePresentation? {
        guard let timelineResult, timelineSelection != nil,
              timelineResult.request.identity == model.trendIdentity else { return nil }
        return timelineResult
    }

    var body: some View {
        VStack(spacing: zoom.points(8)) {
            if catalog.settingsReadFailed {
                Text(language.text("无法读取原设置，已暂停保存。请检查设置文件并重新启动。"))
                    .foregroundStyle(.orange)
            }
            if !catalog.selectedLocation.isDisk {
                let navigation = historicalNavigation
                DirectoryBreadcrumb(root: model.rootPath, rootName: catalog.selectedLocation.displayName(in: language),
                                    path: navigation?.path ?? model.currentDirectoryPath,
                                    trail: navigation?.trail ?? model.directoryTrail,
                                    model: navigation == nil ? model : nil, compact: true,
                                    open: navigation?.open ?? { model.openDirectory($0) })
                    .accessibilityIdentifier("directory-breadcrumb")
            }

            if !model.canBrowseIndex || model.query.isEmpty {
                if catalog.selectedLocation.isDisk {
                    DiskMetrics(history: catalog.selectedVolumeHistory, interval: model.changeInterval,
                                availableCapacity: model.availableCapacity, totalCapacity: model.totalCapacity,
                                mounted: catalog.selectedLocation.isMounted,
                                historical: timelinePresentation != nil, historicalReport: timelinePresentation?.diskReport)
                } else {
                    DirectoryMetrics(model: model, history: catalog.selectedVolumeHistory,
                                     selection: timelinePresentation?.request.selection, timelinePage: timelinePresentation?.page,
                                     historicalOccupancy: timelinePresentation?.occupancy ?? .unavailable,
                                     timelineDiskReport: timelinePresentation?.diskReport)
                }
                dashboard
            } else {
                DirectoryTableView(model: model, volumeHistory: catalog.volumeHistory)
            }

            footer
        }
        .padding([.horizontal, .bottom], zoom.points(10))
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .background(.quaternary.opacity(0.1))
        .onChange(of: ObjectIdentifier(model), initial: true) {
            model.confirmLargeDirectory = { [weak owner = catalog] path, count in
                guard let catalog = owner else { return false }
                return await Self.confirmOpen(path, count: count, language: catalog.interfaceLanguage)
            }
        }
        .onChange(of: model.query) {
            timelineSelection = nil
            model.refresh()
        }
        .onChange(of: model.trendIdentity) { timelineSelection = nil }
        .onChange(of: timelineSelection) {
            if timelineSelection == nil {
                timelineDirectory = nil
                timelineMode = nil
            }
        }
        .task(id: timelineRequest) {
            guard let request = timelineRequest else { timelineResult = nil; return }
            async let trend = loadTimelineTrend(request)
            let page = catalog.selectedLocation.isDisk ? nil : await loadTimelinePage(request)
            async let diskReport = loadTimelineDiskReport(request, page: page)
            async let analysis = loadTimelineAnalysis(request, page: page)
            let occupancy = HistoricalOccupancy(page)
            let result = await TimelinePresentation(request: request, page: page, occupancy: occupancy,
                                                    diskReport: diskReport, trend: trend, analysis: analysis)
            if !Task.isCancelled, timelineRequest == request {
                var transaction = Transaction(animation: nil)
                transaction.disablesAnimations = true
                withTransaction(transaction) { timelineResult = result }
            }
        }
        .onChange(of: model.fuzzySearch) { if !model.query.isEmpty { model.refresh() } }
        .onChange(of: model.searchScope) { if !model.query.isEmpty { model.refresh() } }
        .sheet(item: $issueDetail, onDismiss: {
            guard let target = pendingSettings else { return }
            pendingSettings = nil
            openSettings(target)
        }) { category in
            ScanIssueDetailsView(model: model, category: category, catalog: catalog) { target in
                pendingSettings = target
                issueDetail = nil
            }.scaleAppSheet()
        }
        .sheet(item: $probeLocation) { location in
            if let model = catalog.model(for: location.id) {
                AllocationProbeList(location: location, model: model, probes: catalog.allocationProbes).scaleAppSheet()
            }
        }
    }

    private func loadTimelinePage(_ request: TimelineRequest) async -> HistoricalDirectoryPage? {
        switch request.selection {
        case .point(let at):
            return try? await model.historicalDirectory(directory: request.directory, at: at)
        case .range(let range):
            return try? await model.historicalDirectory(directory: request.directory, at: range.lowerBound,
                                                        through: range.upperBound)
        }
    }

    private func loadTimelineAnalysis(_ request: TimelineRequest, page: HistoricalDirectoryPage?) async -> HistoricalAnalysisPresentation? {
        guard let id = page?.analysisID else { return nil }
        let filters = DirectoryAnalysisFilters(settings: analysisSettings, threshold: catalog.rapidChangeThreshold,
                                               direction: catalog.dashboardView.rapidChangeDirection)
        guard let value = try? await model.analysisPage(directory: request.directory, interval: model.changeInterval.seconds,
            threshold: filters.threshold, options: filters.options(historical: true), snapshotID: id) else { return nil }
        return HistoricalAnalysisPresentation(filters: filters, value: value)
    }

    private func loadTimelineDiskReport(_ request: TimelineRequest, page: HistoricalDirectoryPage?) async -> VolumeCapacityReport? {
        let history = catalog.selectedVolumeHistory
        switch request.selection {
        case .point(let at):
            guard let endpoint = catalog.selectedLocation.isDisk ? at : page?.at else { return nil }
            return await history.historicalReport(from: endpoint, through: nil)
        case .range(let range):
            let coverage = page?.change?.coverage
            guard let start = catalog.selectedLocation.isDisk ? range.lowerBound : coverage?.from,
                  let end = catalog.selectedLocation.isDisk ? range.upperBound : coverage?.through,
                  start < end else { return nil }
            return await history.historicalReport(from: start, through: end)
        }
    }

    private func loadTimelineTrend(_ request: TimelineRequest) async -> ActivityTrendHistory? {
        guard request.directory != model.currentDirectoryPath else { return nil }
        if let timelineResult, timelineResult.request.directory == request.directory,
           timelineResult.request.identity == request.identity, let trend = timelineResult.trend { return trend }
        return await model.chartHistory(now: model.changeReferenceDate ?? Date(), directory: request.directory)
    }

    private static func confirmOpen(_ path: String, count: Int, language: InterfaceLanguage) async -> Bool {
        guard var window = NSApp.windows.first(where: { $0.identifier?.rawValue == "main" && $0.isVisible }) else {
            return false
        }
        // The request may originate inside All Changes or the space map sheet.
        if let sheet = window.attachedSheet { window = sheet }
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = language.text("仍要打开这个超大目录吗？")
        let number = count.formatted(.number.locale(language.locale))
        alert.informativeText = language.text("索引中有 \(number) 个直属项目。加载和排序可能需要较长时间。") + "\n\n" + path
        let cancel = alert.addButton(withTitle: language.text("取消"))
        alert.addButton(withTitle: language.text("仍然打开"))
        cancel.keyEquivalent = "\r"
        return await alert.beginSheetModal(for: window) == .alertSecondButtonReturn
    }

    private var dashboard: some View {
        let isDisk = catalog.selectedLocation.isDisk
        let timeline = timelinePresentation
        let selection = timeline?.request.selection
        let navigation = historicalNavigation
        return DashboardWorkspace(arrangement: $catalog.dashboardArrangement) { pane, swipes in
            let scope = isDisk ? nil : Binding(
                get: { catalog.dashboardView[pane] },
                set: { catalog.dashboardView[pane] = $0 }
            )
            switch pane {
            case .directory:
                DirectoryTableView(model: model, volumeHistory: catalog.selectedVolumeHistory, swipeUpdates: swipes,
                                   storageScope: scope, directoryMode: $catalog.dashboardView.directoryMode,
                                   rapidChangeThreshold: $catalog.rapidChangeThreshold,
                                   rapidChangeDirection: $catalog.dashboardView.rapidChangeDirection,
                                   rapidChangeDepth: $catalog.dashboardView.rapidChangeDepth,
                                   rapidChangeSort: $catalog.dashboardView.rapidChangeSort,
                                   analysisSort: $catalog.dashboardView.analysisSort, selection: selection,
                                   historicalNavigation: navigation, timelinePage: timeline?.page,
                                   historicalMode: $timelineMode,
                                   timelineFailed: timeline != nil && timeline?.page == nil,
                                   timelineDiskReport: timeline?.diskReport, analysisSettings: $analysisSettings,
                                   historicalAnalysis: timeline?.analysis)
            case .map: SpaceMapView(model: model, volumeHistory: catalog.selectedVolumeHistory,
                                    style: $catalog.spaceMapStyle, swipeUpdates: swipes, scope: scope,
                                    minimumMB: $catalog.spaceMapMinimumMB, timelineSelection: selection, timelinePage: timeline?.page,
                                    historicalNavigation: navigation, timelineDiskReport: timeline?.diskReport)
            case .changes:
                ChangeView(model: model, volumeHistory: catalog.selectedVolumeHistory, scope: scope,
                           preferences: $catalog.dashboardView, timelineSelection: $timelineSelection,
                           presentedSelection: selection, timelinePage: timeline?.page,
                           historicalOccupancy: timeline?.occupancy ?? .unavailable,
                           historicalDirectory: timeline?.request.directory == model.currentDirectoryPath ? nil : timeline?.request.directory,
                           historicalTrend: timeline?.trend,
                           showHistoricalAnalysis: { timelineMode = .analysis },
                           openHistorical: { navigation?.open($0) },
                           timelineDiskReport: timeline?.diskReport)
            }
        }
    }

    @ViewBuilder private var footer: some View {
        if catalog.selectedLocation.isDisk {
            HStack(spacing: zoom.points(6)) {
                Text(language.text(catalog.selectedLocation.isMounted ? "正在监控磁盘容量" : "磁盘未挂载"))
                Spacer(minLength: 0)
                Text(language.text("只读"))
            }
            .font(zoom.caption2)
            .foregroundStyle(.secondary)
            .padding(.horizontal, zoom.points(2))
        } else {
            FolderFooter(location: catalog.selectedLocation, probes: catalog.allocationProbes, model: model,
                         issueDetail: $issueDetail, probeLocation: $probeLocation)
        }
    }
}

private struct FolderFooter: View {
    @Environment(\.interfaceScale) private var zoom
    @Environment(\.interfaceLanguage) private var language
    let location: MonitorLocation
    let probes: AllocationProbes
    let model: IndexViewModel
    @Binding var issueDetail: ScanIssueCategory?
    @Binding var probeLocation: MonitorLocation?

    var body: some View {
        ViewThatFits(in: .horizontal) {
            line(compact: false)
            line(compact: true)
        }
    }

    private func line(compact: Bool) -> some View {
        let errors = model.scanErrorCount
        let calibrationTime = model.lastCalibrationDurationMilliseconds > 0 ? UIFormat.milliseconds(model.lastCalibrationDurationMilliseconds) : "—"
        let stopTime = model.stoppedAt?.formatted(.dateTime.year().month().day().hour().minute().locale(language.locale))
        return HStack(spacing: 0) {
            if let stopTime, !model.isStopping {
                footerValue(language.text("已停止 · \(stopTime)"))
            } else {
                footerValue(language.text(model.statusMessage)).layoutPriority(1)
            }
            gap
            if compact {
                let count = model.recordsCount.formatted(.number.locale(language.locale))
                Label(count, systemImage: "doc.on.doc")
                    .lineLimit(1).minimumScaleFactor(0.8)
                    .accessibilityLabel(language.text("\(model.recordsCount) 条"))
                    .help(language.text("\(model.recordsCount) 条"))
            } else {
                footerValue(language.text("\(model.recordsCount) 条"))
            }
            gap
            Button { issueDetail = .permissions } label: {
                Text(model.restrictedCounts(in: language))
                    .foregroundStyle(model.permissionIssueCount > 0 ? Color.orange : Color.secondary)
                    .fixedSize()
            }
            .buttonStyle(BrowseButtonStyle(tint: .orange))
            .disabled(model.permissionIssueCount == 0)
            .help(language.text("查看访问受限的路径") + " · " + model.restrictedSummary(in: language))
            .accessibilityIdentifier("restricted-results")
            gap
            Button { issueDetail = .errors } label: {
                Text(language.text(ScanIssueCategory.errors.label) + " " + errors.formatted(.number.locale(language.locale)))
                    .lineLimit(1).minimumScaleFactor(0.8).foregroundStyle(errors > 0 ? Color.red : Color.secondary)
            }
            .buttonStyle(BrowseButtonStyle(tint: .red))
            .disabled(errors == 0)
            .help(language.text("查看错误路径"))
            .accessibilityIdentifier("scan-errors")
            gap
            AllocationProbeCountButton(probes: probes, locationID: location.id,
                                       isMonitoring: model.isMonitoring) {
                probeLocation = location
            }
            gap
            QueryTimingLabel(updates: model.queryTimingUpdates)
            gap
            if compact {
                Label(calibrationTime, systemImage: "checkmark.circle")
                    .lineLimit(1).minimumScaleFactor(0.8)
                    .accessibilityLabel(language.text("校准 \(calibrationTime)"))
                    .help(language.text("校准 \(calibrationTime)"))
            } else {
                footerValue(language.text("校准 \(calibrationTime)"))
            }
            gap
            Text(language.text("只读")).fixedSize()
        }
        .font(zoom.caption2.monospacedDigit())
        .foregroundStyle(.secondary)
        .padding(.horizontal, zoom.points(2))
    }

    private var gap: some View { Spacer(minLength: zoom.points(4)) }

    private func footerValue(_ value: String) -> some View {
        Text(value).lineLimit(1).minimumScaleFactor(0.8).help(value)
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

private struct DirectoryMetrics: View {
    @Environment(\.interfaceScale) private var zoom
    @Environment(\.interfaceLanguage) private var language
    let model: IndexViewModel
    let history: VolumeHistoryModel
    var selection: TimelineSelection?
    var timelinePage: HistoricalDirectoryPage?
    var historicalOccupancy: HistoricalOccupancy = .unavailable
    var timelineDiskReport: VolumeCapacityReport?

    var body: some View {
        let totals = model.currentDirectoryTotals
        let supplemented = model.restrictedSizes.keys.contains {
            PathRules.contains($0.path, under: model.currentDirectoryPath)
        }
        let partial = model.restrictedSizes.contains {
            $0.value.partialGeneration != nil && PathRules.contains($0.key.path, under: model.currentDirectoryPath)
        }
        let change = timelinePage?.change
        let historicalNet = change?.coverage.from == nil ? nil : change?.net
        let historicalRate: Double? = if let change, let from = change.coverage.from, let through = change.coverage.through,
                                          !change.coverage.incomplete, through > from {
            Double(change.net) / through.timeIntervalSince(from)
        } else { nil }
        let selected = selection != nil
        return HStack(spacing: zoom.points(7)) {
            if selected {
                let accuracy: String.LocalizationValue = if timelinePage?.estimateInterrupted == true {
                    "回推时段有记录缺口"
                } else if timelinePage?.coverageSummarized == true {
                    "历史覆盖不完整"
                } else {
                    timelinePage?.directory.detailsMissing == true ? "明细缺失" : "历史估算"
                }
                switch historicalOccupancy {
                case .directory(let bytes):
                    MetricView(title: language.text("目录占用"), value: language.text("约 \(language.bytes(bytes))"),
                               detail: language.text(accuracy))
                case let .children(bytes, count, total):
                    MetricView(title: language.text("可估算子目录小计"), value: language.text("约 \(language.bytes(bytes))"),
                               detail: language.text("\(count)/\(total) 个子目录可估算"))
                case .unavailable:
                    MetricView(title: language.text("目录占用"), value: "—", detail: language.text(accuracy))
                }
            } else {
                MetricView(
                title: language.text(supplemented ? "仅普通索引去重" : "当前目录占用"),
                value: totals.map { language.bytes($0.uniqueAllocatedSize) } ?? "—",
                detail: totals.map {
                    partial ? language.text("含部分统计 · 按路径 ≥\(language.bytes($0.allocatedSize))")
                        : supplemented ? language.text("含受限汇总 · 按路径 \(language.bytes($0.allocatedSize))")
                        : language.text("去重估算 · 按路径 \(language.bytes($0.allocatedSize))")
                } ?? language.text("正在读取索引")
            )
                .help(totals.map { language.text("逻辑大小 \(language.bytes($0.logicalSize))") } ?? language.text("正在读取索引"))
            }
            DiskAvailabilityMetric(history: history, interval: model.changeInterval,
                                   availableCapacity: model.availableCapacity, totalCapacity: model.totalCapacity,
                                   historical: selected, historicalReport: timelineDiskReport)
            MetricView(
                title: language.text(selected ? "目录净变化" : "当前目录净变化"),
                value: selected ? historicalNet.map(language.signedBytes) ?? "—"
                    : model.recordsCount > 0 && model.intervalAvailable ? language.signedBytes(model.intervalChangeBytes) : "—",
                detail: selected ? language.text(change?.coverage.incomplete == true ? "部分记录" : "所选时段") : language.text(model.changeInterval.label),
                tint: MetricView.changeTint(selected ? historicalNet ?? 0 : model.intervalChangeBytes)
            )
            MetricView(
                title: language.text(selected ? "目录净速率" : "当前目录净速率"),
                value: selected ? historicalRate.map(language.rate) ?? "—"
                    : model.recordsCount > 0 && model.shortHistoryAvailable ? language.rate(model.directoryRatePerSecond) : "—",
                detail: language.text(selected ? "所选时段平均值" : model.stoppedAt == nil ? "最近 60 秒 · 实时变化" : "停止时的读数"),
                tint: MetricView.changeTint(selected ? historicalNet ?? 0 : Int64(model.directoryRatePerSecond.rounded()))
            )
        }
    }
}
