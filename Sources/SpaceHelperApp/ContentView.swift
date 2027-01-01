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
    let location: MonitorLocation
    let ownerID: UUID
    let isMonitoring: Bool
    let open: () -> Void

    var body: some View {
        let count = isMonitoring && probes.discoveredLocations.contains(ownerID)
            ? probes.rows(of: location, ownerID: ownerID).count.formatted(.number.locale(language.locale))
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
    @State private var inspection = TrendInspection()
    private var timelineSelection: TimelineSelection? { inspection.selection }
    private var timelineIdentity: [String] { model.trendIdentity + [catalog.selectedID.uuidString] }
    @State private var timelineDirectory: TimelineDirectoryNavigation?
    @State private var timelineMode: DirectoryTableMode?
    @State private var timelineTableScope: DashboardStorageScope?
    @State private var analysisSettings = AnalysisOptions()
    @State private var timelineResult: TimelinePresentation?
    @State private var diskSearch = DiskSearch()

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
        guard let selection = timelineSelection else { return nil }
        let folder = historicalDirectory.path
        let page = catalog.pageDisks(for: model, at: folder)
        return TimelineRequest(selection: selection, directory: folder, identity: timelineIdentity + page.identity, source: inspection.source)
    }

    private var timelinePresentation: TimelinePresentation? {
        // Keep the previous page together while a different historical folder loads.
        guard let timelineResult, timelineSelection != nil,
              timelineResult.request.identity.starts(with: timelineIdentity) else { return nil }
        return timelineResult
    }

    private var pageDisks: PageDisks {
        let searchesAll = !model.query.isEmpty && model.searchScope == .location
        let folder = searchesAll ? model.rootPath : timelinePresentation?.request.directory ?? model.currentDirectoryPath
        let page = catalog.pageDisks(for: model, at: folder)
        return page.showingOwner(timelinePresentation?.ownerID)
    }

    var body: some View {
        let disks = pageDisks, counting = disks.counting
        let quality = timelinePresentation.map { $0.quality ?? ReadingQuality.history($0.page, omitted: $0.uncounted) }
            ?? counting.readingQuality
        VStack(spacing: zoom.points(8)) {
            ScopeConfirmationNotice(catalog: catalog, language: language)
            if catalog.settingsReadFailed {
                Text(language.text("无法读取原设置，已暂停保存。请检查设置文件并重新启动。"))
                    .foregroundStyle(.orange)
            }
            if !catalog.selectedLocation.isDisk {
                let navigation = historicalNavigation
                HStack(spacing: zoom.points(8)) {
                    DirectoryBreadcrumb(root: model.rootPath, rootName: catalog.selectedLocation.displayName(in: language),
                                        path: navigation?.path ?? model.currentDirectoryPath,
                                        trail: navigation?.trail ?? model.directoryTrail,
                                        model: navigation == nil ? model : nil, compact: true,
                                        open: navigation?.open ?? { model.openDirectory($0) })
                        .accessibilityIdentifier("directory-breadcrumb")
                    if let issue = quality.headerIssue {
                        Label(language.text(issue.label), systemImage: "exclamationmark.triangle")
                            .font(zoom.caption).foregroundStyle(.orange).lineLimit(1)
                            .accessibilityIdentifier("directory-quality")
                    }
                    if counting.isOffered {
                        DiskScopePicker(counting: counting, uncounted: timelineSelection == nil ? counting.uncounted : timelinePresentation?.uncounted ?? [])
                    }
                }
            }

            if !model.canBrowseIndex || model.query.isEmpty {
                if catalog.selectedLocation.isDisk {
                    DiskMetrics(history: catalog.selectedVolumeHistory, interval: model.changeInterval,
                                availableCapacity: model.availableCapacity, totalCapacity: model.totalCapacity,
                                mounted: catalog.activeCapacityIDs.contains(catalog.selectedID),
                                historical: timelinePresentation != nil, historicalReport: timelinePresentation?.diskReport)
                } else {
                    DirectoryMetrics(model: model, counting: counting, disk: disks.own, otherDisks: disks.others,
                                     selection: timelinePresentation?.effectiveSelection, timelinePage: timelinePresentation?.page,
                                     historicalOccupancy: timelinePresentation?.occupancy ?? .unavailable,
                                     timelineDiskReport: timelinePresentation?.diskReport) {
                        for pane in DashboardPane.allCases { catalog.dashboardView[pane] = .disk }
                        if timelineSelection != nil { timelineTableScope = .disk }
                    }
                }
                dashboard
            } else {
                DirectoryTableView(model: model, counting: counting, diskSearch: counting.isMerged ? diskSearch : nil)
            }

            HStack(spacing: zoom.points(4)) {
                MonitoringNotesButton {
                    catalog.additionalMonitoringAlerts(for: counting, historical: quality.basis == .history)
                }
                footer
            }
        }
        .environment(\.readingQuality, catalog.selectedLocation.isDisk ? nil : quality)
        .padding([.horizontal, .bottom], zoom.points(10))
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .background(.quaternary.opacity(0.1))
        .onChange(of: ObjectIdentifier(model), initial: true) {
            model.confirmLargeDirectory = { [weak owner = catalog] path, count in
                guard let catalog = owner else { return false }
                return await Self.confirmOpen(path, count: count, language: catalog.interfaceLanguage)
            }
        }
        .task(id: DiskSummaryKey(disks: disks.others, model: model)) {
            catalog.summarize(disks.others, as: ChangeSummary(interval: model.changeInterval, byPath: model.changesByPath,
                                                               merged: model.includesOtherDisks))
        }
        .task(id: DiskSearch.request(counting)) { await diskSearch.follow(DiskSearch.request(counting), counting: counting) }
        .onChange(of: model.query) {
            inspection.reset()
            model.refresh()
        }
        .onChange(of: timelineIdentity) { inspection.reset() }
        .onChange(of: timelineSelection) {
            if timelineSelection == nil {
                timelineDirectory = nil
                timelineMode = nil
                timelineTableScope = nil
            }
        }
        .task(id: timelineRequest) {
            guard let request = timelineRequest else { timelineResult = nil; return }
            let mode = timelineMode ?? (model.rapidFileVisit == nil ? catalog.dashboardView.directoryMode : .contents)
            let filters = DirectoryAnalysisFilters(settings: analysisSettings, threshold: catalog.rapidChangeThreshold,
                                                   direction: catalog.dashboardView.rapidChangeDirection)
            let page = catalog.pageDisks(for: model, at: request.directory)
            let deadline = ContinuousClock.now.advanced(by: mode == .analysis ? .seconds(30) : .seconds(15))
            let historicalOwner = await DiskReadWindow.$outerDeadline.withValue(deadline) {
                await page.forHistory(request.selection)
            }
            guard let disks = historicalOwner else {
                guard !Task.isCancelled, request == timelineRequest else { return }
                timelineResult = TimelinePresentation(request: request, page: nil, occupancy: .unavailable,
                                                      diskReport: nil, trend: nil, analysis: nil)
                return
            }
            let query = TimelineQuery(queries: disks.counting.queries, readVolume: { [disk = disks.own] in
                await disk.history.historicalReport(from: $0, through: $1, stored: disk.isAway)
            },
                disks: [disks.own] + disks.others,
                diskOnly: catalog.selectedLocation.isDisk, interval: model.changeInterval.seconds,
                liveDirectory: disks.counting.holder == nil ? model.currentDirectoryPath : nil, now: model.changeReferenceDate ?? Date(),
                filters: mode == .analysis ? filters : nil, previous: timelineResult)
            let result = await DiskReadWindow.$outerDeadline.withValue(deadline) { await query.load(request) }
            if !Task.isCancelled, result.matches(self.timelineRequest) {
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
                AllocationProbeList(location: location, ownerID: catalog.dataOwner(of: location)?.id ?? location.id, model: model, probes: catalog.allocationProbes).scaleAppSheet()
            }
        }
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
        let selection = timeline?.effectiveSelection
        let navigation = historicalNavigation
        let disks = pageDisks, all = [disks.own] + disks.others, counting = disks.counting
        return DashboardWorkspace(arrangement: $catalog.dashboardArrangement) { pane, swipes in
            let scope = isDisk ? nil : Binding(
                get: {
                    if pane == .directory, selection != nil, let timelineTableScope { return timelineTableScope }
                    return catalog.dashboardView[pane]
                },
                set: {
                    if pane == .directory, selection != nil { timelineTableScope = $0 }
                    else { catalog.dashboardView[pane] = $0 }
                }
            )
            switch pane {
            case .directory:
                DirectoryTableView(model: model, swipeUpdates: swipes,
                                   storageScope: scope, directoryMode: $catalog.dashboardView.directoryMode,
                                   rapidChangeThreshold: $catalog.rapidChangeThreshold,
                                   rapidChangeDirection: $catalog.dashboardView.rapidChangeDirection,
                                   rapidChangeDepth: $catalog.dashboardView.rapidChangeDepth,
                                   rapidChangeSort: $catalog.dashboardView.rapidChangeSort,
                                   analysisSort: $catalog.dashboardView.analysisSort, selection: selection,
                                   historicalNavigation: navigation, timelinePage: timeline?.page,
                                   historicalMode: $timelineMode,
                                   timelineFailed: timeline != nil && timeline?.page == nil,
                                   timelineDiskReports: timeline?.diskReports ?? [:], analysisSettings: $analysisSettings,
                                   historicalAnalysis: timeline?.analysis, disks: all, counting: counting)
            case .map: SpaceMapView(model: model, disks: all,
                                    style: $catalog.spaceMapStyle, swipeUpdates: swipes, scope: scope,
                                    minimumMB: $catalog.spaceMapMinimumMB, timelineSelection: selection, timelinePage: timeline?.page,
                                    historicalNavigation: navigation, timelineDiskReports: timeline?.diskReports ?? [:], counting: counting)
            case .changes:
                ChangeView(model: model, disks: all, scope: scope,
                           preferences: $catalog.dashboardView, inspection: $inspection,
                           loadingSelection: timelineRequest != timeline?.request,
                           presentedSelection: selection, timelinePage: timeline?.page,
                           historicalOccupancy: timeline?.occupancy ?? .unavailable,
                           historicalDirectory: timeline?.request.directory == model.currentDirectoryPath && counting.holder == nil
                               ? nil : timeline?.request.directory,
                           historicalTrend: timeline?.trend,
                           showHistoricalAnalysis: {
                               timelineTableScope = .directory
                               timelineMode = .analysis
                           },
                           openHistorical: { navigation?.open($0) },
                           timelineDiskReports: timeline?.diskReports ?? [:], counting: counting,
                           activityScope: { catalog.pageDisks(for: model, at: $0).counting })
            }
        }
    }

    @ViewBuilder private var footer: some View {
        if catalog.selectedLocation.isDisk {
            HStack(spacing: zoom.points(6)) {
                Text(language.text(catalog.activeCapacityIDs.contains(catalog.selectedID) ? "正在监控磁盘容量" : "磁盘未挂载"))
                Spacer(minLength: 0)
                Text(language.text("只读"))
            }
            .font(zoom.caption2)
            .foregroundStyle(.secondary)
            .padding(.horizontal, zoom.points(2))
        } else {
            FolderFooter(location: catalog.selectedLocation, ownerID: catalog.dataOwner(of: catalog.selectedLocation)?.id ?? catalog.selectedLocation.id, probes: catalog.allocationProbes, model: model,
                         issueDetail: $issueDetail, probeLocation: $probeLocation)
        }
    }
}

