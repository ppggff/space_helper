import AppKit
import Combine
import CryptoKit
import Darwin
import Foundation
import os
import ServiceManagement
import SpaceHelperCore
import SpaceHelperEngine
import SpaceHelperProtocol

enum CatalogSection { case monitoring, settings }

struct MonitorLocation: Codable, Identifiable, Equatable {
    enum Kind: String, Codable {
        /// The stored name of a disk at "/". It is treated like the others.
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
    /// Names the files of the stored index and history. Settings from before
    /// datasets existed have none, and use the ID of the location.
    var datasetID: UUID? = nil
    /// The folder that the stored index covers, relative to the disk, if it is not this one but one above it.
    /// `excludedPaths` are then those of the whole index.
    var dataRoot: String? = nil
    /// The folder relative to its disk, for a disk that is not the startup disk.
    var volumeRoot: String? = nil
    /// Legacy opt-out. Missing or true never grants file access.
    /// False also suppresses browsing independently monitored disks.
    var includesDisks: Bool? = nil
    /// Volume UUIDs.
    var excludedDisks: [String]? = nil
    /// Per-location file monitoring grants, keyed by volume UUID.
    var monitoredDisks: [String]? = nil

    var storageID: UUID { datasetID ?? id }
    var rootOnVolume: String { volumeRoot ?? path }
    /// Where the disk was mounted when the path was recorded.
    var mountPath: String {
        guard let volumeRoot else { return "/" }
        return volumeRoot == "/" ? path : String(path.dropLast(volumeRoot.count))
    }

    func exclusions(settings settingsURL: URL) -> Set<String> {
        let dataDirectory = settingsURL.deletingLastPathComponent()
        var paths = Set(excludedPaths)
        let root = PathRules.normalize(dataPath)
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

    var isDisk: Bool { kind != .customDirectory }
    func isWholeDisk(_ uuid: String) -> Bool { !isDisk && volumeUUID == uuid && volumeRoot == "/" }

    static func stableID(for key: String) -> UUID {
        let hash = Array(SHA256.hash(data: Data(key.utf8)))
        return UUID(uuid: (hash[0], hash[1], hash[2], hash[3], hash[4], hash[5], hash[6], hash[7],
                           hash[8], hash[9], hash[10], hash[11], hash[12], hash[13], hash[14], hash[15]))
    }

    func displayName(in language: InterfaceLanguage) -> String {
        if let name { return name }
        return path == "/" ? language.text("根目录") : PathRules.name(of: path)
    }
}

struct MountedDisk: Equatable {
    let path: String
    let name: String?
    let volumeUUID: String?
    var kind = DiskKind.regular

    /// Its UUID can change with a system update, so it is known by its path.
    static let startup = Self(path: "/", name: try? URL(fileURLWithPath: "/").resourceValues(forKeys: [.volumeNameKey]).volumeName, volumeUUID: nil)

    var attachment: PassiveMounts.Key?
    var space: PassiveMounts.Space?

    static func localVolumes() -> [Self] {
        [.startup] + (PassiveMounts.snapshot() ?? PassiveMounts.lastKnown)
    }

    func sameMount(as other: Self) -> Bool {
        path == other.path && volumeUUID == other.volumeUUID && attachment == other.attachment
    }

    func matches(_ location: MonitorLocation) -> Bool {
        location.isDisk && location.volumeUUID == volumeUUID && (volumeUUID != nil || location.path == path)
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
    /// Volume UUIDs of disks of an unknown kind that the user allowed.
    var allowedDisks: Set<String>?
    /// By volume UUID, for disks that are included and not a location themselves.
    var diskRules: [String: [String]]?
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
    case networkVolume
    case diskImage
    case hiddenVolume
    case unidentifiedVolume
    case duplicateVolume
    case removalChanged
    case diskExclusionChanged
    case locationSaveFailed

    var errorDescription: String? {
        InterfaceLanguage.simplifiedChinese.text(message)
    }

    var message: String.LocalizationValue {
        switch self {
        case .invalidDirectory: "请选择存在的目录"
        case .networkVolume: "不支持网络卷"
        case .diskImage: "不支持磁盘映像"
        case .hiddenVolume: "不支持系统隐藏的卷"
        case .unidentifiedVolume: "这块磁盘没有卷标识，重新连接后无法确认是同一块，因此不支持"
        case .duplicateVolume: "另一块已连接的磁盘有相同的卷标识。请先断开其中一块"
        case .removalChanged: "监控范围已变化，请重新确认要移除的位置。"
        case .locationSaveFailed: "无法保存监控设置。监控范围未更改，请检查可用空间和写入权限后重试。"
        case .diskExclusionChanged: "监控范围已变化，请重新确认要排除的磁盘。"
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

    /// Whole disks that are monitored because they are below a location. They
    /// are computed again at each start and not part of the settings.
    @Published private(set) var includedLocations: [MonitorLocation] = []
    @Published private(set) var allowedDisks: Set<String> = []
    private var mounted: [MountedDisk] = []
    private var lastDiskNames: [String: String] = [:]
    /// Models of disks that are no longer included and still close their index.
    private var closingModels: [UUID: IndexViewModel] = [:]
    enum ScopeConfirmation { case waiting, failed }
    @Published private(set) var scopeConfirmation: ScopeConfirmation?
    @Published private(set) var scopeSaveFailed = false
    private var confirmingScope: Task<Void, Never>?
    private lazy var connections = DiskConnectionLog(base: dataDirectory)

    private(set) var settingsReadFailed = false
    private let settingsURL: URL
    private let dataDirectory: URL
    private let volumeDiagnostics: VolumeDiagnostics
    let volumeHistory: VolumeHistoryModel
    private let datasets: DatasetRegistryFile
    private var diskHistory: [UUID: (diagnostics: VolumeDiagnostics, model: VolumeHistoryModel)] = [:]
    let allocationProbes = AllocationProbes()
    private var diagnosticRecorders: [UUID: DiagnosticsRecorder] = [:]
    var diagnosticsDirectory: URL { dataDirectory.appendingPathComponent("Diagnostics", isDirectory: true) }
    /// 完全磁盘访问探测。生产使用真实探测，自检注入固定结果，避免测试依赖宿主 TCC 状态。
    private var hasCheckedAccess = false
    private let diskAccessProbe: @Sendable () -> DiskAccessStatus
    private let recheckDelay: Duration
    private var accessCheck: Task<DiskAccessStatus, Never>?
    var accessWarning: String.LocalizationValue? { hasCheckedAccess ? diskAccessStatus.failureMessage : nil }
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
               !fileMonitoringRequested || (hasCheckedAccess && !diskAccessStatus.isGranted) || model.errorText != nil
                || model.availability != .connected {
                model.loadSavedResults()
            }
        }
    }

    private var subscriptions: [UUID: [AnyCancellable]] = [:]
    private var activeIDs: Set<UUID> = []
    private var pendingFolderStarts: Set<UUID> = []
    private var availabilityChecks: Task<Void, Never>?
    private let presence = FolderPresence()
    private var startedChecks = 0
    private var appliedCheck = 0
    private let allowsDiskImages: Bool
    private var archivedFolderGroups: [MonitorLocation] = []
    private var pendingRemovalIDs = Set<UUID>()
    private var diskRules: [String: [String]] = [:]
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
    var monitoredLocations: [MonitorLocation] { fileLocations + includedLocations }
    private var enabledMonitoredLocations: [MonitorLocation] { monitoredLocations.filter(\.isEnabled) }
    var stoppingFiles: Bool { monitoredLocations.contains { models[$0.id]?.isStopping == true } }
    var mountedDiskLocations: [MonitorLocation] {
        locations.filter { activeCapacityIDs.contains($0.id) }
    }

    func model(for id: UUID) -> IndexViewModel? {
        models[id]
    }

    var selectedVolumeHistory: VolumeHistoryModel { capacityHistory(for: selectedLocation) }

    /// The history of the disk that holds the location. It stays available
    /// while that disk is away.
    private func capacityHistory(for location: MonitorLocation) -> VolumeHistoryModel {
        if location.isDisk, let known = diskHistory[location.id] { return known.model }
        return capacityHistory(of: location.volumeUUID.map { MountedDisk(path: location.mountPath, name: nil, volumeUUID: $0) } ?? .startup)
    }

    private func capacityHistory(of disk: MountedDisk) -> VolumeHistoryModel {
        let id = locations.first(where: disk.matches)?.id ?? disk.location.id
        if diskHistory[id] == nil { diskHistory[id] = makeDiskHistory(id: id, disk: disk) }
        return diskHistory[id]!.model
    }

    private func makeDiskHistory(id: UUID, disk: MountedDisk) -> (diagnostics: VolumeDiagnostics, model: VolumeHistoryModel) {
        let diagnostics = VolumeDiagnostics(url: diagnosticsDirectory.appendingPathComponent("disk-\(id.uuidString).jsonl"),
            historyDirectory: dataDirectory.appendingPathComponent("DiskHistory/\(id.uuidString)"),
            mountPath: disk.path, volumeUUID: disk.volumeUUID)
        return (diagnostics, VolumeHistoryModel(diagnostics: diagnostics, remoteID: id))
    }

    var selectedLocation: MonitorLocation {
        locations.first { $0.id == selectedID } ?? locations[0]
    }

    var calibrationDays: Int {
        get { max(1, min(7, Int((calibrationMinutes / 1_440).rounded()))) }
        set { calibrationMinutes = Double(max(1, min(7, newValue))) * 1_440 }
    }

    func refreshStatusItemCapacity() {
        if activeCapacityIDs.contains(selectedID) {
            currentModel?.updateVolumeCapacity()
        }
        let preference = statusItemPreferences
        if preference.isVisible && preference.usesDisk {
            let id = statusDiskID(for: preference)
            if (id != selectedID || locations.first(where: { $0.id == id })?.isDisk == false),
               activeCapacityIDs.contains(id) { models[id]?.updateVolumeCapacity() }
        }
    }

    private func statusDiskID(for preferences: StatusItemPreferences) -> UUID {
        if let id = preferences.diskID { return id }
        if activeCapacityIDs.contains(selectedID) { return selectedID }
        return mountedDiskLocations.first?.id ?? selectedID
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
            } else if let sample = capacityHistory(for: disk).reports[.hour]?.latest {
                readings.total = sample.capacity
                readings.free = sample.available
            }
        }
        if let folderID, let folder = locations.first(where: { $0.id == folderID && !$0.isDisk }) {
            let name = folder.displayName(in: interfaceLanguage)
            readings.folderName = name
            if let model = models[folderID] {
                if model.recordsCount > 0 {
                    readings.size = model.allocationMeasure.bytes(model.totals)
                    if model.isMonitoring, !model.isRestoringHistory, model.shortHistoryAvailable,
                       let start = model.rootRateWindowStart {
                        readings.rateWindowStart = start
                        readings.rate = model.changeRatePerSecond
                    }
                }
                if model.isMonitoring || model.recordsCount > 0 || model.availability != .connected {
                    readings.folderQuality = model.readingQuality(name: name, estimated: model.allocationMeasure == .estimated)
                }
            }
        }
        // Other volumes never affect the chosen rate or capacity.
        let folder = folderID.flatMap { id in locations.first { $0.id == id } }
        readings.otherAlerts = monitoringAlerts(excluding: Set([folder?.storageID].compactMap { $0 }))
        return readings
    }

