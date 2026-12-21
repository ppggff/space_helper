import AppKit
import Combine
import CryptoKit
import Darwin
import Foundation
import ServiceManagement
import SpaceHelperCore
import SpaceHelperEngine

enum CatalogSection { case monitoring, settings }

struct MonitorLocation: Codable, Identifiable, Equatable {
    enum Kind: String, Codable {
        case startupVolume
        case disk
        case customDirectory
    }

    var id: UUID
    var path: String
    var kind: Kind
    var isEnabled: Bool
    var excludedPaths: [String]
    var name: String? = nil
    // Old settings identify one directory by path. Grouped locations retain
    // their chosen roots separately from the common index/navigation root.
    var groupedPaths: [String]? = nil
    var volumeUUID: String? = nil
    var monitorsFiles: Bool? = nil

    var isDisk: Bool { kind != .customDirectory }
    static func stableID(for key: String) -> UUID {
        let hash = Array(SHA256.hash(data: Data(key.utf8)))
        return UUID(uuid: (hash[0], hash[1], hash[2], hash[3], hash[4], hash[5], hash[6], hash[7],
                           hash[8], hash[9], hash[10], hash[11], hash[12], hash[13], hash[14], hash[15]))
    }

    var isMounted: Bool {
        guard let volumeUUID else { return true }
        let current = try? URL(fileURLWithPath: path).resourceValues(forKeys: [.volumeUUIDStringKey]).volumeUUIDString
        return current == volumeUUID
    }

    func displayName(in language: InterfaceLanguage) -> String {
        if let name { return name }
        if kind == .startupVolume { return language.text("内置启动磁盘") }
        return path == "/" ? language.text("根目录") : PathRules.name(of: path)
    }
}

struct MountedDisk: Equatable {
    let path: String
    let name: String?
    let volumeUUID: String?

    static let startup = Self(path: "/", name: nil, volumeUUID: nil)

    static func localVolumes() -> [Self] {
        let keys: [URLResourceKey] = [.volumeUUIDStringKey, .volumeIsLocalKey, .volumeNameKey]
        let urls = FileManager.default.mountedVolumeURLs(includingResourceValuesForKeys: keys, options: [.skipHiddenVolumes]) ?? []
        let external = urls.compactMap { url -> Self? in
            guard url.path != "/", let values = try? url.resourceValues(forKeys: Set(keys)),
                  values.volumeIsLocal == true, let uuid = values.volumeUUIDString else { return nil }
            return Self(path: url.path, name: values.volumeName, volumeUUID: uuid)
        }
        return [.startup] + external.sorted { $0.path < $1.path }
    }

    func matches(_ location: MonitorLocation) -> Bool {
        guard location.isDisk else { return false }
        if path == "/" { return location.kind == .startupVolume }
        return volumeUUID != nil && location.volumeUUID == volumeUUID
    }

    var location: MonitorLocation {
        let id = MonitorLocation.stableID(for: "space-helper-disk:" + (volumeUUID ?? path))
        return MonitorLocation(id: id, path: path, kind: path == "/" ? .startupVolume : .disk,
                               isEnabled: true, excludedPaths: [], name: name, volumeUUID: volumeUUID,
                               monitorsFiles: false)
    }
}

enum FileEventLatency: Int, CaseIterable {
    case responsive = 120
    case standard = 200

    var seconds: TimeInterval { TimeInterval(rawValue) / 1_000 }
}

struct StoredMonitoringSettings: Codable {
    var locations: [MonitorLocation]
    var selectedID: UUID
    var activeIDs: Set<UUID>
    var fileMonitoringRequested: Bool?
    var restrictedMonitoring: Bool?
    var archivedFolderGroups: [MonitorLocation]?
    var pendingRemovalIDs: Set<UUID>?
    var showWindowAtLaunch: Bool
    var calibrationMinutes: Double
    var historyRetentionDays: Int
    var lowIOCalibration: Bool?
    var fullDiskAccessAcknowledged: Bool?
    var spaceMapStyle: String?
    var dashboardArrangement: DashboardArrangement?
    var appearance: String?
    var appIcon: String?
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
    var interfaceScale: InterfaceScale?
    var statusItem: StatusItemPreferences?

    mutating func migrateLegacyMonitoring(in directory: URL) {
        guard fileMonitoringRequested == nil else { return }
        let running = activeIDs.intersection(locations.filter(\.isEnabled).map(\.id))
        for index in locations.indices {
            let location = locations[index]
            let wasRunning = running.contains(location.id)
            if location.kind == .startupVolume, location.path == "/" {
                // Keep the old index ID. Automatic capacity sampling uses a separate ID.
                let snapshot = directory.appendingPathComponent("locations/\(location.id.uuidString).shidx")
                if wasRunning || FileManager.default.fileExists(atPath: snapshot.path) {
                    locations[index].kind = .customDirectory
                }
            }
            // The global start must not silently start other, previously idle folders.
            if !running.isEmpty && !wasRunning && !locations[index].isDisk {
                locations[index].isEnabled = false
            }
        }
        fileMonitoringRequested = !running.isEmpty
    }
}

enum MonitorLocationError: LocalizedError {
    case invalidDirectory
    case externalVolume
    case filesystemRoot

