//
//  DataManagementService.swift
//  xdrip
//
//  Created by Paul Plant on 13/7/26.
//  Copyright © 2026 Johan Degraeve. All rights reserved.
//

import CoreData
import Foundation
import os

extension Notification.Name {
    static let historicalGlucoseDataDeleted = Notification.Name("historicalGlucoseDataDeleted")
}

// MARK: - Clean Data Models

/// The amount and date range of one historical Core Data entity.
struct CleanDataCategoryInventory: Sendable {
    let count: Int
    let firstDate: Date?
    let lastDate: Date?
}

/// A read-only summary of the historical data held in Core Data.
struct CleanDataInventory: Sendable {
    let bgReadings: CleanDataCategoryInventory
    let treatments: CleanDataCategoryInventory
    let deviceStatus: CleanDataCategoryInventory
    let calibrations: CleanDataCategoryInventory
    let devices: Int
    let sensors: Int
    let storeSizeInBytes: Int64
}

enum CleanDataRangeMode: String, CaseIterable, Identifiable, Sendable {
    case keepRecent
    case custom
    case all

    var id: Self { self }

    var title: String {
        switch self {
        case .keepRecent: Texts_SettingsView.cleanDataKeepRecent
        case .custom: Texts_SettingsView.cleanDataDateRange
        case .all: Texts_SettingsView.cleanDataDeleteAll
        }
    }
}

/// The data categories explicitly selected by the user.
struct CleanDataSelection: Sendable {
    let includesBgReadings: Bool
    let includesTreatments: Bool
    let includesDeviceStatus: Bool
    var includesCalibrations = false

    var hasSelection: Bool {
        includesBgReadings || includesTreatments || includesDeviceStatus || includesCalibrations
    }
}

/// An immutable, counted deletion plan shown to the user before confirmation.
struct CleanDataDeletionPlan: Sendable {
    let selection: CleanDataSelection
    let rangeMode: CleanDataRangeMode
    let fromDate: Date?
    let throughDate: Date
    let bgReadingCount: Int
    let treatmentCount: Int
    let deviceStatusCount: Int
    let calibrationCount: Int
    let createdAt: Date

    var totalSelectedRecordCount: Int {
        bgReadingCount + treatmentCount + deviceStatusCount + calibrationCount
    }
}

/// The actual records removed after the confirmed deletion has completed.
struct CleanDataDeletionResult: Sendable {
    let bgReadingCount: Int
    let treatmentCount: Int
    let deviceStatusCount: Int
    let calibrationCount: Int
    let completedAt: Date
    let storeSizeBeforeInBytes: Int64
    let storeSizeAfterInBytes: Int64
    let oldestRemainingBgReadingDate: Date?
    let oldestRemainingTreatmentDate: Date?
}

enum CleanDataError: LocalizedError {
    case invalidDateRange
    case noDataSelected
    case noMatchingData
    case storedDataChanged
    case unableToDeleteData

    var errorDescription: String? {
        switch self {
        case .invalidDateRange:
            Texts_SettingsView.cleanDataInvalidDateRangeError
        case .noDataSelected:
            Texts_SettingsView.cleanDataNoSelectionError
        case .noMatchingData:
            Texts_SettingsView.cleanDataNoMatchingDataError
        case .storedDataChanged:
            Texts_SettingsView.cleanDataChangedError
        case .unableToDeleteData:
            Texts_SettingsView.cleanDataDeleteFailedError
        }
    }
}

// MARK: - Clean Data Service

/// Counts and permanently removes selected historical data without changing settings or active device state.
final class DataManagementService: @unchecked Sendable {
    private let coreDataManager: CoreDataManager
    private let log = OSLog(subsystem: ConstantsLog.subSystem, category: ConstantsLog.categoryDataManagement)

    init(coreDataManager: CoreDataManager) {
        self.coreDataManager = coreDataManager
    }

    // MARK: - Inventory and Preview

    /// Returns the current on-disk Core Data size for compact read-only summaries.
    func currentStoreSizeInBytes() -> Int64 {
        let context = coreDataManager.privateManagedObjectContext
        var storeSizeInBytes = Int64(0)
        context.performAndWait {
            storeSizeInBytes = self.storeSizeInBytes(on: context)
        }
        return storeSizeInBytes
    }

