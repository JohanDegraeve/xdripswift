//
//  TreatmentEntry+CoreDataClass.swift
//  xdrip
//
//  Created by Eduardo Pietre on 23/12/21.
//  Copyright © 2021 Johan Degraeve. All rights reserved.
//

import Foundation
import CoreData


// @objc and Int16 allows enums to work with CoreData
// WARNING: DO NOT change the order without caution.
// Changing the order will change the Int16 value
// and may change all Treatments Type present in CoreData.
// Add new at the end or specify each value.
@objc public enum TreatmentType: Int16, Sendable {
	case Insulin
	case Carbs
	case Exercise
    case BgCheck
    case Basal
    case SiteChange
    case SensorStart
    case PumpBatteryChange
    case Note
    /// One automatic basal insulin delivery stored natively in units.
    /// `TreatmentEntry.valueSecondary` retains the observed interval to the next delivery in minutes.
    case AutomaticBasal = 9
    /// A long-acting injection stored in units, separately from bolus and pump basal delivery.
    /// Append new raw values because existing treatment types are persisted in Core Data.
    case BasalInjection = 10
    case Ketones = 11
	
	/// String representation.
	public func asString() -> String {
		switch self {
		case .Insulin:
			return Texts_TreatmentsView.insulin
        case .BasalInjection:
            return Texts_TreatmentsView.basalInjection
		case .Carbs:
			return Texts_TreatmentsView.carbs
		case .Exercise:
			return Texts_TreatmentsView.exercise
        case .BgCheck:
            return Texts_TreatmentsView.bgCheck
        case .Ketones:
            return Texts_TreatmentsView.ketones
        case .Basal:
            return Texts_TreatmentsView.basalRate
        case .AutomaticBasal:
            return Texts_TreatmentsView.automaticBasal
        case .SiteChange:
            return Texts_TreatmentsView.siteChange
        case .SensorStart:
            return Texts_TreatmentsView.sensorStart
        case .PumpBatteryChange:
            return Texts_TreatmentsView.pumpBatteryChange
        case .Note:
            return Texts_TreatmentsView.note
		default:
			return Texts_TreatmentsView.questionMark
		}
	}
	
	/// The unit used for the type.
	public func unit() -> String {
		switch self {
		case .Insulin:
			return Texts_TreatmentsView.insulinUnit
        case .BasalInjection:
            return "U"
		case .Carbs:
			return Texts_TreatmentsView.carbsUnit
		case .Exercise:
			return Texts_TreatmentsView.exerciseUnit
        case .Basal:
            return Texts_TreatmentsView.basalRateUnit
        case .AutomaticBasal:
            return Texts_TreatmentsView.insulinUnit
        case .BgCheck:
            return UserDefaults.standard.bloodGlucoseUnitIsMgDl ? Texts_Common.mgdl : Texts_Common.mmol
        case .Ketones:
            return Texts_Common.mmol
        case .SiteChange, .SensorStart, .PumpBatteryChange, .Note:
            return ""
		default:
			return Texts_TreatmentsView.questionMark
		}
	}
    
    /// returns "-insulin", "-carbs", "-exercise", according to treatment type
    public func idExtension() -> String {
        
        return "-" + self.nightscoutFieldname()
        
    }
    
    /// return the name of the attribute used in Nightscout for the TreatmentType
    public func nightscoutFieldname() -> String {
        switch self {
        case .Insulin:
            return "insulin"
        case .Carbs:
            return "carbs"
        case .Exercise:
            return "exericse"
        case .BgCheck:
            return "glucose"
        case .Basal:
            return "rate"
        case .AutomaticBasal:
            return "rate"
        case .Note, .BasalInjection:
            // Keep the same remote identity when a Note is recognised as a basal injection.
            return "note"
        default:
            return ""
        }
    }
}

/// Representation of a Treatment
/// Stored at CoreData.
/// .date represents the date of the treatment, not the date of creation.
/// .value represents the amount (e.g. insulin units or carbs grams)
/// the value unit is defined by the treatmentType.
/// .treatmentType see TreatmentType
/// .id is the Nightscout id, defaults to TreatmentEntry.EmptyId.
/// .uploaded tells if entry has been uploaded for Nighscout or not.
public class TreatmentEntry: NSManagedObject, Comparable {

