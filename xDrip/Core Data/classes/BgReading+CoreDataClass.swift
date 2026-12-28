import Foundation
import CoreData

public class BgReading: NSManagedObject {

    /// Starts the id of a row that an automatic handoff created. For these rows, `watchNightscoutOwned` and
    /// `watchDexcomShareOwned` only say that the service has the reading, sent by either device.
    static let automaticWatchIDPrefix = "watch-auto:"

    var isAutomaticWatchReading: Bool { id.hasPrefix(Self.automaticWatchIDPrefix) }

    /// Starts the id of the row for this reading. It has the sensor minute, but not the hardware id of the sensor. Nil for others.
    static func automaticWatchIDPrefix(for reading: DirectWatchBgReading) -> String? {
        guard reading.isAutomatic == true else { return nil }
        let minute = reading.id.components(separatedBy: ":").last.flatMap(UInt16.init)
        return automaticWatchIDPrefix + (minute.map { "\($0):" } ?? "")
    }

    /// After a change of the clock, two readings can have the same time. False only when both have a sensor minute, and another one.
    func canBeReading(withIDPrefix prefix: String?) -> Bool {
        guard let prefix, prefix != Self.automaticWatchIDPrefix, isAutomaticWatchReading, id.components(separatedBy: ":").count > 2 else { return true }
        return id.hasPrefix(prefix)
    }

    /// Leaves out what is too close to `taken` or to an earlier reading. The result is oldest first.
    static func spaced<Reading>(_ readings: [Reading], by date: KeyPath<Reading, Date>, taken: [Date], minutesApart: Double) -> [Reading] {
        let taken = taken.sorted()
        var next = 0
        var last = Date.distantPast
        return readings.sorted { $0[keyPath: date] < $1[keyPath: date] }.filter { reading in
            let date = reading[keyPath: date]
            while next < taken.count, taken[next] <= date {
                last = max(last, taken[next])
                next += 1
            }
            guard date.timeIntervalSince(last) >= minutesApart * 60,
                  next == taken.count || taken[next].timeIntervalSince(date) >= minutesApart * 60 else { return false }
            last = date
            return true
        }
    }

    func recordWatchAdjustment(_ adjustment: WatchReadingAdjustment) {
        usesWatchCollectedAdjustment = true
        watchAdjustedValue = adjustment.adjustedValue.map { NSNumber(value: $0) }
        adjustedValue = watchAdjustedValue
    }

    /// The stored source still identifies these readings after the active CGM changes.
    var isLibre2Gen2: Bool { deviceName == CGMTransmitterType.Libre2Gen2.rawValue }

    /// Retain every Watch receipt, including historical collection, for diagnosis.
    /// Only a live collection contributes to the shared-collector icon. Phone delivery
    /// can happen much later and must not turn a live Watch collection into backfill.
    func recordWatchCollection(at receivedAt: Date, collectedAt: Date? = nil, isBackfill: Bool = false,
                               allowsSharedCollection: Bool = true) {
        // A live Watch reading may replace a phone recovery of the same Libre minute.
        // Overlap across a handoff never confirms simultaneous collection.
        if !allowsSharedCollection && !valueIsFromWatch && (isBackfill || phoneCollectedLive?.boolValue != false) { return }
        if watchReceivedAt == nil { watchReceivedAt = receivedAt }
        // Older stores/payloads have no acquisition time. Do not invent one from sync time.
        if let collectedAt, watchCollectedAt == nil { watchCollectedAt = collectedAt }
        if !isBackfill {
            watchCollectedLive = true
            // The phone may have recovered this historical value before an offline
            // Watch delivered its live copy. Arrival order must not change the icon.
            if phoneCollectedLive?.boolValue == false {
                valueIsFromWatch = true
                backfilledAt = nil
            }
        } else if watchCollectedLive == nil {
            watchCollectedLive = false
        }
    }

    /// The caller has matched the same sensor cycle. Historical recovery must never
    /// relabel a run collected using only the Watch as simultaneous phone collection.
    /// A later live packet can still confirm participation, regardless of buffering.
    @discardableResult func recordPhoneCollection(isBackfill: Bool = false) -> Bool {
        guard !isBackfill else { return false }
        let changed = phoneCollectedLive?.boolValue != true || valueIsFromWatch
        phoneCollectedLive = true
        if valueIsFromWatch {
            valueIsFromWatch = false
            backfilledAt = nil
        }
        return changed
    }

