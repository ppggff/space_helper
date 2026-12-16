import SwiftUI

struct AboutView: View {
    @ObservedObject var catalog: MonitoringCatalog

    private static let project = URL(string: "https://github.com/ppggff/space_helper")!
    private static let version = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "—"
    private static let build = Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? "—"

    var body: some View {
        let language = catalog.interfaceLanguage
        VStack(spacing: 0) {
            Image(nsImage: catalog.appIcon.image ?? NSApp.applicationIconImage)
                .resizable().scaledToFit()
                .frame(width: 104, height: 104)
                .accessibilityHidden(true)
            Text(verbatim: "Space Helper")
                .font(.system(size: 24, weight: .semibold))
            Text(language.text("版本 \(Self.version)（构建 \(Self.build)）"))
                .foregroundStyle(.secondary)
                .textSelection(.enabled)
                .padding(.top, 4)
            Text(language.text("实时监控磁盘用量，快速定位空间变化。\n查看每个文件夹增加或减少了多少空间。"))
                .multilineTextAlignment(.center)
                .lineSpacing(3)
                .frame(width: 310, height: 64)
            Link(destination: Self.project) {
                Label("github.com/ppggff/space_helper", systemImage: "arrow.up.right.square")
            }
            .padding(.bottom, 16)
            Divider()
            HStack(spacing: 20) {
                Link(language.text("版本记录"), destination: Self.project.appending(path: "releases"))
                Link(language.text("反馈问题"), destination: Self.project.appending(path: "issues"))
                Link("MIT License", destination: Self.project.appending(path: "blob/main/LICENSE"))
            }
            .padding(.top, 14)
            Text(verbatim: "© 2026 ppggff")
                .font(.caption)
                .foregroundStyle(.secondary)
                .padding(.top, 10)
        }
        .padding(.horizontal, 24)
        .padding(.vertical, 20)
        .frame(width: 380)
        .fixedSize()
    }
}
