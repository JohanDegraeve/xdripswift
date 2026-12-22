//
//  BgCheckEntryTests.swift
//  xdripTests
//

import XCTest
@testable import xdrip

/// A BG Check is a blood glucose meter reading typed in by hand. A meter reads from about 10 mg/dl
/// to 600 mg/dl, well outside the range of a sensor.
final class BgCheckEntryTests: XCTestCase {
    private var storedBloodGlucoseUnitIsMgDl = true

    override func setUp() {
        super.setUp()
        storedBloodGlucoseUnitIsMgDl = UserDefaults.standard.bloodGlucoseUnitIsMgDl
    }

    override func tearDown() {
        UserDefaults.standard.bloodGlucoseUnitIsMgDl = storedBloodGlucoseUnitIsMgDl
        super.tearDown()
    }

    @MainActor func testAMeterReadingOutsideTheSensorRangeIsSavedInMmol() throws {
        UserDefaults.standard.bloodGlucoseUnitIsMgDl = false

        for (input, valueInMgDl) in [("27.9", 502.7), ("1.5", 27.0), ("0.6", 10.8), ("55.5", 1000.0)] {
            XCTAssertEqual(try savedBgCheckValue(for: input), valueInMgDl, accuracy: 0.05, input)
        }
    }

    @MainActor func testAMeterReadingOutsideTheSensorRangeIsSavedInMgDl() throws {
        UserDefaults.standard.bloodGlucoseUnitIsMgDl = true

        for (input, valueInMgDl) in [("503", 503.0), ("10", 10.0), ("1000", 1000.0)] {
            XCTAssertEqual(try savedBgCheckValue(for: input), valueInMgDl, accuracy: 0.05, input)
        }
    }

    @MainActor func testAValueNoMeterCanShowIsRefusedWithTheRangeInMmol() {
        UserDefaults.standard.bloodGlucoseUnitIsMgDl = false

        assertRefused(["0.5", "55.6", "279", "0", "-5"], message: String(format: Texts_TreatmentsView.invalidBgCheckValueMessage, "0.6", "55.5"))
    }

    @MainActor func testAValueNoMeterCanShowIsRefusedWithTheRangeInMgDl() {
        UserDefaults.standard.bloodGlucoseUnitIsMgDl = true

        assertRefused(["9", "1001", "0", "-5"], message: String(format: Texts_TreatmentsView.invalidBgCheckValueMessage, "10", "1000"))
    }

    @MainActor func testTheOtherTreatmentTypesKeepTheirMessage() {
        let editor = TreatmentEditorViewModel(coreDataManager: CoreDataManager(inMemoryModelName: ConstantsCoreData.modelName), treatmentToEdit: nil, initialType: .Carbs)
        editor.enteredValue = "0"

        XCTAssertFalse(editor.canSaveTreatment)
        XCTAssertEqual(editor.helperText, Texts_TreatmentsView.invalidValueMessage)
    }

    // MARK: - private helper functions

    /// saves a new BG Check with the text as typed, returns the stored value, which is in mg/dl
    @MainActor private func savedBgCheckValue(for input: String) throws -> Double {
        let coreDataManager = CoreDataManager(inMemoryModelName: ConstantsCoreData.modelName)
        let editor = TreatmentEditorViewModel(coreDataManager: coreDataManager, treatmentToEdit: nil, initialType: .BgCheck)
        editor.enteredValue = input

        XCTAssertTrue(editor.canSaveTreatment, input)
        XCTAssertNil(editor.helperText, input)
        XCTAssertTrue(editor.saveTreatment(), input)

        let saved = try XCTUnwrap(TreatmentEntryAccessor(coreDataManager: coreDataManager).getLatestTreatments(howOld: nil).first, input)
        XCTAssertEqual(saved.treatmentType, .BgCheck, input)

        return saved.value
    }

    @MainActor private func assertRefused(_ inputs: [String], message: String, file: StaticString = #filePath, line: UInt = #line) {
        for input in inputs {
            let coreDataManager = CoreDataManager(inMemoryModelName: ConstantsCoreData.modelName)
            let editor = TreatmentEditorViewModel(coreDataManager: coreDataManager, treatmentToEdit: nil, initialType: .BgCheck)
            editor.enteredValue = input

            XCTAssertFalse(editor.canSaveTreatment, input, file: file, line: line)
            XCTAssertEqual(editor.helperText, message, input, file: file, line: line)
            XCTAssertFalse(editor.saveTreatment(), input, file: file, line: line)
            XCTAssertEqual(editor.alertMessage?.message, message, input, file: file, line: line)
            XCTAssertTrue(TreatmentEntryAccessor(coreDataManager: coreDataManager).getLatestTreatments(howOld: nil).isEmpty, input, file: file, line: line)
        }
    }
}