    func monitoringAlerts(excluding represented: Set<UUID>) -> [ReadingQuality.Notice] {
        var seen = represented
        var alerts: [ReadingQuality.Notice] = []
        for location in enabledMonitoredLocations where location.ownsData && seen.insert(location.storageID).inserted {
            guard let model = models[location.id],
                  model.isMonitoring || model.availability != .connected || model.pendingVerificationSince != nil else { continue }
            let quality = model.readingQuality(name: location.displayName(in: interfaceLanguage), estimated: false)
            alerts += quality.notices.filter { $0.issue.warning }
        }
        return alerts
    }

    func additionalMonitoringAlerts(for scope: DiskScope, historical: Bool) -> [ReadingQuality.Notice] {
        // A historical page describes a different point in time. Never merge
        // current permissions or pending checks into its coverage.
        if historical || selectedLocation.isDisk { return monitoringAlerts(excluding: []) }
        var seen = Set<UUID>()
        if scope.holder == nil { seen.insert(selectedLocation.storageID) }
        let owners = [scope.holder].compactMap { $0 } + scope.counted.compactMap(\.model)
        for location in enabledMonitoredLocations {
            if let model = models[location.id], owners.contains(where: { $0 === model }) {
                seen.insert(location.storageID)
            }
        }
        return monitoringAlerts(excluding: seen)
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
        diskAccessProbe: @escaping @Sendable () -> DiskAccessStatus = { DiskAccessSettings.probe() },
        recheckDelay: Duration = .seconds(1),
        mountedDisks: @escaping () -> [MountedDisk] = MountedDisk.localVolumes,
        allowsDiskImages: Bool = false
    ) {
        self.settingsURL = settingsURL ?? Self.defaultSettingsURL
        self.diskAccessProbe = diskAccessProbe
        self.recheckDelay = recheckDelay
        self.mountedDisks = mountedDisks
        self.allowsDiskImages = allowsDiskImages
        dataDirectory = self.settingsURL.deletingLastPathComponent()
        datasets = DatasetRegistryFile(settings: self.settingsURL)
        let volumes = VolumeDiagnostics(
            url: dataDirectory.appendingPathComponent("Diagnostics/volume-capacity.jsonl"),
            historyDirectory: dataDirectory.appendingPathComponent("VolumeHistory", isDirectory: true)
        )
        volumeDiagnostics = volumes
        volumeHistory = VolumeHistoryModel(diagnostics: volumes)
        diskHistory[MountedDisk.startup.location.id] = (volumes, volumeHistory)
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
            allowedDisks = stored.allowedDisks ?? []
            diskRules = stored.diskRules ?? [:]
            pendingRemovalIDs = stored.pendingRemovalIDs ?? []
            var replacements: [UUID: UUID] = [:]
            archivedFolderGroups = (stored.archivedFolderGroups ?? []) + stored.locations.filter {
                !$0.isDisk && $0.groupedPaths?.isEmpty == false
            }
            locations = datasets.resolving(stored.locations.flatMap { location -> [MonitorLocation] in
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
            })
            selectedID = replacements[stored.selectedID] ?? stored.selectedID
            locations = DiskInclusion(mounted: [], datasets: datasets.registry.datasets, rules: diskRules).settled(locations, removing: pendingRemovalIDs)
            fileMonitoringRequested = stored.fileMonitoringRequested ?? false
            showWindowAtLaunch = stored.showWindowAtLaunch
            spaceMapStyle = stored.spaceMapStyle.flatMap(SpaceMapStyle.init(rawValue:)) ?? .bars
            spaceMapMinimumMB = min(max(0, stored.spaceMapMinimumMB ?? 0), 1_000_000_000)
            rapidChangeThreshold = stored.rapidChangeMinimumMB.flatMap(RapidChangeThreshold.init(rawValue:)) ?? .mb500
            dashboardArrangement = stored.dashboardArrangement ?? DashboardArrangement()
            dashboardView = stored.dashboardView ?? DashboardViewPreferences()
            locationViews = stored.locationViews ?? [:]
            for location in locations {
                guard let old = stored.locations.first(where: { $0.id == location.id }), old.volumeRoot != nil else { continue }
                locationViews[location.id.uuidString]?.follow(PathMove(from: old.mountPath, to: location.mountPath))
            }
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
        pendingRemovalIDs.subtract((locations + archivedFolderGroups).map(\.storageID))
        let knownData = Set((locations + archivedFolderGroups).map(\.storageID))
            .union(datasets.registry.datasets.map(\.id)).union(pendingRemovalIDs)
        let directory = dataDirectory.appendingPathComponent("locations", isDirectory: true)
        Task.detached(priority: .background) {
            MonitoringFiles.reapStaging(in: directory, datasets: knownData, before: Date() - 86_400)
        }
        for id in pendingRemovalIDs { finishRemoval(id: id, waitingFor: nil) }
        let notifications = NSWorkspace.shared.notificationCenter
        diskNotifications = Publishers.Merge4(notifications.publisher(for: NSWorkspace.didWakeNotification),
                                               notifications.publisher(for: NSWorkspace.didMountNotification),
                                               notifications.publisher(for: NSWorkspace.didUnmountNotification),
                                               notifications.publisher(for: NSWorkspace.didRenameVolumeNotification))
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in self?.refreshMountedDisks() }
        watchAvailability()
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
            if fileMonitoringRequested, hasCheckedAccess, result.granted != diskAccessStatus.isGranted {
                await verifyDiskAccess()
                guard !isTerminating, !Task.isCancelled else { return 5 }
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
            if result.primaryCapacity == nil { return 1 }
            if models.values.contains(where: { $0.windowVisible }) { return 5 }
            return MaintenancePower.current.conserve ? 30 : 15
        } catch {
            guard !Task.isCancelled, !isTerminating else { return 5 }
            servicePID = nil
            connectionProblem = error.localizedDescription
            return 2
        }
    }

