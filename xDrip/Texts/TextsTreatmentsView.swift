import Foundation

/// all texts related to treatments (2 views)
enum Texts_TreatmentsView {
	static private let filename = "Treatments"

	static let treatmentsTitle:String = {
		return NSLocalizedString("treatments_title", tableName: filename, bundle: Bundle.main, value: "Treatments", comment: "Title of treatments view.")
	}()

	static let carbsUnit:String = {
		return NSLocalizedString("treatments_carbs_unit", tableName: filename, bundle: Bundle.main, value: "g", comment: "Carbs unit.")
	}()

	static let insulinUnit:String = {
		return NSLocalizedString("treatments_insulin_unit", tableName: filename, bundle: Bundle.main, value: "U", comment: "Insulin unit.")
	}()

	static let exerciseUnit:String = {
		return NSLocalizedString("treatments_exercise_unit", tableName: filename, bundle: Bundle.main, value: "mins", comment: "Exercise unit.")
	}()

    static let basalRateUnit:String = {
        return NSLocalizedString("treatments_basal_rate_unit", tableName: filename, bundle: Bundle.main, value: "U/hr", comment: "Basal rate unit.")
    }()

	static let carbs:String = {
		return NSLocalizedString("treatments_carbs", tableName: filename, bundle: Bundle.main, value: "Carbs", comment: "Carbs.")
	}()

	static let insulin:String = {
		return NSLocalizedString("treatments_insulin", tableName: filename, bundle: Bundle.main, value: "Bolus", comment: "Bolus.")
	}()

	static let exercise:String = {
		return NSLocalizedString("treatments_exercise", tableName: filename, bundle: Bundle.main, value: "Exercise", comment: "Exercise.")
	}()

    static let bgCheck:String = {
        return NSLocalizedString("treatments_bgcheck", tableName: filename, bundle: Bundle.main, value: "BG Check", comment: "Blood Glucose Check")
    }()

    static let basalRate:String = {
        return NSLocalizedString("treatments_basalRate", tableName: filename, bundle: Bundle.main, value: "Temp Basal", comment: "Temp Basal")
    }()

    static let basalInjection = NSLocalizedString("treatments_basalInjection", tableName: filename, bundle: .main, value: "Basal (Injection)", comment: "Long-acting insulin injection, not a pump basal rate")
    static let basalInjectionCopiedFooter = NSLocalizedString("treatments_basalInjectionCopiedFooter", tableName: filename, bundle: .main, value: "The basal amount and type have been copied from the previous entry", comment: "Footer for a new basal injection prefilled from the previous entry")
    static let insulinDescription = NSLocalizedString("treatments_insulinDescription", tableName: filename, bundle: .main, value: "Insulin Type", comment: "Name of the long-acting insulin")
    static let insulinDescriptionPlaceholder = NSLocalizedString("treatments_insulinDescriptionPlaceholder", tableName: filename, bundle: .main, value: "e.g. Tresiba", comment: "Example long-acting insulin name")
    static let invalidBasalInjectionValueMessage = NSLocalizedString("treatments_invalidBasalInjectionValueMessage", tableName: filename, bundle: .main, value: "Please enter more than 0 and up to 150 units, in steps of 0.5.", comment: "Basal injections require 0.5-unit steps greater than zero and no more than 150 units")

    static let automaticBasal: String = {
        return NSLocalizedString("treatments_automaticBasal", tableName: filename, bundle: Bundle.main, value: "Automatic Basal", comment: "One automatic basal insulin delivery")
    }()

    static let siteChange:String = {
        return NSLocalizedString("treatments_siteChange", tableName: filename, bundle: Bundle.main, value: "Site Change", comment: "Site Change")
    }()

    static let sensorStart:String = {
        return NSLocalizedString("treatments_sensorStart", tableName: filename, bundle: Bundle.main, value: "Sensor Start", comment: "Sensor Start")
    }()

    static let pumpBatteryChange:String = {
        return NSLocalizedString("treatments_pumpBatteryChange", tableName: filename, bundle: Bundle.main, value: "Pump Battery Change", comment: "Pump Battery Change")
    }()

    static let note:String = {
        return NSLocalizedString("treatments_note", tableName: filename, bundle: Bundle.main, value: "Note", comment: "Free-form note treatment")
    }()

	static let questionMark:String = {
		return NSLocalizedString("treatments_question_mark", tableName: filename, bundle: Bundle.main, value: "?", comment: "Literally a question mark, used as unknown abbreviation.")
	}()

    static let cannotStoreFutureBGCheck:String = {
        return NSLocalizedString("treatments_cannotStoreFutureBGCheck", tableName: filename, bundle: Bundle.main, value: "You cannot store a BG Check in the future.\n\nIt will be stored at the actual time.", comment: "warn about trying to set a future bg value")
    }()

    static let enteredBy:String = {
        return NSLocalizedString("treatments_enteredBy", tableName: filename, bundle: Bundle.main, value: "Entered By", comment: "the name of the uploader device or app")
    }()

