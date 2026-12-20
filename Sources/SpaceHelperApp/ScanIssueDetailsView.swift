import Darwin
import SwiftUI
import ServiceManagement
import SpaceHelperCore
import SpaceHelperProtocol

enum ScanIssueCategory: String, Identifiable {
    case permissions = "访问受限"
    case errors = "错误"

    var id: Self { self }
    var label: String.LocalizationValue { String.LocalizationValue(rawValue) }

    func includes(_ issue: ScanIssue) -> Bool {
        let needsPermission = issue.code == EACCES || issue.code == EPERM
        return self == .permissions ? needsPermission : !needsPermission
    }

    func reason(for issue: ScanIssue, in language: InterfaceLanguage) -> String {
        let description: String
        switch issue.code {
        case EACCES: description = language.text("没有访问权限")
        case EPERM: description = language.text("系统不允许访问")
        case EAGAIN: description = language.text("等待补扫")
        default: description = String(cString: strerror(issue.code))
        }
        return language.text("\(description)（\(issue.code)）")
    }
}

enum MonitoringSettingsTarget: Hashable {
    case diskAccess, background, restricted
}

enum RestrictedGuidance {
    case diskAccess, background, relaunch, approval, enable, restore, active

    static func resolve(access: DiskAccessStatus, requested: Bool, connected: Bool,
                        enabled: Bool, pending: Bool, failed: Bool) -> Self {
        if !access.isGranted { return .diskAccess }
        if !requested { return .background }
        if !connected { return .relaunch }
        if pending { return .approval }
        if failed { return .restore }
        return enabled ? .active : .enable
    }

    static func verifyRouting() throws {
        let cases: [(DiskAccessStatus, Bool, Bool, Bool, Bool, Bool, Self, MonitoringSettingsTarget?)] = [
            (.denied, true, true, true, false, false, .diskAccess, .diskAccess),
            (.granted, false, false, false, false, false, .background, .background),
            (.granted, true, false, false, false, false, .relaunch, .background),
            (.granted, true, true, true, true, false, .approval, nil),
            (.granted, true, true, false, false, false, .enable, .restricted),
            (.granted, true, true, true, false, true, .restore, .restricted),
            (.granted, true, true, true, false, false, .active, .restricted)
        ]
        for (access, requested, connected, enabled, pending, failed, expected, destination) in cases {
            let advice = resolve(access: access, requested: requested, connected: connected,
                                 enabled: enabled, pending: pending, failed: failed)
            guard advice == expected, advice.target == destination,
                  InterfaceLanguage.english.text(advice.message) != InterfaceLanguage.simplifiedChinese.text(advice.message)
            else { throw SelfTest.Failure("Unexpected restricted guidance for \(expected)") }
        }
        print("RESTRICTED_GUIDANCE PASS (settings destinations, approval and active service)")
    }

    var message: String.LocalizationValue {
        switch self {
        case .diskAccess: "请先检查 Space Helper 的完全磁盘访问权限，然后重新验证。"
        case .background: "要补充受限目录的占用和文件数，请先启用独立后台服务。"
        case .relaunch: "独立后台服务尚未连接。请检查后台设置，从菜单栏退出并重新打开 Space Helper。"
        case .approval: "请在「登录项与扩展」中允许「Space Helper」，批准后自动开始统计。"
        case .enable: "启用受限目录统计，可补充启动卷上符合条件的目录占用和文件数。"
        case .restore: "受限目录统计未能恢复，请检查服务状态。"
        case .active: "受限目录统计已启用。补充占用不会补全文件索引，这些路径仍计入「未覆盖」。"
        }
    }

    var target: MonitoringSettingsTarget? {
        switch self {
        case .diskAccess: .diskAccess
        case .background, .relaunch: .background
        case .enable, .restore, .active: .restricted
        case .approval: nil
        }
    }
}

struct ScanIssueDetailsView: View {
    @Environment(\.interfaceScale) private var zoom
    @Environment(\.interfaceLanguage) private var language
    let model: IndexViewModel
    let category: ScanIssueCategory
    @ObservedObject var catalog: MonitoringCatalog
    let openSettings: (MonitoringSettingsTarget) -> Void
    @AppStorage(DailyConnection.preference) private var backgroundRequested = false
    @Environment(\.dismiss) private var dismiss
    @State private var issues: [ScanIssue]?

    private var showResults: Bool { category == .permissions && DailyConnection.restrictedAvailable }

