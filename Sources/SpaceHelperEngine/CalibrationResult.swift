import Foundation
import SpaceHelperCore

package enum CalibrationScope: Sendable {
    case directory(String)
    case full
}

package struct CalibrationResult: Sendable {
    package let status: MonitoringStatus
    package let previousAllocated: Int64
    package let calibration: (allocated: Int64, metadata: FileMetadata?)?
    package let installed: Bool
    package let error: Error?

    package static func run(controller: IndexController, scope: CalibrationScope, root: String,
                            delay: TimeInterval) -> Self {
        let target: String
        switch scope {
        case .full: target = root
        case .directory(let path): target = path
        }
        let before = controller.withStore { ($0.totals(at: target)?.allocatedSize, $0.record(at: target)?.identity) }
        let previousAllocated = before.0 ?? 0
        let failure: Error?
        var installed = false
        do {
            installed = try controller.rebuild(at: target, directoryDelay: delay)
            failure = nil
        } catch {
            failure = error
        }
        let status = controller.currentStatus()
        let calibration: (allocated: Int64, metadata: FileMetadata?)? = installed
            ? controller.withStore { store in
                guard let totals = store.totals(at: target), store.uncoveredPaths(under: target).isEmpty else { return nil }
                if case .full = scope { return (totals.allocatedSize, nil) }
                guard let metadata = store.record(at: target), before.1 == metadata.identity,
                      before.0 != nil else { return nil }
                return (totals.allocatedSize, metadata)
            }
            : nil
        return Self(status: status, previousAllocated: previousAllocated, calibration: calibration,
                    installed: installed, error: failure)
    }
}

extension MonitoringStatus {
    package var readyForAutomaticCalibration: Bool {
        isWatching && eventQueueCaughtUp && !isWaitingForStartupHistory && !isRebuilding &&
            !isSaving && pendingEventCount == 0 && deferredEventCount == 0 && queuedDeepScanCount == 0
    }
}

extension CalibrationJournal {
    package static func baseDays(interval: TimeInterval) -> Int {
        interval.isFinite ? max(1, Int((interval / 86_400).rounded())) : 3
    }

    // A fresh or replayed checkpoint already supplies the first baseline.
    // A partially covered tree must not trigger another full scan on launch.
    package mutating func restoreBaseline(status: MonitoringStatus, allocated: Int64?,
                                          interval: TimeInterval, now: Date) -> Bool {
        if let allocated, let date = restorableFullDate(from: status, at: now) {
            recordFull(previousAllocated: allocated, currentAllocated: allocated,
                       baseDays: Self.baseDays(interval: interval), date: date)
        } else if nextFullCalibrationDate == nil, lastFullCalibrationDate == nil,
                  status.hasIncompleteSubtrees, interval.isFinite {
            nextFullCalibrationDate = now.addingTimeInterval(interval)
        } else { return false }
        return true
    }

    package func shouldCheckLocal(at now: Date, lastCheck: Date) -> Bool {
        (lastFullCalibrationDate != nil || lastPartialCalibrationDate != nil) &&
            now.timeIntervalSince(lastCheck) >= 900
    }

    package mutating func apply(_ result: CalibrationResult, scope: CalibrationScope, baseDays: Int) -> Bool {
        if let calibration = result.calibration {
            switch scope {
            case .full:
                recordFull(previousAllocated: result.previousAllocated, currentAllocated: calibration.allocated,
                           baseDays: baseDays, date: Date())
            case .directory:
                guard let metadata = calibration.metadata else { return false }
                recordLocal(metadata: metadata, previousAllocated: result.previousAllocated,
                            currentAllocated: calibration.allocated, date: Date())
            }
        } else if case .full = scope {
            if result.installed { recordPartial(date: Date(), baseDays: baseDays) }
            else { nextFullCalibrationDate = Date().addingTimeInterval(3600) }
        } else { return false }
        return true
    }

    package func nextLocalPath(controller: IndexController, root: String, now: Date) -> String? {
        var bestPath: String?
        var bestScore = -Double.infinity
        let priorities = localRecords.values.filter(\.isRisky).map(\.path)
        let issues = controller.coverageIssues()
        for candidate in controller.nextCalibrationCandidates(priority: priorities) where candidate.metadata.path != root {
            let age = now.timeIntervalSince(effectiveDate(for: candidate.metadata))
            let risky = isRisky(candidate.metadata)
            guard age >= 86_400 || risky && age >= 3_600 else { continue }
            let sizeScore = min(3_600, log10(Double(max(1, candidate.allocatedSize))) * 60)
            let score = age + (risky ? 86_400 : 0) + sizeScore
            let target = candidate.metadata.path
            if score > bestScore, !issues.contains(where: {
                PathRules.contains($0.path, under: target) || PathRules.contains(target, under: $0.path)
            }) {
                bestPath = candidate.metadata.path
                bestScore = score
            }
        }
        return bestPath
    }
}
