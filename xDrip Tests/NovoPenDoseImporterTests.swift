//
//  NovoPenDoseImporterTests.swift
//  xdrip
//
//  Created by Bozhidar Ch on 10/11/26.
//
//  Ported from xDrip "OpenNov" by JamOrHam (NightscoutFoundation/xDrip, GPLv3).
//

import Combine
import CoreData
import XCTest
@testable import xdrip

final class NovoPenDoseImporterTests: XCTestCase {
    private let now = Date(timeIntervalSince1970: 1_800_000_000)

    // MARK: - Import

    @MainActor
    func testImportBolus() throws {
        let (importer, store, _) = makeImporter()
        guard case .segmentData(let report) = try NovoPenMessage.parse(NovoPenFixtures.doseReport).message else { return XCTFail() }
        let records = report.doses.compactMap { $0.record(eventRelativeTime: report.eventRelativeTime, now: now) }
        XCTAssertEqual(try importer.importDoses(result(records), kind: .bolus).created, 2)

        let rows = try treatments(store)
        XCTAssertEqual(rows.map(\.penDoseIdentifier), ["EGDO2U:Open116177:3.0", "EGDO2U:Open331:2.0"])
        let row = try XCTUnwrap(rows.first)
        XCTAssertEqual(row.treatmentType, .Insulin)
        XCTAssertEqual(row.value, 3.0)
        XCTAssertEqual(row.enteredBy, "NovoPen")
        XCTAssertEqual(row.notes, "PEN EGDO2U Novo Nordisk A/S NovoPen")
        let upload = row.dictionaryRepresentationForNightscoutUpload()
        XCTAssertEqual(upload["enteredBy"] as? String, "NovoPen")
        XCTAssertNil(upload["notes"])
        XCTAssertEqual(row.id, "")
        XCTAssertFalse(row.uploaded)
        XCTAssertEqual(rows[1].treatmentType, .Insulin)
        XCTAssertEqual(rows[1].value, 2.0)
    }

    @MainActor
    func testBolusNotesWithoutModel() throws {
        let (importer, store, _) = makeImporter()
        _ = try importer.importDoses(result([dose(-60, 3)], model: ""), kind: .bolus)
        XCTAssertEqual(try treatments(store).first?.notes, "PEN EGDO2U")
    }

    @MainActor
    func testDoseOlderThanSevenDaysIsNotImported() throws {
        let (importer, store, _) = makeImporter()
        let old = dose(-NovoPenSession.importWindow - 1, 4)
        XCTAssertEqual(try importer.importDoses(result([dose(-60, 3), old]), kind: .bolus).created, 1)
        XCTAssertEqual(try treatments(store).map(\.value), [3])
    }

    @MainActor
    func testReimportIsNoOp() throws {
        let (importer, store, defaults) = makeImporter()
        let read = result([dose(-60, 3)])
        XCTAssertEqual(try importer.importDoses(read, kind: .bolus).created, 1)
        XCTAssertEqual(defaults.nightscoutTreatmentsUpdateCounter, 1)
        XCTAssertEqual(try importer.importDoses(read, kind: .bolus).created, 0)
        XCTAssertEqual(defaults.nightscoutTreatmentsUpdateCounter, 1)
        XCTAssertEqual(try treatments(store).count, 1)
    }

    @MainActor
    func testDeletedFinalEntryDoesNotReappearOrPromoteAnEarlierEntry() throws {
        let (importer, store, _) = makeImporter()
        let read = result([dose(-60, 3), dose(-65, 2)])
        XCTAssertEqual(try importer.importDoses(read, kind: .bolus).created, 1)
        try treatments(store).first?.treatmentdeleted = true
        XCTAssertTrue(store.saveChangesSynchronously())
        XCTAssertEqual(try importer.importDoses(read, kind: .bolus),
                       .init(created: 0, purgeShotsIgnored: 0, alreadyRecorded: 1))
        XCTAssertEqual(try treatments(store).count, 1)
    }

    /// Rows downloaded from Nightscout have no identifier (reinstall, second phone): match them instead of creating duplicates.
    @MainActor
    func testRowFromNightscoutIsMatchedNotDuplicated() throws {
        let (importer, store, _) = makeImporter()
        let downloaded = storedRow(store, -40, 3)
        XCTAssertEqual(try importer.importDoses(result([dose(-60, 3), dose(-65, 1)]), kind: .bolus),
                       .init(created: 0, purgeShotsIgnored: 0, alreadyRecorded: 1))
        XCTAssertEqual(try treatments(store).count, 1)
        XCTAssertEqual(downloaded.penDoseIdentifier, "EGDO2U:Open999940:3.0")
    }

    @MainActor
    func testTwoEqualDosesMatchTwoRows() throws {
        let (importer, store, _) = makeImporter()
        _ = storedRow(store, -60, 2)
        _ = storedRow(store, -30, 2)
        XCTAssertEqual(try importer.importDoses(result([dose(-25, 2), dose(-55, 2)]), kind: .bolus).created, 0)
        XCTAssertEqual(try treatments(store).count, 2)
    }

    /// One row cannot stand for two doses: the closer dose claims it, the other is created.
    @MainActor
    func testTwoEqualDosesOneRow() throws {
        let (importer, store, _) = makeImporter()
        let downloaded = storedRow(store, -60, 2)
        XCTAssertEqual(try importer.importDoses(result([dose(-30, 2), dose(-60, 2)]), kind: .bolus).created, 1)
        XCTAssertEqual(try treatments(store).count, 2)
        XCTAssertEqual(downloaded.penDoseIdentifier, "EGDO2U:Open999940:2.0")
    }

    @MainActor
    func testNightscoutSyncRequiredOnlyWhenRowsCreated() throws {
        let (importer, _, defaults) = makeImporter()
        defaults.nightscoutEnabled = true
        let read = result([dose(-60, 3)])
        XCTAssertEqual(try importer.importDoses(read, kind: .bolus).created, 1)
        XCTAssertTrue(defaults.nightscoutSyncRequired)
        defaults.nightscoutSyncRequired = false
        XCTAssertEqual(try importer.importDoses(read, kind: .bolus).created, 0)
        XCTAssertFalse(defaults.nightscoutSyncRequired)
    }

    @MainActor
    func testPurgeWindowIncludesTenSecondsAndKeepsSeparateDoses() throws {
        let (importer, store, _) = makeImporter()
        // Ten seconds joins a sequence. Eleven seconds starts a new one.
        let read = result([dose(-30, 0.5), dose(-41, 2), dose(-51, 2), dose(-60, 2)])
        XCTAssertEqual(try importer.importDoses(read, kind: .bolus),
                       .init(created: 2, purgeShotsIgnored: 2))
        XCTAssertEqual(try treatments(store).map(\.value), [0.5, 2])
        XCTAssertEqual(try importer.importDoses(read, kind: .bolus),
                       .init(created: 0, purgeShotsIgnored: 0, alreadyRecorded: 2))

        let nextRead = result([dose(-3, 5), dose(-8, 1)] + read.doses)
        XCTAssertEqual(try importer.importDoses(nextRead, kind: .bolus),
                       .init(created: 1, purgeShotsIgnored: 1, alreadyRecorded: 2))
        XCTAssertEqual(try treatments(store).map(\.value), [5, 0.5, 2])
    }