    func refreshMountedDisks() {
        guard !isTerminating else { return }
        let previous = self.mounted
        self.mounted = mountedDisks()
        if !DailyConnection.connected {
            for location in monitoredLocations where location.ownsData && location.volumeUUID != nil {
                guard let prior = previous.first(where: { $0.path == location.mountPath && $0.volumeUUID == location.volumeUUID }),
                      let current = self.mounted.first(where: { $0.path == prior.path && $0.volumeUUID == prior.volumeUUID }),
                      !current.sameMount(as: prior), let model = models[location.id] else { continue }
                restartMonitoringIfActive(model, id: location.id)
            }
        }
        for disk in self.mounted {
            if let uuid = disk.volumeUUID, let name = disk.name { lastDiskNames[uuid] = name }
        }
        // Read the last recorded name once when launching with a disk disconnected.
        for dataset in datasets.registry.datasets {
            guard let uuid = dataset.volumeUUID, lastDiskNames[uuid] == nil else { continue }
            let disk = MountedDisk(path: dataset.mountPath, name: nil, volumeUUID: uuid)
            let id = locations.first(where: disk.matches)?.id ?? disk.location.id
            lastDiskNames[uuid] = connections.entries(for: id).last?.name ?? PathRules.name(of: disk.path)
        }
        var mounted: Set<UUID> = []
        for disk in self.mounted {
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
                else {
                    // Kept for folders on this disk, and possibly from another path.
                    diskHistory.removeValue(forKey: location.id)?.diagnostics.stop()
                    locations.append(location)
                }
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
                if automaticDiskIDs.remove(id) != nil, let gone = locations.first(where: { $0.id == id }) {
                    locations.removeAll { $0.id == id }
                    models.removeValue(forKey: id)
                    subscriptions.removeValue(forKey: id)
                    diagnosticRecorders.removeValue(forKey: id)
                    // Folders on the disk keep showing its last capacity.
                    if gone.volumeUUID == nil || !monitoredLocations.contains(where: { $0.volumeUUID == gone.volumeUUID }) {
                        diskHistory.removeValue(forKey: id)
                    }
                }
            }
            for id in added {
                models[id]?.updateVolumeCapacity()
                startVolumeHistory(for: id)
            }
            statusItemUpdates.send(())
        }
        if !DailyConnection.connected {
            let external = mounted.compactMap { id in
                self.mounted.first { disk in disk.path != "/" && locations.contains { $0.id == id && disk.matches($0) } }.map { (id, $0) }
            }
            connections.update(Dictionary(external) { first, _ in first })
        }
        refreshIncludedDisks()
        for location in monitoredLocations { models[location.id]?.capacityHistory = capacityHistory(for: location) }
        Task { await checkAvailability() }
        selectAvailableFallback()
    }

    private var inclusion: DiskInclusion {
        DiskInclusion(mounted: mounted, datasets: datasets.registry.datasets.filter { !pendingRemovalIDs.contains($0.id) },
                      lastNames: lastDiskNames, rules: diskRules)
    }

    func includedDisks(of location: MonitorLocation, below folder: String? = nil) -> [IncludedDisk] {
        inclusion.disks(of: location, below: folder, sharing: fileLocations)
    }

    /// A mount is a read source for the enclosing location's browser. It never
    /// becomes the selected location, even if it has its own entry in Settings.
    private func updateBrowseMounts() {
        for location in fileLocations {
            guard let model = models[location.id] else { continue }
            var mounts = [String: IndexViewModel]()
            for disk in includedDisks(of: location) where disk.isMounted && disk.exception == nil {
                guard let owner = wholeDiskLocation(volumeUUID: disk.volumeUUID),
                      let source = models[owner.id], source !== model, source.rootPath == disk.path,
                      source.availability == .connected else { continue }
                mounts[disk.path] = source
            }
            model.setBrowseMounts(mounts)
        }
    }

    /// The disk that holds the folder, then the ones below it.
    func disks(of location: MonitorLocation, at folder: String) -> (own: DiskReading, others: [DiskReading]) {
        let own = inclusion.ownDisk(of: location, at: folder)
        return (DiskReading(name: own.name ?? PathRules.name(of: own.path), path: own.path, volumeUUID: own.volumeUUID ?? "",
                            history: capacityHistory(of: own), included: nil,
                            model: own.volumeUUID == location.volumeUUID ? models[location.id] : nil,
                            ownDiskAway: !mounted.contains { $0.volumeUUID == own.volumeUUID && $0.path == own.path }),
                includedDisks(of: location, below: folder).map { disk in
            DiskReading(name: disk.name, path: disk.path, volumeUUID: disk.volumeUUID,
                        history: capacityHistory(of: MountedDisk(path: disk.path, name: disk.name, volumeUUID: disk.volumeUUID)), included: disk,
                        model: disk.exception == nil ? wholeDiskLocation(volumeUUID: disk.volumeUUID).flatMap { models[$0.id] } : nil)
        })
    }

    /// A historical breadcrumb can cross a mount point while the live folder stays put.
    func pageDisks(for model: IndexViewModel, at folder: String) -> PageDisks {
        let location = selectedLocation
        let disks = disks(of: location, at: folder)
        let root = folder == model.rootPath ? disks : self.disks(of: location, at: model.rootPath)
        let owners = root.others.filter {
            $0.included?.exception == nil && PathRules.contains(folder, under: $0.path)
        }
        let scope = counting(disks.others, model: model, owners: owners)
        let page = PageDisks(own: disks.own, others: disks.others, counting: scope, locationDisk: root.own, owners: owners)
        return owners.isEmpty ? page : page.showingOwner(disks.own.id)
    }

    /// What the page counts, at the open folder or for a search in the whole location.
    func counting(_ others: [DiskReading], model: IndexViewModel, owners: [DiskReading] = []) -> DiskScope {
        let base = dataDirectory
        // The history folder is named after the capacity location, including legacy IDs.
        let folders = Dictionary((others + owners).map { disk in
            let mount = MountedDisk(path: disk.path, name: disk.name, volumeUUID: disk.volumeUUID)
            let id = locations.first(where: mount.matches)?.id ?? mount.location.id
            return (disk.volumeUUID, base.appendingPathComponent("DiskHistory/\(id.uuidString)"))
        }, uniquingKeysWith: { first, _ in first })
        return DiskScope(model: model, others: others) { volume in
            guard let directory = folders[volume] else { return [] }
            return await Task.detached(priority: .userInitiated) { DiskConnectionLog.read(in: directory) }.value
        }
    }

    /// Hidden models calculate a change only for the listed disks.
    func summarize(_ disks: [DiskReading], as summary: ChangeSummary) {
        for model in models.values { model.summarize(disks.contains { $0.model === model } ? summary : nil) }
    }

    /// The location that monitors the whole disk, added by the user or included.
    func wholeDiskLocation(volumeUUID: String) -> MonitorLocation? {
        monitoredLocations.first { $0.isEnabled && $0.volumeUUID == volumeUUID && $0.volumeRoot == "/" }
    }

    private func refreshIncludedDisks() {
        guard !isTerminating else { return }
        if DailyConnection.connected { datasets.reload() }
        // Split legacy whole-volume readers before creating any implicit writer.
        if datasets.isReadable {
            let scoped = inclusion.limitingWholeDiskShares(locations, removing: pendingRemovalIDs)
            if scoped != locations { apply(scoped) }
        }
        let wanted = datasets.isReadable ? inclusion.locations(for: locations, removing: pendingRemovalIDs) : []
        for old in includedLocations where !wanted.contains(where: { $0.id == old.id && $0.storageID == old.storageID }) {
            includedLocations.removeAll { $0.id == old.id }
            closeIncluded(old)
        }
        for location in wanted {
            guard let index = includedLocations.firstIndex(where: { $0.id == location.id }) else {
                includedLocations.append(location)
                let connected = mounted.contains { $0.volumeUUID == location.volumeUUID && $0.path == location.path }
                installModel(for: location, availability: location.volumeRoot != "/" ? nil : connected ? .connected : .disconnected)
                if fileMonitoringRequested { pendingFolderStarts.insert(location.id) }
                continue
            }
            if includedLocations[index].name != location.name { includedLocations[index].name = location.name }
            // Another path is noticed by the availability check, which moves the stored results.
            guard includedLocations[index].path == location.path,
                  includedLocations[index].excludedPaths != location.excludedPaths else { continue }
            includedLocations[index].excludedPaths = location.excludedPaths
            guard let model = models[location.id] else { continue }
            model.updateExcludedPaths(exclusions(for: location))
            restartMonitoringIfActive(model, id: location.id)
        }
        updateBrowseMounts()
        if !DailyConnection.connected, !settingsReadFailed {
            try? updateRegistry()
        }
        // Recorded before another location or mount path can change them.
        var rules = diskRules
        for disk in wanted {
            guard let uuid = disk.volumeUUID, mounted.contains(where: { $0.volumeUUID == uuid && $0.path == disk.path }),
                  !locations.contains(where: { $0.isWholeDisk(uuid) }) else { continue }
            rules[uuid] = disk.excludedPaths.compactMap { pathOnDisk($0, mountedAt: disk.path) }
        }
        if rules != diskRules {
            diskRules = rules
            saveSettings()
        }
        startQueuedFolders()
    }

    private func updateRegistry() throws {
        try datasets.update(locations.filter { !automaticDiskIDs.contains($0.id) }
            + datasets.registered(includedLocations, monitoring: fileMonitoringRequested), removing: pendingRemovalIDs)
    }

    private func closeIncluded(_ location: MonitorLocation) {
        ruleRestarts.removeValue(forKey: location.id)?.cancel()
        pendingFolderStarts.remove(location.id)
        subscriptions.removeValue(forKey: location.id)
        diagnosticRecorders.removeValue(forKey: location.id)
        guard let model = models.removeValue(forKey: location.id) else { return }
        model.stopMonitoring(keepingResults: true)
        waitForClosing(model, dataset: location.storageID)
    }

    /// Another model opens the dataset after this one.
    private func waitForClosing(_ model: IndexViewModel, dataset: UUID) {
        guard model.isStopping else { return }
        closingModels[dataset] = model
        Task { [weak self] in
            await model.waitForPendingStop()
            guard let self, !self.isTerminating, self.closingModels[dataset] === model else { return }
            self.closingModels[dataset] = nil
            self.startQueuedFolders()
        }
    }

    /// The stored index and history of a disk that nothing monitors right now.
    private func unusedDataset(of disk: IncludedDisk) -> UUID? {
        // Another location can include a disk that this one leaves out.
        guard !(disk.isMounted && includedLocations.contains { $0.volumeUUID == disk.volumeUUID }), !locations.contains(where: { $0.volumeUUID == disk.volumeUUID && $0.volumeRoot == "/" }),
              let dataset = inclusion.wholeDisk(volumeUUID: disk.volumeUUID, removing: pendingRemovalIDs)?.id,
              !locations.contains(where: { $0.storageID == dataset }) else { return nil }
        return dataset
    }

    func localSnapshot(of disk: IncludedDisk) -> URL? {
        inclusion.wholeDisk(volumeUUID: disk.volumeUUID, removing: pendingRemovalIDs).map { snapshotURL(for: $0.id) }
    }

    func canRemoveData(of disk: IncludedDisk) -> Bool { unusedDataset(of: disk) != nil }

    func removeData(of disk: IncludedDisk) {
        guard let dataset = unusedDataset(of: disk) else { return }
        let pending = pendingRemovalIDs.union([dataset])
        var rules = diskRules
        rules[disk.volumeUUID] = nil
        guard saveScope({ draft in
            draft.pendingRemovalIDs = pending
            draft.diskRules = rules.isEmpty ? nil : rules
        }) else { return }
        pendingRemovalIDs = pending
        diskRules = rules
        let model = includedLocations.first { $0.storageID == dataset }.flatMap { models[$0.id] }
        refreshIncludedDisks()
        finishRemoval(id: dataset, waitingFor: model ?? closingModels[dataset])
    }

    func diskExclusion(for location: MonitorLocation, options: LocationDiskOptions) -> DiskExclusion? {
        if DailyConnection.connected { datasets.reload() }
        return inclusion.exclusion(for: location, options: options, among: locations, removing: pendingRemovalIDs)
    }

    func validateDiskExclusion(_ change: DiskExclusion) throws {
        guard let current = fileLocations.first(where: { $0.id == change.location.id }),
              diskExclusion(for: current, options: change.options) == change else {
            throw MonitorLocationError.diskExclusionChanged
        }
    }

    func excludeDisks(_ change: DiskExclusion) throws {
        try validateDiskExclusion(change)
        try setDiskOptions(change.options, id: change.location.id)
    }

    private func setDiskOptions(_ options: LocationDiskOptions, id: UUID) throws {
        guard let index = locations.firstIndex(where: { $0.id == id && !$0.isDisk }) else {
            throw MonitorLocationError.diskExclusionChanged
        }
        var updated = locations[index]
        options.apply(to: &updated)
        var proposed = locations
        proposed[index] = updated
        try persistLocations(proposed, selected: selectedID, rules: diskRules)
        locations = proposed
        refreshIncludedDisks()
    }

    // Persisting a choice and draining the old service writer are separate
    // operations. A late response must never confirm a newer change.
    func confirmDiskSettingsIfNeeded() {
        guard DailyConnection.connected, !isTerminating else { return }
        confirmScope {
            _ = try await DailyConnection.send(.init(op: .synchronize))
        }
    }

    func confirmScope(using synchronize: @escaping @Sendable () async throws -> Void) {
        confirmingScope?.cancel()
        scopeConfirmation = .waiting
        confirmingScope = Task { [weak self] in
            do {
                try await synchronize()
                guard !Task.isCancelled else { return }
                self?.scopeConfirmation = nil
            } catch {
                guard !Task.isCancelled else { return }
                self?.scopeConfirmation = .failed
            }
        }
    }

    func setIncludesDisk(_ enabled: Bool, volumeUUID: String, id: UUID) throws {
        guard let location = fileLocations.first(where: { $0.id == id }),
              includedDisks(of: location).contains(where: { $0.volumeUUID == volumeUUID && $0.canBeSwitched })
        else { throw MonitorLocationError.diskExclusionChanged }
        var options = LocationDiskOptions(location)
        options.set(enabled, for: volumeUUID)
        try setDiskOptions(options, id: id)
    }

    /// Mounts are announced. A folder that is moved or a disk that comes back
    /// before its loss was noticed is not.
    private func watchAvailability() {
        availabilityChecks = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(3))
                guard !Task.isCancelled else { return }
                await self?.checkAvailability()
            }
        }
    }

    private func checkAvailability() async {
        let checked = monitoredLocations.filter { $0.path != "/" }
        if !DailyConnection.connected {
            for disk in mountedDiskLocations where disk.volumeUUID != nil {
                let matches = checked.filter { $0.volumeUUID == disk.volumeUUID && $0.mountPath == disk.path }
                let owner = matches.compactMap { models[$0.id]?.allocationProbeController }
                    .max(by: VolumeDiagnostics.olderActivity)
                diskHistory[disk.id]?.diagnostics.observeActivity(of: owner)
            }
        }
        guard !checked.isEmpty else { presence.retain([]); return }
        startedChecks += 1
        let check = startedChecks
        // A failing disk can block this for a long time.
        presence.retain(Set(checked.map(\.id)))
        let found = await Task.detached(priority: .utility) { [allowsDiskImages, presence, mounted] in
            Dictionary(uniqueKeysWithValues: checked.map {
                ($0.id, presence.state($0, mounted: mounted, allowsDiskImages: allowsDiskImages))
            })
        }.value
        // A later check can finish first.
        guard check > appliedCheck, check == startedChecks else { return }
        appliedCheck = check
        applyAvailability(found)
    }

    /// Closes the index of a location that went away, and opens it again after
    /// its return. The saved results stay readable in between.
    private func applyAvailability(_ found: [UUID: LocationState]) {
        guard !isTerminating else { return }
        var changed = false
        for location in monitoredLocations {
            guard let state = found[location.id], var model = models[location.id] else { continue }
            let availability = state.availability
            if let mountPath = state.mountPath {
                guard model.canStartMonitoring else {
                    if model.isMonitoring { model.stopMonitoring(keepingResults: true) }
                    continue
                }
                guard let current = follow(location.id, to: mountPath, availability: availability) else { continue }
                model = current
                changed = true
                if availability == .connected, fileMonitoringRequested, location.isEnabled { pendingFolderStarts.insert(location.id) }
            }
            if model.availability != availability {
                changed = true
                model.availability = availability
                if availability == .connected {
                    model.updateVolumeCapacity()
                    if fileMonitoringRequested && location.isEnabled { pendingFolderStarts.insert(location.id) }
                }
            }
            if availability == .connected, let time = model.retryTime, Date() >= time,
               model.canStartMonitoring, fileMonitoringRequested, location.isEnabled {
                changed = true
                pendingFolderStarts.insert(location.id)
            }
            if availability != .connected {
                if model.isMonitoring { model.stopMonitoring(keepingResults: true) }
            } else if !DailyConnection.connected, location.ownsData, ruleRestarts[location.id] == nil,
                      model.cachedMonitoringStatus?.status.needsReopening == true {
                restartMonitoringIfActive(model, id: location.id)
            }
        }
        guard changed else { return }
        updateBrowseMounts()
        startQueuedFolders()
        updatePresentation()
    }

    /// The disk of a stopped location is mounted at another path now.
    private func follow(_ id: UUID, to mountPath: String, availability: LocationAvailability) -> IndexViewModel? {
        if let index = includedLocations.firstIndex(where: { $0.id == id }) {
            includedLocations[index].follow(to: mountPath)
            installModel(for: includedLocations[index], availability: availability)
        } else {
            guard let index = locations.firstIndex(where: { $0.id == id }) else { return nil }
            let move = locations[index].follow(to: mountPath)
            locationViews[id.uuidString]?.follow(move)
            installModel(for: locations[index], availability: availability)
        }
        saveSettings()
        return models[id]
    }

    private func selection(in proposed: [MonitorLocation]) -> UUID {
        let folders = proposed.filter { !$0.isDisk && $0.isEnabled }
        if folders.contains(where: { $0.id == selectedID }) { return selectedID }
        return folders.first?.id ?? mountedDiskLocations.first?.id ?? (currentModel == nil ? selectedID : UUID())
    }

    private func selectAvailableFallback() {
        let next = selection(in: locations)
        if selectedID != next { selectedID = next }
    }

    func select(_ id: UUID) {
        guard enabledFileLocations.contains(where: { $0.id == id }), selectedID != id else { return }
        selectedID = id
        saveSettings()
    }

    @discardableResult
    func startFolderMonitoring() async -> Bool {
        guard !enabledFileLocations.isEmpty, !isTerminating else { return false }
        guard await verifyDiskAccess().isGranted, !enabledFileLocations.isEmpty, !isTerminating else { return false }
        guard saveScope({ $0.fileMonitoringRequested = true }) else { return false }
        fileMonitoringRequested = true
        pendingFolderStarts.formUnion(enabledMonitoredLocations.map(\.id))
        refreshIncludedDisks()
        return true
    }

    func stopFolderMonitoring() {
        guard saveScope({ $0.fileMonitoringRequested = false }) else { return }
        fileMonitoringRequested = false
        pauseFolders()
    }

    private func pauseFolders() {
        pendingFolderStarts.removeAll()
        for task in ruleRestarts.values { task.cancel() }
        ruleRestarts.removeAll()
        let stoppedAt = Date()
        for location in monitoredLocations {
            models[location.id]?.stopMonitoring(keepingResults: true, at: stoppedAt)
        }
    }

    private func startQueuedFolders() {
        guard fileMonitoringRequested, diskAccessStatus.isGranted, !isTerminating, !pendingFolderStarts.isEmpty else { return }
        var slots = MonitoringPhase.startupSlots(inUse: monitoredLocations.filter { $0.ownsData && models[$0.id]?.isStarting == true }.count)
        for location in enabledMonitoredLocations where pendingFolderStarts.contains(location.id) {
            guard let model = models[location.id] else { continue }
            if model.isMonitoring {
                pendingFolderStarts.remove(location.id)
            } else if !location.ownsData {
                // Waits for the owner of its data without reading anything itself.
                guard model.canStartMonitoring, model.availability == .connected else { continue }
                pendingFolderStarts.remove(location.id)
                model.startMonitoring(restoringDirectory: true)
            } else if slots > 0, model.canStartMonitoring, model.availability == .connected, !isClosing(dataset: location.storageID) {
                pendingFolderStarts.remove(location.id)
                model.startMonitoring(restoringDirectory: true)
                slots -= 1
            }
        }
    }

    /// The dataset passes from an included disk to a location, or back.
    private func isClosing(dataset id: UUID) -> Bool {
        closingModels[id] != nil || fileLocations.contains { $0.ownsData && $0.storageID == id && models[$0.id]?.isStopping == true }
    }

    func dataOwner(of location: MonitorLocation) -> MonitorLocation? {
        enabledMonitoredLocations.first { $0.ownsData && $0.storageID == location.storageID }
    }

    /// Takes the place of the service for a location that shows a part of the data of another one.
    private func answer(_ request: DailyRequest, for id: UUID) async throws -> DailyResponse {
        if request.op == .synchronize {
            // The service awaits the writer's close before replying. Give local
            // readers the same guarantee when several locations stop together.
            if let location = fileLocations.first(where: { $0.id == id }),
               let owner = dataOwner(of: location), owner.id != id {
                await models[owner.id]?.waitForPendingStop()
            }
            return DailyResponse()
        }
        guard let location = fileLocations.first(where: { $0.id == id }), let owner = dataOwner(of: location),
              let model = models[owner.id] else { throw ServiceFailure.busy }
        guard model.isMonitoring else {
            guard isClosing(dataset: owner.storageID) || pendingFolderStarts.contains(owner.id) || ruleRestarts[owner.id] != nil else {
                throw DailyFailure(message: model.errorMessage ?? "监控位置不可用")
            }
            var response = DailyResponse()
            response.warming = true
            return response
        }
        return try await model.answer(request, for: location.path)
    }

    /// 重新探测并返回状态，供 UI 与启动检查共用。同时发起的检查共用一次结果。
    @discardableResult
    func verifyDiskAccess() async -> DiskAccessStatus {
        if let accessCheck { return await accessCheck.value }
        let check = Task {
            defer { accessCheck = nil }
            return await checkDiskAccess()
        }
        accessCheck = check
        return await check.value
    }

    private func checkDiskAccess() async -> DiskAccessStatus {
        let wasGranted = diskAccessStatus.isGranted
        let result: DiskAccessStatus?
        if DailyConnection.connected {
            // The service reads the files, and repeats a failed check itself.
            let reply = try? await DailyConnection.send(.init(op: .synchronize))
            result = reply.map { $0.granted ? .granted : .denied } ?? (wasGranted ? .granted : .inconclusive)
        } else {
            // Before monitoring is requested a failure stops nothing, so the user gets the answer at once.
            result = await DiskAccessSettings.verify(
                granted: wasGranted, attempts: fileMonitoringRequested ? 3 : 1, delay: recheckDelay,
                cancelled: { isTerminating }, probe: { [diskAccessProbe] in DiskAccessReading(status: diskAccessProbe()) })
        }
        guard let status = result, !isTerminating else { return diskAccessStatus }
        hasCheckedAccess = true
        diskAccessStatus = status
        // The service does not monitor without this flag. It stops and resumes with its own access.
        if status.isGranted {
            fullDiskAccessAcknowledged = true
        } else if status == .denied && !DailyConnection.connected {
            fullDiskAccessAcknowledged = false
        }
        if fileMonitoringRequested {
            if !status.isGranted {
                pauseFolders()
                updatePresentation()
            } else if !wasGranted {
                pendingFolderStarts.formUnion(enabledMonitoredLocations.map(\.id))
                startQueuedFolders()
            }
        }
        saveSettings()
        return status
    }

    func restoreMonitoring() {
        if fileMonitoringRequested { Task { await verifyDiskAccess() } }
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
        confirmingScope?.cancel()
        availabilityChecks?.cancel()
        stopLiveDiagnostics()
        allocationProbes.stop()
        volumeDiagnostics.stop()
        for disk in diskHistory.values { disk.diagnostics.stop() }
        for task in ruleRestarts.values { task.cancel() }
        for model in modelsToClose {
            model.prepareForTermination()
        }
    }

    // An excluded or replaced location may still be saving its last checkpoint.
    private var modelsToClose: [IndexViewModel] {
        var seen = Set<ObjectIdentifier>()
        return (Array(models.values) + closingModels.values).filter { seen.insert(ObjectIdentifier($0)).inserted }
    }

    func beginTermination() -> [@Sendable () async throws -> Void] {
        isTerminating = true
        if pendingLocationViewSave != nil { saveSettings() }
        remoteSampler?.cancel()
        diskNotifications?.cancel()
        confirmingScope?.cancel()
        availabilityChecks?.cancel()
        stopLiveDiagnostics()
        allocationProbes.stop()
        volumeDiagnostics.stop()
        for task in ruleRestarts.values { task.cancel() }
        let volumes = [volumeDiagnostics] + diskHistory.values.map(\.diagnostics)
        for sampler in diskHistory.values { sampler.diagnostics.stop() }
        return modelsToClose.map { $0.terminationWork() } + [{ for sampler in volumes { try sampler.commitHistory() } }]
    }

    @discardableResult
    func addLocation(path selected: String, name: String? = nil, selectAfterAdding: Bool = true,
                     diskOptions: LocationDiskOptions? = nil) throws -> UUID {
        let selected = PathRules.normalize(selected)
        let placement = try FolderPlacement(of: selected, allowsDiskImages: allowsDiskImages)
        let path = placement.path
        // Only a location that already names one of the copies says which one is meant.
        if let volumeUUID = placement.volumeUUID, FolderPlacement.mountPaths(of: volumeUUID, allowsDiskImages: allowsDiskImages).count > 1,
           !fileLocations.contains(where: { $0.volumeUUID == volumeUUID && PathRules.contains(path, under: $0.mountPath) }) {
            throw MonitorLocationError.duplicateVolume
        }
        return try add(placement, name: name, selectAfterAdding: selectAfterAdding, diskOptions: diskOptions)
    }

    func isConnected(_ location: MonitorLocation) -> Bool { location.availability(allowsDiskImages: allowsDiskImages) == .connected }

    @discardableResult
    private func add(_ placement: FolderPlacement, name: String?, selectAfterAdding: Bool,
                     diskOptions: LocationDiskOptions? = nil) throws -> UUID {
        if DailyConnection.connected { datasets.reload() }
        let path = placement.path
        let trimmedName = name?.trimmingCharacters(in: .whitespacesAndNewlines)
        let customName = trimmedName.flatMap { $0.isEmpty ? nil : $0 }
        // The disk of a location can be mounted elsewhere since the last check.
        let index = locations.firstIndex { !$0.isDisk && $0.volumeUUID == placement.volumeUUID
            && ($0.path == path || placement.volumeRoot != nil && $0.volumeRoot == placement.volumeRoot) }
        var location: MonitorLocation
        var rules = diskRules
        if let index {
            location = locations[index]
            location.isEnabled = true
            if name != nil { location.name = customName }
        } else {
            let newID = UUID()
            location = MonitorLocation(
                id: newID, path: path, kind: .customDirectory, isEnabled: true, excludedPaths: [], name: customName,
                volumeUUID: placement.volumeUUID, volumeRoot: placement.volumeRoot
            )
            let others = isRealPath(path) ? locations : locations.filter { !PathRules.contains(path, under: $0.path) }
            location = inclusion.choosingData(for: location, among: others, new: newID, removing: pendingRemovalIDs)
            if let volumeUUID = placement.volumeUUID, placement.volumeRoot == "/" { rules[volumeUUID] = nil }
        }
        diskOptions?.apply(to: &location)
        let id = location.id
        var proposed = locations
        if let index { proposed[index] = location }
        else { proposed.append(location) }
        let selected = selectAfterAdding ? id : selection(in: proposed)
        try persistLocations(proposed, selected: selected, rules: rules)
        diskRules = rules
        if locations != proposed { locations = proposed }
        if index == nil { installModel(for: location) }
        if selectedID != selected { selectedID = selected }
        if fileMonitoringRequested { pendingFolderStarts.insert(id) }
        refreshIncludedDisks()
        startQueuedFolders()
        return id
    }

    /// A mount or its owner can change while the confirmation is open. Validate
    /// both choices before moving any shared locations to other data.
    func removeLocation(_ confirmation: LocationRemoval, keepsData: Bool = true) throws {
        guard let current = fileLocations.first(where: { $0.id == confirmation.location.id }),
              removal(of: current) == confirmation,
              let effect = keepsData ? confirmation.standard : confirmation.stopping else {
            throw MonitorLocationError.removalChanged
        }
        try applyRemoval(current.id, withDisks: effect.disksToRemove, keepsData: keepsData)
    }

    func removeLocation(_ id: UUID, keepsData: Bool = true) throws {
        if DailyConnection.connected { datasets.reload() }
        try applyRemoval(id, withDisks: [], keepsData: keepsData)
    }

    /// Also removes what is stored for the disks that were confirmed, unless something else shows it.
    /// `keepsData` is for enabled locations that show a part of the data. Without it, they get other data.
    private func applyRemoval(_ id: UUID, withDisks confirmed: [IncludedDisk], keepsData: Bool) throws {
        guard let removed = fileLocations.first(where: { $0.id == id }), let model = models[id] else { return }
        let changed = keepsData ? locations : separating(from: id)
        let effect = inclusion.removalEffect(of: removed, among: changed, removing: pendingRemovalIDs)
        let unusedDisks = effect.disksToRemove.filter { disk in confirmed.contains { $0.volumeUUID == disk.volumeUUID } }
        let shared = effect.keepsIndex
        var rules = diskRules
        var statusPreferences = statusItemPreferences
        if statusPreferences.diskID == id { statusPreferences.diskID = nil }
        if statusPreferences.locationID == id { statusPreferences.locationID = nil }
        if let volumeUUID = removed.volumeUUID, removed.volumeRoot == "/" {
            rules[volumeUUID] = shared
                ? removed.excludedPaths.compactMap { pathOnDisk($0, mountedAt: removed.path) } : nil
        }
        // The writer of its data can be another model, which is closed below.
        let writer = removed.ownsData ? model
            : includedLocations.first { $0.storageID == removed.storageID }.flatMap { models[$0.id] } ?? closingModels[removed.storageID]
        var unused: [(id: UUID, model: IndexViewModel?)] = shared ? [] : [(removed.storageID, writer)]
        for disk in unusedDisks {
            rules[disk.volumeUUID] = nil
            guard let dataset = inclusion.wholeDisk(volumeUUID: disk.volumeUUID, removing: pendingRemovalIDs)?.id else { continue }
            unused.append((dataset, includedLocations.first { $0.storageID == dataset }.flatMap { models[$0.id] } ?? closingModels[dataset]))
        }
        let pending = pendingRemovalIDs.union(unused.map(\.id))
        let remaining = changed.filter { $0.id != id }
        guard saveScope({ draft in
            draft.locations = remaining
            draft.activeIDs.remove(id)
            draft.selectedID = selection(in: remaining)
            draft.locationViews?[id.uuidString] = nil
            draft.statusItem = statusPreferences
            draft.pendingRemovalIDs = pending.isEmpty ? nil : pending
            draft.diskRules = rules.isEmpty ? nil : rules
            if !remaining.contains(where: { !$0.isDisk && $0.isEnabled }) { draft.fileMonitoringRequested = false }
        }) else { throw MonitorLocationError.locationSaveFailed }

        apply(changed)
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
        if removed.ownsData { waitForClosing(model, dataset: removed.storageID) }
        diskRules = rules
        pendingRemovalIDs = pending
        if statusPreferences != statusItemPreferences { statusItemPreferences = statusPreferences }
        for data in unused { finishRemoval(id: data.id, waitingFor: data.model) }
        refreshIncludedDisks()
    }

    /// Preview both choices using the same ownership check as removal. In
    /// particular, removing an explicit disk can make it an included disk again.
    func removal(of location: MonitorLocation) -> LocationRemoval {
        if DailyConnection.connected { datasets.reload() }
        return inclusion.removal(of: location, among: locations, removing: pendingRemovalIDs)
    }

    private func isAwaitingRemoval(dataset id: UUID) -> Bool {
        pendingRemovalIDs.contains(id) &&
            !(monitoredLocations + archivedFolderGroups).contains { $0.storageID == id }
    }

    private func finishRemoval(id: UUID, waitingFor model: IndexViewModel?) {
        Task { @MainActor [weak self] in
            await model?.waitForPendingStop()
            await self?.closingModels[id]?.waitForPendingStop()
            guard let self, !isTerminating, isAwaitingRemoval(dataset: id) else { return }
            if DailyConnection.connected {
                do { _ = try await DailyConnection.send(.init(op: .synchronize)) }
                catch {
                    currentModel?.reportConfigurationError("索引清理失败，将在下次启动时重试")
                    return
                }
                guard !isTerminating, isAwaitingRemoval(dataset: id) else { return }
            }
            let files = MonitoringFiles(snapshot: snapshotURL(for: id))
            do {
                try await Task.detached(priority: .utility) { try files.removeStoredData() }.value
                pendingRemovalIDs.remove(id)
                saveSettings()
                refreshIncludedDisks()
            } catch {
                currentModel?.reportConfigurationError("索引清理失败，将在下次启动时重试")
            }
        }
    }

    /// The enabled locations that keep the whole data monitored after the location is removed or disabled.
    func locations(usingDataOf location: MonitorLocation) -> [MonitorLocation] {
        inclusion.users(ofDataLeftBy: location.id, among: locations)
    }

    private func separating(from id: UUID) -> [MonitorLocation] {
        let users = inclusion.users(ofDataLeftBy: id, among: locations)
        return inclusion.separated(users, in: locations, removing: pendingRemovalIDs)
    }

    /// Takes over the data and the skipped paths of the locations.
    private func apply(_ changed: [MonitorLocation]) {
        for (index, new) in changed.enumerated() where new != locations[index] {
            let old = locations[index]
            locations[index] = new
            guard let model = models[new.id] else { continue }
            if new.storageID != old.storageID || new.dataRoot != old.dataRoot {
                ruleRestarts.removeValue(forKey: new.id)?.cancel()
                model.stopMonitoring()
                if old.ownsData { waitForClosing(model, dataset: old.storageID) }
                installModel(for: new, availability: model.availability)
                if new.isEnabled, fileMonitoringRequested { pendingFolderStarts.insert(new.id) }
            } else {
                model.updateExcludedPaths(exclusions(for: new))
                restartMonitoringIfActive(model, id: new.id)
            }
        }
    }

    func setLocationEnabled(_ enabled: Bool, id: UUID, keepsData: Bool = true) {
        guard let index = locations.firstIndex(where: { $0.id == id && !$0.isDisk }),
              locations[index].isEnabled != enabled else { return }
        var changed = !enabled && !keepsData ? separating(from: id) : locations
        changed[index].isEnabled = enabled
        guard saveScope({ draft in
            draft.locations = changed
            draft.selectedID = selection(in: changed)
            if !changed.contains(where: { !$0.isDisk && $0.isEnabled }) { draft.fileMonitoringRequested = false }
        }) else { return }
        // A pure enable/disable does not change the sharing or exclusion rules.
        locations[index].isEnabled = enabled
        apply(changed)
        selectAvailableFallback()
        if enabled && fileMonitoringRequested {
            // Started below, after an included disk with the same data is closed.
            pendingFolderStarts.insert(id)
        } else if !enabled {
            ruleRestarts.removeValue(forKey: id)?.cancel()
            pendingFolderStarts.remove(id)
            models[id]?.stopMonitoring(keepingResults: true)
            if enabledFileLocations.isEmpty { fileMonitoringRequested = false }
        }
        refreshIncludedDisks()
    }

    func setFullDiskAccessAcknowledged(_ enabled: Bool) {
        guard saveScope({ draft in
            draft.fullDiskAccessAcknowledged = enabled
            if !enabled { draft.fileMonitoringRequested = false }
        }) else { return }
        fullDiskAccessAcknowledged = enabled
        if !enabled {
            fileMonitoringRequested = false
            pauseFolders()
        }
    }

    /// What is skipped below a location, also on the disks that it includes.
    func skippedPaths(of location: MonitorLocation) -> [String] { inclusion.skippedPaths(of: location, among: locations) }

    /// What the locations and the rules of the disks become with another set of skipped paths.
    private func skipping(_ paths: [String], in location: MonitorLocation) -> (locations: [MonitorLocation], rules: [String: [String]]) {
        var changed = locations, next = inclusion
        next.rules = inclusion.changeSkippedPaths(of: location, to: paths.map(PathRules.normalize), locations: &changed)
        return (next.settled(changed, source: location.id, removing: pendingRemovalIDs), next.rules)
    }

    /// Locations and disks crossing a scope boundary without changing owners.
    func locationsCleared(byExcluding paths: [String], of location: MonitorLocation) -> [MonitorLocation] {
        let (changed, rules) = skipping(paths, in: location)
        let own = zip(locations, changed).filter { $0.excludedPaths != $1.excludedPaths && $0.storageID == $1.storageID }.map(\.0)
        let disks = inclusion.disks(of: location).filter { $0.exception != .copy && rules[$0.volumeUUID] != diskRules[$0.volumeUUID] }
        return own + disks.map { disk in
            includedLocations.first { $0.volumeUUID == disk.volumeUUID && $0.volumeRoot == "/" }
                ?? MonitorLocation(id: MonitorLocation.stableID(for: disk.id), path: disk.path, kind: .customDirectory, isEnabled: false,
                                   excludedPaths: [], name: disk.name, volumeUUID: disk.volumeUUID)
        }
    }

    /// The locations that can no longer share the data with these skipped paths.
    func locationsSeparated(byExcluding paths: [String], of location: MonitorLocation) -> [MonitorLocation] {
        zip(locations, skipping(paths, in: location).locations).filter { $0.storageID != $1.storageID }.map(\.0)
    }

    /// All locations and included disks that show the same data, for actions on the whole of it.
    func locations(sharingDataWith location: MonitorLocation) -> [MonitorLocation] {
        let disks = inclusion.includedDisks(for: locations, removing: pendingRemovalIDs)
        return (fileLocations + disks).filter { $0.storageID == location.storageID }
    }

    func clearHistory(of location: MonitorLocation) {
        let id = enabledMonitoredLocations.first { $0.storageID == location.storageID && models[$0.id]?.isMonitoring == true }?.id
        models[id ?? location.id]?.clearChangeHistory()
    }

    /// Each verified dataset keeps its old buckets and starts a new scope.
    func setExcludedPaths(_ paths: [String], id: UUID) {
        guard let location = locations.first(where: { $0.id == id }) else { return }
        let (changed, rules) = skipping(paths, in: location)
        guard saveScope({ draft in
            draft.locations = changed
            draft.diskRules = rules.isEmpty ? nil : rules
        }) else { return }
        diskRules = rules
        apply(changed)
        refreshIncludedDisks()
    }

    private func restartMonitoringIfActive(_ model: IndexViewModel, id: UUID) {
        guard model.isMonitoring, !isTerminating else { return }
        model.stopMonitoring(keepingResults: true)
        ruleRestarts[id] = Task { [weak self] in
            if model.isStopping {
                for await _ in model.catalogUpdates.values {
                    if !model.isStopping { break }
                }
            }
            guard let self, !Task.isCancelled, self.fileMonitoringRequested else { return }
            // Stopping, disabling or removing the location during the check cancels this task.
            let status = await verifyDiskAccess()
            guard !Task.isCancelled else { return }
            ruleRestarts.removeValue(forKey: id)
            guard status.isGranted, enabledMonitoredLocations.contains(where: { $0.id == id }) else { return }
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

    /// Takes the ID of a dataset.
    func snapshotURL(for id: UUID) -> URL {
        dataDirectory.appendingPathComponent("locations", isDirectory: true)
            .appendingPathComponent("\(id.uuidString).shidx")
    }

    private func exclusions(for location: MonitorLocation) -> Set<String> {
        location.exclusions(settings: settingsURL)
    }

    /// Reads the disk if its state is not known yet.
    private func installModel(for location: MonitorLocation, availability: LocationAvailability? = nil) {
        let prefix = DailyConnection.connected ? "ui-monitor-" : "monitor-"
        let recorder = DiagnosticsRecorder(
            rotatingAt: diagnosticsDirectory.appendingPathComponent(prefix + "\(location.storageID.uuidString).jsonl"),
            limitBytes: 8 * 1024 * 1024,
            enabled: diagnosticsEnabled, minimumHistory: 3600, preserveIncidents: true, summarizeReconciliations: true
        )
        diagnosticRecorders[location.id] = recorder
        let model = IndexViewModel(
            snapshotURL: snapshotURL(for: location.storageID),
            calibrationInterval: calibrationMinutes * 60,
            historyRetentionDays: historyRetentionDays,
            lowIOCalibration: lowIOCalibration,
            fseventsLatency: fileEventLatency.seconds,
            excludedPaths: exclusions(for: location),
            diagnosticRecorder: recorder,
            viewPreferences: locationViews[location.id.uuidString] ?? LocationViewPreferences()
        )
        if DailyConnection.connected && !location.isDisk { model.backgroundID = location.id }
        if !location.ownsData {
            model.dataPath = location.dataPath
            if !DailyConnection.connected {
                let id = location.id
                model.backgroundID = id
                model.send = { [weak self] request in
                    guard let self else { throw ServiceFailure.busy }
                    return try await self.answer(request, for: id)
                }
            }
        }
        model.rootPath = location.path
        if location.kind == .disk { model.volumeUUID = location.volumeUUID }
        if location.kind == .disk, diskHistory[location.id] == nil {
            diskHistory[location.id] = makeDiskHistory(id: location.id, disk: MountedDisk(
                path: location.path, name: location.name, volumeUUID: location.volumeUUID))
        }
        model.capacityHistory = capacityHistory(for: location)
        if !location.isDisk {
            model.volumeUUID = location.volumeUUID
            model.availability = availability ?? presence.state(location, mounted: mounted, allowsDiskImages: allowsDiskImages).availability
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
        // The startup disk is started once, together with the work that follows its samples.
        guard !DailyConnection.connected, let history = diskHistory[id], history.diagnostics !== volumeDiagnostics else { return }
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

    private func storedSettings() -> StoredMonitoringSettings {
        StoredMonitoringSettings(
            locations: locations.filter { !automaticDiskIDs.contains($0.id) },
            selectedID: selectedID,
            activeIDs: activeIDs,
            fileMonitoringRequested: fileMonitoringRequested,
            restrictedMonitoring: restrictedMonitoring ? true : nil,
            archivedFolderGroups: archivedFolderGroups.isEmpty ? nil : archivedFolderGroups,
            pendingRemovalIDs: pendingRemovalIDs.isEmpty ? nil : pendingRemovalIDs,
            allowedDisks: allowedDisks.isEmpty ? nil : allowedDisks,
            diskRules: diskRules.isEmpty ? nil : diskRules,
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
    }

    // Both the UI and the service must use the same durable scope. Do not
    // publish a draft, close a writer, or start a scan on a failed write.
    private func persistLocations(_ proposed: [MonitorLocation], selected: UUID,
                                  rules: [String: [String]]) throws {
        guard saveScope({ draft in
            draft.locations = proposed
            draft.selectedID = selected
            draft.diskRules = rules.isEmpty ? nil : rules
        }) else { throw MonitorLocationError.locationSaveFailed }
    }

    private func saveScope(_ edit: (inout StoredMonitoringSettings) -> Void) -> Bool {
        var draft = storedSettings()
        edit(&draft)
        draft.locations.removeAll { automaticDiskIDs.contains($0.id) }
        if datasets.isReadable {
            draft.locations = inclusion.limitingWholeDiskShares(draft.locations, removing: draft.pendingRemovalIDs ?? [])
        }
        do {
            try writeSettings(draft)
            scopeSaveFailed = false
            if fileMonitoringRequested || draft.fileMonitoringRequested == true || scopeConfirmation != nil {
                confirmDiskSettingsIfNeeded()
            }
            return true
        } catch {
            scopeSaveFailed = true
            return false
        }
    }

    private func writeSettings(_ stored: StoredMonitoringSettings) throws {
        guard !settingsReadFailed else { throw MonitorLocationError.locationSaveFailed }
        try FileManager.default.createDirectory(at: dataDirectory, withIntermediateDirectories: true)
        try JSONEncoder().encode(stored).write(to: settingsURL, options: .atomic)
        pendingLocationViewSave?.cancel()
        pendingLocationViewSave = nil
    }

    @discardableResult
    private func saveSettings() -> Bool {
        guard !settingsReadFailed else { return false }
        do {
            try writeSettings(storedSettings())
            // Tried again with the next change. Only downgrades depend on it.
            if !DailyConnection.connected { try? updateRegistry() }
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