private struct FolderFooter: View {
    @Environment(\.interfaceScale) private var zoom
    @Environment(\.interfaceLanguage) private var language
    let location: MonitorLocation
    let ownerID: UUID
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
                footerValue(language.text(model.availability.stopMessage(at: stopTime)))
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
                    .foregroundStyle(.secondary)
                    .fixedSize()
            }
            .buttonStyle(BrowseButtonStyle())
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
            AllocationProbeCountButton(probes: probes, location: location, ownerID: ownerID,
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

/// Chooses whether the page also counts the other disks below the open folder.
private struct DiskScopePicker: View {
    @Environment(\.interfaceScale) private var zoom
    @Environment(\.interfaceLanguage) private var language
    let counting: DiskScope
    let uncounted: [UncountedDisk]

    var body: some View {
        if counting.isMerged, let note = UncountedDisk.note(uncounted, in: language) {
            Text(note).font(zoom.caption2).foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle).help(note)
                .accessibilityIdentifier("uncounted-disks")
        }
        let names = counting.mergeable.map(\.name).joined(separator: language.text("、"))
        Picker(language.text("统计的磁盘"), selection: Binding(get: { counting.model.includesOtherDisks },
                                                          set: { counting.model.includesOtherDisks = $0 })) {
            Text(language.text("仅本盘")).tag(false)
            Text(language.text("包含其他盘")).tag(true)
        }
        .pickerStyle(.segmented)
        .labelsHidden()
        .controlSize(zoom.smallControl)
        .fixedSize()
        .help(language.text("切换是否将 \(names) 计入当前目录的占用、变化和搜索结果。监控设置不变，可用空间始终分盘显示。"))
        .accessibilityIdentifier("disk-scope")
    }
}

