import Darwin
import Foundation
import SpaceHelperCore

final class VolumeDiagnostics: @unchecked Sendable {
    private let queue = DispatchQueue(label: "com.spacehelper.volume-diagnostics", qos: .utility)
    private let recorder: DiagnosticsRecorder
    private var timer: DispatchSourceTimer?
    private var previousAvailable: Int64?

    init(url: URL) {
        recorder = DiagnosticsRecorder(rotatingAt: url, limitBytes: 16 * 1024 * 1024, enabled: false)
    }

    var logURLs: [URL] { [recorder.url, recorder.previousURL] }

    func setEnabled(_ enabled: Bool) {
        queue.async { [self] in
            guard enabled != (self.timer != nil) else { return }
            self.recorder.setEnabled(enabled)
            self.previousAvailable = nil
            if enabled {
                let timer = DispatchSource.makeTimerSource(queue: self.queue)
                timer.schedule(deadline: .now(), repeating: .seconds(2), leeway: .milliseconds(300))
                timer.setEventHandler { [weak self] in self?.sample() }
                self.timer = timer
                timer.resume()
            } else {
                self.timer?.cancel()
                self.timer = nil
            }
        }
    }

    func clear() throws {
        try queue.sync {
            previousAvailable = nil
            try recorder.clear()
        }
    }

    deinit { timer?.cancel() }

    private func sample() {
        var root = statfs()
        guard statfs("/", &root) == 0 else { return }
        let available = Int64(clamping: root.f_bavail * UInt64(root.f_bsize))
        let delta = previousAvailable.map { available - $0 }
        previousAvailable = available
        let jump = delta.map { abs($0) >= 256 * 1024 * 1024 } ?? false
        var event = DiagnosticsEvent(category: jump ? "volume_capacity_jump" : "volume_capacity")
        event.details["availableBytes"] = String(available)
        if let delta { event.details["deltaBytes"] = String(delta) }
        event.details["uptime"] = String(ProcessInfo.processInfo.systemUptime)
        let rootDevice = Self.name(root.f_mntfromname)
        event.details["startupDevice"] = rootDevice

        // APFS shares free blocks, while ATTR_VOL_SPACEUSED reports a particular volume's allocation.
        if let container = Self.containerDevice(of: rootDevice) {
            var mounts: UnsafeMutablePointer<statfs>?
            let count = getmntinfo_r_np(&mounts, MNT_NOWAIT)
            defer { free(mounts) }
            if let mounts, count > 0 {
                for mount in UnsafeBufferPointer(start: mounts, count: Int(count)) {
                    let device = Self.name(mount.f_mntfromname)
                    guard Self.containerDevice(of: device) == container, Self.name(mount.f_fstypename) == "apfs" else { continue }
                    let path = Self.name(mount.f_mntonname)
                    if let used = Self.usedBytes(at: path) { event.details["usedBytes " + path] = String(used) }
                }
            }
        }
        recorder.record(event)
    }

    private static func name<T>(_ field: T) -> String {
        withUnsafeBytes(of: field) { String(decoding: $0.prefix { $0 != 0 }, as: UTF8.self) }
    }

    private static func containerDevice(of source: String) -> Substring? {
        let prefix = "/dev/disk"
        guard source.hasPrefix(prefix) else { return nil }
        let number = source.dropFirst(prefix.count).prefix(while: \.isNumber)
        return number.isEmpty ? nil : number
    }

    private static func usedBytes(at path: String) -> UInt64? {
        var attributes = attrlist()
        attributes.bitmapcount = UInt16(ATTR_BIT_MAP_COUNT)
        attributes.volattr = ATTR_VOL_INFO | UInt32(ATTR_VOL_SPACEUSED)
        // getattrlist puts a 32-bit length before the packed off_t value.
        var bytes = [UInt8](repeating: 0, count: 12)
        let result = bytes.withUnsafeMutableBytes { getattrlist(path, &attributes, $0.baseAddress, $0.count, 0) }
        guard result == 0 else { return nil }
        return bytes.withUnsafeBytes { $0.loadUnaligned(fromByteOffset: 4, as: UInt64.self) }
    }
}
