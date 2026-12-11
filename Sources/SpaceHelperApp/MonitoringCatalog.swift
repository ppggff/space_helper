import Combine
import Darwin
import Foundation
import ServiceManagement
import SpaceHelperCore

struct MonitorLocation: Codable, Identifiable, Equatable {
    enum Kind: String, Codable {
        case startupVolume
        case customDirectory
    }

    var id: UUID
    var path: String
    var kind: Kind
    var isEnabled: Bool
    var excludedPaths: [String]
    var name: String? = nil

    func displayName(in language: InterfaceLanguage) -> String {
        name ?? (kind == .startupVolume ? language.text("内置启动磁盘") : PathRules.name(of: path))
    }
}

enum FileEventLatency: Int, CaseIterable {
    case responsive = 120
    case standard = 200

    var seconds: TimeInterval { TimeInterval(rawValue) / 1_000 }
}

private struct StoredMonitoringSettings: Codable {
    var locations: [MonitorLocation]
    var selectedID: UUID
    var activeIDs: Set<UUID>
    var showWindowAtLaunch: Bool
    var calibrationMinutes: Double
    var historyRetentionDays: Int
    var lowIOCalibration: Bool?
    var fullDiskAccessAcknowledged: Bool?
    var spaceMapStyle: String?
    var dashboardArrangement: DashboardArrangement?
    var appearance: String?
    var interfaceLanguage: String?
    var fileEventLatencyMS: Int?
    var diagnosticsEnabled: Bool?
    var liveDiagnosticsEnabled: Bool?
    var allocationProbes: AllocationProbeSettings?
    var spaceMapMinimumMB: Int?
    var rapidChangeMinimumMB: Int?
    var searchHistory: [String]?
    var dashboardView: DashboardViewPreferences?
    var locationViews: [String: LocationViewPreferences]?
}

enum MonitorLocationError: LocalizedError {
    case invalidDirectory
    case externalVolume
    case alreadyCovered
    case lastLocation

    var errorDescription: String? {
        InterfaceLanguage.simplifiedChinese.text(message)
    }

    var message: String.LocalizationValue {
        switch self {
        case .invalidDirectory: "请选择启动磁盘上存在的目录"
        case .externalVolume: "不支持外置盘、网络卷或其他挂载位置"
        case .alreadyCovered: "该目录已被现有监控位置覆盖"
        case .lastLocation: "至少需要保留一个监控位置"
        }
    }
}

@MainActor
final class MonitoringCatalog: ObservableObject {
    private static let searchHistoryLimit = 12

    @Published private(set) var locations: [MonitorLocation]
    @Published private(set) var selectedID: UUID {
        didSet {
            updatePresentation()
            models[selectedID]?.updateVolumeCapacity()
            scheduleModelUpdate()
        }
    }
    @Published private(set) var launchAtLogin = false
    @Published private(set) var fullDiskAccessAcknowledged = false
    @Published private(set) var diskAccessStatus = DiskAccessStatus.inconclusive
    @Published private(set) var isTerminating = false
    @Published var interfaceLanguage: InterfaceLanguage = .simplifiedChinese {
        didSet { if oldValue != interfaceLanguage { saveSettings() } }
    }
    @Published var showWindowAtLaunch = true {
        didSet { saveSettings() }
    }
    @Published var spaceMapStyle: SpaceMapStyle = .bars {
        didSet { saveSettings() }
    }
    @Published var spaceMapMinimumMB = 0 {
        didSet { if oldValue != spaceMapMinimumMB { saveSettings() } }
    }

