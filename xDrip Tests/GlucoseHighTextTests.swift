//
//  GlucoseHighTextTests.swift
//  xdripTests
//

import XCTest
@testable import xdrip

/// "HIGH" replaces a glucose value only where the sensor can not report the value. A Dexcom reports
/// up to 400 mg/dl, a Libre up to 500 mg/dl.
final class GlucoseHighTextTests: XCTestCase {
    private var defaults: UserDefaults!
    private let suiteName = "GlucoseHighTextTests"
    private var coreDataManager: CoreDataManager!

    override func setUp() {
        super.setUp()
        defaults = UserDefaults(suiteName: suiteName)
        defaults.removePersistentDomain(forName: suiteName)
        coreDataManager = CoreDataManager(inMemoryModelName: ConstantsCoreData.modelName)
    }

    override func tearDown() {
        defaults.removePersistentDomain(forName: suiteName)
        defaults = nil
        coreDataManager = nil
        super.tearDown()
    }

    // MARK: - the sensor type

    func testOnlyALibreReportsAbove400() {
        XCTAssertEqual(CGMSensorType.Libre.highTextFromInMgDl, 501)

        for sensorType in CGMSensorType.allCases where sensorType != .Libre {
            XCTAssertEqual(sensorType.highTextFromInMgDl, 400, sensorType.rawValue)
        }
    }

    func testMasterUsesTheSensorTypeOfItsTransmitter() {
        defaults.isMaster = true
        XCTAssertNil(defaults.activeSensorType)
        XCTAssertEqual(defaults.activeHighTextFromInMgDl, 400)

        for transmitterType in CGMTransmitterType.allCases {
            defaults.cgmTransmitterTypeAsString = transmitterType.rawValue

            XCTAssertEqual(defaults.activeSensorType, transmitterType.sensorType(), transmitterType.rawValue)
            XCTAssertEqual(defaults.activeHighTextFromInMgDl, transmitterType.sensorType() == .Libre ? 501 : 400, transmitterType.rawValue)
        }
    }

    func testFollowerUsesTheSensorTypeOfItsSource() {
        let sensorTypes: [FollowerDataSourceType: CGMSensorType?] = [
            .nightscout: nil, .libreLinkUp: .Libre, .libreLinkUpRussia: .Libre, .dexcomShare: .Dexcom,
            .medtrumEasyView: .Medtrum, .calendar: nil, .careLink: nil
        ]
        XCTAssertEqual(sensorTypes.count, FollowerDataSourceType.allCases.count)

        defaults.isMaster = false
        // the transmitter type stays stored when the user changes to follower
        defaults.cgmTransmitterTypeAsString = CGMTransmitterType.Libre2.rawValue

        for (followerDataSourceType, sensorType) in sensorTypes {
            defaults.followerDataSourceType = followerDataSourceType

            XCTAssertEqual(defaults.activeSensorType, sensorType, followerDataSourceType.description)
            XCTAssertEqual(defaults.activeHighTextFromInMgDl, sensorType == .Libre ? 501 : 400, followerDataSourceType.description)
        }
    }

    func testNightscoutFollowerUsesTheSensorTypeReceivedFromNightscout() {
        defaults.isMaster = false
        defaults.followerDataSourceType = .nightscout
        XCTAssertNil(defaults.nightscoutFollowerSensorType)

        defaults.nightscoutFollowerSensorType = .Libre
        XCTAssertEqual(defaults.nightscoutFollowerSensorType, .Libre)
        XCTAssertEqual(defaults.activeSensorType, .Libre)
        XCTAssertEqual(defaults.activeHighTextFromInMgDl, 501)

        defaults.nightscoutFollowerSensorType = nil
        XCTAssertNil(defaults.activeSensorType)
        XCTAssertEqual(defaults.activeHighTextFromInMgDl, 400)
    }

    func testSensorTypeReceivedFromNightscoutIsNotUsedForAnotherSource() {
        defaults.nightscoutFollowerSensorType = .Libre

        defaults.isMaster = false
        defaults.followerDataSourceType = .dexcomShare
        XCTAssertEqual(defaults.activeSensorType, .Dexcom)

        defaults.isMaster = true
        XCTAssertNil(defaults.activeSensorType)
    }

    // MARK: - through Nightscout

    func testReadingUploadedToNightscoutNamesTheSensorType() {
        let bgReading = reading(470)

        let entry = bgReading.dictionaryRepresentationForNightscoutUpload(sensorType: .Libre)
        XCTAssertEqual(entry["sensorType"] as? String, "Libre")
        XCTAssertEqual(entry["sgv"] as? Int, 470)

        XCTAssertNil(bgReading.dictionaryRepresentationForNightscoutUpload(sensorType: nil)["sensorType"])
    }

