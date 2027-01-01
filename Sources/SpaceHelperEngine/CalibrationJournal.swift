import Foundation
import SpaceHelperCore

package struct LocalCalibrationRecord: Codable, Equatable, Sendable {
    package var fileID: UInt64
    package var path: String
    package var date: Date
    package var deviationBytes: Int64
    package var isRisky: Bool
}

/// A full calibration that has not visited every directory yet.
package struct CalibrationPass: Codable, Equatable, Sendable {
    package var started: Date
    package var cursor: CalibrationCursor?
    package var directories = 0
    package var duration: TimeInterval = 0
    package var deviationBytes: Int64 = 0
    package var covered = true

    package init(started: Date) { self.started = started }

    /// Continuing much later would date the whole volume by its last part.
    package func canContinue(at date: Date) -> Bool {
        date >= started && date.timeIntervalSince(started) < 86_400
    }
}

package struct CalibrationJournal: Codable, Sendable {
    package var version = 1
    package var volumeUUID: String?
    package var lastFullCalibrationDate: Date?
    // Basis for readable subtrees only. Never promote partial success to a full watermark.
    package var lastPartialCalibrationDate: Date?
    package var nextFullCalibrationDate: Date?
    // The base interval behind nextFullCalibrationDate. Missing in older journals.
    package private(set) var scheduledBaseDays: Int?
    // The next date is a short retry after a failed scan, not an interval.
    package private(set) var isRetry: Bool?
    /// When events were last lost for good. Missing in older journals.
    package private(set) var lossDate: Date?
    /// Set while a loss brings the next date forward. Further losses never move it past this.
    private var recheckLimit: Date?
    package static let retryDelay: TimeInterval = 3600
    package static let recheckDelay: TimeInterval = 600
    /// Losses can go on for hours. A scan of the whole disk each time would add to the load.
    package static let recheckSpacing: TimeInterval = 6 * 3600
    package var lastFullAllocatedBytes: Int64 = 0
    package var lastFullDeviationBytes: Int64 = 0
    package var localRecords: [String: LocalCalibrationRecord] = [:]
    /// Present while a full calibration is unfinished. Missing in older journals.
    package var pass: CalibrationPass?
    /// The folder that the paths are in. Missing in older journals.
    private(set) var root: String?

    /// Follows a disk that is mounted elsewhere now.
    mutating func adopt(root path: String) {
        if let root, root != path {
            let move = PathMove(from: root, to: path)
            for key in Array(localRecords.keys) { localRecords[key]!.path = move(localRecords[key]!.path) }
            if let cursor = pass?.cursor { pass?.cursor?.path = move(cursor.path) }
        }
        root = path
    }

    package init(volumeUUID: String? = nil, lastPartialCalibrationDate: Date? = nil, nextFullCalibrationDate: Date? = nil) {
        self.volumeUUID = volumeUUID
        self.lastPartialCalibrationDate = lastPartialCalibrationDate
        self.nextFullCalibrationDate = nextFullCalibrationDate
    }

    package var lastLocalCalibrationDate: Date? { localRecords.values.map(\.date).max() }

    package func effectiveDate(for metadata: FileMetadata) -> Date {
        let local = localRecords[String(metadata.identity.fileID)].map { $0.date } ?? .distantPast
        return max(lastFullCalibrationDate ?? .distantPast, lastPartialCalibrationDate ?? .distantPast, local)
    }

    package mutating func recordPartial(date: Date, baseDays: Int) {
        lastPartialCalibrationDate = date
        schedule(date.addingTimeInterval(Double(min(7, max(1, baseDays))) * 86_400), baseDays: baseDays)
    }

    package mutating func schedule(_ date: Date, baseDays: Int) {
        nextFullCalibrationDate = date
        scheduledBaseDays = baseDays
        isRetry = nil
        recheckLimit = nil
    }

    package mutating func scheduleRetry(after failure: Date) {
        nextFullCalibrationDate = failure.addingTimeInterval(Self.retryDelay)
        isRetry = true
        recheckLimit = nil
    }

    /// Waits until no event has been lost for a while, but never beyond the
    /// date that was planned before the loss.
    package mutating func scheduleRecheck(afterLoss date: Date) {
        lossDate = date
        let recheck = max(date.addingTimeInterval(Self.recheckDelay),
                          lastFullCalibrationDate?.addingTimeInterval(Self.recheckSpacing) ?? .distantPast)
        let limit = recheckLimit ?? nextFullCalibrationDate ?? date.addingTimeInterval(86_400)
        guard recheckLimit != nil || recheck < limit else { return }
        recheckLimit = limit
        nextFullCalibrationDate = min(recheck, limit)
        isRetry = true
    }

    /// Apply a changed base interval to the pending date, counted from the last
    /// scan. A longer interval never brings the date forward and a shorter one
    /// never delays it, even after an adaptive adjustment.
    package mutating func applyBaseDays(_ baseDays: Int, now: Date = Date()) -> Bool {
        guard let next = nextFullCalibrationDate, isRetry != true, scheduledBaseDays != baseDays else { return false }
        guard let previous = scheduledBaseDays else {
            scheduledBaseDays = baseDays
            // An older journal does not mark a retry, but a retry is always this
            // close. An interval that ends as soon can keep its date as well.
            if next <= now.addingTimeInterval(Self.retryDelay) { isRetry = true }
            return true
        }
        if let last = [lastFullCalibrationDate, lastPartialCalibrationDate].compactMap({ $0 }).max() {
            let date = last.addingTimeInterval(Double(min(7, max(1, baseDays))) * 86_400)
            schedule(baseDays > previous ? max(next, date) : min(next, date), baseDays: baseDays)
        } else {
            schedule(next.addingTimeInterval(Double(baseDays - previous) * 86_400), baseDays: baseDays)
        }
        return true
    }

    package func fullDue(at date: Date, interval: TimeInterval) -> Bool {
        guard interval.isFinite else { return false }
        if pass?.canContinue(at: date) == true { return true }
        if let nextFullCalibrationDate { return date >= nextFullCalibrationDate }
        return lastFullCalibrationDate.map { date.timeIntervalSince($0) >= interval } ?? true
    }

    // The snapshot and the scheduling journal are independent. History replay may
    // finish after start() returns. Never replace an existing retry or partial scan.
    package func restorableFullDate(from status: MonitoringStatus, at now: Date) -> Date? {
        guard lastFullCalibrationDate == nil, lastPartialCalibrationDate == nil, nextFullCalibrationDate == nil,
              status.isWatching, status.isCaughtUp, status.eventQueueCaughtUp,
              !status.isWaitingForStartupHistory, !status.isRebuilding, !status.hasIncompleteSubtrees,
              let date = status.lastCalibrationDate, date <= now else { return nil }
        return date
    }

    package func isRisky(_ metadata: FileMetadata) -> Bool {
        localRecords[String(metadata.identity.fileID)]?.isRisky ?? false
    }

    package mutating func recordLocal(metadata: FileMetadata, allocated: Int64, deviation: Int64, date: Date) {
        let threshold = max(1_048_576, Int64(Double(max(1, allocated)) * 0.001))
        let key = String(metadata.identity.fileID)
        localRecords[key] = LocalCalibrationRecord(
            fileID: metadata.identity.fileID,
            path: metadata.path,
            date: date,
            deviationBytes: deviation,
            isRisky: deviation >= threshold
        )
        if localRecords.count > 256 {
            let candidates = localRecords.values.sorted {
                if $0.isRisky != $1.isRisky { return $0.isRisky }
                return $0.date < $1.date
            }
            for record in candidates.prefix(localRecords.count - 256) {
                localRecords.removeValue(forKey: String(record.fileID))
            }
        }
    }

    package mutating func recordFull(allocated: Int64, deviation: Int64, baseDays: Int, date: Date) {
        let hadFullCalibration = lastFullCalibrationDate != nil
        let highThreshold = max(67_108_864, Int64(Double(max(1, allocated)) * 0.01))
        let lowThreshold = max(1_048_576, Int64(Double(max(1, allocated)) * 0.001))
        var days = max(1, min(7, baseDays))
        if hadFullCalibration {
            if deviation >= highThreshold {
                days = max(1, days / 2)
            } else if deviation <= lowThreshold {
                days = min(7, days * 2)
            }
        }
        lastFullCalibrationDate = date
        lastPartialCalibrationDate = nil
        schedule(date.addingTimeInterval(TimeInterval(days * 86400)), baseDays: baseDays)
        lastFullAllocatedBytes = allocated
        lastFullDeviationBytes = deviation
    }
}

