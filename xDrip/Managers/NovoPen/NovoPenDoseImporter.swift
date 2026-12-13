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
    static let enteredBy = "NovoPen"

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
        /// Entries excluded as purge shots on this scan.
        let purgeShotsIgnored: Int
        var alreadyRecorded = 0
        var outsideImportWindow = 0

        private enum CodingKeys: String, CodingKey {
            case created, alreadyRecorded, outsideImportWindow
            // Keep the original stored key so previous scan history still loads.
            case purgeShotsIgnored = "possibleAirShots"
        }
    }

    struct ReviewEntry: Identifiable {
        let id: String
        let dose: NovoPenDoseRecord
        let suggestedImport: Bool
        var possibleDuplicate = false
    }

    private struct ReviewBoundary: Codable {
        let relativeTime: UInt32
        let identifiers: Set<String>
    }

    static let reviewBoundariesKey = "novoPenReviewBoundaries"
    private static let reviewedPurgesKey = "novoPenReviewedPurgeEntries"

    private static let purgeShotWindow: UInt32 = 10

    /// Allow for a difference between the pen clock and the downloaded treatment time.
    static let matchTolerance: TimeInterval = 60

    /// Prepare the rows without attaching identifiers, saving treatments or recording purge decisions.
    @MainActor
    func reviewEntries(for result: NovoPenReadResult, pen: NovoPenRegistration) throws -> [ReviewEntry] {
        let oldest = now().addingTimeInterval(-NovoPenSession.importWindow)
        var seen = Set<String>()
        let doses = Self.dosesInImportWindow(result, since: oldest)
        let entries = Self.sequences(for: doses, purgeLimit: pen.purgeLimit).flatMap { group in
            group.enumerated().compactMap { index, dose -> ReviewEntry? in
                let id = dose.identifier(serial: result.serial)
                guard seen.insert(id).inserted else { return nil }
                return ReviewEntry(id: id, dose: dose, suggestedImport: index == 0)
            }
        }
        let purges = reviewedPurges(since: oldest)
        let boundary = reviewBoundaries[result.serial]
        let previousScan = boundary == nil ? NovoPenScanHistory(defaults: defaults).scans(for: result.serial)
            .first { $0.status == .completed && $0.outcome != nil } : nil
        let firstDay = Calendar.current.startOfDay(for: now())
        let eligible = entries.filter { purges[$0.id] == nil }
        let candidates = eligible.filter { entry in
            if let boundary {
                let time = entry.dose.relativeTime
                return time > boundary.relativeTime || (time == boundary.relativeTime && !boundary.identifiers.contains(entry.id))
            }
            if let previousScan { return entry.dose.date > previousScan.scannedAt }
            return pen.importMode == .automatic || entry.dose.date >= firstDay
        }
        guard !candidates.isEmpty else { return [] }
        let otherPens = defaults.registeredNovoPens.filter { $0.key != result.serial && $0.value.kind == pen.kind }.values
        let context = coreDataManager.privateChildManagedObjectContext()
        return try context.performAndWait {
            // Older entries can match a downloaded row too, even when they are outside the review boundary.
            var known = try Self.recordedIdentifiers(eligible.map(\.id), in: context)
            let matches = try Self.matchRowsWithoutIdentifier(
                eligible.filter { !known.contains($0.id) }.map(\.dose), result: result, kind: pen.kind,
                insulinName: pen.insulinName, since: oldest, known: &known, context: context,
                otherPens: Array(otherPens), attach: false)
            return candidates.compactMap { entry in
                guard !known.contains(entry.id) else { return nil }
                guard matches.ambiguous.contains(entry.id) else { return entry }
                return ReviewEntry(id: entry.id, dose: entry.dose, suggestedImport: false, possibleDuplicate: true)
            }
        }
    }

    private var reviewBoundaries: [String: ReviewBoundary] {
        guard let data = defaults.data(forKey: Self.reviewBoundariesKey) else { return [:] }
        return (try? PropertyListDecoder().decode([String: ReviewBoundary].self, from: data)) ?? [:]
    }

    /// Keep a pen-clock boundary separate from Recent Scans so clearing diagnostics cannot reopen old entries.
    @MainActor
    func recordCompletedScan(_ result: NovoPenReadResult) {
        guard result.completed, let latest = result.doses.map(\.relativeTime).max() else { return }
        var boundaries = reviewBoundaries
        let previous = boundaries[result.serial]
        guard previous.map({ latest >= $0.relativeTime }) ?? true else { return }
        var identifiers = Set(result.doses.filter { $0.relativeTime == latest }.map { $0.identifier(serial: result.serial) })
        if let previous, previous.relativeTime == latest { identifiers.formUnion(previous.identifiers) }
        boundaries[result.serial] = ReviewBoundary(relativeTime: latest, identifiers: identifiers)
        if let data = try? PropertyListEncoder().encode(boundaries) {
            defaults.set(data, forKey: Self.reviewBoundariesKey)
        }
    }

    private static func dosesInImportWindow(_ result: NovoPenReadResult, since oldest: Date) -> [NovoPenDoseRecord] {
        // Stable sorting preserves the pen's newest-first order for entries in the same second.
        result.doses.filter { $0.date >= oldest }.sorted { $0.relativeTime > $1.relativeTime }
    }

    private static func sequences(for doses: [NovoPenDoseRecord], purgeLimit: NovoPenPurgeLimit) -> [[NovoPenDoseRecord]] {
        guard let newest = doses.first else { return [] }

        var groups = [[newest]]
        // A larger entry starts its own group even when another entry follows right away.
        for (newer, older) in zip(doses, doses.dropFirst()) {
            if newer.relativeTime - older.relativeTime > purgeShotWindow || older.units > Double(purgeLimit.rawValue) {
                groups.append([older])
            } else {
                groups[groups.count - 1].append(older)
            }
        }
        return groups
    }

    private func reviewedPurges(since oldest: Date) -> [String: Date] {
        (defaults.dictionary(forKey: Self.reviewedPurgesKey) as? [String: Date] ?? [:]).filter { $0.value >= oldest }
    }

    private static func recordedIdentifiers(_ identifiers: [String], in context: NSManagedObjectContext) throws -> Set<String> {
        guard !identifiers.isEmpty else { return [] }
        let request: NSFetchRequest<TreatmentEntry> = TreatmentEntry.fetchRequest()
        // Deleted rows included: an entry the user deleted must not come back.
        request.predicate = NSPredicate(format: "penDoseIdentifier IN %@", identifiers)
        return Set(try context.fetch(request).compactMap(\.penDoseIdentifier))
    }

    /// The automatic path uses the 10-second suggestions. Review supplies only the rows the user confirmed.
    @MainActor
    func importDoses(_ result: NovoPenReadResult, kind: NovoPenPenKind, insulinName: String? = nil,
                     purgeLimit: NovoPenPurgeLimit = .two, reviewed: [String: Bool]? = nil) throws -> Outcome {
        let oldest = now().addingTimeInterval(-NovoPenSession.importWindow)
        let insulinName = NovoPenRegistration.normalizedInsulinName(insulinName)
        let records = Self.dosesInImportWindow(result, since: oldest)
        let outsideImportWindow = result.doses.count - records.count
        var purges = reviewedPurges(since: oldest)
        let serial = result.serial
        let identifier: @Sendable (NovoPenDoseRecord) -> String = { $0.identifier(serial: serial) }

        let sequences: [(dose: NovoPenDoseRecord, purgeShotsIgnored: Int)]
        if let reviewed {
            sequences = records.filter { reviewed[identifier($0)] == true && purges[identifier($0)] == nil }.map { ($0, 0) }
        } else {
            sequences = Self.sequences(for: records, purgeLimit: purgeLimit).compactMap { group in
                guard let last = group.first, purges[identifier(last)] == nil else { return nil }
                let newlyIgnored = group.dropFirst().filter { purges[identifier($0)] == nil }.count
                return (last, newlyIgnored)
            }
        }
        let doses = sequences.map(\.dose)
        let excluded = records.filter { reviewed?[identifier($0)] == false && purges[identifier($0)] == nil }
        guard !doses.isEmpty || !excluded.isEmpty else {
            return Outcome(created: 0, purgeShotsIgnored: 0, outsideImportWindow: outsideImportWindow)
        }

        let (created, matched, purgeShotsIgnored, exclusions) = try coreDataManager.saveTreatmentImport { context in
            var known = try Self.recordedIdentifiers((doses + excluded).map(identifier), in: context)
            // Confirmed selections were matched against the whole scan before entering this transaction.
            let matched = reviewed == nil ? try Self.matchRowsWithoutIdentifier(
                doses.filter { !known.contains(identifier($0)) }, result: result, kind: kind, insulinName: insulinName,
                since: oldest, known: &known, context: context
            ).count : 0
            var created = 0
            var purgeShotsIgnored = 0
            for (dose, purgeShots) in sequences {
                let identifier = dose.identifier(serial: result.serial)
                guard known.insert(identifier).inserted else { continue }
                let content = Self.content(for: dose, result: result, kind: kind, insulinName: insulinName)
                let row = TreatmentEntry(date: dose.date, value: content.value, valueSecondary: 0, treatmentType: content.type, nightscoutEventType: nil,
                                         enteredBy: Self.enteredBy, notes: content.notes, nsManagedObjectContext: context)
                row.treatmentdeleted = false
                row.penDoseIdentifier = identifier
                created += 1
                purgeShotsIgnored += purgeShots
            }
            return (created, matched, purgeShotsIgnored, excluded.filter { !known.contains(identifier($0)) })
        }

        trace("NovoPen: %{public}@ saved %{public}d new treatments, matched %{public}d without identifier", log: log,
              category: ConstantsLog.categoryNovoPen, type: .debug, result.serial, created, matched)
        var excludedIDs = Set<String>()
        for dose in exclusions where excludedIDs.insert(identifier(dose)).inserted {
            purges[identifier(dose)] = dose.date
        }
        if !excludedIDs.isEmpty { defaults.set(purges, forKey: Self.reviewedPurgesKey) }
        let outcome = Outcome(created: created, purgeShotsIgnored: purgeShotsIgnored + excludedIDs.count,
                              alreadyRecorded: doses.count - created, outsideImportWindow: outsideImportWindow)
        guard created > 0 else { return outcome }
        defaults.nightscoutTreatmentsUpdateCounter += 1
        if defaults.dataFlowPolicy.exportsTreatmentsToNightscout {
            defaults.nightscoutSyncRequired = true
        }
        return outcome
    }

    /// Nightscout rows have no local dose ID. Prefer a recorded pen serial, then a matching
    /// insulin name, before using the nearest time. Each downloaded row can cover only one dose.
    private static func matchRowsWithoutIdentifier(_ doses: [NovoPenDoseRecord], result: NovoPenReadResult, kind: NovoPenPenKind,
                                                   insulinName: String?, since oldest: Date, known: inout Set<String>, context: NSManagedObjectContext,
                                                   otherPens: [NovoPenRegistration] = [], attach: Bool = true) throws -> (count: Int, ambiguous: Set<String>) {
        guard !doses.isEmpty else { return (0, []) }
        let request: NSFetchRequest<TreatmentEntry> = TreatmentEntry.fetchRequest()
        // Deleted rows included, as above.
        request.predicate = NSPredicate(format: "penDoseIdentifier == nil AND enteredBy == %@ AND date >= %@",
                                        enteredBy, oldest.addingTimeInterval(-matchTolerance) as NSDate)
        let rows = try context.fetch(request)
        enum Match: Int { case serial, name, legacy, ambiguous }
        typealias Pair = (dose: NovoPenDoseRecord, row: TreatmentEntry, match: Match, distance: TimeInterval)
        let pairs = doses.flatMap { dose -> [Pair] in
            let content = content(for: dose, result: result, kind: kind, insulinName: insulinName)
            return rows.compactMap { row in
                let distance = abs(row.date.timeIntervalSince(dose.date))
                guard distance <= matchTolerance, row.treatmentType == content.type, abs(row.value - content.value) < 0.001,
                      content.type != .Note || row.notes == content.notes else { return nil }
                let notes = NovoPenRegistration.normalizedInsulinName(row.notes)
                if let notes, notes.hasPrefix("PEN ") || notes.hasPrefix("NovoPen ") {
                    let serial = notes.split(separator: " ").dropFirst().first
                    guard serial == Substring(result.serial) else { return nil }
                    return (dose, row, .serial, distance)
                }
                if let notes, let insulinName, content.type != .Note, notes != insulinName { return nil }
                let ambiguous = otherPens.contains { other in
                    notes == nil || other.insulinName == nil || other.insulinName == notes
                }
                let match: Match = ambiguous ? .ambiguous : notes == nil ? .legacy : .name
                return (dose, row, match, distance)
            }
        }.sorted {
            if $0.match != $1.match { return $0.match.rawValue < $1.match.rawValue }
            return $0.distance < $1.distance
        }
        var ambiguous = Set<String>()
        var matched = 0
        var matchedRows = Set<NSManagedObjectID>()
        for pair in pairs where !matchedRows.contains(pair.row.objectID) {
            let identifier = pair.dose.identifier(serial: result.serial)
            if pair.match == .ambiguous {
                ambiguous.insert(identifier)
                continue
            }
            guard known.insert(identifier).inserted else { continue }
            matchedRows.insert(pair.row.objectID)
            if attach { pair.row.penDoseIdentifier = identifier }
            matched += 1
        }
        return (matched, ambiguous)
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