    var spaceMapMinimumAllocated: Int64 {
        Int64(min(max(0, spaceMapMinimumMB), 1_000_000_000)) * 1_000_000
    }
    @Published var rapidChangeThreshold = RapidChangeThreshold.mb500 {
        didSet { if oldValue != rapidChangeThreshold { saveSettings() } }
    }
    @Published var dashboardArrangement = DashboardArrangement() {
        didSet { saveSettings() }
    }
    @Published var dashboardView = DashboardViewPreferences() {
        didSet { if oldValue != dashboardView { saveSettings() } }
    }
    @Published var appearance: AppAppearance = .system {
        didSet { if oldValue != appearance { saveSettings() } }
    }
    @Published var calibrationMinutes = 4_320.0 {
        didSet {
            applyPerformanceSettings()
            saveSettings()
        }
    }
    @Published var lowIOCalibration = true {
        didSet {
            applyPerformanceSettings()
            saveSettings()
        }
    }
    @Published var historyRetentionDays = 7 {
        didSet {
            applyPerformanceSettings()
            volumeDiagnostics.setRetention(historyRetentionDays)
            saveSettings()
        }
    }
    @Published var allocationProbeSettings = AllocationProbeSettings() {
        didSet { if oldValue != allocationProbeSettings { saveSettings() } }
    }
    @Published var fileEventLatency: FileEventLatency = .standard {
        didSet {
            guard oldValue != fileEventLatency else { return }
            for (id, model) in models {
                model.fseventsLatency = fileEventLatency.seconds
                restartMonitoringIfActive(model, id: id)
            }
            saveSettings()
        }
    }
    @Published var diagnosticsEnabled = false {
        didSet {
            guard oldValue != diagnosticsEnabled else { return }
            for recorder in diagnosticRecorders.values { recorder.setEnabled(diagnosticsEnabled) }
            volumeDiagnostics.setEnabled(diagnosticsEnabled)
            saveSettings()
        }
    }
    @Published private(set) var liveDiagnosticsEnabled = false
    @Published private(set) var liveDiagnosticsError: String.LocalizationValue?
    @Published private(set) var searchHistory: [String] = []
    private var liveDiagnosticsServer: LiveDiagnosticsServer?
    private var liveDiagnosticsGeneration = UUID()

    private let settingsURL: URL
    private let dataDirectory: URL
    private let volumeDiagnostics: VolumeDiagnostics
    let volumeHistory: VolumeHistoryModel
    let allocationProbes = AllocationProbes()
    private var diagnosticRecorders: [UUID: DiagnosticsRecorder] = [:]
    var diagnosticsDirectory: URL { dataDirectory.appendingPathComponent("Diagnostics", isDirectory: true) }
    /// 完全磁盘访问探测。生产使用真实探测，自检注入固定结果，避免测试依赖宿主 TCC 状态。
    private let diskAccessProbe: () -> DiskAccessStatus
    private var models: [UUID: IndexViewModel] = [:]
    private var locationViews: [String: LocationViewPreferences] = [:]
    private var pendingLocationViewSave: Task<Void, Never>?
    private(set) var windowSection: MainWindowView.Section? = .monitoring
    private var modelUpdateScheduled = false
    let statusItemTitle = CurrentValueSubject<String, Never>("—")

    func setWindowSection(_ section: MainWindowView.Section?) {
        guard windowSection != section else { return }
        windowSection = section
        updatePresentation()
        if section != nil { objectWillChange.send() }
    }

    private func updatePresentation() {
        for (id, model) in models {
            model.setWindowVisible(windowSection == .monitoring && id == selectedID)
        }
    }

    private var subscriptions: [UUID: [AnyCancellable]] = [:]
    private var activeIDs: Set<UUID> = []
    private var ruleRestarts: [UUID: Task<Void, Never>] = [:]

    var selectedModel: IndexViewModel {
        models[selectedID] ?? models.values.first!
    }

    func model(for id: UUID) -> IndexViewModel? {
        models[id]
    }

    var startupVolumeModel: IndexViewModel? {
        locations.first { $0.kind == .startupVolume && $0.path == "/" }.flatMap { models[$0.id] }
    }

    var selectedLocation: MonitorLocation {
        locations.first { $0.id == selectedID } ?? locations[0]
    }

    var calibrationDays: Int {
        get { max(1, min(7, Int((calibrationMinutes / 1_440).rounded()))) }
        set { calibrationMinutes = Double(max(1, min(7, newValue))) * 1_440 }
    }

    var volumeUsageText: String {
        let model = selectedModel
        return model.totalCapacity > 0 ? UIFormat.percent(model.volumeUsageRatio) : "—"
    }

    static var defaultSettingsURL: URL {
        LiveDiagnostics.defaultSettingsURL
    }

    static func savedInterfaceLanguage(at url: URL) -> InterfaceLanguage {
        loadSettings(from: url)?.interfaceLanguage.flatMap(InterfaceLanguage.init(rawValue:)) ?? .simplifiedChinese
    }

