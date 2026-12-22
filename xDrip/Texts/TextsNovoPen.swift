//
//  TextsNovoPen.swift
//  xdrip
//
//  Created by Bozhidar Ch on 10/11/26.
//

import Foundation

/// NovoPen device, import, and scan history text.
enum Texts_NovoPen {
    static private let filename = "Treatments"

    static let holdPenNearPhone: String = {
        return NSLocalizedString("novopen_holdPenNearPhone", tableName: filename, bundle: Bundle.main, value: "Hold the display end of your NovoPen near the top of your iPhone", comment: "NFC system sheet prompt while waiting for the pen.")
    }()

    static let scanComplete: String = {
        return NSLocalizedString("novopen_scanComplete", tableName: filename, bundle: Bundle.main, value: "NFC Scan Successful", comment: "Success message displayed in the iOS NFC sheet after reading a NovoPen.")
    }()

    static let notAPen: String = {
        return NSLocalizedString("novopen_notAPen", tableName: filename, bundle: Bundle.main, value: "This is not a NovoPen", comment: "NFC system sheet message when the scanned tag is not a NovoPen.")
    }()

    static let scanFailed: String = {
        return NSLocalizedString("novopen_scanFailed", tableName: filename, bundle: Bundle.main, value: "NovoPen scan failed", comment: "NFC system sheet message when reading the pen failed.")
    }()

    static let readingDoses: String = {
        return NSLocalizedString("novopen_readingDoses", tableName: filename, bundle: Bundle.main, value: "Reading pen… %d doses", comment: "NFC system sheet message while reading the pen; %d is the number of doses received so far.")
    }()

    static let readIncomplete: String = {
        return NSLocalizedString("novopen_readIncomplete", tableName: filename, bundle: Bundle.main, value: "Read interrupted – scan again for the rest", comment: "Shown in the NFC sheet when the pen read was cut short.")
    }()

    static let purgeLimit = NSLocalizedString("novopen_purgeLimit", tableName: filename, bundle: .main, value: "Purge limit", comment: "Maximum dose the app may suggest as a purge shot.")
    static let purgeLimitExplanation = NSLocalizedString("novopen_purgeLimitExplanation", tableName: filename, bundle: .main, value: "A shot at or below this limit is treated as a purge if another shot follows within 10 seconds.", comment: "Explains the inclusive per-pen size limit and the fixed time window.")

    static let importMode = NSLocalizedString("novopen_importMode", tableName: filename, bundle: .main, value: "Import mode", comment: "Per-pen preference for when to save treatments.")
    static let automaticImport = NSLocalizedString("novopen_automaticImport", tableName: filename, bundle: .main, value: "Automatic", comment: "Show an import proposal with automatic dose and purge selections.")
    static let reviewImport = NSLocalizedString("novopen_reviewImport", tableName: filename, bundle: .main, value: "Review first", comment: "Review doses before saving them.")
    static let manualReview = NSLocalizedString("novopen_manualReview", tableName: filename, bundle: .main, value: "Manual review", comment: "Open the NovoPen import review from the automatic proposal.")
    static let importBolus = NSLocalizedString("novopen_importBolus", tableName: filename, bundle: .main, value: "Import Bolus", comment: "Title of the NovoPen review screen for a bolus pen.")
    static let importBasal = NSLocalizedString("novopen_importBasal", tableName: filename, bundle: .main, value: "Import Basal", comment: "Title of the NovoPen review screen for a basal pen.")
    static let importAction = NSLocalizedString("novopen_importAction", tableName: filename, bundle: .main, value: "Import", comment: "Confirm the NovoPen import.")
    static let possibleDuplicate = NSLocalizedString("novopen_possibleDuplicate", tableName: filename, bundle: .main, value: "Possible duplicate", comment: "A downloaded dose could belong to more than one pen.")
    static let purgeShot = NSLocalizedString("novopen_purgeShot", tableName: filename, bundle: .main, value: "Purge shot", comment: "Accessibility label for excluding a purge shot from Treatments.")

    static let proposedBoluses = NSLocalizedString("novopen_proposedBoluses", tableName: filename, bundle: .main, value: "%d new boluses to import", comment: "Bolus count in an import proposal.")
    static let proposedBasal = NSLocalizedString("novopen_proposedBasal", tableName: filename, bundle: .main, value: "%d new basal doses to import", comment: "Basal dose count in an import proposal.")
    static let proposedPurgeShots = NSLocalizedString("novopen_proposedPurgeShots", tableName: filename, bundle: .main, value: "%d purge shots will be ignored", comment: "Purge shot count in an import proposal.")

