import CSpaceHelper
import Darwin
import Foundation

public struct ScanIssue: Codable, Sendable, Equatable {
    public let path: String
    public let code: Int32

    public init(path: String, code: Int32) {
        self.path = path
        self.code = code
    }
}

public struct ScanReport: Sendable {
    public let records: [FileMetadata]
    public let issues: [ScanIssue]
    public let directoriesVisited: Int
    public let elapsed: TimeInterval

    public init(records: [FileMetadata], issues: [ScanIssue], directoriesVisited: Int, elapsed: TimeInterval) {
        self.records = records
        self.issues = issues
        self.directoriesVisited = directoriesVisited
        self.elapsed = elapsed
    }
}

public struct ScanProgress: Sendable {
    public let issues: [ScanIssue]
    public let directoriesVisited: Int
    public let elapsed: TimeInterval

    public init(issues: [ScanIssue], directoriesVisited: Int, elapsed: TimeInterval) {
        self.issues = issues
        self.directoriesVisited = directoriesVisited
        self.elapsed = elapsed
    }
}

public enum ScanError: Error, LocalizedError {
    case posix(operation: String, path: String, code: Int32)
    case cancelled

    public var errorDescription: String? {
        switch self {
        case let .posix(operation, path, code):
            "\(operation) failed for \(path): \(String(cString: strerror(code))) (\(code))"
        case .cancelled:
            "Scan cancelled"
        }
    }
}

final class ScanCancellation: @unchecked Sendable {
    fileprivate let state = UnsafeMutablePointer<SHScanCancellation>.allocate(capacity: 1)

    init() {
        state.initialize(to: SHScanCancellation())
    }

    deinit {
        state.deinitialize(count: 1)
        state.deallocate()
    }

    var isCancelled: Bool { SHIsScanCancelled(state) != 0 }

    func cancel() { SHCancelScan(state) }
}

private final class EntryCollector {
    let parentPath: String?
    var cancellation: ScanCancellation?
    var records: [FileMetadata] = []
    var issues: [ScanIssue] = []

    init(parentPath: String?) {
        self.parentPath = parentPath
    }

    func collect(_ entry: SHEntry) {
        if entry.error != 0 {
            if let parentPath {
                issues.append(ScanIssue(path: parentPath, code: Int32(entry.error)))
            }
            return
        }
        guard let parentPath else { return }
        guard let pointer = entry.name else {
            issues.append(ScanIssue(path: parentPath, code: EINVAL))
            return
        }
        let bytes = UnsafeBufferPointer(
            start: UnsafeRawPointer(pointer).assumingMemoryBound(to: UInt8.self),
            count: Int(entry.nameLength)
        )
        guard let name = String(bytes: bytes, encoding: .utf8) else {
            issues.append(ScanIssue(path: parentPath, code: EILSEQ))
            return
        }
        let path = PathRules.join(parentPath, name)
        records.append(FileMetadata(entry: entry, path: path, name: name))
    }
}

private let entryCallback: SHEntryCallback = { entry, context in
    guard let entry, let context else { return }
    Unmanaged<EntryCollector>.fromOpaque(context).takeUnretainedValue().collect(entry.pointee)
}

private final class ScanReaders {
    var pointers: [OpaquePointer] = []

    deinit { for reader in pointers { SHDirectoryReaderDestroy(reader) } }
}

private final class BatchCollector {
    private var parentPath = ""
    private var parentRow: UInt32 = 0
    private var isExcluded: ((String) -> Bool)?
    private let handler: (SHRecordBatch?, String, UInt32, Bool) -> UInt32?
    private let discovered: ([ScanDirectory], UInt32) -> Void
    private var directoryChildren: [ScanDirectory] = []
    private(set) var completed = false
    let shouldStop: () -> Bool

    init(handler: @escaping (SHRecordBatch?, String, UInt32, Bool) -> UInt32?,
         shouldStop: @escaping () -> Bool,
         discovered: @escaping ([ScanDirectory], UInt32) -> Void) {
        self.handler = handler
        self.shouldStop = shouldStop
        self.discovered = discovered
    }

