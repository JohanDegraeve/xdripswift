//
//  Libre2FrameAssemblerTests.swift
//  xdripTests
//
//  Created by Paul Plant on 31/8/26.
//  Copyright © 2026 Johan Degraeve. All rights reserved.
//

import XCTest
@testable import xdrip

final class Libre2FrameAssemblerTests: XCTestCase {
    func testNativeFrameDistinguishesLiveGlucoseFromHistory() throws {
        var frame = Data(repeating: 0, count: 44)
        for i in 0..<7 {
            frame[i * 4] = UInt8(160 + i)
        }
        frame[40] = 100
        let arrival = Date(timeIntervalSince1970: 1_700_000_000)
        let readings = Libre2BLEUtilities.parseBLEData(
            frame, libre1DerivedAlgorithmParameters: nil, newestReadingDate: arrival
        ).bleGlucose

        let latest = try XCTUnwrap(readings.first)
        XCTAssertEqual(latest.timeStamp, arrival)
        XCTAssertFalse(latest.isHistoricalCollection)
        let previous = try XCTUnwrap(readings.dropFirst().first)
        XCTAssertLessThan(previous.timeStamp, arrival)
        XCTAssertEqual(previous.backfilledAt, arrival)
        XCTAssertTrue(previous.isHistoricalCollection)
    }

    private func withoutRawValueHistory(_ body: () throws -> Void) rethrows {
        let defaults = UserDefaults.standard
        let before = (defaults.previousRawGlucoseValues, defaults.previousRawTemperatureValues, defaults.previousTemperatureAdjustmentValues)
        defer {
            (defaults.previousRawGlucoseValues, defaults.previousRawTemperatureValues, defaults.previousTemperatureAdjustmentValues) = before
        }
        (defaults.previousRawGlucoseValues, defaults.previousRawTemperatureValues, defaults.previousTemperatureAdjustmentValues) = (nil, nil, nil)
        try body()
    }

    /// The readings of one frame, by sensor minute.
    private func readings(_ minute: Int, keepsHistory: Bool = true, raw: (Int) -> Int) -> [Int: GlucoseData] {
        var frame = Data(repeating: 0, count: 44)
        for (i, offset) in [0, 2, 4, 6, 7, 12, 15].enumerated() {
            (frame[i * 4], frame[i * 4 + 1]) = (UInt8(raw(minute - offset) & 0xFF), UInt8(raw(minute - offset) >> 8))
        }
        frame[40] = UInt8(minute)
        let arrival = Date(timeIntervalSince1970: 1_700_000_000)
        let parsed = Libre2BLEUtilities.parseBLEData(frame, libre1DerivedAlgorithmParameters: nil, newestReadingDate: arrival)
        if keepsHistory { Libre2BLEUtilities.commitRawValueHistory(from: parsed) }
        return Dictionary(uniqueKeysWithValues: parsed.bleGlucose.map { (minute - Int((arrival.timeIntervalSince($0.timeStamp) / 60).rounded()), $0) })
    }

    func testReconstructedMinutesAreMeasuredInOneOfTheNextFrames() throws {
        func raw(_ minute: Int) -> Int { 500 + minute * 37 % 1000 }
        for keepsHistory in [false, true] {
            try withoutRawValueHistory {
                var measured: [Int: Double] = [:]
                for minute in 102...106 {
                    let readings = readings(minute, keepsHistory: keepsHistory, raw: raw)
                    if minute == 102 { XCTAssertEqual(Set(readings.filter(\.value.isReconstructed).keys), [101, 99, 97]) }
                    XCTAssertEqual(readings[minute]?.isReconstructed, false)
                    for (minute, reading) in readings where !reading.isReconstructed { measured[minute] = measured[minute] ?? reading.glucoseLevelRaw }
                }
                for minute in 87...106 {
                    XCTAssertEqual(try XCTUnwrap(measured[minute]), Double(raw(minute)) * ConstantsBloodGlucose.libreMultiplier, accuracy: 0.001, "\(minute)")
                }
            }
        }
    }

