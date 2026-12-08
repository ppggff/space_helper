import AppKit
import SwiftUI
import SpaceHelperCore

struct SettingsView: View {
    @Environment(\.interfaceLanguage) private var language
    @ObservedObject var catalog: MonitoringCatalog
    @ObservedObject var updates: AppUpdates
    @State private var errorMessage: String.LocalizationValue?
    @State private var targetID: UUID?
    @State private var selectedExclusion: String?
    @State private var locationToRemove: MonitorLocation?
    @State private var historyToClear: MonitorLocation?
    @State private var confirmsDiagnosticClear = false
    @State private var clearingDiagnostics = false
    @State private var diagnosticMessage: String.LocalizationValue?

    private var targetLocation: MonitorLocation {
        catalog.locations.first { $0.id == targetID } ?? catalog.selectedLocation
    }

    var body: some View {
        GeometryReader { geometry in
            ScrollView {
                VStack(alignment: .leading, spacing: 12) {
                    let wide = geometry.size.width >= 900
                    if wide {
                        HStack(alignment: .top, spacing: 12) {
                            generalCard
                            locationsCard
                        }
                    } else {
                        generalCard
                        locationsCard
                    }
                    targetCard(wide: wide)
                    if wide {
                        HStack(alignment: .top, spacing: 12) {
                            automaticSettingsCard
                            diskAccessCard
                        }
                    } else {
                        automaticSettingsCard
                        diskAccessCard
                    }
                    diagnosticsCard
                    if let errorMessage {
                        Text(language.text(errorMessage)).font(.caption).foregroundStyle(.red)
                    }
                }
                .padding(12)
                .frame(maxWidth: 1120)
                .frame(maxWidth: .infinity)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .onChange(of: targetLocation.id) { _, _ in
            selectedExclusion = nil
            errorMessage = nil
        }
        .confirmationDialog(language.text("移除这个监控位置及其本地索引？"), isPresented: Binding(
            get: { locationToRemove != nil },
            set: { if !$0 { locationToRemove = nil } }
        ), presenting: locationToRemove) { location in
            Button(language.text("移除"), role: .destructive) {
                do {
                    try catalog.removeLocation(location.id)
                } catch {
                    errorMessage = InterfaceLanguage.message(for: error)
                }
            }
        } message: { location in
            Text(location.displayName(in: language))
        }
        .confirmationDialog(language.text("清空这个位置的全部变化历史？"), isPresented: Binding(
            get: { historyToClear != nil },
            set: { if !$0 { historyToClear = nil } }
        ), presenting: historyToClear) { location in
            Button(language.text("清空历史"), role: .destructive) {
                catalog.model(for: location.id)?.clearChangeHistory()
            }
        } message: { location in
            Text(locationLabel(location))
        }
        .confirmationDialog(language.text("清理所有本地诊断记录？"), isPresented: $confirmsDiagnosticClear) {
            Button(language.text("清理诊断记录"), role: .destructive, action: clearDiagnostics)
        }
    }

    private var diagnosticsCard: some View {
        settingsSection(language.text("诊断")) {
            switchRow("记录诊断信息", isOn: $catalog.diagnosticsEnabled)
            Text(language.text("在后台记录文件事件处理和启动盘各卷容量。日志保存在本机，按大小轮换。"))
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 8) { diagnosticActions }
                VStack(alignment: .leading, spacing: 6) { diagnosticActions }
            }
            if let diagnosticMessage {
                Text(language.text(diagnosticMessage)).font(.caption).foregroundStyle(.secondary)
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

    private var diskAccessCard: some View {
        settingsSection(language.text("磁盘访问")) {
            if catalog.diskAccessStatus == .denied {
                diskAccessStatus("受保护文件读取被拒绝")
            } else if catalog.diskAccessStatus == .inconclusive {
                diskAccessStatus("尚未确认受保护文件访问")
            } else if catalog.selectedModel.isMonitoring && catalog.selectedModel.permissionIssueCount > 0 {
                diskAccessStatus("\(catalog.selectedModel.permissionIssueCount) 个路径访问受限")
            } else {
                diskAccessStatus("受保护文件读取检查通过", verified: true)
            }
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 8) { diskAccessActions }
                VStack(alignment: .leading, spacing: 6) { diskAccessActions }
            }
            Text(language.text(DiskAccessSettings.explanation))
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    private func diskAccessStatus(_ message: String.LocalizationValue, verified: Bool = false) -> some View {
        Label(language.text(message), systemImage: verified ? "checkmark.circle" : "exclamationmark.circle")
            .font(.callout)
            .foregroundStyle(verified ? .green : .orange)
    }

    @ViewBuilder private var diskAccessActions: some View {
        Button(language.text("打开完全磁盘访问设置"), action: DiskAccessSettings.openFullDiskAccess)
        Button(language.text("重新验证完全磁盘访问")) { _ = catalog.verifyDiskAccess() }
    }

    private var locationsCard: some View {
        settingsSection(language.text("监控位置")) {
            ForEach(catalog.locations) { location in
                LocationSettingsRow(location: location, catalog: catalog) {
                    locationToRemove = location
                }
                if location.id != catalog.locations.last?.id { Divider() }
            }
            AddMonitoringLocationButton(catalog: catalog, selectAfterAdding: false)
                .help(language.text("启动磁盘和自定义位置都不会进入其他挂载卷；外置盘、网络卷和 DMG 不会被索引。"))
            Text(language.text("在主窗口切换当前查看的位置。"))
                .font(.caption)
                .foregroundStyle(.secondary)
            Divider()
            settingRow("文件事件合并间隔") {
                Self.fileEventLatencyPicker(language, selection: $catalog.fileEventLatency)
            }
            Text(language.text("适用于所有监控位置。更改时会重新启动正在运行的监控。"))
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    private func targetCard(wide: Bool) -> some View {
        let location = targetLocation
        return settingsSection(language.text("按位置管理")) {
            settingRow("操作目标") {
                Picker(language.text("操作目标"), selection: Binding(
                    get: { targetLocation.id },
                    set: { targetID = $0 }
                )) {
                    ForEach(catalog.locations) { location in
                        Text(locationLabel(location)).tag(location.id)
                    }
                }
                .pickerStyle(.menu)
                .labelsHidden()
                .help(location.path)
                .accessibilityIdentifier("settings-target")
                .pathContextMenu(location.path, detail: catalog.model(for: location.id).map { .folder($0) })
            }
            Divider()
            if let model = catalog.model(for: location.id) {
                if wide {
                    HStack(alignment: .top, spacing: 16) {
                        exclusionsSettings(for: location)
                        calibrationSettings(for: location, model: model)
                    }
                } else {
                    exclusionsSettings(for: location)
                    Divider()
                    calibrationSettings(for: location, model: model)
                }
            }
        }
    }

    private func locationLabel(_ location: MonitorLocation) -> String {
        if location.kind == .startupVolume { return location.displayName(in: language) }
        if let name = location.name { return "\(name) · \(location.path)" }
        return location.path
    }

    private func exclusionsSettings(for location: MonitorLocation) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(language.text("跳过路径")).font(.subheadline.weight(.semibold))
            if location.excludedPaths.isEmpty {
                Text(language.text("没有自定义跳过路径"))
                    .foregroundStyle(.secondary)
            } else {
                List(location.excludedPaths, id: \.self, selection: $selectedExclusion) { path in
                    Text(path).lineLimit(1)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .contentShape(Rectangle())
                        .pathContextMenu(path)
                }
                .frame(minHeight: 60, maxHeight: 110)
            }
            HStack {
                Button(language.text("添加跳过路径")) { addExclusion(to: location) }
                Button(language.text("移除跳过路径")) {
                    guard let selectedExclusion else { return }
                    catalog.setExcludedPaths(
                        location.excludedPaths.filter { $0 != selectedExclusion },
                        id: location.id
                    )
                    self.selectedExclusion = nil
                }
                .disabled(!location.excludedPaths.contains { $0 == selectedExclusion })
            }
            Text(language.text("路径会连同整个子树跳过。修改规则时，正在运行的位置会自动重启索引。"))
                .font(.caption)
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
            Divider()
            switchRow("登录时启动", isOn: Binding(
                get: { catalog.launchAtLogin },
                set: { catalog.setLaunchAtLogin($0) }
            ))
            switchRow("启动时显示主窗口", isOn: $catalog.showWindowAtLaunch)
            if updates.isConfigured {
                settingRow("自动检查更新") {
                    Toggle(language.text("自动检查更新"), isOn: Binding(
                        get: { updates.automaticallyChecksForUpdates },
                        set: updates.setAutomaticallyChecksForUpdates
                    ))
                    .labelsHidden()
                    .toggleStyle(.switch)
                    .accessibilityIdentifier("automatic-app-update-checks")
                }
            }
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

    static func checkGeneralPickerWidths() throws {
        for language in InterfaceLanguage.allCases {
            let languageWidth = pickerWidth(languagePicker(language, selection: .constant(language)), language: language)
            let appearanceWidth = pickerWidth(appearancePicker(language, selection: .constant(.system)), language: language)
            let latencyWidth = pickerWidth(fileEventLatencyPicker(language, selection: .constant(.standard)), language: language)
            guard (60...160).contains(languageWidth), (60...160).contains(appearanceWidth),
                  (45...160).contains(latencyWidth) else {
                throw SelfTest.Failure("Settings pickers are not compact (\(language.rawValue): \(languageWidth), \(appearanceWidth), \(latencyWidth) pt)")
            }
        }
        print("SETTINGS_LAYOUT PASS (language, appearance and file event latency pickers)")
    }

    private static func pickerWidth(_ picker: some View, language: InterfaceLanguage) -> CGFloat {
        NSHostingView(rootView: WideSettingsPickerProbe { picker }
            .controlSize(.small).environment(\.locale, language.locale)).fittingSize.width
    }

    private var automaticSettingsCard: some View {
        settingsSection(language.text("自动校准与保留")) {
            Text(language.text("适用于所有监控位置"))
                .font(.caption)
                .foregroundStyle(.secondary)
            dayStepper("完整校准间隔", value: Binding(
                get: { catalog.calibrationDays },
                set: { catalog.calibrationDays = $0 }
            ), in: 1...7)
            dayStepper("变化历史保留", value: $catalog.historyRetentionDays, in: 1...30)
            switchRow("校准时使用低 IO 模式", isOn: $catalog.lowIOCalibration)
            Text(language.text("校准重新读取元数据，用于修正 APFS 快照、clone 或共享块造成的空间统计偏差；不会修改文件，但会产生磁盘读取。普通文件事件不会触发校准。"))
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    private func calibrationSettings(for location: MonitorLocation, model: IndexViewModel) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(language.text("校准与历史")).font(.subheadline.weight(.semibold))
            if let next = model.nextFullCalibrationDate {
                Text(language.text("下次完整校准：\(next.formatted(Date.FormatStyle(date: .numeric, time: .shortened, locale: language.locale)))"))
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            if let local = model.lastLocalCalibrationDate {
                Text(language.text("最近局部校准：\(local.formatted(Date.FormatStyle(date: .numeric, time: .shortened, locale: language.locale)))"))
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            if model.lastCalibrationDirectoryCount > 0 {
                Text(language.text("上次校准：\(model.lastCalibrationDirectoryCount) 个目录，\(Int(model.lastCalibrationDirectoriesPerSecond.rounded())) 目录/秒"))
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            if model.isMonitoring && model.currentDirectoryPath != location.path {
                Text(language.text("核对目录：\(model.currentDirectoryPath)"))
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .help(model.currentDirectoryPath)
                    .pathContextMenu(model.currentDirectoryPath, detail: .folder(model))
            }
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 8) { calibrationActions(for: model) }
                VStack(alignment: .leading, spacing: 6) { calibrationActions(for: model) }
            }
            if model.isCalibrating {
                Text(language.text(model.statusMessage)).font(.caption).foregroundStyle(.secondary)
            } else if !model.isMonitoring {
                Text(language.text("启动监控后可校准。"))
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            Button(language.text("清空历史"), role: .destructive) {
                historyToClear = location
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    @ViewBuilder private func calibrationActions(for model: IndexViewModel) -> some View {
        Button(language.text("重新核对当前目录"), action: model.calibrateCurrentDirectory)
            .disabled(!model.canCalibrate)
            .help(language.text("重新核对：\(model.currentDirectoryPath)"))
        Button(language.text("完整校准"), action: model.calibrate)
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
            HStack(spacing: 8) {
                Text(language.text("\(value.wrappedValue) 天")).monospacedDigit()
                Stepper(language.text(title), value: value, in: range)
                    .labelsHidden()
                    .controlSize(.mini)
                    .fixedSize()
                    .accessibilityValue(language.text("\(value.wrappedValue) 天"))
            }
        }
    }

    private func settingRow<Control: View>(_ title: String.LocalizationValue,
                                           @ViewBuilder control: () -> Control) -> some View {
        HStack(spacing: 8) {
            Text(language.text(title))
            Spacer(minLength: 8)
            control()
        }
    }

    private func settingsSection<Content: View>(_ title: String, @ViewBuilder content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(title).font(.headline)
            Divider()
            content()
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .topLeading)
        .nativeGroupBackground()
        .controlSize(.small)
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
        catalog.setExcludedPaths(current.excludedPaths + [url.path], id: current.id)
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

private struct WideSettingsPickerProbe: Layout {
    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        subviews[0].sizeThatFits(.init(width: 420, height: nil))
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        subviews[0].place(at: bounds.origin, proposal: .init(width: 420, height: nil))
    }
}

private struct LocationSettingsRow: View {
    @Environment(\.interfaceLanguage) private var language
    let location: MonitorLocation
    let catalog: MonitoringCatalog
    let remove: () -> Void
    @State private var confirmSwitch = false

    var body: some View {
        HStack(spacing: 8) {
            Image(systemName: location.kind == .startupVolume ? "internaldrive" : "folder")
                .foregroundStyle(.secondary)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 1) {
                Text(location.displayName(in: language)).lineLimit(1)
                Text(location.path)
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.middle)
            }
            .help(location.path)
            Spacer(minLength: 4)
            Toggle(language.text("启用 \(location.displayName(in: language))"), isOn: Binding(
                get: { location.isEnabled },
                set: { enabled in
                    if enabled && !catalog.overlaps(for: location.path).isEmpty { confirmSwitch = true }
                    else { catalog.setLocationEnabled(enabled, id: location.id) }
                }
            ))
            .labelsHidden()
            .toggleStyle(.switch)
            Button(role: .destructive, action: remove) {
                Image(systemName: "trash")
            }
            .buttonStyle(.borderless)
            .disabled(catalog.locations.count <= 1)
            .help(language.text("移除位置"))
            .accessibilityLabel(language.text("移除 \(location.displayName(in: language))"))
        }
        .pathContextMenu(location.path, detail: catalog.model(for: location.id).map { .folder($0) })
        .confirmationDialog(language.text("启用“\(location.displayName(in: language))”？"), isPresented: $confirmSwitch) {
            Button(language.text("停用重叠位置并启用")) { catalog.setLocationEnabled(true, id: location.id, switchOverlaps: true) }
            Button(language.text("取消"), role: .cancel) {}
        } message: {
            let names = catalog.overlaps(for: location.path).map { $0.displayName(in: language) }.joined(separator: ", ")
            Text(language.text("将停用以下位置，并保留已有索引：\(names)"))
        }
    }
}