    func beginDirectory(_ directory: ScanDirectory, isExcluded: ((String) -> Bool)?) {
        parentPath = directory.path
        parentRow = directory.row
        self.isExcluded = isExcluded
        completed = false
    }

    func collect(_ batch: SHRecordBatch?, isFinal: Bool) {
        guard var batch else {
            _ = handler(nil, parentPath, parentRow, isFinal)
            completed = isFinal
            return
        }
        if let records = batch.records, let names = batch.names, let directoryRows = batch.directoryRows {
            if let isExcluded {
                var kept = 0
                var keptBytes = 0
                var keptDirectories = 0
                for index in 0..<batch.count {
                    var record = records[index]
                    let name = names.advanced(by: Int(record.nameOffset))
                    let nameBytes = UnsafeBufferPointer<UInt8>(
                        start: name,
                        count: Int(record.nameLength)
                    )
                    let path = PathRules.join(parentPath, String(decoding: nameBytes, as: UTF8.self))
                    guard !isExcluded(path) else { continue }
                    if Int(record.nameOffset) != keptBytes {
                        memmove(names.advanced(by: keptBytes), name, nameBytes.count)
                        record.nameOffset = UInt32(keptBytes)
                    }
                    records[kept] = record
                    if record.objectType == VDIR.rawValue {
                        directoryRows[keptDirectories] = UInt16(kept)
                        keptDirectories += 1
                    }
                    keptBytes += nameBytes.count
                    kept += 1
                }
                batch.count = kept
                batch.namesCount = keptBytes
                batch.directoryCount = keptDirectories
            }
            for index in UnsafeBufferPointer(start: directoryRows, count: batch.directoryCount) {
                let record = records[Int(index)]
                let nameBytes = UnsafeBufferPointer<UInt8>(
                    start: names.advanced(by: Int(record.nameOffset)),
                    count: Int(record.nameLength)
                )
                directoryChildren.append(
                    ScanDirectory(path: PathRules.join(parentPath, String(decoding: nameBytes, as: UTF8.self)),
                                  identity: FileIdentity(deviceID: record.deviceID, fileID: record.fileID),
                                  flags: record.flags, row: UInt32(index))
                )
            }
        }
        if let firstRow = handler(batch, parentPath, parentRow, isFinal) {
            discovered(directoryChildren, firstRow)
        }
        completed = isFinal
        directoryChildren.removeAll(keepingCapacity: true)
    }
}

private let recordBatchCallback: SHDirectoryStreamCallback = { batch, finalChunk, context in
    guard let context else { return }
    Unmanaged<BatchCollector>.fromOpaque(context).takeUnretainedValue().collect(batch?.pointee, isFinal: finalChunk != 0)
}

private let batchStopCallback: @convention(c) (UnsafeMutableRawPointer?) -> Int32 = { context in
    guard let context else { return 1 }
    return Unmanaged<BatchCollector>.fromOpaque(context).takeUnretainedValue().shouldStop() ? 1 : 0
}

private func makeMetadata(_ record: SHRecord, parentPath: String, nameBytes: UnsafeBufferPointer<UInt8>) -> FileMetadata {
    var entry = SHEntry()
    entry.fileID = record.fileID
    entry.logicalSize = record.logicalSize
    entry.allocatedSize = record.allocatedSize
    entry.dataAllocatedSize = record.dataAllocatedSize
    entry.cloneID = record.cloneID
    entry.physicalDeviceID = record.physicalDeviceID
    entry.extendedFlags = record.extendedFlags
    entry.modificationSeconds = record.modificationSeconds
    entry.modificationNanoseconds = record.modificationNanoseconds
    entry.deviceID = record.deviceID
    entry.objectType = record.objectType
    entry.linkCount = record.linkCount
    entry.flags = record.flags
    entry.cloneReferenceCount = record.cloneReferenceCount
    entry.error = record.error
    let name = String(decoding: nameBytes, as: UTF8.self)
    return FileMetadata(entry: entry, path: PathRules.join(parentPath, name), name: name)
}

