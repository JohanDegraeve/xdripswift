import Foundation

class Texts_BluetoothPeripheralsView {
    
    static private let filename = "BluetoothPeripheralsView"
    
    static let screenTitle: String = {
        return NSLocalizedString("screenTitle", tableName: filename, bundle: Bundle.main, value: "Devices", comment: "when the devices list is shown, title of the view")
    }()
    
    static let selectCategory: String = {
        return NSLocalizedString("selectCategory", tableName: filename, bundle: Bundle.main, value: "Select Type", comment: "when clicking add button in screen with list of bluetoothperipherals, title of pop up where user  needs to select bluetooth peripheral category")
    }()
 
    static let selectType: String = {
        return NSLocalizedString("selectType", tableName: filename, bundle: Bundle.main, value: "Select Transmitter Type", comment: "when clicking add button in screen with list of bluetoothperipherals, after having selected the category, a new pop up appears, this is the title of pop up where user  needs to select bluetooth peripheral type")
    }()

    static let noBluetoothPeripheralsConfigured: String = {
        return NSLocalizedString("noBluetoothPeripheralsConfigured", tableName: filename, bundle: Bundle.main, value: "No Bluetooth devices configured", comment: "Shown when the Bluetooth devices list is empty")
    }()

    static func hiddenDeviceCount(_ count: Int) -> String {
        let format = NSLocalizedString("hiddenDeviceCount", tableName: filename, value: "(%@ hidden)", comment: "Trailing count of devices hidden by the Devices filter. The placeholder is a localized number.")
        return String.localizedStringWithFormat(format, count.formatted())
    }

    static let heartbeatDeviceFooter: String = {
        return NSLocalizedString("heartbeatDeviceFooter", tableName: filename, bundle: Bundle.main, value: "A heartbeat device does not provide glucose readings. It uses Bluetooth activity to wake the app in the background so follower updates, alarms, badges and notifications can keep running.", comment: "Follower HeartBeat bluetooth list footer. Explains that the device wakes the app in the background but does not provide glucose readings.")
    }()

    static let m5StackDeviceFooter: String = {
        return NSLocalizedString("m5StackDeviceFooter", tableName: filename, bundle: Bundle.main, value: "M5Stack devices are small ESP32-based external displays. They can show glucose values sent from xDrip4iOS over Bluetooth.", comment: "M5Stack bluetooth type selection footer. Explains what M5Stack devices do.")
    }()
    
    static let batteryLevel: String = {
        return NSLocalizedString("batteryLevel", tableName: filename, bundle: Bundle.main, value: "Battery Level", comment: "title of the cell where transmitter battery level is shown in detailed screen")
    }()
    
    static let noMultipleActiveCGMsAllowed: String = {
        return NSLocalizedString("noMultipleActiveCGMsAllowed", tableName: filename, bundle: Bundle.main, value: "You already have one CGM transmitter connected.\n\nVerify your other CGM transmitters and click 'Stop Scanning', 'Disconnect' or just delete them if needed.", comment: "When adding a new cgm transmitter, but the user has another one already which is either connected or trying to connect")
    }()

    static let noMultipleActiveCGMsAllowedFooter: String = {
        return NSLocalizedString("noMultipleActiveCGMsAllowedFooter", tableName: filename, bundle: Bundle.main, value: "You already have one CGM connected.", comment: "Short footer shown in Bluetooth CGM detail when another CGM is already active")
    }()
}


enum Texts_CareSens {
    private static let filename = "BluetoothPeripheralsView"