    @MainActor
    func testDefaultPurgeLimitKeepsBothPartsOfSplitDose() throws {
        let (importer, store, _) = makeImporter()
        let read = result([dose(-30, 1), dose(-34, 30), dose(-37, 2)])
        XCTAssertEqual(try importer.importDoses(read, kind: .basal),
                       .init(created: 2, purgeShotsIgnored: 1))
        XCTAssertEqual(try treatments(store).map(\.value), [1, 30])
    }

    @MainActor
    func testAutomaticAndManualUseTheScannedPensOwnPurgeLimit() async throws {
        let doses = [dose(-30, 8), dose(-34, 4), dose(-38, 2.5)]
        var serial = "EGDO2U"
        let (model, store, defaults) = makeScanModel { _ in self.result(doses, serial: serial) }
        defaults.registeredNovoPens = [
            "EGDO2U": .init(kind: .bolus, purgeLimit: .three),
            "OTHER": .init(kind: .basal, importMode: .review, purgeLimit: .four)
        ]

        await model.scan()
        XCTAssertEqual(model.proposal?.entries.map(\.suggestedImport), [true, true, false])
        XCTAssertTrue(try treatments(store).isEmpty)
        model.confirmProposal()
        XCTAssertEqual(try treatments(store).map(\.value), [8, 4])

        serial = "OTHER"
        await model.scan()
        XCTAssertEqual(model.review?.entries.map(\.suggestedImport), [true, false, false])
        XCTAssertEqual(defaults.registeredNovoPens["EGDO2U"]?.purgeLimit, .three)
        XCTAssertEqual(defaults.registeredNovoPens["OTHER"]?.purgeLimit, .four)
    }

    func testLegacyAndUnsupportedPurgeLimitsDefaultToTwo() {
        XCTAssertEqual(NovoPenRegistration(storedValues: ["kind": "bolus"])?.purgeLimit, .two)
        XCTAssertEqual(NovoPenRegistration(storedValues: ["kind": "bolus", "purgeLimit": "5"])?.purgeLimit, .two)
    }

    @MainActor
    func testEntriesInTheSameSecondFollowPenLogOrder() throws {
        let (importer, store, _) = makeImporter()
        let read = result([dose(-30, 3), dose(-30, 2)])
        XCTAssertEqual(try importer.importDoses(read, kind: .bolus).created, 1)
        XCTAssertEqual(try treatments(store).map(\.value), [3])
    }

    @MainActor
    func testEntriesFromDifferentPensAreIndependent() throws {
        let (importer, store, _) = makeImporter()
        XCTAssertEqual(try importer.importDoses(result([dose(-30, 3)]), kind: .bolus).created, 1)
        XCTAssertEqual(try importer.importDoses(result([dose(-31, 2)], serial: "OTHER"), kind: .bolus).created, 1)
        XCTAssertEqual(try treatments(store).map(\.value), [3, 2])
    }

    @MainActor
    func testLatestDoseImportsImmediatelyAndRescanDoesNotDuplicateIt() throws {
        let (importer, store, _) = makeImporter()
        let read = result([dose(-1, 2)])
        XCTAssertEqual(try importer.importDoses(read, kind: .bolus),
                       .init(created: 1, purgeShotsIgnored: 0))
        XCTAssertEqual(try importer.importDoses(read, kind: .bolus),
                       .init(created: 0, purgeShotsIgnored: 0, alreadyRecorded: 1))
        XCTAssertEqual(try treatments(store).map(\.value), [2])
    }

    func testEarlierScanOutcomeWithPendingEntryStillDecodes() throws {
        let stored = Data("""
        {"created":0,"possibleAirShots":1,"heldBackLatest":true,"alreadyRecorded":0,"outsideImportWindow":2}
        """.utf8)
        XCTAssertEqual(try JSONDecoder().decode(NovoPenDoseImporter.Outcome.self, from: stored),
                       .init(created: 0, purgeShotsIgnored: 1, outsideImportWindow: 2))
    }

    @MainActor
    func testBasalWholeUnits() throws {
        let (importer, store, _) = makeImporter()
        XCTAssertEqual(try importer.importDoses(result([dose(-60, 14)]), kind: .basal).created, 1)
        let row = try XCTUnwrap(try treatments(store).first)
        XCTAssertEqual(row.treatmentType, .BasalInjection)
        XCTAssertEqual(row.value, 14)
        XCTAssertEqual(row.notes, "NovoPen EGDO2U")
        let uploaded = row.dictionaryRepresentationForNightscoutUpload()
        XCTAssertEqual(BasalInjectionPayload.decode(from: uploaded["notes"] as? String)?.units, 14)
    }

    @MainActor
    func testHalfUnitBasalDoseRoundTripsAsBasalInjection() throws {
        let (importer, store, _) = makeImporter()
        XCTAssertEqual(try importer.importDoses(result([dose(-60, 7.5)]), kind: .basal).created, 1)
        let row = try XCTUnwrap(try treatments(store).first)
        XCTAssertEqual(row.treatmentType, .BasalInjection)
        XCTAssertEqual(row.value, 7.5)
        XCTAssertEqual(row.penDoseIdentifier, "EGDO2U:Open999940:7.5")
        let uploaded = row.dictionaryRepresentationForNightscoutUpload()
        XCTAssertEqual(BasalInjectionPayload.decode(from: uploaded["notes"] as? String)?.units, 7.5)
        XCTAssertNil(uploaded["insulin"])
    }

    // MARK: - Scan flow

    @MainActor
    func testDifferentRegisteredPenIsRejectedBeforeImport() async throws {
        let (model, store, defaults) = makeScanModel { accepts in
            XCTAssertTrue(accepts("EGDO2U"))
            XCTAssertFalse(accepts("OTHER"))
            return self.result([], serial: "OTHER")
        }
        defaults.registeredNovoPens = ["EGDO2U": .init(kind: .bolus), "OTHER": .init(kind: .basal)]

        await model.scan(serial: "EGDO2U")

        XCTAssertEqual(try treatments(store).count, 0)
        XCTAssertFalse(model.isShowingResult)
        let history = NovoPenScanHistory(defaults: defaults)
        XCTAssertEqual(history.scans(for: "EGDO2U").first?.diagnostic, .wrongPen)
        XCTAssertTrue(history.scans(for: "OTHER").isEmpty)
    }

    @MainActor
    func testTreatmentsScanUsesDetectedRegisteredPen() async throws {
        let (model, store, defaults) = makeScanModel { accepts in
            XCTAssertTrue(accepts("EGDO2U"))
            XCTAssertTrue(accepts("OTHER"))
            XCTAssertFalse(accepts("UNKNOWN"))
            return self.result([self.dose(-60, 3)], serial: "OTHER")
        }
        defaults.registeredNovoPens = [
            "EGDO2U": .init(kind: .bolus, insulinName: "Fiasp"),
            "OTHER": .init(kind: .basal, insulinName: "Tresiba")
        ]

        await model.scan()
        model.confirmProposal()

        let imported = try XCTUnwrap(try treatments(store).first)
        XCTAssertEqual(imported.treatmentType, .BasalInjection)
        XCTAssertEqual(imported.notes, "Tresiba")
        let history = NovoPenScanHistory(defaults: defaults)
        XCTAssertEqual(history.scans(for: "OTHER").first?.status, .completed)
        XCTAssertTrue(history.scans(for: "EGDO2U").isEmpty)
    }

    @MainActor
    func testTreatmentsScanRejectsUnknownPenWithoutAssigningHistoryToAnotherPen() async throws {
        let (model, store, defaults) = makeScanModel { accepts in
            XCTAssertFalse(accepts("UNKNOWN"))
            return self.result([], serial: "UNKNOWN")
        }
        defaults.registeredNovoPens = ["EGDO2U": .init(kind: .bolus)]

        await model.scan()

        XCTAssertFalse(model.isShowingResult)
        XCTAssertTrue(try treatments(store).isEmpty)
        XCTAssertTrue(NovoPenScanHistory(defaults: defaults).scans(for: "EGDO2U").isEmpty)
    }

