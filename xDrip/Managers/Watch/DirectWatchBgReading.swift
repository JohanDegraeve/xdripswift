//
//  DirectWatchBgReading.swift
//  xdripswift
//
//  Created by Reinier Nederstigt on 5/12/26.
//  Copyright © 2026 Johan Degraeve. All rights reserved.
//

// Defines the reading payload shared by the Watch archive, WatchConnectivity and iPhone import.

import Foundation

/// The applied history captured at handoff. Its enclosing grant identifies the sensor and collection run.
struct WatchCollectionAdjustment: Codable, Equatable {
    static let version = 1
    let version: Int
    let adjustments: [GlucoseAdjustmentParameters]

    init(adjustments: [GlucoseAdjustmentParameters]) {
        version = Self.version
        self.adjustments = adjustments
    }

    var isValid: Bool {
        version == Self.version && adjustments.allSatisfy(\.isValidForWatch)
            && zip(adjustments, adjustments.dropFirst()).allSatisfy { $0.effectiveFrom < $1.effectiveFrom }
    }

    func result(for reading: DirectWatchBgReading) -> WatchReadingAdjustment {
        guard let adjustment = adjustments.last(where: { $0.effectiveFrom <= reading.timeStamp }) else {
            return WatchReadingAdjustment(adjustedValue: nil, offsetInMgDl: nil)
        }
        return WatchReadingAdjustment(adjustedValue: adjustment.adjustedGlucose(reading.mgDl, boundsToLibreRange: true),
                                      offsetInMgDl: adjustment.offsetInMgDl == 0 ? nil : adjustment.offsetInMgDl)
    }
}

/// A present result with no adjusted value means the Watch evaluated the reading and used its native value.
struct WatchReadingAdjustment: Codable, Equatable {
    let adjustedValue: Double?
    let offsetInMgDl: Double?

    var isValid: Bool {
        guard let adjustedValue else { return offsetInMgDl == nil }
        return (ConstantsCalibrationAlgorithms.minimumBgReadingCalculatedValue...ConstantsCalibrationAlgorithms.maximumBgReadingCalculatedValueLimit)
            .contains(adjustedValue) && (offsetInMgDl.map(ConstantsBgAdjustment.isValidOffset) ?? true)
    }
}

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
    /// Native packet provenance, when the transmitter distinguishes live from historical samples.
    var watchBackfilled: Bool? = nil
    // Older readings stay ungrouped. Backfilled values belong to the session that collected them.
    var collectionSessionId: UUID? = nil
    /// Ownership is recorded per upload service so the phone can continue other destinations.
    var watchNightscoutOwned: Bool? = nil
    var watchDexcomShareOwned: Bool? = nil
    var dexcom: DirectWatchReading? = nil
    var watchAdjustment: WatchReadingAdjustment? = nil
    /// Collected by the automatic handoff, which has other rules than a manual one.
    var isAutomatic: Bool? = nil
    /// Where the Watch sent an automatic reading, for the services whose flag is set. The iPhone can have changed an address since.
    var uploadDestinations: [String]? = nil

    var effectiveGlucoseInMgDl: Double { watchAdjustment?.adjustedValue ?? mgDl }

    /// A queued reading can still be imported after a handoff without describing the current collector.
    func belongsToSingleLinkCollection(_ generation: UUID, physicalSensorSessionID: String) -> Bool {
        collectionSessionId == generation && physicalSensorSessionId == physicalSensorSessionID
    }

    /// Keep the collection ID on both sync paths so the phone can attribute a confirmed reading to its handoff.
    static func encodeSyncBatch(_ readings: some Sequence<Self>) -> Data? {
        let encoder = JSONEncoder()
        encoder.outputFormatting = .sortedKeys
        return try? encoder.encode(Array(readings))
    }

    /// As many as fit in one message: the oldest ones, and in an automatic handoff also the current one, which is the first.
    static func encodeSyncBatch(newestFirst readings: [Self], maximumBytes: Int) -> (count: Int, data: Data)? {
        var batch = readings
        while let data = encodeSyncBatch(batch) {
            guard data.count > maximumBytes, batch.count > 1 else { return (batch.count, data) }
            let count = max(1, batch.count * maximumBytes / data.count - 1)
            batch = batch[0].isAutomatic == true ? [batch[0]] + batch.suffix(count - 1) : batch.suffix(count)
        }
        return nil
    }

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
        if let watchBackfilled { return watchBackfilled }
        guard let watchCollectedAt else { return false }
        return watchCollectedAt.timeIntervalSince(timeStamp) >= ConstantsDirectWatch.minimumWatchBackfillAge
    }

    /// Dexcom's current-reading response can be stale. Show the collection gap unless
    /// the row was explicitly identified as history. Delivery still applies its age rules.
    var isBackfilledInCollectedReadings: Bool {
        watchBackfilled ?? (dexcom == nil && isWatchBackfill)
    }
}