    static let importedBoluses = NSLocalizedString("novopen_importedBoluses", tableName: filename, bundle: .main, value: "%d new boluses imported", comment: "Scan result count for new bolus entries.")

    static let importedBasal = NSLocalizedString("novopen_importedBasal", tableName: filename, bundle: .main, value: "%d new basal imported", comment: "Scan result count for new basal entries.")

    static let ignoredPurgeShots = NSLocalizedString("novopen_ignoredPurgeShots", tableName: filename, bundle: .main, value: "%d purge shots ignored", comment: "Count of earlier entries ignored in sequences whose final dose was imported on this scan.")


    static let skippedEntries: String = {
        return NSLocalizedString("novopen_skippedEntries", tableName: filename, bundle: Bundle.main, value: ", skipped %d error entries", comment: "Appended to the result alert; %d is the number of pen log entries that were errors.")
    }()

    static let penKindBasal: String = {
        return NSLocalizedString("novopen_penKindBasal", tableName: filename, bundle: Bundle.main, value: "Basal", comment: "Button: this pen holds long-acting (basal) insulin.")
    }()

    static let scanPen: String = {
        return NSLocalizedString("novopen_scanPen", tableName: filename, bundle: Bundle.main, value: "Scan NovoPen with NFC", comment: "Action to scan the selected NovoPen over NFC.")
    }()

    static let penKindBolus: String = {
        return NSLocalizedString("novopen_penKindBolus", tableName: filename, bundle: Bundle.main, value: "Bolus", comment: "Menu item: this pen holds rapid-acting (bolus) insulin.")
    }()

    static let scanResultTitle: String = {
        return NSLocalizedString("novopen_scanResultTitle", tableName: filename, bundle: Bundle.main, value: "NovoPen", comment: "Title of the alert that shows the result of a pen scan.")
    }()

    static let forgetPen: String = {
        return NSLocalizedString("novopen_forgetPen", tableName: filename, bundle: Bundle.main, value: "Forget NovoPen", comment: "Menu item: forget this pen; it has to be added again before its doses are read.")
    }()

    static let selectPenType = NSLocalizedString("novopen_selectPenType", tableName: filename, bundle: .main, value: "Select…", comment: "Placeholder before choosing Bolus or Basal for a pen.")

    static let penAlreadyAdded = NSLocalizedString("novopen_penAlreadyAdded", tableName: filename, bundle: .main, value: "This pen is already in Devices.", comment: "Message when a user tries to register a pen twice.")

    static let forgetPenAction = NSLocalizedString("novopen_forgetPenAction", tableName: filename, bundle: .main, value: "Forget", comment: "Destructive confirmation button to forget a registered NovoPen.")

    static let forgetPenMessage = NSLocalizedString("novopen_forgetPenMessage", tableName: filename, bundle: .main, value: "Add the pen again to scan it. Previously imported treatments will stay in your history.", comment: "Confirmation when removing a registered NovoPen.")

    static let serialNumber = NSLocalizedString("novopen_serialNumber", tableName: filename, bundle: .main, value: "Serial number", comment: "Label for the pen identifier read during NFC registration.")

    static let importedDoses = NSLocalizedString("novopen_importedDoses", tableName: filename, bundle: .main, value: "Imported doses", comment: "Number of treatments saved from the scan.")

    static let recentScans = NSLocalizedString("novopen_recentScans", tableName: filename, bundle: .main, value: "Recent scans", comment: "Title of the scan history for one NovoPen.")

    static let noRecentScans = NSLocalizedString("novopen_noRecentScans", tableName: filename, bundle: .main, value: "No recent scans for this pen.", comment: "Empty state of the scan history.")

    static let clearScans = NSLocalizedString("novopen_clearScans", tableName: filename, bundle: .main, value: "Clear scan history", comment: "Action to clear the scan history for a pen.")

    static let clearScansMessage = NSLocalizedString("novopen_clearScansMessage", tableName: filename, bundle: .main, value: "Imported doses will stay in Treatments.", comment: "Confirmation before clearing the scan history.")

    static let scanDate = NSLocalizedString("novopen_scanDate", tableName: filename, bundle: .main, value: "Scan time", comment: "Date and time at which a scan started.")

    static let scanStatus = NSLocalizedString("novopen_scanStatus", tableName: filename, bundle: .main, value: "Status", comment: "Outcome of a NovoPen scan.")

    static let scanDetails = NSLocalizedString("novopen_scanDetails", tableName: filename, bundle: .main, value: "Scan details", comment: "Title of a single NovoPen scan report.")

    static let scanCompleted = NSLocalizedString("novopen_scanCompleted", tableName: filename, bundle: .main, value: "Completed", comment: "Status of a completed NovoPen scan.")