    var wasAlsoCollectedByWatch: Bool {
        // Preserve legacy presentation when the old store has no live-path metadata.
        // New rows always record both flags, so backfill cannot imply live collection.
        !valueIsFromWatch && (phoneCollectedLive?.boolValue ?? true)
            && (watchCollectedLive?.boolValue ?? (watchReceivedAt != nil))
    }

    /// creates BgReading with given parameters.
    ///
    /// properties that are not in the parameter list get either value 0 or false (depending on type). id gets new value
    init(timeStamp: Date, sensor: Sensor?, calibration:Calibration?, rawData: Double, deviceName: String?, nsManagedObjectContext: NSManagedObjectContext) {
        let entity = NSEntityDescription.entity(forEntityName: "BgReading", in: nsManagedObjectContext)!
        super.init(entity: entity, insertInto: nsManagedObjectContext)
        self.timeStamp = timeStamp
        self.sensor = sensor
        self.calibration = calibration
        self.rawData = rawData
        self.deviceName = deviceName
        self.backfilledAt = nil
        self.valueIsFromWatch = false
        self.watchReceivedAt = nil
        
        ageAdjustedRawValue = 0
        calibrationFlag = false
        calculatedValue = 0
        calculatedValueSlope = 0
        a = 0
        b = 0
        c = 0
        ra = 0
        rb = 0
        rc = 0 
        adjustedValue = nil
        smoothedValue = nil
        hideSlope = false
        id = UniqueId.createEventId()
    }

    private override init(entity: NSEntityDescription, insertInto context: NSManagedObjectContext?) {
        super.init(entity: entity, insertInto: context)
    }
    
    /// log the contents to a string
    public func log(_ indentation: String) -> String {
        var r:String = "bgreading = "
        r += "\n" + indentation + "timestamp = " + timeStamp.description + "\n"
        r += "\n" + indentation + "uniqueid = " + id
        r += "\n" + indentation + "a = " + a.description
        r += "\n" + indentation + "ageAdjustedRawValue = " + ageAdjustedRawValue.description
        r += "\n" + indentation + "backfilledAt = " + (backfilledAt?.description ?? "nil")
        r += "\n" + indentation + "b = " + b.description
        r += "\n" + indentation + "c = " + c.description
        r += "\n" + indentation + "calculatedValue = " + calculatedValue.description
        r += "\n" + indentation + "adjustedValue = " + (adjustedValue?.description ?? "nil")
        r += "\n" + indentation + "smoothedValue = " + (smoothedValue?.description ?? "nil")
        r += "\n" + indentation + "finalValue = " + finalValue.description
        r += "\n" + indentation + "calculatedValueSlope = " + calculatedValueSlope.description
        if let calibration = calibration {
            r += "\n" + indentation + "calibration = " + calibration.log("      ")
        }
        r += "\n" + indentation + "calibrationFlag = " + calibrationFlag.description
        r += "\n" + indentation + "hideSlope = " + hideSlope.description
        r += "\n" + indentation + "ra = " + ra.description
        r += "\n" + indentation + "rawData = " + rawData.description
        r += "\n" + indentation + "rb = " + rb.description
        r += "\n" + indentation + "rc = " + rc.description
        if let sensor = sensor {
            r += "\n" + indentation + "sensor = " + sensor.log(indentation: "      ")
        }
        return r
    }
    
    /// returns a string with an arrow representation of the slope
    func slopeArrow() -> String {
        let slope_by_minute = calculatedValueSlope * 60000
        if (slope_by_minute <= (-3.5)) {
            return "\u{2193}\u{2193}" // ↓↓
        } else if (slope_by_minute <= (-2)) {
            return "\u{2193}" // ↓
        } else if (slope_by_minute <= (-1)) {
            return "\u{2198}" // ↘
        } else if (slope_by_minute <= (1)) {
            return "\u{2192}" // →
        } else if (slope_by_minute <= (2)) {
            return "\u{2197}" // ↗
        } else if (slope_by_minute <= (3.5)) {
            return "\u{2191}" // ↑
        } else {
            return "\u{2191}\u{2191}" // ↑↑
        }
    }
    
    func slopeOrdinal() -> Int {
        Self.slopeOrdinal(slope: calculatedValueSlope, hidden: hideSlope)
    }

