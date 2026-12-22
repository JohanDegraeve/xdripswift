//
//  Libre2BLEHighReadingTests.swift
//  xdripTests
//

import XCTest
@testable import xdrip

/// Libre 2 frames read over Bluetooth while the sensor reads very high.
final class Libre2BLEHighReadingTests: XCTestCase {
    private var storedRawGlucoseValues: [Int]?
    private var storedRawTemperatureValues: [Int]?
    private var storedTemperatureAdjustmentValues: [Int]?

    override func setUp() {
        super.setUp()

        // The parser completes a frame from the frame before it. These frames stand on their own.
        storedRawGlucoseValues = UserDefaults.standard.previousRawGlucoseValues
        storedRawTemperatureValues = UserDefaults.standard.previousRawTemperatureValues
        storedTemperatureAdjustmentValues = UserDefaults.standard.previousTemperatureAdjustmentValues
        UserDefaults.standard.previousRawGlucoseValues = nil
        UserDefaults.standard.previousRawTemperatureValues = nil
        UserDefaults.standard.previousTemperatureAdjustmentValues = nil
    }

    override func tearDown() {
        UserDefaults.standard.previousRawGlucoseValues = storedRawGlucoseValues
        UserDefaults.standard.previousRawTemperatureValues = storedRawTemperatureValues
        UserDefaults.standard.previousTemperatureAdjustmentValues = storedTemperatureAdjustmentValues

        super.tearDown()
    }

    func testAHighReadingIsKeptWithTheXDripAlgorithm() {
        // A raw value of 3001 is a true reading of about 353 mg/dl before calibration.
        XCTAssertEqual(newestValue(rawGlucose: 3001, algorithmParameters: nil), 3001 * ConstantsBloodGlucose.libreMultiplier)

        // 16383 is the highest raw value a frame can carry.
        XCTAssertEqual(newestValue(rawGlucose: 16383, algorithmParameters: nil), 16383 * ConstantsBloodGlucose.libreMultiplier)
    }

    func testAValueAbove3000MgDlIsDiscardedWithTheNativeAlgorithm() {
        // With these parameters the native algorithm gives the raw value as mg/dl.
        let algorithmParameters = Libre1DerivedAlgorithmParameters(slope_slope: 0, slope_offset: 0, offset_slope: 1, offset_offset: 0, isValidForFooterWithReverseCRCs: 0, extraSlope: 1, extraOffset: 0, sensorSerialNumber: "")

        XCTAssertEqual(newestValue(rawGlucose: 3000, algorithmParameters: algorithmParameters), 3000)
        XCTAssertNil(newestValue(rawGlucose: 3001, algorithmParameters: algorithmParameters))
    }

    /// The newest reading parsed from a frame in which every reading has the given raw value, nil when the frame gives no readings.
    private func newestValue(rawGlucose: Int, algorithmParameters: Libre1DerivedAlgorithmParameters?) -> Double? {
        var frame = Data(count: 44)
        for reading in 0 ..< 7 {
            frame = LibreCalibrationInfo.writeBits(frame, reading * 4, 0, 0xe, rawGlucose)
        }

        // The sensor time of the frame, 10 days. A frame gives no readings while the sensor warms up.
        frame[40] = 0x40
        frame[41] = 0x38

        return Libre2BLEUtilities.parseBLEData(frame, libre1DerivedAlgorithmParameters: algorithmParameters, newestReadingDate: Date()).bleGlucose.first?.glucoseLevelRaw
    }
}