    init(
        settingsURL: URL? = nil,
        migrateLegacyDefaults: Bool = true,
        diskAccessProbe: @escaping () -> DiskAccessStatus = DiskAccessSettings.probe
    ) {
        self.settingsURL = settingsURL ?? Self.defaultSettingsURL
        self.diskAccessProbe = diskAccessProbe
        dataDirectory = self.settingsURL.deletingLastPathComponent()
        let volumes = VolumeDiagnostics(
            url: dataDirectory.appendingPathComponent("Diagnostics/volume-capacity.jsonl"),
            historyDirectory: dataDirectory.appendingPathComponent("VolumeHistory", isDirectory: true)
        )
        volumeDiagnostics = volumes
        volumeHistory = VolumeHistoryModel(diagnostics: volumes)
        launchAtLogin = SMAppService.mainApp.status == .enabled
        let diagnosticArgument = CommandLine.arguments.contains("--record-diagnostics")

        if let stored = Self.loadSettings(from: self.settingsURL), !stored.locations.isEmpty {
            locations = stored.locations
            selectedID = stored.locations.contains { $0.id == stored.selectedID } ? stored.selectedID : stored.locations[0].id
            activeIDs = stored.activeIDs
            showWindowAtLaunch = stored.showWindowAtLaunch
            spaceMapStyle = stored.spaceMapStyle.flatMap(SpaceMapStyle.init(rawValue:)) ?? .bars
            spaceMapMinimumMB = min(max(0, stored.spaceMapMinimumMB ?? 0), 1_000_000_000)
            rapidChangeThreshold = stored.rapidChangeMinimumMB.flatMap(RapidChangeThreshold.init(rawValue:)) ?? .mb500
            dashboardArrangement = stored.dashboardArrangement ?? DashboardArrangement()
            dashboardView = stored.dashboardView ?? DashboardViewPreferences()
            locationViews = stored.locationViews ?? [:]
            appearance = stored.appearance.flatMap(AppAppearance.init(rawValue:)) ?? .system
            interfaceLanguage = stored.interfaceLanguage.flatMap(InterfaceLanguage.init(rawValue:)) ?? .simplifiedChinese
            calibrationMinutes = stored.calibrationMinutes < 1_440 ? 4_320 : stored.calibrationMinutes
            lowIOCalibration = stored.lowIOCalibration ?? true
            historyRetentionDays = stored.historyRetentionDays
            fileEventLatency = stored.fileEventLatencyMS.flatMap(FileEventLatency.init(rawValue:)) ?? .standard
            fullDiskAccessAcknowledged = stored.fullDiskAccessAcknowledged ?? false
            diagnosticsEnabled = stored.diagnosticsEnabled ?? diagnosticArgument
            liveDiagnosticsEnabled = stored.liveDiagnosticsEnabled ?? false
            searchHistory = Array((stored.searchHistory ?? []).prefix(Self.searchHistoryLimit))
            if let probes = stored.allocationProbes {
                allocationProbeSettings = AllocationProbeSettings(intervalSeconds: Int(probes.interval), filesPerRound: probes.budget)
            }
        } else {
            let startup = MonitorLocation(id: UUID(), path: "/", kind: .startupVolume, isEnabled: true, excludedPaths: [])
            locations = [startup]
            selectedID = startup.id
            diagnosticsEnabled = diagnosticArgument
            if migrateLegacyDefaults,
               let legacyRoot = UserDefaults.standard.string(forKey: "rootPath"), legacyRoot != "/" {
                let custom = MonitorLocation(id: UUID(), path: legacyRoot, kind: .customDirectory, isEnabled: true, excludedPaths: [])
                locations[0].isEnabled = false
                locations.append(custom)
                selectedID = custom.id
                if UserDefaults.standard.bool(forKey: "restoreMonitoring") {
                    activeIDs = [custom.id]
                }
            }
        }
        for location in locations {
            installModel(for: location)
        }
        volumeDiagnostics.start(retentionDays: historyRetentionDays, diagnosticsEnabled: diagnosticsEnabled) { [weak self] reports, historyStart, jump in
            Task { @MainActor in
                guard let self, !self.isTerminating else { return }
                self.volumeHistory.update(reports, historyStart: historyStart)
                self.allocationProbes.tick(controllers: self.models.compactMapValues(\.allocationProbeController),
                                           settings: self.allocationProbeSettings, urgent: jump)
            }
        }
    }

    func select(_ id: UUID) {
        guard models[id] != nil, selectedID != id else { return }
        selectedID = id
        saveSettings()
    }

