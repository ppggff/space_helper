import AppKit
import Darwin
import Foundation
import SpaceHelperCore

@main
@MainActor
enum AppEntry {
    private static let previewDirectory: URL? = {
        guard let path = DailyConnection.bundle.object(forInfoDictionaryKey: "SpaceHelperPreviewDataDirectory") as? String,
              path.hasPrefix("/") else { return nil }
        return URL(fileURLWithPath: path, isDirectory: true)
    }()
    static let settingsURL = previewDirectory?.appendingPathComponent("settings.json")
        ?? MonitoringCatalog.defaultSettingsURL
    #if SPACE_HELPER_INDEXER
    static func main() {
        do { try DailyHost.run(settings: settingsURL) }
        catch { exit(EXIT_FAILURE) }
    }
    #else
    static let catalog = MonitoringCatalog(settingsURL: settingsURL, migrateLegacyDefaults: previewDirectory == nil)
    private static var dataLock: ApplicationDataLock?
    private static var clientLock: ApplicationDataLock?

    static func main() {
        // Do not enter AppKit's event loop from a resumed MainActor job. It
        // would keep the main dispatch queue occupied for the life of the app.
        var launch: Bool?
        Task { @MainActor in
            launch = await prepare()
            CFRunLoopStop(CFRunLoopGetMain())
        }
        while launch == nil { CFRunLoopRun() }
        if launch == true {
            if previewDirectory == nil { catalog.restoreRestrictedMonitoring() }
            catalog.restoreLiveDiagnostics()
            catalog.restoreMonitoring()
            SpaceHelperApp.main()
        }
    }

    private static func prepare() async -> Bool {
        if CommandLine.arguments.dropFirst().first == "--test-api" {
            await runDiagnostic { try await TestAPI.run(arguments: Array(CommandLine.arguments.dropFirst(2))) }
        } else if CommandLine.arguments.dropFirst().first == "--live-diagnostics" {
            await runDiagnostic { try LiveDiagnostics.runCommand(Array(CommandLine.arguments.dropFirst(2))) }
        } else if CommandLine.arguments.contains("--check-background-access") {
            await runDiagnostic {
                guard DailyConnection.available, let previewDirectory,
                      !FileManager.default.fileExists(atPath: settingsURL.path),
                      previewDirectory.lastPathComponent == "access-probe" else { throw POSIXError(.EINVAL) }
                try await DailyConnection.checkIsolatedAccess()
            }
        } else if CommandLine.arguments.contains("--check-disk-access") {
            let status = DiskAccessSettings.probe()
            let label: String
            switch status {
            case .granted: label = "granted"
            case .denied: label = "denied"
            case .inconclusive: label = "inconclusive"
            }
            print("DISK_ACCESS \(label)")
        } else if CommandLine.arguments.contains("--check-chart-interaction") {
            await runDiagnostic {
                _ = NSApplication.shared
                try SelfTest.verifyTrendInspection()
                try await SelfTest.verifyChartGestures()
            }
        } else if CommandLine.arguments.contains("--check-settings-layout") {
            await runDiagnostic {
                try InterfaceScale.checkZoom()
                try TrendPointLabelLayout.checkPlacement()
                try TrendAxis.checkScaling()
                try SettingsView.checkLayout()
                try AddMonitoringLocationButton.checkSheetSizing()
                try StatusItemGraphic.checkLayout()
                try SelfTest.verifySwipeRendering()
            }
        } else if CommandLine.arguments.contains("--self-test") {
            await runDiagnostic {
                try SelfTest.verifyWideAllocationOrder()
                try await SelfTest.run()
            }
        } else if let index = CommandLine.arguments.firstIndex(of: "--benchmark-ui"),
                  CommandLine.arguments.indices.contains(index + 1) {
            await runDiagnostic { try await SelfTest.benchmark(root: CommandLine.arguments[index + 1]) }
        } else {
            return await acquireApplicationLocks()
        }
        return false
    }

    private static func acquireApplicationLocks() async -> Bool {
        do {
            // Acquire the lock before constructing the catalog or opening an index.
            let directory = settingsURL.deletingLastPathComponent()
            if DailyConnection.available {
                guard let lock = try ApplicationDataLock.acquire(in: directory, name: "client.lock") else {
                    await reopenRunningInstance()
                    return false
                }
                clientLock = lock
                await DailyConnection.connectIfRequested()
            }
            if DailyConnection.connected {
                // This process owns only the UI lock. The launch agent owns instance.lock.
                return true
            }
            // launchd may still be reaping the previous writer after unregistering.
            var writer = try ApplicationDataLock.acquire(in: directory)
            if DailyConnection.available, writer == nil {
                for _ in 0..<40 where writer == nil {
                    try await Task.sleep(for: .milliseconds(100))
                    writer = try ApplicationDataLock.acquire(in: directory)
                }
            }
            guard let lock = writer else {
                FileHandle.standardError.write(Data("Space Helper is already using this data directory.\n".utf8))
                await reopenRunningInstance()
                return false
            }
            dataLock = lock
        } catch {
            let language = MonitoringCatalog.savedInterfaceLanguage(at: settingsURL)
            let message = language.text("无法锁定 Space Helper 数据目录。\(error.localizedDescription)")
            FileHandle.standardError.write(Data((message + "\n").utf8))
            if Bundle.main.bundleIdentifier != nil {
                let alert = NSAlert()
                alert.alertStyle = .critical
                alert.messageText = language.text("Space Helper 无法启动")
                alert.informativeText = message
                alert.addButton(withTitle: language.text("退出"))
                NSApplication.shared.activate(ignoringOtherApps: true)
                alert.runModal()
            }
            exit(EXIT_FAILURE)
        }
        return true
    }

    private static func reopenRunningInstance() async {
        guard let identifier = Bundle.main.bundleIdentifier,
              let running = NSRunningApplication.runningApplications(withBundleIdentifier: identifier)
                .first(where: { $0.processIdentifier != getpid() && !$0.isTerminated }),
              let url = running.bundleURL else { return }
        let configuration = NSWorkspace.OpenConfiguration()
        configuration.promptsUserIfNeeded = false
        do {
            _ = try await NSWorkspace.shared.openApplication(at: url, configuration: configuration)
        } catch {
            running.activate()
        }
    }

    private static func runDiagnostic(_ action: () async throws -> Void) async {
        do {
            try await action()
        } catch {
            FileHandle.standardError.write(Data("Space Helper diagnostic failed: \(error)\n".utf8))
            exit(EXIT_FAILURE)
        }
    }
    #endif
}
