import AppKit
import Foundation

enum DiskAccessStatus: Equatable, Sendable {
    case granted
    case denied
    case inconclusive

    var isGranted: Bool { self == .granted }

    var failureMessage: String.LocalizationValue? {
        switch self {
        case .granted: nil
        case .denied: "受保护文件读取被拒绝，监控未启动。请在“隐私与安全性 → 完全磁盘访问”中核对此应用后重试"
        case .inconclusive: "读取检查无法确认访问权限，监控未启动。请核对系统设置后重新验证"
        }
    }
}

struct DiskAccessReading: Sendable {
    var status: DiskAccessStatus
    /// The error for each probed file that could not be opened, by file name.
    var errors: [String: Int32] = [:]
}

enum DiskAccessSettings {
    static func openFullDiskAccess() {
        guard let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_AllFiles") else { return }
        NSWorkspace.shared.open(url)
    }

    /// 以只读方式打开受保护的普通文件，验证当前进程能否访问，无需读取文件内容。
    /// 这些路径可能随系统版本变化，完全磁盘访问开关仍需在系统设置中核对。
    static let probePaths = [
        "/Library/Application Support/com.apple.TCC/TCC.db",
        "~/Library/Safari/History.db",
        "~/Library/Messages/chat.db",
    ]

    static func probe() -> DiskAccessStatus { read().status }

    static func read() -> DiskAccessReading { read(paths: probePaths, check: openProtectedFile) }

    static func read(paths: [String], check: (String) -> Int32) -> DiskAccessReading {
        var reading = DiskAccessReading(status: .inconclusive)
        var readable = false
        var indeterminate = false
        for path in paths {
            let error = check((path as NSString).expandingTildeInPath)
            if error != 0 { reading.errors[(path as NSString).lastPathComponent] = error }
            switch error {
            case 0: readable = true
            case ENOENT: continue
            case EPERM, EACCES:
                reading.status = .denied
                return reading
            default: indeterminate = true
            }
        }
        if readable && !indeterminate { reading.status = .granted }
        return reading
    }

    /// Opening the protected files can take seconds under load, and may fail
    /// although the permission still holds. A failure is therefore checked
    /// again, and counts as denied only when every attempt is denied. An
    /// unclear result leaves access that was granted as it is.
    /// Returns nil if the check was cancelled before it had an answer.
    @MainActor
    static func verify(granted: Bool, attempts: Int = 3, delay: Duration, cancelled: () -> Bool,
                       probe: @escaping @Sendable () -> DiskAccessReading,
                       report: (DiskAccessReading, _ attempt: Int, _ seconds: TimeInterval) -> Void = { _, _, _ in })
        async -> DiskAccessStatus? {
        var status = DiskAccessStatus.denied
        for attempt in 1...attempts {
            if attempt > 1 { try? await Task.sleep(for: delay) }
            if cancelled() { return nil }
            let (reading, seconds) = await Task.detached(priority: .userInitiated) {
                let started = ProcessInfo.processInfo.systemUptime
                return (probe(), ProcessInfo.processInfo.systemUptime - started)
            }.value
            report(reading, attempt, seconds)
            if reading.status == .granted || granted && reading.status == .inconclusive { return .granted }
            if reading.status == .inconclusive { status = .inconclusive }
        }
        return status
    }

    static func openProtectedFile(_ path: String) -> Int32 {
        let fd = open(path, O_RDONLY | O_CLOEXEC | O_NOFOLLOW | O_NONBLOCK)
        guard fd >= 0 else { return errno }
        defer { close(fd) }
        var info = stat()
        guard fstat(fd, &info) == 0 else { return errno }
        return info.st_mode & S_IFMT == S_IFREG ? 0 : EINVAL
    }

    static let explanation: String.LocalizationValue = "开始监控前会尝试以只读方式打开受保护的文件。检查结果反映当前应用的实际访问能力。请在系统设置中确认完全磁盘访问开关。监控开始后，仍会单独统计无法访问的路径。"
}