    @MainActor
    func testAddPenStoresKindWithoutReplacingExistingRegistration() async throws {
        let defaults = makeNovoPenDefaults()
        let devices = NovoPenDevicesModel(defaults: defaults, readSerial: { self.result([]) })
        XCTAssertTrue(devices.pens.isEmpty)

        let added = try await devices.addPen(as: .basal, model: .echoPlus, colour: .red, insulinName: "  Tresiba  ")
        XCTAssertEqual(added, "EGDO2U")
        let original = NovoPenRegistration(kind: .basal, model: .echoPlus, colour: .red, insulinName: "Tresiba")
        XCTAssertEqual(devices.pens["EGDO2U"], original)
        XCTAssertEqual(defaults.registeredNovoPens["EGDO2U"], original)

        let duplicate = try await devices.addPen(as: .bolus, model: .novoPen6, colour: .silver, insulinName: "NovoRapid")
        XCTAssertNil(duplicate)
        XCTAssertEqual(devices.pens["EGDO2U"], original)
    }

    func testEachPenModelHasItsOwnDoseIncrementAndColours() {
        XCTAssertEqual(NovoPenModel.novoPen6.doseIncrement, 1)
        XCTAssertEqual(NovoPenModel.novoPen6.maximumDose, 60)
        XCTAssertEqual(NovoPenModel.novoPen6.bodyColours, [.silver, .darkBlue])
        XCTAssertEqual(NovoPenModel.echoPlus.doseIncrement, 0.5)
        XCTAssertEqual(NovoPenModel.echoPlus.maximumDose, 30)
        XCTAssertEqual(NovoPenModel.echoPlus.bodyColours, [.red, .lightBlue])
    }

    @MainActor
    func testLegacyColoursResolveUsingTheRegisteredPenModel() {
        let defaults = makeNovoPenDefaults()
        defaults.set(["six": "bolus", "echo": "basal", "greyPen": "bolus", "unknown": "bolus"], forKey: UserDefaults.Key.novoPenPenKinds.rawValue)
        defaults.set(["six": "novoPen6", "echo": "echoPlus", "greyPen": "novoPen6"], forKey: UserDefaults.Key.novoPenModels.rawValue)
        defaults.set(["six": "blue", "echo": "blue", "greyPen": "grey", "unknown": "blue"], forKey: UserDefaults.Key.novoPenBodyColours.rawValue)

        let devices = NovoPenDevicesModel(defaults: defaults)
        XCTAssertEqual(devices.pens.compactMapValues(\.colour), ["six": .darkBlue, "echo": .lightBlue, "greyPen": .silver])
        XCTAssertNil(devices.pens["six"]?.insulinName)
        XCTAssertNil(defaults.object(forKey: UserDefaults.Key.novoPenPenKinds.rawValue))
        XCTAssertEqual(NovoPenDevicesModel(defaults: defaults).pens, devices.pens)
        XCTAssertNil(NovoPenBodyColour(storedValue: "lightBlue", model: .novoPen6))
        XCTAssertNil(NovoPenBodyColour(storedValue: "darkBlue", model: .echoPlus))
    }

    @MainActor
    func testUnavailableColourDoesNotStartNFC() async {
        let defaults = makeNovoPenDefaults()
        let devices = NovoPenDevicesModel(defaults: defaults, readSerial: {
            XCTFail("An unavailable colour must be rejected before starting NFC")
            return self.result([])
        })

        do {
            _ = try await devices.addPen(as: .basal, model: .novoPen6, colour: .red, insulinName: "Tresiba")
            XCTFail("Expected an unavailable colour to be rejected")
        } catch NovoPenDevicesModel.RegistrationError.unsupportedColour {
            XCTAssertTrue(devices.pens.isEmpty)
        } catch {
            XCTFail("Unexpected registration error: \(error)")
        }
    }

    @MainActor
    func testBlankInsulinNameDoesNotStartNFC() async {
        let defaults = makeNovoPenDefaults()
        let devices = NovoPenDevicesModel(defaults: defaults, readSerial: {
            XCTFail("An empty insulin name must be rejected before starting NFC")
            return self.result([])
        })

        do {
            _ = try await devices.addPen(as: .bolus, model: .novoPen6, colour: .silver, insulinName: "   ")
            XCTFail("Expected a missing insulin name error")
        } catch NovoPenDevicesModel.RegistrationError.missingInsulinName {
            XCTAssertTrue(devices.pens.isEmpty)
        } catch {
            XCTFail("Unexpected registration error: \(error)")
        }
    }

    @MainActor
    func testSubsequentScanUsesCurrentInsulinWithoutChangingPreviousDose() async throws {
        var loggedDoses = [dose(-60, 2)]
        let (model, store, defaults) = makeScanModel { _ in self.result(loggedDoses) }
        let devices = NovoPenDevicesModel(defaults: defaults)
        devices.save(.init(kind: .bolus, insulinName: "Fiasp"), for: "EGDO2U")
        await model.scan(serial: "EGDO2U")
        model.confirmProposal()

        loggedDoses.insert(dose(-30, 3), at: 0)
        devices.save(.init(kind: .bolus, insulinName: "NovoRapid"), for: "EGDO2U")
        await model.scan(serial: "EGDO2U")
        model.confirmProposal()

        XCTAssertEqual(try treatments(store).map(\.notes), ["NovoRapid", "Fiasp"])
    }

    @MainActor
    func testImportedInsulinNamesSurviveTreatmentEditingAndNightscoutRoundTrip() throws {
        for kind in NovoPenPenKind.allCases {
            let (importer, store, _) = makeImporter(name: "\(#function)-\(kind.rawValue)")
            _ = try importer.importDoses(result([dose(-60, 2.5)]), kind: kind, insulinName: " Actrapid ")
            let entry = try XCTUnwrap(try treatments(store).first)
            XCTAssertEqual(entry.notes, "Actrapid")

            let editor = TreatmentEditorViewModel(coreDataManager: store, treatmentToEdit: entry)
            XCTAssertTrue(editor.showsInsulinDescriptionEditor)
            editor.enteredValue = "3"
            XCTAssertTrue(editor.saveTreatment())
            XCTAssertEqual(entry.notes, "Actrapid")

            var upload = entry.dictionaryRepresentationForNightscoutUpload()
            upload["_id"] = "novopen-test"
            upload["created_at"] = upload["eventTime"]
            let response = try XCTUnwrap(TreatmentNSResponse.fromNightscout(dictionary: upload as NSDictionary).first)
            XCTAssertEqual(response.notes, "Actrapid")
            XCTAssertTrue(response.matchesTreatmentEntry(entry))
            if kind == .basal {
                XCTAssertNil(upload["insulin"])
            } else {
                XCTAssertEqual(upload["insulin"] as? Double, 3)
                XCTAssertEqual(upload["notes"] as? String, "Actrapid")
            }
        }
    }

    @MainActor
    func testRegistrationCancellationLeavesNoPen() async {
        let defaults = makeNovoPenDefaults()
        let devices = NovoPenDevicesModel(defaults: defaults, readSerial: { throw CancellationError() })
        do {
            _ = try await devices.addPen(as: .bolus, model: .novoPen6, colour: .silver, insulinName: "NovoRapid")
            XCTFail("Expected cancellation")
        } catch {
            XCTAssertTrue(error is CancellationError)
        }
        XCTAssertTrue(devices.pens.isEmpty)
        XCTAssertTrue(defaults.registeredNovoPens.isEmpty)
    }