    /// The frame of minute 101 is missed, and minute 102 has the same value as minute 94. The comparison then takes minute 93 for 101.
    func testAValueOfAnotherMinuteIsNotAMeasuredOne() throws {
        let special = [93: 1093, 94: 1094, 101: 1101, 102: 1094]
        func raw(_ minute: Int) -> Int { special[minute] ?? 500 + minute * 37 % 1000 }
        try withoutRawValueHistory {
            _ = readings(100, raw: raw)
            let wrong = try XCTUnwrap(readings(102, raw: raw)[101])
            XCTAssertEqual(wrong.glucoseLevelRaw, 1093 * ConstantsBloodGlucose.libreMultiplier, accuracy: 0.001, "as before for the iPhone")
            XCTAssertTrue(wrong.isReconstructed)
            let right = try XCTUnwrap(readings(103, raw: raw)[101])
            XCTAssertEqual(right.glucoseLevelRaw, 1101 * ConstantsBloodGlucose.libreMultiplier, accuracy: 0.001)
            XCTAssertFalse(right.isReconstructed)
        }
    }

    func testFrameHistoryUsesTheSameSensorMinuteAsAnEarlierLiveFrame() {
        let earlierFrame = Date(timeIntervalSince1970: 1_700_000_000.25)
        let newerFrame = earlierFrame.addingTimeInterval(122)
        let liveMinute = Libre2BLEUtilities.sensorMinute(for: earlierFrame, newestReadingAt: earlierFrame, frameSensorMinute: 100)
        let recoveredMinute = Libre2BLEUtilities.sensorMinute(for: newerFrame.addingTimeInterval(-120),
                                                            newestReadingAt: newerFrame, frameSensorMinute: 102)
        XCTAssertEqual(liveMinute, 100)
        XCTAssertEqual(recoveredMinute, liveMinute)
        XCTAssertNil(Libre2BLEUtilities.sensorMinute(for: newerFrame.addingTimeInterval(-120),
                                                    newestReadingAt: newerFrame, frameSensorMinute: 1))
    }

    func testConsecutiveFramesCompleteWithoutWaitingForTimeout() {
        var assembler = Libre2FrameAssembler(expectedByteCount: 6)
        let start = ContinuousClock.now

        XCTAssertEqual(assembler.append(Data([0, 1]), arrival: start).frameResult, .incomplete)
        XCTAssertEqual(assembler.append(Data([2, 3]), arrival: start).frameResult, .incomplete)
        XCTAssertEqual(
            assembler.append(Data([4, 5]), arrival: start).frameResult,
            .complete(frame: Data([0, 1, 2, 3, 4, 5]), assemblyDuration: 0)
        )

        XCTAssertEqual(assembler.append(Data([6, 7, 8]), arrival: start).frameResult, .incomplete)
        XCTAssertEqual(
            assembler.append(Data([9, 10, 11]), arrival: start).frameResult,
            .complete(frame: Data([6, 7, 8, 9, 10, 11]), assemblyDuration: 0)
        )
    }

    func testPartialFrameIsDiscardedAfterAssemblyTimeout() {
        var assembler = Libre2FrameAssembler(expectedByteCount: 6, assemblyTimeout: .seconds(3))
        let start = ContinuousClock.now

        XCTAssertEqual(assembler.append(Data([0, 1, 2]), arrival: start).frameResult, .incomplete)

        let resultAfterTimeout = assembler.append(
            Data([3, 4, 5]),
            arrival: start.advanced(by: .seconds(4))
        )

        XCTAssertEqual(resultAfterTimeout.frameResult, .incomplete)
        XCTAssertEqual(
            resultAfterTimeout.timedOutPartialFrame,
            Libre2FrameAssembler.TimedOutPartialFrame(discardedByteCount: 3, assemblyDuration: 4)
        )

        // The fragment that exposed the timeout must remain as the start of the next frame.
        XCTAssertEqual(
            assembler.append(Data([6, 7, 8]), arrival: start.advanced(by: .seconds(5))).frameResult,
            .complete(frame: Data([3, 4, 5, 6, 7, 8]), assemblyDuration: 1)
        )
    }

    func testOversizedFrameIsDiscardedAndNextFrameCanComplete() {
        var assembler = Libre2FrameAssembler(expectedByteCount: 6)
        let start = ContinuousClock.now

        XCTAssertEqual(
            assembler.append(Data([0, 1, 2, 3, 4, 5, 6]), arrival: start).frameResult,
            .oversized(receivedByteCount: 7)
        )
        XCTAssertEqual(
            assembler.append(Data([7, 8, 9, 10, 11, 12]), arrival: start).frameResult,
            .complete(frame: Data([7, 8, 9, 10, 11, 12]), assemblyDuration: 0)
        )
    }
}
