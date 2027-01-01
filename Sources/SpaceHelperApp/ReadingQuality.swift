import SwiftUI
import SpaceHelperCore

/// Only values already published by the monitoring owner. A view or menu
/// must never wait for an index or ask a volume to wake up to draw a badge.
struct IndexHealth: Equatable, Sendable {
    var pending: Date?
    var permissions = 0
    var otherIssues = 0
    var incomplete = false
    var unavailable = false
    var rebuilding = false
    var catchingUp = false
    var checkingShares = false
    var failed = false
    var indexWrite: CheckpointIssue?
    var historyWrite: CheckpointIssue?
    var calibrationWrite: CheckpointIssue?

    init(_ status: MonitoringStatus? = nil) {
        guard let status else { catchingUp = true; return }
        pending = status.pendingVerificationSince
        permissions = (status.issueCounts[EPERM] ?? 0) + (status.issueCounts[EACCES] ?? 0)
        otherIssues = max(0, status.totalIssueCount - permissions)
        incomplete = status.hasIncompleteSubtrees || status.totalIssueCount > 0 || permissions > 0
        unavailable = status.isRootUnavailable || status.needsReopening
        rebuilding = status.isRebuilding || status.recoveryRetryDelay != nil
        catchingUp = !status.isWatching || !status.eventQueueCaughtUp || status.isWaitingForStartupHistory
        checkingShares = status.isCheckingReferences == true
        indexWrite = status.indexWriteIssue
        historyWrite = status.historyWriteIssue
        calibrationWrite = status.calibrationWriteIssue
        failed = status.lastError != nil && !incomplete && indexWrite == nil && historyWrite == nil
    }
}

/// Occupancy is an index reading, changes cover a time range, and volume
/// capacity comes from a different source. These states can coexist.
struct ReadingQuality: Equatable, Sendable {
    enum Basis: Equatable, Sendable { case byPath, estimated, history }
    enum Area { case overview, space, changes }
    enum Issue: Int, Equatable, Sendable {
        case unavailable, offline, lowSpace, unsavedIndex, unsavedHistory, unsavedCalibration, pending, anchorPending, interrupted, omitted
        case rebuilding, failed, permission, uncovered, partial, gap, limited
        case saved, updating, checkingShares, waitingForChanges

        var label: String.LocalizationValue {
            switch self {
            case .unavailable: "暂时无法读取"
            case .offline: "位置不可用"
            case .lowSpace: "本地空间不足"
            case .unsavedIndex: "索引未保存"
            case .unsavedHistory: "变化历史未保存"
            case .unsavedCalibration: "校准进度未保存"
            case .pending: "待核对"
            case .anchorPending: "回推基准待核对"
            case .interrupted: "回推有缺口"
            case .omitted: "部分磁盘未计入"
            case .rebuilding: "正在重建索引"
            case .failed: "索引异常"
            case .permission: "访问受限"
            case .uncovered: "覆盖不完整"
            case .partial: "部分记录"
            case .gap: "区间有中断"
            case .limited: "明细不完整"
            case .saved: "已保存的读数"
            case .updating: "同步中"
            case .checkingShares: "正在核对共享空间"
            case .waitingForChanges: "变化数据未就绪"
            }
        }

        var warning: Bool { rawValue <= Issue.limited.rawValue }

        func applies(to area: Area) -> Bool {
            switch self {
            case .checkingShares, .interrupted: area != .changes
            case .gap, .waitingForChanges: area != .space
            default: true
            }
        }
    }

    struct Notice: Equatable, Sendable {
        let issue: Issue
        var source: String?
        var since: Date?
        var count: Int?
        var omission: UncountedReason?

        func text(_ language: InterfaceLanguage) -> String {
            var detail = language.text(omission?.label ?? issue.label)
            if omission != nil { detail = language.text("未计入") + " · " + detail }
            if let count { detail += " · " + language.text("\(count) 个路径") }
            if let since {
                detail += " · " + since.formatted(.dateTime.month().day().hour().minute().locale(language.locale))
            }
            return [source, detail].compactMap { $0 }.joined(separator: " · ")
        }
    }

    let basis: Basis
    var notices: [Notice] = []

    private func applies(_ issue: Issue, to area: Area) -> Bool {
        if basis != .history && area == .space && (issue == .partial || issue == .limited) { return false }
        if basis == .history && area == .changes && issue == .anchorPending { return false }
        return issue.applies(to: area)
    }

    func primary(in area: Area = .overview) -> Issue? {
        notices.lazy.map(\.issue).filter { applies($0, to: area) }.min { $0.rawValue < $1.rawValue }
    }