    @MainActor
    func testAutomaticProposalSavesOnlyAfterOK() async throws {
        let (model, store, defaults) = makeScanModel { _ in self.result([self.dose(-60, 14)]) }
        defaults.registeredNovoPens = ["EGDO2U": .init(kind: .basal, model: .echoPlus, insulinName: "Tresiba")]
        await model.scan(serial: "EGDO2U")
        XCTAssertEqual(model.resultTitle, "NovoPen Echo Plus")
        XCTAssertEqual(model.resultMessage, "1 new basal dose to import")
        XCTAssertTrue(try treatments(store).isEmpty)
        XCTAssertEqual(defaults.nightscoutTreatmentsUpdateCounter, 0)
        model.confirmProposal()
        XCTAssertFalse(model.isShowingResult)
        XCTAssertEqual(try treatments(store).map(\.treatmentType), [.BasalInjection])
        XCTAssertEqual(try treatments(store).map(\.notes), ["Tresiba"])

        await model.scan(serial: "EGDO2U")
        XCTAssertEqual(model.resultTitle, "NovoPen Echo Plus")
        XCTAssertEqual(model.state, .done(message: "0 new basal imported"))
        let scans = NovoPenScanHistory(defaults: defaults).scans(for: "EGDO2U")
        XCTAssertEqual(scans.map(\.status), [.completed, .completed])
        XCTAssertEqual(scans.map { $0.outcome?.created }, [0, 1])
    }

    @MainActor
    func testAutomaticProposalDismissalAndChangedPenDoNotImport() async throws {
        let (model, store, defaults) = makeScanModel { _ in self.result([self.dose(-60, 3)]) }
        defaults.registeredNovoPens = ["EGDO2U": .init(kind: .bolus)]
        await model.scan()

        model.isShowingResult = false
        model.confirmProposal()
        XCTAssertNil(model.proposal)
        XCTAssertTrue(try treatments(store).isEmpty)

        await model.scan()
        defaults.registeredNovoPens = ["EGDO2U": .init(kind: .basal)]
        model.confirmProposal()
        XCTAssertEqual(model.resultMessage, Texts_NovoPen.importFailed)
        XCTAssertNil(model.proposal)
        XCTAssertTrue(try treatments(store).isEmpty)
    }

    @MainActor
    func testFailedStoreSaveLeavesProposalRetryableWithoutPendingTreatments() async throws {
        let read = result([dose(-30, 8), dose(-34, 2)])
        let (model, store, defaults) = makeScanModel { _ in read }
        defaults.registeredNovoPens = ["EGDO2U": .init(kind: .bolus)]
        let writer = store.privateManagedObjectContext
        let persistentStore = try XCTUnwrap(writer.performAndWait { writer.persistentStoreCoordinator?.persistentStores.first })

        await model.scan()
        XCTAssertEqual(model.proposal?.entries.count, 2)
        persistentStore.isReadOnly = true
        defer { persistentStore.isReadOnly = false }
        model.confirmProposal()

        XCTAssertEqual(model.resultMessage, Texts_NovoPen.importFailed)
        XCTAssertTrue(try treatments(store).isEmpty)
        XCTAssertFalse(store.mainManagedObjectContext.hasChanges)
        XCTAssertFalse(writer.performAndWait { writer.hasChanges })
        XCTAssertEqual(defaults.nightscoutTreatmentsUpdateCounter, 0)
        XCTAssertEqual(NovoPenScanHistory(defaults: defaults).scans(for: read.serial).first?.status, .failed)

        persistentStore.isReadOnly = false
        model.isShowingResult = false
        await model.scan()
        XCTAssertEqual(model.proposal?.entries.map(\.suggestedImport), [true, false])
        model.confirmProposal()
        XCTAssertEqual(try treatments(store).map(\.value), [8])
        XCTAssertEqual(defaults.nightscoutTreatmentsUpdateCounter, 1)
    }

    @MainActor
    func testIncompleteAutomaticReadRequiresRetry() async throws {
        let (model, store, defaults) = makeScanModel { _ in self.result([self.dose(-60, 3)], completed: false) }
        defaults.registeredNovoPens = ["EGDO2U": .init(kind: .bolus)]
        await model.scan(serial: "EGDO2U")
        XCTAssertTrue(try treatments(store).isEmpty)
        XCTAssertFalse(model.isShowingResult)
        let scan = NovoPenScanHistory(defaults: defaults).scans(for: "EGDO2U").first
        XCTAssertEqual(scan?.status, .partial)
        XCTAssertEqual(scan?.outcome?.created, 0)
    }

    @MainActor
    func testSkippedCountInMessage() async throws {
        let (model, _, defaults) = makeScanModel { _ in self.result([self.dose(-60, 3), self.dose(-80, 2)], skipped: 2) }
        defaults.registeredNovoPens = ["EGDO2U": .init(kind: .bolus)]
        await model.scan(serial: "EGDO2U")
        guard case .done(let message) = model.state else { return XCTFail("\(model.state)") }
        XCTAssertEqual(message, "2 new boluses to import, skipped 2 error entries")
        XCTAssertFalse(message.contains(Texts_NovoPen.readIncomplete), message)
    }

    @MainActor
    func testAutomaticProposalReportsPurgeAndConfirmAppliesIt() async throws {
        let (model, _, defaults) = makeScanModel { _ in self.result([self.dose(-3, 4), self.dose(-8, 2)]) }
        defaults.registeredNovoPens = ["EGDO2U": .init(kind: .bolus)]
        await model.scan(serial: "EGDO2U")
        XCTAssertEqual(model.resultTitle, Texts_NovoPen.scanResultTitle)
        XCTAssertEqual(model.resultMessage, "1 new bolus to import\n\n1 purge shot will be ignored")

        model.confirmProposal()
        await model.scan(serial: "EGDO2U")
        XCTAssertEqual(model.resultMessage, "0 new boluses imported")
    }

    /// A double tap while the pen is being read: one read, no failure.
    @MainActor
    func testSecondScanWhileReadingIsIgnored() async throws {
        var reads = 0
        var resume: CheckedContinuation<Void, Never>?
        let (model, store, defaults) = makeScanModel { @MainActor _ in
            reads += 1
            if reads == 1 { await withCheckedContinuation { resume = $0 } }   // a second read would not hang the test
            return self.result([self.dose(-60, 3)])
        }
        defaults.registeredNovoPens = ["EGDO2U": .init(kind: .bolus)]
        let first = Task { await model.scan(serial: "EGDO2U") }
        while resume == nil { await Task.yield() }
        await model.scan(serial: "EGDO2U")
        XCTAssertEqual(reads, 1)
        XCTAssertEqual(model.state, .idle)
        resume?.resume()
        await first.value
        XCTAssertEqual(model.resultMessage, "1 new bolus to import")
        XCTAssertTrue(try treatments(store).isEmpty)
        model.confirmProposal()
        model.confirmProposal()
        XCTAssertEqual(try treatments(store).count, 1)
    }

