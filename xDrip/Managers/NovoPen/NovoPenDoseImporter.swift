//
//  NovoPenDoseImporter.swift
//  xdrip
//
//  Created by Bozhidar Ch on 10/11/26.
//
//  Ported from xDrip "OpenNov" by JamOrHam (NightscoutFoundation/xDrip, GPLv3).
//
//  Imports the last entry in each sequence from one NovoPen and saves it once.
//

import CoreData
import Foundation
import OSLog

/// Imported rows keep an empty Nightscout id and `uploaded == false`, so the normal Nightscout sync exports them.
final class NovoPenDoseImporter {
    static let enteredBy = "xDrip4iOS NovoPen"

    struct SaveFailed: Error {}

    private let coreDataManager: CoreDataManager
    private let defaults: UserDefaults
    private let now: () -> Date
    private let log = OSLog(subsystem: ConstantsLog.subSystem, category: ConstantsLog.categoryNovoPen)

    init(coreDataManager: CoreDataManager, defaults: UserDefaults = .standard, now: @escaping () -> Date = Date.init) {
        self.coreDataManager = coreDataManager
        self.defaults = defaults
        self.now = now
    }

    struct Outcome: Codable, Equatable {
        /// Rows created.
        let created: Int
        /// Earlier entries ignored in sequences whose final dose was saved on this scan.
        let possiblePurgeShots: Int
        var alreadyRecorded = 0
        var outsideImportWindow = 0

        private enum CodingKeys: String, CodingKey {
            case created, alreadyRecorded, outsideImportWindow
            // Keep the original stored key so previous scan history still loads.
            case possiblePurgeShots = "possibleAirShots"
        }
    }

    private static let purgeShotWindow: UInt32 = 10

    /// A row without an identifier (from Nightscout, after a reinstall or on another phone) is this dose if it is this close.
    static let matchTolerance: TimeInterval = 60