    static func slopeOrdinal(slope: Double, hidden: Bool) -> Int {
        let slope_by_minute = slope * 60000
        var ordinal = 0
        if !hidden {
            if (slope_by_minute <= (-3.5)) {
                ordinal = 7
            } else if (slope_by_minute <= (-2)) {
                ordinal = 6
            } else if (slope_by_minute <= (-1)) {
                ordinal = 5
            } else if (slope_by_minute <= (1)) {
                ordinal = 4
            } else if (slope_by_minute <= (2)) {
                ordinal = 3
            } else if (slope_by_minute <= (3.5)) {
                ordinal = 2
            } else {
                ordinal = 1
            }
        }
        return ordinal
    }
    
    /// creates string with bg value in correct unit or "HIGH" or "LOW", or other like ???
    func unitizedString(unitIsMgDl: Bool) -> String {
        unitizedString(for: finalValue, unitIsMgDl: unitIsMgDl)
    }

    func latestSmoothingChangesDisplayedValue(unitIsMgDl: Bool) -> Bool {
        guard let smoothedValue = latestSmoothedValue else { return false }
        return unitizedString(for: smoothedValue, unitIsMgDl: unitIsMgDl) != unitizedString(for: baselineValue, unitIsMgDl: unitIsMgDl)
    }

    private func unitizedString(for value: Double, unitIsMgDl: Bool) -> String {
        var returnValue: String
        
        if (value >= 400) {
            returnValue = Texts_Common.HIGH
        } else if (value >= 40) {
            returnValue = value.mgDlToMmolAndToString(mgDl: unitIsMgDl)
        } else if (value > 12) {
            returnValue = Texts_Common.LOW
        } else {
            switch(value) {
            case 0:
                returnValue = "??0"
                break
            case 1:
                returnValue = "?SN"
                break
            case 2:
                returnValue = "??2"
                break
            case 3:
                returnValue = "?NA"
                break
            case 5:
                returnValue = "?NC"
                break
            case 6:
                returnValue = "?CD"
                break
            case 9:
                returnValue = "?AD"
                break
            case 12:
                returnValue = "?RF"
                break
            default:
                returnValue = "???"
                break
            }
        }
        return returnValue
    }
    
    /// creates string with difference from previous reading and also unit
    func unitizedDeltaString(previousBgReading: BgReading?, showUnit: Bool, highGranularity: Bool, mgDl: Bool) -> String {
        
        guard let previousBgReading = previousBgReading else {
            return "???"
        }
        
        if timeStamp.timeIntervalSince(previousBgReading.timeStamp) > Double(ConstantsBGGraphBuilder.maxSlopeInMinutes * 60) {
            // don't show delta if there are not enough values or the values are more than 20 mintes apart
            return "???"
        }

        var previousValueInUserUnit = previousBgReading.finalValue.mgDlToMmol(mgDl: mgDl)
        var actualValueInUserUnit = finalValue.mgDlToMmol(mgDl: mgDl)
        
        // if the values are in mmol/L, then round them to the nearest decimal point in order to get the same precision out of the next operation
        if !mgDl {
            previousValueInUserUnit = (previousValueInUserUnit * 10).rounded() / 10
            actualValueInUserUnit = (actualValueInUserUnit * 10).rounded() / 10
        }
        
        let deltaValueInUserUnit = actualValueInUserUnit - previousValueInUserUnit
        
        // a delta > 100mg/dL will not happen with real BG values -> problematic sensor data
        if abs(deltaValueInUserUnit.mmolToMgdl(mgDl: mgDl)) > 100 {
            return "ERR"
        }
        
        // let's carefully convert the delta value into a string
        // if in mmol/L, then use a different function to keep everything aligned
        let deltaValueAsString = mgDl ? deltaValueInUserUnit.mgDlToMmolAndToString(mgDl: mgDl) : deltaValueInUserUnit.mmolToString()
        
        var deltaSign: String = ""
        
        if deltaValueInUserUnit > 0 {
            deltaSign = "+"
        }
        
        // quickly check "value" and prevent "-0mg/dl" or "-0.0mmol/l" being displayed
        // show unitized zero deltas as +0 or +0.0 as per Nightscout format
        if deltaValueInUserUnit == 0.0 {
            return (mgDl ? "+0" : "+0.0") + (showUnit ? (" " + (mgDl ? Texts_Common.mgdl : Texts_Common.mmol)) : "")
        } else {
            return deltaSign + deltaValueAsString + (showUnit ? (" " + (mgDl ? Texts_Common.mgdl : Texts_Common.mmol)) : "")
        }
    }
    
