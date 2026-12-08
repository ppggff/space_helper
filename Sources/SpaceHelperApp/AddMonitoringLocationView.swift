import AppKit
import SpaceHelperCore
import SwiftUI

struct AddMonitoringLocationButton: View {
    @Environment(\.interfaceLanguage) private var language
    let catalog: MonitoringCatalog
    var selectAfterAdding = true
    @State private var isPresented = false

    var body: some View {
        Button(language.text("添加监控位置…")) { isPresented = true }
            .sheet(isPresented: $isPresented) {
                AddMonitoringLocationView(catalog: catalog, selectAfterAdding: selectAfterAdding)
                    .environment(\.interfaceLanguage, language)
            }
    }
}

private struct AddMonitoringLocationView: View {
    @Environment(\.dismiss) private var dismiss
    @Environment(\.interfaceLanguage) private var language
    @ObservedObject var catalog: MonitoringCatalog
    let selectAfterAdding: Bool
    @State private var path: String?
    @State private var name = ""
    @State private var confirmOverlap = false
    @State private var errorMessage: String.LocalizationValue?

    private struct Preset {
        let path: String
        let title: String.LocalizationValue
        let symbol: String
    }

    private var presets: [Preset] {
        let files = FileManager.default
        let userFolders: [(FileManager.SearchPathDirectory, String.LocalizationValue, String)] = [
            (.desktopDirectory, "桌面", "desktopcomputer"),
            (.documentDirectory, "文稿", "doc"),
            (.downloadsDirectory, "下载", "arrow.down.circle")
        ]
        return [
            Preset(path: "/", title: "内置启动磁盘", symbol: "internaldrive"),
            Preset(path: files.homeDirectoryForCurrentUser.path, title: "个人文件夹", symbol: "house")
        ] + userFolders.compactMap { directory, title, symbol in
            files.urls(for: directory, in: .userDomainMask).first.map {
                Preset(path: $0.path, title: title, symbol: symbol)
            }
        }
    }

    private var existingLocation: MonitorLocation? {
        guard let path else { return nil }
        return catalog.locations.first { PathRules.normalize($0.path) == path }
    }

    private var defaultName: String {
        guard let path else { return "" }
        return path == "/" ? language.text("内置启动磁盘") : PathRules.name(of: path)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text(language.text("添加监控位置")).font(.headline)
            Grid(alignment: .leading, horizontalSpacing: 16, verticalSpacing: 10) {
                GridRow(alignment: .top) {
                    Text(language.text("监控位置")).padding(.top, 4)
                    VStack(alignment: .leading, spacing: 4) {
                        locationMenu
                        if let path {
                            Text(path)
                                .font(.caption)
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                                .truncationMode(.middle)
                                .help(path)
                        }
                    }
                }
                GridRow {
                    Text(language.text("名称（可选）"))
                    TextField(language.text("名称（可选）"), text: $name, prompt: Text(defaultName))
                        .textFieldStyle(.roundedBorder)
                        .disabled(path == nil)
                }
            }
            if let errorMessage {
                Text(language.text(errorMessage)).foregroundStyle(.red)
            } else if existingLocation != nil {
                Text(language.text("此位置已存在，保存时会保留已有索引和历史。"))
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            HStack {
                Spacer()
                Button(language.text("取消")) { dismiss() }
                    .keyboardShortcut(.cancelAction)
                Button(language.text(existingLocation == nil ? "添加" : "保存")) {
                    addLocation()
                }
                .keyboardShortcut(.defaultAction)
                .disabled(path == nil)
            }
        }
        .padding(20)
        .frame(width: 460)
        .confirmationDialog(language.text(selectAfterAdding ? "切换监控位置？" : "添加重叠的监控位置？"),
                            isPresented: $confirmOverlap, presenting: path) { _ in
            Button(language.text(selectAfterAdding ? "停用重叠位置并切换" : "停用重叠位置并添加")) {
                addLocation(switchOverlaps: true)
            }
            Button(language.text("取消"), role: .cancel) {}
        } message: { path in
            let names = catalog.overlaps(for: path).map { $0.displayName(in: language) }.joined(separator: ", ")
            Text(language.text("选择“\(path)”将停用以下位置，并保留已有索引：\(names)"))
        }
    }

    private var locationMenu: some View {
        let choices = presets
        let preset = choices.first { $0.path == path }
        return Menu {
            ForEach(choices, id: \.path) { preset in
                Button { selectPath(preset.path) } label: {
                    Label(language.text(preset.title), systemImage: preset.symbol)
                }
            }
            Divider()
            Button(language.text("选择其他文件夹…"), action: chooseFolder)
        } label: {
            if let preset {
                Label(language.text(preset.title), systemImage: preset.symbol)
            } else if path != nil {
                Label(defaultName, systemImage: "folder")
            } else {
                Text(language.text("选择位置"))
            }
        }
        .accessibilityLabel(language.text("监控位置"))
        .accessibilityValue(preset.map { language.text($0.title) } ?? defaultName)
    }

    private func chooseFolder() {
        let panel = NSOpenPanel()
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.allowsMultipleSelection = false
        panel.prompt = language.text("选择")
        panel.directoryURL = URL(fileURLWithPath: path ?? catalog.selectedLocation.path)
        guard panel.runModal() == .OK, let url = panel.url else { return }
        selectPath(url.path)
    }

    private func selectPath(_ newPath: String) {
        let normalized = PathRules.normalize(newPath)
        guard normalized != path else { return }
        path = normalized
        name = existingLocation?.name ?? ""
        errorMessage = nil
    }

    private func addLocation(switchOverlaps: Bool = false) {
        guard let path else { return }
        errorMessage = nil
        do {
            try catalog.addLocation(path: path, name: name, switchOverlaps: switchOverlaps, selectAfterAdding: selectAfterAdding)
            dismiss()
        } catch MonitorLocationError.alreadyCovered {
            confirmOverlap = true
        } catch {
            errorMessage = InterfaceLanguage.message(for: error)
        }
    }
}
