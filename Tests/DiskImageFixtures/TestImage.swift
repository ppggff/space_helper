import Foundation

/// hdiutil can return EBUSY after unmounting a test volume but before
/// releasing the image device. Only forced test cleanup can finish that
/// second step. A normal eject under test must succeed on its own.
package enum TestImage {
    package static func run(_ arguments: [String]) throws {
        let process = command(arguments)
        try process.run()
        process.waitUntilExit()
        guard process.terminationStatus == 0 else {
            throw NSError(domain: "hdiutil \(arguments[0])", code: Int(process.terminationStatus))
        }
    }

    package static func command(_ arguments: [String]) -> Process {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/hdiutil")
        process.arguments = arguments
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        return process
    }

    package static func forceDetach(_ image: URL, at path: String) throws {
        let folder = image.deletingLastPathComponent().path
        var file = stat(), mount = stat()
        guard image.pathExtension == "dmg", path.hasPrefix(folder + "/"),
              lstat(image.path, &file) == 0, file.st_uid == getuid(), file.st_mode & S_IFMT == S_IFREG,
              lstat(path, &mount) == 0, mount.st_mode & S_IFMT == S_IFDIR, file.st_dev != mount.st_dev else {
            throw POSIXError(.EINVAL)
        }
        do {
            try run(["detach", path, "-force", "-quiet"])
        } catch let error as NSError where error.domain == "hdiutil detach" && error.code == Int(EBUSY) {
            guard lstat(path, &mount) == 0, mount.st_dev == file.st_dev,
                  try releaseUnmountedImage(image) else { throw error }
        }
    }

    package struct Device: Equatable {
        package let name: String
        package let pid: Int
    }

    package static func unmountedDevice(_ path: String, in images: [[String: Any]]) -> Device? {
        let matches = images.filter { $0["image-path"] as? String == path }
        guard matches.count == 1, let image = matches.first,
              image["owner-uid"] as? Int == Int(getuid()), let pid = image["hdid-pid"] as? Int, pid > 0,
              let entities = image["system-entities"] as? [[String: Any]],
              !entities.contains(where: { $0["mount-point"] != nil }),
              let name = entities.first?["dev-entry"] as? String,
              name.range(of: #"^/dev/disk[1-9][0-9]*$"#, options: .regularExpression) != nil else { return nil }
        return Device(name: name, pid: pid)
    }

    private static func inventory() throws -> [[String: Any]] {
        let process = command(["info", "-plist"])
        let output = Pipe()
        process.standardOutput = output
        try process.run()
        let data = output.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        guard process.terminationStatus == 0,
              let info = try PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any],
              let images = info["images"] as? [[String: Any]] else { throw POSIXError(.EIO) }
        return images
    }

    // Device numbers are reused. Recheck the image and its helper immediately
    // before issuing a non-forced detach, then confirm the image is gone.
    static func releaseUnmountedImage(_ image: URL) throws -> Bool {
        guard let device = unmountedDevice(image.path, in: try inventory()),
              unmountedDevice(image.path, in: try inventory()) == device else { return false }
        try run(["detach", device.name, "-quiet"])
        guard try !inventory().contains(where: { $0["image-path"] as? String == image.path }) else { return false }
        print("Finished releasing an unmounted test image after EBUSY")
        return true
    }
}
