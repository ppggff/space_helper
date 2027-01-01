import DiskImageFixtures
import XCTest
@testable import SpaceHelperApp
@testable import SpaceHelperCore
@testable import SpaceHelperEngine
import SpaceHelperProtocol

/// Works with disk images below a folder of its own.
@MainActor
class DiskImageTestCase: XCTestCase {
    var base: URL!
    private var attached: [String: URL] = [:]
    var disk: String { base.path + "/disk" }
    var elsewhere: String { base.path + "/elsewhere" }
    var settings: URL { base.appendingPathComponent("access-probe/settings.json") }

    override func setUp() async throws {
        base = URL(fileURLWithPath: "/private/tmp/other-disk-\(UUID())")
        try FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
    }

    override func tearDown() async throws {
        // Only detach images this test mounted. Never remove the directory underneath a busy mount.
        var failure: Error?
        for folder in attached.keys.sorted(by: { $0.count > $1.count }) {
            do { try detach(folder) }
            catch { failure = error }
        }
        if let failure { throw failure }
        // Diagnostics can still be written in the background.
        try? FileManager.default.removeItem(at: base)
    }

    func hdiutil(_ arguments: String...) throws {
        try TestImage.run(arguments + ["-quiet"])
    }

    func create(_ name: String, _ fileSystem: String = "APFS") throws {
        try hdiutil("create", "-size", "30m", "-fs", fileSystem, "-volname", name.uppercased(), base.path + "/\(name).dmg")
    }

    func attach(_ name: String, at folder: String = "disk") throws {
        let path = base.path + "/" + folder
        try FileManager.default.createDirectory(atPath: path, withIntermediateDirectories: true)
        try hdiutil("attach", base.path + "/\(name).dmg", "-mountpoint", path, "-nobrowse")
        attached[folder] = base.appendingPathComponent(name + ".dmg")
    }

    func detach(_ folder: String = "disk") throws {
        let image = try XCTUnwrap(attached[folder])
        try TestImage.forceDetach(image, at: base.path + "/" + folder)
        attached[folder] = nil
    }

    /// Device numbers are reused, also by disks of other tests.
    func attachUnderAnotherDeviceNumber(than device: Int32?) throws {
        for attempt in 0..<10 {
            if attempt.isMultiple(of: 2) { try attach("second", at: "copy") }
            try attach("first")
            if !attempt.isMultiple(of: 2) { try attach("second", at: "copy") }
            if RootIdentity.read(disk)?.directory.deviceID != device { return }
            try detach()
            try detach("copy")
        }
        XCTFail("The disk keeps its device number")
    }

    func write(_ name: String, bytes: Int, on folder: String = "disk") throws {
        let url = base.appendingPathComponent(folder + "/" + name)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(repeating: 7, count: bytes).write(to: url)
    }

    func catalog(images: Bool = true) -> MonitoringCatalog {
        MonitoringCatalog(settingsURL: settings, migrateLegacyDefaults: false, diskAccessProbe: { .granted },
                          recheckDelay: .milliseconds(5), mountedDisks: { [.startup] }, allowsDiskImages: images)
    }

    func eventually(_ timeout: TimeInterval = 40, _ condition: () async throws -> Bool) async rethrows -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if try await condition() { return true }
            try? await Task.sleep(for: .milliseconds(30))
        }
        return try await condition()
    }

    func scannedTotals() throws -> DirectoryTotals? { try totals(at: disk) }

    func totals(at root: String) throws -> DirectoryTotals? {
        IndexStore(rootPath: root, records: try DirectoryScanner().scan(root: root).records).totals(at: root)
    }

    func close(_ catalog: MonitoringCatalog) async throws {
        for work in catalog.beginTermination() { try await work() }
    }
}

extension LocationDiskOptions {
    static func monitoring(_ uuids: String...) -> Self {
        var options = Self()
        for uuid in uuids { options.set(true, for: uuid) }
        return options
    }
}
