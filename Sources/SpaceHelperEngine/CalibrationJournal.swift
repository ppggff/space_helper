import Foundation
import SpaceHelperCore

package struct LocalCalibrationRecord: Codable, Equatable, Sendable {
    package var fileID: UInt64
    package var path: String
    package var date: Date
    package var deviationBytes: Int64
    package var isRisky: Bool
}

package struct CalibrationJournal: Codable, Sendable {
    package var version = 1
    package var volumeUUID: String?
    package var lastFullCalibrationDate: Date?
    // Basis for readable subtrees only. Never promote partial success to a full watermark.
    package var lastPartialCalibrationDate: Date?
    package var nextFullCalibrationDate: Date?
    package var lastFullAllocatedBytes: Int64 = 0
    package var lastFullDeviationBytes: Int64 = 0
    package var localRecords: [String: LocalCalibrationRecord] = [:]

    package init(volumeUUID: String? = nil, lastPartialCalibrationDate: Date? = nil, nextFullCalibrationDate: Date? = nil) {
        self.volumeUUID = volumeUUID
        self.lastPartialCalibrationDate = lastPartialCalibrationDate
        self.nextFullCalibrationDate = nextFullCalibrationDate
    }

    package func effectiveDate(for metadata: FileMetadata) -> Date {
        let local = localRecords[String(metadata.identity.fileID)].map { $0.date } ?? .distantPast
        return max(lastFullCalibrationDate ?? .distantPast, lastPartialCalibrationDate ?? .distantPast, local)
    }

    package mutating func recordPartial(date: Date, baseDays: Int) {
        lastPartialCalibrationDate = date
        nextFullCalibrationDate = date.addingTimeInterval(Double(min(7, max(1, baseDays))) * 86_400)
    }

    package func fullDue(at date: Date, interval: TimeInterval) -> Bool {
        guard interval.isFinite else { return false }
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

    package mutating func recordLocal(metadata: FileMetadata, previousAllocated: Int64, currentAllocated: Int64, date: Date) {
        let deviation = abs(currentAllocated - previousAllocated)
        let threshold = max(1_048_576, Int64(Double(max(1, currentAllocated)) * 0.001))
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

    package mutating func recordFull(previousAllocated: Int64, currentAllocated: Int64, baseDays: Int, date: Date) {
        let hadFullCalibration = lastFullCalibrationDate != nil
        let deviation = abs(currentAllocated - previousAllocated)
        let highThreshold = max(67_108_864, Int64(Double(max(1, currentAllocated)) * 0.01))
        let lowThreshold = max(1_048_576, Int64(Double(max(1, currentAllocated)) * 0.001))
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
        nextFullCalibrationDate = date.addingTimeInterval(TimeInterval(days * 86400))
        lastFullAllocatedBytes = currentAllocated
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

    package static func saveAsync(_ journal: CalibrationJournal, to url: URL) {
        writeQueue.async {
            try? write(journal, to: url)
        }
    }

    package static func saveSync(_ journal: CalibrationJournal, to url: URL) throws {
        try writeQueue.sync {
            try write(journal, to: url)
        }
    }

    private static func write(_ journal: CalibrationJournal, to url: URL) throws {
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try JSONEncoder().encode(journal).write(to: url, options: .atomic)
    }
}
