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
        Text(title).lineLimit(1).frame(width: 72, alignment: .leading).help(title)
            .onReceive(updates) { if milliseconds != $0 { milliseconds = $0 } }
    }
}

struct ContentView: View {
    @Environment(\.interfaceLanguage) private var language
    @ObservedObject var catalog: MonitoringCatalog
    let openSettings: () -> Void
    @State private var issueDetail: ScanIssueCategory?

    private var model: IndexViewModel { catalog.selectedModel }

    var body: some View {
        VStack(spacing: 8) {
            HStack(spacing: 6) {
                monitoringLocation
                Text(model.rootPath).font(.caption).foregroundStyle(.secondary)
                    .lineLimit(1).truncationMode(.middle).help(model.rootPath)
                    .pathContextMenu(model.rootPath, detail: .folder(model))
                Spacer()
                if model.isMonitoring { LocationPickerButton(catalog: catalog, title: "添加目录") }
                Button(language.text("设置"), action: openSettings)
                if model.isMonitoring {
                    Button(language.text("停止"), action: catalog.toggleSelectedMonitoring)
                        .disabled(model.isStopping)
                }
            }
            DirectoryBreadcrumb(root: model.rootPath, rootName: catalog.selectedLocation.displayName(in: language),
                                path: model.currentDirectoryPath, trail: model.directoryTrail,
                                model: model, canBrowse: model.isMonitoring, open: { model.openDirectory($0) })
                .padding(.horizontal, 4)
                .frame(height: 28)
                .dashboardCard()
            HStack(spacing: 7) {
                ZStack {
                    if model.isLoading {
                        ProgressView().controlSize(.mini)
                            .accessibilityLabel(language.text("正在读取索引"))
                    } else {
                        Image(systemName: "magnifyingglass")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .accessibilityHidden(true)
                    }
                }
                .frame(width: 16, height: 16)
                WindowSearchField(text: Binding(get: { model.query }, set: { model.query = $0 }), enabled: model.isMonitoring, submit: model.refresh)
                    .frame(maxWidth: .infinity)
                    .frame(height: 24)
                if !model.query.isEmpty {
                    Button {
                        model.query = ""
                    } label: {
                        Image(systemName: "xmark.circle.fill")
                            .foregroundStyle(.secondary)
                            .frame(width: 22, height: 24)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel(language.text("清空搜索"))
                    .help(language.text("清空搜索"))
                }
                Divider().frame(height: 14)
                searchControls
            }
            .padding(.horizontal, 8)
            .frame(height: 28)
            .dashboardCard()
            .disabled(!model.isMonitoring)
            .onChange(of: model.query) { model.refresh() }
            .onChange(of: model.fuzzySearch) { if !model.query.isEmpty { model.refresh() } }
            .onChange(of: model.searchScope) { if !model.query.isEmpty { model.refresh() } }

            if model.isMonitoring {
                if model.query.isEmpty {
                    directoryMetrics.opacity(model.isNavigating ? 0.62 : 1)
                    DashboardWorkspace(arrangement: $catalog.dashboardArrangement) { pane in
                        switch pane {
                        case .directory: DirectoryTableView(model: model)
                        case .map: SpaceMapView(model: model, style: $catalog.spaceMapStyle)
                        case .changes: ChangeView(model: model)
                        }
                    }
                    .opacity(model.isNavigating ? 0.62 : 1)
                    .allowsHitTesting(!model.isNavigating)
                    .accessibilityHidden(model.isNavigating)
                } else {
                    DirectoryTableView(model: model)
                }
            } else {
                VStack(spacing: 8) {
                    Image(systemName: "externaldrive.badge.wifi")
                        .font(.system(size: 32))
                        .foregroundStyle(.secondary)
                    Text(language.text("选择监控位置")).font(.headline)
                    HStack {
                        Button(catalog.selectedLocation.kind == .startupVolume ? language.text("监控启动磁盘") : language.text("开始监控当前位置"),
                               action: catalog.toggleSelectedMonitoring)
                            .disabled(model.isStopping || !catalog.selectedLocation.isEnabled)
                            .keyboardShortcut(.defaultAction)
                        LocationPickerButton(catalog: catalog)
                    }
                }
                .frame(maxWidth: .infinity, minHeight: 280, maxHeight: .infinity)
            }

            footer
        }
        .padding(10)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .background(.quaternary.opacity(0.1))
        .sheet(item: $issueDetail) { category in
            ScanIssueDetailsView(model: model, category: category)
        }
    }

    private var searchControls: some View {
        let scopeName = language.text(model.searchScope.label)
        return HStack(spacing: 4) {
            Toggle(
                language.text("模糊匹配"),
                isOn: Binding(get: { model.fuzzySearch }, set: { model.fuzzySearch = $0 })
            )
            .toggleStyle(.button)
            .help(language.text("模糊匹配：字符按顺序出现即可。词前加 = 要求连续匹配，例如 =config bak。"))
            .accessibilityIdentifier("fuzzy-search")
            Menu {
                Picker(language.text("搜索范围"), selection: Binding(get: { model.searchScope }, set: { model.searchScope = $0 })) {
                    ForEach(FileSearchScope.allCases, id: \.self) { scope in
                        Label(language.text(scope.label), systemImage: scope.symbol).tag(scope)
                    }
                }
                .labelsHidden()
            } label: {
                Image(systemName: model.searchScope.symbol)
            }
            .menuStyle(.borderlessButton)
            .accessibilityLabel(language.text("搜索范围"))
            .accessibilityValue(scopeName)
            .accessibilityIdentifier("search-scope")
            .help(language.text("搜索范围：\(scopeName)"))
        }
        .controlSize(.small)
        .fixedSize()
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
        let freeable = model.query.isEmpty ? model.currentDirectoryTotals.map { language.bytes($0.freeableSize) } : nil
        let calibrationTime = model.lastCalibrationDurationMilliseconds > 0 ? UIFormat.milliseconds(model.lastCalibrationDurationMilliseconds) : "—"
        return HStack(spacing: 6) {
            footerValue(language.text(model.statusMessage), width: 142)
            footerValue(language.text("\(model.recordsCount) 条"), width: 76)
            issueButton(.permissions, count: model.permissionIssueCount, width: 80, tint: .orange)
            issueButton(.errors, count: errors, width: 64, tint: .red)
            footerValue(language.text("预计可释放 \(freeable ?? "—")"), width: 104)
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
                .frame(width: width, alignment: .leading)
        }
        .buttonStyle(BrowseButtonStyle(tint: tint))
        .disabled(count == 0)
        .help(category == .permissions ? language.text("查看访问受限的路径") : language.text("查看错误路径"))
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
            MetricView(
                title: language.text("卷可用"),
                value: language.bytes(model.availableCapacity),
                detail: language.text("已用 \(language.bytes(model.volumeUsedCapacity)) · \(UIFormat.percent(model.volumeUsageRatio))")
            )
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

struct LocationPickerButton: View {
    @Environment(\.interfaceLanguage) private var language
    @ObservedObject var catalog: MonitoringCatalog
    var title: String.LocalizationValue = "选择文件夹"
    var selectAfterAdding = true
    @State private var pendingPath: String?
    @State private var errorMessage: String.LocalizationValue?

    var body: some View {
        Button(language.text(title)) {
            let panel = NSOpenPanel()
            panel.canChooseFiles = false
            panel.canChooseDirectories = true
            panel.allowsMultipleSelection = false
            panel.prompt = language.text("选择")
            panel.directoryURL = URL(fileURLWithPath: catalog.selectedLocation.path)
            guard panel.runModal() == .OK, let url = panel.url else { return }
            do {
                try catalog.addLocation(path: url.path, selectAfterAdding: selectAfterAdding)
            } catch MonitorLocationError.alreadyCovered {
                pendingPath = url.path
            } catch { errorMessage = InterfaceLanguage.message(for: error) }
        }
        .confirmationDialog(language.text(selectAfterAdding ? "切换监控位置？" : "添加重叠的监控位置？"),
                            isPresented: Binding(get: { pendingPath != nil },
                            set: { if !$0 { pendingPath = nil } }), presenting: pendingPath) { path in
            Button(language.text(selectAfterAdding ? "停用重叠位置并切换" : "停用重叠位置并添加")) {
                do { try catalog.addLocation(path: path, switchOverlaps: true, selectAfterAdding: selectAfterAdding) }
                catch { errorMessage = InterfaceLanguage.message(for: error) }
            }
            Button(language.text("取消"), role: .cancel) {}
        } message: { path in
            let names = catalog.overlaps(for: path).map { $0.displayName(in: language) }.joined(separator: ", ")
            Text(language.text("选择“\(path)”将停用以下位置，并保留已有索引：\(names)"))
        }
        .alert(language.text("无法添加目录"), isPresented: Binding(get: { errorMessage != nil },
               set: { if !$0 { errorMessage = nil } })) { Button(language.text("好")) {} }
               message: { Text(language.text(errorMessage ?? "")) }
    }
}
