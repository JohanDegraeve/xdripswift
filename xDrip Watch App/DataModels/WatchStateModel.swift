//
//  WatchStateModel.swift
//  xDrip Watch App
//
//  Created by Paul Plant on 11/2/24.
//  Copyright © 2024 Johan Degraeve. All rights reserved.
//

import Combine
import Foundation
import os
import SwiftUI
import WatchConnectivity
import WidgetKit

/// sensor noise states received from the paired iPhone
private enum WatchSensorNoiseState: Int {
    case collecting = 0
    case low = 1
    case elevated = 2
    case veryHigh = 3
    case extreme = 4
    case flatlineSuspected = 5

    var color: Color {
        switch self {
        case .collecting:
            return .gray
        case .low:
            return .green
        case .elevated:
            return .yellow
        case .veryHigh:
            return .orange
        case .extreme, .flatlineSuspected:
            return .red
        }
    }

    var localizedTitle: String {
        switch self {
        case .collecting:
            return Texts_HomeView.sensorManagementNoiseCollecting
        case .low:
            return Texts_HomeView.sensorManagementNoiseLow
        case .elevated:
            return Texts_HomeView.sensorManagementNoiseElevated
        case .veryHigh:
            return Texts_HomeView.sensorManagementNoiseVeryHigh
        case .extreme:
            return Texts_HomeView.sensorManagementNoiseExtreme
        case .flatlineSuspected:
            return Texts_HomeView.sensorNoiseWarningFlatlineTitle
        }
    }
}

// compact AGP point as received from the iOS app
// this stays as minute-of-day until the Watch maps it onto the visible chart range
private struct WatchAGPProfilePoint {
    let minuteOfDay: Int
    let p5MgDl: Double
    let p25MgDl: Double
    let medianMgDl: Double
    let p75MgDl: Double
    let p95MgDl: Double
}

/// holds, the watch state and allows updates and computed properties/variables to be generated for the different views that use it
/// also used to update the ComplicationSharedUserDefaultsModel in the app group so that the complication can access the data
@MainActor final class WatchStateModel: NSObject, ObservableObject {
    private let log = Logger(subsystem: "xDrip", category: "WatchStateModel")

    /// the Watch Connectivity session
    var session: WCSession
    let directWatchCollector = DirectWatchCollector(
        configuredRadio: DirectWatchDexcomRadio(), singleLinkRadioFactory: DirectWatchLibreRadioFactory.self
    )
    private var directWatchSubscription: AnyCancellable?
    @Published private var pendingHandoffRequest: DirectWatchPolicyControls.HandoffRequest?
    @Published private(set) var handoffInFlight = false


    // set timer to automatically refresh the view
    // https://www.hackingwithswift.com/quick-start/swiftui/how-to-use-a-timer-with-swiftui
    let timer = Timer.publish(every: 2, tolerance: 0.5, on: .main, in: .common).autoconnect()

    var bgReadingValues: [Double] = []
    var bgReadingDates: [Date] = []
    var bgReadingDatesAsDouble: [Double] = []
    private static let phoneChartCacheKey = "watchPhoneGlucoseChart"
    private var waitingDisplayUpdate: (receivedPhoneReadings: Bool, processedUpdate: Bool)?
    private var phoneReadingsGeneratedAt: Double = 0
    private var phoneStatusGeneratedAt: Double = 0
    private var phoneReadings = (dates: [Date](), values: [Double](), slopeOrdinal: 2, deltaValueInUserUnit: 0.0, isMgDl: true)
    private var phoneStatus = (isMgDl: true, low: 80.0, high: 170.0, keepAliveIsDisabled: false, sensorAgeInMinutes: 0.0)
    // AGP points are kept separate from BG readings so the normal main page can stay glucose-only
    // while the second main page renders the same chart with the AGP background enabled
    @Published var agpBackgroundPoints: [GlucoseChartAGPPoint] = []

    // store the compact minute-of-day AGP profile from the iOS app
    // this lets the Watch remap AGP instantly when the chart hours change
    private var agpProfilePoints: [WatchAGPProfilePoint] = []
    private var lastAGPProfileDate: Date?
    private var mappedAGPRange: (start: Date, end: Date, calendar: Calendar, points: [GlucoseChartAGPPoint])?

    // make sure late AGP replies from older requests don't replace newer chart data
    private var latestAGPRequestID: Double = 0

    // keep the latest AGP request if WatchConnectivity is not ready yet
    // this fixes first-load cases where the AGP page appears before the session is reachable
    private var pendingAGPRequestRange: (startDate: Date, endDate: Date)?

    @Published var isMgDl: Bool = true
    @Published var slopeOrdinal: Int = 2
    @Published var deltaValueInUserUnit: Double = 0
    @Published var urgentLowLimitInMgDl: Double = 60
    @Published var lowLimitInMgDl: Double = 80
    @Published var highLimitInMgDl: Double = 170
    @Published var urgentHighLimitInMgDl: Double = 250
    @Published var updatedDate: Date = .now
    @Published var activeSensorDescription: String = ""
    @Published var watchCollectionConfigured = false
    @Published private(set) var watchCollectionViewAvailable = false
    @Published var phoneBLECollectionPaused = false
    // A successful foreground message or probe reply proves a live phone link. When the app
    // opens after an idle period, show Checking during the first exchange instead of Away.
    @Published var lastLivePhoneContactAt: Date = .distantPast {
        didSet { directWatchCollector.recordLivePhoneContact(at: lastLivePhoneContactAt) }
    }
    @Published private(set) var phoneLinkCheckStartedAt: Date?
    private let phoneLinkTimeout = DirectWatchCollectionPolicy.phoneLinkTimeout
    private var lastPhoneLinkProbeLogAt: Date = .distantPast
    private var lastPhoneLinkFailureLogAt: Date = .distantPast
    @Published var sensorAgeInMinutes: Double = 0
    @Published var sensorMaxAgeInMinutes: Double = 14400
    @Published var preferSensorCountdown: Bool = false
    @Published var sensorNoiseStateRawValue: Int?
    @Published var timeStampOfLastFollowerConnection: Date = .now
    @Published var secondsUntilFollowerDisconnectWarning: Int = 60 * 6
    @Published var timeStampOfLastHeartBeat: Date = .now
    @Published var secondsUntilHeartBeatDisconnectWarning: Int = 90
    @Published var isMaster: Bool = true
    @Published var followerDataSourceType: FollowerDataSourceType = .nightscout
    @Published var followerBackgroundKeepAliveType: FollowerBackgroundKeepAliveType = .normal
    @Published var followerConnectionStatusRawValue: String?
    @Published var keepAliveIsDisabled: Bool = false

    @Published var lastUpdatedTextString: String = Texts_WatchApp.requestingData
    @Published var lastUpdatedTimeString: String = ""
    @Published var lastUpdatedTimeAgoString: String = ""
    @Published var requestingDataIconColor: Color = ConstantsAppleWatch.requestingDataIconColorInactive
    @Published var lastComplicationUpdateTimeStamp: Date = .distantPast

    @Published var therapyMetrics: TherapyMetricsSnapshot?
    var resolvedTherapyMetrics: TherapyMetricsSnapshot { therapyMetrics ?? .external(aidStatus) }
    @Published var aidStatus: AIDStatus?

    // we use the following to record when the user has manually requested a state update on each view so that we can trigger the animation on just this view
    // this is to prevent the UI animating "pending animations" when we switch view tabs
    @Published var updateBigNumberViewDate: Date = .now
    @Published var updateMainViewDate: Date = .now

    init(session: WCSession = .default) {
        self.session = session
        super.init()

        watchCollectionConfigured = directWatchCollector.isConfigured
        updateWatchCollectionViewAvailability()
        session.delegate = self
        session.activate()
        directWatchSubscription = directWatchCollector.objectWillChange.sink { [weak self] _ in
            DispatchQueue.main.async {
                self?.updateWatchCollectionViewAvailability()
                self?.updateDisplayOnce()
            }
        }
        // The first background packet after a process restart may only contain one reading.
        let restoredChart = restorePhoneChart()
        applyDirectWatchReadings(updateComplication: !restoredChart || directWatchCollector.activePhysicalSensorSessionId != nil)
    }

