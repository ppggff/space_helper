import AppKit
import SpaceHelperCore
import SwiftUI

struct AddMonitoringLocationButton: View {
    @Environment(\.interfaceScale) private var zoom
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
                .padding(.horizontal, zoom.points(10))
                .padding(.vertical, zoom.points(6))
                .frame(maxWidth: .infinity, alignment: .leading)
        }
        .buttonStyle(BrowseButtonStyle())
        .sheet(isPresented: $isPresented) {
            AddMonitoringLocationView(catalog: catalog, selectAfterAdding: selectAfterAdding)
                .scaleAppSheet()
                .environment(\.interfaceLanguage, language)
        }
    }

    static func checkSheetSizing() async throws {
        let settings = FileManager.default.temporaryDirectory
            .appendingPathComponent("space-helper-location-layout-\(UUID().uuidString)/settings.json")
        let catalog = MonitoringCatalog(settingsURL: settings, migrateLegacyDefaults: false, diskAccessProbe: { .denied },
                                        mountedDisks: { [.startup, MountedDisk(path: "/Volumes/Example", name: "Example", volumeUUID: "sample")] })
        defer { try? FileManager.default.removeItem(at: settings.deletingLastPathComponent()) }
        // This check only needs the mount list. Drain all samplers before deleting the fixture.
        for finish in catalog.beginTermination() { try await finish() }
        let paths: [String?] = [
            nil, "/", FileManager.default.homeDirectoryForCurrentUser.path,
            "/Users/example/Projects/" + String(repeating: "Long folder name ", count: 12)
        ]
        for language in InterfaceLanguage.allCases {
            var previousHeight: CGFloat = 0
            for scale in InterfaceScale.allCases {
                let sizes = paths.map { path in
                    NSHostingView(rootView: AddMonitoringLocationView(catalog: catalog, selectAfterAdding: true, path: path)
                        .scaleAppSheet()
                        .environment(\.interfaceScale, scale)
                        .environment(\.interfaceLanguage, language)).fittingSize
                }
                let initial = sizes[0]
                // The two path examples have the same controls and disk choices.
                // A long name must not change the size of the sheet.
                guard abs(initial.width - scale.points(460)) < 1,
                      initial.height >= previousHeight,
                      sizes.allSatisfy({ abs($0.width - initial.width) < 0.5 && $0.height <= scale.points(520) }),
                      sizes[1].height > initial.height, abs(sizes[2].height - sizes[3].height) < 0.5 else {
                    throw SelfTest.Failure("Monitoring location sheet layout (\(language.rawValue), \(scale.label)): \(sizes)")
                }
                previousHeight = initial.height
            }
        }
        print("LOCATION_SHEET_LAYOUT PASS (empty, startup disk, home folder, long path at every zoom level)")
    }
}

struct AddMonitoringLocationView: View {
    @Environment(\.interfaceScale) private var zoom
    @Environment(\.dismiss) private var dismiss
    @Environment(\.interfaceLanguage) private var language
    @ObservedObject var catalog: MonitoringCatalog
    let selectAfterAdding: Bool
    @State private var enteredPath = ""
    @State private var editedOptions: LocationDiskOptions?
    @State private var diskExclusion: DiskExclusion?
    private var path: String? { enteredPath.isEmpty ? nil : PathRules.normalize(enteredPath) }
    @State private var name = ""
    @State private var errorMessage: String.LocalizationValue?