    @MainActor
    func testAutomaticProposalOpensManualReviewWithoutRescanningOrWriting() async throws {
        var reads = 0
        let (model, store, defaults) = makeScanModel { _ in
            reads += 1
            return self.result([self.dose(-3, 4), self.dose(-8, 2)])
        }
        defaults.registeredNovoPens = ["EGDO2U": .init(kind: .bolus)]
        await model.scan()

        model.reviewProposal()
        let entries = try XCTUnwrap(model.review?.entries)
        XCTAssertEqual(entries.map(\.suggestedImport), [true, false])
        XCTAssertTrue(try treatments(store).isEmpty)
        XCTAssertEqual(reads, 1)
        XCTAssertTrue(model.confirmReview(importing: Set(entries.map(\.id))))
        XCTAssertEqual(try treatments(store).map(\.value), [4, 2])
    }

    @MainActor
    func testReviewModePreselectsDosesAndDismissalWritesNothing() async throws {
        let (model, store, defaults) = makeScanModel { _ in
            self.result([self.dose(-3, 4), self.dose(-13, 2), self.dose(-24, 1)])
        }
        defaults.registeredNovoPens = ["EGDO2U": .init(kind: .bolus, importMode: .review)]
        await model.scan()

        XCTAssertEqual(model.review?.entries.map(\.suggestedImport), [true, false, true])
        XCTAssertFalse(model.isShowingResult)
        XCTAssertTrue(try treatments(store).isEmpty)
        XCTAssertEqual(defaults.nightscoutTreatmentsUpdateCounter, 0)
        model.review = nil

        await model.scan()
        XCTAssertEqual(model.review?.entries.count, 3)
        XCTAssertTrue(try treatments(store).isEmpty)
    }

    @MainActor
    func testReviewOverridesBothSelectionsAndRemembersPurge() async throws {
        let (model, store, defaults) = makeScanModel { _ in
            self.result([self.dose(-3, 4), self.dose(-8, 2), self.dose(-60, 1)])
        }
        defaults.registeredNovoPens = ["EGDO2U": .init(kind: .bolus, importMode: .review)]
        await model.scan(serial: "EGDO2U")
        let entries = try XCTUnwrap(model.review?.entries)
        XCTAssertTrue(model.confirmReview(importing: Set(entries.prefix(2).map(\.id))))
        XCTAssertNil(model.review)
        XCTAssertFalse(model.isShowingResult)
        XCTAssertEqual(try treatments(store).map(\.value), [4, 2])
        XCTAssertEqual(NovoPenScanHistory(defaults: defaults).scans(for: "EGDO2U").first?.outcome?.purgeShotsIgnored, 1)

        await model.scan(serial: "EGDO2U")
        XCTAssertNil(model.review)
        XCTAssertEqual(model.state, .done(message: "0 new boluses imported"))
        model.isShowingResult = false
        defaults.registeredNovoPens = ["EGDO2U": .init(kind: .bolus)]
        await model.scan(serial: "EGDO2U")
        XCTAssertEqual(try treatments(store).map(\.value), [4, 2])
    }

    @MainActor
    func testReviewShowsOnlyEntriesAfterAutomaticScan() async throws {
        let earlier = dose(-120, 8)
        let earlierPurge = dose(-125, 2)
        var doses = [earlier, earlierPurge]
        let (model, store, defaults) = makeScanModel { _ in self.result(doses) }
        defaults.registeredNovoPens = ["EGDO2U": .init(kind: .bolus)]
        await model.scan()
        model.confirmProposal()
        XCTAssertEqual(try treatments(store).map(\.value), [8])
        model.isShowingResult = false

        defaults.registeredNovoPens = ["EGDO2U": .init(kind: .bolus, importMode: .review)]
        doses = [dose(-20, 3), dose(-25, 2)] + doses
        await model.scan()
        XCTAssertEqual(model.review?.entries.map { $0.dose.units }, [3, 2])
        XCTAssertEqual(model.review?.entries.map(\.suggestedImport), [true, false])
    }

    @MainActor
    func testReviewBoundaryKeepsNewEntryInSamePenSecond() async throws {
        let original = dose(-60, 8)
        var doses = [original]
        let (model, _, defaults) = makeScanModel { _ in self.result(doses) }
        defaults.registeredNovoPens = ["EGDO2U": .init(kind: .bolus, importMode: .review)]
        await model.scan()
        let id = try XCTUnwrap(model.review?.entries.first?.id)
        XCTAssertTrue(model.confirmReview(importing: [id]))

        doses = [dose(-60, 3), original]
        NovoPenScanHistory(defaults: defaults).clear(for: "EGDO2U")
        await model.scan()
        XCTAssertEqual(model.review?.entries.map { $0.dose.units }, [3])
    }

    @MainActor
    func testReviewWithoutPreviousScanStartsToday() async throws {
        let (importer, _, _) = makeImporter()
        let yesterday = Calendar.current.startOfDay(for: now).addingTimeInterval(-1)
        let old = NovoPenDoseRecord(date: yesterday, units: 7, relativeTime: 50)
        let read = result([dose(-20, 3), old])
        let entries = try importer.reviewEntries(for: read, pen: .init(kind: .bolus, importMode: .review))
        XCTAssertEqual(entries.map { $0.dose.units }, [3])
    }

    @MainActor
    func testReviewOfPartialScanRequiresRetry() async throws {
        let (model, store, defaults) = makeScanModel { _ in
            self.result([self.dose(-60, 3)], completed: false)
        }
        defaults.registeredNovoPens = ["EGDO2U": .init(kind: .bolus, importMode: .review)]
        await model.scan(serial: "EGDO2U")
        XCTAssertNil(model.review)
        XCTAssertFalse(model.isShowingResult)
        XCTAssertTrue(try treatments(store).isEmpty)
        XCTAssertEqual(NovoPenScanHistory(defaults: defaults).scans(for: "EGDO2U").first?.status, .partial)
    }

    @MainActor
    func testConflictingPenSerialAndInsulinNameCannotHideDose() throws {
        let (importer, store, _) = makeImporter()
        let read = result([dose(-30, 3)])
        let pen = NovoPenRegistration(kind: .bolus, insulinName: "Rapid")
        let row = storedRow(store, -30, 3)
        for notes in ["PEN OTHER NovoPen", "Different"] {
            row.notes = notes
            XCTAssertTrue(store.saveChangesSynchronously())
            XCTAssertEqual(try importer.reviewEntries(for: read, pen: pen).map(\.suggestedImport), [true])
        }
        row.notes = "PEN EGDO2U NovoPen"
        XCTAssertTrue(store.saveChangesSynchronously())
        XCTAssertTrue(try importer.reviewEntries(for: read, pen: pen).isEmpty)
    }

    @MainActor
    func testAmbiguousLegacyDoseNeedsReviewAndIsNotAPurge() async throws {
        let read = result([dose(-30, 3)])
        let (model, store, defaults) = makeScanModel { _ in read }
        defaults.registeredNovoPens = ["EGDO2U": .init(kind: .bolus), "OTHER": .init(kind: .bolus)]
        let row = storedRow(store, -30, 3)
        await model.scan()
        XCTAssertNil(model.proposal)
        XCTAssertEqual(model.review?.entries.map(\.possibleDuplicate), [true])
        XCTAssertEqual(model.review?.entries.map(\.suggestedImport), [false])
        model.review = nil
        await model.scan()
        XCTAssertTrue(model.confirmReview(importing: []))
        XCTAssertNil(row.penDoseIdentifier)
        XCTAssertEqual(try treatments(store).count, 1)
        XCTAssertEqual(NovoPenScanHistory(defaults: defaults).scans(for: read.serial).first?.outcome?.purgeShotsIgnored, 0)
    }