public struct DirectoryScanner {
    private var configuredWorkers: Int?
    /// Set an explicit worker count. Without an override, scanning chooses a
    /// count for the volume and this property returns the general default.
    public var workers: Int {
        get { configuredWorkers ?? 4 }
        set { configuredWorkers = newValue }
    }
    var scanFocus: ScanFocus?
    var cancellation: ScanCancellation?
    /// Set to scan a part of the index with this root. A disk can be mounted at
    /// that part while the scan waits, and then only its mount point is read.
    var indexRoot: String?
    /// Limits a scan to these children of its root.
    var selectedChildren: Set<String>?
    var groupCalibrationReads = false
    var groupedReadObserver: ((Int) -> Void)?
    private var relistedParent: ((ScanDirectory) -> Void)?
    public let excludedPaths: Set<String>
    private let exclusionScopes: [(path: String, prefix: String)]
    let includedRoots: Set<String>
    private let inclusionAncestors: Set<String>
    var scanStartedObserver: (() -> Void)?
    var scanFinishedObserver: (() -> Void)?
    var inlineReadStartedObserver: ((String) -> Void)?
    var deferredReadFinishedObserver: ((String) -> Void)?

    public init(excludedPaths: Set<String> = [], includedRoots: Set<String> = []) {
        self.init(excludedPaths: excludedPaths, includedRoots: includedRoots,
                  scanStartedObserver: nil, scanFinishedObserver: nil)
    }

    func limitingWorkers(to limit: Int) -> Self {
        var scanner = self
        scanner.configuredWorkers = min(configuredWorkers ?? limit, limit)
        return scanner
    }

    private func resolvedWorkerCount(for root: String) -> Int {
        if let configuredWorkers { return max(1, min(16, configuredWorkers)) }
        #if arch(arm64)
        if (try? URL(fileURLWithPath: root).resourceValues(forKeys: [.volumeIsInternalKey]).volumeIsInternal) == true {
            var performanceCores: Int32 = 0
            var size = MemoryLayout<Int32>.size
            if sysctlbyname("hw.perflevel0.logicalcpu", &performanceCores, &size, nil, 0) == 0 {
                return max(4, min(6, Int(performanceCores)))
            }
        }
        #endif
        return 4
    }

    private func startupVolumeRowEstimate() -> Int {
        func usedInodes(at path: String) -> UInt64 {
            var volume = statfs()
            guard path.withCString({ statfs($0, &volume) }) == 0, volume.f_files > volume.f_ffree else { return 0 }
            let fileSystem = withUnsafeBytes(of: volume.f_fstypename) { String(decoding: $0.prefix { $0 != 0 }, as: UTF8.self) }
            let mount = withUnsafeBytes(of: volume.f_mntonname) { String(decoding: $0.prefix { $0 != 0 }, as: UTF8.self) }
            guard fileSystem == "apfs", mount == path else { return 0 }
            return volume.f_files - volume.f_ffree
        }
        let systemRows = usedInodes(at: "/")
        guard systemRows > 0 else { return 0 }
        // The logical startup tree includes firmlinks into the separate Data volume.
        let (rows, overflow) = systemRows.addingReportingOverflow(usedInodes(at: "/System/Volumes/Data"))
        let upperBound = min(UInt64(Int32.max), ProcessInfo.processInfo.physicalMemory / 512)
        return !overflow && rows <= upperBound ? Int(rows) : 0
    }