    func currentSlope(previousBgReading: BgReading?) -> Double {
        
        if let previousBgReading = previousBgReading {
            let (slope,_) = calculateSlope(lastBgReading: previousBgReading)
            return slope
        } else {
            return 0.0
        }

    }
    
    /// Return the BgRange description/type of the current BgReading value based on the configured objectives
    func bgRangeDescription() -> BgRangeDescription {
        
        // Prepare the bgReading value
        let bgValue = self.finalValue.mgDlToMmol(mgDl: UserDefaults.standard.bloodGlucoseUnitIsMgDl)
        
        if (bgValue >= UserDefaults.standard.urgentHighMarkValueInUserChosenUnit
            || bgValue <= UserDefaults.standard.urgentLowMarkValueInUserChosenUnit){
            // BG is higher than urgentHigh or lower than urgentLow objectives
            return BgRangeDescription.urgent
        }
        
        if (bgValue >= UserDefaults.standard.highMarkValueInUserChosenUnit
            || bgValue <= UserDefaults.standard.lowMarkValueInUserChosenUnit){
            // BG is between urgentHigh/high and low/urgentLow objectives
            return BgRangeDescription.notUrgent
        }
        
        // BG is not high or low so considered "in range"
        return BgRangeDescription.inRange
    }
    
    /// calculates the trend using the nearest older reading with enough elapsed time
    ///
    /// very close readings can have a small glucose difference which becomes an extreme
    /// per-minute slope. Using at least four minutes keeps the arrow based on trend over time.
    func calculateSlope(lastBgReadings: [BgReading]) -> (Double, Bool) {
        let minimumTimeInterval = TimeInterval(minutes: Double(ConstantsBGGraphBuilder.minSlopeInMinutes))

        guard let lastBgReading = lastBgReadings
            .filter({ timeStamp.timeIntervalSince($0.timeStamp) >= minimumTimeInterval })
            .min(by: { timeStamp.timeIntervalSince($0.timeStamp) < timeStamp.timeIntervalSince($1.timeStamp) }) else {
            return (0, true)
        }

        return calculateSlope(lastBgReading: lastBgReading)
    }

    /// taken over form xdripplus
    ///
    /// - parameters:
    ///     - currentBgReading : reading for which slope is calculated
    ///     - lastBgReading : last reading result of call to BgReadings.getLatestBgReadings(1, sensor) sensor the current sensor and ignore calculatedValue and ignoreRawData both set to false
    /// - returns:
    ///     - calculated slope and hideSlope
    func calculateSlope(lastBgReading:BgReading) -> (Double, Bool) {
        return Self.slope(currentValue: finalValue, currentDate: timeStamp, previousValue: lastBgReading.finalValue, previousDate: lastBgReading.timeStamp)
    }

    var finalValue: Double {
        latestSmoothedValue ?? historicalValue
    }

    var latestSmoothedValue: Double? {
        latestSmoothingState?.smoothedValue
    }

    private var latestSmoothingState: LatestReadingSmoothing.LiveState? {
        guard let state = LatestReadingSmoothing.liveState, state.readingID == id else { return nil }
        return state
    }

    var baselineValue: Double {
        adjustedValue?.doubleValue ?? calculatedValue
    }

    /// Historical exports exclude smoothing of the current reading.
    var historicalValue: Double {
        smoothedValue?.doubleValue ?? baselineValue
    }

    static func slope(currentValue: Double, currentDate: Date, previousValue: Double, previousDate: Date) -> (Double, Bool) {
        let interval = currentDate.timeIntervalSince(previousDate)
        guard interval >= .minutes(Double(ConstantsBGGraphBuilder.minSlopeInMinutes)),
              interval <= .minutes(Double(ConstantsBGGraphBuilder.maxSlopeInMinutes)) else { return (0, true) }
        return ((currentValue - previousValue) / (interval * 1000), false)
    }

    
    /// slopeName for upload to Nightscout
    public var slopeName:String {
        Self.slopeName(slope: calculatedValueSlope, hidden: hideSlope)
    }