    /// initializer with id default empty, uploaded default false
    /// - parameters:
    ///     -     nightscoutEventType : if it's a treatmentEntry that was downloaded from Nightscout, then this is the eventType as it was received form Nightscout. nil if not known or if it's a treatmentType that was not downloaded from Nightscout
    convenience init(date: Date, value: Double, valueSecondary: Double? = 0.0, treatmentType: TreatmentType, nightscoutEventType: String?, enteredBy: String?, notes: String? = nil, nsManagedObjectContext:NSManagedObjectContext) {
        
		// Id defaults to Empty
        self.init(id: TreatmentEntry.EmptyId, date: date, value: value, valueSecondary: valueSecondary, treatmentType: treatmentType, uploaded: false, nightscoutEventType: nightscoutEventType, enteredBy: enteredBy, notes: notes, nsManagedObjectContext: nsManagedObjectContext)
        
	}
	
    /// if id = TreatmentEntry.EmptyId then uploaded will get default value false
	convenience init(id: String, date: Date, value: Double, valueSecondary: Double? = 0.0, treatmentType: TreatmentType, nightscoutEventType: String?, enteredBy: String?, notes: String? = nil, nsManagedObjectContext:NSManagedObjectContext) {
		
		let uploaded = id != TreatmentEntry.EmptyId
		
        self.init(id: id, date: date, value: value, valueSecondary: valueSecondary, treatmentType: treatmentType, uploaded: uploaded, nightscoutEventType: nightscoutEventType, enteredBy: enteredBy, notes: notes, nsManagedObjectContext: nsManagedObjectContext)
        
	}
	
    init(id: String, date: Date, value: Double, valueSecondary: Double? = 0.0, treatmentType: TreatmentType, uploaded: Bool, nightscoutEventType: String?, enteredBy: String?, notes: String? = nil, nsManagedObjectContext:NSManagedObjectContext) {
		
		let entity = NSEntityDescription.entity(forEntityName: "TreatmentEntry", in: nsManagedObjectContext)!
		super.init(entity: entity, insertInto: nsManagedObjectContext)
		
		self.date = date
		self.value = value
        self.valueSecondary = valueSecondary ?? 0.0
		self.treatmentType = treatmentType
		self.id = id
		self.uploaded = uploaded  // tracks upload to nightscout
        self.nightscoutEventType = nightscoutEventType
        self.enteredBy = enteredBy
        self.notes = notes

    }

	private override init(entity: NSEntityDescription, insertInto context: NSManagedObjectContext?) {
		super.init(entity: entity, insertInto: context)
	}
	
    /// Earlier NovoPen boluses stored the pen serial as a local note. Keep that legacy provenance out of Nightscout.
    var notesForNightscoutSync: String? {
        guard treatmentType == .Insulin, let notes,
              let serial = penDoseIdentifier.flatMap(NovoPenDoseRecord.serial(fromIdentifier:)) else { return notes }
        let legacyPrefix = "PEN \(serial)"
        return notes == legacyPrefix || notes.hasPrefix(legacyPrefix + " ") ? nil : notes
    }

    var canSyncWithNightscout: Bool {
        treatmentType != .Ketones && meterReadingQualifier == nil
    }

	/// - get the dictionary representation required for creating a new treatment @ Nightscout using POST or updating an existing treatment @ Nightscout using PUT
    /// - splits of "-carbs" "-insulin" or "-exercise" from the id
	func dictionaryRepresentationForNightscoutUpload(reuseDateFormatter: DateFormatter? = nil) -> [String: Any] {
        
        let enteredByString = enteredBy ?? ConstantsHomeView.applicationName
        
		// Universal fields.
		var dict: [String: Any] = [
			"enteredBy": enteredByString,
			"eventTime": self.date.ISOStringFromDate(reuseDateFormatter: reuseDateFormatter),
		]
		
        // if id exists, then add it also
        // split off the "-carbs", "-insulin" or "-exercise"
        if id != TreatmentEntry.EmptyId {
            dict["_id"] = id.split(separator: "-")[0]
        }
        
		// Checks the treatmentType and add specific information.
        // eventType may be overwritten in next step
		switch self.treatmentType {
		case .Insulin:
			dict["eventType"] = "Bolus" // maybe overwritten in next statement
			dict["insulin"] = self.value
            dict["notes"] = notesForNightscoutSync
		case .Carbs:
			dict["eventType"] = "Carbs" // maybe overwritten in next statement
			dict["carbs"] = self.value
		case .Exercise:
			dict["eventType"] = "Exercise" // maybe overwritten in next statement
			dict["duration"] = self.value
        case .BgCheck:
            dict["eventType"] = "BG Check" // maybe overwritten in next statement
            dict["glucose"] = self.value
            dict["glucoseType"] = "Finger" + String(!UserDefaults.standard.bloodGlucoseUnitIsMgDl ? ": " + self.value.mgDlToMmolAndToString(mgDl: UserDefaults.standard.bloodGlucoseUnitIsMgDl) + " " + Texts_Common.mmol : "")
            dict["units"] = ConstantsNightscout.mgDlNightscoutUnitString
        case .Basal:
            dict["eventType"] = "Temp Basal" // maybe overwritten in next statement
            dict["rate"] = self.value
            dict["duration"] = self.valueSecondary
        case .AutomaticBasal:
            dict["eventType"] = "Temp Basal"
            dict["rate"] = AutomaticBasalTreatmentMath.rate(
                amount: self.value,
                durationSeconds: self.valueSecondary * 60
            ) ?? 0
            dict["duration"] = self.valueSecondary
        case .SiteChange:
            dict["eventType"] = "Site Change" // maybe overwritten in next statement
        case .SensorStart:
            dict["eventType"] = "Sensor Start" // maybe overwritten in next statement
        case .PumpBatteryChange:
            dict["eventType"] = "Pump Battery Change" // maybe overwritten in next statement
        case .BasalInjection:
            // Nightscout calculates IOB from the insulin field, even for a Note. Keep the dose
            // exclusively in our payload so a basal injection can never be uploaded as a bolus.
            dict["eventType"] = ConstantsNightscout.noteEventType
            dict["notes"] = BasalInjectionPayload(units: value, insulinDescription: notes ?? "")?.encodedNotes()
            dict["created_at"] = self.date.ISOStringFromDate(reuseDateFormatter: reuseDateFormatter)
        case .Note:
            dict["eventType"] = ConstantsNightscout.noteEventType
            dict["notes"] = notes ?? ""
		default:
			break
		}
        
        // if nightscoutEventType not nil, then this is a treatment that was downloaded form NS, set the eventType as it was set at NS
        if let nightscoutEventType = nightscoutEventType, treatmentType != .BasalInjection {
            dict["eventType"] = nightscoutEventType
        }
		
		return dict
	}

}

