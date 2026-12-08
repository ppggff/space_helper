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
    @Environment(\.interfaceLanguage) private var language
    @ObservedObject var model: IndexViewModel
    let category: ScanIssueCategory
    @Environment(\.dismiss) private var dismiss
    @State private var issues: [ScanIssue]?

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text(category == .permissions ? language.text("访问受限的路径") : language.text("扫描与索引错误")).font(.headline)
                Spacer()
                Button(language.text("完成")) { dismiss() }.keyboardShortcut(.cancelAction)
            }
            if category == .errors, let message = model.errorText {
                Text(language.text(message)).font(.caption).foregroundStyle(.red).textSelection(.enabled)
            }
            PanelView(title: language.text("路径"), trailing: issues.map { language.text("\($0.count) 项") } ?? "") {
                if let issues {
                    if issues.isEmpty {
                        Text(language.text("暂无待处理路径")).font(.caption).foregroundStyle(.secondary)
                    } else {
                        ScrollView {
                            LazyVStack(alignment: .leading, spacing: 0) {
                                ForEach(issues, id: \.path) { issue in
                                    VStack(alignment: .leading, spacing: 3) {
                                        Text(issue.path).textSelection(.enabled)
                                            .pathContextMenu(issue.path)
                                        Text(category.reason(for: issue, in: language)).foregroundStyle(.secondary)
                                    }
                                    .font(.caption)
                                    .frame(maxWidth: .infinity, alignment: .leading)
                                    .padding(.vertical, 5)
                                    Divider()
                                }
                            }
                        }
                    }
                } else {
                    ProgressView().controlSize(.small)
                }
            }
        }
        .padding(10)
        .frame(minWidth: 520, idealWidth: 650, minHeight: 320, idealHeight: 410, alignment: .topLeading)
        .background(.quaternary.opacity(0.1))
        .task(id: model.coverageRevision) {
            let allIssues = await model.coverageIssues()
            if !Task.isCancelled { issues = allIssues.filter(category.includes) }
        }
    }
}