    func startSelectedMonitoring() {
        guard selectedModel.canStartMonitoring else { return }
        guard selectedLocation.isEnabled else {
            if selectedLocation.kind == .startupVolume, selectedLocation.name == nil {
                selectedModel.reportConfigurationError("请先在设置中启用内置启动磁盘")
            } else {
                selectedModel.reportConfigurationError("请先在设置中启用“\(selectedLocation.displayName(in: interfaceLanguage))”")
            }
            return
        }
        let status = verifyDiskAccess()
        guard status.isGranted else {
            selectedModel.reportConfigurationError(status.failureMessage ?? "完全磁盘访问验证失败，未开始监控")
            return
        }
        selectedModel.startMonitoring(restoringDirectory: true)
    }

    /// 重新探测并返回状态，供 UI 与启动检查共用。
    @discardableResult
    func verifyDiskAccess() -> DiskAccessStatus {
        let status = diskAccessProbe()
        diskAccessStatus = status
        fullDiskAccessAcknowledged = status.isGranted
        if !status.isGranted {
            for task in ruleRestarts.values { task.cancel() }
            ruleRestarts.removeAll()
            for model in models.values {
                model.stopMonitoring()
            }
        }
        saveSettings()
        return status
    }

    @discardableResult
    func verifyFullDiskAccess() -> Bool {
        verifyDiskAccess().isGranted
    }

    func restoreMonitoring() {
        guard verifyDiskAccess().isGranted else { return }
        for location in locations where location.isEnabled && activeIDs.contains(location.id) {
            models[location.id]?.startMonitoring(restoringDirectory: true)
        }
    }

    func restoreLiveDiagnostics() {
        if liveDiagnosticsEnabled { setLiveDiagnosticsEnabled(true) }
    }

    func setLiveDiagnosticsEnabled(_ enabled: Bool) {
        guard !isTerminating else { return }
        liveDiagnosticsError = nil
        if enabled, liveDiagnosticsServer == nil {
            let generation = UUID()
            do {
                let endpoint = try LiveDiagnostics.endpoint(for: settingsURL)
                let server = LiveDiagnosticsServer(endpoint: endpoint) { [weak self] request in
                    guard let self, self.liveDiagnosticsGeneration == generation, self.liveDiagnosticsEnabled,
                          !self.isTerminating else { return LiveDiagnosticsReport.failure("Diagnostics connection is disabled") }
                    return LiveDiagnosticsReport.reply(to: request, catalog: self)
                }
                try server.start()
                liveDiagnosticsGeneration = generation
                liveDiagnosticsServer = server
            } catch {
                liveDiagnosticsError = "无法开启本机诊断连接：\(error.localizedDescription)"
            }
        } else if !enabled {
            stopLiveDiagnostics()
        }
        let isEnabled = liveDiagnosticsServer != nil
        guard liveDiagnosticsEnabled != isEnabled else { return }
        liveDiagnosticsEnabled = isEnabled
        saveSettings()
    }

    private func stopLiveDiagnostics() {
        liveDiagnosticsGeneration = UUID()
        liveDiagnosticsServer?.stop()
        liveDiagnosticsServer = nil
    }

    func prepareForTermination() {
        if pendingLocationViewSave != nil { saveSettings() }
        stopLiveDiagnostics()
        allocationProbes.stop()
        volumeDiagnostics.stop()
        for task in ruleRestarts.values { task.cancel() }
        for model in models.values {
            model.prepareForTermination()
        }
    }

    func beginTermination() -> [@Sendable () async throws -> Void] {
        isTerminating = true
        if pendingLocationViewSave != nil { saveSettings() }
        stopLiveDiagnostics()
        allocationProbes.stop()
        volumeDiagnostics.stop()
        for task in ruleRestarts.values { task.cancel() }
        let volumes = volumeDiagnostics
        return models.values.map { $0.terminationWork() } + [{ volumes.flushHistory() }]
    }

    func overlaps(for path: String) -> [MonitorLocation] {
        let normalized = PathRules.normalize(path)
        return locations.filter {
            let existing = PathRules.normalize($0.path)
            return $0.isEnabled && existing != normalized &&
                (PathRules.contains(normalized, under: existing) || PathRules.contains(existing, under: normalized))
        }
    }