    init(
        excludedPaths: Set<String>,
        includedRoots: Set<String> = [],
        scanStartedObserver: (() -> Void)?,
        scanFinishedObserver: (() -> Void)?,
        inlineReadStartedObserver: ((String) -> Void)? = nil,
        deferredReadFinishedObserver: ((String) -> Void)? = nil
    ) {
        self.excludedPaths = Set(excludedPaths.map(PathRules.normalize))
        exclusionScopes = self.excludedPaths.map { ($0, $0 + "/") }
        let included = Set(includedRoots.map(PathRules.normalize))
        self.includedRoots = included.contains("/") ? [] : included
        var ancestors: Set<String> = []
        for root in self.includedRoots {
            var current = PathRules.parent(of: root)
            while let path = current, ancestors.insert(path).inserted {
                current = PathRules.parent(of: path)
            }
        }
        inclusionAncestors = ancestors
        self.scanStartedObserver = scanStartedObserver
        self.scanFinishedObserver = scanFinishedObserver
        self.inlineReadStartedObserver = inlineReadStartedObserver
        self.deferredReadFinishedObserver = deferredReadFinishedObserver
    }

    func isExcluded(_ path: String) -> Bool {
        if !includedRoots.isEmpty, !inclusionAncestors.contains(path),
           !includedRoots.contains(where: { PathRules.contains(path, under: $0) }) {
            return true
        }
        guard !exclusionScopes.isEmpty else { return false }
        if exclusionScopes.contains(where: { $0.path == "/" || path == $0.path || path.hasPrefix($0.prefix) }) { return true }
        // Checkpoint writers stage .<excluded filename>.<UUID>.tmp beside their destination.
        guard path.hasSuffix(".tmp") else { return false }
        let url = URL(fileURLWithPath: path)
        let stem = url.deletingPathExtension().lastPathComponent
        guard stem.first == ".", let dot = stem.lastIndex(of: "."), dot != stem.startIndex,
              UUID(uuidString: String(stem[stem.index(after: dot)...])) != nil else { return false }
        let name = String(stem[stem.index(after: stem.startIndex)..<dot])
        return excludedPaths.contains(url.deletingLastPathComponent().appendingPathComponent(name).path)
    }

    public func isSameVolume(_ path: String, as referencePath: String) -> Bool {
        var pathInfo = stat()
        var referenceInfo = stat()
        return path.withCString { stat($0, &pathInfo) } == 0
            && referencePath.withCString { stat($0, &referenceInfo) } == 0
            && pathInfo.st_dev == referenceInfo.st_dev
    }

    func canDescend(into directory: FileMetadata, from root: String) -> Bool {
        directory.flags & UInt32(SF_DATALESS) == 0 && isSameVolume(directory.path, as: root)
    }

    public func metadata(at path: String) throws -> FileMetadata? {
        try metadata(atNormalizedPath: PathRules.normalize(path))
    }

    // IndexController has already normalized and scoped each event before enqueueing.
    func metadata(atNormalizedPath normalized: String) throws -> FileMetadata? {
        var entry = SHEntry()
        let result = normalized.withCString { SHReadMetadata($0, &entry) }
        if result == ENOENT || result == ENOTDIR { return nil }
        guard result == 0 else {
            throw ScanError.posix(operation: "metadata", path: normalized, code: result)
        }
        return FileMetadata(entry: entry, path: normalized)
    }

    /// A child can disappear after its parent's entries were read. Keep the
    /// error if a second lookup cannot establish that the path is absent.
    func hasVanished(_ issue: ScanIssue, under root: String) -> Bool {
        guard issue.path != root, issue.code == ENOENT || issue.code == ENOTDIR else { return false }
        do { return try metadata(at: issue.path) == nil }
        catch { return false }
    }

    func retainingScanIssues(_ issues: [ScanIssue], in index: IndexStore) -> [ScanIssue] {
        issues.filter { issue in
            guard hasVanished(issue, under: index.rootPath) else { return true }
            index.remove(at: issue.path)
            return false
        }
    }

    public func readDirectory(at path: String) throws -> [FileMetadata] {
        let normalized = PathRules.normalize(path)
        inlineReadStartedObserver?(normalized)
        let collector = EntryCollector(parentPath: normalized)
        let result = normalized.withCString {
            SHReadDirectory($0, entryCallback, Unmanaged.passUnretained(collector).toOpaque())
        }
        return try finishListing(collector, at: normalized, result: result)
    }