    init(catalog: MonitoringCatalog, selectAfterAdding: Bool, path: String? = nil) {
        self.catalog = catalog
        self.selectAfterAdding = selectAfterAdding
        _enteredPath = State(initialValue: path ?? "")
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
            Preset(path: "/", title: "根目录 /", symbol: "internaldrive"),
            Preset(path: files.homeDirectoryForCurrentUser.path, title: "个人文件夹", symbol: "house")
        ] + userFolders.compactMap { directory, title, symbol in
            files.urls(for: directory, in: .userDomainMask).first.map {
                Preset(path: $0.path, title: title, symbol: symbol)
            }
        }
    }

    private var defaultName: String {
        path == "/" ? language.text("根目录") : path.map(PathRules.name(of:)) ?? ""
    }

    private var existingLocation: MonitorLocation? {
        guard let path else { return nil }
        return catalog.fileLocations.first { $0.path == path && catalog.isConnected($0) }
    }

    // Native field measurements can vary when switching zoom levels.
    // Reserve the same row as the folder menu, including for long prompts.
    private var fieldHeight: CGFloat { zoom.points(24).rounded(.up) }

    var body: some View {
        let isExisting = existingLocation != nil
        VStack(alignment: .leading, spacing: zoom.points(16)) {
            Text(language.text("添加自定义位置")).font(zoom.formTitle)
            Grid(alignment: .leading, horizontalSpacing: zoom.points(16), verticalSpacing: zoom.points(10)) {
                GridRow(alignment: .top) {
                    Text(language.text("监控位置")).padding(.top, zoom.points(4))
                    VStack(alignment: .leading, spacing: zoom.points(4)) {
                        locationMenu
                            .frame(height: fieldHeight)
                        TextField(language.text("输入文件夹路径，例如 ~/Documents"), text: Binding(
                            get: { enteredPath }, set: { selectPath($0) }
                        ))
                        .textFieldStyle(.roundedBorder)
                        .font(zoom.formDetail)
                        .frame(height: fieldHeight)
                        .help(path ?? "")
                        .accessibilityIdentifier("monitoring-path")
                    }
                }
                GridRow {
                    Text(language.text("名称（可选）"))
                    TextField(language.text("名称（可选）"), text: $name, prompt: Text(defaultName))
                        .textFieldStyle(.roundedBorder)
                        .frame(height: fieldHeight)
                        .disabled(path == nil)
                }
            }
            if let path, path.hasPrefix("/") { diskChoices(path) }
            HStack(spacing: zoom.points(12)) {
                Text(language.text("此位置已存在，保存时会保留已有索引和历史。"))
                    .font(zoom.formDetail)
                    .foregroundStyle(.secondary)
                    .lineLimit(2)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .opacity(isExisting ? 1 : 0)
                    .accessibilityHidden(!isExisting)
                HStack(spacing: zoom.points(8)) {
                    Button(language.text("取消")) { dismiss() }
                        .keyboardShortcut(.cancelAction)
                    Button {
                        addLocation()
                    } label: {
                        Text(language.text(isExisting ? "保存" : "添加"))
                            .frame(minWidth: zoom.points(44))
                    }
                    .keyboardShortcut(.defaultAction)
                    .accessibilityIdentifier("save-monitoring-location")
                    .disabled(path?.hasPrefix("/") != true)
                }
                .fixedSize()
            }
            .frame(height: zoom.points(34))
        }
        .padding(zoom.points(20))
        .frame(width: zoom.points(460))
        .diskExclusionDialog($diskExclusion, language: language) { addLocation(confirming: $0) }
        .alert(language.text("无法保存监控位置"), isPresented: Binding(
            get: { errorMessage != nil },
            set: { if !$0 { errorMessage = nil } }
        )) {
            Button(language.text("好"), role: .cancel) {}
        } message: {
            if let errorMessage { Text(language.text(errorMessage)) }
        }
    }

    private func diskChoices(_ path: String) -> some View {
        var location = existingLocation ?? MonitorLocation(id: UUID(), path: path, kind: .customDirectory,
                                                          isEnabled: true, excludedPaths: [])
        let options = editedOptions ?? LocationDiskOptions(location)
        // Render the draft without publishing or starting a writer.
        options.apply(to: &location)
        let disks = catalog.includedDisks(of: location)
        return VStack(alignment: .leading, spacing: zoom.points(7)) {
            if path == "/" {
                Label(language.text("首次监控根目录会扫描这台 Mac 上可访问的文件，可能需要较长时间。"),
                      systemImage: "info.circle")
                    .fixedSize(horizontal: false, vertical: true)
                    .foregroundStyle(.secondary)
            }
            if !disks.isEmpty || path == "/" {
                Text(language.text("新接入的磁盘默认只记容量。勾选后，保存位置时会启用该盘的文件监控。"))
                    .foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }
            if !disks.isEmpty {
                ScrollView {
                    VStack(alignment: .leading, spacing: zoom.points(6)) {
                        ForEach(disks) { disk in diskChoice(disk, options: options) }
                    }
                    .padding(.horizontal, zoom.points(2))
                }
                .frame(height: zoom.points(CGFloat(min(4, disks.count)) * 28))
                .padding(.leading, zoom.points(18))
                Text(language.text("独立监控的磁盘也会在这里显示。取消勾选只从此位置排除。"))
                    .foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }
        }
        .font(zoom.formDetail)
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func diskChoice(_ disk: IncludedDisk, options: LocationDiskOptions) -> some View {
        let selection = Binding<Bool>(
            get: { disk.exception == nil },
            set: { selected in
                var draft = editedOptions ?? options
                draft.set(selected, for: disk.volumeUUID)
                editedOptions = draft
            })
        let detail = disk.exception != nil || !disk.isMounted ? language.text(disk.stateText) : disk.path
        return HStack(spacing: zoom.points(8)) {
            Toggle(isOn: selection) {
                Text(verbatim: disk.name).lineLimit(1).truncationMode(.middle)
            }
            .disabled(!disk.canBeSwitched)
            .accessibilityIdentifier("add-disk-choice")
            Spacer(minLength: 0)
            Text(verbatim: detail).foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle)
        }
        .help(disk.path)
        .frame(height: zoom.points(22))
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
        selectPath(PathRules.normalize(url.path))
    }

    private func selectPath(_ selected: String) {
        let previous = path
        enteredPath = selected
        guard previous != path else { return }
        editedOptions = nil
        name = existingLocation?.name ?? ""
        errorMessage = nil
    }

    private func addLocation(confirming confirmation: DiskExclusion? = nil) {
        guard let path else { return }
        errorMessage = nil
        do {
            // Resolve aliases in /Volumes before showing and applying disk choices for a root.
            if PathRules.contains(path, under: "/Volumes"),
               let resolved = realpath(path, nil) {
                defer { free(resolved) }
                let canonical = String(cString: resolved)
                if canonical != path { selectPath(canonical); return }
            }
            if let confirmation {
                guard existingLocation?.id == confirmation.location.id, editedOptions == confirmation.options else {
                    throw MonitorLocationError.diskExclusionChanged
                }
                try catalog.validateDiskExclusion(confirmation)
            } else if let location = existingLocation, let editedOptions,
                      let change = catalog.diskExclusion(for: location, options: editedOptions) {
                diskExclusion = change
                return
            }
            try catalog.addLocation(path: path, name: name, selectAfterAdding: selectAfterAdding, diskOptions: editedOptions)
            dismiss()
        } catch {
            errorMessage = InterfaceLanguage.message(for: error)
        }
    }
}