    // A pending check, partial history or restricted paths remain in the
    // footer. They must not hide a simultaneous failure that needs attention.
    var headerIssue: Issue? {
        notices.map(\.issue).filter {
            switch $0 {
            case .unavailable, .offline, .lowSpace, .unsavedIndex, .unsavedHistory,
                 .unsavedCalibration, .failed: true
            default: false
            }
        }.min { $0.rawValue < $1.rawValue }
    }

    var rateUnavailable: Bool { blocksRate(completeSince: nil) }

    func blocksRate(completeSince start: Date?) -> Bool {
        notices.contains { notice in
            if notice.issue == .pending {
                guard let start, let since = notice.since else { return true }
                return since > start
            }
            return [.unavailable, .offline, .saved, .rebuilding, .failed, .waitingForChanges].contains(notice.issue)
        }
    }
    var hasWarning: Bool { notices.contains { $0.issue.warning } }
    var hasOmissions: Bool { notices.contains { $0.issue == .omitted } }

    var basisLabel: String.LocalizationValue {
        switch basis {
        case .history: "历史估算"
        case .estimated: "去重估算"
        case .byPath: "按路径"
        }
    }

    func title(_ language: InterfaceLanguage, area: Area = .overview) -> String {
        if let issue = primary(in: area) { return language.text(issue.label) }
        if basis == .history { return language.text(basisLabel) }
        return language.text("已同步")
    }

    func details(_ language: InterfaceLanguage, area: Area = .overview) -> [String] {
        var lines = notices.filter { applies($0.issue, to: area) }.map { $0.text(language) }
        if notices.contains(where: { $0.issue == .unsavedHistory || $0.issue == .unsavedIndex }) {
            lines.append(language.text("最新数据尚未写入本地，应用会自动重试。保存前退出可能丢失尚未写入的变化。"))
        }
        if lines.isEmpty && basis != .history {
            lines.append(language.text("文件事件已追平，索引没有已知的覆盖缺口。"))
        }
        if area != .changes {
            switch basis {
            case .estimated: lines.append(language.text("按克隆和硬链接分摊占用，实际释放空间可能不同。"))
            case .byPath: lines.append(language.text("按路径相加，共享空间可能重复计入。"))
            case .history: lines.append(language.text("历史占用由已有索引和变化记录回推。"))
            }
        }
        if notices.contains(where: { $0.issue == .pending || ($0.issue == .anchorPending && area != .changes) }) {
            lines.append(language.text(basis == .history
                ? "回推使用的索引尚未核对完。这不代表所选时段发生过中断。"
                : "核对完成前，索引中的占用可能偏高或偏低。"))
        }
        return lines
    }

    mutating func add(_ issue: Issue, source: String? = nil, since: Date? = nil, count: Int? = nil) {
        notices.append(Notice(issue: issue, source: source, since: since, count: count))
    }

    mutating func include(_ health: IndexHealth, name: String, saved: Bool = false) {
        if let pending = health.pending { add(basis == .history ? .anchorPending : .pending, source: name, since: pending) }
        // Current access and connectivity are not evidence of a historical gap.
        guard basis != .history else { return }
        if health.unavailable { add(.offline, source: name) }
        else if saved { add(.saved, source: name) }
        else if health.rebuilding { add(.rebuilding, source: name) }
        else if health.catchingUp { add(.updating, source: name) }
        if health.indexWrite == .lowSpace || health.historyWrite == .lowSpace || health.calibrationWrite == .lowSpace {
            add(.lowSpace, source: name)
        }
        if health.calibrationWrite != nil { add(.unsavedCalibration, source: name) }
        if health.indexWrite != nil { add(.unsavedIndex, source: name) }
        if health.historyWrite != nil { add(.unsavedHistory, source: name) }
        if health.failed { add(.failed, source: name) }
        if health.permissions > 0 { add(.permission, source: name, count: health.permissions) }
        if health.otherIssues > 0 || health.incomplete && health.permissions == 0 {
            add(.uncovered, source: name, count: health.otherIssues > 0 ? health.otherIssues : nil)
        }
        if basis == .estimated && health.checkingShares { add(.checkingShares, source: name) }
    }

    mutating func omit(_ disks: [UncountedDisk]) {
        for disk in disks { notices.append(.init(issue: .omitted, source: disk.name, omission: disk.reason)) }
    }

    static func history(_ page: HistoricalDirectoryPage?, omitted: [UncountedDisk]) -> Self {
        var result = Self(basis: .history)
        result.omit(omitted)
        guard let page else { result.add(.unavailable); return result }
        if page.estimateInterrupted == true { result.add(.interrupted) }
        else if page.at == nil { result.add(.unavailable) }
        else if page.directory.estimatedBytes == nil { result.add(.partial) }
        if page.coverageSummarized == true { result.add(.uncovered) }
        if page.directory.detailsMissing || page.change?.coverage.limited == true { result.add(.limited) }
        if let change = page.change, change.coverage.incomplete || change.coverage.from == nil || !change.unknownChildren.isEmpty {
            result.add(.partial)
        }
        return result
    }
}