    private func restorePhoneChart() -> Bool {
        guard let data = UserDefaults.standard.data(forKey: Self.phoneChartCacheKey),
              let chart = try? JSONDecoder().decode(WatchBgReadings.self, from: data),
              chart.bgReadingDatesAsDouble.count == chart.bgReadingValues.count else { return false }
        let oldest = Date().timeIntervalSince1970 - 12 * 3600
        let count = chart.bgReadingDatesAsDouble.prefix(while: { $0 >= oldest }).count
        guard count > 0 else { return false }

        let isMgDl = chart.isMgDl ?? true
        phoneStatus.isMgDl = isMgDl
        phoneReadings = (chart.bgReadingDatesAsDouble.prefix(count).map { Date(timeIntervalSince1970: $0) },
            Array(chart.bgReadingValues.prefix(count)), chart.slopeOrdinal, chart.deltaValueInUserUnit, isMgDl)
        phoneReadingsGeneratedAt = chart.generatedAt
        return true
    }

    /// Rebuild from phone values and the committed Watch rows for the verified session.
    @discardableResult private func applyDirectWatchReadings(updateComplication: Bool = true) -> Bool {
        let hasWatchSession = directWatchCollector.activePhysicalSensorSessionId != nil
        let watchSettings = hasWatchSession ? directWatchCollector.displaySettings : nil
        let phonePoints = zip(phoneReadings.dates, phoneReadings.values).map { (date: $0.0, value: $0.1, fromWatch: false) }
        var merged = phonePoints
        if hasWatchSession {
            let now = Date()
            let earliest = now.addingTimeInterval(-ConstantsDirectWatch.localReadingRetention)
            let activeLibreCollectionID = directWatchCollector.activeLibreCollectionID
            var watchOwnedBounds: [ClosedRange<Date>] = []
            for reading in directWatchCollector.currentReadings(at: now) where reading.timeStamp > earliest {
                guard let bounds = reading.overlapBounds else { continue }
                if let activeLibreCollectionID, reading.collectionSessionId == activeLibreCollectionID {
                    watchOwnedBounds.append(bounds)
                } else if phonePoints.contains(where: { bounds.contains($0.date) }) {
                    continue
                }
                merged.append((reading.timeStamp, reading.effectiveGlucoseInMgDl, true))
            }
            // After the clock was set back, readings from before can look newer than the current one, also those of a new chart.
            let latestPhoneDate = phoneReadingsGeneratedAt > now.timeIntervalSince1970 + 60 ? directWatchCollector.latestMeasurement(at: now) : now.addingTimeInterval(60)
            merged = merged.filter { point in
                point.date > earliest && (point.fromWatch || point.date <= latestPhoneDate) && (point.fromWatch || !watchOwnedBounds.contains { $0.contains(point.date) })
            }.sorted { $0.date > $1.date }
        }
        let dates = hasWatchSession ? merged.map(\.date) : phoneReadings.dates
        let values = hasWatchSession ? merged.map(\.value) : phoneReadings.values
        let isMgDl = watchSettings?.isMgDl ?? phoneStatus.isMgDl
        let low = watchSettings?.low ?? phoneStatus.low
        let high = watchSettings?.high ?? phoneStatus.high
        let keepAliveIsDisabled = !hasWatchSession && phoneStatus.keepAliveIsDisabled
        var slopeOrdinal = phoneReadings.slopeOrdinal
        var deltaValueInUserUnit = phoneReadings.deltaValueInUserUnit
        let unitsDiffer = isMgDl != phoneReadings.isMgDl
        if let change = DirectWatchGlucoseTrend.newestChange(in: merged, ignoresPhoneTrend: hasWatchSession && unitsDiffer,
                                                               isAutomatic: directWatchCollector.showsAutoHandoff) {
            slopeOrdinal = DirectWatchGlucoseTrend.classify(slopeMgDlPerMinute: change.perMinute).ordinal
            deltaValueInUserUnit = change.delta / (isMgDl ? 1 : 18)
        } else if unitsDiffer {
            deltaValueInUserUnit = isMgDl ? deltaValueInUserUnit.mmolToMgdl() : deltaValueInUserUnit.mgDlToMmol()
        }
        guard dates != bgReadingDates || values != bgReadingValues || isMgDl != self.isMgDl
                || low != lowLimitInMgDl || high != highLimitInMgDl
                || keepAliveIsDisabled != self.keepAliveIsDisabled || slopeOrdinal != self.slopeOrdinal
                || deltaValueInUserUnit != self.deltaValueInUserUnit
                || (!hasWatchSession && sensorAgeInMinutes != phoneStatus.sensorAgeInMinutes) else { return false }
        bgReadingDates = dates
        bgReadingDatesAsDouble = dates.map { $0.timeIntervalSince1970 }
        bgReadingValues = values
        self.isMgDl = isMgDl
        lowLimitInMgDl = low
        highLimitInMgDl = high
        self.keepAliveIsDisabled = keepAliveIsDisabled
        self.slopeOrdinal = slopeOrdinal
        self.deltaValueInUserUnit = deltaValueInUserUnit
        let sensorStart = directWatchCollector.activeSingleLinkSensorStartDate ?? watchSettings?.sensorStartDate
        sensorAgeInMinutes = sensorStart.map { max(0, Date().timeIntervalSince($0) / 60) } ?? phoneStatus.sensorAgeInMinutes
        updateReadingTimeLabels()
        if updateComplication { updateComplicationData() }
        return true
    }

    private func updateReadingTimeLabels() {
        if let date = bgReadingDates.first {
            lastUpdatedTextString = Texts_WatchApp.lastReading + " "
            lastUpdatedTimeString = date.formatted(date: .omitted, time: .shortened)
            lastUpdatedTimeAgoString = date.daysAndHoursAgo(appendAgo: true)
        } else {
            lastUpdatedTextString = Texts_WatchApp.noSensorData
            lastUpdatedTimeString = ""
            lastUpdatedTimeAgoString = ""
        }
    }

    // MARK: - Functions to provide context data to populate the views

    /// the latest BG reading value in the array as a double
    /// - Returns: an optional double with the bg value in mg/dL if it exists
    func bgValueInMgDl() -> Double? {
        return bgReadingValues.isEmpty ? nil : bgReadingValues[0]
    }

    /// returns blood glucose value as a string in the user-defined measurement unit. Will check and display also high, low and error texts as required.
    /// - Returns: a String with the formatted value/unit or error text
    func bgValueStringInUserChosenUnit() -> String {
        if let bgReadingDate = bgReadingDate(), let bgValueInMgDl = bgValueInMgDl(), bgReadingDate > Date().addingTimeInterval(-60 * 20) {
            var returnValue: String

            if bgValueInMgDl >= 400 {
                returnValue = Texts_Common.HIGH
            } else if bgValueInMgDl >= 40 {
                returnValue = bgValueInMgDl.mgDlToMmolAndToString(mgDl: isMgDl)
            } else if bgValueInMgDl > 12 {
                returnValue = Texts_Common.LOW
            } else {
                switch bgValueInMgDl {
                case 0:
                    returnValue = "??0"
                case 1:
                    returnValue = "?SN"
                case 2:
                    returnValue = "??2"
                case 3:
                    returnValue = "?NA"
                case 5:
                    returnValue = "?NC"
                case 6:
                    returnValue = "?CD"
                case 9:
                    returnValue = "?AD"
                case 12:
                    returnValue = "?RF"
                default:
                    returnValue = "???"
                }
            }
            return returnValue
        } else {
            return isMgDl ? "---" : "-.-"
        }
    }

    /// the timestamp of the latest BG reading value in the array
    /// - Returns: an optional date
    func bgReadingDate() -> Date? {
        return bgReadingDates.isEmpty ? nil : bgReadingDates.first
    }

    /// returns the localized string of mg/dL or mmol/L
    /// - Returns: string representation of mg/dL or mmol/L
    func bgUnitString() -> String {
        return isMgDl ? Texts_Common.mgdl : Texts_Common.mmol
    }

