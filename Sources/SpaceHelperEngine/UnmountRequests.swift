import DiskArbitration
import Foundation
import SpaceHelperCore

/// Lets a monitored disk be ejected. The system asks every registered process
/// before it unmounts a disk, and a scan with open files would make that fail.
final class UnmountRequests: @unchecked Sendable {
    private let session: DASession
    private let queue = DispatchQueue(label: "space-helper.unmount", qos: .userInitiated)

    // Disk Arbitration does not retain the context passed to a C callback.
    // Each session has a private serial queue. Put only the data the callback
    // needs there, so even a late delivery never dereferences a released owner.
    private struct Target: Sendable {
        let root: String
        let prepare: @Sendable () -> Void
    }

    private static let key = DispatchSpecificKey<Target>()
    // Keep queue identity even after stop clears the target. Deinit may run on that queue.
    private let queueID = DispatchSpecificKey<Void>()

    init?(root: String, prepare: @escaping @Sendable () -> Void) {
        guard let session = DASessionCreate(nil) else { return nil }
        self.session = session
        queue.setSpecific(key: queueID, value: ())
        queue.setSpecific(key: Self.key, value: Target(root: root, prepare: prepare))
        DARegisterDiskUnmountApprovalCallback(session, nil, Self.approve, nil)
        DASessionSetDispatchQueue(session, queue)
    }

    private static let approve: DADiskUnmountApprovalCallback = { disk, _ in
        guard let target = DispatchQueue.getSpecific(key: UnmountRequests.key),
              let description = DADiskCopyDescription(disk) as? [CFString: Any],
              let mount = description[kDADiskDescriptionVolumePathKey] as? URL,
              isMounted(at: PathRules.normalize(mount.path), holding: target.root) else { return nil }
        target.prepare()
        // Never refuse. A reader that does not end in time makes the unmount itself fail.
        return nil
    }

    /// A disk image can be mounted inside another monitored directory, which
    /// says nothing about the disk that holds the directory itself.
    private static func isMounted(at mount: String, holding root: String) -> Bool {
        var volume = statfs()
        guard statfs(root, &volume) == 0 else { return false }
        let own = withUnsafePointer(to: &volume.f_mntonname) {
            $0.withMemoryRebound(to: CChar.self, capacity: Int(MAXPATHLEN)) { String(cString: $0) }
        }
        return own == mount
    }

    /// Drain a request in progress and make any later delivery a no-op.
    func stop() {
        if DispatchQueue.getSpecific(key: queueID) != nil { unregister() }
        else { queue.sync { unregister() } }
    }

    private func unregister() {
        guard queue.getSpecific(key: Self.key) != nil else { return }
        queue.setSpecific(key: Self.key, value: nil)
        DAUnregisterCallback(session, unsafeBitCast(Self.approve, to: UnsafeMutableRawPointer.self), nil)
        DASessionSetDispatchQueue(session, nil)
    }

    deinit { stop() }
}
