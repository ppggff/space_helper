import AppKit
import ServiceManagement
import SpaceHelperProtocol
import SwiftUI

@main
struct Pilot: App {
    var body: some Scene {
        Window("Space Helper · 后台监控试验版", id: "pilot") {
            Dashboard().frame(minWidth: 730, minHeight: 480)
        }.defaultSize(width: 850, height: 590)
    }
}

@MainActor private final class Session: ObservableObject {
    let agent = SMAppService.agent(plistName: ServiceID.monitor + ".plist")
    let daemon = SMAppService.daemon(plistName: ServiceID.helper + ".plist")
    @Published var report = Report()
    @Published var busy = false
    @Published var failure: String?
    @Published var query = ""
    @Published var enabled = false
    @Published var elevated = false
    @Published var needsApproval = false
    private var reading = false
    private var searchTask: Task<Void, Never>?
    private var generation = 0

    func refreshStatus() {
        enabled = agent.status == .enabled
        elevated = daemon.status == .enabled
        needsApproval = agent.status == .requiresApproval || daemon.status == .requiresApproval
    }

    func register(_ service: SMAppService) {
        do {
            if service.status != .requiresApproval { try service.register() }
            failure = nil
        } catch { failure = error.localizedDescription }
        refreshStatus()
        if needsApproval { SMAppService.openSystemSettingsLoginItems() }
    }

    func remove(_ service: SMAppService) {
        busy = true
        generation += 1
        Task {
            defer { busy = false; refreshStatus() }
            do {
                if service === agent && enabled {
                    let stopped = try await Remote.perform(Request(.stop))
                    if let error = stopped.error { failure = error; return }
                    report = stopped
                }
                if service === daemon && enabled && report.enhanced && !report.root.isEmpty {
                    let updated = try await Remote.perform(Request(.start, path: report.root, enhanced: false))
                    if let error = updated.error { failure = error; return }
                    report = updated
                }
                try await service.unregister()
                failure = nil
            } catch { failure = error.localizedDescription }
        }
    }

    func choose() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.allowsMultipleSelection = false
        guard panel.runModal() == .OK, let url = panel.url else { return }
        guard let resolved = realpath(url.path, nil) else { failure = "无法解析所选目录"; return }
        defer { free(resolved) }
        query = ""
        send(Request(.start, path: String(cString: resolved), enhanced: elevated))
    }

    func send(_ request: Request, polling: Bool = false) {
        guard !busy, enabled, !(polling && reading) else { return }
        generation += 1
        let token = generation
        if polling { reading = true } else { busy = true }
        Task {
            defer {
                if polling {
                    reading = false
                    if token == generation && request.search != query { searchChanged() }
                } else { busy = false }
            }
            do {
                let value = try await Remote.perform(request)
                guard generation == token, !polling || request.search == query else { return }
                failure = value.error
                if value.error == nil { report = value }
            } catch {
                if generation == token { failure = error.localizedDescription }
            }
        }
    }

    func searchChanged() {
        searchTask?.cancel()
        searchTask = Task {
            do { try await Task.sleep(for: .milliseconds(100)) } catch { return }
            guard !busy, !report.root.isEmpty else { return }
            poll()
        }
    }

    func poll() {
        refreshStatus()
        if enabled { send(Request(.read, path: report.directory, search: query), polling: true) }
    }
}