    static let scanPartial = NSLocalizedString("novopen_scanPartial", tableName: filename, bundle: .main, value: "Partial read", comment: "Status of a NovoPen scan that read only part of the log.")

    static let scanCancelled = NSLocalizedString("novopen_scanCancelled", tableName: filename, bundle: .main, value: "Cancelled", comment: "Status when the user cancels the NFC scan.")

    static let scanEntries = NSLocalizedString("novopen_scanEntries", tableName: filename, bundle: .main, value: "Pen entries", comment: "Section of counts in the scan report.")

    static let validEntries = NSLocalizedString("novopen_validEntries", tableName: filename, bundle: .main, value: "Valid entries read", comment: "Count of valid entries read from the pen.")

    static let invalidEntries = NSLocalizedString("novopen_invalidEntries", tableName: filename, bundle: .main, value: "Invalid entries skipped", comment: "Count of invalid entries read from the pen.")

    static let alreadyRecorded = NSLocalizedString("novopen_alreadyRecorded", tableName: filename, bundle: .main, value: "Already recorded", comment: "Count of entries already present as treatments or previously deleted.")

    static let purgeShotsIgnored = NSLocalizedString("novopen_purgeShotsIgnored", tableName: filename, bundle: .main, value: "Purge shots ignored", comment: "Count of pen entries excluded as purge shots.")

    static let outsideImportWindow = NSLocalizedString("novopen_outsideImportWindow", tableName: filename, bundle: .main, value: "Outside the import window", comment: "Count of entries older than the treatment import window.")

    static let transferResponse = NSLocalizedString("novopen_transferResponse", tableName: filename, bundle: .main, value: "Transfer response", comment: "Response code from the pen dose-log transfer.")

    static let tagStatusWord = NSLocalizedString("novopen_tagStatusWord", tableName: filename, bundle: .main, value: "NFC status word", comment: "Hexadecimal status word returned by an NFC tag.")

    static let emptyLog = NSLocalizedString("novopen_emptyLog", tableName: filename, bundle: .main, value: "The pen reported an empty dose log.", comment: "Diagnostic for an empty pen log.")

    static let transferRefused = NSLocalizedString("novopen_transferRefused", tableName: filename, bundle: .main, value: "The pen declined the dose-log transfer.", comment: "Diagnostic for a refused transfer.")

    static let incompleteReport = NSLocalizedString("novopen_incompleteReport", tableName: filename, bundle: .main, value: "The pen returned an incomplete report. Scan again for the rest.", comment: "Diagnostic for a short dose report.")

    static let connectionInterrupted = NSLocalizedString("novopen_connectionInterrupted", tableName: filename, bundle: .main, value: "The NFC connection was interrupted. Scan again for the rest.", comment: "Diagnostic when the pen connection ended early.")

    static let unsupportedFormat = NSLocalizedString("novopen_unsupportedFormat", tableName: filename, bundle: .main, value: "The pen reported an unsupported dose-log format.", comment: "Diagnostic for an unsupported pen log format.")

    static let unregisteredPen = NSLocalizedString("novopen_unregisteredPen", tableName: filename, bundle: .main, value: "Add this NovoPen in Devices before scanning its doses.", comment: "Scan result when a pen from the Treatments toolbar is not registered.")

    static let wrongPen = NSLocalizedString("novopen_wrongPen", tableName: filename, bundle: .main, value: "A different pen was scanned. Hold this pen near your iPhone.", comment: "Scan message when another pen is detected.")

    static let scanTimedOut = NSLocalizedString("novopen_scanTimedOut", tableName: filename, bundle: .main, value: "The NFC scan timed out.", comment: "Diagnostic for an expired NFC session.")

    static let readFailed = NSLocalizedString("novopen_readFailed", tableName: filename, bundle: .main, value: "The dose log could not be read.", comment: "Diagnostic for an NFC scan failure.")

    static let importFailed = NSLocalizedString("novopen_importFailed", tableName: filename, bundle: .main, value: "The pen was read, but its doses could not be saved.", comment: "Diagnostic for a treatment storage failure.")

    static let deviceTypeCount = NSLocalizedString("novopen_deviceTypeCount", tableName: filename, bundle: .main, value: "%d types", comment: "Number of device types in a Devices category.")

    static let doseSpecification = NSLocalizedString("novopen_doseSpecification", tableName: filename, bundle: .main, value: "%@ U steps · Up to %@ U", comment: "Minimum dose increment and maximum per injection for a NovoPen model.")

