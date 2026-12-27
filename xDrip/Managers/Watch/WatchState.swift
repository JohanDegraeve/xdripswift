//
//  WatchState.swift
//  xdrip
//
//  Created by Paul Plant on 21/2/24.
//  Copyright © 2024 Johan Degraeve. All rights reserved.
//

import Foundation

protocol WatchPayload: Codable {
    var asDictionary: [String: Any]? { get }
}

extension WatchPayload {
    var asDictionary: [String: Any]? {
        guard let data = try? JSONEncoder().encode(self) else { return nil }
        return (try? JSONSerialization.jsonObject(with: data, options: .allowFragments)).flatMap { $0 as? [String: Any] }
    }
}

/// current status data used to manage watch views
struct WatchStatus: WatchPayload, Equatable {
    var generatedAt: Double = Date().timeIntervalSince1970
    var isMgDl: Bool = true
    var urgentLowLimitInMgDl: Double = 60
    var lowLimitInMgDl: Double = 80
    var highLimitInMgDl: Double = 170
    var urgentHighLimitInMgDl: Double = 250
    var highTextFromInMgDl: Double = ConstantsBloodGlucose.highTextFromInMgDl
    var activeSensorDescription: String?
    var phoneBLECollectionPaused: Bool = false
    var sensorAgeInMinutes: Double = 0
    var sensorMaxAgeInMinutes: Double = 0
    var preferSensorCountdown: Bool = false
    var sensorNoiseStateRawValue: Int?
    var isMaster: Bool = true
    var followerDataSourceTypeRawValue: Int = 0
    var followerBackgroundKeepAliveTypeRawValue: Int = 0
    var followerConnectionStatusRawValue: String?
    var timeStampOfLastFollowerConnection: Double?
    var secondsUntilFollowerDisconnectWarning: Int?
    var timeStampOfLastHeartBeat: Double?
    var secondsUntilHeartBeatDisconnectWarning: Int?
    var keepAliveIsDisabled: Bool = false

    var aidStatus: AIDStatus?
    var therapyMetrics: TherapyMetricsSnapshot? = nil
}

/// current BG chart data used to manage watch views
struct WatchBgReadings: WatchPayload, Equatable {
    var generatedAt: Double = Date().timeIntervalSince1970
    var hoursIncluded: Double = 12
    var bgReadingValues: [Double] = []
    var bgReadingDatesAsDouble: [Double] = []
    var slopeOrdinal: Int = 1
    var deltaValueInUserUnit: Double = 0
    var isMgDl: Bool? = nil
}

#if os(iOS)
extension WatchBgReadings {
    static let backgroundReadingSpacing = ConstantsBgSmoothing.fiveMinuteCadenceMinimumTimeBetweenReadingsInMinutes * 60

    // Keep the latest value and space older chart points like a five-minute CGM.
    func backgroundWindow(lookback: TimeInterval) -> Self {
        guard let latest = bgReadingDatesAsDouble.first else { return self }
        var window = self
        window.bgReadingDatesAsDouble = []
        window.bgReadingValues = []
        for (date, value) in zip(bgReadingDatesAsDouble, bgReadingValues) {
            if date < latest - lookback { break }
            if let previous = window.bgReadingDatesAsDouble.last, previous - date < Self.backgroundReadingSpacing { continue }
            window.bgReadingDatesAsDouble.append(date)
            window.bgReadingValues.append(value)
        }
        return window
    }
}
#endif

/// Compact AGP background data for the Watch main chart.
///
/// AGP is generated on iOS because the phone has Core Data access. The Watch only receives
/// minute-of-day percentile points, then maps them locally onto the current chart window.
/// Keeping the payload independent of chart width avoids stale endpoint redraws when the user
/// changes the visible hours.
struct WatchAGP: WatchPayload {
    var generatedAt: Double = Date().timeIntervalSince1970
    var requestID: Double = 0
    var visibleStartDateAsDouble: Double = 0
    var visibleEndDateAsDouble: Double = 0
    var dayCount: Int = 0
    var minuteOfDayValues: [Int] = []
    var p5Values: [Double] = []
    var p25Values: [Double] = []
    var medianValues: [Double] = []
    var p75Values: [Double] = []
    var p95Values: [Double] = []
}