private struct Dashboard: View {
    @StateObject private var session = Session()
    @State private var confirmHelper = false
    private var report: Report { session.report }
    private func bytes(_ count: Int64) -> String { ByteCountFormatter.string(fromByteCount: count, countStyle: .file) }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack {
                Label(session.enabled ? "后台服务已启用" : "后台服务未启用",
                      systemImage: session.enabled ? "checkmark.circle.fill" : "pause.circle")
                    .foregroundStyle(session.enabled ? Color.green : Color.secondary)
                if session.enabled && !report.root.isEmpty {
                    Text("PID \(String(report.process))").monospacedDigit().foregroundStyle(.secondary)
                }
                Spacer()
                if session.needsApproval {
                    Button("前往系统设置") { SMAppService.openSystemSettingsLoginItems() }
                }
                if session.elevated || session.daemon.status == .requiresApproval {
                    Button("移除特权服务") { session.remove(session.daemon) }
                } else if session.enabled {
                    Button("启用受限目录统计…") { confirmHelper = true }
                }
                if session.enabled || session.agent.status == .requiresApproval {
                    Button("停用后台服务") { session.remove(session.agent) }
                } else {
                    Button("启用后台服务") { session.register(session.agent) }.buttonStyle(.borderedProminent)
                }
            }
            if let failure = session.failure {
                HStack {
                    Text(failure).foregroundStyle(.orange)
                    Spacer()
                    Button("返回根目录") { session.query = ""; session.send(Request(.read)) }
                }
            }
            Divider()
            if session.enabled && !report.root.isEmpty {
                HStack {
                    Button { session.query = ""; session.send(Request(.read, path: (report.directory as NSString).deletingLastPathComponent)) }
                    label: { Image(systemName: "chevron.up") }.disabled(report.directory == report.root)
                    Text(report.directory).lineLimit(1).truncationMode(.middle).help(report.directory)
                    Spacer()
                    TextField("搜索普通索引", text: $session.query).textFieldStyle(.roundedBorder).frame(width: 160)
                    Button("校准") { session.send(Request(.calibrate)) }
                    Button("停止监控") { session.query = ""; session.send(Request(.stop)) }
                }
                HStack(spacing: 24) {
                    metric("当前目录占用", bytes(report.total.bytes))
                    metric("文件数", report.total.files.formatted())
                    metric("普通索引 · 本次变化", bytes(report.sessionBytes))
                    metric("普通索引 · 近一小时", bytes(report.hourlyBytes))
                    if let rate = report.bytesPerSecond {
                        metric("普通索引 · 净速率", bytes(Int64(exactly: rate.rounded()) ?? 0) + "/秒")
                    }
                    Spacer()
                }
                Table(report.entries) {
                    TableColumn("名称") { row in
                        Button {
                            session.query = ""
                            session.send(Request(.read, path: row.path))
                        } label: {
                            Label(session.query.isEmpty ? (row.path as NSString).lastPathComponent : row.path,
                                  systemImage: row.restricted ? "lock.fill" : (row.directory ? "folder" : "doc"))
                                .lineLimit(1).truncationMode(.middle)
                        }.buttonStyle(.plain).disabled(!row.directory).help(row.path)
                    }
                    TableColumn("占用") { row in
                        Text(row.restricted && !row.supplemented ? "未核实" : bytes(row.size.bytes)).monospacedDigit()
                    }.width(120)
                    TableColumn("文件数") { row in
                        Text(row.restricted && !row.supplemented ? "—" : row.size.files.formatted()).monospacedDigit()
                    }.width(90)
                }
                HStack {
                    Text(report.calibrating ? "校准中" : (report.pending ? "正在追平" : "监控中"))
                    Text("普通索引未覆盖 \(report.issues) 项 · 已补充 \(report.supplements.count) 项")
                    if report.helperUnavailable { Text("部分汇总暂不可用").foregroundStyle(.orange) }
                    if report.truncated { Text("仅显示前 200 项") }
                    Spacer()
                    if session.elevated != report.enhanced {
                        Button(session.elevated ? "使用受限目录统计" : "关闭受限目录统计") {
                            session.send(Request(.start, path: report.root, enhanced: session.elevated))
                        }
                    }
                }.font(.callout)
            } else {
                Spacer()
                VStack(spacing: 12) {
                    Image(systemName: "externaldrive.badge.clock").font(.system(size: 40)).foregroundStyle(.secondary)
                    Text("独立后台监控").font(.title2.bold())
                    Text("试验版一次监控一个文件夹，使用独立索引。退出窗口或客户端后，后台仍继续记录。")
                        .foregroundStyle(.secondary)
                    if session.enabled {
                        Button("选择文件夹并开始…") { session.choose() }.buttonStyle(.borderedProminent)
                    }
                }.frame(maxWidth: .infinity)
                Spacer()
            }
            if session.busy { ProgressView().controlSize(.small) }
        }
        .padding(20).disabled(session.busy)
        .onChange(of: session.query) { _, _ in session.searchChanged() }
        .confirmationDialog("允许系统级后台服务统计受限目录？", isPresented: $confirmHelper) {
            Button("前往授权") { session.register(session.daemon) }
        } message: {
            Text("仅在普通索引无法访问 audit 或 diagnostics 时请求目录汇总。系统服务以 root 运行，索引单独保存。可以随时移除服务。")
        }
        .task {
            while !Task.isCancelled {
                session.poll()
                try? await Task.sleep(for: .seconds(2))
            }
        }
    }

    private func metric(_ name: String, _ value: String) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(name).font(.caption).foregroundStyle(.secondary)
            Text(value).font(.title3.monospacedDigit().weight(.medium))
        }
    }
}
