import Foundation

struct DirectWatchBgReading: Codable, Equatable, Identifiable {
    /// Opaque reading ID supplied by the caller.
    let id: String
    let physicalSensorSessionId: String
    let timeStamp: Date
    let mgDl: Double
    /// Optional window in seconds for matching overlapping timestamps.
    let overlapWindow: TimeInterval?
    /// When the Watch obtained this value from the transmitter, independent of phone sync.
    var watchCollectedAt: Date? = nil
    // Older readings stay ungrouped. Backfilled values belong to the session that collected them.
    var collectionSessionId: UUID? = nil
    /// Ownership is recorded per upload service so the phone can continue other destinations.
    var watchNightscoutOwned: Bool? = nil
    var watchDexcomShareOwned: Bool? = nil

    /// Reads the optional lower measurement bound only for rows in the verified session.
    func matchesImportSession(
        _ sessionId: String, latestAllowedMeasurement: Date,
        earliestAllowedMeasurement: @autoclosure () -> Date? = nil
    ) -> Bool {
        guard physicalSensorSessionId == sessionId else { return false }
        if let earliest = earliestAllowedMeasurement() {
            guard timeStamp >= earliest else { return false }
        }
        return timeStamp <= latestAllowedMeasurement && mgDl.isFinite
    }

    /// Inclusive timestamp bounds. An absent window matches the exact timestamp.
    var overlapBounds: ClosedRange<Date>? {
        let window = overlapWindow ?? 0
        guard window.isFinite, window >= 0 else { return nil }
        let lowerBound = timeStamp.addingTimeInterval(-window)
        let upperBound = timeStamp.addingTimeInterval(window)
        guard lowerBound.timeIntervalSinceReferenceDate.isFinite,
              upperBound.timeIntervalSinceReferenceDate.isFinite else { return nil }
        return lowerBound...upperBound
    }

    var isWatchBackfill: Bool {
        guard let watchCollectedAt else { return false }
        return watchCollectedAt.timeIntervalSince(timeStamp) >= ConstantsDirectWatch.minimumWatchBackfillAge
    }
}
