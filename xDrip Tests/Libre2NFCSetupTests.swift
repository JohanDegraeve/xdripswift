import XCTest
@testable import xdrip

final class Libre2NFCSetupTests: XCTestCase {
    private let uid = Data([1, 2, 3, 4, 5, 6, 7, 0xE0])
    private let patchInfo = Data([0x84, 0x0E, 0x31, 0x01, 0x00, 0x00])
    private let readAt = Date(timeIntervalSince1970: 1_800_000_000)

    func testLegacyBluetoothPacketDoesNotBackfillWarmupReadings() {
        let defaults = UserDefaults.standard
        let previousGlucose = defaults.previousRawGlucoseValues
        defaults.previousRawGlucoseValues = nil
        defer { defaults.previousRawGlucoseValues = previousGlucose }

        var packet = Data(repeating: 0, count: 42)
        // Include positive raw values for the live reading and the sample two minutes older.
        packet[0] = 100
        packet[4] = 110
        for (sensorMinute, expectedOffsets) in [(59, [Int]()), (60, [0]), (62, [0, 1, 2])] {
            packet[40] = UInt8(sensorMinute)
            let parsed = Libre2BLEUtilities.parseBLEData(packet, libre1DerivedAlgorithmParameters: nil, newestReadingDate: readAt)
            XCTAssertEqual(parsed.sensorTimeInMinutes, UInt16(sensorMinute))
            XCTAssertEqual(parsed.bleGlucose.map { Int(readAt.timeIntervalSince($0.timeStamp) / 60) }, expectedOffsets)
        }
    }

    func testFreshSensorActivatesAndVerifiesStateUsingOnlyTheHeader() async throws {
        let fresh = try snapshot(stateByte: 1, encrypted: true, headerOnly: true)
        let starting = try snapshot(stateByte: 2, encrypted: true, headerOnly: true)
        XCTAssertFalse(fresh.canConnect)
        XCTAssertNil(fresh.sensorStartDate(readAt: readAt))
        var activationWrites = 0
        let activation = Libre2NFCActivation(resuming: false, willSend: {}, didConfirm: {})
        try await activation.perform {
            activationWrites == 0 ? fresh.state : starting.state
        } sendStart: {
            activationWrites += 1
        }
        XCTAssertEqual(activationWrites, 1)
    }

    func testVerifiedWarmupDateFromPlainAndEncryptedMemory() throws {
        let plain = try snapshot(stateByte: 2, age: 12)
        let encrypted = try snapshot(stateByte: 2, age: 12, encrypted: true)
        XCTAssertTrue(encrypted.canConnect)
        XCTAssertEqual(encrypted.fram, plain.fram)
        let startDate = readAt.addingTimeInterval(-12 * 60)
        XCTAssertEqual(encrypted.sensorStartDate(readAt: readAt), startDate)
        let pairing = Libre2NFCSetupPairing.legacy(uid: uid, patchInfo: patchInfo, decryptedFRAM: encrypted.fram,
                                                  serial: "serial", macAddress: "address",
                                                  sensorStartDate: encrypted.sensorStartDate(readAt: readAt))
        XCTAssertEqual(pairing.legacySensorStartDate, startDate)
    }

    func testAlreadyStartedSensorCanResumeWithoutASecondWrite() async throws {
        let starting = try snapshot(stateByte: 2, age: 12, encrypted: true)
        for resuming in [false, true] {
            let activation = Libre2NFCActivation(resuming: resuming, willSend: {}, didConfirm: {})
            do {
                try await activation.perform { starting.state } sendStart: { XCTFail("Unexpected activation write") }
                XCTAssertTrue(resuming)
            } catch Libre2NFCActivationError.alreadyStarted {
                XCTAssertFalse(resuming)
            }
        }
    }