    static func slopeName(slope: Double, hidden: Bool) -> String {
        let slope_by_minute = slope * 60000
        var arrow = "NONE"
        if (slope_by_minute <= (-3.5)) {
            arrow = "DoubleDown" // ↓↓
        } else if (slope_by_minute <= (-2)) {
            arrow = "SingleDown" // ↓
        } else if (slope_by_minute <= (-1)) {
            arrow = "FortyFiveDown" // ↘
        } else if (slope_by_minute <= (1)) {
            arrow = "Flat" // →
        } else if (slope_by_minute <= (2)) {
            arrow = "FortyFiveUp" // ↗
        } else if (slope_by_minute <= (3.5)) {
            arrow = "SingleUp" // ↑
        } else if (slope_by_minute <= (40)) {
            arrow = "DoubleUp" // ↑↑
        }
        
        if hidden {
            arrow = "NOT COMPUTABLE"
        }
        return arrow
    }
}

// MARK: - SNAPSHOT STRUCT

/// Thread/Queue-safe snapshot of a BgReading (detached from Core Data)
public struct BgReadingSnapshot: Sendable, Hashable {
    public let timeStamp: Date
    public let calculatedValue: Double
    public let rawData: Double
    public let finalValue: Double
    public let adjustedValue: Double?
    public let smoothedValue: Double?

    var historicalValue: Double {
        smoothedValue ?? adjustedValue ?? calculatedValue
    }

    var displayedSmoothedValue: Double? {
        // The snapshot's final value also includes any smoothing applied to the live reading.
        finalValue != historicalValue ? finalValue : smoothedValue
    }

    public let backfilledAt: Date?
    public let valueIsFromWatch: Bool
    public let watchReceivedAt: Date?
    public let wasAlsoCollectedByWatch: Bool
    public let calculatedValueSlope: Double
    public let hideSlope: Bool
    public let id: String
    public let deviceName: String?
    var isLibre2Gen2: Bool { deviceName == CGMTransmitterType.Libre2Gen2.rawValue }
    var isAutomaticWatchReading: Bool { id.hasPrefix(BgReading.automaticWatchIDPrefix) }
    public let calibrationSnapshot: CalibrationSnapshot?
    public let sensorID: String?
    public let objectID: NSManagedObjectID

    public func slopeArrow() -> String {
        let slopeByMinute = calculatedValueSlope * 60000
        
        if slopeByMinute <= (-3.5) {
            return "\u{2193}\u{2193}"
        } else if slopeByMinute <= (-2) {
            return "\u{2193}"
        } else if slopeByMinute <= (-1) {
            return "\u{2198}"
        } else if slopeByMinute <= 1 {
            return "\u{2192}"
        } else if slopeByMinute <= 2 {
            return "\u{2197}"
        } else if slopeByMinute <= 3.5 {
            return "\u{2191}"
        } else {
            return "\u{2191}\u{2191}"
        }
    }

    public func slopeOrdinal() -> Int {
        var ordinal = 0
        let slopeByMinute = calculatedValueSlope * 60000

        if !hideSlope {
            if slopeByMinute <= (-3.5) {
                ordinal = 7
            } else if slopeByMinute <= (-2) {
                ordinal = 6
            } else if slopeByMinute <= (-1) {
                ordinal = 5
            } else if slopeByMinute <= 1 {
                ordinal = 4
            } else if slopeByMinute <= 2 {
                ordinal = 3
            } else if slopeByMinute <= 3.5 {
                ordinal = 2
            } else {
                ordinal = 1
            }
        }

        return ordinal
    }
    
    func bgRangeDescription() -> BgRangeDescription {
        let bgValue = finalValue.mgDlToMmol(mgDl: UserDefaults.standard.bloodGlucoseUnitIsMgDl)
        
        if (bgValue >= UserDefaults.standard.urgentHighMarkValueInUserChosenUnit
            || bgValue <= UserDefaults.standard.urgentLowMarkValueInUserChosenUnit) {
            return .urgent
        }
        
        if (bgValue >= UserDefaults.standard.highMarkValueInUserChosenUnit
            || bgValue <= UserDefaults.standard.lowMarkValueInUserChosenUnit) {
            return .notUrgent
        }
        
        return .inRange
    }
}

public struct CalibrationSnapshot: Sendable, Hashable {
    public let id: String
    public let timeStamp: Date
    public let slope: Double
    public let intercept: Double
    public let bg: Double
    public let rawValue: Double
}