    /// Blood glucose color dependant on the user defined limit values and also on if it is a recent value
    /// - Returns: a Color object either red, yellow or green
    func bgTextColor() -> Color {
        if let bgReadingDate = bgReadingDate(), bgReadingDate > Date().addingTimeInterval(-60 * 7), let bgValueInMgDl = bgValueInMgDl() {
            if bgValueInMgDl >= urgentHighLimitInMgDl || bgValueInMgDl <= urgentLowLimitInMgDl {
                return .red
            } else if bgValueInMgDl >= highLimitInMgDl || bgValueInMgDl <= lowLimitInMgDl {
                return .yellow
            } else {
                return .green
            }
        } else {
            return .gray
        }
    }

    /// returns the minutes ago string of the last updated time
    /// check if more than 1 hour has passed. If so, then the amount of text to show would be too much so return the shorter version
    /// - Returns: string representation of last reading time as "x mins ago"
    func lastUpdatedMinsAgoString() -> String {
        if let bgReadingDate = bgReadingDate() {
            let diffComponents = Calendar.current.dateComponents([.hour], from: bgReadingDate, to: Date())

            if let hours = diffComponents.hour, hours >= 1 {
                return bgReadingDate.daysAndHoursAgo(appendAgo: true)
            } else {
                return bgReadingDate.daysAndHoursAgoFull(appendAgo: true)
            }
        } else {
            return "Waiting..."
        }
    }

    /// Color dependant on how long ago the last BG reading was
    /// - Returns: a Color either normal (gray) or yellow/red if the reading was several minutes ago and hasn't been updated
    func lastUpdatedTimeColor() -> Color {
        if let bgReadingDate = bgReadingDate(), bgReadingDate > Date().addingTimeInterval(-60 * 7) {
            return .colorSecondary
        } else if let bgReadingDate = bgReadingDate(), bgReadingDate > Date().addingTimeInterval(-60 * 12) {
            return .yellow
        } else if let bgReadingDate = bgReadingDate(), bgReadingDate > Date().addingTimeInterval(-60 * 22) {
            return .red
        } else {
            return .colorTertiary
        }
    }

    ///  returns a string holding the trend arrow
    /// - Returns: trend arrow string (i.e.  "↑")
    func trendArrow() -> String {
        if let bgReadingDate = bgReadingDate(), bgReadingDate > Date().addingTimeInterval(-60 * 20) {
            switch slopeOrdinal {
            case 7:
                return "\u{2193}\u{2193}" // ↓↓
            case 6:
                return "\u{2193}" // ↓
            case 5:
                return "\u{2198}" // ↘
            case 4:
                return "\u{2192}" // →
            case 3:
                return "\u{2197}" // ↗
            case 2:
                return "\u{2191}" // ↑
            case 1:
                return "\u{2191}\u{2191}" // ↑↑
            default:
                return ""
            }
        } else {
            return ""
        }
    }

    /// convert the optional delta change int (in mg/dL) to a formatted change value in the user chosen unit making sure all zero values are shown as a positive change to follow Nightscout convention
    /// - Returns: a string holding the formatted delta change value (i.e. +0.4 or -6)
    func deltaChangeStringInUserChosenUnit() -> String {
        if let bgReadingDate = bgReadingDate(), bgReadingDate > Date().addingTimeInterval(-60 * 20) {
            let deltaValueAsString = isMgDl ? deltaValueInUserUnit.mgDlToMmolAndToString(mgDl: isMgDl) : deltaValueInUserUnit.mmolToString()

            var deltaSign = ""

            if deltaValueInUserUnit > 0 {
                deltaSign = "+"
            }

            // quickly check "value" and prevent "-0mg/dl" or "-0.0mmol/l" being displayed
            // show unitized zero deltas as +0 or +0.0 as per Nightscout format
            return deltaValueInUserUnit == 0.0 ? (isMgDl ? "+0" : "+0.0") : (deltaSign + deltaValueAsString)
        } else {
            return "-"
        }
    }

    /// function to calculate the sensor progress value and return a text color to be used by the view
    /// - Returns: progress: the % progress between 0 and 1, textColor:
    func activeSensorProgress() -> (progress: Float, textColor: Color) {
        if sensorAgeInMinutes > 0, sensorMaxAgeInMinutes > 0 {
            let sensorTimeLeftInMinutes = sensorMaxAgeInMinutes - sensorAgeInMinutes
            let progress = Float(min(max(preferSensorCountdown ? sensorTimeLeftInMinutes / sensorMaxAgeInMinutes : sensorAgeInMinutes / sensorMaxAgeInMinutes, 0), 1))

            // irrespective of all the above, if the current sensor age is over the max age, then just set everything to the expired colour to make it clear
            if sensorTimeLeftInMinutes < 0 {
                return (preferSensorCountdown ? 0 : 1, ConstantsHomeView.sensorProgressExpiredSwiftUI)
            } else if sensorTimeLeftInMinutes <= ConstantsHomeView.sensorProgressViewUrgentInMinutes {
                return (progress, ConstantsHomeView.sensorProgressViewProgressColorUrgentSwiftUI)
            } else if sensorTimeLeftInMinutes <= ConstantsHomeView.sensorProgressViewWarningInMinutes {
                return (progress, ConstantsHomeView.sensorProgressViewProgressColorWarningSwiftUI)
            } else {
                return (progress, ConstantsHomeView.sensorProgressNormalTextColorSwiftUI)
            }
        } else {
            return (0, ConstantsHomeView.sensorProgressNormalTextColorSwiftUI)
        }
    }

    /// returns either the elapsed or remaining sensor lifetime based upon the user's preference
    /// - Returns: string representation of the sensor lifetime as days and hours
    func activeSensorLifetimeText() -> String {
        let lifetimeInMinutes = preferSensorCountdown ? max(sensorMaxAgeInMinutes - sensorAgeInMinutes, 0) : sensorAgeInMinutes
        return lifetimeInMinutes.minutesToDaysAndHours()
    }

    /// returns the sensor noise indicator color supplied by the paired iPhone
    func sensorNoiseIndicatorColor() -> Color? {
        sensorNoiseState()?.color
    }

    /// returns an accessible description of the current sensor noise state
    func sensorNoiseIndicatorAccessibilityLabel() -> String {
        guard let sensorNoiseState = sensorNoiseState() else { return "" }

        return Texts_HomeView.sensorManagementNoiseTitle + ": " + sensorNoiseState.localizedTitle
    }

    private func sensorNoiseState() -> WatchSensorNoiseState? {
        guard isMaster, let sensorNoiseStateRawValue else { return nil }

        return WatchSensorNoiseState(rawValue: sensorNoiseStateRawValue)
    }

    /// check when the last follower connection was and compare that to the actual time
    /// - Returns: color of the follower connection status indicator
    func followerConnectionIndicatorColor() -> Color {
        if followerDataSourceType == .careLink, let followerConnectionStatusRawValue {
            switch followerConnectionStatusRawValue {
            case "loginRequired", "selectPatient": return .gray
            case "connecting", "noData": return .yellow
            case "active": return .green
            case "stale", "rateLimited": return .orange
            case "error": return .red
            default: break
            }
        }

        if timeStampOfLastFollowerConnection > Date().addingTimeInterval(-Double(secondsUntilFollowerDisconnectWarning)) {
            return .green
        } else {
            if followerBackgroundKeepAliveType != .disabled {
                return .red
            } else {
                // if keep-alive is disabled, then this will never show a constant server connection so just "disable"
                // the indicator when not recent. It would be incorrect to show a red error.
                return .gray
            }
        }
    }

    /// check when the last heartbeat connection was and compare that to the actual time
    /// if no heartbeat, just return the standard gray colour for the keep alive type icon
    func getFollowerBackgroundKeepAliveColor() -> Color {
        if followerBackgroundKeepAliveType == .heartbeat {
            if let timeDifferenceInSeconds = Calendar.current.dateComponents([.second], from: timeStampOfLastHeartBeat, to: Date()).second, timeDifferenceInSeconds > secondsUntilHeartBeatDisconnectWarning {
                return .red
            } else {
                return .green
            }
        } else {
            return .gray
        }
    }