    func prefetchDirectory(_ directory: FileMetadata, limit: Int, cancellation: ScanCancellation) throws -> [FileMetadata] {
        let collector = EntryCollector(parentPath: directory.path)
        collector.cancellation = cancellation
        var options = SHDirectoryReadOptions(limit: limit, deviceID: directory.identity.deviceID,
                                             fileID: directory.identity.fileID, isCancelled: { context in
            guard let context else { return 1 }
            return Unmanaged<EntryCollector>.fromOpaque(context).takeUnretainedValue().cancellation?.isCancelled == true ? 1 : 0
        })
        let result = directory.path.withCString {
            SHReadDirectoryWithOptions($0, entryCallback, Unmanaged.passUnretained(collector).toOpaque(), &options)
        }
        let records = try finishListing(collector, at: directory.path, result: result)
        deferredReadFinishedObserver?(directory.path)
        return records
    }

    private func finishListing(_ collector: EntryCollector, at normalized: String, result: Int32) throws -> [FileMetadata] {
        guard result == 0 else {
            throw ScanError.posix(operation: "getattrlistbulk", path: normalized, code: result)
        }
        if let issue = collector.issues.first {
            throw ScanError.posix(operation: "directory entry", path: issue.path, code: issue.code)
        }
        if excludedPaths.isEmpty && includedRoots.isEmpty { return collector.records }
        return collector.records.filter { !isExcluded($0.path) }
    }

    /// Batch and directory completion callbacks share one serial writer. Each
    /// issued directory completes once, including after a partial listing.
    public func scan(
        root: String,
        directoryDelay: TimeInterval = 0,
        shouldStop: (() -> Bool)? = nil,
        onRoot: (FileMetadata) -> Void,
        onDirectoryFinished: ((String) -> Void)? = nil,
        onBatch: @escaping (SHRecordBatch, String) -> Void
    ) throws -> ScanProgress {
        try stream(root: root, directoryDelay: directoryDelay, shouldStop: shouldStop, onRoot: onRoot,
                   onDirectoryFinished: onDirectoryFinished) { batch, path, _ in
            onBatch(batch, path)
            return 0
        }
    }

    /// Streams rows into a store prepared by `beginReplaceAll()`. Finish
    /// the index with `finishReplaceAll()` after the scan succeeds.
    public func scan(into store: IndexStore, directoryDelay: TimeInterval = 0) throws -> ScanProgress {
        try scanIndexed(root: store.rootPath, directoryDelay: directoryDelay, onRoot: { record, estimatedRows in
            store.appendInitialScanRoot(record, estimatedRows: estimatedRows)
        }) { batch, parent in
            store.appendInitialIndexedBatch(batch, parent: parent)
        }
    }

    /// Builds an isolated index. The rows and their identity table are complete when returned.
    public func buildReplacementIndex(root: String, directoryDelay: TimeInterval = 0) throws
        -> (index: IndexStore, progress: ScanProgress) {
        let store = IndexStore(rootPath: root)
        store.beginReplaceAll(publishingPartialTotals: false)
        var scanner = self
        var relisted: [ScanDirectory] = []
        scanner.relistedParent = { relisted.append($0) }
        let progress = try scanner.scanIndexed(root: store.rootPath, directoryDelay: directoryDelay, onRoot: { record, estimatedRows in
            store.appendInitialScanRoot(record, estimatedRows: estimatedRows, indexIdentities: false)
        }) { batch, parent in
            store.appendInitialIndexedBatch(batch, parent: parent, indexIdentities: false)
        }
        let started = ContinuousClock.now
        store.finishScanRebuildingIdentities()
        // A fallback listing replaced the children. Refresh the earlier
        // parent row too, but never apply metadata from a replacement inode.
        for directory in relisted {
            if cancellation?.isCancelled == true { throw ScanError.cancelled }
            guard let fresh = try metadata(atNormalizedPath: directory.path),
                  fresh.kind == .directory, fresh.identity == directory.identity else {
                throw ScanError.posix(operation: "recheck directory", path: directory.path, code: ESTALE)
            }
            store.apply(fresh)
        }
        let issues = retainingScanIssues(progress.issues, in: store)
        let finalization = started.duration(to: .now).timeInterval
        return (store, ScanProgress(issues: issues, directoriesVisited: progress.directoriesVisited,
                                    elapsed: progress.elapsed + finalization))
    }

