//
//  CareSensTests.swift
//  xdripTests
//

import XCTest
@testable import xdrip

final class CareSensTests: XCTestCase {
    func testMeasurementContextKeepsKetonesOutOfBGChecks() throws {
        var records = CareSensRecords(timeZone: .gmt)
        try records.addContext(Data([0x83, 2, 0, 0, 1, 0, 0, 6]))
        try records.addMeasurement(measurement(sequence: 1, value: 0xB078))
        try records.addMeasurement(measurement(flags: 0x12, sequence: 2, value: 0xB00D))
        try records.addMeasurement(measurement(sequence: 3, value: 0xB064, sample: 0x4A))

        let readings = try records.readings()
        XCTAssertEqual(readings.map(\.type), [.BgCheck, .Ketones])
        XCTAssertEqual(readings[0].value, 120, accuracy: 0.0001)
        XCTAssertEqual(readings[1].value, 1.3, accuracy: 0.0001)
        XCTAssertEqual(records.lastSequence, 3)
    }

    func testMissingContextAndTruncatedPacketsFailTheTransfer() throws {
        var records = CareSensRecords(timeZone: .gmt)
        XCTAssertThrowsError(try records.addMeasurement(Data([0x12, 1, 0])))
        XCTAssertThrowsError(try records.addContext(Data([0x82, 1, 0, 0])))
        try records.addMeasurement(measurement(flags: 0x12, sequence: 1, value: 0xB00D))
        XCTAssertThrowsError(try records.readings()) { error in
            guard case CareSensRecords.TransferError.missingContext = error else {
                return XCTFail("Expected missing measurement context")
            }
        }
        try records.addContext(Data([0x02, 1, 0, 6]))
        XCTAssertEqual(try records.readings().first?.type, .Ketones)
    }

    func testDuplicateRecordsTimeOffsetAndQualifiedValues() throws {
        var records = CareSensRecords(timeZone: .gmt)
        let high = measurement(flags: 0x03, sequence: 1, value: 0x07FE, offset: [0xC4, 0xFF])
        try records.addMeasurement(high)
        try records.addMeasurement(high)
        try records.addMeasurement(measurement(sequence: 2, value: 0xB009))
        try records.addMeasurement(measurement(flags: 0x12, sequence: 3, value: 0xB050))
        try records.addContext(Data([0x02, 3, 0, 6]))

        let readings = try records.readings()
        let date = try XCTUnwrap(ISO8601DateFormatter().date(from: "2026-12-13T08:30:00Z"))
        XCTAssertEqual(readings[0].date, date)
        XCTAssertEqual(readings[0].qualifier, "HI")
        XCTAssertEqual(readings[1].qualifier, "LO")
        XCTAssertNil(readings[2].qualifier)
        XCTAssertEqual(readings[2].value, 8, accuracy: 0.0001)
        XCTAssertEqual(records.recordCount, 3)
    }

    func testMeterLabelMatchesOnlyTheAdvertisedSuffix() {
        let serial = "F012345R2468"
        XCTAssertEqual(CareSensMeterLabel.serialNumber(from: "(01)0880123456789021\(serial)"), serial)
        XCTAssertEqual(CareSensMeterLabel.serialNumber(from: "]d2010880123456789021\(serial)"), serial)
        XCTAssertEqual(CareSensMeterLabel.serialNumber(from: "(01)08801234567890(21)\(serial)"), serial)
        XCTAssertNil(CareSensMeterLabel.serialNumber(from: "CareSens 2468"))
        XCTAssertTrue(CareSensMeterLabel.matches("CareSens 2468", serial: serial))
        XCTAssertFalse(CareSensMeterLabel.matches("CareSens 2469", serial: serial))
    }

    func testFutureReadingsArePinnedOrRetriedWithoutLosingTheirIdentity() throws {
        let syncDate = Date(timeIntervalSince1970: 1_800_000_000)
        func reading(offset: TimeInterval) -> CareSensReading {
            CareSensReading(sequence: 10, date: syncDate.addingTimeInterval(offset),
                            meterDate: Data([10]), type: .BgCheck, value: 120, qualifier: nil)
        }

        XCTAssertEqual(reading(offset: -1).importDate(at: syncDate), syncDate.addingTimeInterval(-1))
        XCTAssertEqual(reading(offset: 300).importDate(at: syncDate), syncDate)

        let deferred = reading(offset: 301)
        XCTAssertNil(deferred.importDate(at: syncDate))
        XCTAssertFalse(deferred.isPending(after: 11, deferred: []))
        XCTAssertTrue(deferred.isPending(after: 11, deferred: [deferred.id]))
        let nextSync = syncDate.addingTimeInterval(30)
        XCTAssertEqual(deferred.importDate(at: nextSync), nextSync)
    }

    @MainActor func testKetonesRemainLocalWhenSelectingTreatmentsForNightscout() throws {
        let manager = CoreDataManager(inMemoryModelName: ConstantsCoreData.modelName)
        let editor = TreatmentEditorViewModel(coreDataManager: manager, treatmentToEdit: nil, initialType: .Ketones)
        editor.enteredValue = "0"
        editor.enteredNotesValue = "Meter check"
        XCTAssertTrue(editor.saveTreatment())
        _ = TreatmentEntry(date: .distantPast, value: 120, treatmentType: .BgCheck, nightscoutEventType: nil,
                           enteredBy: "CareSens Dual", nsManagedObjectContext: manager.mainManagedObjectContext)
        let accessor = TreatmentEntryAccessor(coreDataManager: manager)
        let ketone = try XCTUnwrap(accessor.getLatestTreatments(limit: 1).first)
        XCTAssertEqual(ketone.treatmentType, .Ketones)
        XCTAssertEqual(ketone.value, 0)
        XCTAssertEqual(ketone.notes, "Meter check")
        XCTAssertEqual(ketone.treatmentType.unit(), Texts_Common.mmol)
        XCTAssertEqual(accessor.getLatestTreatments(limit: 1, nightscoutOnly: true).first?.treatmentType, .BgCheck)
    }

    private func measurement(flags: UInt8 = 0x02, sequence: UInt8, value: UInt16,
                             sample: UInt8 = 0x11, offset: [UInt8] = []) -> Data {
        Data([flags, sequence, 0, 0xEA, 0x07, 12, 13, 9, 30, 0] + offset
             + [UInt8(truncatingIfNeeded: value), UInt8(value >> 8), sample])
    }
}