    func inventory() async throws -> CleanDataInventory {
        let startedAt = Date()
        try savePendingChanges()
        let context = coreDataManager.privateManagedObjectContext
        let inventory = try await context.perform {
            let bgReadings = try self.bgReadingInventory(on: context)
            let treatments = try self.treatmentInventory(on: context)
            let deviceStatus = try self.deviceStatusInventory(on: context)
            let calibrations = try self.calibrationInventory(on: context)
            return CleanDataInventory(
                bgReadings: bgReadings,
                treatments: treatments,
                deviceStatus: deviceStatus,
                calibrations: calibrations,
                devices: try context.count(for: BLEPeripheral.fetchRequest()),
                sensors: try context.count(for: Sensor.fetchRequest()),
                storeSizeInBytes: self.storeSizeInBytes(on: context)
            )
        }
        trace(
            "in cleanDataInventory, completed. duration = %{public}@ ms, store bytes = %{public}@, BG readings = %{public}@, treatments = %{public}@, Nightscout devicestatus = %{public}@, calibrations = %{public}@, devices = %{public}@, sensors = %{public}@",
            log: log,
            category: ConstantsLog.categoryDataManagement,
            type: .info,
            elapsedMilliseconds(since: startedAt),
            inventory.storeSizeInBytes.description,
            inventory.bgReadings.count.description,
            inventory.treatments.count.description,
            inventory.deviceStatus.count.description,
            inventory.calibrations.count.description,
            inventory.devices.description,
            inventory.sensors.description
        )
        return inventory
    }

    func deletionPlan(
        selection: CleanDataSelection,
        rangeMode: CleanDataRangeMode,
        fromDate: Date?,
        throughDate: Date
    ) async throws -> CleanDataDeletionPlan {
        guard selection.hasSelection else { throw CleanDataError.noDataSelected }
        if let fromDate, fromDate > throughDate { throw CleanDataError.invalidDateRange }

        try savePendingChanges()
        let context = coreDataManager.privateManagedObjectContext
        let counts = try await context.perform {
            let bgReadingCount = selection.includesBgReadings
                ? try context.count(for: self.bgReadingFetchRequest(fromDate: fromDate, throughDate: throughDate))
                : 0
            let treatmentCount = selection.includesTreatments
                ? try context.count(for: self.treatmentFetchRequest(
                    fromDate: fromDate,
                    throughDate: throughDate,
                    includesUndatedTreatments: rangeMode == .all
                ))
                : 0
            let calibrationRequest = self.calibrationDeletionRequest(selection: selection, fromDate: fromDate, throughDate: throughDate)
            let calibrationCount = try calibrationRequest.map { try context.count(for: $0) } ?? 0
            let deviceStatusCount = selection.includesDeviceStatus
                ? try context.count(for: self.nightscoutDeviceStatusFetchRequest(fromDate: fromDate, throughDate: throughDate))
                : 0
            return (bgReadingCount, treatmentCount, deviceStatusCount, calibrationCount)
        }
        guard counts.0 + counts.1 + counts.2 + counts.3 > 0 else { throw CleanDataError.noMatchingData }

        let plan = CleanDataDeletionPlan(
            selection: selection,
            rangeMode: rangeMode,
            fromDate: fromDate,
            throughDate: throughDate,
            bgReadingCount: counts.0,
            treatmentCount: counts.1,
            deviceStatusCount: counts.2,
            calibrationCount: counts.3,
            createdAt: Date()
        )
        trace(
            "in cleanDataDeletionPlan, preview created. mode = %{public}@, from = %{public}@, through = %{public}@, BG readings = %{public}@, treatments = %{public}@, Nightscout devicestatus = %{public}@, calibrations = %{public}@",
            log: log,
            category: ConstantsLog.categoryDataManagement,
            type: .info,
            rangeMode.rawValue,
            fromDate?.description(with: .current) ?? "earliest stored data",
            throughDate.description(with: .current),
            plan.bgReadingCount.description,
            plan.treatmentCount.description,
            plan.deviceStatusCount.description,
            plan.calibrationCount.description
        )
        return plan
    }

    // MARK: - Confirmed Deletion

