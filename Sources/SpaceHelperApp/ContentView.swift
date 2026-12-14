import Combine
import SwiftUI
import SpaceHelperCore

private struct QueryTimingLabel: View {
    @Environment(\.interfaceScale) private var zoom
    @Environment(\.interfaceLanguage) private var language
    @State private var milliseconds: Double = 0
    let updates: AnyPublisher<Double, Never>

    var body: some View {
        let duration = milliseconds > 0 ? UIFormat.milliseconds(milliseconds) : "—"
        let title = language.text("查询 \(duration)")
        Text(title).lineLimit(1).frame(width: zoom.points(72), alignment: .leading).help(title)
            .onReceive(updates) { if milliseconds != $0 { milliseconds = $0 } }
    }
}

private struct AllocationProbeCountButton: View {
    @Environment(\.interfaceScale) private var zoom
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
            Text(title).lineLimit(1)
        }
        .buttonStyle(BrowseButtonStyle())
        .help(language.text("查看复测文件清单"))
        .accessibilityIdentifier("allocation-probe-count")
        .frame(width: zoom.points(104), alignment: .leading)
    }
}

struct ContentView: View {
    @Environment(\.interfaceScale) private var zoom
    @Environment(\.interfaceLanguage) private var language
    @ObservedObject var catalog: MonitoringCatalog
    let model: IndexViewModel
    @State private var issueDetail: ScanIssueCategory?
    @State private var probeLocation: MonitorLocation?

