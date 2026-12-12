import Combine
import SwiftUI
import SpaceHelperCore

private struct SearchIconAppearance: ViewModifier {
    @Environment(\.interfaceScale) private var zoom
    static let height: CGFloat = 22
    static let width: CGFloat = 23

    func body(content: Content) -> some View {
        content.font(zoom.caption2.weight(.medium))
            .foregroundStyle(.secondary)
            .opacity(0.75)
            .frame(width: zoom.points(Self.width), height: zoom.points(Self.height))
            .contentShape(Rectangle())
    }
}

private struct SearchMenuAppearance: ViewModifier {
    @Environment(\.interfaceScale) private var zoom
    @State private var hovering = false

    func body(content: Content) -> some View {
        content
            .menuStyle(.borderlessButton)
            .menuIndicator(.hidden)
            .controlSize(zoom.smallControl)
            .fixedSize()
            .opacity(hovering ? 0.85 : 0.58)
            .frame(width: zoom.points(SearchIconAppearance.width), height: zoom.points(SearchIconAppearance.height))
            .contentShape(Rectangle())
            .background(Color.primary.opacity(hovering ? 0.09 : 0),
                        in: RoundedRectangle(cornerRadius: 5))
            .onHover { hovering = $0 }
    }
}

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
    let openSettings: () -> Void
    let addCustomLocation: () -> Void
    let searchExpanded: Bool
    let searchFocusRequest: Int
    let expandSearch: () -> Void
    let dismissSearch: () -> Void
    @State private var issueDetail: ScanIssueCategory?
    @State private var probeLocation: MonitorLocation?
    @State private var needsDiskAccess = false

    private var model: IndexViewModel { catalog.selectedModel }
    private var showsSearch: Bool { model.canBrowseIndex && (searchExpanded || !model.query.isEmpty) }

    var body: some View {
        VStack(spacing: zoom.points(8)) {
            if catalog.settingsReadFailed {
                Text(language.text("无法读取原设置，已暂停保存。请检查设置文件并重新启动。"))
                    .foregroundStyle(.orange)
            }
            HStack(spacing: zoom.points(6)) {
                monitoringLocation.lineLimit(1).help(model.rootPath)
                if showsSearch {
                    searchBar
                } else {
                    monitoringAddress.frame(maxWidth: .infinity, alignment: .leading)
                    if !catalog.selectedLocation.isDisk {
                        Button(action: expandSearch) { searchIcon("magnifyingglass") }
                            .buttonStyle(BrowseButtonStyle(tint: .primary))
                            .disabled(!model.canBrowseIndex)
                            .accessibilityLabel(language.text("搜索"))
                            .accessibilityIdentifier("show-search")
                            .help(language.text("搜索 · ⌘F 或 /"))
                    }
                }
                monitoringButton
                if !catalog.hasCustomLocations {
                    Button(language.text("添加自定义位置…"), action: addCustomLocation)
                        .help(language.text("选择一个文件夹，查看文件占用和变化。"))
                        .accessibilityIdentifier("add-first-monitoring-location")
                }
                Button(language.text("设置"), action: openSettings)
            }
            if !catalog.selectedLocation.isDisk {
                DirectoryBreadcrumb(root: model.rootPath, rootName: catalog.selectedLocation.displayName(in: language),
                                    path: model.currentDirectoryPath, trail: model.directoryTrail,
                                    model: model, compact: true, open: { model.openDirectory($0) })
            }

            if !showsSearch || model.query.isEmpty {
                if catalog.selectedLocation.isDisk {
                    DiskMetrics(history: catalog.selectedVolumeHistory, interval: model.changeInterval,
                                availableCapacity: model.availableCapacity, totalCapacity: model.totalCapacity,
                                mounted: catalog.selectedLocation.isMounted)
                } else {
                    directoryMetrics
                }
                dashboard
            } else {
                DirectoryTableView(model: model, volumeHistory: catalog.volumeHistory)
            }

            footer
        }
        .padding(zoom.points(10))
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .background(.quaternary.opacity(0.1))
        .onChange(of: model.query) { model.refresh() }
        .onChange(of: model.fuzzySearch) { if !model.query.isEmpty { model.refresh() } }
        .onChange(of: model.searchScope) { if !model.query.isEmpty { model.refresh() } }
        .alert(language.text("需要完全磁盘访问"), isPresented: $needsDiskAccess) {
            Button(language.text("打开系统设置"), action: DiskAccessSettings.openFullDiskAccess)
            Button(language.text("重新验证"), action: startFolders)
            Button(language.text("取消"), role: .cancel) {}.keyboardShortcut(.defaultAction)
        } message: {
            Text(language.text("启用 Space Helper 的完全磁盘访问后，返回这里重新验证。"))
        }
        .sheet(item: $issueDetail) { category in
            ScanIssueDetailsView(model: model, category: category).scaleAppSheet()
        }
        .sheet(item: $probeLocation) { location in
            if let model = catalog.model(for: location.id) {
                AllocationProbeList(location: location, model: model, probes: catalog.allocationProbes).scaleAppSheet()
            }
        }
    }

    private var monitoringAddress: some View {
        Text(verbatim: model.rootPath)
            .font(zoom.caption).foregroundStyle(.secondary)
            .lineLimit(1).truncationMode(.middle)
            .help(model.rootPath)
            .pathContextMenu(model.rootPath, detail: catalog.selectedLocation.isDisk ? nil : .folder(model))
    }

    @ViewBuilder private var monitoringButton: some View {
        if catalog.stoppingFiles && !catalog.fileMonitoringRequested {
            Button(language.text("正在停止…")) {}.disabled(true)
        } else if catalog.fileMonitoringRequested {
            if let warning = catalog.diskAccessStatus.failureMessage {
                Button(language.text("重新验证")) { _ = catalog.verifyDiskAccess() }
                    .help(language.text(warning))
            }
            Button(language.text("停止"), action: catalog.stopFolderMonitoring)
                .help(language.text("停止监控所有文件夹"))
                .accessibilityIdentifier("stop-all-folders")
        } else {
            Button(language.text("开始监控文件夹"), action: startFolders)
                .disabled(catalog.enabledFileLocations.isEmpty)
                .accessibilityIdentifier("start-all-folders")
        }
    }

    private func startFolders() {
        if !catalog.startFolderMonitoring() { needsDiskAccess = true }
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

    private var searchBar: some View {
        // The box can draw taller without changing the toolbar's layout height.
        Color.clear
            .frame(height: zoom.points(SearchIconAppearance.height))
            .overlay {
                HStack(spacing: zoom.points(2)) {
                    Group {
                        if model.isLoading {
                            ProgressView().controlSize(zoom.miniControl)
                                .accessibilityLabel(language.text("正在读取索引"))
                        } else {
                            Image(systemName: "magnifyingglass")
                                .font(zoom.caption).foregroundStyle(.secondary)
                                .accessibilityHidden(true)
                        }
                    }
                    .frame(width: zoom.points(16))
                    WindowSearchField(text: Binding(get: { model.query }, set: { model.query = $0 }),
                                      enabled: model.canBrowseIndex, focusRequest: searchFocusRequest,
                                      submit: model.refresh, remember: catalog.rememberSearch)
                        .frame(maxWidth: .infinity)
                        .frame(height: zoom.points(24))
                    if !model.query.isEmpty {
                        Button {
                            model.query = ""
                            expandSearch()
                        } label: {
                            searchIcon("xmark.circle.fill")
                        }
                        .buttonStyle(BrowseButtonStyle(tint: .primary))
                        .accessibilityLabel(language.text("清空搜索"))
                        .accessibilityIdentifier("clear-search")
                        .help(language.text("清空搜索"))
                    }
                    searchHistoryMenu
                    searchScopeMenu
                    Button {
                        model.fuzzySearch.toggle()
                    } label: {
                        searchIcon("asterisk")
                    }
                    .buttonStyle(BrowseButtonStyle(selected: model.fuzzySearch, tint: .primary))
                    .accessibilityLabel(language.text("模糊匹配"))
                    .accessibilityAddTraits(model.fuzzySearch ? .isSelected : [])
                    .accessibilityIdentifier("fuzzy-search")
                    .help(language.text("模糊匹配：字符按顺序出现即可。词前加 = 要求连续匹配，例如 =config bak。"))
                    Button(action: dismissSearch) { searchIcon("chevron.up") }
                        .buttonStyle(BrowseButtonStyle(tint: .primary))
                        .accessibilityLabel(language.text("收起搜索"))
                        .accessibilityIdentifier("hide-search")
                        .help(language.text("收起搜索 · Esc"))
                }
                .padding(.horizontal, zoom.points(8))
                .frame(height: zoom.points(28))
                .dashboardCard()
            }
    }

    private var searchHistoryMenu: some View {
        let title = language.text("搜索历史")
        return Menu {
            if catalog.searchHistory.isEmpty {
                Text(language.text("暂无搜索历史"))
            } else {
                ForEach(catalog.searchHistory, id: \.self) { query in
                    Button {
                        catalog.rememberSearch(query)
                        model.query = query
                    } label: {
                        Text(verbatim: query)
                    }
                }
                Divider()
                Button(language.text("清空搜索历史"), action: catalog.clearSearchHistory)
            }
        } label: {
            searchIcon("clock.arrow.circlepath")
        }
        .modifier(SearchMenuAppearance())
        .accessibilityLabel(title)
        .accessibilityIdentifier("search-history")
        .help(title)
    }

    private var searchScopeMenu: some View {
        let scopeName = language.text(model.searchScope.label)
        return Menu {
            Picker(language.text("搜索范围"), selection: Binding(get: { model.searchScope }, set: { model.searchScope = $0 })) {
                ForEach(FileSearchScope.allCases, id: \.self) { scope in
                    Label(language.text(scope.label), systemImage: scope.symbol).tag(scope)
                }
            }
            .labelsHidden()
        } label: {
            searchIcon("folder")
        }
        .modifier(SearchMenuAppearance())
        .accessibilityLabel(language.text("搜索范围"))
        .accessibilityValue(scopeName)
        .accessibilityIdentifier("search-scope")
        .help(language.text("搜索范围：\(scopeName)"))
    }

    private func searchIcon(_ symbol: String) -> some View {
        Image(systemName: symbol).modifier(SearchIconAppearance())
    }

    @ViewBuilder private var monitoringLocation: some View {
        let folders = catalog.enabledFileLocations
        let title = catalog.selectedLocation.displayName(in: language)
        if folders.count > 1 {
            Menu {
                ForEach(folders) { folder in
                    Button { catalog.select(folder.id) } label: {
                        if folder.id == catalog.selectedID {
                            Label(folder.displayName(in: language), systemImage: "checkmark")
                        } else {
                            Text(folder.displayName(in: language))
                        }
                    }
                }
            } label: {
                Text(title).font(zoom.headline).truncationMode(.middle)
                    .frame(maxWidth: zoom.points(240), alignment: .leading)
            }
            .menuStyle(.borderlessButton)
            .fixedSize()
            .accessibilityLabel(language.text("监控位置"))
            .accessibilityValue(title)
            .accessibilityIdentifier("monitoring-location")
            .pathContextMenu(model.rootPath, detail: .folder(model))
        } else {
            Text(title).font(zoom.headline).truncationMode(.middle)
                .pathContextMenu(model.rootPath, detail: catalog.selectedLocation.isDisk ? nil : .folder(model))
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
            folderFooter
        }
    }

    private var folderFooter: some View {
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
            issueButton(.permissions, count: model.permissionIssueCount, width: 80, tint: .orange)
            issueButton(.errors, count: errors, width: 64, tint: .red)
            AllocationProbeCountButton(probes: catalog.allocationProbes, locationID: catalog.selectedID,
                                       isMonitoring: model.isMonitoring) {
                probeLocation = catalog.selectedLocation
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

    private var directoryMetrics: some View {
        let totals = model.currentDirectoryTotals
        return HStack(spacing: zoom.points(7)) {
            MetricView(
                title: language.text("当前目录占用"),
                value: totals.map { language.bytes($0.uniqueAllocatedSize) } ?? "—",
                detail: totals.map { language.text("去重估算 · 按路径 \(language.bytes($0.allocatedSize))") } ?? language.text("正在读取索引")
            )
            .help(totals.map { language.text("逻辑大小 \(language.bytes($0.logicalSize))") } ?? language.text("正在读取索引"))
            DiskAvailabilityMetric(history: catalog.selectedVolumeHistory, interval: model.changeInterval,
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
