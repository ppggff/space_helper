import Combine
import SwiftUI
import SpaceHelperCore

private struct SearchIconAppearance: ViewModifier {
    static let height: CGFloat = 22
    static let width: CGFloat = 23

    func body(content: Content) -> some View {
        content.font(.caption2.weight(.medium))
            .foregroundStyle(.secondary)
            .opacity(0.75)
            .frame(width: Self.width, height: Self.height)
            .contentShape(Rectangle())
    }
}

private struct SearchMenuAppearance: ViewModifier {
    @State private var hovering = false

    func body(content: Content) -> some View {
        content
            .menuStyle(.borderlessButton)
            .menuIndicator(.hidden)
            .controlSize(.small)
            .fixedSize()
            .opacity(hovering ? 0.85 : 0.58)
            .frame(width: SearchIconAppearance.width, height: SearchIconAppearance.height)
            .contentShape(Rectangle())
            .background(Color.primary.opacity(hovering ? 0.09 : 0),
                        in: RoundedRectangle(cornerRadius: 5))
            .onHover { hovering = $0 }
    }
}

private struct QueryTimingLabel: View {
    @Environment(\.interfaceLanguage) private var language
    @State private var milliseconds: Double = 0
    let updates: AnyPublisher<Double, Never>

    var body: some View {
        let duration = milliseconds > 0 ? UIFormat.milliseconds(milliseconds) : "—"
        let title = language.text("查询 \(duration)")
        Text(title).lineLimit(1).frame(width: 72, alignment: .leading).help(title)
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
            Text(title).lineLimit(1)
        }
        .buttonStyle(BrowseButtonStyle())
        .help(language.text("查看复测文件清单"))
        .accessibilityIdentifier("allocation-probe-count")
        .frame(width: 104, alignment: .leading)
    }
}

struct ContentView: View {
    @Environment(\.interfaceLanguage) private var language
    @ObservedObject var catalog: MonitoringCatalog
    let openSettings: () -> Void
    let searchExpanded: Bool
    let searchFocusRequest: Int
    let expandSearch: () -> Void
    let dismissSearch: () -> Void
    @State private var issueDetail: ScanIssueCategory?
    @State private var probeLocation: MonitorLocation?
    @State private var pendingStop: MonitorLocation?
    @State private var storageScopes: [DashboardPane: DashboardStorageScope] = [:]
    @State private var directoryMode = DirectoryTableMode.contents
    @State private var rapidChangeDirection = RapidChangeDirection.growth
    @State private var rapidChangeSort = RapidChangeSort()

    private var model: IndexViewModel { catalog.selectedModel }
    private var showsSearch: Bool { model.isMonitoring && (searchExpanded || !model.query.isEmpty) }

    var body: some View {
        VStack(spacing: 8) {
            HStack(spacing: 6) {
                monitoringLocation.lineLimit(1).help(model.rootPath)
                if showsSearch {
                    searchBar
                } else {
                    monitoringAddress.frame(maxWidth: .infinity, alignment: .leading)
                    Button(action: expandSearch) { searchIcon("magnifyingglass") }
                        .buttonStyle(BrowseButtonStyle(tint: .primary))
                        .disabled(!model.isMonitoring)
                        .accessibilityLabel(language.text("搜索"))
                        .accessibilityIdentifier("show-search")
                        .help(language.text("搜索 · ⌘F 或 /"))
                }
                monitoringButton
                Button(language.text("设置"), action: openSettings)
            }
            DirectoryBreadcrumb(root: model.rootPath, rootName: catalog.selectedLocation.displayName(in: language),
                                path: model.isMonitoring ? model.currentDirectoryPath : model.rootPath, trail: model.directoryTrail,
                                model: model, canBrowse: model.isMonitoring, compact: true, open: { model.openDirectory($0) })

            if !model.isMonitoring || model.query.isEmpty {
                if model.isMonitoring { directoryMetrics.opacity(model.isNavigating ? 0.62 : 1) }
                dashboard
            } else {
                DirectoryTableView(model: model, volumeHistory: catalog.volumeHistory)
            }

            footer
        }
        .padding(10)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .background(.quaternary.opacity(0.1))
        .onChange(of: model.query) { model.refresh() }
        .onChange(of: model.fuzzySearch) { if !model.query.isEmpty { model.refresh() } }
        .onChange(of: model.searchScope) { if !model.query.isEmpty { model.refresh() } }
        .alert(language.text("停止监控？"), isPresented: Binding(get: { pendingStop != nil }, set: {
            if !$0 { pendingStop = nil }
        }), presenting: pendingStop) { location in
            Button(language.text("取消"), role: .cancel) {}.keyboardShortcut(.defaultAction)
            Button(language.text("停止"), role: .destructive) { catalog.model(for: location.id)?.stopMonitoring() }
        } message: { location in
            Text(language.text("将停止监控“\(location.displayName(in: language))”。已有索引和历史会保留。"))
        }
        .sheet(item: $issueDetail) { category in
            ScanIssueDetailsView(model: model, category: category)
        }
        .sheet(item: $probeLocation) { location in
            if let model = catalog.model(for: location.id) {
                AllocationProbeList(location: location, model: model, probes: catalog.allocationProbes)
            }
        }
    }

    private var monitoringAddress: some View {
        Text(verbatim: model.rootPath)
            .font(.caption).foregroundStyle(.secondary)
            .lineLimit(1).truncationMode(.middle)
            .help(model.rootPath)
            .pathContextMenu(model.rootPath, detail: .folder(model))
    }

