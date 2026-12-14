import Foundation
import SpaceHelperEngine
import SpaceHelperProtocol

private struct Configuration: Codable {
    let path: String
    let enhanced: Bool
}

private final class Monitor: NSObject, ServiceEndpoint, MonitorAPI {
    let queue = DispatchQueue(label: "monitor.lifecycle")
    var interface: NSXPCInterface { NSXPCInterface(with: MonitorAPI.self) }
    let storage: URL
    var settings: URL { storage.appendingPathComponent("monitor.json") }
    var engine: MonitoringEngine?
    var enhanced = false
    var samples: [SystemTree: TreeSize] = [:]
    var pending: Set<SystemTree> = []
    var lastFailure: String?

    init(storage: URL) {
        self.storage = storage
        super.init()
        queue.async {
            guard FileManager.default.fileExists(atPath: self.settings.path) else { return }
            do {
                let config = try JSONDecoder().decode(Configuration.self, from: Data(contentsOf: self.settings))
                try self.start(config, save: false)
            } catch { self.lastFailure = error.localizedDescription }
        }
    }

    func start(_ config: Configuration, save: Bool) throws {
        guard engine == nil || engine?.root == config.path else { throw ServiceFailure.busy }
        let next = try engine ?? MonitoringEngine(root: config.path, storage: storage)
        do {
            if save { try JSONEncoder().encode(config).write(to: settings, options: .atomic) }
        } catch {
            if engine == nil { try? next.stop() }
            throw error
        }
        engine = next
        enhanced = config.enhanced
        lastFailure = nil
        samples.removeAll()
        tick()
    }

    func perform(_ data: Data, reply: @escaping (Data) -> Void) {
        queue.async { [self] in
            var report = Report()
            do {
                guard data.count <= 16384 else { throw ServiceFailure.invalid }
                let request = try JSONDecoder().decode(Request.self, from: data)
                guard request.version == ServiceID.version else { throw ServiceFailure.incompatible }
                switch request.action {
                case .start:
                    try start(Configuration(path: request.path, enhanced: request.enhanced), save: true)
                case .stop:
                    if FileManager.default.fileExists(atPath: settings.path) {
                        try FileManager.default.removeItem(at: settings)
                    }
                    lastFailure = nil
                    try stop()
                case .checkpoint:
                    guard let engine else { throw ServiceFailure.invalid }
                    try engine.checkpoint()
                case .calibrate: engine?.calibrate()
                case .read: break
                }
                if let engine {
                    report = try engine.report(request, samples: samples)
                    report.enhanced = enhanced
                    report.helperUnavailable = enhanced && !engine.candidates().isSubset(of: report.supplements)
                }
                report.error = lastFailure
            } catch { report.error = error.localizedDescription }
            report.engineBuild = ServiceID.engineBuild
            reply((try? JSONEncoder().encode(report)) ?? Data())
        }
    }

    func tick() {
        guard let engine else { return }
        do { try engine.maintain() } catch { lastFailure = error.localizedDescription }
        guard enhanced else { return }
        let candidates = engine.candidates()
        samples = samples.filter { candidates.contains($0.key) }
        for tree in candidates where pending.insert(tree).inserted {
            do {
                try Remote.measure(tree) { [weak engine] result in
                    self.queue.async { [weak engine] in
                        guard let engine, engine === self.engine else { return }
                        self.pending.remove(tree)
                        self.samples[tree] = self.enhanced && engine.candidates().contains(tree) ? try? result.get() : nil
                    }
                }
            } catch {
                pending.remove(tree)
                samples[tree] = nil
            }
        }
    }

    func stop() throws {
        defer { engine = nil; samples.removeAll(); pending.removeAll(); enhanced = false }
        try engine?.stop()
    }

    func shutdown() { try? stop() }
}

do {
    guard geteuid() != 0 else { throw ServiceFailure.invalid }
    umask(0o077)
    let support = try FileManager.default.url(for: .applicationSupportDirectory, in: .userDomainMask,
                                              appropriateFor: nil, create: true)
    let storage = try privateDirectory(support.appendingPathComponent(ServiceID.client))
    try runService(Monitor(storage: storage), name: ServiceID.monitor, peer: ServiceID.client)
} catch {
    fputs("Monitor: \(error.localizedDescription)\n", stderr)
    exit(1)
}
