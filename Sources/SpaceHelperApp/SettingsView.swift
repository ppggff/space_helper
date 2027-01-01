import AppKit
import SwiftUI
import SpaceHelperCore
import SpaceHelperEngine
import SpaceHelperProtocol
import ServiceManagement

struct SettingsView: View {
    @Environment(\.interfaceScale) private var zoom
    private enum Page: String, CaseIterable {
        case locations, general, advanced

        var title: String.LocalizationValue {
            switch self {
            case .locations: "监控位置"
            case .general: "通用"
            case .advanced: "高级"
            }
        }
    }

    @Environment(\.interfaceLanguage) private var language
    @ObservedObject var catalog: MonitoringCatalog
    @ObservedObject var updates: AppUpdates
    @AppStorage(DailyConnection.preference) private var backgroundMonitor = false
    @State private var daemonStatus = SMAppService.Status.notRegistered
    @State private var confirmingDaemon = false
    @State private var showingRestrictedScope = false
    @State private var changingDaemon = false
    @State private var daemonError: String?
    @State private var page: Page
    @State private var initialTarget: MonitoringSettingsTarget?
    @State private var targetID: UUID?
    @State private var errorMessage: String.LocalizationValue?
    @State private var selectedExclusion: String?
    /// A path that waits for a confirmation.
    @State private var exclusionChange: (location: MonitorLocation, path: String, isAdded: Bool)?
    @State private var locationToRemove: LocationRemoval?
    @State private var locationToDisable: (location: MonitorLocation, users: [MonitorLocation])?
    @State private var locationToCalibrate: MonitorLocation?
    @State private var diskExclusion: DiskExclusion?
    @State private var diskToRemove: IncludedDisk?
    @State private var historyToClear: MonitorLocation?
    @State private var confirmsDiagnosticClear = false
    @State private var clearingDiagnostics = false
    @State private var diagnosticMessage: String.LocalizationValue?
    @State private var probeLocation: MonitorLocation?

    private let updateCheckIntervals: [TimeInterval] = [1, 6, 12, 24, 48].map { $0 * 3_600 }
    private var pageInset: CGFloat { zoom.points(16) }

    init(catalog: MonitoringCatalog, updates: AppUpdates, target: MonitoringSettingsTarget? = nil) {
        _page = State(initialValue: target == nil ? .locations : .advanced)
        _initialTarget = State(initialValue: target)
        self.catalog = catalog
        self.updates = updates
        _targetID = State(initialValue: catalog.fileLocations.first(where: { $0.id == catalog.selectedID })?.id
                          ?? catalog.fileLocations.first?.id)
    }

    private var targetLocation: MonitorLocation? {
        catalog.fileLocations.first { $0.id == targetID } ?? catalog.fileLocations.first
    }