extension IndexViewModel {
    func readingQuality(name: String, estimated: Bool) -> ReadingQuality {
        var result = ReadingQuality(basis: estimated ? .estimated : .byPath)
        var health = indexHealth
        health.unavailable = health.unavailable || availability != .connected
        health.catchingUp = health.catchingUp || isStarting || isShowingSavedIndex || isRestoringHistory
        let absent = recordsCount == 0 && !health.unavailable && !isMonitoring && !isStarting
        if absent {
            result.add(.unavailable, source: name)
            health.catchingUp = false
        } else if recordsCount == 0 {
            health.catchingUp = true
        }
        result.include(health, name: name, saved: !isMonitoring && recordsCount > 0)
        return result
    }
}

extension DiskScope {
    var readingQuality: ReadingQuality {
        let primary = holder ?? model
        let estimated = model.allocationMeasure == .estimated
        var result = primary.readingQuality(name: primary.rootPath, estimated: estimated)
        for disk in counted {
            guard let owner = disk.model, owner !== primary else { continue }
            result.notices += owner.readingQuality(name: disk.name, estimated: estimated).notices
        }
        result.omit(uncounted)
        if model.activityGap || counted.contains(where: { $0.model?.diskSummary?.gap == true }) { result.add(.gap) }
        if isIncomplete { result.add(.partial) }
        if isLimited { result.add(.limited) }
        if !changeAvailable || !model.intervalAvailable { result.add(.waitingForChanges) }
        return result
    }
}

private struct ReadingQualityKey: EnvironmentKey {
    static let defaultValue: ReadingQuality? = nil
}

extension EnvironmentValues {
    var readingQuality: ReadingQuality? {
        get { self[ReadingQualityKey.self] }
        set { self[ReadingQualityKey.self] = newValue }
    }
}

/// The status bar stays the same size as individual disks change state.
/// Look up the other owners only when the user opens the popover.
struct MonitoringNotesButton: View {
    @Environment(\.readingQuality) private var quality
    @Environment(\.interfaceLanguage) private var language
    @Environment(\.interfaceScale) private var zoom
    @State private var presented = false
    let otherAlerts: () -> [ReadingQuality.Notice]

    var body: some View {
        let title = language.text("监控状态")
        Button { presented.toggle() } label: {
            Image(systemName: "info.circle")
                .font(zoom.caption)
                .foregroundStyle(.secondary)
                .frame(width: zoom.points(18), height: zoom.points(18))
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help(title)
        .accessibilityLabel(title)
        .accessibilityValue(quality?.title(language) ?? "")
        .accessibilityIdentifier("monitoring-notes")
        .popover(isPresented: $presented, arrowEdge: .top) {
            QualityDetails(quality: quality, otherAlerts: otherAlerts())
        }
    }
}

struct QualityDetails: View {
    @Environment(\.interfaceLanguage) private var language
    @Environment(\.interfaceScale) private var zoom
    let quality: ReadingQuality?
    var otherAlerts: [ReadingQuality.Notice] = []

    var body: some View {
        VStack(alignment: .leading, spacing: zoom.points(9)) {
            HStack {
                Text(language.text("监控状态")).font(zoom.headline)
                Spacer(minLength: zoom.points(8))
                if let quality {
                    Text(language.text(quality.basisLabel)).font(zoom.caption).foregroundStyle(.secondary)
                }
            }
            Divider()
            ViewThatFits(in: .vertical) {
                notes.fixedSize(horizontal: false, vertical: true)
                ScrollView { notes }
            }
            .frame(maxHeight: zoom.points(300), alignment: .top)
            .fixedSize(horizontal: false, vertical: true)
        }
        .padding(zoom.points(14))
        .frame(width: zoom.points(310), alignment: .leading)
        .lineLimit(nil)
        .textSelection(.enabled)
    }

    private var notes: some View {
        VStack(alignment: .leading, spacing: zoom.points(7)) {
            if let quality {
                detailLines(quality.details(language))
            }
            if !otherAlerts.isEmpty {
                if let quality {
                    Divider()
                    Text(language.text(quality.basis == .history ? "当前监控" : "其他监控位置"))
                        .font(zoom.caption).foregroundStyle(.secondary)
                }
                detailLines(otherAlerts.map { $0.text(language) })
            } else if quality == nil {
                Text(language.text("暂无监控提示")).font(zoom.callout)
            }
        }
    }

    private func detailLines(_ lines: [String]) -> some View {
        VStack(alignment: .leading, spacing: zoom.points(7)) {
            ForEach(lines.indices, id: \.self) { index in
                Text(lines[index]).font(zoom.callout).fixedSize(horizontal: false, vertical: true)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
    }
}