    @MainActor
    func testAmbiguousDoseCanBeConfirmedAsSeparateInjection() async throws {
        let read = result([dose(-30, 3)])
        let (model, store, defaults) = makeScanModel { _ in read }
        defaults.registeredNovoPens = ["EGDO2U": .init(kind: .bolus, insulinName: "Rapid"),
                                       "OTHER": .init(kind: .bolus, insulinName: "Rapid")]
        let row = storedRow(store, -30, 3)
        row.notes = "Rapid"
        XCTAssertTrue(store.saveChangesSynchronously())
        await model.scan()
        let entry = try XCTUnwrap(model.review?.entries.first)
        XCTAssertTrue(model.confirmReview(importing: [entry.id]))
        XCTAssertEqual(try treatments(store).count, 2)
        XCTAssertNil(row.penDoseIdentifier)
    }

    @MainActor
    func testReviewSkipsLegacyNightscoutMatchWithoutAttachingIdentifier() async throws {
        let (model, store, defaults) = makeScanModel { _ in self.result([self.dose(-60, 3)]) }
        defaults.registeredNovoPens = ["EGDO2U": .init(kind: .bolus, importMode: .review)]
        let downloaded = storedRow(store, -60, 3)
        await model.scan()
        XCTAssertNil(model.review)
        XCTAssertNil(downloaded.penDoseIdentifier)
        XCTAssertEqual(try treatments(store).count, 1)
    }

    @MainActor
    func testLegacyMatchDoesNotSuppressNearbyDoseOnNextScan() async throws {
        let earlier = dose(-60, 3)
        var doses = [earlier]
        let (model, store, defaults) = makeScanModel { _ in self.result(doses) }
        defaults.registeredNovoPens = ["EGDO2U": .init(kind: .bolus)]
        let downloaded = storedRow(store, -60, 3)
        await model.scan()
        XCTAssertNil(model.proposal)
        XCTAssertNil(downloaded.penDoseIdentifier)
        model.isShowingResult = false

        doses.insert(dose(-30, 3), at: 0)
        await model.scan()
        XCTAssertEqual(model.proposal?.entries.map(\.dose.relativeTime), [doses[0].relativeTime])
        model.confirmProposal()
        XCTAssertEqual(try treatments(store).map(\.value), [3, 3])
        XCTAssertNil(downloaded.penDoseIdentifier)
    }

    @MainActor
    func testSecondPendingReviewCannotReimportConfirmedPurge() async throws {
        let read = result([dose(-30, 8), dose(-34, 2)])
        let (first, store, defaults) = makeScanModel { _ in read }
        let second = NovoPenScanModel(importer: NovoPenDoseImporter(coreDataManager: store, defaults: defaults, now: { self.now }),
                                     defaults: defaults, read: { _ in read })
        defaults.registeredNovoPens = ["EGDO2U": .init(kind: .bolus, importMode: .review)]
        await first.scan()
        await second.scan()
        let firstEntries = try XCTUnwrap(first.review?.entries)
        let secondEntries = try XCTUnwrap(second.review?.entries)

        XCTAssertTrue(first.confirmReview(importing: Set(firstEntries.filter(\.suggestedImport).map(\.id))))
        XCTAssertTrue(second.confirmReview(importing: Set(secondEntries.map(\.id))))
        XCTAssertEqual(try treatments(store).map(\.value), [8])
    }

    @MainActor
    func testReadErrorIsLoggedWithoutResultAlert() async throws {
        let (model, store, defaults) = makeScanModel { _ in throw NovoPenError.status(0x6A82) }
        defaults.registeredNovoPens = ["EGDO2U": .init(kind: .bolus)]
        await model.scan(serial: "EGDO2U")
        let scan = NovoPenScanHistory(defaults: defaults).scans(for: "EGDO2U").first
        XCTAssertEqual(scan?.status, .failed)
        XCTAssertEqual(scan?.apduStatus, 0x6A82)
        XCTAssertFalse(model.isShowingResult)
        XCTAssertNil(model.resultMessage)
        XCTAssertEqual(try treatments(store).count, 0)
    }

    @MainActor
    func testCancelledScanReturnsToIdle() async throws {
        let (model, _, defaults) = makeScanModel { _ in throw CancellationError() }
        defaults.registeredNovoPens = ["EGDO2U": .init(kind: .bolus)]
        await model.scan(serial: "EGDO2U")
        XCTAssertEqual(model.state, .idle)
        XCTAssertEqual(NovoPenScanHistory(defaults: defaults).scans(for: "EGDO2U").first?.status, .cancelled)
    }

    // MARK: - Helpers

    @MainActor
    private func makeImporter(name: String = #function) -> (NovoPenDoseImporter, CoreDataManager, UserDefaults) {
        let defaults = UserDefaults(suiteName: name)!
        defaults.removePersistentDomain(forName: name)
        addTeardownBlock { defaults.removePersistentDomain(forName: name) }
        let store = CoreDataManager(inMemoryModelName: ConstantsCoreData.modelName)
        let fixed = now
        return (NovoPenDoseImporter(coreDataManager: store, defaults: defaults, now: { fixed }), store, defaults)
    }

    /// A dose `offset` seconds from `now`; the relative time stays unique per offset.
    private func dose(_ offset: TimeInterval, _ units: Double) -> NovoPenDoseRecord {
        NovoPenDoseRecord(date: now.addingTimeInterval(offset), units: units, relativeTime: UInt32(1_000_000 + offset))
    }

    private func result(_ doses: [NovoPenDoseRecord], model: String = "Novo Nordisk A/S NovoPen", skipped: Int = 0, completed: Bool = true, serial: String = "EGDO2U") -> NovoPenReadResult {
        NovoPenReadResult(serial: serial, model: model, doses: doses, skipped: skipped, completed: completed)
    }

    @MainActor
    private func makeScanModel(name: String = #function, read: @escaping (_ isKnown: @escaping (String) -> Bool) async throws -> NovoPenReadResult) -> (NovoPenScanModel, CoreDataManager, UserDefaults) {
        let (importer, store, defaults) = makeImporter(name: name)
        return (NovoPenScanModel(importer: importer, defaults: defaults, read: read), store, defaults)
    }

    /// A pen row as Nightscout downloads it: Nightscout id, no `penDoseIdentifier`.
    @MainActor
    private func storedRow(_ store: CoreDataManager, _ offset: TimeInterval, _ units: Double) -> TreatmentEntry {
        let row = TreatmentEntry(id: UUID().uuidString + TreatmentType.Insulin.idExtension(), date: now.addingTimeInterval(offset), value: units,
                                 treatmentType: .Insulin, nightscoutEventType: "Correction Bolus", enteredBy: NovoPenDoseImporter.enteredBy,
                                 nsManagedObjectContext: store.mainManagedObjectContext)
        XCTAssertTrue(store.saveChangesSynchronously())
        return row
    }

    /// Newest first, as the pen's log.
    @MainActor
    private func treatments(_ store: CoreDataManager) throws -> [TreatmentEntry] {
        let request: NSFetchRequest<TreatmentEntry> = TreatmentEntry.fetchRequest()
        request.sortDescriptors = [NSSortDescriptor(key: "date", ascending: false)]
        return try store.mainManagedObjectContext.fetch(request)
    }

    // MARK: - Device management and import preferences

