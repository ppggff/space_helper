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
        .onChange(of: ObjectIdentifier(model), initial: true) {
            model.confirmLargeDirectory = { [weak owner = catalog] path, count in
                guard let catalog = owner else { return false }
                return await Self.confirmOpen(path, count: count, language: catalog.interfaceLanguage)
            }
        }
        .onChange(of: model.query) { model.refresh() }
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
                                   analysisSort: $catalog.dashboardView.analysisSort)
            case .map: SpaceMapView(model: model, volumeHistory: catalog.selectedVolumeHistory,
                                    style: $catalog.spaceMapStyle, swipeUpdates: swipes, scope: scope,
                                    minimumMB: $catalog.spaceMapMinimumMB)
            case .changes:
                ChangeView(model: model, volumeHistory: catalog.selectedVolumeHistory, scope: scope,
                           preferences: $catalog.dashboardView)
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