    private enum Column: String {
        case path, bytes, files, status, reason
        var numeric: Bool { self == .bytes || self == .files }
        var size: FileColumn {
            let width: CGFloat
            switch self {
            case .path, .reason: width = 152
            case .bytes: width = 82
            case .files: width = 68
            case .status: width = 104
            }
            return FileColumn(rawValue, width)
        }
    }

    private enum StateLabel: Int {
        case included, partial, measuring, catchingUp, incomplete, unreadable, policy, subtreePolicy, unavailable, idle

        var label: String.LocalizationValue {
            switch self {
            case .included: "已计入"
            case .partial: "部分计入"
            case .measuring: "正在统计…"
            case .catchingUp: "补扫中"
            case .incomplete: "扫描不完整"
            case .unreadable: "系统拒绝读取"
            case .policy: "校验未通过"
            case .subtreePolicy: "子目录受限"
            case .unavailable: "暂不可用"
            case .idle: "未查询"
            }
        }

        var explanation: String.LocalizationValue {
            switch self {
            case .included: "已计入按路径分配大小和文件数。"
            case .partial: "只计入本次可读的文件。≥ 表示已知下限，覆盖范围变化时重新建立基线。"
            case .measuring, .catchingUp: "等待完整读数，将自动刷新。"
            case .incomplete: "子目录未完全覆盖，不把部分结果当作总量。"
            case .unreadable: "系统服务无法打开该目录或其上级。"
            case .policy: "目录身份、路径或所在卷未通过检查，或属于监控服务自身。"
            case .subtreePolicy: "子目录未通过安全校验，已跳过整项，避免计入不完整的总量。"
            case .unavailable: "服务暂不可用或索引尚未就绪，将自动重试。"
            case .idle: "统计未启用，或此路径不符合当前监控位置的查询条件。"
            }
        }
    }

    private struct Row {
        let issue: ScanIssue
        let size: TreeSize?
        let state: StateLabel
        let reason: String
    }

    @State private var sort = FileListSort<Column>(field: .status)

    private func heading(_ key: String.LocalizationValue, _ column: Column, _ layout: FileColumnLayout? = nil) -> some View {
        FileListHeading(label: key, field: column, sort: $sort, ascendingFirst: !column.numeric,
                        identifier: "issue-sort-" + column.rawValue, resize: layout.map { ($0, column.size) })
    }

    private func state(_ tree: RestrictedRoot?, size: TreeSize?) -> StateLabel {
        guard let tree else { return .idle }
        if size?.partialGeneration != nil { return .partial }
        if size != nil { return .included }
        guard model.restrictedCandidatesForDisplay.contains(tree) else { return .idle }
        switch model.restrictedFailures[tree] {
        case .policy: return .policy
        case .subtreePolicy: return .subtreePolicy
        case .unreadable: return .unreadable
        case .incomplete: return .incomplete
        case .unavailable: return .unavailable
        case .catchingUp: return .catchingUp
        case nil: return .measuring
        }
    }

    private func ordered(_ issues: [ScanIssue]) -> [Row] {
        let byPath = Dictionary(uniqueKeysWithValues: model.restrictedCandidatesForDisplay.map { ($0.path, $0) })
        let rows = issues.map { issue in
            let tree = showResults ? byPath[issue.path] : nil
            let size = tree.flatMap { model.restrictedSizes[$0] }
            return Row(issue: issue, size: size, state: state(tree, size: size),
                       reason: category.reason(for: issue, in: language))
        }
        return rows.sorted { lhs, rhs in
            let a = lhs.issue.path, b = rhs.issue.path
            switch sort.field {
            case .path: return sort.namePrecedes(a, b, tie: a < b)
            case .reason: return sort.namePrecedes(lhs.reason, rhs.reason, tie: a < b)
            case .status: return sort.precedes(lhs.state.rawValue, rhs.state.rawValue, tie: a < b)
            case .bytes: return sort.precedes(lhs.size?.bytes, rhs.size?.bytes, tie: a < b)
            case .files: return sort.precedes(lhs.size?.files, rhs.size?.files, tie: a < b)
            }
        }
    }

    @ViewBuilder private func resultCells(_ row: Row, _ layout: FileColumnLayout) -> some View {
        let prefix = row.size?.partialGeneration == nil ? "" : "≥"
        FileListCell(value: row.size.map { prefix + language.bytes($0.bytes) } ?? "—", width: layout.width(Column.bytes.size))
        FileListCell(value: row.size.map { prefix + $0.files.formatted(.number.locale(language.locale)) } ?? "—",
                     width: layout.width(Column.files.size))
        FileListCell(value: language.text(row.state.label), width: layout.width(Column.status.size),
                     tint: row.state == .included ? .green : row.state.rawValue < StateLabel.idle.rawValue ? .orange : .secondary)
            .help(language.text(row.state.explanation))
    }