    func scanIndexed(
        root: String,
        directoryDelay: TimeInterval = 0,
        onRoot: (FileMetadata, Int) -> Void,
        onBatch: @escaping (SHRecordBatch, UInt32) -> UInt32
    ) throws -> ScanProgress {
        let estimatedRows = root == "/" && includedRoots.isEmpty && cancellation?.isCancelled != true ? startupVolumeRowEstimate() : 0
        return try stream(root: root, directoryDelay: directoryDelay, shouldStop: nil, estimatedRows: estimatedRows,
                   onRoot: { onRoot($0, estimatedRows) },
                   onDirectoryFinished: nil) { batch, _, parent in onBatch(batch, parent) }
    }

    private func stream(
        root: String,
        directoryDelay: TimeInterval,
        shouldStop: (() -> Bool)?,
        estimatedRows: Int = 0,
        onRoot: (FileMetadata) -> Void,
        onDirectoryFinished: ((String) -> Void)?,
        onBatch: @escaping (SHRecordBatch, String, UInt32) -> UInt32
    ) throws -> ScanProgress {
        let started = ContinuousClock.now
        let root = PathRules.normalize(root)
        guard let rootMetadata = try metadata(at: root) else {
            throw ScanError.posix(operation: "scan root", path: root, code: ENOENT)
        }
        guard rootMetadata.kind == .directory else {
            throw ScanError.posix(operation: "scan root", path: root, code: ENOTDIR)
        }
        onRoot(rootMetadata)
        if let indexRoot, let index = try metadata(at: indexRoot), index.identity.deviceID != rootMetadata.identity.deviceID {
            return ScanProgress(issues: [], directoriesVisited: 0, elapsed: started.duration(to: .now).timeInterval)
        }
        scanStartedObserver?()
        let workerCount = directoryDelay > 0 ? 1 : resolvedWorkerCount(for: root)
        let work = DirectoryWork(root: rootMetadata, focus: scanFocus, estimatedDirectories: estimatedRows / 4,
                                 workers: workerCount)
        let writer = NSLock()
        let stopped: () -> Bool
        if let cancellation { stopped = { cancellation.isCancelled } }
        else if let shouldStop { stopped = { writer.withLock { shouldStop() } } }
        else { stopped = { false } }
        // Every child must pass its own parent's filter before it can be
        // scheduled. Only parents of exclusions need to decode every name.
        var exclusionParents = Set(excludedPaths.compactMap { PathRules.parent(of: $0) })
        exclusionParents.formUnion(inclusionAncestors)
        if root == "/" { exclusionParents.formUnion(StartupLayout.duplicateParents) }
        let rootIsExcluded = excludedPaths.contains { PathRules.contains(root, under: $0) }
        func exclusionCheck(in parent: String) -> ((String) -> Bool)? {
            let selected = parent == root ? selectedChildren : nil
            guard rootIsExcluded || selected != nil || exclusionParents.contains(parent) else { return nil }
            return { path in selected?.contains(path) == false || self.isExcluded(path) || (root == "/" && StartupLayout.duplicateRoots.contains(path)) }
        }
        let nativeStop = cancellation == nil && shouldStop != nil ? batchStopCallback : nil
        let readers = ScanReaders()
        for _ in 0..<workerCount {
            guard let reader = root.withCString({ SHDirectoryReaderCreate($0) }) else {
                throw ScanError.posix(operation: "allocate scan reader", path: root, code: ENOMEM)
            }
            if let cancellation { SHDirectoryReaderSetCancellation(reader, cancellation.state) }
            readers.pointers.append(reader)
        }
        let read: (Int, Bool) -> Void = { index, rootOnly in
            let reader = readers.pointers[index]
            let collector = BatchCollector(handler: { batch, path, parent, isFinal in
                if batch == nil && onDirectoryFinished == nil { return nil }
                writer.lock()
                defer { writer.unlock() }
                let firstRow: UInt32?
                if let batch, self.cancellation?.isCancelled != true && shouldStop?() != true {
                    firstRow = onBatch(batch, path, parent)
                } else {
                    firstRow = nil
                }
                if isFinal { onDirectoryFinished?(path) }
                return firstRow
            }, shouldStop: stopped, discovered: { work.add($0, firstRow: $1, worker: index) })
            let context = Unmanaged.passUnretained(collector).toOpaque()
            var next = stopped() ? nil : work.take(worker: index)
            while let directory = next {
                if directoryDelay > 0 { Thread.sleep(forTimeInterval: directoryDelay) }
                collector.beginDirectory(directory, isExcluded: exclusionCheck(in: directory.path))
                let result = directory.path.withCString {
                    SHStreamDirectory(reader, $0, directory.identity.deviceID, directory.identity.fileID,
                                      recordBatchCallback, nativeStop, context)
                }
                let issue = result == 0 ? nil : ScanIssue(path: directory.path, code: result)
                if !collector.completed, let onDirectoryFinished {
                    writer.withLock { onDirectoryFinished(directory.path) }
                }
                next = work.finish(issue, takingNext: !rootOnly && !stopped(), worker: index)
            }
        }
        // A split calibration already limits root discovery to the selected
        // siblings. Read that root first, then try to share APFS metadata
        // pages across the admitted siblings. This never expands the segment.
        var group: OpaquePointer?
        var grouped: [ScanDirectory] = []
        defer { SHCalibrationGroupDestroy(group) }
        if groupCalibrationReads, let selectedChildren, let cancellation {
            read(0, true)
            let children = work.pendingChildren()
            if children.count == selectedChildren.count,
               let candidate = SHCalibrationGroupCreate(cancellation.state) {
                if children.allSatisfy({ child in
                    SHCalibrationGroupAdd(candidate, child.path, child.identity.deviceID, child.identity.fileID) != 0
                }), SHCalibrationGroupRead(candidate, workerCount) != 0 {
                    group = candidate
                    grouped = children
                    for reader in readers.pointers { SHDirectoryReaderSetGroup(reader, candidate) }
                    groupedReadObserver?(children.count)
                } else {
                    SHCalibrationGroupDestroy(candidate)
                }
            }
        }
        if workerCount == 1 { read(0, false) }
        else { DispatchQueue.concurrentPerform(iterations: workerCount) { read($0, false) } }
        if stopped() { throw ScanError.cancelled }
        if let group {
            for (index, child) in grouped.enumerated() where SHCalibrationGroupRelisted(group, index) != 0 {
                relistedParent?(child)
            }
        }
        scanFinishedObserver?()
        return ScanProgress(
            issues: work.issues,
            directoriesVisited: work.visitedCount,
            elapsed: started.duration(to: .now).timeInterval
        )
    }

    public func scan(root: String) throws -> ScanReport {
        var records: [FileMetadata] = []
        let progress = try scan(root: root, onRoot: { records.append($0) }) { batch, parentPath in
            guard let batchRecords = batch.records, let names = batch.names else { return }
            for index in 0..<batch.count {
                let record = batchRecords[index]
                let nameBytes = UnsafeBufferPointer<UInt8>(
                    start: names.advanced(by: Int(record.nameOffset)),
                    count: Int(record.nameLength)
                )
                records.append(makeMetadata(record, parentPath: parentPath, nameBytes: nameBytes))
            }
        }
        return ScanReport(
            records: records,
            issues: progress.issues,
            directoriesVisited: progress.directoriesVisited,
            elapsed: progress.elapsed
        )
    }
}

extension Duration {
    var timeInterval: TimeInterval {
        Double(components.seconds) + Double(components.attoseconds) / 1_000_000_000_000_000_000
    }
}