    static let glucoseMeters = NSLocalizedString("careSens_glucoseMeters", tableName: filename, value: "Glucose Meters", comment: "Glucose meter setup and Devices screen.")
    static let hideInactive = NSLocalizedString("careSens_hideInactive", tableName: filename, value: "Hide inactive devices", comment: "Hide saved devices with connections disabled.")
    static let noActiveDevices = NSLocalizedString("careSens_noActiveDevices", tableName: filename, value: "No active devices", comment: "Glucose meter setup and Devices screen.")
    static let pairInstructions = NSLocalizedString("careSens_pairInstructions", tableName: filename, value: "Hold S until SET appears. Press the right arrow to select YES, then press S. When BT appears, press the right arrow until PAIR appears, then press S. When the meter shows PIN, tap Scan for Meter.", comment: "Glucose meter setup and Devices screen.")
    static let scanLabel = NSLocalizedString("careSens_scanLabel", tableName: filename, value: "Scan Meter Label", comment: "CareSens meter label scanner.")
    static let labelInstructions = NSLocalizedString("careSens_labelInstructions", tableName: filename, value: "Point the camera at the square code on the back of the meter.", comment: "CareSens meter label scanner.")
    static let labelMatch = NSLocalizedString("careSens_labelMatch", tableName: filename, value: "Matches scanned meter", comment: "CareSens meter label scanner.")
    static let labelCameraUnavailable = NSLocalizedString("careSens_labelCameraUnavailable", tableName: filename, value: "Camera unavailable. Close the scanner to select the meter manually.", comment: "CareSens meter label scanner.")
    static let scan = NSLocalizedString("careSens_scan", tableName: filename, value: "Scan for Meter", comment: "Glucose meter setup and Devices screen.")
    static let pairing = NSLocalizedString("careSens_pairing", tableName: filename, value: "Pairing…", comment: "Glucose meter setup and Devices screen.")
    static let pairingCode = NSLocalizedString("careSens_pairingCode", tableName: filename, value: "When iOS asks, enter the PIN shown on your meter. It will look like 1234 56.", comment: "Glucose meter setup and Devices screen.")
    static let meterNotFound = NSLocalizedString("careSens_meterNotFound", tableName: filename, value: "No meter found. Put it in pairing mode and scan again.", comment: "Glucose meter setup and Devices screen.")
    static let pairingFailed = NSLocalizedString("careSens_pairingFailed", tableName: filename, value: "Pairing was not completed. Put the meter in pairing mode and try again.", comment: "Glucose meter setup and Devices screen.")
    static let bluetoothOff = NSLocalizedString("careSens_bluetoothOff", tableName: filename, value: "Turn on Bluetooth to connect the meter.", comment: "Glucose meter setup and Devices screen.")
    static let bluetoothDenied = NSLocalizedString("careSens_bluetoothDenied", tableName: filename, value: "Allow Bluetooth access for xDrip4iOS in Settings.", comment: "Glucose meter setup and Devices screen.")
    static let bluetoothUnavailable = NSLocalizedString("careSens_bluetoothUnavailable", tableName: filename, value: "Bluetooth is unavailable on this device.", comment: "Glucose meter setup and Devices screen.")
    static let meterAsleep = NSLocalizedString("careSens_meterAsleep", tableName: filename, value: "The meter did not connect. Hold the right arrow until bT SEnd appears and try again.", comment: "Glucose meter setup and Devices screen.")
    static let transferFailed = NSLocalizedString("careSens_transferFailed", tableName: filename, value: "The meter sync was incomplete. Wake the meter and try again.", comment: "Glucose meter setup and Devices screen.")
    static let saveFailed = NSLocalizedString("careSens_saveFailed", tableName: filename, value: "The meter changes could not be saved. Try again.", comment: "Glucose meter setup and Devices screen.")
    static let syncNow = NSLocalizedString("careSens_syncNow", tableName: filename, value: "Sync Now", comment: "Glucose meter setup and Devices screen.")
    static let syncing = NSLocalizedString("careSens_syncing", tableName: filename, value: "Syncing…", comment: "Glucose meter setup and Devices screen.")
    static let waitingForMeter = NSLocalizedString("careSens_waitingForMeter", tableName: filename, value: "Waiting for meter…", comment: "Glucose meter setup and Devices screen.")
    static let automaticSyncInstructions = String(format: NSLocalizedString("careSens_automaticSyncInstructions", tableName: filename, value: "The CareSens Dual will automatically sync when you eject the test strip as long as %@ is open.", comment: "Automatic meter sync instructions. The placeholder is the app name."), ConstantsHomeView.applicationName)
    static let manualSyncInstructions = NSLocalizedString("careSens_manualSyncInstructions", tableName: filename, value: "For a manual sync, hold the right arrow on the meter until bT SEnd appears.", comment: "Glucose meter setup and Devices screen.")
    static let lastSync = NSLocalizedString("careSens_lastSync", tableName: filename, value: "Last Sync", comment: "Glucose meter setup and Devices screen.")
    static let lastSyncSubtitle = NSLocalizedString("careSens_lastSyncSubtitle", tableName: filename, value: "Last sync: %@", comment: "Glucose meter row subtitle with a formatted date and time.")
    static let noLastSync = NSLocalizedString("careSens_noLastSync", tableName: filename, value: "Last sync: none", comment: "Glucose meter row subtitle before the first sync.")
    static let neverSynced = NSLocalizedString("careSens_neverSynced", tableName: filename, value: "Never", comment: "Glucose meter setup and Devices screen.")
    static let lastImport = NSLocalizedString("careSens_lastImport", tableName: filename, value: "Last Import", comment: "Glucose meter setup and Devices screen.")
    static let deferredReadings = NSLocalizedString("careSens_deferredReadings", tableName: filename, value: "Deferred readings", comment: "Count of meter readings held for a later sync.")
    static let status = NSLocalizedString("careSens_status", tableName: filename, value: "Status", comment: "Glucose meter setup and Devices screen.")
    static let ready = NSLocalizedString("careSens_ready", tableName: filename, value: "Ready to sync", comment: "Glucose meter setup and Devices screen.")
    static let synced = NSLocalizedString("careSens_synced", tableName: filename, value: "Sync complete", comment: "Glucose meter setup and Devices screen.")
    static let noNewReadings = NSLocalizedString("careSens_noNewReadings", tableName: filename, value: "No new readings", comment: "Glucose meter setup and Devices screen.")
    static let importedCounts = NSLocalizedString("careSens_importedCounts", tableName: filename, value: "BG Checks: %1$d · Ketones: %2$d", comment: "Glucose meter setup and Devices screen.")
    static let reviewHistory = NSLocalizedString("careSens_reviewHistory", tableName: filename, value: "Review Meter History", comment: "Glucose meter setup and Devices screen.")
    static let reviewRequired = NSLocalizedString("careSens_reviewRequired", tableName: filename, value: "Review required", comment: "Meter status while the initial history review is pending.")
    static let reviewInstructions = NSLocalizedString("careSens_reviewInstructions", tableName: filename, value: "Select the readings to add to Treatments. Once you finish, new readings will import automatically.", comment: "Glucose meter setup and Devices screen.")
    static let noHistory = NSLocalizedString("careSens_noHistory", tableName: filename, value: "No readings to import.", comment: "Glucose meter setup and Devices screen.")
    static let selectAll = NSLocalizedString("careSens_selectAll", tableName: filename, value: "Select All", comment: "Glucose meter setup and Devices screen.")
    static let skipHistory = NSLocalizedString("careSens_skipHistory", tableName: filename, value: "Skip Existing Readings", comment: "Glucose meter setup and Devices screen.")
    static let removeMeter = NSLocalizedString("careSens_removeMeter", tableName: filename, value: "Remove Meter", comment: "Glucose meter setup and Devices screen.")
    static let removeMeterMessage = NSLocalizedString("careSens_removeMeterMessage", tableName: filename, value: "Readings already imported will stay in Treatments.", comment: "Glucose meter setup and Devices screen.")
    static let clockMismatch = NSLocalizedString("careSens_clockMismatch", tableName: filename, value: "Check the date and time on the meter. Imported readings use the meter’s time.", comment: "Glucose meter setup and Devices screen.")
}