    private var summaryHelp: String {
        let counts = Dictionary(grouping: model.restrictedCandidatesForDisplay) {
            state($0, size: model.restrictedSizes[$0])
        }
        return counts.keys.sorted { $0.rawValue < $1.rawValue }.map {
            language.text($0.label) + " " + String(counts[$0]?.count ?? 0)
        }.joined(separator: " · ")
    }

    private var guidance: RestrictedGuidance {
        .resolve(access: catalog.diskAccessStatus, requested: backgroundRequested,
                 connected: DailyConnection.connected, enabled: catalog.restrictedMonitoring,
                 pending: catalog.restrictedApprovalNeeded, failed: catalog.restrictedRegistrationError != nil)
    }

    private func suggestion(_ advice: RestrictedGuidance) -> some View {
        HStack(spacing: zoom.points(8)) {
            Text(language.text(advice.message))
                .font(zoom.formDetail).fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity, alignment: .leading)
            if let target = advice.target {
                Button(language.text(advice == .active ? "查看设置" : "前往设置")) { openSettings(target) }
                    .accessibilityIdentifier("restricted-open-settings")
            } else {
                Button(language.text("打开登录项与扩展")) { SMAppService.openSystemSettingsLoginItems() }
                    .accessibilityIdentifier("restricted-open-login-items")
            }
        }
        .controlSize(zoom.smallControl)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: zoom.points(8)) {
            HStack {
                Text(category == .permissions ? language.text("访问受限的路径") : language.text("扫描与索引错误")).font(zoom.formTitle)
                Spacer()
                Button(language.text("完成")) { dismiss() }
                    .keyboardShortcut(.cancelAction)
                    .sheetHeaderControl(zoom)
            }
            if category == .errors, let message = model.errorText {
                Text(language.text(message)).font(zoom.formDetail).foregroundStyle(.red).textSelection(.enabled)
            }
            if showResults {
                if guidance == .active {
                    let count = model.restrictedCandidatesForDisplay.count
                    Text(model.restrictedSummary(in: language) + " · " + language.text("动态候选 \(count) 项"))
                        .font(zoom.formDetail).foregroundStyle(.secondary)
                        .help(summaryHelp)
                        .accessibilityIdentifier("restricted-summary")
                }
                if catalog.fileMonitoringRequested && !catalog.settingsReadFailed {
                    suggestion(guidance)
                }
            }
            FileListSectionHeading(title: language.text("路径"), count: issues.map { language.text("\($0.count) 项") })
            if let issues {
                if issues.isEmpty {
                    Text(language.text("暂无待处理路径")).font(zoom.formDetail).foregroundStyle(.secondary)
                } else {
                    let columns: [Column] = showResults ? [.bytes, .files, .status, .reason] : [.reason]
                    let rows = ordered(issues)
                    FileListTable(id: category == .permissions ? "restricted-paths" : "scan-errors",
                                  sizes: columns.map(\.size), title: { heading("路径", .path) }, columns: { layout in
                        if showResults {
                            heading("已分配", .bytes, layout)
                            heading("文件数", .files, layout)
                            heading("补充统计", .status, layout)
                        }
                        heading("原因", .reason, layout)
                    }) { layout in
                        ForEach(rows, id: \.issue.path) { row in
                            let issue = row.issue
                            FileListRow(name: PathRules.name(of: issue.path), detail: issue.path) {
                                if showResults { resultCells(row, layout) }
                                FileListCell(value: row.reason, width: layout.width(Column.reason.size), tint: .secondary)
                            }
                            .textSelection(.enabled)
                            .help(showResults ? issue.path + "\n" + language.text(row.state.explanation) : issue.path)
                            .pathContextMenu(issue.path, canReveal: issue.code != ENOENT)
                        }
                    }
                }
            } else {
                ProgressView().controlSize(zoom.smallControl)
            }
        }
        .padding(zoom.points(FileListLayout.containerInset))
        .frame(minWidth: zoom.points(showResults ? 680 : 520), idealWidth: zoom.points(showResults ? 840 : 650), minHeight: zoom.points(320), idealHeight: zoom.points(410), alignment: .topLeading)
        .background(.quaternary.opacity(0.1))
        .onAppear { if !showResults { sort.field = .path } }
        .task(id: model.coverageRevision) {
            let allIssues = await model.coverageIssues()
            if !Task.isCancelled { issues = allIssues.filter(category.includes) }
        }
    }
}