/// Shared conversion used only at presentation and compatibility boundaries.
/// Automatic basal treatments remain stored as delivered insulin amounts in units.
enum AutomaticBasalTreatmentMath {
    static func rate(amount: Double, durationSeconds: TimeInterval) -> Double? {
        guard amount.isFinite, amount >= 0, durationSeconds.isFinite, durationSeconds > 0 else {
            return nil
        }

        return amount * 60 * 60 / durationSeconds
    }
}

// MARK: - conform to Comparable

public func < (lhs: TreatmentEntry, rhs: TreatmentEntry) -> Bool {

    return lhs.date < rhs.date
    
}

/// Structured long-acting injection data carried by a Nightscout Note.
///
/// Locally, TreatmentEntry.value holds units and notes holds only the insulin description.
/// The readable first line is for humans. Only the marked, versioned payload identifies an injection
/// on download, so translating or editing the first line does not change the stored dose.
struct BasalInjectionPayload: Codable, Equatable {
    static let prefix = "xDrip4iOS:BasalInjection:"
    let version: Int
    let units: Double
    let insulinDescription: String

    init?(units: Double, insulinDescription: String) {
        // Double preserves half units and still reads whole units from existing version 1 Notes.
        guard Self.isValidUnits(units) else { return nil }
        version = 1
        self.units = units
        self.insulinDescription = insulinDescription.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// Use the same positive half-unit steps for entry, upload and download.
    static func isValidUnits(_ units: Double) -> Bool {
        units.isFinite && units > 0 && units.truncatingRemainder(dividingBy: 0.5) == 0
    }

    /// Uses the same JSON/base64 envelope as Calendar Share, below a readable summary.
    func encodedNotes() -> String? {
        let encoder = JSONEncoder()
        encoder.outputFormatting = .sortedKeys
        guard let data = try? encoder.encode(self) else { return nil }
        let description = insulinDescription.components(separatedBy: .newlines).joined(separator: " ")
        let detail = description.isEmpty ? "" : description + ", "
        // Leave a blank line after the summary, then keep the separator and payload on their own lines.
        return "Basal injection: \(detail)\(units.stringWithoutTrailingZeroes) U\n\n---------\n" + Self.prefix + data.base64EncodedString()
    }

    /// Invalid or future payloads remain ordinary Notes. Never infer a dose from the readable text.
    static func decode(from notes: String?) -> BasalInjectionPayload? {
        guard let lines = notes?.components(separatedBy: .newlines) else { return nil }
        let payloadLines = lines.filter { $0.hasPrefix(prefix) }
        guard payloadLines.count == 1,
              let line = payloadLines.first,
              let data = Data(base64Encoded: String(line.dropFirst(prefix.count))),
              let payload = try? JSONDecoder().decode(Self.self, from: data),
              payload.version == 1, isValidUnits(payload.units) else { return nil }
        return payload
    }
}
