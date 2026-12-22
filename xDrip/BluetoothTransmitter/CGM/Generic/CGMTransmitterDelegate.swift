import Foundation
import CoreBluetooth

/// to be implemented for anyone who needs to receive information from a specific type of cgm transmitter
protocol CGMTransmitterDelegate:AnyObject {
     
    /// only for transmitters that can detect new sensor
    /// - parameters:
    ///     - detected sensor start time, optional, default nil
    func newSensorDetected(sensorStartDate: Date?)

    /// Gen 2 reports the serial with its estimated start date so reconnects can retain the sensor.
    func libre2Gen2SensorDetected(serialNumber: String, sensorStartDate: Date, restoringReadings: Bool, from transmitter: CGMLibre2Transmitter)
    
    /// only for transmitters that can detect an expired sensor - only used for Firefly (at the time of writing this), but could probably also be used for Libre
    func sensorStopDetected()
    
    /// only for transmitters that can detect missing sensor
    func sensorNotDetected()
    
    /// to pass back transmitter data from cgmtransmitter
    /// - parameters:
    ///     - glucoseData : array of RawGlucoseData, can be empty array, first entry is the youngest
    ///     - transmitterBatteryInfo : needed for battery level alarm
    ///     - sensorAge : only if transmitter can give that info, eg MiaoMiao, otherwise nil
    func cgmTransmitterInfoReceived(glucoseData:inout [GlucoseData], transmitterBatteryInfo:TransmitterBatteryInfo?, sensorAge: TimeInterval?)
    
    #if os(iOS)
    /// Main-queue callbacks for the active G7 session's stored history.
    func dexcomG7StoredReadingDates(from transmitter: CGMG7Transmitter, sensorStartDate: Date, since: Date) -> [Date]?
    func dexcomG7BackfillReceived(_ readings: [GlucoseData], sensorStartDate: Date, from transmitter: CGMG7Transmitter)
    #endif

    /// to pass some text error message, delegate can decide to show to user, log, ...
    func errorOccurred(xDripError: XdripError)

    /// Reports a decoded sensor/transmitter health state without promoting generic BLE errors.
    func sensorHealthEventOccurred(_ event: CGMSensorHealthEvent)

    #if os(iOS)
    /// Reports the decoded result of a sensor-start request.
    /// Dexcom G6/ONE provides this callback. The default implementation does nothing.
    func sensorSessionStartResultReceived(_ result: CGMSensorSessionStartResult)
    #endif

    /// confirms that a validated glucose packet belongs to the matching local sensor session
    /// Dexcom G6/ONE provides this callback. The default implementation does nothing.
    func sensorSessionConfirmed(startDate: Date)

    #if os(iOS)
    /// Reports G6/ONE calibration stages after reconciling the transmitter's session date.
    func dexcomG6CalibrationStateReceived(_ state: DexcomAlgorithmState, sensorStartDate: Date, from transmitter: CGMG5Transmitter)
    #endif
    
}

extension CGMTransmitterDelegate {
    func libre2Gen2SensorDetected(serialNumber: String, sensorStartDate: Date, restoringReadings: Bool, from transmitter: CGMLibre2Transmitter) {
        newSensorDetected(sensorStartDate: sensorStartDate)
    }
    func sensorHealthEventOccurred(_ event: CGMSensorHealthEvent) {}
    #if os(iOS)
    func sensorSessionStartResultReceived(_ result: CGMSensorSessionStartResult) {}
    #endif
    func sensorSessionConfirmed(startDate: Date) {}
    #if os(iOS)
    func dexcomG6CalibrationStateReceived(_ state: DexcomAlgorithmState, sensorStartDate: Date, from transmitter: CGMG5Transmitter) {}
    func dexcomG7StoredReadingDates(from transmitter: CGMG7Transmitter, sensorStartDate: Date, since: Date) -> [Date]? { nil }
    func dexcomG7BackfillReceived(_ readings: [GlucoseData], sensorStartDate: Date, from transmitter: CGMG7Transmitter) {
        var history = readings
        cgmTransmitterInfoReceived(glucoseData: &history, transmitterBatteryInfo: nil, sensorAge: nil)
    }
    #endif
}
