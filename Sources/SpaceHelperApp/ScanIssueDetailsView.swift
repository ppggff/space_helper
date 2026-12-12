import Darwin
import SwiftUI
import SpaceHelperCore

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

struct ScanIssueDetailsView: View {
    @Environment(\.interfaceScale) private var zoom
    @Environment(\.interfaceLanguage) private var language
    @ObservedObject var model: IndexViewModel
    let category: ScanIssueCategory
    @Environment(\.dismiss) private var dismiss
    @State private var issues: [ScanIssue]?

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
            FileListSectionHeading(title: language.text("路径"), count: issues.map { language.text("\($0.count) 项") })
            if let issues {
                if issues.isEmpty {
                    Text(language.text("暂无待处理路径")).font(zoom.formDetail).foregroundStyle(.secondary)
                } else {
                    FileListTable(title: language.text("路径"), columns: {
                        FileListCell(value: language.text("原因"), width: 172, tint: .secondary)
                    }) {
                        ForEach(issues, id: \.path) { issue in
                            FileListRow(name: PathRules.name(of: issue.path), detail: issue.path) {
                                FileListCell(value: category.reason(for: issue, in: language), width: 172, tint: .secondary)
                            }
                            .textSelection(.enabled)
                            .help(issue.path)
                            .pathContextMenu(issue.path, canReveal: issue.code != ENOENT)
                        }
                    }
                }
            } else {
                ProgressView().controlSize(zoom.smallControl)
            }
        }
        .padding(zoom.points(FileListLayout.containerInset))
        .frame(minWidth: zoom.points(520), idealWidth: zoom.points(650), minHeight: zoom.points(320), idealHeight: zoom.points(410), alignment: .topLeading)
        .background(.quaternary.opacity(0.1))
        .task(id: model.coverageRevision) {
            let allIssues = await model.coverageIssues()
            if !Task.isCancelled { issues = allIssues.filter(category.includes) }
        }
    }
}