    /// used to return values and colors used by a SwiftUI gauge view
    /// - Returns: minValue/maxValue - used to define the limits of the gauge. nilValue - used if there is currently no data present (basically puts the gauge at the 50% mark). gaugeGradient - the color ranges used
    func gaugeModel() -> (minValue: Double, maxValue: Double, nilValue: Double, gaugeGradient: Gradient) {
        // if no readings are available yet, return a gray gradient
        if bgValueInMgDl() == nil {
            return (0, 1, 0.5, Gradient(colors: [.gray]))
        }

        // now we've got the values, if there is no recent reading, return a gray gradient
        if let bgReadingDate = bgReadingDate(), bgReadingDate < Date().addingTimeInterval(-60 * 7) {
            return (0, 1, 0.5, Gradient(colors: [.gray]))
        }

        var minValue: Double = lowLimitInMgDl
        var maxValue: Double = highLimitInMgDl
        var colorArray = [Color]()

        // let's put the min and max values into values/context that makes sense for the UI we show to the user
        if let bgValueInMgDl = bgValueInMgDl() {
            if bgValueInMgDl >= urgentHighLimitInMgDl {
                maxValue = ConstantsCalibrationAlgorithms.maximumBgReadingCalculatedValue
            } else if bgValueInMgDl >= highLimitInMgDl {
                maxValue = urgentHighLimitInMgDl
            }

            if bgValueInMgDl <= urgentLowLimitInMgDl {
                minValue = ConstantsCalibrationAlgorithms.minimumBgReadingCalculatedValue
            } else if bgValueInMgDl <= lowLimitInMgDl {
                minValue = urgentLowLimitInMgDl
            }
        }

        // calculate a nil value to show on the gauge (as it can't display nil). This should basically just peg the gauge indicator in the middle of the current range
        let nilValue = minValue + ((maxValue - minValue) / 2)

        // this means that there is a recent reading so we can show a colored gauge
        // let's round the min value down to nearest 10 and the max up to nearest 10
        // this is to start creating the gradient ranges
        let minValueRoundedDown = Double(10 * Int(minValue / 10))
        let maxValueRoundedUp = Double(10 * Int(maxValue / 10)) + 10

        // the prevent the gradient changes from being too sharp, we'll reduce the granularity if trying to show a bigger range (such as >200mg/dL)
        let reducedGranularity = (maxValueRoundedUp - minValueRoundedDown) > 200

        // step through the range and append the colors as necessary
        for currentValue in stride(from: minValueRoundedDown, through: maxValueRoundedUp, by: reducedGranularity ? 20 : 10) {
            if currentValue > urgentHighLimitInMgDl || currentValue <= urgentLowLimitInMgDl {
                colorArray.append(.red)
            } else if currentValue > highLimitInMgDl || currentValue <= lowLimitInMgDl {
                colorArray.append(.yellow)
            } else {
                colorArray.append(.green)
            }
        }

        return (minValue, maxValue, nilValue, Gradient(colors: colorArray))
    }

    func aidStatusColor() -> Color? {
        aidStatus?.presentation().color
    }

    /// Use the common AID renderer so this surface inherits the same symbol weight as the app.
    /// Keep a missing symbol absent so checking states do not imply an active loop.
    func aidStatusIconImage() -> AIDStatusSymbolImage? {
        guard let symbol = aidStatus?.presentation().symbol else { return nil }
        return AIDStatusSymbolImage(symbol: symbol)
    }

    func aidStatusIOBString() -> String {
        resolvedTherapyMetrics.iob.formatted(isIOB: true)
    }

    func aidStatusCOBString() -> String {
        resolvedTherapyMetrics.cob.formatted(isIOB: false)
    }

    func aidStatusActivityAgeString() -> String {
        guard let aidStatus, aidStatus.presentation().showsActivityAge else { return "" }
        guard let lastActivityAt = aidStatus.lastActivityAt else { return "-m" }

        let diffComponents = Calendar.current.dateComponents([.hour], from: lastActivityAt, to: Date())

        if let hours = diffComponents.hour, hours < 1 {
            return "\(lastActivityAt.daysAndHoursAgo(appendAgo: false))"
        } else {
            return "-m"
        }
    }

    // MARK: - helper functions not related with the class structure

    /// request a state update from the iOS companion app
    func requestWatchStateUpdate() {
        guard session.activationState == .activated else {
            session.activate()
            return
        }
        // change the text, this must be done in the main thread but only do it if the watch app is reachable
        if session.isReachable {
            DispatchQueue.main.async {
                self.requestingDataIconColor = ConstantsAppleWatch.requestingDataIconColorPending
            }

            requestWatchUpdate(updateType: "status")
            requestWatchUpdate(updateType: "bgReadings")
        }
    }

    func probePhoneLink() {
        // Normal reading refreshes continue while paused. Omit the extra collector heartbeat.
        guard !directWatchCollector.isPaused else { return }
        guard session.activationState == .activated, session.isReachable else {
            requestingDataIconColor = ConstantsAppleWatch.requestingDataIconColorInactive
            if Date().timeIntervalSince(lastPhoneLinkFailureLogAt) >= 30 {
                lastPhoneLinkFailureLogAt = .now
                directWatchCollector.recordPhoneLinkDiagnostic("probe unavailable, activation=\(session.activationState.rawValue), reachable=\(session.isReachable)")
            }
            return
        }
        if !phoneLinkIsLive() {
            requestingDataIconColor = ConstantsAppleWatch.requestingDataIconColorInactive
        }
        let sentAt = Date().timeIntervalSince1970
        if Date().timeIntervalSince(lastPhoneLinkProbeLogAt) >= 30 {
            lastPhoneLinkProbeLogAt = .now
            let age = lastLivePhoneContactAt == .distantPast ? "none" : "\(Int(Date().timeIntervalSince(lastLivePhoneContactAt)))s"
            directWatchCollector.recordPhoneLinkDiagnostic("probe sent, last live reply age=\(age)")
        }
        let payload: [String: Any] = ["directWatchLinkProbe": sentAt]
            .merging(directWatchCollector.collectionControl?.payload ?? [:], uniquingKeysWith: { _, new in new })
            .merging(directWatchCollector.connectionEventPayload, uniquingKeysWith: { _, new in new })
        session.sendMessage(DirectWatchCompatibility.outgoing(payload), replyHandler: { [weak self] response in
            let response = DirectWatchCompatibility.normalized(response)
            guard response["directWatchLinkProbe"] as? Double == sentAt else { return }
            DispatchQueue.main.async {
                guard let self else { return }
                if !self.phoneLinkIsLive() { self.directWatchCollector.recordPhoneLinkDiagnostic("probe reply, live link restored") }
                DirectWatchMessages.processInboundPayload(response, receiveControl: self.directWatchCollector.receiveCollectionControl)
                self.lastLivePhoneContactAt = .now
                self.phoneLinkCheckStartedAt = nil
            }
        }, errorHandler: { [weak self] error in
            DispatchQueue.main.async {
                guard let self else { return }
                self.requestingDataIconColor = ConstantsAppleWatch.requestingDataIconColorInactive
                if Date().timeIntervalSince(self.lastPhoneLinkFailureLogAt) >= 30 {
                    self.lastPhoneLinkFailureLogAt = .now
                    self.directWatchCollector.recordPhoneLinkDiagnostic("probe failed, \(error.localizedDescription)")
                }
            }
        })
    }

    func phoneLinkIsLive(at date: Date = .now) -> Bool {
        date.timeIntervalSince(lastLivePhoneContactAt) < phoneLinkTimeout
    }

    func beginForegroundPhoneLinkCheck() {
        if !phoneLinkIsLive() {
            if phoneLinkCheckStartedAt.map({ Date().timeIntervalSince($0) >= phoneLinkTimeout }) ?? true {
                directWatchCollector.recordPhoneLinkDiagnostic("foreground check started, waiting for live reply")
            }
            phoneLinkCheckStartedAt = .now
        }
    }

    func phoneLinkIsChecking(at date: Date = .now) -> Bool {
        !phoneLinkIsLive(at: date) && phoneLinkCheckStartedAt.map { date.timeIntervalSince($0) < phoneLinkTimeout } == true
    }