    func delete(plan: CleanDataDeletionPlan) async throws -> CleanDataDeletionResult {
        let startedAt = Date()
        try savePendingChanges()

        let context = coreDataManager.privateManagedObjectContext
        let execution = try await context.perform {
            let storeSizeBeforeInBytes = self.storeSizeInBytes(on: context)
            let readingRequest = plan.selection.includesBgReadings
                ? self.bgReadingFetchRequest(fromDate: plan.fromDate, throughDate: plan.throughDate)
                : nil
            let treatmentRequest = plan.selection.includesTreatments
                ? self.treatmentFetchRequest(fromDate: plan.fromDate, throughDate: plan.throughDate, includesUndatedTreatments: plan.rangeMode == .all)
                : nil
            let deviceStatusRequest = plan.selection.includesDeviceStatus
                ? self.nightscoutDeviceStatusFetchRequest(fromDate: plan.fromDate, throughDate: plan.throughDate)
                : nil
            let calibrationRequest = self.calibrationDeletionRequest(selection: plan.selection, fromDate: plan.fromDate, throughDate: plan.throughDate)
            let requests = [readingRequest, treatmentRequest, deviceStatusRequest, calibrationRequest]
            let counts = try requests.map { request in
                try request.map { try context.count(for: $0) } ?? 0
            }
            guard counts == [plan.bgReadingCount, plan.treatmentCount, plan.deviceStatusCount, plan.calibrationCount] else {
                throw CleanDataError.storedDataChanged
            }

            // A later failure must still invalidate objects removed by earlier, committed batches.
            var deleted = [NSManagedObjectID]()
            var updated = [NSManagedObjectID]()
            let result = Result {
                if let readingRequest {
                    let linked = BgReading.fetchRequest()
                    linked.predicate = NSCompoundPredicate(andPredicateWithSubpredicates:
                        [readingRequest.predicate, NSPredicate(format: "calibration != nil")].compactMap { $0 }
                    )
                    // Only linked readings need Core Data to maintain the inverse Deny relationship.
                    try self.deleteInBatches(linked, on: context, deleted: &deleted, updated: &updated) { reading in
                        reading.calibration = nil
                    }
                }

                for request in [readingRequest, treatmentRequest, deviceStatusRequest].compactMap({ $0 }) {
                    deleted.append(contentsOf: try self.executeBatchDelete(fetchRequest: request, on: context))
                }

                if let calibrationRequest, plan.calibrationCount > 0 {
                    // The unused calibration predicate only depends on readings outside the deleted range.
                    let calibrations = Calibration.fetchRequest()
                    calibrations.predicate = calibrationRequest.predicate
                    try self.deleteInBatches(calibrations, on: context, deleted: &deleted, updated: &updated) { calibration in
                        // Clearing the inverse mutates bgreadings, so enumerate a snapshot.
                        for case let reading as BgReading in calibration.bgreadings.allObjects {
                            reading.calibration = nil
                            reading.calibrationFlag = false
                        }
                    }
                }

                return CleanDataDeletionResult(
                    bgReadingCount: plan.bgReadingCount,
                    treatmentCount: plan.treatmentCount,
                    deviceStatusCount: plan.deviceStatusCount,
                    calibrationCount: plan.calibrationCount,
                    completedAt: Date(),
                    storeSizeBeforeInBytes: storeSizeBeforeInBytes,
                    storeSizeAfterInBytes: self.storeSizeInBytes(on: context),
                    oldestRemainingBgReadingDate: try self.bgReadingInventory(on: context).firstDate,
                    oldestRemainingTreatmentDate: try self.treatmentInventory(on: context).firstDate
                )
            }
            return (result, deleted, updated)
        }

        mergeStoreChanges(deleted: execution.1, updated: execution.2)
        let result = try execution.0.get()
        if result.calibrationCount > 0 || result.bgReadingCount > 0 {
            await MainActor.run {
                NotificationCenter.default.post(name: .historicalGlucoseDataDeleted, object: nil)
            }
        }
        trace(
            "in cleanDataDelete, completed. duration = %{public}@ ms, BG readings = %{public}@, treatments = %{public}@, Nightscout devicestatus = %{public}@, calibrations = %{public}@, store bytes before = %{public}@, store bytes after = %{public}@",
            log: log,
            category: ConstantsLog.categoryDataManagement,
            type: .info,
            troubleshooting: .standard(.dataManagement(.deletionCompleted(itemCount: result.bgReadingCount + result.treatmentCount + result.deviceStatusCount + result.calibrationCount))),
            elapsedMilliseconds(since: startedAt),
            result.bgReadingCount.description,
            result.treatmentCount.description,
            result.deviceStatusCount.description,
            result.calibrationCount.description,
            result.storeSizeBeforeInBytes.description,
            result.storeSizeAfterInBytes.description
        )
        return result
    }

