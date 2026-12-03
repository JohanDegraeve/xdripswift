import Foundation
import CoreData
import os

struct NovoPenImportSummary {
    let serial: String
    let addedCount: Int
}

final class NovoPenDoseImporter {
    private static let enteredByPrefix = "NovoPen"
    private static let duplicateWindow: TimeInterval = 120

    private let coreDataManager: CoreDataManager
    private let accessor: TreatmentEntryAccessor
    private let log = OSLog(subsystem: ConstantsLog.subSystem, category: ConstantsLog.categoryApplicationDataTreatments)

    init(coreDataManager: CoreDataManager) {
        self.coreDataManager = coreDataManager
        self.accessor = TreatmentEntryAccessor(coreDataManager: coreDataManager)
    }

    func latestImportedDoseDate() -> Date? {
        let from = Date().addingTimeInterval(-365 * 24 * 3600)
        return accessor
            .getTreatments(fromDate: from, toDate: nil, on: coreDataManager.mainManagedObjectContext)
            .first { $0.treatmentType == .Insulin && ($0.enteredBy ?? "").hasPrefix(Self.enteredByPrefix) }?
            .date
    }

    func save(_ result: NovoPenReadResult) -> NovoPenImportSummary? {
        let context = coreDataManager.mainManagedObjectContext
        let doses = result.doses.filter { $0.isValid(now: Date()) }
        let oldest = doses.map(\.date).min() ?? Date()
        let existing = accessor
            .getTreatments(fromDate: oldest.addingTimeInterval(-Self.duplicateWindow), toDate: nil, on: context)
            .filter { $0.treatmentType == .Insulin }

        var added = 0
        for dose in doses {
            let isDuplicate = existing.contains {
                abs($0.date.timeIntervalSince(dose.date)) <= Self.duplicateWindow && abs($0.value - dose.units) < 0.001
            }
            if isDuplicate { continue }

            _ = TreatmentEntry(
                date: dose.date,
                value: dose.units,
                treatmentType: .Insulin,
                nightscoutEventType: nil,
                enteredBy: "\(Self.enteredByPrefix) \(result.serial)",
                nsManagedObjectContext: context
            )
            added += 1
        }

        if added > 0 {
            guard coreDataManager.saveChanges() else {
                trace("failed to save NovoPen doses", log: log, category: ConstantsLog.categoryApplicationDataTreatments, type: .error)
                return nil
            }
            let lastRequest = UserDefaults.standard.timeStampLatestNightscoutSyncRequest ?? Date.distantPast
            if lastRequest.timeIntervalSinceNow < -ConstantsNightscout.minimiumTimeBetweenTwoTreatmentSyncsInSeconds {
                UserDefaults.standard.timeStampLatestNightscoutSyncRequest = .now
                UserDefaults.standard.nightscoutSyncRequired = true
            }
        }

        return NovoPenImportSummary(serial: result.serial, addedCount: added)
    }
}