    /// request the compact AGP profile used by the Watch main chart background
    func requestAGPBackground(startDate: Date, endDate: Date) {
        // The minute-of-day profile is reusable across tab switches and chart ranges.
        if let lastAGPProfileDate, Date().timeIntervalSince(lastAGPProfileDate) < 15 * 60 { return }

        // always save the latest requested range first
        // if the session isn't ready, we'll retry when activation/reachability changes
        pendingAGPRequestRange = (startDate: startDate, endDate: endDate)

        sendPendingAGPRequestIfPossible()
    }

    private func sendPendingAGPRequestIfPossible() {
        guard let pendingAGPRequestRange else { return }

        // the Watch app can appear before WCSession has finished activating
        // keep the pending range and try again when activation completes
        guard session.activationState == .activated else {
            session.activate()
            return
        }

        // if the phone isn't reachable yet, keep the pending range and retry on reachability change
        guard session.isReachable else { return }

        // tag each request so old phone replies can be ignored
        latestAGPRequestID += 1

        session.sendMessage([
            "requestWatchUpdate": "agp",
            "requestID": latestAGPRequestID,
            "visibleStartDate": pendingAGPRequestRange.startDate.timeIntervalSince1970,
            "visibleEndDate": pendingAGPRequestRange.endDate.timeIntervalSince1970
        ], replyHandler: nil) { [log] error in
            log.error("Error requesting agp: \(error.localizedDescription, privacy: .public)")
        }
    }

    /// Maps the stored daily AGP profile onto the dates currently visible on the Watch chart.
    func agpBackgroundPointsMatching(startDate: Date, endDate: Date) -> [GlucoseChartAGPPoint] {
        let calendar = Calendar.current
        if let mappedAGPRange, mappedAGPRange.start == startDate, mappedAGPRange.end == endDate,
           mappedAGPRange.calendar == calendar {
            return mappedAGPRange.points
        }
        let points = mapAGPProfileToVisibleRange(startDate: startDate, endDate: endDate)
        mappedAGPRange = (startDate, endDate, calendar, points)
        return points
    }

    private func mapAGPProfileToVisibleRange(startDate: Date, endDate: Date) -> [GlucoseChartAGPPoint] {
        guard startDate < endDate, !agpProfilePoints.isEmpty else { return [] }

        let calendar = Calendar.current
        let sortedProfile = agpProfilePoints.sorted { $0.minuteOfDay < $1.minuteOfDay }
        var day = calendar.startOfDay(for: startDate)
        let finalDay = calendar.startOfDay(for: endDate)
        var mappedPoints: [GlucoseChartAGPPoint] = []

        // add interpolated edge points so the AGP bands reach the exact chart start
        if let startBoundaryPoint = agpBoundaryPoint(for: startDate, from: sortedProfile, calendar: calendar) {
            mappedPoints.append(startBoundaryPoint)
        }

        // add every AGP bucket that lands inside the visible chart range
        while day <= finalDay {
            for point in sortedProfile {
                guard let date = calendar.date(byAdding: .minute, value: point.minuteOfDay, to: day),
                      date > startDate,
                      date < endDate else {
                    continue
                }

                mappedPoints.append(GlucoseChartAGPPoint(
                    date: date,
                    p5MgDl: point.p5MgDl,
                    p25MgDl: point.p25MgDl,
                    medianMgDl: point.medianMgDl,
                    p75MgDl: point.p75MgDl,
                    p95MgDl: point.p95MgDl
                ))
            }

            guard let nextDay = calendar.date(byAdding: .day, value: 1, to: day), nextDay > day else {
                break
            }

            day = nextDay
        }

        // add an interpolated edge point so the AGP bands reach the exact chart end
        if let endBoundaryPoint = agpBoundaryPoint(for: endDate, from: sortedProfile, calendar: calendar) {
            mappedPoints.append(endBoundaryPoint)
        }

        return mappedPoints.sorted { $0.date < $1.date }
    }

    private func agpBoundaryPoint(for date: Date, from sortedProfile: [WatchAGPProfilePoint], calendar: Calendar) -> GlucoseChartAGPPoint? {
        guard let firstPoint = sortedProfile.first else { return nil }

        // find where this exact date sits between the surrounding AGP minute-of-day buckets
        // this prevents small gaps at the left and right edges of the chart
        let components = calendar.dateComponents([.hour, .minute, .second], from: date)
        let minuteOfDay = Double((components.hour ?? 0) * 60 + (components.minute ?? 0)) + Double(components.second ?? 0) / 60
        let lowerPoint = sortedProfile.last { Double($0.minuteOfDay) <= minuteOfDay } ?? sortedProfile.last ?? firstPoint
        let upperPoint = sortedProfile.first { Double($0.minuteOfDay) >= minuteOfDay && $0.minuteOfDay != lowerPoint.minuteOfDay } ?? firstPoint
        let lowerMinute = Double(lowerPoint.minuteOfDay)
        let upperMinute = upperPoint.minuteOfDay <= lowerPoint.minuteOfDay ? Double(upperPoint.minuteOfDay + 1440) : Double(upperPoint.minuteOfDay)
        let normalizedMinute = minuteOfDay < lowerMinute ? minuteOfDay + 1440 : minuteOfDay
        let interpolationRange = max(upperMinute - lowerMinute, 1)
        let progress = min(max((normalizedMinute - lowerMinute) / interpolationRange, 0), 1)

        return GlucoseChartAGPPoint(
            date: date,
            p5MgDl: interpolatedAGPValue(from: lowerPoint.p5MgDl, to: upperPoint.p5MgDl, progress: progress),
            p25MgDl: interpolatedAGPValue(from: lowerPoint.p25MgDl, to: upperPoint.p25MgDl, progress: progress),
            medianMgDl: interpolatedAGPValue(from: lowerPoint.medianMgDl, to: upperPoint.medianMgDl, progress: progress),
            p75MgDl: interpolatedAGPValue(from: lowerPoint.p75MgDl, to: upperPoint.p75MgDl, progress: progress),
            p95MgDl: interpolatedAGPValue(from: lowerPoint.p95MgDl, to: upperPoint.p95MgDl, progress: progress)
        )
    }

    private func interpolatedAGPValue(from lowerValue: Double, to upperValue: Double, progress: Double) -> Double {
        lowerValue + (upperValue - lowerValue) * progress
    }

    private func requestWatchUpdate(updateType: String) {
        session.sendMessage(["requestWatchUpdate": updateType, "supportsGlucoseWindows": true], replyHandler: nil) { [weak self] error in
            self?.log.error("Error requesting \(updateType, privacy: .public): \(error.localizedDescription, privacy: .public)")
            DispatchQueue.main.async {
                self?.requestingDataIconColor = ConstantsAppleWatch.requestingDataIconColorInactive
            }
        }
    }

    // MARK: - Private functions used to interact with the WCSession and prepare internal data

    private func processDirectWatchConfiguration(_ dictionary: [String: Any], control: DirectWatchCollectionControl?) {
        guard dictionary["directWatchRevision"] != nil,
              directWatchCollector.receiveConfiguration(dictionary, control: control) else { return }
        phoneBLECollectionPaused = directWatchCollector.phoneBLECollectionPaused
        updateWatchCollectionViewAvailability()
        // The collector also understands older payloads without directWatchConfigured.
        // Derive visibility from its accepted state, rather than duplicating wire defaults here.
        let configured = directWatchCollector.isConfigured
        if configured && !watchCollectionConfigured { beginForegroundPhoneLinkCheck() }
        watchCollectionConfigured = configured
    }

    private func updateWatchCollectionViewAvailability() {
        let available = directWatchCollector.showsCollectionView
        if available != watchCollectionViewAvailable { watchCollectionViewAvailable = available }
    }

    var singleLinkHandoffStatus: DirectWatchSingleLinkPolicy.WatchStatus {
        directWatchCollector.handoffStatus(pending: pendingHandoffRequest)
    }

    var canRequestSingleLinkHandoff: Bool {
        !handoffInFlight && directWatchCollector.canRequestHandoff
            && session.activationState == .activated && session.isReachable
    }