    var body: some View {
        VStack(spacing: zoom.points(12)) {
            Picker(language.text("设置"), selection: $page) {
                ForEach(Page.allCases, id: \.self) { option in
                    Text(language.text(option.title)).tag(option)
                }
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .fixedSize()
            .accessibilityIdentifier("settings-page")
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, pageInset)
            .padding(.top, zoom.points(12))
            switch page {
            case .locations:
                locationsPage
            case .general:
                adaptivePage {
                    generalCard
                    if updates.isConfigured {
                        softwareUpdateCard
                    }
                } trailing: {
                    statusItemCard
                }
            case .advanced:
                ScrollViewReader { proxy in
                    adaptivePage {
                        fileEventsCard
                        automaticSettingsCard
                        allocationProbeSettingsCard
                    } trailing: {
                        diskAccessCard.id(MonitoringSettingsTarget.diskAccess)
                        if DailyConnection.available { backgroundCard.id(MonitoringSettingsTarget.background) }
                        if DailyConnection.restrictedAvailable { restrictedCard.id(MonitoringSettingsTarget.restricted) }
                        diagnosticsCard
                    }
                    .task {
                        guard let target = initialTarget else { return }
                        await Task.yield()
                        guard !Task.isCancelled else { return }
                        proxy.scrollTo(target, anchor: .top)
                        initialTarget = nil
                    }
                }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        .font(zoom.formBody)
        .onChange(of: targetLocation?.id) { _, id in
            if targetID != id { targetID = id }
            selectedExclusion = nil
            errorMessage = nil
        }
        .confirmationDialog(locationToRemove?.title(in: language) ?? "", isPresented: Binding(
            get: { locationToRemove != nil },
            set: { if !$0 { locationToRemove = nil } }
        ), titleVisibility: .visible, presenting: locationToRemove) { removal in
            Button(removal.button(in: language), role: removal.standard.deletesData ? .destructive : nil) {
                remove(removal, keepsData: true)
            }
            if removal.stopping != nil {
                Button(language.text("移除并停止监控"), role: .destructive) {
                    remove(removal, keepsData: false)
                }
            }
        } message: { removal in
            Text(verbatim: removal.message(in: language))
        }
        .confirmationDialog(language.text("其他位置还在使用这份数据"), isPresented: Binding(
            get: { locationToDisable != nil },
            set: { if !$0 { locationToDisable = nil } }
        ), presenting: locationToDisable) { change in
            Button(language.text("停用位置，继续监控")) { catalog.setLocationEnabled(false, id: change.location.id) }
            Button(language.text("停用并停止监控"), role: .destructive) {
                catalog.setLocationEnabled(false, id: change.location.id, keepsData: false)
            }
        } message: { change in
            Text(usersMessage(change.users))
        }
        .confirmationDialog(language.text("完整校准这份数据？"), isPresented: Binding(
            get: { locationToCalibrate != nil },
            set: { if !$0 { locationToCalibrate = nil } }
        ), presenting: locationToCalibrate) { location in
            Button(language.text("完整校准")) { catalog.model(for: location.id)?.calibrate() }
        } message: { location in
            Text(sharingMessage(location))
        }
        .diskExclusionDialog($diskExclusion, language: language) { change in
            errorMessage = nil
            do { try catalog.excludeDisks(change) }
            catch { errorMessage = InterfaceLanguage.message(for: error) }
        }
        .confirmationDialog(language.text("移除这块磁盘的索引和变化历史？"), isPresented: Binding(
            get: { diskToRemove != nil },
            set: { if !$0 { diskToRemove = nil } }
        ), presenting: diskToRemove) { disk in
            Button(language.text("移除数据"), role: .destructive) { catalog.removeData(of: disk) }
        } message: { disk in
            let name = language.text("「\(disk.path)」")
            Text(language.text("将永久删除\(name)的本地索引和变化历史。") + "\n\n" + language.text("磁盘上的文件不受影响。"))
        }
        .confirmationDialog(language.text("更改跳过路径？"), isPresented: Binding(
            get: { exclusionChange != nil },
            set: { if !$0 { exclusionChange = nil } }
        ), presenting: exclusionChange) { change in
            Button(language.text("更改跳过路径")) {
                catalog.setExcludedPaths(skippedPaths(after: change), id: change.location.id)
                selectedExclusion = nil
            }
        } message: { change in
            Text(verbatim: skippedPathMessage(change))
        }
        .confirmationDialog(language.text("清空这个位置的全部变化历史？"), isPresented: Binding(
            get: { historyToClear != nil },
            set: { if !$0 { historyToClear = nil } }
        ), presenting: historyToClear) { location in
            Button(language.text("清空历史"), role: .destructive) {
                catalog.clearHistory(of: location)
            }
        } message: { location in
            Text(sharingMessage(location))
        }
        .confirmationDialog(language.text("清理所有本地诊断记录？"), isPresented: $confirmsDiagnosticClear) {
            Button(language.text("清理诊断记录"), role: .destructive, action: clearDiagnostics)
        }
        .sheet(item: $probeLocation) { location in
            if let model = catalog.model(for: location.id) {
                AllocationProbeList(location: location, ownerID: catalog.dataOwner(of: location)?.id ?? location.id, model: model, probes: catalog.allocationProbes).scaleAppSheet()
            }
        }
    }

    private func adaptivePage<Leading: View, Trailing: View>(
        @ViewBuilder leading: () -> Leading, @ViewBuilder trailing: () -> Trailing
    ) -> some View {
        let firstColumn = VStack(alignment: .leading, spacing: zoom.points(12), content: leading)
            .frame(minWidth: 0, maxWidth: .infinity, alignment: .leading)
        let secondColumn = VStack(alignment: .leading, spacing: zoom.points(12), content: trailing)
            .frame(minWidth: 0, maxWidth: .infinity, alignment: .leading)
        return GeometryReader { geometry in
            let useColumns = geometry.size.width - 2 * pageInset >= zoom.points(1000)
            let layout = useColumns
                ? AnyLayout(HStackLayout(alignment: .top, spacing: zoom.points(12)))
                : AnyLayout(VStackLayout(alignment: .leading, spacing: zoom.points(12)))
            settingsScroll {
                layout {
                    firstColumn
                    secondColumn
                }
            }
        }
    }

    private func settingsScroll<Content: View>(
        leading: CGFloat? = nil,
        @ViewBuilder content: () -> Content
    ) -> some View {
        ScrollView {
            VStack(alignment: .leading, spacing: zoom.points(12), content: content)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.leading, leading ?? pageInset)
                .padding(.trailing, pageInset)
                .padding(.bottom, zoom.points(12))
        }
        .accessibilityIdentifier("settings-scroll")
    }

    private var diagnosticsCard: some View {
        settingsSection(language.text("诊断")) {
            switchRow("记录诊断信息", isOn: $catalog.diagnosticsEnabled)
            Text(language.text("在后台记录文件事件处理和启动盘各卷容量。日志保存在本机，轮换时至少保留最近一小时的事件记录。"))
                .font(zoom.formDetail)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            ViewThatFits(in: .horizontal) {
                HStack(spacing: zoom.points(8)) { diagnosticActions }
                VStack(alignment: .leading, spacing: zoom.points(6)) { diagnosticActions }
            }
            if let diagnosticMessage {
                Text(language.text(diagnosticMessage)).font(zoom.formDetail).foregroundStyle(.secondary)
            }
            Divider()
            switchRow("允许本机诊断连接", isOn: Binding(
                get: { catalog.liveDiagnosticsEnabled }, set: { catalog.setLiveDiagnosticsEnabled($0) }
            ))
            Text(language.text("允许当前用户查询监控状态和控制诊断记录。"))
                .font(zoom.formDetail)
                .foregroundStyle(.secondary)
            Text(language.text("启动历史检查间隔上限：\(Int(IndexController.defaultHistoryPollMaximumDelay)) 秒"))
                .font(zoom.formDetail)
                .foregroundStyle(.secondary)
            if let error = catalog.liveDiagnosticsError {
                Text(language.text(error)).font(zoom.formDetail).foregroundStyle(.red)
            }
        }
    }

    @ViewBuilder private var diagnosticActions: some View {
        Button(language.text("打开日志文件夹")) {
            do {
                try FileManager.default.createDirectory(at: catalog.diagnosticsDirectory, withIntermediateDirectories: true)
                NSWorkspace.shared.open(catalog.diagnosticsDirectory)
            } catch {
                diagnosticMessage = "打开日志文件夹失败：\(error.localizedDescription)"
            }
        }
        Button(language.text("清理诊断记录"), role: .destructive) { confirmsDiagnosticClear = true }
            .disabled(clearingDiagnostics)
    }

    private func clearDiagnostics() {
        clearingDiagnostics = true
        diagnosticMessage = nil
        Task {
            defer { clearingDiagnostics = false }
            do {
                try await catalog.clearDiagnostics()
                diagnosticMessage = "已清理诊断记录"
            } catch {
                diagnosticMessage = "清理诊断记录失败：\(error.localizedDescription)"
            }
        }
    }

    private var diskAccessWarning: String.LocalizationValue? {
        switch catalog.diskAccessStatus {
        case .denied: return "受保护文件读取被拒绝"
        case .inconclusive: return "尚未确认受保护文件访问"
        case .granted: return nil
        }
    }

    private var backgroundCard: some View {
        settingsSection(language.text("后台监控")) {
            VStack(alignment: .leading, spacing: zoom.points(4)) {
                switchRow("独立后台服务", isOn: $backgroundMonitor)
                    .disabled(changingDaemon || (backgroundMonitor && daemonRegistered))
                BackgroundServiceNotice(requested: backgroundMonitor, connected: DailyConnection.connected)
            }
            if let message = catalog.connectionProblem {
                Text(message).foregroundStyle(.orange).font(zoom.formDetail)
                Button(language.text("立即重连")) { catalog.retryRemoteSampling() }
            } else {
                HStack {
                    Text(language.text(DailyConnection.connected ? "后台服务已连接" : "当前由应用监控"))
                    if let pid = catalog.servicePID { Text("PID " + String(pid)).monospacedDigit() }
                }.font(zoom.formDetail)
            }
            Text(language.text("启用后，退出应用仍会记录磁盘容量和文件夹变化。停止文件夹监控后，磁盘容量仍会采样。"))
                .font(zoom.formDetail).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            if let message = DailyConnection.launchNote {
                Text(language.text(String.LocalizationValue(message)))
                    .font(zoom.formDetail).foregroundStyle(.orange).fixedSize(horizontal: false, vertical: true)
            }
            if DailyConnection.agent.status == .requiresApproval {
                Button(language.text("打开登录项与扩展")) { SMAppService.openSystemSettingsLoginItems() }
            }
        }
    }

    private var daemonRegistered: Bool {
        daemonStatus == .enabled || daemonStatus == .requiresApproval
    }

    private var restrictedCard: some View {
        settingsSection(language.text("受限目录统计")) {
            if daemonStatus == .requiresApproval {
                Text(language.text("等待管理员批准 · 批准后自动开始统计")).foregroundStyle(.orange)
                Button(language.text("打开登录项与扩展")) { SMAppService.openSystemSettingsLoginItems() }
            } else if daemonStatus == .enabled && catalog.restrictedMonitoring {
                if let model = catalog.currentModel, model.isMonitoring, !model.restrictedSizes.isEmpty {
                    Text(model.restrictedSummary(in: language)).foregroundStyle(.green)
                } else {
                    Text(language.text("已启用 · 在「访问受限」中查看汇总"))
                }
            } else {
                Text(language.text("未启用")).foregroundStyle(.secondary)
            }
            if daemonStatus != .enabled {
                Text(language.text("如需批准，请点系统通知，或在「系统设置 → 通用 → 登录项与扩展」中打开「Space Helper」的开关。无需另给特权服务完全磁盘访问权限。"))
                    .font(zoom.formDetail).fixedSize(horizontal: false, vertical: true)
            }
            Text(language.text("在主窗口点「访问受限」查看每项占用和文件数。首次读数只作基线，之后的差额计入净变化和趋势。"))
                .font(zoom.formDetail).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            let scope = catalog.currentModel?.restrictedCandidatesForDisplay.map(\.path).sorted() ?? []
            Button(language.text("查看统计范围（\(scope.count) 项）")) { showingRestrictedScope = true }
                .popover(isPresented: $showingRestrictedScope) {
                    ScrollView {
                        VStack(alignment: .leading, spacing: zoom.points(5)) {
                            Text(language.text("当前监控位置中普通索引被拒绝的目录会自动加入。只统计启动卷，部分结果以 ≥ 标注。"))
                                .fixedSize(horizontal: false, vertical: true).foregroundStyle(.secondary)
                            ForEach(scope, id: \.self) { path in
                                Text(verbatim: path).textSelection(.enabled)
                            }
                        }.frame(maxWidth: .infinity, alignment: .leading).padding()
                    }.font(zoom.formDetail).frame(width: 500, height: 350)
                }
            if !DailyConnection.connected || !backgroundMonitor {
                Text(language.text("请先在上方启用独立后台服务，等到显示“后台服务已连接”后再开启统计。"))
                    .font(zoom.formDetail).fixedSize(horizontal: false, vertical: true)
            }
            if !daemonRegistered || (daemonStatus == .enabled && !catalog.restrictedMonitoring) {
                Button(language.text(daemonStatus == .enabled ? "启动受限目录统计" : "启用受限目录统计…")) {
                    confirmingDaemon = true
                }
                .accessibilityIdentifier("enable-restricted-monitoring")
                .disabled(!DailyConnection.connected || !backgroundMonitor || catalog.settingsReadFailed)
            }
            if daemonRegistered || catalog.restrictedMonitoring {
                Button(language.text("停用并移除特权服务")) { changeDaemon(false) }
            }
            if let daemonError {
                Text(daemonError).font(zoom.formDetail).foregroundStyle(.red).textSelection(.enabled)
            }
        }
        .disabled(changingDaemon)
        .onAppear { daemonStatus = DailyConnection.daemon.status }
        .task(id: daemonStatus.rawValue) {
            while daemonStatus == .requiresApproval && !Task.isCancelled {
                do { try await Task.sleep(for: .seconds(1)) } catch { return }
                daemonStatus = DailyConnection.daemon.status
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            daemonStatus = DailyConnection.daemon.status
        }
        .confirmationDialog(language.text("允许安装系统级统计服务？"), isPresented: $confirmingDaemon, titleVisibility: .visible) {
            Button(language.text("继续启用")) { changeDaemon(true) }
            Button(language.text("取消"), role: .cancel) {}
        } message: {
            Text(language.text("如系统提示，请在「登录项与扩展」中允许「Space Helper」。特权服务以 root 身份自动统计启动卷上普通索引无法读取的目录，包括新增目录、用户目录和敏感系统目录。只返回占用、文件数和覆盖状态，不读取文件内容。退出应用后仍有效，可在此停用。"))
        }
    }

    private func changeDaemon(_ enable: Bool) {
        guard !changingDaemon else { return }
        changingDaemon = true
        daemonError = nil
        Task {
            let service = DailyConnection.daemon
            defer { daemonStatus = service.status; changingDaemon = false }
            do {
                if enable { try DailyConnection.ensureDaemon() }
                try await catalog.setRestrictedMonitoring(enable)
                if enable && service.status == .requiresApproval {
                    SMAppService.openSystemSettingsLoginItems()
                }
            } catch { daemonError = error.localizedDescription }
        }
    }

    private var diskAccessCard: some View {
        settingsSection(language.text("磁盘访问")) {
            let warning = diskAccessWarning
            diskAccessStatus(warning ?? "受保护文件读取检查通过", verified: warning == nil)
            ViewThatFits(in: .horizontal) {
                HStack(spacing: zoom.points(8)) { diskAccessActions }
                VStack(alignment: .leading, spacing: zoom.points(6)) { diskAccessActions }
            }
            Text(language.text(DiskAccessSettings.explanation))
                .font(zoom.formDetail)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    private func diskAccessNotice(_ warning: String.LocalizationValue) -> some View {
        ViewThatFits(in: .horizontal) {
            HStack(spacing: zoom.points(8)) {
                diskAccessStatus(warning).fixedSize()
                Spacer(minLength: zoom.points(8))
                diskAccessActions
            }
            VStack(alignment: .leading, spacing: zoom.points(6)) {
                diskAccessStatus(warning)
                diskAccessActions
            }
        }
        .padding(zoom.points(10))
        .frame(maxWidth: .infinity, alignment: .leading)
        .nativeGroupBackground()
        .font(zoom.formDetail)
        .controlSize(zoom.smallControl)
    }

    private func diskAccessStatus(_ message: String.LocalizationValue, verified: Bool = false) -> some View {
        Label(language.text(message), systemImage: verified ? "checkmark.circle" : "exclamationmark.circle")
            .font(zoom.formDetail)
            .foregroundStyle(verified ? .green : .orange)
    }

    @ViewBuilder private var diskAccessActions: some View {
        Button(language.text("打开完全磁盘访问设置"), action: DiskAccessSettings.openFullDiskAccess)
        Button(language.text("重新验证完全磁盘访问")) { Task { await catalog.verifyDiskAccess() } }
    }

    private var locationsPage: some View {
        let location = targetLocation
        return VStack(spacing: zoom.points(12)) {
            if location != nil, let warning = diskAccessWarning {
                diskAccessNotice(warning)
                    .padding(.horizontal, pageInset)
            }
            HStack(alignment: .top, spacing: zoom.points(12)) {
                VStack(spacing: 0) {
                    locationsList
                    Divider()
                    AddMonitoringLocationButton(catalog: catalog, selectAfterAdding: false)
                        .help(language.text("选择一个文件夹，查看文件占用和变化。"))
                        .accessibilityIdentifier("add-monitoring-location")
                }
                .frame(width: zoom.points(220))
                .nativeGroupBackground()
                .padding(.bottom, zoom.points(12))
                if let location, let model = catalog.model(for: location.id) {
                    settingsScroll(leading: 0) {
                        ScopeConfirmationNotice(catalog: catalog, language: language)
                        locationDetails(for: location, model: model)
                        if let errorMessage {
                            Text(language.text(errorMessage)).font(zoom.formDetail).foregroundStyle(.red)
                        }
                    }
                    .id(location.id)
                }
            }
            .padding(.leading, pageInset)
        }
    }

    private var locationsList: some View {
        List(catalog.fileLocations, selection: Binding<UUID?>(
            get: { targetLocation?.id },
            set: { if let id = $0 { targetID = id } }
        )) { location in
            Label {
                VStack(alignment: .leading, spacing: zoom.points(2)) {
                    Text(location.displayName(in: language)).font(zoom.formBody).lineLimit(1).truncationMode(.middle)
                    Text(location.path)
                        .font(zoom.formDetail).foregroundStyle(.secondary)
                        .lineLimit(1).truncationMode(.middle)
                }
            } icon: {
                Image(systemName: "folder")
            }
            .help(location.path)
            .tag(location.id)
            .pathContextMenu(location.path, detail: catalog.model(for: location.id).map { .folder($0) })
        }
        .listStyle(.inset)
        .scrollContentBackground(.hidden)
        .accessibilityLabel(language.text("监控位置"))
        .accessibilityIdentifier("settings-locations")
    }

    private func locationDetails(for location: MonitorLocation, model: IndexViewModel) -> some View {
        settingsSection(header: {
            HStack(spacing: zoom.points(8)) {
                Text(location.displayName(in: language)).font(zoom.formTitle)
                    .lineLimit(1).truncationMode(.middle)
                Spacer(minLength: zoom.points(8))
                Button(language.text("复测文件")) { probeLocation = location }
                    .fixedSize()
                    .accessibilityIdentifier("allocation-probe-files")
            }
        }) {
            Text(location.path).font(zoom.formDetail).foregroundStyle(.secondary)
                .lineLimit(1).truncationMode(.middle).help(location.path)
                .pathContextMenu(location.path, detail: .folder(model))
            if let error = model.errorText {
                Text(language.text(error)).font(zoom.formDetail).foregroundStyle(.red)
            } else {
                Text(language.text(model.statusMessage)).font(zoom.formDetail).foregroundStyle(.secondary)
            }
            LocalDatasetSize(snapshot: catalog.snapshotURL(for: location.storageID), shared: !location.ownsData)
            LocationSettingsActions(location: location, setEnabled: { enabled in
                let users = enabled ? [] : catalog.locations(usingDataOf: location)
                if users.isEmpty { catalog.setLocationEnabled(enabled, id: location.id) } else { locationToDisable = (location, users) }
            }) {
                locationToRemove = catalog.removal(of: location)
            }
            Divider()
            exclusionsSettings(for: location)
            Divider()
            includedDisksSettings(for: location)
            Divider()
            calibrationSettings(for: location, model: model)
        }
    }

    private var fileEventsCard: some View {
        settingsSection(language.text("文件事件")) {
            settingRow("文件事件合并间隔") {
                Self.fileEventLatencyPicker(language, selection: $catalog.fileEventLatency)
            }
            Text(language.text("适用于所有监控位置。更改时会重新启动正在运行的监控。"))
                .font(zoom.formDetail)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    private var allocationProbeSettingsCard: some View {
        settingsSection(language.text("稀疏文件复测")) {
            settingRow("复测间隔（秒）") {
                Stepper(value: $catalog.allocationProbeSettings.intervalSeconds, in: 10...600, step: 10) {
                    Text(catalog.allocationProbeSettings.intervalSeconds, format: .number)
                        .font(zoom.formDetail).monospacedDigit()
                }
                .accessibilityIdentifier("allocation-probe-interval")
            }
            settingRow("每卷每轮复测文件数") {
                Stepper(value: $catalog.allocationProbeSettings.filesPerRound, in: 1...512) {
                    Text(catalog.allocationProbeSettings.filesPerRound, format: .number)
                        .font(zoom.formDetail).monospacedDigit()
                }
                .accessibilityIdentifier("allocation-probe-budget")
            }
            Text(language.text("同一卷上的监控位置共享额度。超出一轮额度的文件继续排队。"))
                .font(zoom.formDetail).foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    private func locationLabel(_ location: MonitorLocation) -> String {
        if let name = location.name { return "\(name) · \(location.path)" }
        return location.path
    }

    private func labels(_ locations: [MonitorLocation]) -> String { locations.map(locationLabel).joined(separator: "\n") }

    /// What an action on the whole data applies to.
    private func sharingMessage(_ location: MonitorLocation) -> String {
        let sharing = catalog.locations(sharingDataWith: location)
        let whole = catalog.dataOwner(of: location)?.path ?? location.dataPath
        guard sharing.count > 1 || whole != location.path else { return locationLabel(location) }
        return language.text("这份数据覆盖 \(whole)，以下位置共用它：") + "\n" + labels(sharing)
    }

    private func usersMessage(_ users: [MonitorLocation]) -> String {
        let folders = Set(users.map(\.dataPath)).sorted().joined(separator: language.text("、"))
        return language.text("以下位置在使用 \(folders) 的数据：") + "\n" + labels(users) + "\n\n"
            + language.text("继续监控：保留全部数据，仍监控整个 \(folders)。停止监控：这些位置改用其他数据，没有时从现在起重新扫描和记录。")
    }

    private func remove(_ removal: LocationRemoval, keepsData: Bool) {
        do {
            try catalog.removeLocation(removal, keepsData: keepsData)
        } catch {
            errorMessage = InterfaceLanguage.message(for: error)
        }
    }

    private func exclusionsSettings(for location: MonitorLocation) -> some View {
        let paths = catalog.skippedPaths(of: location)
        return VStack(alignment: .leading, spacing: zoom.points(8)) {
            Text(language.text("跳过路径")).font(zoom.formDetail.weight(.semibold))
            if paths.isEmpty {
                Text(language.text("没有自定义跳过路径"))
                    .foregroundStyle(.secondary)
            } else {
                List(paths, id: \.self, selection: $selectedExclusion) { path in
                    Text(path).lineLimit(1)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .contentShape(Rectangle())
                        .pathContextMenu(path)
                }
                .frame(minHeight: zoom.points(60), maxHeight: zoom.points(110))
            }
            HStack {
                Button(language.text("添加跳过路径")) { addExclusion(to: location) }
                Button(language.text("移除跳过路径")) {
                    guard let selectedExclusion else { return }
                    exclusionChange = (location, selectedExclusion, false)
                }
                .disabled(!paths.contains { $0 == selectedExclusion })
            }
            Text(language.text("路径会连同整个子树跳过。修改规则时，正在运行的位置会自动重启索引。"))
                .font(zoom.formDetail)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func includedDiskStatus(_ disk: IncludedDisk) -> String {
        guard disk.state == .monitored else { return language.text(disk.stateText) }
        guard let location = catalog.wholeDiskLocation(volumeUUID: disk.volumeUUID),
              let model = catalog.model(for: location.id) else { return language.text("已停止") }
        return language.text(model.statusMessage)
    }

    private func changeMonitoring(_ enabled: Bool, of disk: IncludedDisk, in location: MonitorLocation) {
        errorMessage = nil
        if !enabled {
            var options = LocationDiskOptions(location)
            options.set(false, for: disk.volumeUUID)
            if let change = catalog.diskExclusion(for: location, options: options) {
                diskExclusion = change
            } else {
                errorMessage = MonitorLocationError.diskExclusionChanged.message
            }
            return
        }
        do { try catalog.setIncludesDisk(true, volumeUUID: disk.volumeUUID, id: location.id) }
        catch { errorMessage = InterfaceLanguage.message(for: error) }
    }

    private func includedDisksSettings(for location: MonitorLocation) -> some View {
        VStack(alignment: .leading, spacing: zoom.points(8)) {
            Text(language.text("其他磁盘")).font(zoom.formDetail.weight(.semibold))
            ForEach(catalog.includedDisks(of: location)) { disk in
                HStack(spacing: zoom.points(8)) {
                    VStack(alignment: .leading, spacing: zoom.points(2)) {
                        Text(disk.name).lineLimit(1).truncationMode(.middle)
                        Text(includedDiskStatus(disk)).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                        if let snapshot = catalog.localSnapshot(of: disk) {
                            LocalDatasetSize(snapshot: snapshot, shared: false)
                        }
                    }
                    .help(disk.path)
                    Spacer(minLength: 0)
                    if catalog.canRemoveData(of: disk) {
                        Button(language.text("移除数据")) { diskToRemove = disk }.fixedSize()
                    }
                    if disk.canBeSwitched {
                        Toggle(language.text("监控 \(disk.name)"), isOn: Binding(
                            get: { disk.exception == nil },
                            set: { changeMonitoring($0, of: disk, in: location) }
                        ))
                        .labelsHidden()
                        .toggleStyle(.switch)
                    }
                }
            }
            Text(language.text("新接入的磁盘默认只记容量。打开对应开关后才监控文件。关闭开关不影响独立监控位置。"))
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private var generalCard: some View {
        settingsSection(language.text("通用")) {
            settingRow("界面语言") {
                Self.languagePicker(language, selection: $catalog.interfaceLanguage)
            }
            settingRow("外观") {
                Self.appearancePicker(language, selection: $catalog.appearance)
            }
            HStack(spacing: zoom.points(8)) {
                VStack(alignment: .leading, spacing: zoom.points(3)) {
                    Text(language.text("应用图标"))
                    Text(language.text(catalog.appIcon.title)).foregroundStyle(.secondary)
                }
                .fixedSize()
                Spacer(minLength: 0)
                HStack(spacing: zoom.points(6)) {
                    ForEach(AppIcon.allCases, id: \.self) { icon in
                        let selected = catalog.appIcon == icon
                        Button { catalog.appIcon = icon } label: {
                            Image(nsImage: icon.image ?? NSApp.applicationIconImage)
                                .resizable().scaledToFit()
                                .frame(maxWidth: zoom.points(48))
                                .padding(2)
                                .overlay {
                                    if selected {
                                        RoundedRectangle(cornerRadius: zoom.points(11))
                                            .strokeBorder(Color.accentColor, lineWidth: 2)
                                    }
                                }
                                .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .help(language.text(icon.title))
                        .accessibilityLabel(language.text(icon.title))
                        .accessibilityAddTraits(selected ? .isSelected : [])
                        .accessibilityIdentifier("app-icon-" + icon.rawValue)
                    }
                }
            }
            settingRow("界面缩放") {
                Picker(language.text("界面缩放"), selection: $catalog.interfaceScale) {
                    ForEach(InterfaceScale.allCases, id: \.self) { scale in Text(scale.label).tag(scale) }
                }
                .labelsHidden()
                .fixedSize()
            }
            Divider()
            switchRow("登录时启动", isOn: Binding(
                get: { catalog.launchAtLogin },
                set: { catalog.setLaunchAtLogin($0) }
            ))
            switchRow("启动时显示主窗口", isOn: $catalog.showWindowAtLaunch)
            Divider()
            settingRow("快速变化定位深度") {
                Picker(language.text("快速变化定位深度"), selection: $catalog.dashboardView.rapidChangeDepth) {
                    Text(RapidDepth.smart.label(language)).tag(RapidDepth.smart)
                    Text(RapidDepth.deepest.label(language)).tag(RapidDepth.deepest)
                    Divider()
                    ForEach(RapidDepth.allCases.filter { $0.limit != nil }, id: \.self) { depth in
                        Text(depth.label(language)).tag(depth)
                    }
                }
                .labelsHidden()
                .fixedSize()
                .accessibilityIdentifier("rapid-change-depth")
            }
            Text(language.text("智能模式合并分散的小项。最深模式保留达标的最深目录。限制层级从当前目录的下一层开始计算。"))
                .font(zoom.formDetail).foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            Divider()
            switchRow("实时变化图使用稳定纵轴", isOn: $catalog.dashboardView.stableTrendAxis)
                .accessibilityIdentifier("stable-trend-axis")
            Text(language.text("点击图表左下角的「纵轴」设置初始范围。超出范围时立即调整，波动持续变小 30 秒后收窄。"))
                .font(zoom.formDetail).foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    private var statusItemCard: some View {
        let preferences = catalog.statusItemPreferences
        return settingsSection(header: {
            HStack {
                Text(language.text("菜单栏")).font(zoom.formTitle)
                Spacer()
                if preferences.isVisible {
                    let readings = catalog.statusItemReadings
                    StatusItemPreview(graphic: StatusItemGraphic(preferences: preferences, readings: readings))
                        .equatable()
                        .accessibilityLabel(language.text("菜单栏预览"))
                        .accessibilityValue(readings.summary(in: language))
                        .accessibilityIdentifier("status-item-preview")
                }
            }
        }) {
            switchRow("在菜单栏中显示", isOn: $catalog.statusItemPreferences.isVisible)
                .accessibilityIdentifier("show-menu-bar-item")
            if preferences.isVisible {
                statusItemOptions
            } else {
                Text(language.text("菜单栏图标和数字已隐藏。点击 Dock 中的 Space Helper 可打开主窗口。"))
                    .font(zoom.formDetail).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    private var statusItemOptions: some View {
        let preferences = catalog.statusItemPreferences
        let metrics = preferences.metrics
        return Group {
            settingRow("图标") {
                Picker(language.text("图标"), selection: $catalog.statusItemPreferences.selectedIcon) {
                    ForEach(StatusItemPreferences.Icon.allCases, id: \.self) { icon in
                        Text(language.text(icon.title)).tag(icon)
                    }
                }
                .labelsHidden()
            }
            settingRow("显示方式") {
                Picker(language.text("显示方式"), selection: $catalog.statusItemPreferences.display) {
                    ForEach(StatusItemPreferences.Display.allCases, id: \.self) { display in
                        Text(language.text(display.title)).tag(display)
                    }
                }
                .labelsHidden()
            }
            if !metrics.isEmpty {
                statusMetricPicker("第一行", selection: $catalog.statusItemPreferences.first)
            }
            if metrics.count == 2 {
                statusMetricPicker("第二行", selection: $catalog.statusItemPreferences.second)
            }
            let disks = catalog.locations.filter(\.isDisk)
            if preferences.usesDisk && (!disks.isEmpty || preferences.diskID != nil) {
                settingRow("磁盘数据来自") {
                    Picker(language.text("磁盘数据来自"), selection: $catalog.statusItemPreferences.diskID) {
                        Text(language.text("自动")).tag(UUID?.none)
                        if let id = catalog.statusItemPreferences.diskID, !disks.contains(where: { $0.id == id }) {
                            Text(language.text("磁盘未挂载")).tag(Optional(id))
                        }
                        ForEach(disks) { location in
                            Text(location.displayName(in: language)).tag(Optional(location.id))
                        }
                    }
                    .labelsHidden()
                }
            }
            if metrics.contains(where: { !$0.showsDisk }), !catalog.fileLocations.isEmpty {
                settingRow("文件数据来自") {
                    Picker(language.text("文件数据来自"), selection: $catalog.statusItemPreferences.locationID) {
                        Text(language.text("自动")).tag(UUID?.none)
                        ForEach(catalog.fileLocations) { location in
                            Text(location.displayName(in: language)).tag(Optional(location.id))
                        }
                    }
                    .labelsHidden()
                }
            }
            Text(language.text("单击打开主窗口，右键显示菜单")).font(zoom.formDetail).foregroundStyle(.secondary)
        }
    }

    private func statusMetricPicker(_ title: String.LocalizationValue, selection: Binding<StatusItemPreferences.Metric>) -> some View {
        settingRow(title) {
            Picker(language.text(title), selection: selection) {
                ForEach(StatusItemPreferences.Metric.allCases, id: \.self) { metric in
                    Text(language.text(metric.title)).tag(metric)
                }
            }
            .labelsHidden()
        }
    }

    private var softwareUpdateCard: some View {
        let interval = updates.updateCheckInterval > 0 ? max(updates.updateCheckInterval, 3_600) : 24 * 3_600
        let intervals = updateCheckIntervals.contains(interval) ? updateCheckIntervals : (updateCheckIntervals + [interval]).sorted()
        return settingsSection(language.text("软件更新")) {
            settingRow("自动检查更新") {
                Toggle(language.text("自动检查更新"), isOn: Binding(
                    get: { updates.automaticallyChecksForUpdates },
                    set: updates.setAutomaticallyChecksForUpdates
                ))
                .labelsHidden()
                .toggleStyle(.switch)
                .accessibilityIdentifier("automatic-app-update-checks")
            }
            settingRow("自动检查间隔") {
                Picker(language.text("自动检查间隔"), selection: Binding(
                    get: { interval },
                    set: updates.setUpdateCheckInterval
                )) {
                    ForEach(intervals, id: \.self) { option in
                        Text(Duration.seconds(option).formatted(
                            .units(allowed: [.hours, .minutes], width: .abbreviated).locale(language.locale)
                        ))
                        .tag(option)
                    }
                }
                .pickerStyle(.menu)
                .labelsHidden()
                .fixedSize()
                .disabled(!updates.automaticallyChecksForUpdates)
                .accessibilityIdentifier("app-update-check-interval")
            }
            Divider()
            HStack(spacing: zoom.points(12)) {
                VStack(alignment: .leading, spacing: zoom.points(3)) {
                    Text(language.text("最近一次检查"))
                        .font(zoom.formDetail)
                        .foregroundStyle(.secondary)
                    Text(lastUpdateCheckSummary)
                        .monospacedDigit()
                        .fixedSize(horizontal: false, vertical: true)
                }
                .accessibilityElement(children: .combine)
                .accessibilityIdentifier("last-app-update-check")
                Spacer(minLength: 0)
                Button(language.text("立即检查"), action: updates.checkForUpdates)
                    .buttonStyle(.bordered)
                    .fixedSize()
                    .disabled(!updates.canCheckForUpdates)
                    .accessibilityIdentifier("check-app-update-now")
            }
        }
    }

    private var lastUpdateCheckSummary: String {
        let result = language.text(updateCheckResult)
        guard let date = updates.lastCheck?.date else { return result }
        let time = date.formatted(Date.FormatStyle(date: .numeric, time: .shortened, locale: language.locale))
        return "\(time) · \(result)"
    }

    private var updateCheckResult: String.LocalizationValue {
        guard let check = updates.lastCheck else { return "尚未检查" }
        switch check.result {
        case .updateAvailable(let version): return "发现新版本 \(version)"
        case .noUpdate: return "没有可用更新"
        case .failed: return "检查失败"
        case .cancelled: return "检查已取消"
        case nil: return "结果未记录"
        }
    }

    private static func languagePicker(_ language: InterfaceLanguage, selection: Binding<InterfaceLanguage>) -> some View {
        Picker(language.text("界面语言"), selection: selection) {
            ForEach(InterfaceLanguage.allCases, id: \.self) { option in
                Text(verbatim: option.name).tag(option)
            }
        }
        .pickerStyle(.menu)
        .labelsHidden()
        .frame(maxWidth: 128, alignment: .trailing)
        .accessibilityIdentifier("interface-language")
    }

    private static func appearancePicker(_ language: InterfaceLanguage, selection: Binding<AppAppearance>) -> some View {
        Picker(language.text("外观"), selection: selection) {
            ForEach(AppAppearance.allCases, id: \.self) { option in
                Text(language.text(option.label)).tag(option)
            }
        }
        .pickerStyle(.menu)
        .labelsHidden()
        .frame(maxWidth: 128, alignment: .trailing)
        .accessibilityIdentifier("app-appearance")
    }

    private static func fileEventLatencyPicker(_ language: InterfaceLanguage, selection: Binding<FileEventLatency>) -> some View {
        Picker(language.text("文件事件合并间隔"), selection: selection) {
            ForEach(FileEventLatency.allCases, id: \.self) { option in
                Text(verbatim: "\(option.rawValue) ms").tag(option)
            }
        }
        .pickerStyle(.menu)
        .labelsHidden()
        .frame(maxWidth: 128, alignment: .trailing)
        .accessibilityIdentifier("file-event-latency")
    }

    static func checkLayout() throws {
        for icon in AppIcon.allCases {
            guard icon.image?.isValid == true else { throw SelfTest.Failure("Missing app icon: \(icon)") }
        }
        for language in InterfaceLanguage.allCases {
            let languageWidth = pickerWidth(languagePicker(language, selection: .constant(language)), language: language)
            let appearanceWidth = pickerWidth(appearancePicker(language, selection: .constant(.system)), language: language)
            let latencyWidth = pickerWidth(fileEventLatencyPicker(language, selection: .constant(.standard)), language: language)
            guard (60...160).contains(languageWidth), (60...160).contains(appearanceWidth),
                  (45...160).contains(latencyWidth) else {
                throw SelfTest.Failure("Settings pickers are not compact (\(language.rawValue): \(languageWidth), \(appearanceWidth), \(latencyWidth) pt)")
            }
            for scale in InterfaceScale.allCases {
                let width = scale.points(450)
                func height(requested: Bool, connected: Bool) -> CGFloat {
                    NSHostingView(rootView: BackgroundServiceNotice(requested: requested, connected: connected)
                        .environment(\.interfaceLanguage, language)
                        .environment(\.interfaceScale, scale)
                        .frame(width: width)).fittingSize.height
                }
                for connected in [false, true] {
                    let steady = height(requested: connected, connected: connected)
                    let pending = height(requested: !connected, connected: connected)
                    guard steady > 0, pending > steady, pending <= scale.points(100) else {
                        throw SelfTest.Failure("Background notice layout (\(language.rawValue), \(scale.label)): \(steady), \(pending)")
                    }
                }
            }
        }
        print("SETTINGS_LAYOUT PASS (pickers and background service notices in both languages at every zoom level)")
    }

    private static func pickerWidth(_ picker: some View, language: InterfaceLanguage) -> CGFloat {
        NSHostingView(rootView: WideSettingsPickerProbe { picker }
            .font(InterfaceScale.actual.formDetail).controlSize(.small).environment(\.locale, language.locale)).fittingSize.width
    }

    private var automaticSettingsCard: some View {
        settingsSection(language.text("自动校准与保留")) {
            Text(language.text("适用于所有监控位置"))
                .font(zoom.formDetail)
                .foregroundStyle(.secondary)
            dayStepper("完整校准间隔", value: Binding(
                get: { catalog.calibrationDays },
                set: { catalog.calibrationDays = $0 }
            ), in: 1...7)
            dayStepper("变化历史保留", value: $catalog.historyRetentionDays, in: 1...30)
            switchRow("校准时使用低 IO 模式", isOn: $catalog.lowIOCalibration)
            Text(language.text("校准重新读取元数据，用于修正 APFS 快照、clone 或共享块造成的空间统计偏差；不会修改文件，但会产生磁盘读取。普通文件事件不会触发校准。"))
                .font(zoom.formDetail)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    private func calibrationSettings(for location: MonitorLocation, model: IndexViewModel) -> some View {
        VStack(alignment: .leading, spacing: zoom.points(8)) {
            Text(language.text("校准与历史")).font(zoom.formDetail.weight(.semibold))
            if let next = model.nextFullCalibrationDate {
                Text(language.text("下次完整校准：\(next.formatted(Date.FormatStyle(date: .numeric, time: .shortened, locale: language.locale)))"))
                    .font(zoom.formDetail)
                    .foregroundStyle(.secondary)
            }
            if let local = model.lastLocalCalibrationDate {
                Text(language.text("最近局部校准：\(local.formatted(Date.FormatStyle(date: .numeric, time: .shortened, locale: language.locale)))"))
                    .font(zoom.formDetail)
                    .foregroundStyle(.secondary)
            }
            if model.lastCalibrationDirectoryCount > 0 {
                Text(language.text("上次校准：\(model.lastCalibrationDirectoryCount) 个目录，\(Int(model.lastCalibrationDirectoriesPerSecond.rounded())) 目录/秒"))
                    .font(zoom.formDetail)
                    .foregroundStyle(.secondary)
            }
            if model.isMonitoring && model.currentDirectoryPath != location.path {
                Text(language.text("核对目录：\(model.currentDirectoryPath)"))
                    .font(zoom.formDetail)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .help(model.currentDirectoryPath)
                    .pathContextMenu(model.currentDirectoryPath, detail: .folder(model))
            }
            ViewThatFits(in: .horizontal) {
                HStack(spacing: zoom.points(8)) { calibrationActions(for: location, model: model) }
                VStack(alignment: .leading, spacing: zoom.points(6)) { calibrationActions(for: location, model: model) }
            }
            if model.isCalibrating {
                Text(language.text(model.statusMessage)).font(zoom.formDetail).foregroundStyle(.secondary)
            } else if !model.isMonitoring {
                Text(language.text("启动监控后可校准。"))
                    .font(zoom.formDetail)
                    .foregroundStyle(.secondary)
            }
            Button(language.text("清空历史"), role: .destructive) {
                historyToClear = location
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    @ViewBuilder private func calibrationActions(for location: MonitorLocation, model: IndexViewModel) -> some View {
        Button(language.text("重新核对当前目录"), action: model.calibrateCurrentDirectory)
            .disabled(!model.directorySource.canCalibrate)
            .help(language.text("重新核对：\(model.currentDirectoryPath)"))
        Button(language.text("完整校准")) {
            if !location.ownsData || catalog.locations(sharingDataWith: location).count > 1 { locationToCalibrate = location } else { model.calibrate() }
        }
            .disabled(!model.canCalibrate)
    }

    private func switchRow(_ title: String.LocalizationValue, isOn: Binding<Bool>) -> some View {
        settingRow(title) {
            Toggle(language.text(title), isOn: isOn)
                .labelsHidden()
                .toggleStyle(.switch)
        }
    }

    private func dayStepper(_ title: String.LocalizationValue, value: Binding<Int>, in range: ClosedRange<Int>) -> some View {
        settingRow(title) {
            HStack(spacing: zoom.points(8)) {
                Text(language.text("\(value.wrappedValue) 天")).monospacedDigit()
                Stepper(language.text(title), value: value, in: range)
                    .labelsHidden()
                    .controlSize(zoom.miniControl)
                    .fixedSize()
                    .accessibilityValue(language.text("\(value.wrappedValue) 天"))
            }
        }
    }

    private func settingRow<Control: View>(_ title: String.LocalizationValue,
                                           @ViewBuilder control: () -> Control) -> some View {
        HStack(spacing: zoom.points(8)) {
            Text(language.text(title))
            Spacer(minLength: zoom.points(8))
            control()
        }
    }

    private func settingsSection<Content: View>(_ title: String, @ViewBuilder content: () -> Content) -> some View {
        settingsSection(header: { Text(title).font(zoom.formTitle) }, content: content)
    }

    private func settingsSection<Header: View, Content: View>(@ViewBuilder header: () -> Header,
                                                             @ViewBuilder content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: zoom.points(8)) {
            header()
            Divider()
            content()
        }
        .padding(zoom.points(12))
        .frame(maxWidth: .infinity, alignment: .topLeading)
        .nativeGroupBackground()
        .font(zoom.formDetail)
        .controlSize(zoom.smallControl)
    }

    /// The disk can be mounted elsewhere while the dialog is open.
    private func skippedPaths(after change: (location: MonitorLocation, path: String, isAdded: Bool)) -> [String] {
        let location = catalog.locations.first { $0.id == change.location.id } ?? change.location
        return catalog.skippedPaths(of: location).filter { $0 != change.path } + (change.isAdded ? [change.path] : [])
    }

    private func skippedPathMessage(_ change: (location: MonitorLocation, path: String, isAdded: Bool)) -> String {
        let paths = skippedPaths(after: change)
        let cleared = catalog.locationsCleared(byExcluding: paths, of: change.location)
        let separated = catalog.locationsSeparated(byExcluding: paths, of: change.location)
        var parts = [language.text("确认是同一磁盘和事件日志后，原有历史会保留。新规则从本次变更起生效，跨越变更的统计可能不完整。无法确认身份时将重新开始记录。涉及以下位置：") + "\n" + labels(cleared)]
        if !separated.isEmpty {
            parts.append(language.text("以下位置不能再共用这份数据，会改用其他数据或重新扫描：") + "\n" + labels(separated))
        }
        if let notice = DiskExclusion.skippedPathNotice(change.path, adding: change.isAdded,
                                                        disks: catalog.includedDisks(of: change.location), in: language) {
            parts.append(notice)
        }
        return parts.joined(separator: "\n\n")
    }

    private func addExclusion(to location: MonitorLocation) {
        let panel = directoryPanel(prompt: language.text("添加跳过路径"), allowsFiles: true)
        panel.directoryURL = URL(fileURLWithPath: location.path)
        guard panel.runModal() == .OK, let url = panel.url else { return }
        guard PathRules.contains(url.path, under: location.path) else {
            errorMessage = "跳过路径必须位于所选监控位置内"
            return
        }
        guard let current = catalog.locations.first(where: { $0.id == location.id }) else { return }
        guard !catalog.skippedPaths(of: current).contains(PathRules.normalize(url.path)) else { return }
        exclusionChange = (current, PathRules.normalize(url.path), true)
    }

    private func directoryPanel(prompt: String, allowsFiles: Bool) -> NSOpenPanel {
        let panel = NSOpenPanel()
        panel.canChooseFiles = allowsFiles
        panel.canChooseDirectories = true
        panel.allowsMultipleSelection = false
        panel.prompt = prompt
        return panel
    }
}

private struct BackgroundServiceNotice: View {
    @Environment(\.interfaceLanguage) private var language
    @Environment(\.interfaceScale) private var zoom
    let requested: Bool
    let connected: Bool

    var body: some View {
        let pending = requested != connected
        HStack(alignment: .firstTextBaseline, spacing: zoom.points(5)) {
            Image(systemName: pending ? "arrow.clockwise.circle.fill" : "info.circle")
                .foregroundStyle(pending ? Color.orange : Color.secondary)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: zoom.points(2)) {
                if pending {
                    Text(language.text(requested ? "独立后台服务尚未启用" : "独立后台服务尚未停用"))
                        .font(zoom.formTitle)
                }
                Text(language.text("更改后，请从菜单栏选择「Space Helper → 退出 Space Helper」，再重新打开应用。"))
            }
            .fixedSize(horizontal: false, vertical: true)
        }
        .font(zoom.formDetail)
        .accessibilityElement(children: .combine)
        .accessibilityIdentifier("background-service-relaunch")
    }
}

private struct WideSettingsPickerProbe: Layout {
    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        subviews[0].sizeThatFits(.init(width: 420, height: nil))
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        subviews[0].place(at: bounds.origin, proposal: .init(width: 420, height: nil))
    }
}

private struct LocationSettingsActions: View {
    @Environment(\.interfaceScale) private var zoom
    @Environment(\.interfaceLanguage) private var language
    let location: MonitorLocation
    let setEnabled: (Bool) -> Void
    let remove: () -> Void

    var body: some View {
        HStack(spacing: zoom.points(8)) {
            Toggle(language.text("启用"), isOn: Binding(
                get: { location.isEnabled },
                set: setEnabled
            ))
            .toggleStyle(.switch)
            .font(zoom.formDetail)
            .accessibilityLabel(language.text("启用 \(location.displayName(in: language))"))
            Spacer(minLength: zoom.points(8))
            Button(language.text("移除位置"), role: .destructive, action: remove)
                .accessibilityLabel(language.text("移除 \(location.displayName(in: language))"))
        }
    }
}

/// On-demand only. Do not enumerate a monitored directory to show the size
/// of the checkpoint, even when the corresponding drive is offline.
private struct LocalDatasetSize: View {
    @Environment(\.interfaceLanguage) private var language
    @Environment(\.interfaceScale) private var zoom
    let snapshot: URL
    let shared: Bool
    @State private var size: Int64?

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            if let size, size > 0 {
                Text(language.text(shared ? "共用索引和历史" : "本地索引和历史") + " · " + language.bytes(size))
                    .font(zoom.formDetail).foregroundStyle(.secondary)
                    .help(language.text("本地数据文件的大小，不含容量历史和诊断日志。共用同一索引的位置只保存一份。"))
            }
        }
        .task(id: snapshot) {
            size = nil
            let work = Task.detached(priority: .utility) { [snapshot] in
                try? MonitoringFiles(snapshot: snapshot).storedBytes()
            }
            let bytes = await withTaskCancellationHandler { await work.value } onCancel: { work.cancel() }
            if !Task.isCancelled { size = bytes }
        }
    }
}