    static let addTreatmentTitle:String = {
        return NSLocalizedString("treatments_add_title", tableName: filename, bundle: Bundle.main, value: "Add Treatment", comment: "Title of add treatment view.")
    }()

    static let editTreatmentTitle:String = {
        return NSLocalizedString("treatments_edit_title", tableName: filename, bundle: Bundle.main, value: "Edit Treatment", comment: "Title of edit treatment view.")
    }()

    static let filterTreatmentsLabel:String = {
        return NSLocalizedString("treatments_filterTreatmentsLabel", tableName: filename, bundle: Bundle.main, value: "Filter", comment: "Section header above the treatment type filter chips.")
    }()

    static let noTreatmentsToShow:String = {
        return NSLocalizedString("treatments_noTreatmentsToShow", tableName: filename, bundle: Bundle.main, value: "No treatments to show for this date.", comment: "Shown when no treatments match the current date and filters.")
    }()

    static let treatmentType: String = {
        return NSLocalizedString("treatments_treatmentType", tableName: filename, bundle: Bundle.main, value: "Treatment Type", comment: "Section heading when choosing a new treatment type.")
    }()

    static let type:String = {
        return NSLocalizedString("treatments_type", tableName: filename, bundle: Bundle.main, value: "Type", comment: "Treatment type label.")
    }()

    static let value:String = {
        return NSLocalizedString("treatments_value", tableName: filename, bundle: Bundle.main, value: "Value", comment: "Treatment value label.")
    }()

    static let notes:String = {
        return NSLocalizedString("treatments_notes", tableName: filename, bundle: Bundle.main, value: "Notes", comment: "Treatment note text label.")
    }()

    static let notePlaceholder:String = {
        return NSLocalizedString("treatments_notePlaceholder", tableName: filename, bundle: Bundle.main, value: "Enter note", comment: "Placeholder for a treatment note")
    }()

    static let deleteTreatment:String = {
        return NSLocalizedString("treatments_deleteTreatment", tableName: filename, bundle: Bundle.main, value: "Delete Treatment", comment: "Delete treatment button title.")
    }()

    static let invalidValueMessage:String = {
        return NSLocalizedString("treatments_invalidValueMessage", tableName: filename, bundle: Bundle.main, value: "Please enter a valid value greater than zero.", comment: "Shown when a treatment value is invalid.")
    }()

    static let invalidNoteMessage:String = {
        return NSLocalizedString("treatments_invalidNoteMessage", tableName: filename, bundle: Bundle.main, value: "Please enter a note.", comment: "Shown when a note treatment is missing text.")
    }()

    static let saveTreatment:String = {
        return NSLocalizedString("treatments_saveTreatment", tableName: filename, bundle: Bundle.main, value: "Save", comment: "Save treatment button title.")
    }()

    static let novoPenScanTitle = NSLocalizedString("treatments_novoPenScanTitle", tableName: filename, bundle: .main, value: "NovoPen", comment: "Title of the NovoPen scan result alert")
    static let novoPenScanButton = NSLocalizedString("treatments_novoPenScanButton", tableName: filename, bundle: .main, value: "Scan NovoPen", comment: "Accessibility label of the button that reads doses from a NovoPen")
    static let novoPenHoldNearPen = NSLocalizedString("treatments_novoPenHoldNearPen", tableName: filename, bundle: .main, value: "Hold the top of your iPhone against the end of the NovoPen", comment: "NFC scan sheet instruction")
    static let novoPenReadSuccess = NSLocalizedString("treatments_novoPenReadSuccess", tableName: filename, bundle: .main, value: "NovoPen read successfully", comment: "NFC scan sheet success message")
    static let novoPenReadFailed = NSLocalizedString("treatments_novoPenReadFailed", tableName: filename, bundle: .main, value: "Could not read the NovoPen. Keep the phone still against the pen and try again.", comment: "NFC scan sheet failure message")
    static let novoPenUnsupportedTag = NSLocalizedString("treatments_novoPenUnsupportedTag", tableName: filename, bundle: .main, value: "This is not a NovoPen 6 or NovoPen Echo Plus", comment: "NFC scan sheet message for a tag that is not a supported pen")
    static let novoPenNfcUnavailable = NSLocalizedString("treatments_novoPenNfcUnavailable", tableName: filename, bundle: .main, value: "NFC is not available on this device", comment: "Message shown when NFC cannot be used")
    static let novoPenSaveFailed = NSLocalizedString("treatments_novoPenSaveFailed", tableName: filename, bundle: .main, value: "The doses could not be saved", comment: "Message shown when saving pen doses fails")
    static let novoPenImportedFormat = NSLocalizedString("treatments_novoPenImportedFormat", tableName: filename, bundle: .main, value: "Added %d new doses from pen %@. Priming doses cannot be told apart from injections, so please delete any that are not real.", comment: "Result after reading a pen, first value is the number of added doses, second is the pen serial number")
    static let novoPenNothingNew = NSLocalizedString("treatments_novoPenNothingNew", tableName: filename, bundle: .main, value: "No new doses found on pen %@", comment: "Result after reading a pen without new doses, value is the pen serial number")
}
