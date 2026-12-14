import Combine
import Foundation
import Sparkle

// Sparkle calls its updater and standard UI delegates on the main thread.
@MainActor
final class AppUpdates: NSObject, ObservableObject, SPUUpdaterDelegate, @preconcurrency SPUStandardUserDriverDelegate {
    struct Check: Codable {
        enum Result: Codable {
            case updateAvailable(String)
            case noUpdate
            case failed
            case cancelled
        }

        let date: Date
        let result: Result?
    }

    @Published private(set) var canCheckForUpdates = false
    @Published private(set) var automaticallyChecksForUpdates = false
    @Published private(set) var updateCheckInterval: TimeInterval = 24 * 3_600
    @Published private(set) var lastCheck: Check?
    @Published private(set) var availableVersion: String?

    private static let lastCheckKey = "lastAppUpdateCheck"
    private var controller: SPUStandardUpdaterController?
    private var sessionObservation: AnyCancellable?
    private var didRecordCheckResult = false
    private(set) var installingUpdate = false
    var isConfigured: Bool { controller != nil }

    override init() {
        super.init()
        guard Bundle.main.object(forInfoDictionaryKey: "SUFeedURL") != nil else { return }
        let controller = SPUStandardUpdaterController(startingUpdater: false, updaterDelegate: self, userDriverDelegate: self)
        self.controller = controller

        let updater = controller.updater
        if let data = UserDefaults.standard.data(forKey: Self.lastCheckKey) {
            lastCheck = try? JSONDecoder().decode(Check.self, from: data)
        }
        if lastCheck == nil, let date = updater.lastUpdateCheckDate {
            lastCheck = Check(date: date, result: nil)
        }
        updater.publisher(for: \.canCheckForUpdates).assign(to: &$canCheckForUpdates)
        updater.publisher(for: \.automaticallyChecksForUpdates).assign(to: &$automaticallyChecksForUpdates)
        updater.publisher(for: \.updateCheckInterval).assign(to: &$updateCheckInterval)
        sessionObservation = updater.publisher(for: \.sessionInProgress).sink { [weak self] inProgress in
            if inProgress { self?.didRecordCheckResult = false }
        }
        controller.startUpdater()
    }

    func checkForUpdates() {
        controller?.updater.checkForUpdates()
    }

    func setAutomaticallyChecksForUpdates(_ enabled: Bool) {
        controller?.updater.automaticallyChecksForUpdates = enabled
    }

    func setUpdateCheckInterval(_ interval: TimeInterval) {
        controller?.updater.updateCheckInterval = interval
    }

    // Sparkle calls this only after the install decision, before requesting
    // application termination. Downloading or dismissing an update is harmless.
    func updater(_ updater: SPUUpdater, willInstallUpdate item: SUAppcastItem) {
        installingUpdate = true
    }

    func updater(_ updater: SPUUpdater, didFindValidUpdate item: SUAppcastItem) {
        recordCheck(.updateAvailable(item.displayVersionString))
    }

    func updaterDidNotFindUpdate(_ updater: SPUUpdater) {
        recordCheck(.noUpdate)
    }

    func updater(_ updater: SPUUpdater, didFinishUpdateCycleFor updateCheck: SPUUpdateCheck, error: Error?) {
        if error != nil { installingUpdate = false }
        // After Sparkle resolves the check, download and installation errors belong to the update itself.
        guard !didRecordCheckResult else { return }
        if error != nil {
            recordCheck(.failed)
        } else if updateCheck == .updates {
            recordCheck(.cancelled)
        }
    }

    private func recordCheck(_ result: Check.Result) {
        didRecordCheckResult = true
        let check = Check(date: Date(), result: result)
        lastCheck = check
        if let data = try? JSONEncoder().encode(check) {
            UserDefaults.standard.set(data, forKey: Self.lastCheckKey)
        }
    }

    var supportsGentleScheduledUpdateReminders: Bool { true }

    func standardUserDriverShouldHandleShowingScheduledUpdate(_ update: SUAppcastItem, andInImmediateFocus immediateFocus: Bool) -> Bool {
        false
    }

    func standardUserDriverWillHandleShowingUpdate(_ handleShowingUpdate: Bool, forUpdate update: SUAppcastItem, state: SPUUserUpdateState) {
        if !handleShowingUpdate { availableVersion = update.displayVersionString }
    }

    func standardUserDriverDidReceiveUserAttention(forUpdate update: SUAppcastItem) {
        availableVersion = nil
    }

    func standardUserDriverWillFinishUpdateSession() {
        availableVersion = nil
    }
}