    func testInvalidHeaderAndTerminalSensorCannotBeActivated() async throws {
        XCTAssertThrowsError(try snapshot(stateByte: 1, corruptHeader: true))
        let failed = try snapshot(stateByte: 6)
        XCTAssertFalse(failed.canConnect)
        let activation = Libre2NFCActivation(resuming: true, willSend: {}, didConfirm: {})
        do {
            try await activation.perform { failed.state } sendStart: { XCTFail("Unexpected activation write") }
            XCTFail("Unexpected activation success")
        } catch Libre2Gen2PairingError.sensorState(.failure) {
            // A valid header still reports a terminal state.
        }
    }

    func testIncompleteAgeUsesOnlyAnAttemptFromTheCurrentWarmup() throws {
        let corruptAge = try snapshot(stateByte: 2, age: 12, corruptBody: true)
        XCTAssertTrue(corruptAge.canConnect)
        XCTAssertNil(corruptAge.sensorStartDate(readAt: readAt))
        let attemptedAt = readAt.addingTimeInterval(-120)
        XCTAssertEqual(corruptAge.sensorStartDate(readAt: readAt, activationAttemptDate: attemptedAt), attemptedAt)
        XCTAssertNil(corruptAge.sensorStartDate(readAt: readAt, activationAttemptDate: readAt.addingTimeInterval(-3600)))
        XCTAssertNil(try snapshot(stateByte: 3, corruptBody: true).sensorStartDate(readAt: readAt, activationAttemptDate: attemptedAt))
        XCTAssertNil(try snapshot(stateByte: 2, headerOnly: true).sensorStartDate(readAt: readAt))
    }

    func testLegacyActivationRequiresAnEUMarketAndSupportedSecurityVersion() throws {
        XCTAssertTrue(try XCTUnwrap(Libre2SensorIdentification(patchInfo: patchInfo)).supportsGen1Activation)
        let otherMarket = Data([0x84, 0x0E, 0x31, 0x02, 0, 0])
        XCTAssertFalse(try XCTUnwrap(Libre2SensorIdentification(patchInfo: otherMarket)).supportsGen1Activation)
        let gen2 = Data([0x2C, 0x0A, 0x3A, 0x01, 0, 0])
        XCTAssertFalse(try XCTUnwrap(Libre2SensorIdentification(patchInfo: gen2)).supportsGen1Activation)
    }

    private func snapshot(stateByte: UInt8, age: UInt8 = 0, encrypted: Bool = false, headerOnly: Bool = false,
                          corruptHeader: Bool = false, corruptBody: Bool = false) throws -> Libre2LegacyNFCSnapshot {
        var bytes = [UInt8](repeating: 0, count: 344)
        bytes[4] = stateByte
        bytes[316] = age
        addChecksum(to: &bytes, range: 0..<24)
        addChecksum(to: &bytes, range: 24..<320)
        if corruptHeader { bytes[0] ^= 0x01 }
        if corruptBody { bytes[316] ^= 0x01 }
        if encrypted { bytes = PreLibre2.decryptFRAM(Array(uid), Array(patchInfo), bytes) }
        let fram = headerOnly ? Data(bytes.prefix(24)) : Data(bytes)
        return try Libre2LegacyNFCSnapshot(fram: fram, uid: uid, patchInfo: patchInfo)
    }

    private func addChecksum(to bytes: inout [UInt8], range: Range<Int>) {
        var crc: UInt16 = 0xffff
        for byte in bytes[(range.lowerBound + 2)..<range.upperBound] {
            crc ^= UInt16(byte)
            for _ in 0..<8 {
                crc = (crc & 1 == 0) ? crc >> 1 : (crc >> 1) ^ 0x8408
            }
        }
        let reversed = (0..<16).reduce(UInt16(0)) { result, bit in (result << 1) | ((crc >> bit) & 1) }
        bytes[range.lowerBound] = UInt8(truncatingIfNeeded: reversed)
        bytes[range.lowerBound + 1] = UInt8(reversed >> 8)
    }
}