    func requestSingleLinkHandoff(_ tappedRequest: DirectWatchPolicyControls.HandoffRequest) async throws {
        let status = singleLinkHandoffStatus
        guard canRequestSingleLinkHandoff, status.handoffRequest == tappedRequest else {
            throw DirectWatchSingleLinkPolicy.HandoffError.unavailable
        }
        handoffInFlight = true
        defer { handoffInFlight = false }
        try await DirectWatchSingleLinkPolicy.requestHandoffFromWatch(
            standby: directWatchCollector.watchStandby, watchGrant: directWatchCollector.watchGrant,
            canExchange: true, needsRecovery: status.needsRecovery,
            readPending: { self.pendingHandoffRequest }, setPending: { self.pendingHandoffRequest = $0 },
            exchange: { request in
                let message = try DirectWatchMessages.HandoffRequest(request)
                let result = try await withCheckedThrowingContinuation { continuation in
                    session.sendMessage(message.payload, replyHandler: { continuation.resume(returning: message.result(in: $0)) },
                                        errorHandler: { continuation.resume(throwing: $0) })
                }
                discardSupersededHandoff()
                guard pendingHandoffRequest == request else { throw DirectWatchSingleLinkPolicy.HandoffError.unconfirmed }
                return result
            }
        )
    }

    private func discardSupersededHandoff() {
        guard let pendingHandoffRequest,
              DirectWatchPolicyControls.handoffRequest(for: directWatchCollector.watchStandby,
                                                      watchGrant: directWatchCollector.watchGrant,
                                                      pending: pendingHandoffRequest) != pendingHandoffRequest else { return }
        self.pendingHandoffRequest = nil
    }

    private func processWatchPayloadFromDictionary(dictionary: [String: Any]) {
        directWatchCollector.openArchive()
        let dictionary = DirectWatchMessages.processInboundPayload(
            dictionary, receiveControl: directWatchCollector.receiveCollectionControl,
            acknowledgeReadings: directWatchCollector.acknowledgeReadings,
            applyConfiguration: processDirectWatchConfiguration
        )
        directWatchCollector.receiveAutoHandoff(dictionary)
        if let ids = dictionary["directWatchUnacknowledged"] as? [String] {
            directWatchCollector.deferUnacknowledgedReadings(ids)
        }
        if dictionary["directWatchRequestLogs"] as? Bool == true {
            let requestID = dictionary["directWatchLogRequestID"] as? String
            if !directWatchCollector.sendLogs(requestID: requestID), let requestID,
               WCSession.default.activationState == .activated, WCSession.default.isReachable {
                let failure: [String: Any] = ["directWatchLogFailed": true, "directWatchLogRequestID": requestID]
                WCSession.default.sendMessage(DirectWatchCompatibility.outgoing(failure), replyHandler: nil, errorHandler: nil)
            }
        }
        var processedUpdate = false

        if let statusDictionary = dictionary["status"] as? [String: Any] {
            processedUpdate = processStatusFromDictionary(dictionary: statusDictionary)
        }

        let receivedPhoneReadings = (dictionary["bgReadings"] as? [String: Any])
            .map { processBgReadingsFromDictionary(dictionary: $0) } ?? false
        if let readings = dictionary["bgReadings"] as? [String: Any],
           let latest = (readings["bgReadingDatesAsDouble"] as? [Double])?.first {
            log.info("Phone glucose received latest=\(latest, privacy: .public) accepted=\(receivedPhoneReadings, privacy: .public)")
            directWatchCollector.log("Phone glucose received latest=\(latest) accepted=\(receivedPhoneReadings)")
        }

        if let agpDictionary = dictionary["agp"] as? [String: Any] {
            processAGPFromDictionary(dictionary: agpDictionary)
            processedUpdate = true
        }

        updateDisplayOnce(receivedPhoneReadings: receivedPhoneReadings, processedUpdate: processedUpdate)
    }

    /// Hours of messages can arrive at once when the app wakes, and watchOS ends an app that needs too much processor time for them.
    /// Updates the display once, after the messages and changes that already wait.
    private func updateDisplayOnce(receivedPhoneReadings: Bool = false, processedUpdate: Bool = false) {
        let waiting = waitingDisplayUpdate
        waitingDisplayUpdate = (receivedPhoneReadings || waiting?.receivedPhoneReadings == true,
                                processedUpdate || waiting?.processedUpdate == true)
        guard waiting == nil else { return }
        DispatchQueue.main.async {
            guard let update = self.waitingDisplayUpdate else { return }
            self.waitingDisplayUpdate = nil
            let displayChanged = self.applyDirectWatchReadings(updateComplication: false)
            if update.receivedPhoneReadings && !displayChanged { self.updateReadingTimeLabels() }

            if displayChanged || update.receivedPhoneReadings || update.processedUpdate {
                // now process the shared user defaults to get data for the WidgetKit complications
                self.updateComplicationData()
            }
        }
    }

    private func processBgReadingsFromDictionary(dictionary: [String: Any]) -> Bool {
        guard let timestamps = dictionary["bgReadingDatesAsDouble"] as? [Double],
              let readings = dictionary["bgReadingValues"] as? [Double],
              timestamps.count == readings.count,
              let latest = timestamps.first,
              Date(timeIntervalSince1970: latest) > Date(timeIntervalSinceNow: -3600) else { return false }

        let generatedAt = dictionary["generatedAt"] as? Double ?? Date().timeIntervalSince1970
        guard generatedAt.isFinite, generatedAt >= phoneReadingsGeneratedAt else { return false }
        // A delayed short window cannot replace a newer visible reading.
        if dictionary["replaceFrom"] != nil, let current = phoneReadings.dates.first,
           latest < current.timeIntervalSince1970 { return false }

        var dates = timestamps.map { Date(timeIntervalSince1970: $0) }
        var values = readings
        if let replaceFrom = dictionary["replaceFrom"] as? Double {
            let oldest = Date(timeIntervalSinceNow: -12 * 3600)
            for (date, value) in zip(phoneReadings.dates, phoneReadings.values)
                where date >= oldest && date.timeIntervalSince1970 < replaceFrom {
                dates.append(date)
                values.append(value)
            }
        }

        phoneReadings = (dates, values, dictionary["slopeOrdinal"] as? Int ?? 0,
            dictionary["deltaValueInUserUnit"] as? Double ?? 0, phoneStatus.isMgDl)
        phoneReadingsGeneratedAt = generatedAt
        updatedDate = Date(timeIntervalSince1970: generatedAt)

        let chart = WatchBgReadings(generatedAt: generatedAt, bgReadingValues: values,
            bgReadingDatesAsDouble: dates.map { $0.timeIntervalSince1970 },
            slopeOrdinal: phoneReadings.slopeOrdinal, deltaValueInUserUnit: phoneReadings.deltaValueInUserUnit,
            isMgDl: phoneReadings.isMgDl)
        if let data = try? JSONEncoder().encode(chart) {
            UserDefaults.standard.set(data, forKey: Self.phoneChartCacheKey)
        }
        return true
    }