    static let penActivity = NSLocalizedString("novopen_penActivity", tableName: filename, bundle: .main, value: "Pen Activity", comment: "NovoPen detail section containing imported doses and recent scans.")
    static let penInformation = NSLocalizedString("novopen_penInformation", tableName: filename, bundle: .main, value: "Pen Information", comment: "NovoPen detail section containing the pen colour and serial number.")
    static let penSettings = NSLocalizedString("novopen_penSettings", tableName: filename, bundle: .main, value: "Pen Settings", comment: "NovoPen detail section containing editable pen settings.")
    static let treatmentType = NSLocalizedString("novopen_treatmentType", tableName: filename, bundle: .main, value: "Treatment type", comment: "Label for the pen's Bolus or Basal setting.")

    static let insulinName = NSLocalizedString("novopen_insulinName", tableName: filename, bundle: .main, value: "Insulin name", comment: "Name of the insulin currently assigned to the pen.")

    static let insulinNamePlaceholder = NSLocalizedString("novopen_insulinNamePlaceholder", tableName: filename, bundle: .main, value: "Insulin name", comment: "Placeholder for the name of the insulin currently in the pen.")

    static let addPenScanInstructions = NSLocalizedString("novopen_addPenScanInstructions", tableName: filename, bundle: .main, value: "Tap the NFC scan button in the top-right corner, then hold the display end of your NovoPen near the top of your iPhone until the scan finishes.", comment: "Instructions below the treatment role choices once the pen details are complete.")

    static let penColour = NSLocalizedString("novopen_penColour", tableName: filename, bundle: .main, value: "Pen colour", comment: "Title above the available colours for the selected NovoPen model.")

    static let silver = NSLocalizedString("novopen_silver", tableName: filename, bundle: .main, value: "Silver", comment: "NovoPen body colour.")

    static let darkBlue = NSLocalizedString("novopen_darkBlue", tableName: filename, bundle: .main, value: "Dark blue", comment: "NovoPen body colour.")

    static let lightBlue = NSLocalizedString("novopen_lightBlue", tableName: filename, bundle: .main, value: "Light blue", comment: "NovoPen Echo Plus body colour.")

    static let red = NSLocalizedString("novopen_red", tableName: filename, bundle: .main, value: "Red", comment: "NovoPen body colour.")

    static let activityAdded = NSLocalizedString("novopen_activityAdded", tableName: filename, bundle: .main, value: "Added for %@", comment: "Activity Log: added a pen for bolus or basal.")

    static let activityForgotten = NSLocalizedString("novopen_activityForgotten", tableName: filename, bundle: .main, value: "Forgotten", comment: "Activity Log: removed a pen.")

    static let activityType = NSLocalizedString("novopen_activityType", tableName: filename, bundle: .main, value: "Now logs %@", comment: "Activity Log: new bolus or basal setting.")

    static let activityInsulin = NSLocalizedString("novopen_activityInsulin", tableName: filename, bundle: .main, value: "Insulin %1$@ → %2$@", comment: "Activity Log: previous and new insulin name.")

    static let notSet = NSLocalizedString("novopen_notSet", tableName: filename, bundle: .main, value: "Not set", comment: "An insulin name has not been set.")

    static let nfcDevices = NSLocalizedString("novopen_nfcDevices", tableName: filename, bundle: .main, value: "NovoPen devices (NFC)", comment: "Diagnostic export section for NovoPen.")

    static let noPens = NSLocalizedString("novopen_noPens", tableName: filename, bundle: .main, value: "No NovoPen devices configured", comment: "Diagnostic export empty device section.")

    static let penModel = NSLocalizedString("novopen_penModel", tableName: filename, bundle: .main, value: "Model", comment: "Diagnostic export pen model label.")

    static let doseIncrement = NSLocalizedString("novopen_doseIncrement", tableName: filename, bundle: .main, value: "Dose increment", comment: "Diagnostic export minimum dose increment label.")

    static let maximumDose = NSLocalizedString("novopen_maximumDose", tableName: filename, bundle: .main, value: "Maximum dose", comment: "Diagnostic export per-injection maximum label.")

    static let lastScan = NSLocalizedString("novopen_lastScan", tableName: filename, bundle: .main, value: "Last scan", comment: "Diagnostic export latest scan label.")

    static let lastScanDiagnostic = NSLocalizedString("novopen_lastScanDiagnostic", tableName: filename, bundle: .main, value: "Last scan diagnostic", comment: "Diagnostic export latest scan issue label.")

    static let noneRecorded = NSLocalizedString("novopen_noneRecorded", tableName: filename, bundle: .main, value: "None recorded", comment: "Diagnostic export empty scan history.")
}