    @MainActor
    func testExistingPensCanChangeKindAndBeForgotten() {
        let defaults = makeNovoPenDefaults()
        let a = NovoPenRegistration(kind: .bolus)
        let b = NovoPenRegistration(kind: .basal)
        defaults.registeredNovoPens = ["A1": a, "B2": b]
        let devices = NovoPenDevicesModel(defaults: defaults)
        XCTAssertEqual(devices.pens, ["A1": a, "B2": b])

        let updated = NovoPenRegistration(kind: .basal, model: .novoPen6, colour: .silver, insulinName: "Levemir")
        devices.save(updated, for: "A1")
        XCTAssertEqual(NovoPenDevicesModel(defaults: defaults).pens, ["A1": updated, "B2": b])
        devices.save(nil, for: "A1")
        XCTAssertEqual(devices.pens, ["B2": b])
        devices.save(nil, for: "B2")
        XCTAssertTrue(devices.pens.isEmpty)
        XCTAssertTrue(defaults.registeredNovoPens.isEmpty)
    }

    @MainActor
    func testRestoredRegistrationUpdatesDevices() async {
        let defaults = makeNovoPenDefaults()
        let devices = NovoPenDevicesModel(defaults: defaults)
        let updated = expectation(description: "Restored pen listed in Devices")
        let observation = devices.$pens.dropFirst().sink { pens in
            if pens["A1"]?.insulinName == "Fiasp" { updated.fulfill() }
        }

        defaults.set(["A1": ["kind": "bolus", "insulinName": "Fiasp"]], forKey: UserDefaults.Key.novoPenRegistrations.rawValue)
        await fulfillment(of: [updated], timeout: 2)
        observation.cancel()
    }

    private func makeNovoPenDefaults(name: String = #function) -> UserDefaults {
        let defaults = UserDefaults(suiteName: name)!
        defaults.removePersistentDomain(forName: name)
        addTeardownBlock { defaults.removePersistentDomain(forName: name) }
        return defaults
    }

    @MainActor
    func testDeletingNovoPenDoseInTreatmentsDoesNotReimportIt() throws {
        let (importer, store, _) = makeImporter()
        let read = result([dose(-30, 2)])
        _ = try importer.importDoses(read, kind: .bolus)

        let dose = try XCTUnwrap(try treatments(store).first)
        XCTAssertTrue(TreatmentSnapshot(treatmentEntry: dose).isNovoPenDose)
        XCTAssertTrue(TreatmentEditorViewModel(coreDataManager: store, treatmentToEdit: dose).deleteTreatment())
        XCTAssertTrue(dose.treatmentdeleted)
        XCTAssertEqual(try importer.importDoses(read, kind: .bolus).created, 0)
    }

    @MainActor
    func testScanHistoryKeepsRecentRecordsAndClearsOnePenOnly() {
        let defaults = makeNovoPenDefaults()
        let history = NovoPenScanHistory(defaults: defaults)
        history.append(.init(serial: "B", scannedAt: now, status: .cancelled))
        for index in 0..<24 {
            history.append(.init(serial: "A", scannedAt: now.addingTimeInterval(Double(index)), status: .partial,
                                 diagnostic: .transferRefused, transferResponse: 1))
        }

        let restored = NovoPenScanHistory(defaults: defaults)
        let scans = restored.scans(for: "A")
        XCTAssertEqual(scans.count, 20)
        XCTAssertEqual(scans.first?.scannedAt, now.addingTimeInterval(23))
        XCTAssertEqual(scans.last?.scannedAt, now.addingTimeInterval(4))
        XCTAssertEqual(scans.first?.transferResponse, 1)
        XCTAssertEqual(scans.first?.diagnostic, .transferRefused)

        restored.clear(for: "A")
        XCTAssertTrue(history.scans(for: "A").isEmpty)
        XCTAssertEqual(history.scans(for: "B").map(\.status), [.cancelled])
        XCTAssertFalse(BackupService.isPortableSetting(NovoPenScanHistory.storageKey))
    }

    @MainActor
    func testAppInfoListsNovoPenConfigurationAndLatestScan() {
        let defaults = makeNovoPenDefaults()
        XCTAssertEqual(Trace.novoPenDeviceInfo(in: defaults), ["", "    No NovoPen devices configured"])

        defaults.registeredNovoPens = [
            "SECOND": .init(kind: .basal),
            "FIRST": .init(kind: .bolus, model: .echoPlus, colour: .red, insulinName: "Novo\nRapid", importMode: .review)
        ]
        let history = NovoPenScanHistory(defaults: defaults)
        history.append(.init(serial: "FIRST", scannedAt: now.addingTimeInterval(-60), status: .completed))
        history.append(.init(serial: "FIRST", scannedAt: now, status: .partial, diagnostic: .connectionInterrupted))
        let timestamp = now.toStringForTrace(timeStyle: .medium, dateStyle: .medium)
        XCTAssertEqual(Trace.novoPenDeviceInfo(in: defaults), [
            "",
            "    Model: NovoPen Echo Plus",
            "        Serial number: FIRST",
            "        Pen colour: \(NovoPenBodyColour.red.title)",
            "        Treatment type: \(NovoPenPenKind.bolus.title)",
            "        Insulin name: Novo Rapid",
            "        \(Texts_NovoPen.importMode): \(NovoPenImportMode.review.title)",
            "        \(Texts_NovoPen.purgeLimit): \(NovoPenPurgeLimit.two.title)",
            "        Dose increment: \(0.5.formatted()) U",
            "        Maximum dose: \(30.formatted()) U",
            "        Last scan: \(timestamp) (\(NovoPenScanRecord.Status.partial.title))",
            "        Last scan diagnostic: \(Texts_NovoPen.connectionInterrupted) [connectionInterrupted]",
            "",
            "    Model: \(Texts_Common.unknown)",
            "        Serial number: SECOND",
            "        Pen colour: \(Texts_Common.unknown)",
            "        Treatment type: \(NovoPenPenKind.basal.title)",
            "        Insulin name: Not set",
            "        \(Texts_NovoPen.importMode): \(NovoPenImportMode.automatic.title)",
            "        \(Texts_NovoPen.purgeLimit): \(NovoPenPurgeLimit.two.title)",
            "        Last scan: None recorded"
        ])
    }

    func testNovoPenTranslationsArePackaged() throws {
        let locales = ["ar", "da", "de", "el", "en", "es", "fi", "fr", "it", "nl", "pl-PL", "pt", "ru", "sl", "sv", "tr", "uk", "zh"]
        for locale in locales {
            let resource = try XCTUnwrap(Bundle.main.url(forResource: locale, withExtension: "lproj"), locale)
            let localized = try XCTUnwrap(Bundle(url: resource), locale)
            XCTAssertNotEqual(localized.localizedString(forKey: "novopen_scanComplete", value: nil, table: "Treatments"),
                              "novopen_scanComplete", locale)
            for key in ["novopen_importMode", "novopen_automaticImport", "novopen_reviewImport", "novopen_importBolus", "novopen_importBasal",
                        "novopen_importAction", "novopen_purgeShot", "novopen_possibleDuplicate", "novopen_manualReview", "novopen_proposedBoluses",
                        "novopen_proposedBasal", "novopen_proposedPurgeShots", "novopen_purgeLimit", "novopen_purgeLimitExplanation",
                        "novopen_importedDoses", "novopen_purgeShotsIgnored"] {
                XCTAssertNotEqual(localized.localizedString(forKey: key, value: nil, table: "Treatments"), key, locale)
            }
            let format = localized.localizedString(forKey: "novopen_importedBoluses", value: nil, table: "Treatments")
            XCTAssertTrue(String.localizedStringWithFormat(format, 2).contains("2"), locale)
            XCTAssertTrue(localized.localizedString(forKey: "NFCReaderUsageDescription", value: nil, table: "InfoPlist")
                .contains("NovoPen"), locale)
        }
    }