    func testFollowerReadsTheSensorTypeFromANightscoutEntry() throws {
        let uploaded = reading(470).dictionaryRepresentationForNightscoutUpload(sensorType: .Libre)
        var entry = try XCTUnwrap(JSONSerialization.jsonObject(with: JSONSerialization.data(withJSONObject: uploaded)) as? [String: Any])

        let followerBgReading = try XCTUnwrap(FollowerBgReading(json: entry))
        XCTAssertEqual(followerBgReading.sgv, 470)
        XCTAssertEqual(followerBgReading.sensorType, .Libre)

        // an uploader that knows a sensor type that this version doesn't know
        entry["sensorType"] = "Other"
        XCTAssertNil(try XCTUnwrap(FollowerBgReading(json: entry)).sensorType)

        // an uploader that doesn't name the sensor type
        entry.removeValue(forKey: "sensorType")
        XCTAssertNil(try XCTUnwrap(FollowerBgReading(json: entry)).sensorType)

        XCTAssertNil(FollowerBgReading(timeStamp: Date(), sgv: 470).sensorType)
    }

    // MARK: - the value or HIGH

    func testReadingOfALibreIsShownUpTo500() {
        XCTAssertEqual(reading(450).unitizedString(unitIsMgDl: true, highTextFromInMgDl: 501), "450")
        XCTAssertEqual(reading(450).unitizedString(unitIsMgDl: false, highTextFromInMgDl: 501), "25.0")
        XCTAssertEqual(reading(500).unitizedString(unitIsMgDl: true, highTextFromInMgDl: 501), "500")
        XCTAssertEqual(reading(501).unitizedString(unitIsMgDl: true, highTextFromInMgDl: 501), Texts_Common.HIGH)
        XCTAssertEqual(reading(600).unitizedString(unitIsMgDl: false, highTextFromInMgDl: 501), Texts_Common.HIGH)
    }

    func testReadingOfAnotherSensorIsHighFrom400() {
        XCTAssertEqual(reading(399).unitizedString(unitIsMgDl: true, highTextFromInMgDl: 400), "399")
        XCTAssertEqual(reading(400).unitizedString(unitIsMgDl: true, highTextFromInMgDl: 400), Texts_Common.HIGH)
        XCTAssertEqual(reading(450).unitizedString(unitIsMgDl: false, highTextFromInMgDl: 400), Texts_Common.HIGH)
    }

    func testLowTextDoesNotDependOnTheSensor() {
        for highTextFromInMgDl in [400.0, 501.0] {
            XCTAssertEqual(reading(39).unitizedString(unitIsMgDl: true, highTextFromInMgDl: highTextFromInMgDl), Texts_Common.LOW)
            XCTAssertEqual(reading(40).unitizedString(unitIsMgDl: true, highTextFromInMgDl: highTextFromInMgDl), "40")
        }
    }

    // MARK: - the other targets