    var body: some View {
        VStack(spacing: zoom.points(8)) {
            if catalog.settingsReadFailed {
                Text(language.text("无法读取原设置，已暂停保存。请检查设置文件并重新启动。"))
                    .foregroundStyle(.orange)
            }
            if !catalog.selectedLocation.isDisk {
                DirectoryBreadcrumb(root: model.rootPath, rootName: catalog.selectedLocation.displayName(in: language),
                                    path: model.currentDirectoryPath, trail: model.directoryTrail,
                                    model: model, compact: true, open: { model.openDirectory($0) })
            }

            if !model.canBrowseIndex || model.query.isEmpty {
                if catalog.selectedLocation.isDisk {
                    DiskMetrics(history: catalog.selectedVolumeHistory, interval: model.changeInterval,
                                availableCapacity: model.availableCapacity, totalCapacity: model.totalCapacity,
                                mounted: catalog.selectedLocation.isMounted)
                } else {
                    DirectoryMetrics(model: model, history: catalog.selectedVolumeHistory)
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
        .onChange(of: model.query) { model.refresh() }
        .onChange(of: model.fuzzySearch) { if !model.query.isEmpty { model.refresh() } }
        .onChange(of: model.searchScope) { if !model.query.isEmpty { model.refresh() } }
        .sheet(item: $issueDetail) { category in
            ScanIssueDetailsView(model: model, category: category).scaleAppSheet()
        }
        .sheet(item: $probeLocation) { location in
            if let model = catalog.model(for: location.id) {
                AllocationProbeList(location: location, model: model, probes: catalog.allocationProbes).scaleAppSheet()
            }
        }
    }

    private var dashboard: some View {
        let isDisk = catalog.selectedLocation.isDisk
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
                                   rapidChangeSort: $catalog.dashboardView.rapidChangeSort)
            case .map: SpaceMapView(model: model, volumeHistory: catalog.selectedVolumeHistory,
                                    style: $catalog.spaceMapStyle, swipeUpdates: swipes, scope: scope,
                                    minimumMB: $catalog.spaceMapMinimumMB)
            case .changes:
                ChangeView(model: model, volumeHistory: catalog.selectedVolumeHistory, scope: scope)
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
        let errors = max(model.issueCount - model.permissionIssueCount, model.errorText == nil ? 0 : 1)
        let calibrationTime = model.lastCalibrationDurationMilliseconds > 0 ? UIFormat.milliseconds(model.lastCalibrationDurationMilliseconds) : "—"
        let stopTime = model.stoppedAt?.formatted(.dateTime.year().month().day().hour().minute().locale(language.locale))
        return HStack(spacing: zoom.points(6)) {
            if let stopTime, !model.isStopping {
                footerValue(language.text("已停止 · \(stopTime)"), width: 160)
            } else {
                footerValue(language.text(model.statusMessage), width: 142)
            }
            footerValue(language.text("\(model.recordsCount) 条"), width: 76)
            if !model.restrictedSizes.isEmpty {
                Button { issueDetail = .permissions } label: {
                    Text(language.text("受限 \(model.permissionIssueCount)"))
                        .foregroundStyle(.orange).lineLimit(1).monospacedDigit()
                }
                .buttonStyle(BrowseButtonStyle(tint: .orange))
                .frame(width: zoom.points(80), alignment: .leading)
                .help(language.text("查看访问受限的路径") + " · " + model.restrictedSummary(in: language))
                .accessibilityIdentifier("restricted-results")
            } else {
                issueButton(.permissions, count: model.permissionIssueCount, width: 80, tint: .orange)
            }
            issueButton(.errors, count: errors, width: 64, tint: .red)
            AllocationProbeCountButton(probes: probes, locationID: location.id,
                                       isMonitoring: model.isMonitoring) {
                probeLocation = location
            }
            QueryTimingLabel(updates: model.queryTimingUpdates)
            footerValue(language.text("校准 \(calibrationTime)"), width: 72)
            Spacer(minLength: 0)
            Text(language.text("只读"))
        }
        .font(zoom.caption2.monospacedDigit())
        .foregroundStyle(.secondary)
        .padding(.horizontal, zoom.points(2))
    }

    private func footerValue(_ value: String, width: CGFloat) -> some View {
        Text(value).lineLimit(1).frame(width: zoom.points(width), alignment: .leading).help(value)
    }

    private func issueButton(_ category: ScanIssueCategory, count: Int, width: CGFloat, tint: Color) -> some View {
        Button {
            issueDetail = category
        } label: {
            Text(language.text(category.label) + " " + count.formatted(.number.locale(language.locale)))
                .lineLimit(1)
                .foregroundStyle(count > 0 ? tint : .secondary)
        }
        .buttonStyle(BrowseButtonStyle(tint: tint))
        .disabled(count == 0)
        .help(category == .permissions ? language.text("查看访问受限的路径") : language.text("查看错误路径"))
        .frame(width: zoom.points(width), alignment: .leading)
    }
}

private struct DirectoryMetrics: View {
    @Environment(\.interfaceScale) private var zoom
    @Environment(\.interfaceLanguage) private var language
    let model: IndexViewModel
    let history: VolumeHistoryModel

    var body: some View {
        let totals = model.currentDirectoryTotals
        let supplemented = model.restrictedSizes.keys.contains {
            PathRules.contains($0.path, under: model.currentDirectoryPath)
        }
        let partial = model.restrictedSizes.contains {
            $0.value.partialGeneration != nil && PathRules.contains($0.key.path, under: model.currentDirectoryPath)
        }
        return HStack(spacing: zoom.points(7)) {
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
            DiskAvailabilityMetric(history: history, interval: model.changeInterval,
                                   availableCapacity: model.availableCapacity, totalCapacity: model.totalCapacity)
            MetricView(
                title: language.text("当前目录净变化"),
                value: model.recordsCount > 0 && model.intervalAvailable ? language.signedBytes(model.intervalChangeBytes) : "—",
                detail: language.text(model.changeInterval.label),
                tint: MetricView.changeTint(model.intervalChangeBytes)
            )
            MetricView(
                title: language.text("当前目录净速率"),
                value: model.recordsCount > 0 && model.shortHistoryAvailable ? language.rate(model.directoryRatePerSecond) : "—",
                detail: language.text(model.stoppedAt == nil ? "最近 60 秒 · 实时变化" : "停止时的读数"),
                tint: MetricView.changeTint(Int64(model.directoryRatePerSecond.rounded()))
            )
        }
    }
}
