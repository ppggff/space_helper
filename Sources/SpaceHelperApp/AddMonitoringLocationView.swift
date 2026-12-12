import AppKit
import SpaceHelperCore
import SwiftUI

struct AddMonitoringLocationButton: View {
    @Environment(\.interfaceLanguage) private var language
    let catalog: MonitoringCatalog
    var selectAfterAdding = true
    @State private var isPresented = false

    var body: some View {
        Button {
            isPresented = true
        } label: {
            Label(language.text("添加自定义位置…"), systemImage: "plus")
                .lineLimit(1)
                .padding(.horizontal, 10)
                .padding(.vertical, 6)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
        .buttonStyle(BrowseButtonStyle())
        .sheet(isPresented: $isPresented) {
            AddMonitoringLocationView(catalog: catalog, selectAfterAdding: selectAfterAdding)
                .scaleAppSheet()
                .environment(\.interfaceLanguage, language)
        }
    }

    static func checkSheetSizing() throws {
        let settings = FileManager.default.temporaryDirectory
            .appendingPathComponent("space-helper-location-layout-\(UUID().uuidString)/settings.json")
        let catalog = MonitoringCatalog(settingsURL: settings, migrateLegacyDefaults: false, diskAccessProbe: { .denied })
        let paths: [String?] = [
            nil, "/", FileManager.default.homeDirectoryForCurrentUser.path,
            "/Users/example/Projects/" + String(repeating: "Long folder name ", count: 12)
        ]
        for language in InterfaceLanguage.allCases {
            let sizes = paths.map { path in
                NSHostingView(rootView: AddMonitoringLocationView(catalog: catalog, selectAfterAdding: true, path: path)
                    .environment(\.interfaceLanguage, language)).fittingSize
            }
            let initial = sizes[0]
            guard (459...461).contains(initial.width),
                  sizes.allSatisfy({ abs($0.width - initial.width) < 0.5 && abs($0.height - initial.height) < 0.5 }) else {
                throw SelfTest.Failure("Adding a monitoring location changes sheet size (\(language.rawValue): \(sizes))")
            }
            let enlarged = NSHostingView(rootView: AddMonitoringLocationView(catalog: catalog, selectAfterAdding: true)
                .scaleAppSheet()
                .environment(\.interfaceScale, .largest)
                .environment(\.interfaceLanguage, language)).fittingSize
            guard abs(enlarged.width - initial.width * 1.5) < 1,
                  abs(enlarged.height - initial.height * 1.5) < 1 else {
                throw SelfTest.Failure("Monitoring location sheet did not respect the chosen interface scale")
            }
        }
        print("LOCATION_SHEET_LAYOUT PASS (empty, startup disk, home folder, long path and 150% zoom)")
    }
}

struct AddMonitoringLocationView: View {
    @Environment(\.dismiss) private var dismiss
    @Environment(\.interfaceLanguage) private var language
    @ObservedObject var catalog: MonitoringCatalog
    let selectAfterAdding: Bool
    @State private var path: String?
    @State private var name = ""
    @State private var errorMessage: String.LocalizationValue?

    init(catalog: MonitoringCatalog, selectAfterAdding: Bool, path: String? = nil) {
        self.catalog = catalog
        self.selectAfterAdding = selectAfterAdding
        _path = State(initialValue: path)
    }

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
            Preset(path: files.homeDirectoryForCurrentUser.path, title: "个人文件夹", symbol: "house")
        ] + userFolders.compactMap { directory, title, symbol in
            files.urls(for: directory, in: .userDomainMask).first.map {
                Preset(path: $0.path, title: title, symbol: symbol)
            }
        }
    }

    private var defaultName: String {
        path.map(PathRules.name(of:)) ?? ""
    }

    private var existingLocation: MonitorLocation? {
        guard let path else { return nil }
        return catalog.fileLocations.first { $0.path == path }
    }

    var body: some View {
        let isExisting = existingLocation != nil
        VStack(alignment: .leading, spacing: 16) {
            Text(language.text("添加自定义位置")).font(.headline)
            Grid(alignment: .leading, horizontalSpacing: 16, verticalSpacing: 10) {
                GridRow(alignment: .top) {
                    Text(language.text("监控位置")).padding(.top, 4)
                    VStack(alignment: .leading, spacing: 4) {
                        locationMenu
                            .frame(height: 24)
                        Text(verbatim: path ?? "/")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                            .truncationMode(.middle)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .help(path ?? "")
                            .opacity(path == nil ? 0 : 1)
                            .accessibilityHidden(path == nil)
                    }
                }
                GridRow {
                    Text(language.text("名称（可选）"))
                    TextField(language.text("名称（可选）"), text: $name, prompt: Text(defaultName))
                        .textFieldStyle(.roundedBorder)
                        .disabled(path == nil)
                }
            }
            HStack(spacing: 12) {
                Text(language.text("此位置已存在，保存时会保留已有索引和历史。"))
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(2)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .opacity(isExisting ? 1 : 0)
                    .accessibilityHidden(!isExisting)
                HStack(spacing: 8) {
                    Button(language.text("取消")) { dismiss() }
                        .keyboardShortcut(.cancelAction)
                    Button {
                        addLocation()
                    } label: {
                        Text(language.text(isExisting ? "保存" : "添加"))
                            .frame(minWidth: 44)
                    }
                    .keyboardShortcut(.defaultAction)
                    .disabled(path == nil)
                }
                .fixedSize()
            }
            .frame(height: 34)
        }
        .padding(20)
        .frame(width: 460)
        .alert(language.text("无法保存监控位置"), isPresented: Binding(
            get: { errorMessage != nil },
            set: { if !$0 { errorMessage = nil } }
        )) {
            Button(language.text("好"), role: .cancel) {}
        } message: {
            if let errorMessage { Text(language.text(errorMessage)) }
        }
    }

    private var locationMenu: some View {
        let choices = presets
        let preset = choices.first { $0.path == path }
        let title = preset.map { language.text($0.title) } ?? (path == nil ? language.text("选择文件夹") : defaultName)
        return Menu {
            ForEach(choices, id: \.path) { preset in
                Button { selectPath(preset.path) } label: {
                    Label(language.text(preset.title), systemImage: preset.symbol)
                }
            }
            Button(language.text("选择其他文件夹…"), action: chooseFolder)
        } label: {
            Label {
                Text(title)
                    .lineLimit(1)
                    .truncationMode(.middle)
            } icon: {
                Image(systemName: preset?.symbol ?? "folder")
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .accessibilityLabel(language.text("监控位置"))
        .accessibilityValue(title)
    }

    private func chooseFolder() {
        let panel = NSOpenPanel()
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.allowsMultipleSelection = false
        panel.prompt = language.text("选择")
        panel.directoryURL = URL(fileURLWithPath: path ?? NSHomeDirectory())
        guard panel.runModal() == .OK, let url = panel.url else { return }
        selectPath(url.path)
    }

    private func selectPath(_ selected: String) {
        let normalized = PathRules.normalize(selected)
        guard normalized != path else { return }
        path = normalized
        name = existingLocation?.name ?? ""
        errorMessage = nil
    }

    private func addLocation() {
        guard let path else { return }
        errorMessage = nil
        do {
            try catalog.addLocation(path: path, name: name, selectAfterAdding: selectAfterAdding)
            dismiss()
        } catch {
            errorMessage = InterfaceLanguage.message(for: error)
        }
    }
}