    private func processStatusFromDictionary(dictionary: [String: Any]) -> Bool {
        // transferUserInfo queues every payload while the Watch app is inactive. Ignore old status
        // updates so reopening the app does not replay days of state changes one by one.
        guard let generatedAt = dictionary["generatedAt"] as? Double,
              generatedAt.isFinite, generatedAt >= phoneStatusGeneratedAt,
              Date(timeIntervalSince1970: generatedAt) > Date(timeIntervalSinceNow: -60 * 60) else {
            return false
        }

        phoneStatusGeneratedAt = generatedAt
        phoneStatus = (dictionary["isMgDl"] as? Bool ?? true, dictionary["lowLimitInMgDl"] as? Double ?? 70,
            dictionary["highLimitInMgDl"] as? Double ?? 180, dictionary["keepAliveIsDisabled"] as? Bool ?? false,
            dictionary["sensorAgeInMinutes"] as? Double ?? 0)
        urgentLowLimitInMgDl = dictionary["urgentLowLimitInMgDl"] as? Double ?? 60
        urgentHighLimitInMgDl = dictionary["urgentHighLimitInMgDl"] as? Double ?? 250
        updatedDate = Date(timeIntervalSince1970: generatedAt)
        activeSensorDescription = dictionary["activeSensorDescription"] as? String ?? ""
        // Ordered configuration owns this flag. Older queued status must not override a pause.
        phoneBLECollectionPaused = directWatchCollector.isConfigured
            ? directWatchCollector.phoneBLECollectionPaused
            : (dictionary["phoneBLECollectionPaused"] as? Bool ?? false)
        sensorAgeInMinutes = phoneStatus.sensorAgeInMinutes
        sensorMaxAgeInMinutes = dictionary["sensorMaxAgeInMinutes"] as? Double ?? 0
        preferSensorCountdown = dictionary["preferSensorCountdown"] as? Bool ?? false
        sensorNoiseStateRawValue = dictionary["sensorNoiseStateRawValue"] as? Int
        isMaster = dictionary["isMaster"] as? Bool ?? true
        followerDataSourceType = FollowerDataSourceType(rawValue: dictionary["followerDataSourceTypeRawValue"] as? Int ?? 0) ?? .nightscout
        followerBackgroundKeepAliveType = FollowerBackgroundKeepAliveType(rawValue: dictionary["followerBackgroundKeepAliveTypeRawValue"] as? Int ?? 0) ?? .normal
        followerConnectionStatusRawValue = dictionary["followerConnectionStatusRawValue"] as? String
        timeStampOfLastFollowerConnection = Date(timeIntervalSince1970: dictionary["timeStampOfLastFollowerConnection"] as? Double ?? 0)
        secondsUntilFollowerDisconnectWarning = dictionary["secondsUntilFollowerDisconnectWarning"] as? Int ?? 0
        timeStampOfLastHeartBeat = Date(timeIntervalSince1970: dictionary["timeStampOfLastHeartBeat"] as? Double ?? 0)
        secondsUntilHeartBeatDisconnectWarning = dictionary["secondsUntilHeartBeatDisconnectWarning"] as? Int ?? 0

        therapyMetrics = (dictionary["therapyMetrics"] as? [String: Any]).flatMap { try? JSONSerialization.data(withJSONObject: $0) }.flatMap { try? JSONDecoder().decode(TherapyMetricsSnapshot.self, from: $0) }
        if let aidStatusDictionary = dictionary["aidStatus"] as? [String: Any],
           let data = try? JSONSerialization.data(withJSONObject: aidStatusDictionary),
           let decodedStatus = try? JSONDecoder().decode(AIDStatus.self, from: data) {
            aidStatus = decodedStatus
        } else {
            aidStatus = nil
        }

        return true
    }

    private func processAGPFromDictionary(dictionary: [String: Any]) {
        // the payload is column-based because it's smaller and cheaper to decode on watchOS
        // than sending raw glucose history or nested report objects
        let requestID = dictionary["requestID"] as? Double ?? 0
        let minuteOfDayValues = dictionary["minuteOfDayValues"] as? [Int] ?? []
        let p5Values = dictionary["p5Values"] as? [Double] ?? []
        let p25Values = dictionary["p25Values"] as? [Double] ?? []
        let medianValues = dictionary["medianValues"] as? [Double] ?? []
        let p75Values = dictionary["p75Values"] as? [Double] ?? []
        let p95Values = dictionary["p95Values"] as? [Double] ?? []
        let pointCount = [
            minuteOfDayValues.count,
            p5Values.count,
            p25Values.count,
            medianValues.count,
            p75Values.count,
            p95Values.count
        ].min() ?? 0

        // ignore stale replies if the user has already requested a newer AGP profile
        guard requestID == latestAGPRequestID else {
            return
        }

        // this request has now been answered, even if the profile itself is empty
        pendingAGPRequestRange = nil
        mappedAGPRange = nil
        lastAGPProfileDate = nil

        guard pointCount > 0 else {
            agpProfilePoints = []
            agpBackgroundPoints = []
            return
        }

        // validate the percentile ordering before storing the profile
        // bad ordering can make Swift Charts draw crossing AGP bands
        agpProfilePoints = (0..<pointCount).compactMap { index in
            let p5 = p5Values[index]
            let p25 = p25Values[index]
            let median = medianValues[index]
            let p75 = p75Values[index]
            let p95 = p95Values[index]
            let minuteOfDay = minuteOfDayValues[index]

            guard (0..<1440).contains(minuteOfDay), p5 <= p25, p25 <= median, median <= p75, p75 <= p95 else {
                return nil
            }

            return WatchAGPProfilePoint(
                minuteOfDay: minuteOfDay,
                p5MgDl: p5,
                p25MgDl: p25,
                medianMgDl: median,
                p75MgDl: p75,
                p95MgDl: p95
            )
        }

        if !agpProfilePoints.isEmpty { lastAGPProfileDate = Date() }

        let fallbackEndDate = Date()
        let fallbackStartDate = fallbackEndDate.addingTimeInterval(-12 * 60 * 60)

        // create an initial mapped set immediately so the AGP page can render as soon as the data arrives
        // later chart renders will remap from agpProfilePoints for their own visible range
        agpBackgroundPoints = mapAGPProfileToVisibleRange(
            startDate: bgReadingDates.last ?? fallbackStartDate,
            endDate: bgReadingDates.first ?? fallbackEndDate
        )
    }

    /// once we've process the state update, then save this data to the shared app group so that the complication can read it
    private func updateComplicationData() {
        guard let sharedUserDefaults = UserDefaults(suiteName: Bundle.main.appGroupSuiteName) else { return }

        // Do not leave stale glucose behind the warning when disabled. Complications may remain
        // visible long after watchOS stops receiving updates from the phone.
        let complicationBgReadingValues = keepAliveIsDisabled ? [] : bgReadingValues
        let complicationBgReadingDates = keepAliveIsDisabled ? [] : bgReadingDates
        let complicationSlopeOrdinal = keepAliveIsDisabled ? 0 : slopeOrdinal
        let complicationDeltaValueInUserUnit = keepAliveIsDisabled ? 0 : deltaValueInUserUnit

        let bgReadingDatesAsDouble = complicationBgReadingDates.map { date in
            date.timeIntervalSince1970
        }

        let complicationSharedUserDefaultsModel = ComplicationSharedUserDefaultsModel(bgReadingValues: complicationBgReadingValues, bgReadingDatesAsDouble: bgReadingDatesAsDouble, isMgDl: isMgDl, slopeOrdinal: complicationSlopeOrdinal, deltaValueInUserUnit: complicationDeltaValueInUserUnit, urgentLowLimitInMgDl: urgentLowLimitInMgDl, lowLimitInMgDl: lowLimitInMgDl, highLimitInMgDl: highLimitInMgDl, urgentHighLimitInMgDl: urgentHighLimitInMgDl, keepAliveIsDisabled: keepAliveIsDisabled)

        let key = "complicationSharedUserDefaults.\(Bundle.main.mainAppBundleIdentifier)"
        let encoder = JSONEncoder()
        encoder.outputFormatting = .sortedKeys
        guard let stateData = try? encoder.encode(complicationSharedUserDefaultsModel),
              stateData != sharedUserDefaults.data(forKey: key) else { return }
        sharedUserDefaults.set(stateData, forKey: key)
        if let latest = bgReadingDatesAsDouble.first {
            log.info("Complication snapshot saved latest=\(latest, privacy: .public)")
            directWatchCollector.log("Complication snapshot saved latest=\(latest)")
        }
        WidgetCenter.shared.reloadAllTimelines()

        lastComplicationUpdateTimeStamp = .now
    }
}

// MARK: - WCSession delegate to handle communications