    func deleteNightscoutLoopData(throughDate: Date) async throws -> (deviceStatusCount: Int, profileCount: Int) {
        try savePendingChanges()
        let context = coreDataManager.privateManagedObjectContext
        let execution = try await context.perform {
            var deletedIDs = [NSManagedObjectID]()

            let deviceStatusResult = try self.executeBatchDelete(
                fetchRequest: self.nightscoutDeviceStatusFetchRequest(throughDate: throughDate),
                on: context
            )
            deletedIDs.append(contentsOf: deviceStatusResult)

            let profileRequest: NSFetchRequest<NightscoutProfileEntry> = NightscoutProfileEntry.fetchRequest()
            profileRequest.predicate = NSPredicate(format: "startDate < %@", throughDate as NSDate)
            profileRequest.sortDescriptors = [NSSortDescriptor(key: #keyPath(NightscoutProfileEntry.startDate), ascending: false)]

            // A profile continues to apply after its start date. Preserve the newest
            // pre-cutoff profile so reports retain the schedule active at the boundary.
            let profiles = Array(try context.fetch(profileRequest).dropFirst())
            profiles.forEach { context.delete($0) }
            try context.save()
            deletedIDs.append(contentsOf: profiles.map(\.objectID))

            return (deviceStatusResult.count, profiles.count, deletedIDs)
        }

        mergeStoreChanges(deleted: execution.2)
        return (execution.0, execution.1)
    }

    // MARK: - Fetch Requests

    private func bgReadingFetchRequest(fromDate: Date?, throughDate: Date) -> NSFetchRequest<NSFetchRequestResult> {
        let request = NSFetchRequest<NSFetchRequestResult>(entityName: "BgReading")
        request.predicate = datePredicate(key: #keyPath(BgReading.timeStamp), fromDate: fromDate, throughDate: throughDate)
        return request
    }

    private func treatmentFetchRequest(
        fromDate: Date?,
        throughDate: Date,
        includesUndatedTreatments: Bool
    ) -> NSFetchRequest<NSFetchRequestResult> {
        let request = NSFetchRequest<NSFetchRequestResult>(entityName: "TreatmentEntry")
        let datedPredicate = datePredicate(key: #keyPath(TreatmentEntry.date), fromDate: fromDate, throughDate: throughDate)
        request.predicate = includesUndatedTreatments
            ? NSCompoundPredicate(orPredicateWithSubpredicates: [NSPredicate(format: "date == nil"), datedPredicate])
            : datedPredicate
        return request
    }

    private func calibrationDeletionRequest(
        selection: CleanDataSelection,
        fromDate: Date?,
        throughDate: Date
    ) -> NSFetchRequest<NSFetchRequestResult>? {
        guard selection.includesCalibrations || selection.includesBgReadings else { return nil }

        let request = NSFetchRequest<NSFetchRequestResult>(entityName: "Calibration")
        let dates = datePredicate(key: #keyPath(Calibration.timeStamp), fromDate: fromDate, throughDate: throughDate)
        if selection.includesCalibrations {
            request.predicate = dates
        } else {
            // Keep calibrations still linked to readings outside the selected dates.
            let unused: NSPredicate
            if let fromDate {
                unused = NSPredicate(
                    format: "SUBQUERY(bgreadings, $reading, $reading.timeStamp < %@ OR $reading.timeStamp > %@).@count == 0",
                    fromDate as NSDate, throughDate as NSDate
                )
            } else {
                unused = NSPredicate(format: "SUBQUERY(bgreadings, $reading, $reading.timeStamp > %@).@count == 0", throughDate as NSDate)
            }
            request.predicate = NSCompoundPredicate(andPredicateWithSubpredicates: [dates, unused])
        }
        return request
    }

    private func nightscoutDeviceStatusFetchRequest(throughDate: Date) -> NSFetchRequest<NSFetchRequestResult> {
        nightscoutDeviceStatusFetchRequest(fromDate: nil, throughDate: throughDate)
    }

    private func nightscoutDeviceStatusFetchRequest(fromDate: Date?, throughDate: Date) -> NSFetchRequest<NSFetchRequestResult> {
        let request = NSFetchRequest<NSFetchRequestResult>(entityName: "NightscoutDeviceStatusEntry")
        request.predicate = datePredicate(key: #keyPath(NightscoutDeviceStatusEntry.createdAt), fromDate: fromDate, throughDate: throughDate)
        return request
    }

    private func datePredicate(key: String, fromDate: Date?, throughDate: Date) -> NSPredicate {
        if let fromDate {
            return NSPredicate(
                format: "%K >= %@ AND %K <= %@",
                key,
                fromDate as NSDate,
                key,
                throughDate as NSDate
            )
        }
        return NSPredicate(format: "%K <= %@", key, throughDate as NSDate)
    }

    // MARK: - Inventory Helpers

    private func bgReadingInventory(on context: NSManagedObjectContext) throws -> CleanDataCategoryInventory {
        let count = try context.count(for: BgReading.fetchRequest())
        return try CleanDataCategoryInventory(
            count: count,
            firstDate: firstBgReading(on: context, ascending: true)?.timeStamp,
            lastDate: firstBgReading(on: context, ascending: false)?.timeStamp
        )
    }

    private func treatmentInventory(on context: NSManagedObjectContext) throws -> CleanDataCategoryInventory {
        let count = try context.count(for: TreatmentEntry.fetchRequest())
        return try CleanDataCategoryInventory(
            count: count,
            firstDate: firstTreatment(on: context, ascending: true)?.date,
            lastDate: firstTreatment(on: context, ascending: false)?.date
        )
    }

    private func deviceStatusInventory(on context: NSManagedObjectContext) throws -> CleanDataCategoryInventory {
        let count = try context.count(for: NightscoutDeviceStatusEntry.fetchRequest())
        return try CleanDataCategoryInventory(
            count: count,
            firstDate: firstDeviceStatus(on: context, ascending: true)?.createdAt,
            lastDate: firstDeviceStatus(on: context, ascending: false)?.createdAt
        )
    }

    private func calibrationInventory(on context: NSManagedObjectContext) throws -> CleanDataCategoryInventory {
        let count = try context.count(for: Calibration.fetchRequest())
        return try CleanDataCategoryInventory(
            count: count,
            firstDate: firstCalibration(on: context, ascending: true)?.timeStamp,
            lastDate: firstCalibration(on: context, ascending: false)?.timeStamp
        )
    }

    private func firstBgReading(on context: NSManagedObjectContext, ascending: Bool) throws -> BgReading? {
        let request: NSFetchRequest<BgReading> = BgReading.fetchRequest()
        request.fetchLimit = 1
        request.sortDescriptors = [NSSortDescriptor(key: #keyPath(BgReading.timeStamp), ascending: ascending)]
        return try context.fetch(request).first
    }

    private func firstTreatment(on context: NSManagedObjectContext, ascending: Bool) throws -> TreatmentEntry? {
        let request: NSFetchRequest<TreatmentEntry> = TreatmentEntry.fetchRequest()
        request.fetchLimit = 1
        request.predicate = NSPredicate(format: "date != nil")
        request.sortDescriptors = [NSSortDescriptor(key: #keyPath(TreatmentEntry.date), ascending: ascending)]
        return try context.fetch(request).first
    }

    private func firstDeviceStatus(on context: NSManagedObjectContext, ascending: Bool) throws -> NightscoutDeviceStatusEntry? {
        let request: NSFetchRequest<NightscoutDeviceStatusEntry> = NightscoutDeviceStatusEntry.fetchRequest()
        request.fetchLimit = 1
        request.sortDescriptors = [NSSortDescriptor(key: #keyPath(NightscoutDeviceStatusEntry.createdAt), ascending: ascending)]
        return try context.fetch(request).first
    }

    private func firstCalibration(on context: NSManagedObjectContext, ascending: Bool) throws -> Calibration? {
        let request: NSFetchRequest<Calibration> = Calibration.fetchRequest()
        request.fetchLimit = 1
        request.sortDescriptors = [NSSortDescriptor(key: #keyPath(Calibration.timeStamp), ascending: ascending)]
        return try context.fetch(request).first
    }

    // MARK: - Deletion Helpers

    private func deleteInBatches<Object: NSManagedObject>(
        _ request: NSFetchRequest<Object>,
        on context: NSManagedObjectContext,
        deleted: inout [NSManagedObjectID],
        updated: inout [NSManagedObjectID],
        beforeDeleting: (Object) -> Void
    ) throws {
        if context.hasChanges { try context.save() }
        request.fetchLimit = 500
        do {
            // Each save removes the first page. Advancing a fetch offset would skip the next one.
            var hasMore = true
            while hasMore {
                hasMore = try autoreleasepool {
                    let objects = try context.fetch(request)
                    guard !objects.isEmpty else { return false }
                    for object in objects {
                        beforeDeleting(object)
                        context.delete(object)
                    }
                    context.processPendingChanges()
                    let changed = context.updatedObjects.map(\.objectID)
                    try context.save()
                    deleted.append(contentsOf: objects.map(\.objectID))
                    updated.append(contentsOf: changed)
                    return objects.count == request.fetchLimit
                }
            }
        } catch {
            context.rollback()
            throw error
        }
    }

    private func executeBatchDelete(
        fetchRequest: NSFetchRequest<NSFetchRequestResult>,
        on context: NSManagedObjectContext
    ) throws -> [NSManagedObjectID] {
        let request = NSBatchDeleteRequest(fetchRequest: fetchRequest)
        request.resultType = .resultTypeObjectIDs
        guard let result = try context.execute(request) as? NSBatchDeleteResult,
              let objectIDs = result.result as? [NSManagedObjectID]
        else {
            throw CleanDataError.unableToDeleteData
        }
        if !objectIDs.isEmpty {
            NSManagedObjectContext.mergeChanges(
                fromRemoteContextSave: [NSDeletedObjectsKey: objectIDs],
                into: [context]
            )
        }
        return objectIDs
    }

    private func savePendingChanges() throws {
        var savedError: Error?
        coreDataManager.mainManagedObjectContext.performAndWait {
            do {
                if coreDataManager.mainManagedObjectContext.hasChanges {
                    try coreDataManager.mainManagedObjectContext.save()
                }
            } catch {
                savedError = error
            }
        }
        if let savedError { throw savedError }

        coreDataManager.privateManagedObjectContext.performAndWait {
            do {
                if coreDataManager.privateManagedObjectContext.hasChanges {
                    try coreDataManager.privateManagedObjectContext.save()
                }
            } catch {
                savedError = error
            }
        }
        if let savedError { throw savedError }
    }

    private func mergeStoreChanges(deleted deletedIDs: [NSManagedObjectID], updated updatedIDs: [NSManagedObjectID] = []) {
        guard !deletedIDs.isEmpty || !updatedIDs.isEmpty else { return }
        coreDataManager.mainManagedObjectContext.performAndWait {
            NSManagedObjectContext.mergeChanges(
                fromRemoteContextSave: [NSDeletedObjectsKey: deletedIDs, NSUpdatedObjectsKey: updatedIDs],
                into: [coreDataManager.mainManagedObjectContext]
            )
        }
    }

    private func storeSizeInBytes(on context: NSManagedObjectContext) -> Int64 {
        guard let storeURL = context.persistentStoreCoordinator?.persistentStores.first?.url else { return 0 }
        let fileURLs = [
            storeURL,
            URL(fileURLWithPath: storeURL.path + "-wal"),
            URL(fileURLWithPath: storeURL.path + "-shm"),
        ]
        return fileURLs.reduce(into: Int64(0)) { result, url in
            guard let attributes = try? FileManager.default.attributesOfItem(atPath: url.path),
                  let fileSize = attributes[.size] as? NSNumber
            else { return }
            result += fileSize.int64Value
        }
    }

    private func elapsedMilliseconds(since startDate: Date) -> String {
        String(Int(Date().timeIntervalSince(startDate) * 1000))
    }
}
