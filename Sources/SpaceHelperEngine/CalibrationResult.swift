import Foundation
import SpaceHelperCore

package enum CalibrationScope: Sendable {
    case directory(String)
    case full
}

package struct CalibrationResult: Sendable {
    package let status: MonitoringStatus
    /// Whether any part of the target was compared with the disk.
    package let installed: Bool
    /// The verified target. Nil when some of it could not be read.
    package let calibration: (allocated: Int64, metadata: FileMetadata)?
    package let deviation: Int64
    package let error: Error?
}

extension MonitoringStatus {
    /// Minutes that the oldest unprocessed change has waited, once it is worth showing.
    package var backlogMinutes: Int? {
        oldestEventAgeMilliseconds >= 300_000 ? Int(oldestEventAgeMilliseconds / 60_000) : nil
    }

    package var readyForAutomaticCalibration: Bool {
        isWatching && eventQueueCaughtUp && !isWaitingForStartupHistory && !isRebuilding &&
            !isSaving && pendingEventCount == 0 && deferredEventCount == 0 && queuedDeepScanCount == 0
    }
}

/// A hint for the next ordinary tick. It carries no assertion about
/// coverage, and is intentionally absent from checkpoints and history.
struct ScreenedDirectory: Sendable {
    let path: String
    let revisit: Date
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
            recordFull(allocated: allocated, deviation: 0,
                       baseDays: Self.baseDays(interval: interval), date: date)
        } else if nextFullCalibrationDate == nil, lastFullCalibrationDate == nil,
                  status.hasIncompleteSubtrees, interval.isFinite {
            schedule(now.addingTimeInterval(interval), baseDays: Self.baseDays(interval: interval))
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
                recordFull(allocated: calibration.allocated, deviation: result.deviation, baseDays: baseDays, date: Date())
            case .directory:
                recordLocal(metadata: calibration.metadata, allocated: calibration.allocated,
                            deviation: result.deviation, date: Date())
            }
        } else if case .full = scope {
            if result.installed { recordPartial(date: Date(), baseDays: baseDays) }
            else { scheduleRetry(after: Date()) }
        } else { return false }
        return true
    }

    /// A screen never advances the journal. Allow it only on the first
    /// ordinary local visit after a verified baseline.
    func canInspect(_ directory: FileMetadata, now: Date) -> Bool {
        guard lastFullCalibrationDate != nil, lastPartialCalibrationDate == nil,
              isRetry != true, pass == nil, !isRisky(directory) else { return false }
        let age = now.timeIntervalSince(effectiveDate(for: directory))
        return age >= 86_400 && age < 2 * 86_400
    }

    // A segment limit only splits the work. A single routine visit could
    // otherwise keep scanning a near-volume-sized ancestor until disk activity
    // expires. Estimate the entire visit from the index before ranking paths.
    // Count regular files and directories, including the target. This is
    // an estimate, since the disk can change and totals exclude symlinks.
    // Manual checks, explicit repair hints and scheduled full passes bypass it.
    private static let externalLocalRecordLimit: Int64 = 16_384

    func nextLocalCandidate(controller: IndexController, root: String, now: Date,
                            screened: [FileIdentity: ScreenedDirectory]) -> FileMetadata? {
        var best: FileMetadata?
        var bestScore = -Double.infinity
        var priorities = localRecords.values.filter(\.isRisky).map(\.path)
        // A large index may take several days to wrap its 4096-row cursor.
        let overdue = screened.filter { $0.value.revisit <= now }
        priorities += overdue.values.map(\.path)
        let issues = controller.coverageIssues()
        let limit = controller.requiredVolume == nil ? Int64.max : Self.externalLocalRecordLimit
        let candidates = controller.nextCalibrationCandidates(priority: priorities, maximumRecords: limit)
        for candidate in candidates where candidate.metadata.path != root {
            let age = now.timeIntervalSince(effectiveDate(for: candidate.metadata))
            let risky = isRisky(candidate.metadata)
            guard age >= 86_400 || risky && age >= 3_600 else { continue }
            let hint = screened[candidate.metadata.identity]
            let samePath = hint?.path == candidate.metadata.path
            if let hint, samePath, now < hint.revisit,
               canInspect(candidate.metadata, now: now) { continue }
            let sizeScore = min(3_600, log10(Double(max(1, candidate.allocatedSize))) * 60)
            let revisit = samePath && overdue[candidate.metadata.identity] != nil
            let score = age + (risky ? 86_400 : revisit ? 7200 : 0) + sizeScore
            let target = candidate.metadata.path
            if score > bestScore, !issues.contains(where: {
                PathRules.contains($0.path, under: target) || PathRules.contains(target, under: $0.path)
            }) {
                best = candidate.metadata
                bestScore = score
            }
        }
        return best
    }
}