extension WatchStateModel: WCSessionDelegate {
    nonisolated func session(_: WCSession, activationDidCompleteWith activationState: WCSessionActivationState, error _: Error?) {
        // keep Watch state changes on the main queue because WCSession delivers delegate callbacks on a non-main queue
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            guard activationState == .activated else { return }

            DirectWatchMessages.processInboundPayload(
                self.session.receivedApplicationContext, applyConfiguration: self.processDirectWatchConfiguration
            )
            self.directWatchCollector.sync()
            self.requestWatchStateUpdate()
            // if the AGP tab requested data while activation was pending, send it now
            self.sendPendingAGPRequestIfPossible()
        }
    }

    nonisolated func sessionReachabilityDidChange(_: WCSession) {
        DispatchQueue.main.async {
            if !self.session.isReachable {
                self.requestingDataIconColor = ConstantsAppleWatch.requestingDataIconColorInactive
            } else if self.watchCollectionConfigured {
                self.probePhoneLink()
            }
            self.directWatchCollector.sync()
            self.directWatchCollector.meetSensorIfNeeded()
            // retry AGP requests that were made before the phone became reachable
            self.sendPendingAGPRequestIfPossible()
        }
    }

    nonisolated func session(_: WCSession, didReceiveApplicationContext applicationContext: [String: Any]) {
        DispatchQueue.main.async { self.processWatchPayloadFromDictionary(dictionary: applicationContext) }
    }

    nonisolated func session(_ session: WCSession, didFinish userInfoTransfer: WCSessionUserInfoTransfer, error: Error?) {
        guard error == nil, DirectWatchCompatibility.normalized(userInfoTransfer.userInfo)["directWatchReadings"] != nil else { return }
        DispatchQueue.main.async { self.directWatchCollector.queuePendingBatch() }
    }

    nonisolated func session(_ session: WCSession, didFinish fileTransfer: WCSessionFileTransfer, error: Error?) {
        let metadata = DirectWatchCompatibility.normalized(fileTransfer.file.metadata ?? [:])
        guard metadata["directWatchLog"] as? Bool == true else { return }
        try? FileManager.default.removeItem(at: fileTransfer.file.fileURL)
        guard let error else { return }

        let failure = error as NSError
        DispatchQueue.main.async {
            self.directWatchCollector.log("Watch log transfer failed: \(failure.domain) (\(failure.code))")
        }
        guard let requestID = metadata[DirectWatchSettings.logRequestIDKey] as? String,
              session.activationState == .activated else { return }
        session.transferUserInfo(DirectWatchCompatibility.outgoing([
            "directWatchLogFailed": true, DirectWatchSettings.logRequestIDKey: requestID
        ]))
    }

    nonisolated func session(_: WCSession, didReceiveMessageData _: Data) {}

    nonisolated func session(_ session: WCSession, didReceiveMessage message: [String: Any], replyHandler: @escaping ([String: Any]) -> Void) {
        let rawMessage = message
        let message = DirectWatchCompatibility.normalized(message)
        DispatchQueue.main.async {
            if DirectWatchMessages.GrantRequest.isGrantPayload(message) {
                guard let request = DirectWatchMessages.GrantRequest(payload: message) else {
                    replyHandler([:])
                    return
                }
                if request.action == .settings {
                    if self.directWatchCollector.receiveSingleLinkSettings(request.settings, for: request.id) {
                        self.objectWillChange.send()
                    }
                    replyHandler([:])
                    return
                }
                let diagnostic = "Single-link \(request.action.rawValue), grant=\(request.id.generation.uuidString.prefix(8))"
                self.directWatchCollector.log("\(diagnostic), received")
                if request.action == .release || request.action == .revoke {
                    Task { @MainActor in
                        let receipt: DirectWatchPolicyControls.Receipt?
                        if request.action == .revoke {
                            receipt = await self.directWatchCollector.revokeWatchGrant(request.id)
                            if receipt != nil { self.updateWatchCollectionViewAvailability() }
                        } else {
                            receipt = await self.directWatchCollector.releaseWatchGrant(request.id)
                        }
                        self.discardSupersededHandoff()
                        self.objectWillChange.send()
                        self.directWatchCollector.log("\(diagnostic), acknowledged=\(receipt != nil)")
                        replyHandler(request.reply(after: receipt))
                    }
                    return
                }
                if let provisioning = rawMessage[DirectWatchLibre3Profile.credentialMessageKey] as? Data {
                    guard request.action == .ready,
                          self.directWatchCollector.receiveLibre3Provisioning(provisioning, id: request.id, profile: request.profile) else {
                        replyHandler([:])
                        return
                    }
                }
                let receipt = self.directWatchCollector.receiveWatchGrant(
                    request.action, id: request.id, profile: request.profile, settings: request.settings
                )
                if case .started? = receipt {
                    self.lastLivePhoneContactAt = .now
                    self.phoneLinkCheckStartedAt = nil
                }
                if receipt != nil && request.action != .ready {
                    self.discardSupersededHandoff()
                    self.objectWillChange.send()
                }
                if case .started? = receipt, let start = self.directWatchCollector.pendingStart(of: request.id) {
                    Task { @MainActor in
                        let isStarted = await start.value
                        self.directWatchCollector.log("\(diagnostic), acknowledged=\(isStarted), after the automatic handoff")
                        replyHandler(request.reply(after: isStarted ? receipt : nil))
                    }
                    return
                }
                self.directWatchCollector.log("\(diagnostic), acknowledged=\(receipt != nil)")
                replyHandler(request.reply(after: receipt))
            } else if message["directWatchRequestLogs"] as? Bool == true,
               let requestID = message[DirectWatchLogReply.requestIDKey] as? String,
               let offset = message[DirectWatchLogReply.offsetKey] as? Int {
                let reply = self.directWatchCollector.reportLogReply(requestID: requestID, offset: offset)
                replyHandler(DirectWatchCompatibility.outgoing(reply))
            } else if DirectWatchMessages.StandbyRequest.isStandbyPayload(message) {
                guard let request = DirectWatchMessages.StandbyRequest(payload: message) else {
                    replyHandler([:])
                    return
                }
                replyHandler(self.receiveStandby(request))
            } else {
                self.processWatchPayloadFromDictionary(dictionary: message)
                replyHandler([:])
            }
        }
    }

    nonisolated func session(_: WCSession, didReceiveMessage message: [String: Any]) {
        DispatchQueue.main.async {
            self.receiveLivePhoneMessage(message)
        }
    }

    private func receiveLivePhoneMessage(_ message: [String: Any]) {
        if !phoneLinkIsLive() { directWatchCollector.recordPhoneLinkDiagnostic("phone message received, live link restored") }
        lastLivePhoneContactAt = .now
        phoneLinkCheckStartedAt = nil
        processWatchPayloadFromDictionary(dictionary: message)
        flashPhoneCommunicationDot()
    }

    private func flashPhoneCommunicationDot() {
        requestingDataIconColor = ConstantsAppleWatch.requestingDataIconColorActive
        // Hold the dot briefly so quick replies still produce a visible flash.
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) {
            if self.requestingDataIconColor == ConstantsAppleWatch.requestingDataIconColorActive {
                self.requestingDataIconColor = ConstantsAppleWatch.requestingDataIconColorInactive
            }
        }
    }

    private func receiveStandby(_ request: DirectWatchMessages.StandbyRequest) -> [String: Any] {
        let receipt = directWatchCollector.receiveWatchStandby(request.action, id: request.id)
        directWatchCollector.log("Standby request accepted=\(receipt != nil)")
        guard let receipt else { return [:] }
        discardSupersededHandoff()
        updateWatchCollectionViewAvailability()
        var reply = request.reply(after: receipt)
        reply["directWatchLibre3Version"] = 1
        return reply
    }

    nonisolated func session(_: WCSession, didReceiveUserInfo userInfo: [String: Any] = [:]) {
        DispatchQueue.main.async {
            if let request = DirectWatchMessages.StandbyRequest(payload: DirectWatchCompatibility.normalized(userInfo)),
               request.action == .prepare {
                let reply = self.receiveStandby(request)
                if !reply.isEmpty, self.session.activationState == .activated {
                    self.session.transferUserInfo(reply)
                }
                return
            }
            self.processWatchPayloadFromDictionary(dictionary: userInfo)
        }
    }

    #if os(iOS)
    nonisolated func sessionDidBecomeInactive(_: WCSession) {}

    nonisolated func sessionDidDeactivate(_ session: WCSession) {
        session.activate()
    }
    #endif
}