extension DirectWatchBgReading {
    private enum CodingKeys: String, CodingKey {
        case isAutomatic, uploadDestinations
        case id, physicalSensorSessionId, timeStamp, mgDl, overlapWindow, watchCollectedAt, watchBackfilled,
             collectionSessionId, watchNightscoutOwned, watchDexcomShareOwned, dexcom, watchAdjustment
    }

    init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        guard values.contains(.id) else {
            guard let legacy = try DirectWatchReading(from: decoder).asDirectWatchBgReading() else {
                throw DecodingError.dataCorrupted(.init(codingPath: decoder.codingPath, debugDescription: "Invalid Dexcom session"))
            }
            self = legacy
            return
        }
        id = try values.decode(String.self, forKey: .id)
        physicalSensorSessionId = try values.decode(String.self, forKey: .physicalSensorSessionId)
        timeStamp = try values.decode(Date.self, forKey: .timeStamp)
        mgDl = try values.decode(Double.self, forKey: .mgDl)
        overlapWindow = try values.decodeIfPresent(TimeInterval.self, forKey: .overlapWindow)
        watchCollectedAt = try values.decodeIfPresent(Date.self, forKey: .watchCollectedAt)
        watchBackfilled = try values.decodeIfPresent(Bool.self, forKey: .watchBackfilled)
        collectionSessionId = try values.decodeIfPresent(UUID.self, forKey: .collectionSessionId)
        watchNightscoutOwned = try values.decodeIfPresent(Bool.self, forKey: .watchNightscoutOwned)
        watchDexcomShareOwned = try values.decodeIfPresent(Bool.self, forKey: .watchDexcomShareOwned)
        dexcom = try values.decodeIfPresent(DirectWatchReading.self, forKey: .dexcom)
        watchAdjustment = try values.decodeIfPresent(WatchReadingAdjustment.self, forKey: .watchAdjustment)
        isAutomatic = try values.decodeIfPresent(Bool.self, forKey: .isAutomatic)
        uploadDestinations = try values.decodeIfPresent([String].self, forKey: .uploadDestinations)
    }

    func encode(to encoder: Encoder) throws {
        if var legacy = dexcom {
            // Previous iPhone apps and Watch archives use these keys and the same reading ID.
            legacy.collectedAt = watchCollectedAt
            legacy.collectionSessionID = collectionSessionId
            legacy.watchNightscoutOwned = watchNightscoutOwned
            legacy.watchDexcomShareOwned = watchDexcomShareOwned
            try legacy.encode(to: encoder)
        }
        var values = encoder.container(keyedBy: CodingKeys.self)
        try values.encode(id, forKey: .id)
        try values.encode(physicalSensorSessionId, forKey: .physicalSensorSessionId)
        try values.encode(timeStamp, forKey: .timeStamp)
        try values.encode(mgDl, forKey: .mgDl)
        try values.encodeIfPresent(overlapWindow, forKey: .overlapWindow)
        try values.encodeIfPresent(watchCollectedAt, forKey: .watchCollectedAt)
        try values.encodeIfPresent(watchBackfilled, forKey: .watchBackfilled)
        try values.encodeIfPresent(collectionSessionId, forKey: .collectionSessionId)
        try values.encodeIfPresent(watchNightscoutOwned, forKey: .watchNightscoutOwned)
        try values.encodeIfPresent(watchDexcomShareOwned, forKey: .watchDexcomShareOwned)
        try values.encodeIfPresent(dexcom, forKey: .dexcom)
        try values.encodeIfPresent(watchAdjustment, forKey: .watchAdjustment)
        try values.encodeIfPresent(isAutomatic, forKey: .isAutomatic)
        try values.encodeIfPresent(uploadDestinations, forKey: .uploadDestinations)
    }
}