    var errorDescription: String? {
        InterfaceLanguage.simplifiedChinese.text(message)
    }

    var message: String.LocalizationValue {
        switch self {
        case .invalidDirectory: "请选择启动磁盘上存在的目录"
        case .externalVolume: "不支持外置盘、网络卷或其他挂载位置"
        case .filesystemRoot: "请选择磁盘上的具体文件夹"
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

    @Published var rapidChangeThreshold = RapidChangeThreshold.mb500 {
        didSet { if oldValue != rapidChangeThreshold { saveSettings() } }
    }
    @Published var dashboardArrangement = DashboardArrangement() {
        didSet { saveSettings() }
    }
    @Published var dashboardView = DashboardViewPreferences() {
        didSet { if oldValue != dashboardView { saveSettings() } }
    }
    @Published var appIcon: AppIcon = .ember {
        didSet { if oldValue != appIcon { saveSettings() } }
    }
    @Published var appearance: AppAppearance = .system {
        didSet { if oldValue != appearance { saveSettings() } }
    }
    @Published var interfaceScale: InterfaceScale = .actual {
        didSet { if oldValue != interfaceScale { saveSettings() } }
    }
    @Published var statusItemPreferences = StatusItemPreferences() {
        didSet { if oldValue != statusItemPreferences { saveSettings() } }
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
            for disk in diskHistory.values { disk.diagnostics.setRetention(historyRetentionDays) }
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
    @Published private(set) var activeCapacityIDs: Set<UUID> = []
    @Published private(set) var fileMonitoringRequested = false
    @Published private(set) var searchHistory: [String] = []
    private var liveDiagnosticsServer: LiveDiagnosticsServer?
    private var liveDiagnosticsGeneration = UUID()

    private(set) var settingsReadFailed = false
    private let settingsURL: URL
    private let dataDirectory: URL
    private let volumeDiagnostics: VolumeDiagnostics
    let volumeHistory: VolumeHistoryModel
    private var diskHistory: [UUID: (diagnostics: VolumeDiagnostics, model: VolumeHistoryModel)] = [:]
    let allocationProbes = AllocationProbes()
    private var diagnosticRecorders: [UUID: DiagnosticsRecorder] = [:]
    var diagnosticsDirectory: URL { dataDirectory.appendingPathComponent("Diagnostics", isDirectory: true) }
    /// 完全磁盘访问探测。生产使用真实探测，自检注入固定结果，避免测试依赖宿主 TCC 状态。
    private var hasCheckedAccess = false
    private let diskAccessProbe: () -> DiskAccessStatus
    private let mountedDisks: () -> [MountedDisk]
    private var automaticDiskIDs: Set<UUID> = []
    private var diskNotifications: AnyCancellable?
    private var models: [UUID: IndexViewModel] = [:]
    private var locationViews: [String: LocationViewPreferences] = [:]
    private var pendingLocationViewSave: Task<Void, Never>?
    private(set) var windowSection: CatalogSection? = .monitoring
    private var modelUpdateScheduled = false
    private var lastStoppingFiles = false
    let statusItemUpdates = PassthroughSubject<Void, Never>()

    func setWindowSection(_ section: CatalogSection?) {
        guard windowSection != section else { return }
        windowSection = section
        updatePresentation()
        if section != nil { objectWillChange.send() }
    }

    private func updatePresentation() {
        for (id, model) in models {
            model.setWindowVisible(windowSection == .monitoring && id == selectedID)
            if windowSection == .monitoring, id == selectedID,
               fileLocations.contains(where: { $0.id == id }),
               !fileMonitoringRequested || (hasCheckedAccess && !diskAccessStatus.isGranted) || model.errorText != nil {
                model.loadSavedResults()
            }
        }
    }

    private var subscriptions: [UUID: [AnyCancellable]] = [:]
    private var activeIDs: Set<UUID> = []
    private var pendingFolderStarts: Set<UUID> = []
    private var archivedFolderGroups: [MonitorLocation] = []
    private var pendingRemovalIDs = Set<UUID>()
    private var remoteSampler: Task<Void, Never>?
    @Published private(set) var connectionProblem: String?
    @Published private(set) var servicePID: Int32?
    @Published private(set) var restrictedMonitoring = false
    @Published private(set) var restrictedApprovalNeeded = false
    @Published private(set) var restrictedRegistrationError: String?

    func restoreRestrictedMonitoring() {
        guard DailyConnection.restrictedAvailable, DailyConnection.connected, restrictedMonitoring,
              !settingsReadFailed, !isTerminating else { return }
        do {
            try DailyConnection.ensureDaemon()
            restrictedRegistrationError = nil
        } catch { restrictedRegistrationError = error.localizedDescription }
        checkRestrictedApproval()
    }

    private func checkRestrictedApproval() {
        guard restrictedMonitoring && DailyConnection.restrictedAvailable else {
            if restrictedApprovalNeeded { restrictedApprovalNeeded = false }
            return
        }
        let status = DailyConnection.daemon.status
        let pending = status == .requiresApproval
        if restrictedApprovalNeeded != pending { restrictedApprovalNeeded = pending }
        if status == .enabled, restrictedRegistrationError != nil { restrictedRegistrationError = nil }
    }

    func setRestrictedMonitoring(_ enabled: Bool) async throws {
        guard DailyConnection.restrictedAvailable, !isTerminating, !settingsReadFailed else {
            throw DailyFailure(message: "无法更改受限目录统计设置")
        }
        if enabled {
            // This flag records the user's explicit request. macOS gates the
            // daemon until approved, even if approval happens after UI exit.
            let status = DailyConnection.daemon.status
            guard DailyConnection.connected, status == .enabled || status == .requiresApproval else {
                throw DailyFailure(message: "系统服务尚未注册")
            }
        }
        let previous = restrictedMonitoring
        restrictedMonitoring = enabled
        guard saveSettings() else {
            restrictedMonitoring = previous
            throw DailyFailure(message: "无法保存受限目录统计设置")
        }
        restrictedRegistrationError = nil
        checkRestrictedApproval()
        if !enabled { try await DailyConnection.unregisterDaemon() }
        if DailyConnection.connected {
            _ = try await DailyConnection.send(.init(op: .synchronize))
            for model in models.values where model.isMonitoring { model.refresh() }
        }
    }
    private var ruleRestarts: [UUID: Task<Void, Never>] = [:]

    var selectedModel: IndexViewModel {
        models[selectedID]!
    }

    var currentModel: IndexViewModel? { models[selectedID] }

    var fileLocations: [MonitorLocation] { locations.filter { !$0.isDisk } }
    var enabledFileLocations: [MonitorLocation] { fileLocations.filter(\.isEnabled) }
    var hasCustomLocations: Bool { !fileLocations.isEmpty }
    var stoppingFiles: Bool { fileLocations.contains { models[$0.id]?.isStopping == true } }
    var mountedDiskLocations: [MonitorLocation] {
        locations.filter { activeCapacityIDs.contains($0.id) }
    }

    func model(for id: UUID) -> IndexViewModel? {
        models[id]
    }

    var selectedVolumeHistory: VolumeHistoryModel { diskHistory[selectedID]?.model ?? volumeHistory }

    var selectedLocation: MonitorLocation {
        locations.first { $0.id == selectedID } ?? locations[0]
    }

    var calibrationDays: Int {
        get { max(1, min(7, Int((calibrationMinutes / 1_440).rounded()))) }
        set { calibrationMinutes = Double(max(1, min(7, newValue))) * 1_440 }
    }

    func refreshStatusItemCapacity() {
        if locations.first(where: { $0.id == selectedID && $0.isDisk })?.isMounted == true {
            currentModel?.updateVolumeCapacity()
        }
        let preference = statusItemPreferences
        if preference.isVisible && preference.usesDisk {
            let id = statusDiskID(for: preference)
            if (id != selectedID || locations.first(where: { $0.id == id })?.isDisk == false),
               locations.first(where: { $0.id == id })?.isMounted == true { models[id]?.updateVolumeCapacity() }
        }
    }

    private func statusDiskID(for preferences: StatusItemPreferences) -> UUID {
        if let id = preferences.diskID { return id }
        if activeCapacityIDs.contains(selectedID) { return selectedID }
        return mountedDiskLocations.first(where: { $0.kind == .startupVolume })?.id ?? selectedID
    }

    var statusItemReadings: StatusItemReadings {
        let preferences = statusItemPreferences
        let diskID = statusDiskID(for: preferences)
        let folderID = preferences.locationID ?? (enabledFileLocations.contains(where: { $0.id == selectedID })
            ? selectedID : enabledFileLocations.first?.id)
        var readings = StatusItemReadings()
        if activeCapacityIDs.contains(diskID), let disk = locations.first(where: { $0.id == diskID }) {
            readings.diskName = disk.displayName(in: interfaceLanguage)
            let model = models[diskID]
            if let model, model.totalCapacity > 0 {
                readings.total = model.totalCapacity
                readings.free = model.availableCapacity
            } else if let sample = (diskHistory[diskID]?.model ?? volumeHistory).reports[.hour]?.latest {
                readings.total = sample.capacity
                readings.free = sample.available
            }
        }
        if let folderID, let folder = locations.first(where: { $0.id == folderID && !$0.isDisk }) {
            readings.folderName = folder.displayName(in: interfaceLanguage)
            if let model = models[folderID], model.recordsCount > 0 {
                readings.size = model.totals.uniqueAllocatedSize
                if model.isMonitoring { readings.rate = model.changeRatePerSecond }
            }
        }
        return readings
    }

    static var defaultSettingsURL: URL {
        LiveDiagnostics.defaultSettingsURL
    }

    static func savedInterfaceLanguage(at url: URL) -> InterfaceLanguage {
        (try? loadSettings(from: url))?.interfaceLanguage.flatMap(InterfaceLanguage.init(rawValue:)) ?? .simplifiedChinese
    }

    init(
        settingsURL: URL? = nil,
        migrateLegacyDefaults: Bool = true,
        diskAccessProbe: @escaping () -> DiskAccessStatus = DiskAccessSettings.probe,
        mountedDisks: @escaping () -> [MountedDisk] = MountedDisk.localVolumes
    ) {
        self.settingsURL = settingsURL ?? Self.defaultSettingsURL
        self.diskAccessProbe = diskAccessProbe
        self.mountedDisks = mountedDisks
        dataDirectory = self.settingsURL.deletingLastPathComponent()
        let volumes = VolumeDiagnostics(
            url: dataDirectory.appendingPathComponent("Diagnostics/volume-capacity.jsonl"),
            historyDirectory: dataDirectory.appendingPathComponent("VolumeHistory", isDirectory: true)
        )
        volumeDiagnostics = volumes
        volumeHistory = VolumeHistoryModel(diagnostics: volumes)
        launchAtLogin = SMAppService.mainApp.status == .enabled
        let diagnosticArgument = CommandLine.arguments.contains("--record-diagnostics")

        let loaded: StoredMonitoringSettings?
        do {
            loaded = try Self.loadSettings(from: self.settingsURL)
        } catch {
            // Never overwrite a newer, unreadable or damaged catalog with first-run defaults.
            settingsReadFailed = true
            loaded = nil
        }
        if var stored = loaded {
            stored.migrateLegacyMonitoring(in: dataDirectory)
            restrictedMonitoring = stored.restrictedMonitoring == true
            pendingRemovalIDs = stored.pendingRemovalIDs ?? []
            var replacements: [UUID: UUID] = [:]
            archivedFolderGroups = (stored.archivedFolderGroups ?? []) + stored.locations.filter {
                !$0.isDisk && $0.groupedPaths?.isEmpty == false
            }
            locations = stored.locations.flatMap { location -> [MonitorLocation] in
                if location.isDisk {
                    var disk = location
                    disk.monitorsFiles = false
                    return [disk]
                }
                // The legacy group's snapshot and history use its common root.
                // New folder IDs preserve those files when the folders are indexed.
                guard let roots = location.groupedPaths, !roots.isEmpty else { return [location] }
                let folders = roots.map { root in
                    MonitorLocation(id: MonitorLocation.stableID(for: "\(location.id.uuidString):\(root)"),
                                    path: root, kind: .customDirectory, isEnabled: location.isEnabled,
                                    excludedPaths: location.excludedPaths.filter {
                                        PathRules.contains($0, under: root) || PathRules.contains(root, under: $0)
                                    })
                }
                replacements[location.id] = folders.first?.id
                return folders
            }
            selectedID = replacements[stored.selectedID] ?? stored.selectedID
            fileMonitoringRequested = stored.fileMonitoringRequested ?? false
            showWindowAtLaunch = stored.showWindowAtLaunch
            spaceMapStyle = stored.spaceMapStyle.flatMap(SpaceMapStyle.init(rawValue:)) ?? .bars
            spaceMapMinimumMB = min(max(0, stored.spaceMapMinimumMB ?? 0), 1_000_000_000)
            rapidChangeThreshold = stored.rapidChangeMinimumMB.flatMap(RapidChangeThreshold.init(rawValue:)) ?? .mb500
            dashboardArrangement = stored.dashboardArrangement ?? DashboardArrangement()
            dashboardView = stored.dashboardView ?? DashboardViewPreferences()
            locationViews = stored.locationViews ?? [:]
            appIcon = stored.appIcon.flatMap(AppIcon.init(rawValue:)) ?? .ember
            appearance = stored.appearance.flatMap(AppAppearance.init(rawValue:)) ?? .system
            interfaceScale = stored.interfaceScale ?? .actual
            statusItemPreferences = stored.statusItem ?? StatusItemPreferences()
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
            locations = []
            selectedID = UUID()
            diagnosticsEnabled = diagnosticArgument
            let restoreLegacy = UserDefaults.standard.bool(forKey: "restoreMonitoring")
            if !settingsReadFailed, migrateLegacyDefaults,
               let legacyRoot = UserDefaults.standard.string(forKey: "rootPath"), legacyRoot != "/" {
                let location = MonitorLocation(id: UUID(), path: legacyRoot,
                                               kind: .customDirectory,
                                               isEnabled: true, excludedPaths: [])
                locations.append(location)
                selectedID = location.id
                fileMonitoringRequested = restoreLegacy
            }
        }
        for location in locations {
            installModel(for: location)
        }
        refreshMountedDisks()
        updatePresentation()
        // A quit during stop/cleanup leaves the durable request for the next launch.
        pendingRemovalIDs.subtract((locations + archivedFolderGroups).map(\.id))
        for id in pendingRemovalIDs { finishRemoval(id: id, waitingFor: nil) }
        let notifications = NSWorkspace.shared.notificationCenter
        diskNotifications = Publishers.Merge3(notifications.publisher(for: NSWorkspace.didMountNotification),
                                               notifications.publisher(for: NSWorkspace.didUnmountNotification),
                                               notifications.publisher(for: NSWorkspace.didRenameVolumeNotification))
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in self?.refreshMountedDisks() }
        if DailyConnection.connected {
            retryRemoteSampling()
        } else {
            volumeDiagnostics.start(retentionDays: historyRetentionDays, diagnosticsEnabled: diagnosticsEnabled,
                                    onMinute: { [weak self] minute in
                await self?.models.values.first { $0.rootPath == "/" && $0.isMonitoring }?.reconcileCapacity(minute)
            }) { [weak self] reports, historyStart, jump in
                Task { @MainActor in
                    guard let self, !self.isTerminating else { return }
                    self.volumeHistory.update(reports, historyStart: historyStart)
                    self.statusItemUpdates.send(())
                    self.allocationProbes.tick(controllers: self.models.compactMapValues(\.allocationProbeController),
                                               settings: self.allocationProbeSettings, urgent: jump)
                }
            }
        }
    }

    func retryRemoteSampling() {
        guard DailyConnection.connected, !isTerminating else { return }
        remoteSampler?.cancel()
        remoteSampler = Task { [weak self] in
            while !Task.isCancelled {
                guard let delay = await self?.readRemoteSamples() else { return }
                do { try await Task.sleep(for: .seconds(delay)) } catch { return }
            }
        }
    }

    private func readRemoteSamples() async -> Int {
        checkRestrictedApproval()
        do {
            let result = try await DailyConnection.send(.init(op: .capacity))
            guard !isTerminating, !Task.isCancelled else { return 5 }
            if servicePID != result.process || connectionProblem != nil {
                servicePID = result.process
                connectionProblem = nil
                for model in models.values where model.isMonitoring { model.refresh() }
            }
            if let primary = result.primaryCapacity {
                volumeHistory.update(primary.reports, historyStart: primary.earliest)
            }
            for (id, current) in result.otherCapacity ?? [:] where activeCapacityIDs.contains(id) {
                diskHistory[id]?.model.update(current.reports, historyStart: current.earliest)
            }
            statusItemUpdates.send(())
            if let probes = try? await DailyConnection.send(.init(op: .probes)), !Task.isCancelled, !isTerminating {
                allocationProbes.publishRemote(probes.probeRows, discovered: probes.discovered)
            }
            return result.primaryCapacity == nil ? 1 : 5
        } catch {
            guard !Task.isCancelled, !isTerminating else { return 5 }
            servicePID = nil
            connectionProblem = error.localizedDescription
            return 2
        }
    }

    func refreshMountedDisks() {
        guard !isTerminating else { return }
        var mounted: Set<UUID> = []
        for disk in mountedDisks() {
            if let index = locations.firstIndex(where: disk.matches) {
                let id = locations[index].id
                if locations[index].path != disk.path {
                    if let model = models[id], !model.canStartMonitoring {
                        if model.canStopMonitoring {
                            model.stopMonitoring()
                        }
                        continue
                    }
                    diskHistory.removeValue(forKey: id)?.diagnostics.stop()
                    activeCapacityIDs.remove(id)
                    locations[index].path = disk.path
                    installModel(for: locations[index])
                    if !automaticDiskIDs.contains(id) { saveSettings() }
                }
                mounted.insert(id)
            } else {
                let location = disk.location
                automaticDiskIDs.insert(location.id)
                if disk.path == "/" { locations.insert(location, at: 0) }
                else { locations.append(location) }
                installModel(for: location)
                mounted.insert(location.id)
            }
        }
        if activeCapacityIDs != mounted {
            let gone = activeCapacityIDs.subtracting(mounted)
            let added = mounted.subtracting(activeCapacityIDs)
            activeCapacityIDs = mounted
            for id in gone {
                diskHistory[id]?.diagnostics.stop()
                models[id]?.stopMonitoring()
                if automaticDiskIDs.remove(id) != nil {
                    locations.removeAll { $0.id == id }
                    models.removeValue(forKey: id)
                    subscriptions.removeValue(forKey: id)
                    diagnosticRecorders.removeValue(forKey: id)
                    diskHistory.removeValue(forKey: id)
                }
            }
            for id in added {
                models[id]?.updateVolumeCapacity()
                startVolumeHistory(for: id)
            }
            statusItemUpdates.send(())
        }
        selectAvailableFallback()
    }

    private func selectAvailableFallback() {
        let folders = enabledFileLocations
        guard !folders.contains(where: { $0.id == selectedID }) else { return }
        let fallback = folders.first ?? mountedDiskLocations.first(where: { $0.kind == .startupVolume })
        if let fallback {
            if selectedID != fallback.id { selectedID = fallback.id }
        } else if currentModel != nil {
            selectedID = UUID()
        }
    }

    func select(_ id: UUID) {
        guard enabledFileLocations.contains(where: { $0.id == id }), selectedID != id else { return }
        selectedID = id
        saveSettings()
    }

    @discardableResult
    func startFolderMonitoring() -> Bool {
        guard !enabledFileLocations.isEmpty, !isTerminating else { return false }
        guard verifyDiskAccess().isGranted else { return false }
        fileMonitoringRequested = true
        pendingFolderStarts.formUnion(enabledFileLocations.map(\.id))
        startQueuedFolders()
        saveSettings()
        return true
    }

    func stopFolderMonitoring() {
        fileMonitoringRequested = false
        pauseFolders()
        saveSettings()
    }

    private func pauseFolders() {
        pendingFolderStarts.removeAll()
        for task in ruleRestarts.values { task.cancel() }
        ruleRestarts.removeAll()
        let stoppedAt = Date()
        for location in fileLocations {
            models[location.id]?.stopMonitoring(keepingResults: true, at: stoppedAt)
        }
    }

    private func startQueuedFolders() {
        guard fileMonitoringRequested, diskAccessStatus.isGranted, !isTerminating, !pendingFolderStarts.isEmpty else { return }
        var slots = MonitoringPhase.startupSlots(inUse: fileLocations.filter { models[$0.id]?.isStarting == true }.count)
        for location in enabledFileLocations where pendingFolderStarts.contains(location.id) {
            guard let model = models[location.id] else { continue }
            if model.isMonitoring {
                pendingFolderStarts.remove(location.id)
            } else if slots > 0, model.canStartMonitoring {
                pendingFolderStarts.remove(location.id)
                model.startMonitoring(restoringDirectory: true)
                slots -= 1
            }
        }
    }

    /// 重新探测并返回状态，供 UI 与启动检查共用。
    @discardableResult
    func verifyDiskAccess() -> DiskAccessStatus {
        let status = diskAccessProbe()
        hasCheckedAccess = true
        let wasGranted = diskAccessStatus.isGranted
        diskAccessStatus = status
        fullDiskAccessAcknowledged = status.isGranted
        if fileMonitoringRequested && !isTerminating {
            if !status.isGranted {
                pauseFolders()
                updatePresentation()
            } else if !wasGranted {
                pendingFolderStarts.formUnion(enabledFileLocations.map(\.id))
                startQueuedFolders()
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
        if fileMonitoringRequested { _ = verifyDiskAccess() }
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
        remoteSampler?.cancel()
        diskNotifications?.cancel()
        stopLiveDiagnostics()
        allocationProbes.stop()
        volumeDiagnostics.stop()
        for disk in diskHistory.values { disk.diagnostics.stop() }
        for task in ruleRestarts.values { task.cancel() }
        for model in models.values {
            model.prepareForTermination()
        }
    }

    func beginTermination() -> [@Sendable () async throws -> Void] {
        isTerminating = true
        if pendingLocationViewSave != nil { saveSettings() }
        remoteSampler?.cancel()
        diskNotifications?.cancel()
        stopLiveDiagnostics()
        allocationProbes.stop()
        volumeDiagnostics.stop()
        for task in ruleRestarts.values { task.cancel() }
        let volumes = [volumeDiagnostics] + diskHistory.values.map(\.diagnostics)
        for sampler in diskHistory.values { sampler.diagnostics.stop() }
        return models.values.map { $0.terminationWork() } + [{ for sampler in volumes { try sampler.commitHistory() } }]
    }

    @discardableResult
    func addLocation(path: String, name: String? = nil, selectAfterAdding: Bool = true) throws -> UUID {
        let path = PathRules.normalize(path)
        guard path != "/" else { throw MonitorLocationError.filesystemRoot }
        var rootInfo = stat()
        var pathInfo = stat()
        guard path.hasPrefix("/"), stat("/", &rootInfo) == 0, path.withCString({ stat($0, &pathInfo) }) == 0,
              pathInfo.st_mode & S_IFMT == S_IFDIR else {
            throw MonitorLocationError.invalidDirectory
        }
        guard pathInfo.st_dev == rootInfo.st_dev, !PathRules.contains(path, under: "/Volumes") else {
            throw MonitorLocationError.externalVolume
        }
        let trimmedName = name?.trimmingCharacters(in: .whitespacesAndNewlines)
        let customName = trimmedName.flatMap { $0.isEmpty ? nil : $0 }
        let id: UUID
        if let index = locations.firstIndex(where: { !$0.isDisk && $0.path == path }) {
            var location = locations[index]
            location.isEnabled = true
            if name != nil { location.name = customName }
            if location != locations[index] { locations[index] = location }
            id = location.id
        } else {
            let location = MonitorLocation(
                id: UUID(), path: path, kind: .customDirectory, isEnabled: true, excludedPaths: [], name: customName
            )
            locations.append(location)
            installModel(for: location)
            id = location.id
        }
        if selectAfterAdding {
            if selectedID != id { selectedID = id }
        } else {
            selectAvailableFallback()
        }
        if fileMonitoringRequested {
            pendingFolderStarts.insert(id)
            startQueuedFolders()
        }
        saveSettings()
        return id
    }

    func removeLocation(_ id: UUID) throws {
        guard fileLocations.contains(where: { $0.id == id }), let model = models[id] else { return }
        ruleRestarts.removeValue(forKey: id)?.cancel()
        pendingFolderStarts.remove(id)
        model.stopMonitoring()
        activeIDs.remove(id)
        locations.removeAll { $0.id == id }
        models.removeValue(forKey: id)
        diagnosticRecorders.removeValue(forKey: id)
        subscriptions.removeValue(forKey: id)
        locationViews.removeValue(forKey: id.uuidString)
        scheduleModelUpdate()
        selectAvailableFallback()
        if enabledFileLocations.isEmpty { fileMonitoringRequested = false }
        var statusPreferences = statusItemPreferences
        if statusPreferences.diskID == id { statusPreferences.diskID = nil }
        if statusPreferences.locationID == id { statusPreferences.locationID = nil }
        if statusPreferences != statusItemPreferences { statusItemPreferences = statusPreferences }
        pendingRemovalIDs.insert(id)
        if saveSettings() { finishRemoval(id: id, waitingFor: model) }
    }

    private func finishRemoval(id: UUID, waitingFor model: IndexViewModel?) {
        Task { @MainActor [weak self] in
            while model?.isStopping == true {
                guard self?.isTerminating == false else { return }
                try? await Task.sleep(for: .milliseconds(20))
            }
            guard let self, !isTerminating, pendingRemovalIDs.contains(id), models[id] == nil else { return }
            if DailyConnection.connected {
                do { _ = try await DailyConnection.send(.init(op: .synchronize)) }
                catch {
                    currentModel?.reportConfigurationError("索引清理失败，将在下次启动时重试")
                    return
                }
                guard !isTerminating, pendingRemovalIDs.contains(id), models[id] == nil else { return }
            }
            let snapshot = snapshotURL(for: id)
            let history = ChangeHistoryStore.activityURL(for: snapshot)
            let files = [snapshot, SnapshotStore.deltaURL(for: snapshot), history,
                         ChangeHistoryStore.recentURL(for: history), ChangeHistoryStore.legacyURL(for: snapshot),
                         snapshot.deletingPathExtension().appendingPathExtension("calibration.json")]
            do {
                try await Task.detached(priority: .utility) {
                    for file in files {
                        // Only remove named index files, never a directory or a monitored path.
                        if unlink(file.path) != 0, errno != ENOENT { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
                    }
                    ChangeHistoryStore.delete(at: history)
                }.value
                pendingRemovalIDs.remove(id)
                saveSettings()
            } catch {
                currentModel?.reportConfigurationError("索引清理失败，将在下次启动时重试")
            }
        }
    }

    func setLocationEnabled(_ enabled: Bool, id: UUID) {
        guard let index = locations.firstIndex(where: { $0.id == id && !$0.isDisk }),
              locations[index].isEnabled != enabled else { return }
        locations[index].isEnabled = enabled
        selectAvailableFallback()
        if enabled && fileMonitoringRequested {
            pendingFolderStarts.insert(id)
            startQueuedFolders()
        } else if !enabled {
            ruleRestarts.removeValue(forKey: id)?.cancel()
            pendingFolderStarts.remove(id)
            models[id]?.stopMonitoring(keepingResults: true)
            if enabledFileLocations.isEmpty { fileMonitoringRequested = false }
        }
        saveSettings()
    }

    func setFullDiskAccessAcknowledged(_ enabled: Bool) {
        fullDiskAccessAcknowledged = enabled
        if !enabled { stopFolderMonitoring() }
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
        model.stopMonitoring(keepingResults: true)
        ruleRestarts[id] = Task {
            while model.isStopping && !Task.isCancelled {
                try? await Task.sleep(for: .milliseconds(20))
            }
            guard !Task.isCancelled else { return }
            ruleRestarts.removeValue(forKey: id)
            guard fileMonitoringRequested, enabledFileLocations.contains(where: { $0.id == id }),
                  verifyDiskAccess().isGranted else { return }
            pendingFolderStarts.insert(id)
            startQueuedFolders()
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
            currentModel?.reportConfigurationError("登录启动设置失败：\(error.localizedDescription)")
        }
        launchAtLogin = SMAppService.mainApp.status == .enabled
    }

    func snapshotURL(for id: UUID) -> URL {
        dataDirectory.appendingPathComponent("locations", isDirectory: true)
            .appendingPathComponent("\(id.uuidString).shidx")
    }

    private func exclusions(for location: MonitorLocation) -> Set<String> {
        Self.exclusions(for: location, settings: settingsURL)
    }

    static func exclusions(for location: MonitorLocation, settings settingsURL: URL) -> Set<String> {
        let dataDirectory = settingsURL.deletingLastPathComponent()
        var paths = Set(location.excludedPaths)
        let root = PathRules.normalize(location.path)
        let support = PathRules.normalize(dataDirectory.path)
        if support != root, PathRules.contains(support, under: root) {
            paths.insert(support)
        } else {
            paths.insert(settingsURL.path)
            let snapshots = PathRules.normalize(dataDirectory.appendingPathComponent("locations").path)
            if snapshots != root, PathRules.contains(snapshots, under: root) { paths.insert(snapshots) }
        }
        return paths
    }

    private func installModel(for location: MonitorLocation) {
        let prefix = DailyConnection.connected ? "ui-monitor-" : "monitor-"
        let recorder = DiagnosticsRecorder(
            rotatingAt: diagnosticsDirectory.appendingPathComponent(prefix + "\(location.id.uuidString).jsonl"),
            limitBytes: 8 * 1024 * 1024,
            enabled: diagnosticsEnabled, minimumHistory: 3600, preserveIncidents: true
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
        if DailyConnection.connected && !location.isDisk { model.backgroundID = location.id }
        model.rootPath = location.path
        if !location.isDisk { model.capacityHistory = volumeHistory }
        if location.kind == .disk {
            let directory = dataDirectory.appendingPathComponent("DiskHistory/\(location.id.uuidString)")
            let diagnostics = VolumeDiagnostics(url: diagnosticsDirectory.appendingPathComponent("disk-\(location.id.uuidString).jsonl"),
                                                historyDirectory: directory, mountPath: location.path, volumeUUID: location.volumeUUID)
            diskHistory[location.id] = (diagnostics, VolumeHistoryModel(diagnostics: diagnostics, remoteID: location.id))
        }
        models[location.id] = model
        model.setWindowVisible(windowSection == .monitoring && location.id == selectedID)
        let key = location.id.uuidString
        subscriptions[location.id] = [
            model.catalogUpdates.sink { [weak self] _ in self?.scheduleModelUpdate() },
            model.preferenceUpdates.sink { [weak self] preferences in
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

    private func startVolumeHistory(for id: UUID) {
        guard !DailyConnection.connected, let history = diskHistory[id] else { return }
        history.diagnostics.start(retentionDays: historyRetentionDays, diagnosticsEnabled: false) {
            [weak self, weak model = history.model] reports, historyStart, _ in
            Task { @MainActor in
                guard self?.activeCapacityIDs.contains(id) == true else { return }
                model?.update(reports, historyStart: historyStart)
                self?.statusItemUpdates.send(())
            }
        }
    }

    func clearDiagnostics() async throws {
        let remote = DailyConnection.connected
        if remote { _ = try await DailyConnection.send(.init(op: .clearDiagnostics)) }
        let recorders = Array(diagnosticRecorders.values)
        let volumes = volumeDiagnostics
        let directory = diagnosticsDirectory
        let locations = snapshotURL(for: selectedID).deletingLastPathComponent()
        try await Task.detached(priority: .utility) {
            try DiagnosticsRecorder.clearInactive(in: directory, prefix: "ui-monitor-", except: recorders)
            try DiagnosticsRecorder.clearInactive(in: locations, prefix: "diagnostics-", except: [])
            if !remote {
                try DiagnosticsRecorder.clearInactive(in: directory, prefix: "monitor-", except: recorders)
                try volumes.clear()
            }
            for recorder in recorders { try recorder.clear() }
        }.value
    }

    private func scheduleModelUpdate() {
        guard !modelUpdateScheduled else { return }
        modelUpdateScheduled = true
        // Coalesce lifecycle and menu changes from the same poll.
        Task { @MainActor in
            modelUpdateScheduled = false
            startQueuedFolders()
            syncActivity()
            statusItemUpdates.send(())
            // Views observe the properties they read directly. Only the global
            // stop button depends on other models. Settings covers all locations.
            let stopping = stoppingFiles
            let stoppingChanged = stopping != lastStoppingFiles
            lastStoppingFiles = stopping
            if windowSection == .settings || (windowSection == .monitoring && stoppingChanged) {
                objectWillChange.send()
            }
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

    @discardableResult
    private func saveSettings() -> Bool {
        guard !settingsReadFailed else { return false }
        pendingLocationViewSave?.cancel()
        pendingLocationViewSave = nil
        let stored = StoredMonitoringSettings(
            locations: locations.filter { !automaticDiskIDs.contains($0.id) },
            selectedID: selectedID,
            activeIDs: activeIDs,
            fileMonitoringRequested: fileMonitoringRequested,
            restrictedMonitoring: restrictedMonitoring ? true : nil,
            archivedFolderGroups: archivedFolderGroups.isEmpty ? nil : archivedFolderGroups,
            pendingRemovalIDs: pendingRemovalIDs.isEmpty ? nil : pendingRemovalIDs,
            showWindowAtLaunch: showWindowAtLaunch,
            calibrationMinutes: calibrationMinutes,
            historyRetentionDays: historyRetentionDays,
            lowIOCalibration: lowIOCalibration,
            fullDiskAccessAcknowledged: fullDiskAccessAcknowledged,
            spaceMapStyle: spaceMapStyle.rawValue,
            dashboardArrangement: dashboardArrangement,
            appearance: appearance == .system ? nil : appearance.rawValue,
            appIcon: appIcon == .ember ? nil : appIcon.rawValue,
            interfaceLanguage: interfaceLanguage.rawValue,
            fileEventLatencyMS: fileEventLatency.rawValue,
            diagnosticsEnabled: diagnosticsEnabled,
            liveDiagnosticsEnabled: liveDiagnosticsEnabled,
            allocationProbes: allocationProbeSettings,
            spaceMapMinimumMB: spaceMapMinimumMB,
            rapidChangeMinimumMB: rapidChangeThreshold.rawValue,
            searchHistory: searchHistory.isEmpty ? nil : searchHistory,
            dashboardView: dashboardView == DashboardViewPreferences() ? nil : dashboardView,
            locationViews: locationViews.isEmpty ? nil : locationViews,
            interfaceScale: interfaceScale,
            statusItem: statusItemPreferences
        )
        do {
            try FileManager.default.createDirectory(at: dataDirectory, withIntermediateDirectories: true)
            try JSONEncoder().encode(stored).write(to: settingsURL, options: .atomic)
            return true
        } catch {
            currentModel?.reportConfigurationError("设置保存失败：\(error.localizedDescription)")
            return false
        }
    }

    static func loadSettings(from url: URL) throws -> StoredMonitoringSettings? {
        let data: Data
        do { data = try Data(contentsOf: url) }
        catch CocoaError.fileReadNoSuchFile { return nil }
        return try JSONDecoder().decode(StoredMonitoringSettings.self, from: data)
    }
}

private extension Sequence where Element == Double {
    func sum() -> Double {
        reduce(0, +)
    }
}