    static func importedDosesRequest(for serial: String) -> NSFetchRequest<TreatmentEntry> {
        let request = TreatmentEntry.fetchRequest()
        request.predicate = NSPredicate(format: "penDoseIdentifier BEGINSWITH %@ AND (treatmentdeleted == NO OR treatmentdeleted == nil)",
                                        NovoPenDoseRecord.identifierPrefix(serial: serial))
        request.sortDescriptors = [NSSortDescriptor(key: #keyPath(TreatmentEntry.date), ascending: false)]
        request.fetchBatchSize = 50
        return request
    }

    /// A dose already stored, even one the user deleted, is never created again.
    @MainActor
    func importDoses(_ result: NovoPenReadResult, kind: NovoPenPenKind, insulinName: String? = nil) throws -> Outcome {
        let now = now()
        let insulinName = NovoPenRegistration.normalizedInsulinName(insulinName)
        let oldest = now.addingTimeInterval(-NovoPenSession.importWindow)
        // The pen sends newest first. Stable sorting preserves that order for entries in the same second.
        let newestFirst = result.doses.filter { $0.date >= oldest }.sorted { $0.relativeTime > $1.relativeTime }
        let outsideImportWindow = result.doses.count - newestFirst.count
        guard let newest = newestFirst.first else {
            return Outcome(created: 0, possiblePurgeShots: 0, outsideImportWindow: outsideImportWindow)
        }

        // Keep the last dose in each sequence and associate the earlier entries with it.
        var sequences: [(dose: NovoPenDoseRecord, possiblePurgeShots: Int)] = [(newest, 0)]
        for (newer, older) in zip(newestFirst, newestFirst.dropFirst()) {
            if newer.relativeTime - older.relativeTime > Self.purgeShotWindow {
                sequences.append((older, 0))
            } else {
                sequences[sequences.count - 1].possiblePurgeShots += 1
            }
        }
        let doses = sequences.map { $0.dose }

        let context = coreDataManager.privateChildManagedObjectContext()
        let (created, matched, possiblePurgeShots) = try context.performAndWait { () throws -> (Int, Int, Int) in
            let request: NSFetchRequest<TreatmentEntry> = TreatmentEntry.fetchRequest()
            // Deleted rows included: a dose the user deleted must not come back.
            request.predicate = NSPredicate(format: "penDoseIdentifier IN %@", doses.map { $0.identifier(serial: result.serial) })
            var known = Set(try context.fetch(request).compactMap(\.penDoseIdentifier))
            let matched = try Self.matchRowsWithoutIdentifier(doses.filter { !known.contains($0.identifier(serial: result.serial)) },
                                                              result: result, kind: kind, insulinName: insulinName,
                                                              since: oldest, known: &known, context: context)
            var created = 0
            var possiblePurgeShots = 0
            for (dose, purgeShots) in sequences {
                let identifier = dose.identifier(serial: result.serial)
                guard known.insert(identifier).inserted else { continue }
                let content = Self.content(for: dose, result: result, kind: kind, insulinName: insulinName)
                let row = TreatmentEntry(date: dose.date, value: content.value, valueSecondary: 0, treatmentType: content.type, nightscoutEventType: nil,
                                         enteredBy: Self.enteredBy, notes: content.notes, nsManagedObjectContext: context)
                row.treatmentdeleted = false
                row.penDoseIdentifier = identifier
                created += 1
                possiblePurgeShots += purgeShots
            }
            if context.hasChanges { try context.save() }
            return (created, matched, possiblePurgeShots)
        }

        trace("NovoPen: %{public}@ staged %{public}d new treatments, matched %{public}d without identifier", log: log,
              category: ConstantsLog.categoryNovoPen, type: .debug, result.serial, created, matched)
        let outcome = Outcome(created: created, possiblePurgeShots: possiblePurgeShots,
                              alreadyRecorded: doses.count - created, outsideImportWindow: outsideImportWindow)
        guard created + matched > 0 else { return outcome }
        guard coreDataManager.saveChangesSynchronously() else { throw SaveFailed() }
        guard created > 0 else { return outcome }
        defaults.nightscoutTreatmentsUpdateCounter += 1
        if defaults.dataFlowPolicy.exportsTreatmentsToNightscout {
            defaults.nightscoutSyncRequired = true
        }
        return outcome
    }

    /// Rows downloaded from Nightscout carry no `penDoseIdentifier`. A pen row without one, of the same type and value
    /// and within `matchTolerance`, is taken to be the dose, and gets its identifier. One row per dose, closest first,
    /// so two equal doses close together are not merged. Returns the number of rows matched.
    private static func matchRowsWithoutIdentifier(_ doses: [NovoPenDoseRecord], result: NovoPenReadResult, kind: NovoPenPenKind,
                                                   insulinName: String?, since oldest: Date, known: inout Set<String>, context: NSManagedObjectContext) throws -> Int {
        guard !doses.isEmpty else { return 0 }
        let request: NSFetchRequest<TreatmentEntry> = TreatmentEntry.fetchRequest()
        // Deleted rows included, as above.
        request.predicate = NSPredicate(format: "penDoseIdentifier == nil AND enteredBy == %@ AND date >= %@",
                                        enteredBy, oldest.addingTimeInterval(-matchTolerance) as NSDate)
        let rows = try context.fetch(request)
        let pairs = doses.flatMap { dose -> [(dose: NovoPenDoseRecord, row: TreatmentEntry, distance: TimeInterval)] in
            let content = content(for: dose, result: result, kind: kind, insulinName: insulinName)
            return rows.compactMap { row in
                let distance = abs(row.date.timeIntervalSince(dose.date))
                guard distance <= matchTolerance, row.treatmentType == content.type, abs(row.value - content.value) < 0.001,
                      content.type != .Note || row.notes == content.notes else { return nil }
                return (dose, row, distance)
            }
        }.sorted { $0.distance < $1.distance }
        var matched = 0
        for pair in pairs where pair.row.penDoseIdentifier == nil {
            let identifier = pair.dose.identifier(serial: result.serial)
            guard known.insert(identifier).inserted else { continue }
            pair.row.penDoseIdentifier = identifier
            matched += 1
        }
        return matched
    }

    /// The type, value and notes of the row a dose becomes.
    private static func content(for dose: NovoPenDoseRecord, result: NovoPenReadResult, kind: NovoPenPenKind,
                                insulinName: String?) -> (type: TreatmentType, value: Double, notes: String) {
        switch kind {
        case .bolus:
            let legacyDescription = result.model.isEmpty ? "PEN \(result.serial)" : "PEN \(result.serial) \(result.model)"
            return (.Insulin, dose.units, insulinName ?? legacyDescription)
        case .basal:
            let description = insulinName ?? "NovoPen \(result.serial)"
            if BasalInjectionPayload(units: dose.units, insulinDescription: description) != nil {
                return (.BasalInjection, dose.units, description)
            }
            // Keep unsupported dose increments readable and out of bolus IOB.
            // Not localized on purpose: matchRowsWithoutIdentifier compares these notes, and Nightscout shows them as is.
            return (.Note, 0, "Basal injection: \(description), \(dose.units) U")
        }
    }
}