    func testExistingTreatmentSurvivesV39ToV42Migration() throws {
        let modelDirectory = try XCTUnwrap(Bundle.main.url(forResource: ConstantsCoreData.modelName, withExtension: "momd"))
        let oldModel = try XCTUnwrap(NSManagedObjectModel(contentsOf: modelDirectory.appendingPathComponent("xdrip v39.mom")))
        let newModel = try XCTUnwrap(NSManagedObjectModel(contentsOf: modelDirectory.appendingPathComponent("xdrip v42.mom")))
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let url = directory.appendingPathComponent("migration.sqlite")

        let oldCoordinator = NSPersistentStoreCoordinator(managedObjectModel: oldModel)
        let oldStore = try oldCoordinator.addPersistentStore(ofType: NSSQLiteStoreType, configurationName: nil, at: url)
        let oldContext = NSManagedObjectContext(concurrencyType: .privateQueueConcurrencyType)
        oldContext.persistentStoreCoordinator = oldCoordinator
        try oldContext.performAndWait {
            let treatment = NSEntityDescription.insertNewObject(forEntityName: "TreatmentEntry", into: oldContext)
            treatment.setValue("existing-bolus", forKey: "id")
            treatment.setValue(2.5, forKey: "value")
            try oldContext.save()
        }
        try oldCoordinator.remove(oldStore)

        let newCoordinator = NSPersistentStoreCoordinator(managedObjectModel: newModel)
        _ = try newCoordinator.addPersistentStore(ofType: NSSQLiteStoreType, configurationName: nil, at: url, options: [
            NSMigratePersistentStoresAutomaticallyOption: true,
            NSInferMappingModelAutomaticallyOption: true
        ])
        let newContext = NSManagedObjectContext(concurrencyType: .privateQueueConcurrencyType)
        newContext.persistentStoreCoordinator = newCoordinator
        try newContext.performAndWait {
            let treatment = try XCTUnwrap(newContext.fetch(TreatmentEntry.fetchRequest()).first)
            XCTAssertEqual(treatment.id, "existing-bolus")
            XCTAssertEqual(treatment.value, 2.5)
            XCTAssertNil(treatment.penDoseIdentifier)
        }
    }

    // MARK: - Backup of TreatmentEntry.penDoseIdentifier

    @MainActor
    func testBackupRoundTripKeepsDistinctPenDosesWithTheSameFingerprint() async throws {
        let source = CoreDataManager(inMemoryModelName: ConstantsCoreData.modelName)
        let treatment = TreatmentEntry(date: now, value: 3, valueSecondary: 0, treatmentType: .Insulin,
            nightscoutEventType: "Correction Bolus", enteredBy: "NovoPen", notes: "Fiasp",
            nsManagedObjectContext: source.mainManagedObjectContext)
        treatment.penDoseIdentifier = "SERIAL1:Open331:3.0"
        let secondDose = TreatmentEntry(date: now.addingTimeInterval(1), value: 3, valueSecondary: 0, treatmentType: .Insulin,
            nightscoutEventType: "Correction Bolus", enteredBy: "NovoPen", notes: "Fiasp",
            nsManagedObjectContext: source.mainManagedObjectContext)
        let nightscoutID = "nightscout-dose" + TreatmentType.Insulin.idExtension()
        secondDose.id = nightscoutID
        secondDose.penDoseIdentifier = "SERIAL1:Open332:3.0"
        let expectedIDs: Set<String> = ["SERIAL1:Open331:3.0", "SERIAL1:Open332:3.0"]
        XCTAssertTrue(source.saveChangesSynchronously())
        let exporter = BackupService(coreDataManager: source)
        let archive = try await exporter.createBackup(options: BackupOptions(
            includesSettings: false, includesAccounts: false, includesBgReadings: false, includesTreatments: true
        ))
        defer { try? FileManager.default.removeItem(at: archive.url) }
        let inspection = try exporter.inspectBackup(at: archive.url)
        XCTAssertEqual(Set(inspection.payload.treatments.compactMap(\.penDoseIdentifier)), expectedIDs)

        let destination = CoreDataManager(inMemoryModelName: ConstantsCoreData.modelName)
        _ = try await BackupService(coreDataManager: destination).restore(
            inspection: inspection, mode: .keepCurrent, restoresSettings: false, restoredAccountCategories: [])
        let restored = try destination.mainManagedObjectContext.fetch(TreatmentEntry.fetchRequest())
        XCTAssertEqual(restored.count, 2)
        XCTAssertEqual(Set(restored.compactMap(\.penDoseIdentifier)), expectedIDs)
        XCTAssertEqual(restored.first?.notes, "Fiasp")

        restored.first?.notes = "Edited name"
        XCTAssertTrue(destination.saveChangesSynchronously())
        _ = try await BackupService(coreDataManager: destination).restore(
            inspection: inspection, mode: .keepCurrent, restoresSettings: false, restoredAccountCategories: [])
        let merged = try destination.mainManagedObjectContext.fetch(TreatmentEntry.fetchRequest())
        XCTAssertEqual(Set(merged.compactMap(\.notes)), ["Edited name", "Fiasp"])
        XCTAssertEqual(merged.count, 2)

        let syncedDestination = CoreDataManager(inMemoryModelName: ConstantsCoreData.modelName)
        let downloadedDose = TreatmentEntry(id: nightscoutID, date: now.addingTimeInterval(1), value: 3,
            treatmentType: .Insulin, nightscoutEventType: "Correction Bolus", enteredBy: "NovoPen", notes: "Fiasp",
            nsManagedObjectContext: syncedDestination.mainManagedObjectContext)
        XCTAssertTrue(syncedDestination.saveChangesSynchronously())
        _ = try await BackupService(coreDataManager: syncedDestination).restore(
            inspection: inspection, mode: .keepCurrent, restoresSettings: false, restoredAccountCategories: [])
        let synced = try syncedDestination.mainManagedObjectContext.fetch(TreatmentEntry.fetchRequest())
        XCTAssertEqual(synced.count, 2)
        XCTAssertEqual(Set(synced.compactMap(\.penDoseIdentifier)), expectedIDs)
        XCTAssertEqual(downloadedDose.penDoseIdentifier, "SERIAL1:Open332:3.0")
    }

    func testOldBackupWithoutPenDoseIdentifierDecodes() throws {
        let treatment = BackupTreatment(
            careLinkSourceIdentifier: nil,
            penDoseIdentifier: "SERIAL1:Open0:2.0",
            date: now,
            enteredBy: "xDrip4iOS NovoPen",
            id: "",
            nightscoutEventType: nil,
            notes: nil,
            treatmentDeleted: false,
            treatmentType: TreatmentType.Insulin.rawValue,
            uploaded: false,
            value: 2,
            valueSecondary: 0
        )
        let encoded = try JSONEncoder().encode(treatment)
        XCTAssertEqual(try JSONDecoder().decode(BackupTreatment.self, from: encoded).penDoseIdentifier,
                       "SERIAL1:Open0:2.0")

        var legacyObject = try XCTUnwrap(JSONSerialization.jsonObject(with: encoded) as? [String: Any])
        legacyObject.removeValue(forKey: "penDoseIdentifier")
        let legacyData = try JSONSerialization.data(withJSONObject: legacyObject)
        XCTAssertNil(try JSONDecoder().decode(BackupTreatment.self, from: legacyData).penDoseIdentifier)
    }
}