    func testLiveActivityShowsTheValueUpToTheValueItReceives() throws {
        var state = XDripWidgetAttributes.ContentState(
            bgReadingValues: [450], bgReadingDates: [Date()], isMgDl: true,
            slopeOrdinal: 0, deltaValueInUserUnit: nil,
            urgentLowLimitInMgDl: 55, lowLimitInMgDl: 70,
            highLimitInMgDl: 180, urgentHighLimitInMgDl: 250,
            liveActivityType: .normal, aidStatus: nil
        )
        XCTAssertEqual(state.bgValueStringInUserChosenUnit(), Texts_Common.HIGH)

        state.highTextFromInMgDl = 501
        let decoded = try JSONDecoder().decode(XDripWidgetAttributes.ContentState.self, from: JSONEncoder().encode(state))
        XCTAssertEqual(decoded.bgValueStringInUserChosenUnit(), "450")

        // an activity that was started before the value existed
        var json = try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(state)) as? [String: Any])
        json.removeValue(forKey: "highTextFromInMgDl")
        let older = try JSONDecoder().decode(XDripWidgetAttributes.ContentState.self, from: JSONSerialization.data(withJSONObject: json))
        XCTAssertEqual(older.bgValueStringInUserChosenUnit(), Texts_Common.HIGH)
    }

    func testWidgetPayloadCarriesTheValue() throws {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        var model = WidgetSharedUserDefaultsModel(bgReadingValues: [450], bgReadingDatesAsDouble: [now.timeIntervalSince1970],
            isMgDl: true, slopeOrdinal: 4, deltaValueInUserUnit: 0, urgentLowLimitInMgDl: 55,
            lowLimitInMgDl: 70, highLimitInMgDl: 180, urgentHighLimitInMgDl: 250,
            dataSourceDescription: "Libre 2", aidStatus: nil, allowStandByHighContrast: false, forceStandByBigNumbers: false)
        var cache = CompanionPublicationCache<WidgetSharedUserDefaultsModel>()
        cache.record(model, at: now, refreshDates: [])

        // widget data that was stored before the value existed
        let older = try JSONDecoder().decode(WidgetSharedUserDefaultsModel.self, from: JSONEncoder().encode(model))
        XCTAssertNil(older.highTextFromInMgDl)

        model.highTextFromInMgDl = 501
        XCTAssertTrue(cache.shouldPublish(model, at: now))
        let decoded = try JSONDecoder().decode(WidgetSharedUserDefaultsModel.self, from: JSONEncoder().encode(model))
        XCTAssertEqual(decoded.highTextFromInMgDl, 501)
    }

    func testWatchStatusCarriesTheValue() {
        var status = WatchStatus()
        XCTAssertEqual(status.asDictionary?["highTextFromInMgDl"] as? Double, 400)

        status.highTextFromInMgDl = 501
        XCTAssertEqual(status.asDictionary?["highTextFromInMgDl"] as? Double, 501)
    }

    func testComplicationPayloadCarriesTheValue() throws {
        var model = ComplicationSharedUserDefaultsModel(bgReadingValues: [450], bgReadingDatesAsDouble: [1_800_000_000],
            isMgDl: true, slopeOrdinal: 4, deltaValueInUserUnit: 0, urgentLowLimitInMgDl: 55, lowLimitInMgDl: 70,
            highLimitInMgDl: 180, urgentHighLimitInMgDl: 250, keepAliveIsDisabled: false)

        // complication data that was stored before the value existed
        let older = try JSONDecoder().decode(ComplicationSharedUserDefaultsModel.self, from: JSONEncoder().encode(model))
        XCTAssertNil(older.highTextFromInMgDl)

        model.highTextFromInMgDl = 501
        let decoded = try JSONDecoder().decode(ComplicationSharedUserDefaultsModel.self, from: JSONEncoder().encode(model))
        XCTAssertEqual(decoded.highTextFromInMgDl, 501)
    }

    func testAlertNotificationCarriesTheValue() {
        var alertNotificationDictionary = AlertNotificationDictionary()
        XCTAssertNil(alertNotificationDictionary.asDictionary?["highTextFromInMgDl"])

        alertNotificationDictionary.highTextFromInMgDl = 501
        XCTAssertEqual(alertNotificationDictionary.asDictionary?["highTextFromInMgDl"] as? Double, 501)
    }

    // MARK: - the xDrip algorithm

    func testLibreCalibratorsKeepAReadingAbove400() {
        for calibrator in [Libre1Calibrator(), Libre1NonFixedSlopeCalibrator()] as [Calibrator] {
            XCTAssertEqual(calculatedValue(calibrator: calibrator, rawData: 470_000), 470, accuracy: 0.001, calibrator.description())
            XCTAssertEqual(calculatedValue(calibrator: calibrator, rawData: 399_000), 399, accuracy: 0.001, calibrator.description())
            XCTAssertEqual(calculatedValue(calibrator: calibrator, rawData: 700_000), 600, accuracy: 0.001, calibrator.description())
        }
    }

    func testDexcomCalibratorStopsAt400() {
        XCTAssertEqual(calculatedValue(calibrator: DexcomCalibrator(), rawData: 470_000), 400, accuracy: 0.001)
    }

    // MARK: - private helper functions

    private func reading(_ value: Double) -> BgReading {
        let bgReading = BgReading(timeStamp: Date(), sensor: nil, calibration: nil, rawData: value, deviceName: nil, nsManagedObjectContext: coreDataManager.mainManagedObjectContext)
        bgReading.calculatedValue = value
        return bgReading
    }

    /// the value that the calibrator stores for a new reading, with a calibration that leaves the raw value as it is
    private func calculatedValue(calibrator: Calibrator, rawData: Double) -> Double {
        let context = coreDataManager.mainManagedObjectContext
        let now = Date()
        // older than the period in which the raw value of a Dexcom sensor is adjusted for the age of the sensor
        let sensor = Sensor(startDate: now.addingTimeInterval(-10 * 24 * 3600), nsManagedObjectContext: context)
        let calibration = Calibration(timeStamp: now.addingTimeInterval(-3600), sensor: sensor, bg: 100, rawValue: 100, adjustedRawValue: 100, sensorConfidence: 1, rawTimeStamp: now.addingTimeInterval(-3600), slope: 1, intercept: 0, distanceFromEstimate: 0, estimateRawAtTimeOfCalibration: 100, slopeConfidence: 1, deviceName: nil, nsManagedObjectContext: context)
        let previousReading = BgReading(timeStamp: now.addingTimeInterval(-300), sensor: sensor, calibration: calibration, rawData: 100, deviceName: nil, nsManagedObjectContext: context)
        previousReading.calculatedValue = 100

        var last3Readings = [previousReading]
        var calibrations = [calibration]

        return calibrator.createNewBgReading(rawData: rawData, timeStamp: now, sensor: sensor, last3Readings: &last3Readings, lastCalibrationsForActiveSensorInLastXDays: &calibrations, firstCalibration: calibration, lastCalibration: calibration, deviceName: nil, nsManagedObjectContext: context).calculatedValue
    }
}
