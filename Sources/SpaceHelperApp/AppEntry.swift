import AppKit
import Darwin
import Foundation
import SpaceHelperCore

@main
@MainActor
enum AppEntry {
    private static let previewDirectory: URL? = {
        guard let path = Bundle.main.object(forInfoDictionaryKey: "SpaceHelperPreviewDataDirectory") as? String,
              path.hasPrefix("/") else { return nil }
        return URL(fileURLWithPath: path, isDirectory: true)
    }()
    private static let settingsURL = previewDirectory?.appendingPathComponent("settings.json")
        ?? MonitoringCatalog.defaultSettingsURL
    static let catalog = MonitoringCatalog(settingsURL: settingsURL, migrateLegacyDefaults: previewDirectory == nil)
    private static var dataLock: ApplicationDataLock?

    static func main() async {
        if CommandLine.arguments.dropFirst().first == "--test-api" {
            await runDiagnostic { try await TestAPI.run(arguments: Array(CommandLine.arguments.dropFirst(2))) }
        } else if CommandLine.arguments.dropFirst().first == "--live-diagnostics" {
            await runDiagnostic { try LiveDiagnostics.runCommand(Array(CommandLine.arguments.dropFirst(2))) }
        } else if CommandLine.arguments.contains("--check-disk-access") {
            let status = DiskAccessSettings.probe()
            let label: String
            switch status {
            case .granted: label = "granted"
            case .denied: label = "denied"
            case .inconclusive: label = "inconclusive"
            }
            print("DISK_ACCESS \(label)")
        } else if CommandLine.arguments.contains("--check-settings-layout") {
            await runDiagnostic {
                try InterfaceScale.checkZoom()
                try TrendPointLabelLayout.checkPlacement()
                try SettingsView.checkGeneralPickerWidths()
                try AddMonitoringLocationButton.checkSheetSizing()
                try StatusItemGraphic.checkLayout()
                try SelfTest.verifySwipeRendering()
            }
        } else if CommandLine.arguments.contains("--self-test") {
            await runDiagnostic { try await SelfTest.run() }
        } else if let index = CommandLine.arguments.firstIndex(of: "--benchmark-ui"),
                  CommandLine.arguments.indices.contains(index + 1) {
            await runDiagnostic { try await SelfTest.benchmark(root: CommandLine.arguments[index + 1]) }
        } else {
            await runApplication()
        }
    }

    private static func runApplication() async {
        do {
            // Acquire the lock before constructing the catalog or opening an index.
            guard let lock = try ApplicationDataLock.acquire(in: settingsURL.deletingLastPathComponent()) else {
                FileHandle.standardError.write(Data("Space Helper is already using this data directory.\n".utf8))
                await reopenRunningInstance()
                return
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
        catalog.restoreLiveDiagnostics()
        catalog.restoreMonitoring()
        SpaceHelperApp.main()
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

}