    @ViewBuilder private var monitoringButton: some View {
        if model.isMonitoring {
            Button(language.text("停止")) { pendingStop = catalog.selectedLocation }
                .disabled(model.isStopping)
        } else {
            Button(language.text("开始"), action: catalog.toggleSelectedMonitoring)
                .help(language.text(catalog.selectedLocation.kind == .startupVolume
                                    ? "监控启动磁盘" : "开始监控当前位置"))
                .disabled(model.isStopping || !catalog.selectedLocation.isEnabled)
                .keyboardShortcut(.defaultAction)
        }
    }

    private var dashboard: some View {
        DashboardWorkspace(arrangement: $catalog.dashboardArrangement) { pane, swipes in
            let scope = Binding(get: { storageScopes[pane] ?? (model.isMonitoring ? .directory : .disk) },
                                set: { storageScopes[pane] = $0 })
            switch pane {
            case .directory:
                DirectoryTableView(model: model, volumeHistory: catalog.volumeHistory, swipeUpdates: swipes,
                                   storageScope: scope, directoryMode: $directoryMode,
                                   rapidChangeThreshold: $catalog.rapidChangeThreshold, rapidChangeDirection: $rapidChangeDirection,
                                   rapidChangeSort: $rapidChangeSort)
            case .map: SpaceMapView(model: model, volumeHistory: catalog.volumeHistory,
                                    style: $catalog.spaceMapStyle, swipeUpdates: swipes, scope: scope,
                                    startupModel: catalog.startupVolumeModel,
                                    minimumAllocated: catalog.spaceMapMinimumAllocated)
            case .changes:
                ChangeView(model: model, volumeHistory: catalog.volumeHistory, swipeUpdates: swipes,
                           scope: scope)
            }
        }
    }

    private var searchBar: some View {
        // The box can draw taller without changing the toolbar's layout height.
        Color.clear
            .frame(height: SearchIconAppearance.height)
            .overlay {
                HStack(spacing: 2) {
                    Group {
                        if model.isLoading {
                            ProgressView().controlSize(.mini)
                                .accessibilityLabel(language.text("正在读取索引"))
                        } else {
                            Image(systemName: "magnifyingglass")
                                .font(.caption).foregroundStyle(.secondary)
                                .accessibilityHidden(true)
                        }
                    }
                    .frame(width: 16)
                    WindowSearchField(text: Binding(get: { model.query }, set: { model.query = $0 }),
                                      enabled: model.isMonitoring, focusRequest: searchFocusRequest,
                                      submit: model.refresh, remember: catalog.rememberSearch)
                        .frame(maxWidth: .infinity)
                        .frame(height: 24)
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
                .padding(.horizontal, 8)
                .frame(height: 28)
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
        if catalog.locations.count > 1 {
            Menu {
                Picker(language.text("监控位置"), selection: Binding(get: { catalog.selectedID }, set: catalog.select)) {
                    ForEach(catalog.locations) { location in
                        Text(location.displayName(in: language)).tag(location.id)
                    }
                }
                .labelsHidden()
            } label: {
                Text(catalog.selectedLocation.displayName(in: language))
                    .font(.headline)
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .frame(maxWidth: 240, alignment: .leading)
            }
            .menuStyle(.borderlessButton)
            .fixedSize()
            .accessibilityLabel(language.text("监控位置"))
            .accessibilityValue(catalog.selectedLocation.displayName(in: language))
            .accessibilityIdentifier("monitoring-location")
            .pathContextMenu(model.rootPath, detail: .folder(model))
        } else {
            Text(catalog.selectedLocation.displayName(in: language)).font(.headline)
                .pathContextMenu(model.rootPath, detail: .folder(model))
        }
    }

    private var footer: some View {
        let errors = max(model.issueCount - model.permissionIssueCount, model.errorText == nil ? 0 : 1)
        let calibrationTime = model.lastCalibrationDurationMilliseconds > 0 ? UIFormat.milliseconds(model.lastCalibrationDurationMilliseconds) : "—"
        return HStack(spacing: 6) {
            footerValue(language.text(model.statusMessage), width: 142)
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
        .font(.caption2.monospacedDigit())
        .foregroundStyle(.secondary)
        .padding(.horizontal, 2)
    }

    private func footerValue(_ value: String, width: CGFloat) -> some View {
        Text(value).lineLimit(1).frame(width: width, alignment: .leading).help(value)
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
        .frame(width: width, alignment: .leading)
    }

    private var directoryMetrics: some View {
        let totals = model.currentDirectoryTotals
        return HStack(spacing: 7) {
            MetricView(
                title: language.text("当前目录占用"),
                value: totals.map { language.bytes($0.uniqueAllocatedSize) } ?? "—",
                detail: totals.map { language.text("去重估算 · 按路径 \(language.bytes($0.allocatedSize))") } ?? language.text("正在读取索引")
            )
            .help(totals.map { language.text("逻辑大小 \(language.bytes($0.logicalSize))") } ?? language.text("正在读取索引"))
            DiskAvailabilityMetric(history: catalog.volumeHistory, interval: model.changeInterval,
                                   availableCapacity: model.availableCapacity, totalCapacity: model.totalCapacity)
            MetricView(
                title: language.text("当前目录净变化"),
                value: language.signedBytes(model.intervalChangeBytes),
                detail: language.text(model.changeInterval.label),
                tint: MetricView.changeTint(model.intervalChangeBytes)
            )
            MetricView(
                title: language.text("当前目录净速率"),
                value: language.rate(model.directoryRatePerSecond),
                detail: language.text("最近 60 秒 · 实时变化"),
                tint: MetricView.changeTint(Int64(model.directoryRatePerSecond.rounded()))
            )
        }
    }
}
