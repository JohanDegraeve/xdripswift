//
//  DataManagementServiceTests.swift
//  xdripTests
//

import Combine
import CoreData
import XCTest
@testable import xdrip

final class DataManagementServiceTests: XCTestCase {
    private let start = Date(timeIntervalSince1970: 1_700_000_000)

    @MainActor private func makeStore(linked: Int, unlinked: Int = 0) throws -> CoreDataManager {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let core = try CoreDataManager(testModelName: ConstantsCoreData.modelName,
                                       persistentStoreURL: directory.appendingPathComponent("history.sqlite"))
        addTeardownBlock {
            try core.disconnectPersistentStoresForTesting()
            try FileManager.default.removeItem(at: directory)
        }

        let context = core.mainManagedObjectContext
        let sensor = Sensor(startDate: start, nsManagedObjectContext: context)
        let calibration = Calibration(timeStamp: start, sensor: sensor, bg: 100, rawValue: 100, adjustedRawValue: 100,
                                      sensorConfidence: 1, rawTimeStamp: start, slope: 1, intercept: 0, distanceFromEstimate: 0,
                                      estimateRawAtTimeOfCalibration: 100, slopeConfidence: 1, deviceName: nil, nsManagedObjectContext: context)
        for index in 0..<(linked + unlinked) {
            let reading = BgReading(timeStamp: start.addingTimeInterval(Double(index) * 60), sensor: sensor,
                                    calibration: index < linked ? calibration : nil, rawData: 100, deviceName: nil,
                                    nsManagedObjectContext: context)
            reading.calibrationFlag = index < linked
        }
        try context.save()
        context.reset()
        let writer = core.privateManagedObjectContext
        try writer.performAndWait {
            try writer.save()
            writer.reset()
        }
        return core
    }

    @MainActor func testDeletingCalibrationKeepsAllLinkedReadingsAndClearsFlags() async throws {
        // More than one enumeration buffer of inverse relationships.
        let core = try makeStore(linked: 288)
        let service = DataManagementService(coreDataManager: core)
        let selection = CleanDataSelection(includesBgReadings: false, includesTreatments: false, includesDeviceStatus: false,
                                           includesCalibrations: true)
        let plan = try await service.deletionPlan(selection: selection, rangeMode: .custom, fromDate: start, throughDate: start)
        let context = core.mainManagedObjectContext
        let retained = try context.fetch(BgReading.fetchRequest())
        XCTAssertTrue(retained.allSatisfy { $0.calibration != nil && $0.calibrationFlag })
        let result = try await service.delete(plan: plan)
        XCTAssertEqual(result.calibrationCount, 1)
        XCTAssertEqual(result.bgReadingCount, 0)
        XCTAssertTrue(retained.allSatisfy { $0.calibration == nil && !$0.calibrationFlag })
        context.reset()
        XCTAssertEqual(try context.count(for: Calibration.fetchRequest()), 0)
        let readings = try context.fetch(BgReading.fetchRequest())
        XCTAssertEqual(readings.count, 288)
        XCTAssertTrue(readings.allSatisfy { $0.calibration == nil && !$0.calibrationFlag })
    }

    @MainActor func testOneLinkedReadingDoesNotLoadUnlinkedHistoryForDeletion() async throws {
        let core = try makeStore(linked: 1, unlinked: 2000)
        let service = DataManagementService(coreDataManager: core)
        let selection = CleanDataSelection(includesBgReadings: true, includesTreatments: false, includesDeviceStatus: false)
        let plan = try await service.deletionPlan(selection: selection, rangeMode: .all, fromDate: nil, throughDate: .now)
        let writer = core.privateManagedObjectContext
        let observer = NotificationCenter.default.publisher(for: .NSManagedObjectContextWillSave, object: writer).sink { _ in
            XCTAssertLessThanOrEqual(writer.deletedObjects.filter { $0 is BgReading }.count, 1)
        }
        defer { observer.cancel() }
        let result = try await service.delete(plan: plan)
        XCTAssertEqual(result.bgReadingCount, 2001)
        XCTAssertEqual(result.calibrationCount, 1)
        XCTAssertEqual(try core.mainManagedObjectContext.count(for: BgReading.fetchRequest()), 0)
        XCTAssertEqual(try core.mainManagedObjectContext.count(for: Calibration.fetchRequest()), 0)
    }

    @MainActor func testDeletingLinkedHistoryInBatchesPreservesCalibrationUsedOutsideRange() async throws {
        let core = try makeStore(linked: 1201)
        let service = DataManagementService(coreDataManager: core)
        let selection = CleanDataSelection(includesBgReadings: true, includesTreatments: false, includesDeviceStatus: false)
        let plan = try await service.deletionPlan(selection: selection, rangeMode: .custom, fromDate: start,
                                                  throughDate: start.addingTimeInterval(1199 * 60))
        let writer = core.privateManagedObjectContext
        let observer = NotificationCenter.default.publisher(for: .NSManagedObjectContextWillSave, object: writer).sink { _ in
            XCTAssertLessThanOrEqual(writer.deletedObjects.filter { $0 is BgReading }.count, 500)
        }
        defer { observer.cancel() }
        let result = try await service.delete(plan: plan)
        XCTAssertEqual(result.bgReadingCount, 1200)
        XCTAssertEqual(result.calibrationCount, 0)
        let readings = try core.mainManagedObjectContext.fetch(BgReading.fetchRequest())
        XCTAssertEqual(readings.count, 1)
        XCTAssertNotNil(readings.first?.calibration)
        XCTAssertEqual(readings.first?.calibrationFlag, true)
    }
}