    func addLocation(path: String, name: String? = nil, switchOverlaps: Bool = false, selectAfterAdding: Bool = true) throws {
        let normalized = PathRules.normalize(path)
        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: normalized, isDirectory: &isDirectory), isDirectory.boolValue else {
            throw MonitorLocationError.invalidDirectory
        }
        var rootInfo = stat()
        var pathInfo = stat()
        guard "/".withCString({ stat($0, &rootInfo) }) == 0,
              normalized.withCString({ stat($0, &pathInfo) }) == 0 else {
            throw MonitorLocationError.invalidDirectory
        }
        guard pathInfo.st_dev == rootInfo.st_dev, !PathRules.contains(normalized, under: "/Volumes") else {
            throw MonitorLocationError.externalVolume
        }
        let overlaps = overlaps(for: normalized)
        guard overlaps.isEmpty || switchOverlaps else { throw MonitorLocationError.alreadyCovered }
        for location in overlaps { setLocationEnabled(false, id: location.id) }
        let kind: MonitorLocation.Kind = normalized == "/" ? .startupVolume : .customDirectory
        let trimmedName = name?.trimmingCharacters(in: .whitespacesAndNewlines)
        let customName = trimmedName.flatMap { $0.isEmpty ? nil : $0 }
        let id: UUID
        if let index = locations.firstIndex(where: { PathRules.normalize($0.path) == normalized }) {
            var location = locations[index]
            location.kind = kind
            location.isEnabled = true
            if name != nil { location.name = customName }
            if location != locations[index] { locations[index] = location }
            id = location.id
        } else {
            let location = MonitorLocation(
                id: UUID(), path: normalized, kind: kind, isEnabled: true, excludedPaths: [],
                name: customName
            )
            locations.append(location)
            installModel(for: location)
            id = location.id
        }
        if selectAfterAdding, selectedID != id { selectedID = id }
        saveSettings()
    }

    func removeLocation(_ id: UUID) throws {
        guard locations.count > 1 else { throw MonitorLocationError.lastLocation }
        guard let location = locations.first(where: { $0.id == id }), let model = models[id] else { return }
        ruleRestarts.removeValue(forKey: id)?.cancel()
        model.stopMonitoring()
        activeIDs.remove(id)
        locations.removeAll { $0.id == id }
        models.removeValue(forKey: id)
        subscriptions.removeValue(forKey: id)
        locationViews.removeValue(forKey: id.uuidString)
        scheduleModelUpdate()
        if selectedID == id, let first = locations.first {
            selectedID = first.id
        }
        saveSettings()
        Task { @MainActor in
            while model.isStopping {
                try? await Task.sleep(for: .milliseconds(10))
            }
            let snapshot = snapshotURL(for: location.id)
            try? FileManager.default.removeItem(at: snapshot)
            try? FileManager.default.removeItem(at: SnapshotStore.deltaURL(for: snapshot))
            try? FileManager.default.removeItem(at: ChangeHistoryStore.legacyURL(for: snapshot))
            try? FileManager.default.removeItem(at: ChangeHistoryStore.activityURL(for: snapshot))
            let calibration = snapshot.deletingPathExtension().appendingPathExtension("calibration.json")
            try? FileManager.default.removeItem(at: calibration)
        }
    }

    func setLocationEnabled(_ enabled: Bool, id: UUID, switchOverlaps: Bool = false) {
        guard let index = locations.firstIndex(where: { $0.id == id }), locations[index].isEnabled != enabled else { return }
        if enabled {
            let overlaps = overlaps(for: locations[index].path)
            guard overlaps.isEmpty || switchOverlaps else { return }
            for other in overlaps { setLocationEnabled(false, id: other.id) }
        }
        locations[index].isEnabled = enabled
        if !enabled {
            ruleRestarts.removeValue(forKey: id)?.cancel()
            models[id]?.stopMonitoring()
        }
        saveSettings()
    }

    func setFullDiskAccessAcknowledged(_ enabled: Bool) {
        fullDiskAccessAcknowledged = enabled
        if !enabled {
            for task in ruleRestarts.values { task.cancel() }
            ruleRestarts.removeAll()
            for model in models.values {
                model.stopMonitoring()
            }
        }
        saveSettings()
    }

    func setExcludedPaths(_ paths: [String], id: UUID) {
        guard let index = locations.firstIndex(where: { $0.id == id }) else { return }
        let normalized = Array(Set(paths.map(PathRules.normalize))).sorted()
        guard normalized != locations[index].excludedPaths, let model = models[id] else { return }
        locations[index].excludedPaths = normalized
        model.updateExcludedPaths(exclusions(for: locations[index]))
        restartMonitoringIfActive(model, id: id)
        saveSettings()
    }

    private func restartMonitoringIfActive(_ model: IndexViewModel, id: UUID) {
        guard model.isMonitoring, !isTerminating else { return }
        model.stopMonitoring()
        ruleRestarts[id] = Task {
            while model.isStopping && !Task.isCancelled {
                try? await Task.sleep(for: .milliseconds(20))
            }
            guard !Task.isCancelled else { return }
            ruleRestarts.removeValue(forKey: id)
            guard locations.contains(where: { $0.id == id && $0.isEnabled }), verifyDiskAccess().isGranted else { return }
            model.startMonitoring(restoringDirectory: true)
        }
    }

    func setLaunchAtLogin(_ enabled: Bool) {
        do {
            if enabled {
                try SMAppService.mainApp.register()
            } else {
                try SMAppService.mainApp.unregister()
            }
        } catch {
            selectedModel.reportConfigurationError("登录启动设置失败：\(error.localizedDescription)")
        }
        launchAtLogin = SMAppService.mainApp.status == .enabled
    }

    func snapshotURL(for id: UUID) -> URL {
        dataDirectory.appendingPathComponent("locations", isDirectory: true)
            .appendingPathComponent("\(id.uuidString).shidx")
    }

    private func exclusions(for location: MonitorLocation) -> Set<String> {
        var paths = Set(location.excludedPaths)
        let root = PathRules.normalize(location.path)
        let support = PathRules.normalize(dataDirectory.path)
        if support != root, PathRules.contains(support, under: root) {
            paths.insert(support)
        } else {
            paths.insert(settingsURL.path)
            let snapshots = PathRules.normalize(snapshotURL(for: location.id).deletingLastPathComponent().path)
            if snapshots != root, PathRules.contains(snapshots, under: root) { paths.insert(snapshots) }
        }
        return paths
    }

    private func installModel(for location: MonitorLocation) {
        let recorder = DiagnosticsRecorder(
            rotatingAt: diagnosticsDirectory.appendingPathComponent("monitor-\(location.id.uuidString).jsonl"),
            limitBytes: 8 * 1024 * 1024,
            enabled: diagnosticsEnabled
        )
        diagnosticRecorders[location.id] = recorder
        let model = IndexViewModel(
            snapshotURL: snapshotURL(for: location.id),
            calibrationInterval: calibrationMinutes * 60,
            historyRetentionDays: historyRetentionDays,
            lowIOCalibration: lowIOCalibration,
            fseventsLatency: fileEventLatency.seconds,
            excludedPaths: exclusions(for: location),
            diagnosticRecorder: recorder,
            viewPreferences: locationViews[location.id.uuidString] ?? LocationViewPreferences()
        )
        model.rootPath = location.path
        models[location.id] = model
        model.setWindowVisible(windowSection == .monitoring && location.id == selectedID)
        let key = location.id.uuidString
        subscriptions[location.id] = [
            model.objectWillChange.sink { [weak self] _ in self?.scheduleModelUpdate() },
            model.$viewPreferences.removeDuplicates().dropFirst().sink { [weak self] preferences in
                guard let self else { return }
                let previous = self.locationViews.updateValue(preferences, forKey: key) ?? LocationViewPreferences()
                if previous.directoryPath != preferences.directoryPath || previous.directoryHistory != preferences.directoryHistory {
                    self.scheduleLocationViewSave()
                } else {
                    self.saveSettings()
                }
            }
        ]
    }

    func clearDiagnostics() async throws {
        let recorders = Array(diagnosticRecorders.values)
        let volumes = volumeDiagnostics
        let directory = diagnosticsDirectory
        let locations = snapshotURL(for: selectedID).deletingLastPathComponent()
        try await Task.detached(priority: .utility) {
            let current = Set(recorders.flatMap { [$0.url, $0.previousURL] }.map(\.path) + volumes.logURLs.map(\.path))
            let files = FileManager.default
            for (folder, prefix) in [(directory, "monitor-"), (locations, "diagnostics-")] where files.fileExists(atPath: folder.path) {
                for file in try files.contentsOfDirectory(at: folder, includingPropertiesForKeys: [.isRegularFileKey]) {
                    let name = file.deletingPathExtension().lastPathComponent
                    guard file.pathExtension == "jsonl", name.hasPrefix(prefix), !current.contains(file.path) else { continue }
                    var id = name.dropFirst(prefix.count)
                    if id.hasSuffix(".previous") { id = id.dropLast(".previous".count) }
                    guard UUID(uuidString: String(id)) != nil,
                          try file.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile == true else { continue }
                    try files.removeItem(at: file)
                }
            }
            try volumes.clear()
            for recorder in recorders { try recorder.clear() }
        }.value
    }

    private func scheduleModelUpdate() {
        guard !modelUpdateScheduled else { return }
        modelUpdateScheduled = true
        // Published properties notify before assignment. Read the completed model
        // update once, even when one poll changes several displayed values.
        Task { @MainActor in
            modelUpdateScheduled = false
            syncActivity()
            let title = volumeUsageText
            if title != statusItemTitle.value { statusItemTitle.send(title) }
            if windowSection != nil { objectWillChange.send() }
        }
    }

    private func syncActivity() {
        let current = Set(models.compactMap { id, model in
            (model.isMonitoring || ruleRestarts[id] != nil) && locations.first(where: { $0.id == id })?.isEnabled == true ? id : nil
        })
        guard activeIDs != current else { return }
        activeIDs = current
        saveSettings()
    }

    private func applyPerformanceSettings() {
        for model in models.values {
            model.updateSettings(calibrationMinutes: calibrationMinutes, historyRetentionDays: historyRetentionDays, lowIOCalibration: lowIOCalibration)
        }
    }

    func rememberSearch(_ query: String) {
        let text = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty, searchHistory.first != text else { return }
        searchHistory = [text] + searchHistory.lazy.filter { $0 != text }.prefix(Self.searchHistoryLimit - 1)
        saveSettings()
    }

    func clearSearchHistory() {
        guard !searchHistory.isEmpty else { return }
        searchHistory = []
        saveSettings()
    }

    private func scheduleLocationViewSave() {
        pendingLocationViewSave?.cancel()
        pendingLocationViewSave = Task { [weak self] in
            // Rapid navigation updates the in-memory history immediately. Write once when it settles.
            do { try await Task.sleep(for: .milliseconds(250)) }
            catch { return }
            self?.saveSettings()
        }
    }

    private func saveSettings() {
        pendingLocationViewSave?.cancel()
        pendingLocationViewSave = nil
        guard !locations.isEmpty else { return }
        let stored = StoredMonitoringSettings(
            locations: locations,
            selectedID: selectedID,
            activeIDs: activeIDs,
            showWindowAtLaunch: showWindowAtLaunch,
            calibrationMinutes: calibrationMinutes,
            historyRetentionDays: historyRetentionDays,
            lowIOCalibration: lowIOCalibration,
            fullDiskAccessAcknowledged: fullDiskAccessAcknowledged,
            spaceMapStyle: spaceMapStyle.rawValue,
            dashboardArrangement: dashboardArrangement,
            appearance: appearance == .system ? nil : appearance.rawValue,
            interfaceLanguage: interfaceLanguage.rawValue,
            fileEventLatencyMS: fileEventLatency.rawValue,
            diagnosticsEnabled: diagnosticsEnabled,
            liveDiagnosticsEnabled: liveDiagnosticsEnabled,
            allocationProbes: allocationProbeSettings,
            spaceMapMinimumMB: spaceMapMinimumMB,
            rapidChangeMinimumMB: rapidChangeThreshold.rawValue,
            searchHistory: searchHistory.isEmpty ? nil : searchHistory,
            dashboardView: dashboardView == DashboardViewPreferences() ? nil : dashboardView,
            locationViews: locationViews.isEmpty ? nil : locationViews
        )
        do {
            try FileManager.default.createDirectory(at: dataDirectory, withIntermediateDirectories: true)
            try JSONEncoder().encode(stored).write(to: settingsURL, options: .atomic)
        } catch {
            selectedModel.reportConfigurationError("设置保存失败：\(error.localizedDescription)")
        }
    }

    private static func loadSettings(from url: URL) -> StoredMonitoringSettings? {
        guard let data = try? Data(contentsOf: url) else { return nil }
        return try? JSONDecoder().decode(StoredMonitoringSettings.self, from: data)
    }
}

private extension Sequence where Element == Double {
    func sum() -> Double {
        reduce(0, +)
    }
}