private struct DirectoryMetrics: View {
    @Environment(\.readingQuality) private var quality
    @Environment(\.interfaceScale) private var zoom
    @Environment(\.interfaceLanguage) private var language
    let model: IndexViewModel
    let counting: DiskScope
    let disk: DiskReading
    let otherDisks: [DiskReading]
    var selection: TimelineSelection?
    var timelinePage: HistoricalDirectoryPage?
    var historicalOccupancy: HistoricalOccupancy = .unavailable
    var timelineDiskReport: VolumeCapacityReport?
    let showDisks: () -> Void

    var body: some View {
        let totals = counting.totals(model.currentDirectoryTotals)
        let liveChange = counting.change, rate = counting.rate, changeAvailable = counting.changeAvailable
        let sources = [model.directorySource] + counting.counted.compactMap(\.model)
        let supplemented = sources.contains { source in
            source.restrictedSizes.keys.contains { PathRules.contains($0.path, under: model.currentDirectoryPath) }
        }
        let partial = sources.contains { source in
            source.restrictedSizes.contains {
                $0.value.partialGeneration != nil && PathRules.contains($0.key.path, under: model.currentDirectoryPath)
            }
        }
        let change = timelinePage?.change
        let historicalNet = change?.coverage.from == nil ? nil : change?.net
        let historicalRate: Double? = if let change, let from = change.coverage.from, let through = change.coverage.through,
                                          !change.coverage.incomplete, through > from {
            Double(change.net) / through.timeIntervalSince(from)
        } else { nil }
        let selected = selection != nil
        let partialTotal = quality?.hasOmissions == true
        let provisional = quality?.notices.contains { [.pending, .offline, .rebuilding, .failed, .checkingShares].contains($0.issue) } == true
        return HStack(spacing: zoom.points(7)) {
            if selected {
                let accuracy: String.LocalizationValue = if timelinePage == nil {
                    "暂时无法读取"
                } else if timelinePage?.estimateInterrupted == true {
                    "回推时段有记录缺口"
                } else if timelinePage?.coverageSummarized == true {
                    "历史覆盖不完整"
                } else {
                    timelinePage?.directory.detailsMissing == true ? "明细缺失" : "历史估算"
                }
                switch historicalOccupancy {
                case .directory(let bytes):
                    MetricView(title: language.text(partialTotal ? "已计入目录小计" : "目录占用"), value: language.text("约 \(language.bytes(bytes))"),
                               detail: language.text(accuracy))
                case let .children(bytes, count, total):
                    MetricView(title: language.text("可估算子目录小计"), value: language.text("约 \(language.bytes(bytes))"),
                               detail: language.text("\(count)/\(total) 个子目录可估算"))
                case .unavailable:
                    MetricView(title: language.text("目录占用"), value: "—", detail: language.text(accuracy))
                }
            } else {
                let measure = model.allocationMeasure
                let restrictedEstimate = supplemented && measure == .estimated
                let checking = sources.contains { $0.cachedMonitoringStatus?.status.isCheckingReferences == true }
                MetricView(
                    title: language.text(partialTotal ? "已计入目录小计" : restrictedEstimate ? "仅普通索引去重" : "当前目录占用"),
                    value: totals.map {
                        let bytes = language.bytes(measure.bytes($0))
                        if provisional { return language.text("约 \(bytes)") }
                        return partial && measure == .byPath ? "≥" + bytes : bytes
                    } ?? "—",
                    detail: totals.map {
                        if measure == .byPath {
                            return supplemented ? language.text("按路径 · 普通索引去重 \(language.bytes($0.uniqueAllocatedSize))")
                                : language.text("按路径 · 去重估算 \(language.bytes($0.uniqueAllocatedSize))")
                        }
                        if checking { return language.text("正在核对克隆和硬链接…") }
                        return partial ? language.text("含部分统计 · 按路径 ≥\(language.bytes($0.allocatedSize))")
                            : supplemented ? language.text("含受限汇总 · 按路径 \(language.bytes($0.allocatedSize))")
                            : language.text("去重估算 · 按路径 \(language.bytes($0.allocatedSize))")
                    } ?? language.text("正在读取索引"),
                    allocationModel: model
                )
                .help(totals.map { language.text("逻辑大小 \(language.bytes($0.logicalSize))") + "\n" + language.text("文件数 \($0.fileCount.formatted(.number.locale(language.locale)))") } ?? language.text("正在读取索引"))
            }
            DiskAvailabilityMetric(disk: disk, others: otherDisks, history: disk.history, model: model, showInPanels: showDisks,
                                   historical: selected, historicalReport: timelineDiskReport)
            MetricView(
                title: language.text(partialTotal ? "已计入净变化" : selected ? "目录净变化" : "当前目录净变化"),
                value: selected ? historicalNet.map(language.signedBytes) ?? "—"
                    : model.directorySource.recordsCount > 0 && model.intervalAvailable && changeAvailable ? language.signedBytes(liveChange) : "—",
                detail: selected ? language.text(change?.coverage.incomplete == true ? "部分记录" : "所选时段") : language.text(model.changeInterval.label),
                tint: MetricView.changeTint(selected ? historicalNet ?? 0 : liveChange)
            )
            MetricView(
                title: language.text(selected ? "目录净速率" : "当前目录净速率"),
                value: selected ? historicalRate.map(language.rate) ?? "—"
                    : quality?.rateUnavailable != true && model.intervalAvailable && model.directorySource.recordsCount > 0 && model.directorySource.shortHistoryAvailable && !model.directorySource.isRestoringHistory && changeAvailable ? language.rate(rate) : "—",
                detail: language.text(selected ? "所选时段平均值" : model.stoppedAt == nil ? "最近 60 秒 · 实时变化" : "停止时的读数"),
                tint: MetricView.changeTint(selected ? historicalNet ?? 0 : Int64(rate.rounded()))
            )
        }
    }
}

struct ScopeConfirmationNotice: View {
    @ObservedObject var catalog: MonitoringCatalog
    let language: InterfaceLanguage

    var body: some View {
        if catalog.scopeSaveFailed {
            Text(language.text(MonitorLocationError.locationSaveFailed.message)).foregroundStyle(.red)
        }
        switch catalog.scopeConfirmation {
        case .waiting:
            Text(language.text("监控设置已保存，正在等待后台确认。"))
                .foregroundStyle(.secondary)
        case .failed:
            HStack {
                Text(language.text("后台尚未确认新设置，原监控范围可能仍然有效。"))
                    .foregroundStyle(.orange)
                Button(language.text("重试")) { catalog.confirmDiskSettingsIfNeeded() }
            }
        case nil:
            EmptyView()
        }
    }
}