package enum CalibrationStore {
    private static let writeQueue = DispatchQueue(label: "com.spacehelper.calibration")

    package static func load(from url: URL, expectedVolumeUUID: String?) -> CalibrationJournal {
        guard let data = try? Data(contentsOf: url),
              let journal = try? JSONDecoder().decode(CalibrationJournal.self, from: data),
              journal.version == 1,
              journal.volumeUUID == expectedVolumeUUID else {
            return CalibrationJournal(volumeUUID: expectedVolumeUUID)
        }
        return journal
    }

    package static func saveAsync(_ journal: CalibrationJournal, to url: URL,
                                  completion: @escaping @Sendable (CheckpointIssue?) -> Void = { _ in }) {
        writeQueue.async {
            do {
                try write(journal, to: url)
                completion(nil)
            } catch { completion(CheckpointIssue(error)) }
        }
    }

    package static func saveSync(_ journal: CalibrationJournal, to url: URL) throws {
        try writeQueue.sync {
            try write(journal, to: url)
        }
    }

    private static func write(_ journal: CalibrationJournal, to url: URL) throws {
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        let bytes = try JSONEncoder().encode(journal)
        try CheckpointSpace.system.check(url, bytes: Int64(bytes.count))
        try bytes.write(to: url, options: .atomic)
    }
}
