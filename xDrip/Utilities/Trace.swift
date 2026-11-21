import CoreData
import Foundation
import os
import WatchConnectivity

/// application version
fileprivate var applicationVersion:String = {
    
    if let dictionary = Bundle.main.infoDictionary {

        if let version = dictionary["CFBundleShortVersionString"] as? String  {
            return version
        }
    }
    
    return "unknown"
    
}()

/// build number
fileprivate var buildNumber:String = {
    
    if let dictionary = Bundle.main.infoDictionary {
        
        if let buildnumber = dictionary["CFBundleVersion"] as? String  {
            return buildnumber
        }
        
    }
    
    return "unknown"
    
}()

/// log only used for debuglogging
fileprivate var log:OSLog = {
    let log:OSLog = OSLog(subsystem: ConstantsLog.subSystem, category: ConstantsLog.debuglogging)
    return log
}()

/// dateformatter for nslog
fileprivate let dateFormatNSLog: DateFormatter = {
    let dateFormatter = DateFormatter()
    dateFormatter.dateFormat = ConstantsLog.dateFormatNSLog
    
    return dateFormatter
}()

/// will only be used during development
func debuglogging(_ logtext:String) {
    os_log("%{public}@", log: log, type: .debug, logtext)
}

/// finds the path to where xdrip can save files
fileprivate func getDocumentsDirectory() -> URL {
    let paths = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)
    return paths[0]
}

/// Trace output is shared by BLE, HealthKit, networking and main-thread callers.
/// Keep the URL immutable so rotation cannot race its retain/release on another queue.
/// The lock serializes formatting, appending and rotation as one file operation.
fileprivate let traceFileName = getDocumentsDirectory().appendingPathComponent(ConstantsTrace.traceFileName + ".0.log")
fileprivate let traceOutputLock = NSLock()

/// Writes the existing developer trace and optionally offers a typed fact to the consumer log.
///
/// The developer outputs retain their existing settings, formatting and rotation behavior. Consumer
/// persistence is evaluated first and independently, so disabling OSLog, NSLog or trace files does not
/// disable troubleshooting history. The consumer store may suppress routine or repeated operational
/// facts that do not add support value.
///
/// - Parameters:
///   - message: Developer format string. It may contain private operational data and is never copied
///     into the consumer history.
///   - log: OSLog category instance used by the developer output.
///   - category: Category text retained in NSLog and trace-file output.
///   - type: Developer log severity.
///   - troubleshooting: Optional typed, consumer-safe fact. This is the only bridge to the consumer
///     store. `message`, variadic arguments, URLs and `Error` values never cross that boundary.
///   - args: Developer formatting arguments, with the existing maximum of ten.
///
/// Existing call sites need no changes. A call opts in only when it can construct a safe typed entry.
func trace(
    _ message: StaticString,
    log: OSLog,
    category: String,
    type: OSLogType,
    troubleshooting: TroubleshootingLogEntry? = nil,
    _ args: CVarArg...
) {

    // A call site must explicitly supply a typed troubleshooting entry. Never derive consumer
    // text from `message` or `args`: developer traces can contain URLs, identifiers, raw server
    // responses and other information that is inappropriate for a public support post.
    if let troubleshooting {
        TroubleshootingLogStore.shared.record(troubleshooting)
    }

    traceOutputLock.lock()
    defer { traceOutputLock.unlock() }
    
    // if oslog is enabled in settings, then do os_log
    if UserDefaults.standard.OSLogEnabled {

        switch args.count {
            
        case 0:
            os_log(message, log: log, type: type)
        case 1:
            os_log(message, log: log, type: type, args[0])
        case 2:
            os_log(message, log: log, type: type, args[0], args[1])
        case 3:
            os_log(message, log: log, type: type, args[0], args[1], args[2])
        case 4:
            os_log(message, log: log, type: type, args[0], args[1], args[2], args[3])
        case 5:
            os_log(message, log: log, type: type, args[0], args[1], args[2], args[3], args[4])
        case 6:
            os_log(message, log: log, type: type, args[0], args[1], args[2], args[3], args[4], args[5])
        case 7:
            os_log(message, log: log, type: type, args[0], args[1], args[2], args[3], args[4], args[5], args[6])
        case 8:
            os_log(message, log: log, type: type, args[0], args[1], args[2], args[3], args[4], args[5], args[6], args[7])
        case 9:
            os_log(message, log: log, type: type, args[0], args[1], args[2], args[3], args[4], args[5], args[6], args[7], args[8])
        case 10:
            os_log(message, log: log, type: type, args[0], args[1], args[2], args[3], args[4], args[5], args[6], args[7], args[8], args[9])
        default:
            os_log(message, log: log, type: type)
            
        }

    }
    
    // calculate string to log, replacing arguments
    
    var argumentsCounter: Int = 0
    
    var actualMessage = message.description
   
    // try to find the publicMark as long as argumentsCounter is less than the number of arguments
    while argumentsCounter < args.count {
        
        // mark to replace
        let publicMark = "%{public}"
        
        // get array of indexes of location of publicMark
        let indexesOfPublicMark = actualMessage.indexes(of: "%{public}")
        
        if indexesOfPublicMark.count > 0 {
            
            // range starts from first character until just before the publicMark
            let startOfMessageRange = actualMessage.startIndex..<indexesOfPublicMark[0]
            // text as String, until just before the publicMark
            let startOfMessage = String(actualMessage[startOfMessageRange])
            
            // range starts from just after the publicMark till the end
            var endOfMessageRange = actualMessage.index(indexesOfPublicMark[0], offsetBy: publicMark.count)..<actualMessage.endIndex
            // text as String, from just after the publicMark till the end
            var endOfMessage = String(actualMessage[endOfMessageRange])
            
            // no start looking for String Format Specifiers
            // possible formatting see https://developer.apple.com/library/archive/documentation/CoreFoundation/Conceptual/CFStrings/formatSpecifiers.html#//apple_ref/doc/uid/TP40004265
            // not doing them all
            
            if endOfMessage.starts(with: "@") {
                let indexOfAt = endOfMessage.indexes(of: "@")
                endOfMessageRange = endOfMessage.index(after: indexOfAt[0])..<endOfMessage.endIndex
                endOfMessage = String(endOfMessage[endOfMessageRange])
                if let argValue = args[argumentsCounter] as? String {
                    endOfMessage = argValue + endOfMessage
                }
            } else if endOfMessage.starts(with: "d") || endOfMessage.starts(with: "D") {
                let indexOfAt = endOfMessage.indexes(of: "d", options: [NSString.CompareOptions.caseInsensitive])
                endOfMessageRange = endOfMessage.index(after: indexOfAt[0])..<endOfMessage.endIndex
                endOfMessage = String(endOfMessage[endOfMessageRange])
                if let argValue = args[argumentsCounter] as? Int {
                    endOfMessage = argValue.description + endOfMessage
                }
            } else if endOfMessage.starts(with: "f") || endOfMessage.starts(with: "F") {
                let indexOfAt = endOfMessage.indexes(of: "f", options: [NSString.CompareOptions.caseInsensitive])
                endOfMessageRange = endOfMessage.index(after: indexOfAt[0])..<endOfMessage.endIndex
                endOfMessage = String(endOfMessage[endOfMessageRange])
                if let argValue = args[argumentsCounter] as? Double {
                    endOfMessage = argValue.description + endOfMessage
                }
            }
            
            actualMessage = startOfMessage + endOfMessage
            
        } else {
            // there's no more occurrences of the publicMark, no need to continue
            break
        }
        
        argumentsCounter += 1
        
    }
    
    // create timeStamp to use in NSLog and tracefile
    let timeStamp = dateFormatNSLog.string(from: Date())
    
    // nslog if enabled and if type = debug, then check also if debug logging is required
    if UserDefaults.standard.NSLogEnabled && (type != .debug || (type == .debug && UserDefaults.standard.addDebugLevelLogsInTraceFileAndNSLog)) {
        
        NSLog("%@", ConstantsLog.tracePrefix + " " + timeStamp + " " + applicationVersion + " " + buildNumber + " " + category + " " + Date().toStringForTrace(timeStyle: .medium, dateStyle: .none) + " " + actualMessage)
        
    }
    
    // write trace to file, only if type is not .debug or type is .debug and addDebugLevelLogsInTraceFileAndNSLog is true
    if type != .debug || (type == .debug && UserDefaults.standard.addDebugLevelLogsInTraceFileAndNSLog) {
       
        do {
            
            let textToWrite = timeStamp + " " + applicationVersion + " " + buildNumber + " " + category + " " + actualMessage + "\n"
            
            if let fileHandle = FileHandle(forWritingAtPath: traceFileName.path) {
                defer { try? fileHandle.close() }
                
                // file already exists, go to end of file and append text
                try fileHandle.seekToEnd()
                try fileHandle.write(contentsOf: Data(textToWrite.utf8))
                
            } else {
                
                // file doesn't exist yet
                try textToWrite.write(to: traceFileName, atomically: true, encoding: String.Encoding.utf8)
                
            }
            
        } catch {
            NSLog("%@", ConstantsLog.tracePrefix + " " + dateFormatNSLog.string(from: Date()) + " write trace to file failed")
        }
        
    }
   
    
    // check if tracefile has reached limit size and if yes rotate the files
    // Read uncached file metadata under the same lock as appends and rotation.
    // Changing the metadata API alone cannot make concurrent writes or URL mutation safe.
    if let attributes = try? FileManager.default.attributesOfItem(atPath: traceFileName.path),
       let fileSizeInt = attributes[.size] as? NSNumber {
        let maxBytes = UInt64(ConstantsTrace.maximumFileSizeInMB) * 1024 * 1024
        if fileSizeInt.uint64Value > maxBytes {
            rotateTraceFiles()
        }
    }
    
}

fileprivate func rotateTraceFiles() {

    // assign fileManager
    let fileManager = FileManager.default
    
    // first check if last trace file exists
    let lastFile = getDocumentsDirectory().appendingPathComponent(ConstantsTrace.traceFileName + "." + (ConstantsTrace.maximumAmountOfTraceFiles - 1).description + ".log")
    if fileManager.fileExists(atPath: lastFile.path) {
        
        do {
            try fileManager.removeItem(at: lastFile)
        } catch {
            debuglogging("failed to delete file " + lastFile.absoluteString)
        }
        
    }
    
    // now rename trace files if they exist,
    for indexFrom0ToMax in 0...(ConstantsTrace.maximumAmountOfTraceFiles - 2) {
        
        let index = (ConstantsTrace.maximumAmountOfTraceFiles - 2) - indexFrom0ToMax
        
        let file = getDocumentsDirectory().appendingPathComponent(ConstantsTrace.traceFileName + "." + index.description + ".log")
        let newFile = getDocumentsDirectory().appendingPathComponent(ConstantsTrace.traceFileName + "." + (index + 1).description + ".log")
        
        if fileManager.fileExists(atPath: file.path) {

            do {
                try fileManager.moveItem(at: file, to: newFile)
            } catch {
                debuglogging("failed to rename file " + lastFile.absoluteString)
            }
            
        }
    }
    
    // The active path stays unchanged. The next append creates a new .0 file.
    
}

class Trace {
    
    // MARK: - private properties
    
    /// CoreDataManager to use
    private static var coreDataManager:CoreDataManager?
    
    /// BluetoothPeripheralManager to use
    private static var bluetoothPeripheralManager: BluetoothPeripheralManager?

    /// `initialize` may be called again as app services are rebuilt. Keep one clear process-start
    /// marker rather than making a service restart look like a full app relaunch.
    private static var didRecordTroubleshootingStart = false
    
    private static let paragraphSeperator = "\n===================================================\n"
    
    private static var timeStampAppBuild: Date {
        
        if let path = Bundle.main.path(forResource: "Info", ofType: "plist") {
            
            if let attributes = try? FileManager.default.attributesOfItem(atPath: path),
               let createdDate = attributes[.creationDate] as? Date {
                
                return createdDate
                
            }
            
        }
        
        return Date() // file metadata may be unavailable
        
    }
    
    private static var timeStampAppInstall: Date {
        
        if let documentsFolder = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).last {
            
            if let attributes = try? FileManager.default.attributesOfItem(atPath: documentsFolder.path),
               let installDate = attributes[.creationDate] as? Date {
                
                return installDate
                
            }
            
        }
        
        return Date() // file metadata may be unavailable
        
    }
    
    // MARK: - initializer
    
    static func initialize(coreDataManager: CoreDataManager?) {
        
        self.coreDataManager = coreDataManager

        if !didRecordTroubleshootingStart {
            didRecordTroubleshootingStart = true
            trace(
                "application tracing initialized",
                log: log,
                category: ConstantsLog.debuglogging,
                type: .info,
                troubleshooting: .standard(.app(.started))
            )
        }
        
    }
    
    // MARK: - public static functions
    
    /// creates file on disk with app info, and returns the file as Data and the filename
    @MainActor static func getAppInfoFileAsData() -> (Data?, String) {
        let blePeripherals = coreDataManager.map { BLEPeripheralAccessor(coreDataManager: $0).getBLEPeripherals() } ?? []
        let activeTransmitterType = UserDefaults.standard.cgmTransmitterType
        let activeLibre2: Libre2?
        if UserDefaults.standard.isMaster, activeTransmitterType == .Libre2 || activeTransmitterType == .Libre2Gen2 {
            let candidates = blePeripherals.filter {
                $0.shouldconnect && $0.libre2?.usesGen2 == (activeTransmitterType == .Libre2Gen2)
            }
            // Resolve the selected record, so an old Libre 2 in the device list
            // cannot supply the product or region for the active sensor.
            activeLibre2 = candidates.first { $0.address == bluetoothPeripheralManager?.currentCgmTransmitterAddress }?.libre2
                ?? (candidates.count == 1 ? candidates.first?.libre2 : nil)
        } else {
            activeLibre2 = nil
        }
        let activeLibre2Identification = activeLibre2?.identificationForDiagnostics()
        let activeLibre2TypeName = activeLibre2Identification?.diagnosticType ?? activeLibre2.map {
            "Libre 2/2 Plus Gen \($0.usesGen2 ? 2 : 1)"
        }

        var traceInfo = ""
        
        traceInfo.appendStringAndNewLine("\nDate & Timezone: " + Date().toStringForTrace(timeStyle: .full, dateStyle: .medium))
        
        traceInfo.appendStringAndNewLine(paragraphSeperator)
        
        // app name, version and build
        traceInfo.appendStringAndNewLine("App name: " + ConstantsHomeView.applicationName)
        traceInfo.appendStringAndNewLine("Version: " + applicationVersion)
        traceInfo.appendStringAndNewLine("Build number: " + buildNumber + " (" + timeStampAppBuild.toStringForTrace(timeStyle: .none, dateStyle: .medium) + ")\n")
        
        // app install and open timestamps
        traceInfo.appendStringAndNewLine("Installed on: " + timeStampAppInstall.toStringForTrace(timeStyle: .short, dateStyle: .medium) + " (" + timeStampAppInstall.daysAndHoursAgo(appendAgo: true, forTrace: true) + ")")
                
        if let timeStampAppLaunch = UserDefaults.standard.timeStampAppLaunch {
            traceInfo.appendStringAndNewLine("Last opened on: " + timeStampAppLaunch.toStringForTrace(timeStyle: .short, dateStyle: .medium) + " (" + timeStampAppLaunch.daysAndHoursAgo(appendAgo: true, forTrace: true) + ")")
        }
        
        traceInfo.appendStringAndNewLine(paragraphSeperator)
        
        traceInfo.appendStringAndNewLine("Help settings:")
        traceInfo.appendStringAndNewLine("    Translate automatically: " + UserDefaults.standard.translateOnlineHelp.description)

        // master or follower mode?
        traceInfo.appendStringAndNewLine("\nCGM Data Source: " + (UserDefaults.standard.isMaster ? "Master" : UserDefaults.standard.followerDataSourceType.descriptionForLogging()))
        traceInfo.appendStringAndNewLine("    Measurement unit: " + (UserDefaults.standard.bloodGlucoseUnitIsMgDl ? Texts_Common.mgdl : Texts_Common.mmol))

        if UserDefaults.standard.isMaster {
            traceInfo.appendStringAndNewLine("    Upload master values to Nightscout: " + UserDefaults.standard.masterUploadDataToNightscout.description)
            
            if let transmitterName = activeLibre2TypeName ?? activeTransmitterType?.displayName ?? UserDefaults.standard.cgmTransmitterTypeAsString {
                traceInfo.appendStringAndNewLine("    Active transmitter type: " + transmitterName)
            }
            
        } else {
            
            traceInfo.appendStringAndNewLine("    Keep-alive type: " + UserDefaults.standard.followerBackgroundKeepAliveType.description)
            traceInfo.appendStringAndNewLine("    Patient name: " + (UserDefaults.standard.followerPatientName?.description ?? "nil"))
            
            if UserDefaults.standard.followerDataSourceType == .nightscout {
                traceInfo.appendStringAndNewLine("    URL: " + ((UserDefaults.standard.nightscoutUrl?.description ?? "") != "" ? "present" : "missing"))
                traceInfo.appendStringAndNewLine("    Upload follower values to Nightscout: " + UserDefaults.standard.followerUploadDataToNightscout.description)
            }
            
            if UserDefaults.standard.followerDataSourceType == .libreLinkUp || UserDefaults.standard.followerDataSourceType == .libreLinkUpRussia {
                traceInfo.appendStringAndNewLine("    Username: " + ((UserDefaults.standard.libreLinkUpEmail?.description ?? "") != "" ? "present" : "missing"))
                traceInfo.appendStringAndNewLine("    Password: " + ((UserDefaults.standard.libreLinkUpPassword?.description ?? "") != "" ? "present" : "missing"))
                traceInfo.appendStringAndNewLine("    Region: " + (UserDefaults.standard.libreLinkUpRegion?.description ?? "nil"))
                traceInfo.appendStringAndNewLine("    Country: " + (UserDefaults.standard.libreLinkUpCountry?.description ?? "nil"))
                traceInfo.appendStringAndNewLine("    Is 15 day sensor: " + UserDefaults.standard.libreLinkUpIs15DaySensor.description)
                traceInfo.appendStringAndNewLine("    Upload LLU follower values to Nightscout: " + UserDefaults.standard.followerUploadDataToNightscout.description)
            }
            
            if UserDefaults.standard.followerDataSourceType == .dexcomShare {
                traceInfo.appendStringAndNewLine("    Username: " + ((UserDefaults.standard.dexcomShareAccountName?.description ?? "") != "" ? "present" : "missing"))
                traceInfo.appendStringAndNewLine("    Password: " + ((UserDefaults.standard.dexcomSharePassword?.description ?? "") != "" ? "present" : "missing"))
                traceInfo.appendStringAndNewLine("    Region: " + UserDefaults.standard.dexcomShareRegion.description)
                traceInfo.appendStringAndNewLine("    Upload Share follower values to Nightscout: " + UserDefaults.standard.followerUploadDataToNightscout.description)
            }
        }

        // BG post-processing can materially change the values shown and exported by xDrip4iOS.
        // Keep this as a separate section after the complete data-source block. Reuse the same
        // controlled descriptions as the Activity Log sharing header so an issue report always
        // shows adjustment, smoothing and five-minute reduction together.
        traceInfo.appendStringAndNewLine("\nBG post-processing settings:")
        for processingLine in TroubleshootingLogAppInfo.current().processingLines {
            traceInfo.appendStringAndNewLine("    " + processingLine)
        }
        
        traceInfo.appendStringAndNewLine("\nNotifications settings:")
        traceInfo.appendStringAndNewLine("    Show BG in notifications: " + UserDefaults.standard.showReadingInNotification.description)
        traceInfo.appendStringAndNewLine("    Notification interval: " + UserDefaults.standard.notificationInterval.description + " minutes")
        // report enablement separately because the style is remembered whilst disabled
        traceInfo.appendStringAndNewLine("    Live Activities enabled: " + UserDefaults.standard.liveActivitiesEnabled.description)
        traceInfo.appendStringAndNewLine("    Live Activity type: " + UserDefaults.standard.liveActivityType.debugDescription)
        traceInfo.appendStringAndNewLine("    Show BG in app badge: " + UserDefaults.standard.showReadingInAppBadge.description)
        traceInfo.appendStringAndNewLine("    Multiply app badge by 10: " + (UserDefaults.standard.bloodGlucoseUnitIsMgDl ? "\(UserDefaults.standard.multipleAppBadgeValueWith10.description) (but not used in mg/dL)" : UserDefaults.standard.multipleAppBadgeValueWith10.description))
                
        traceInfo.appendStringAndNewLine("\nHome screen settings:")
        traceInfo.appendStringAndNewLine("    Allow chart rotation: " + UserDefaults.standard.allowScreenRotation.description)
        traceInfo.appendStringAndNewLine("    Animate progress bar: " + UserDefaults.standard.animateProgressBar.description)
        traceInfo.appendStringAndNewLine("    Screen dimming type when locked: " + UserDefaults.standard.screenLockDimmingType.description)
        traceInfo.appendStringAndNewLine("    Show mini-chart: " + UserDefaults.standard.showMiniChart.description)
        traceInfo.appendStringAndNewLine("    Urgent high: " + UserDefaults.standard.urgentHighMarkValueInUserChosenUnitRounded.description)
        traceInfo.appendStringAndNewLine("    High: " + UserDefaults.standard.highMarkValueInUserChosenUnitRounded.description)
        traceInfo.appendStringAndNewLine("    Target: " + UserDefaults.standard.targetMarkValueInUserChosenUnitRounded.description)
        traceInfo.appendStringAndNewLine("    Low: " + UserDefaults.standard.lowMarkValueInUserChosenUnitRounded.description)
        traceInfo.appendStringAndNewLine("    Urgent low: " + UserDefaults.standard.urgentLowMarkValueInUserChosenUnitRounded.description)
        traceInfo.appendStringAndNewLine("    Hours to show on main chart: " + UserDefaults.standard.chartWidthInHours.description)
        traceInfo.appendStringAndNewLine("    Hours to show on mini-chart: " + UserDefaults.standard.miniChartHoursToShow.description)
        
        traceInfo.appendStringAndNewLine("\nTreatments settings:")
        traceInfo.appendStringAndNewLine("    Show treatments: " + UserDefaults.standard.showTreatmentsOnChart.description)
        
        traceInfo.appendStringAndNewLine("\nStatistics settings:")
        traceInfo.appendStringAndNewLine("    Show statistics: " + UserDefaults.standard.showStatistics.description)
        traceInfo.appendStringAndNewLine("    Statistics days: " + UserDefaults.standard.daysToUseStatistics.description)
        traceInfo.appendStringAndNewLine("    Time in Range type: " + UserDefaults.standard.timeInRangeType.description)
        traceInfo.appendStringAndNewLine("    Estimated HbA1c: " + UserDefaults.standard.statisticsUseHbA1c.description)
        traceInfo.appendStringAndNewLine("    GMI/HbA1c to mmols/mol: " + UserDefaults.standard.useIFCCA1C.description)
          
        traceInfo.appendStringAndNewLine("\nNightscout settings:")
        traceInfo.appendStringAndNewLine("    Nightscout enabled: " + UserDefaults.standard.nightscoutEnabled.description)
        traceInfo.appendStringAndNewLine("    AID Follow Type: " + UserDefaults.standard.nightscoutFollowType.description)
        if UserDefaults.standard.nightscoutEnabled {
            traceInfo.appendStringAndNewLine("    URL: " + ((UserDefaults.standard.nightscoutUrl?.description ?? "") != "" ? "present" : "missing"))
            traceInfo.appendStringAndNewLine("    API_SECRET: " + ((UserDefaults.standard.nightscoutAPIKey?.description ?? "") != "" ? "present" : "missing"))
            traceInfo.appendStringAndNewLine("    Token: " + ((UserDefaults.standard.nightscoutToken?.description ?? "") != "" ? "present" : "missing"))
            traceInfo.appendStringAndNewLine("    Port: " + ((UserDefaults.standard.nightscoutPort != 0) ? UserDefaults.standard.nightscoutPort.description : " missing"))
        }
        
        traceInfo.appendStringAndNewLine("\nDexcom Share settings:")
        traceInfo.appendStringAndNewLine("    Upload to Dexcom Share: " + UserDefaults.standard.uploadReadingstoDexcomShare.description)
        if UserDefaults.standard.uploadReadingstoDexcomShare {
            traceInfo.appendStringAndNewLine("    Account name: " + ((UserDefaults.standard.dexcomShareAccountName?.description ?? "") != "" ? "present" : "missing"))
            traceInfo.appendStringAndNewLine("    Password: " + ((UserDefaults.standard.dexcomSharePassword?.description ?? "") != "" ? "present" : "missing"))
            traceInfo.appendStringAndNewLine("    Use US servers: " + UserDefaults.standard.useUSDexcomShareurl .description)
            traceInfo.appendStringAndNewLine("    Receiver serial number: " + (UserDefaults.standard.dexcomShareUploadSerialNumber?.description ?? "nil"))
            traceInfo.appendStringAndNewLine("    Use upload schedule: " + UserDefaults.standard.dexcomShareUploadUseSchedule.description)
        }
                                             
        traceInfo.appendStringAndNewLine("\nApple Health settings:")
        traceInfo.appendStringAndNewLine("    Write to Apple Health: " + UserDefaults.standard.storeReadingsInHealthkit.description)
        
        traceInfo.appendStringAndNewLine("\nVoice settings:")
        traceInfo.appendStringAndNewLine("    Speak BG readings: " + UserDefaults.standard.speakReadings.description)
        if UserDefaults.standard.speakReadings {
            //if let languageCode = UserDefaults.standard.speakReadingLanguageCode {
                traceInfo.appendStringAndNewLine("    Language: " + Texts_SpeakReading.languageName.description)
            //}
            traceInfo.appendStringAndNewLine("    Speak trend: " + UserDefaults.standard.speakTrend.description)
            traceInfo.appendStringAndNewLine("    Speak delta: " + UserDefaults.standard.speakDelta.description)
            traceInfo.appendStringAndNewLine("    Speak interval: " + UserDefaults.standard.speakInterval.description + " minutes")
        }
        
        traceInfo.appendStringAndNewLine("\nCalendar events settings:")
        traceInfo.appendStringAndNewLine("    Create calendar events: " + UserDefaults.standard.createCalendarEvent.description)
        if UserDefaults.standard.createCalendarEvent {
            if let calendarId = UserDefaults.standard.calenderId {
                traceInfo.appendStringAndNewLine("    Calendar to use: " + calendarId)
            }
            traceInfo.appendStringAndNewLine("    Display trend: " + UserDefaults.standard.displayTrendInCalendarEvent.description)
            traceInfo.appendStringAndNewLine("    Display delta: " + UserDefaults.standard.displayDeltaInCalendarEvent.description)
            traceInfo.appendStringAndNewLine("    Display unit: " + UserDefaults.standard.displayUnitInCalendarEvent.description)
            traceInfo.appendStringAndNewLine("    Display visual indicator: " + UserDefaults.standard.displayVisualIndicatorInCalendarEvent.description)
            traceInfo.appendStringAndNewLine("    Event interval: " + UserDefaults.standard.calendarInterval.description + " minutes")
        }
        
        traceInfo.appendStringAndNewLine("\nContact Image settings:")
        traceInfo.appendStringAndNewLine("    Enable contact image: " + UserDefaults.standard.enableContactImage.description)
        traceInfo.appendStringAndNewLine("    Show trend: " + UserDefaults.standard.displayTrendInContactImage.description)
        traceInfo.appendStringAndNewLine("    Use high contrast: " + UserDefaults.standard.useHighContrastContactImage.description)
        
        traceInfo.appendStringAndNewLine("\nData management settings:")
        traceInfo.appendStringAndNewLine("    Retention period: " + UserDefaults.standard.retentionPeriodInDays.description + " days")
        
        // developer settings
        traceInfo.appendStringAndNewLine("\nDeveloper settings:")
        traceInfo.appendStringAndNewLine("    Show developer settings: " + UserDefaults.standard.showDeveloperSettings.description)
        traceInfo.appendStringAndNewLine("    NS log enabled: " + UserDefaults.standard.NSLogEnabled.description)
        traceInfo.appendStringAndNewLine("    OS log enabled: " + UserDefaults.standard.OSLogEnabled.description)
        traceInfo.appendStringAndNewLine("    Suppress unlock payload: " + UserDefaults.standard.suppressUnLockPayLoad.description)
        traceInfo.appendStringAndNewLine("    OS-AID share type: " + UserDefaults.standard.loopShareType.description)
        traceInfo.appendStringAndNewLine("    LibreLinkUp version: " + (UserDefaults.standard.libreLinkUpVersion?.description ?? "nil"))
        traceInfo.appendStringAndNewLine("    CareLink version: " + (UserDefaults.standard.careLinkVersion?.description ?? "nil"))
        traceInfo.appendStringAndNewLine("    CAGE max hours: " + UserDefaults.standard.CAGEMaxHours.description + " (default: " + ConstantsHomeView.CAGEDefaultMaxHours.description + ")")
        traceInfo.appendStringAndNewLine("    StandBy night mode enabled: " + UserDefaults.standard.allowStandByHighContrast.description)
        traceInfo.appendStringAndNewLine("    StandBy big numbers enabled: " + UserDefaults.standard.forceStandByBigNumbers.description)
        
        // misc settings
        traceInfo.appendStringAndNewLine("\nMisc settings:")
        traceInfo.appendStringAndNewLine("    Use debug level logs: " + UserDefaults.standard.addDebugLevelLogsInTraceFileAndNSLog.description)
        
        traceInfo.appendStringAndNewLine(paragraphSeperator)
        
        traceInfo.appendStringAndNewLine("General flags/variables:\n")
        // how many hours are selected for the chart width
        traceInfo.appendStringAndNewLine("    Selected chart width: " + UserDefaults.standard.chartWidthInHours.description + " hours")
        traceInfo.appendStringAndNewLine("    Hide screen lock warning: " + UserDefaults.standard.lockScreenDontShowAgain.description)
        traceInfo.appendStringAndNewLine("    Days to use for statistics calculations: " + UserDefaults.standard.daysToUseStatistics.description)
        
        
        // show the active sensor information from coredata
        traceInfo.appendStringAndNewLine(paragraphSeperator)
        traceInfo.appendStringAndNewLine("Active Sensor Information (from UserDefaults):\n")
        if !(!UserDefaults.standard.isMaster && UserDefaults.standard.followerDataSourceType == .nightscout) {
            let description = activeLibre2Identification?.logDescription
                ?? activeLibre2TypeName.map { $0 + ", region unavailable" }
                ?? UserDefaults.standard.activeSensorDescription ?? "nil"
            traceInfo.appendStringAndNewLine("    Description: " + description)
            if let startDate = UserDefaults.standard.activeSensorStartDate {
                traceInfo.appendStringAndNewLine("    Sensor start date: " + startDate.toStringForTrace(timeStyle: .short, dateStyle: .medium) + " (" + startDate.daysAndHoursAgo(appendAgo: true, forTrace: true) + ")")
            } else {
                traceInfo.appendStringAndNewLine("    Sensor start date: nil")
            }
            traceInfo.appendStringAndNewLine("    Sensor max days: " + (UserDefaults.standard.activeSensorMaxSensorAgeInDays ?? 0).description)
            traceInfo.appendStringAndNewLine("    Transmitter ID: " + (UserDefaults.standard.activeSensorTransmitterId?.description ?? "nil"))
        } else {
            traceInfo.appendStringAndNewLine("    Not used in Nightscout follower mode")
        }
        
        
        traceInfo.appendStringAndNewLine(paragraphSeperator)
        traceInfo.appendStringAndNewLine("Libre 2 Gen 2 credentials: " + Libre2Gen2CredentialStore.report())
        traceInfo.appendStringAndNewLine("Libre 3 credentials: " + Libre3IdentityStore.report())
        traceInfo.appendStringAndNewLine(paragraphSeperator)
        traceInfo.appendStringAndNewLine(Texts_NovoPen.nfcDevices + ":")
        for line in novoPenDeviceInfo(in: .standard) {
            traceInfo.appendStringAndNewLine(line)
        }

        // Info from coredata
        
        if let coreDataManager = coreDataManager {
            
            traceInfo.appendStringAndNewLine(paragraphSeperator)

            // accessors
            let alertEntriesAccessor = AlertEntriesAccessor(coreDataManager: coreDataManager)
            let alertTypesAccessor = AlertTypesAccessor(coreDataManager: coreDataManager)

            // all bluetooth transmitters
            traceInfo.appendStringAndNewLine("List of Bluetooth Peripherals:")
            
            for blePeripheral in blePeripherals {
                // Mark the peripheral currently selected for connection directly in the list. The
                // following sentence already exposes `shouldconnect`, but the suffix makes the
                // active CGM device immediately visible when an issue report contains several old
                // or temporarily disconnected transmitters.
                let activeDeviceSuffix = blePeripheral.shouldconnect ? " <--- (active CGM device)" : ""
                traceInfo.appendStringAndNewLine("\n    Name: " + blePeripheral.name + activeDeviceSuffix)
                traceInfo.appendStringAndNewLine("        Address: " + blePeripheral.address)
                if let alias = blePeripheral.alias {
                    traceInfo.appendStringAndNewLine("        Alias: " + alias)
                }
                traceInfo.appendStringAndNewLine("        " + ConstantsHomeView.applicationName + (blePeripheral.shouldconnect ? " is set" : " is *not* set") + " to try and connect to this peripheral")
                
                if let libreSensorType = blePeripheral.libreSensorType {
                    traceInfo.appendStringAndNewLine("Last known libreSensorType: " + libreSensorType.description)
                }

                for bluetoothPeripheralType in BluetoothPeripheralType.allCases {
                    
                    switch bluetoothPeripheralType {
                        
                    case .M5StackType:
                        if let m5Stack = blePeripheral.m5Stack, !m5Stack.isM5StickC {

                            traceInfo.appendStringAndNewLine("        Type: " + bluetoothPeripheralType.rawValue)
                            traceInfo.appendStringAndNewLine("        Battery level: " + m5Stack.batteryLevel.description)
                            
                            // if needed additional specific info can be added
      
                        }
                        
                    case .M5StickCType:
                        if let m5Stack = blePeripheral.m5Stack, m5Stack.isM5StickC {
                            
                            traceInfo.appendStringAndNewLine("        Type: " + bluetoothPeripheralType.rawValue)
                            traceInfo.appendStringAndNewLine("        Battery level: " + m5Stack.batteryLevel.description)
                            
                        }
                        
                    case .DexcomType:
                        if let dexcomG5 = blePeripheral.dexcomG5 {
                            
                            traceInfo.appendStringAndNewLine("        Type: " + bluetoothPeripheralType.rawValue)
                            
                            traceInfo.appendStringAndNewLine("        Transmitter start date: " + (dexcomG5.transmitterStartDate?.toStringForTrace(timeStyle: .short, dateStyle: .medium) ?? "nil") + " (" + (dexcomG5.transmitterStartDate?.daysAndHoursAgo(appendAgo: true, forTrace: true) ?? "nil") + ")")
                            
                            traceInfo.appendStringAndNewLine("        Sensor start date: " + (dexcomG5.sensorStartDate?.toStringForTrace(timeStyle: .short, dateStyle: .medium) ?? "nil") + " (" + (dexcomG5.sensorStartDate?.daysAndHoursAgo(appendAgo: true, forTrace: true) ?? "nil") + ")")
                            
                            traceInfo.appendStringAndNewLine("        Sensor status: " + (dexcomG5.sensorStatus?.description ?? "nil"))
                            
                            traceInfo.appendStringAndNewLine("        Firmware: " + (dexcomG5.firmwareVersion?.description ?? "nil"))
                            
                            traceInfo.appendStringAndNewLine("        Connection mode: " + TroubleshootingDexcomConnectionMode(useOtherApp: dexcomG5.useOtherApp).name)

                            let bluetoothSlot = dexcomG5.effectiveDexcomG6BluetoothSlot()
                            traceInfo.appendStringAndNewLine(
                                "        Bluetooth channel: "
                                    + TroubleshootingDexcomBluetoothChannel(bluetoothSlot).name
                                    + " (0x"
                                    + String(format: "%02X", bluetoothSlot.rawValue)
                                    + ")"
                            )
                            
                            for line in DirectWatchSettings.diagnosticLines(transmitterID: blePeripheral.transmitterId, family: .g6,
                                                                           reachable: WCSession.isSupported() && WCSession.default.isReachable) {
                                traceInfo.appendStringAndNewLine("        " + line)
                            }

                            traceInfo.appendStringAndNewLine("        Is Anubis?: " + dexcomG5.isAnubis.description)
                            
                            traceInfo.appendStringAndNewLine("        Last reset: " + (dexcomG5.lastResetTimeStamp?.toStringForTrace(timeStyle: .short, dateStyle: .medium) ?? "nil") + " (" + (dexcomG5.lastResetTimeStamp?.daysAndHoursAgo(appendAgo: true, forTrace: true) ?? "nil") + ")")
                            
                            // if needed additional specific info can be added
                            traceInfo.appendStringAndNewLine("        Voltage A: " + dexcomG5.voltageA.description + "0mV")
                            traceInfo.appendStringAndNewLine("        Voltage B: " + dexcomG5.voltageB.description + "0mV")
                            traceInfo.appendStringAndNewLine("        Battery status: " + DexcomBatteryStatus(voltageB: Int(dexcomG5.voltageB), family: .g5).rawValue)
                            
                        }
                        
                    case .BubbleType:
                        if let bubble = blePeripheral.bubble {
                            
                            traceInfo.appendStringAndNewLine("        Type: " + bluetoothPeripheralType.rawValue)
                            traceInfo.appendStringAndNewLine("        Battery level: " + bubble.batteryLevel.description)
                            
                        }

                    case .MiaoMiaoType:
                        if let miaoMiao = blePeripheral.miaoMiao {
                            
                            traceInfo.appendStringAndNewLine("        Type: " + bluetoothPeripheralType.rawValue)
                            traceInfo.appendStringAndNewLine("        Battery level: " + miaoMiao.batteryLevel.description)
                            
                        }
                        
                    case .Libre3Type, .Libre2Type, .Libre2Gen2Type:
                        let peripheral: NSManagedObject? = bluetoothPeripheralType == .Libre3Type
                            ? blePeripheral.libre3 : blePeripheral.libre2
                        if bluetoothPeripheralType == .Libre3Type, let libre3 = blePeripheral.libre3 {
                            traceInfo.appendStringAndNewLine("        Type: " + libre3.productName)
                        }
                        if bluetoothPeripheralType != .Libre3Type, let libre2 = blePeripheral.libre2, libre2.bluetoothPeripheralType() == bluetoothPeripheralType {
                            let identification = libre2 === activeLibre2 ? activeLibre2Identification : libre2.identificationForDiagnostics()
                            let generation = libre2.usesGen2 ? 2 : 1
                            traceInfo.appendStringAndNewLine("        Type: " + (identification?.diagnosticType ?? "Libre 2/2 Plus Gen \(generation)"))
                            traceInfo.appendStringAndNewLine("        Sensor identification: " + (identification?.logDescription ?? "Gen \(generation), region unavailable"))
                        }
                        if let peripheral, bluetoothPeripheralType != .Libre2Gen2Type {
                            let session = WCSession.isSupported() ? WCSession.default : nil
                            let watchID = session.flatMap { DirectWatchSingleLinkPhoneCoordinator.selectedWatchID(for: $0) }
                            for line in DirectWatchSettings.libreDiagnosticLines(
                                serialNumber: blePeripheral.sensorSerialNumber, peripheralID: peripheral.objectID.uriRepresentation(),
                                selectedWatchID: watchID, reachable: session?.isReachable == true
                            ) {
                                traceInfo.appendStringAndNewLine("        " + line)
                            }
                        }

                    case .Libre3HeartBeatType:
                        if blePeripheral.libre2heartbeat != nil {
                            
                            traceInfo.appendStringAndNewLine("        Type: " + bluetoothPeripheralType.rawValue)
                            // Report this device's saved choice; an existing connection may still use
                            // the previous mode until it reconnects, as recorded in the session trace.
                            let subscriptions = GenericHeartbeatSettings.load(blePeripheral.address).mode
                            traceInfo.appendStringAndNewLine("        Heartbeat subscriptions (configured): " + subscriptions.logDescription)
                            
                        }
                        
                    case .DexcomG7HeartBeatType:
                        if blePeripheral.dexcomG7HeartBeat != nil {
                            
                            traceInfo.appendStringAndNewLine("        Type: " + bluetoothPeripheralType.rawValue)
                            
                        }
                        
                    case .OmniPodHeartBeatType:
                        if blePeripheral.omniPodHeartBeat != nil {

                            traceInfo.appendStringAndNewLine("        Type: " + bluetoothPeripheralType.rawValue)

                        }

                    case .DexcomG7Type:
                        if let dexcomG7 = blePeripheral.dexcomG7 {
                            
                            traceInfo.appendStringAndNewLine("        Type: " + bluetoothPeripheralType.rawValue)
                            traceInfo.appendStringAndNewLine("        Sensor start date: " + (dexcomG7.sensorStartDate?.toStringForTrace(timeStyle: .short, dateStyle: .medium) ?? "nil") + " (" + (dexcomG7.sensorStartDate?.daysAndHoursAgo(appendAgo: true, forTrace: true) ?? "nil") + ")")
                            traceInfo.appendStringAndNewLine("        Sensor status: " + (dexcomG7.sensorStatus ?? "nil"))
                            
                            traceInfo.appendStringAndNewLine(
                                "        Sensor lifetime: "
                                    + DexcomG7SensorLifetime.diagnosticDescription(
                                        dexcomG7.sensorSessionLength?.doubleValue
                                    )
                            )
                            // Include the complete saved applicator scan beside the Bluetooth
                            // diagnostics. This allows an issue report to confirm which physical
                            // sensor was scanned and whether its printed dates were decoded
                            // correctly. These dates contain no time of day, so UTC formatting
                            // preserves the exact calendar day printed on the applicator.
                            traceInfo.appendStringAndNewLine("        Sensor code: " + (dexcomG7.sensorCode ?? "nil"))
                            traceInfo.appendStringAndNewLine("        Sensor lot: " + (dexcomG7.sensorLotNumber ?? "nil"))
                            traceInfo.appendStringAndNewLine("        Sensor serial: " + (dexcomG7.sensorSerialNumber ?? "nil"))
                            traceInfo.appendStringAndNewLine("        Product identifier: " + (dexcomG7.sensorProductIdentifier ?? "nil"))
                            traceInfo.appendStringAndNewLine("        Manufacture date: " + (dexcomG7.sensorManufactureDate?.toDateOnlyStringForTrace() ?? "nil"))
                            traceInfo.appendStringAndNewLine("        Expiry date: " + (dexcomG7.sensorExpirationDate?.toDateOnlyStringForTrace() ?? "nil"))
                            // Include saved protocol diagnostics even when they have not arrived yet.
                            // Explicit nil and zero values make issue reports show whether the sensor
                            // answered. The applicator code is included above because it is now part
                            // of the requested saved-sensor diagnostics.
                            traceInfo.appendStringAndNewLine("        Firmware: " + (dexcomG7.firmwareVersion ?? "nil"))
                            traceInfo.appendStringAndNewLine("        Firmware build: " + (dexcomG7.firmwareBuildVersion?.stringValue ?? "nil"))
                            traceInfo.appendStringAndNewLine("        Version code: " + (dexcomG7.firmwareVersionCode?.stringValue ?? "nil"))
                            traceInfo.appendStringAndNewLine("        Battery protocol status: " + dexcomG7.batteryStatus.description)
                            traceInfo.appendStringAndNewLine("        Voltage A: " + DexcomBatteryStatus.millivolts(fromRawVoltage: Int(dexcomG7.voltageA)).description + " mV")
                            traceInfo.appendStringAndNewLine("        Voltage B: " + DexcomBatteryStatus.millivolts(fromRawVoltage: Int(dexcomG7.voltageB)).description + " mV")
                            traceInfo.appendStringAndNewLine("        Battery resistance: " + dexcomG7.batteryResist.description)
                            traceInfo.appendStringAndNewLine("        Battery last read: " + (dexcomG7.batteryLastReadDate?.toStringForTrace(timeStyle: .short, dateStyle: .medium) ?? "nil"))
                            traceInfo.appendStringAndNewLine("        Battery classification: " + DexcomBatteryStatus(voltageB: Int(dexcomG7.voltageB), family: .g7).rawValue)
                            traceInfo.appendStringAndNewLine("        Connection mode: " + TroubleshootingDexcomConnectionMode(useOtherApp: dexcomG7.useOtherApp).name)

                            let bluetoothSlot = dexcomG7.effectiveDexcomG7BluetoothSlot()
                            traceInfo.appendStringAndNewLine(
                                "        Bluetooth channel: "
                                    + TroubleshootingDexcomBluetoothChannel(bluetoothSlot).name
                                    + " (0x"
                                    + String(format: "%02X", bluetoothSlot.rawValue)
                                    + ")"
                            )
                            let watchTarget = DirectWatchDexcomPhone.transmitterID(for: blePeripheral) ?? blePeripheral.transmitterId
                            for line in DirectWatchSettings.diagnosticLines(transmitterID: watchTarget, family: .g7,
                                                                           reachable: WCSession.isSupported() && WCSession.default.isReachable) {
                                traceInfo.appendStringAndNewLine("        " + line)
                            }
                        }

                    case .MedtrumTouchCareNanoType:
                        if let medtrumNano = blePeripheral.medtrumTouchCareNano {

                            traceInfo.appendStringAndNewLine("        Type: " + bluetoothPeripheralType.rawValue)
                            if let firmware = medtrumNano.firmware {
                                traceInfo.appendStringAndNewLine("        Firmware: " + firmware)
                            }
                        }
                    }
                }
                
            }
            
            traceInfo.appendStringAndNewLine(paragraphSeperator)
            
            // all alertentries
            traceInfo.appendStringAndNewLine("List of Alarms:")
            
            for alertKind in AlertKind.allCases {
                
                traceInfo.appendStringAndNewLine("")
                
                traceInfo.appendStringAndNewLine("    " + alertKind.descriptionForLogging())
                
                let alertEntries = alertEntriesAccessor.getAllEntries(forAlertKind: alertKind, alertTypesAccessor: alertTypesAccessor)
                
                for alertEntry in alertEntries {
                    if alertEntry.isDisabled {
                        traceInfo.appendStringAndNewLine("        -> disabled")
                    } else {
                        switch alertKind {
                        case .fastdrop:
                            traceInfo.appendStringAndNewLine("        -> start: " + alertEntry.start.convertMinutesToTimeAsString() + " / value: " +  alertEntry.value.description + " / when < " +  alertEntry.triggerValue.description + " / alarm type: " + alertEntry.alertType.description)
                        case .fastrise:
                            traceInfo.appendStringAndNewLine("        -> start: " + alertEntry.start.convertMinutesToTimeAsString() + " / value: " +  alertEntry.value.description + " / when > " +  alertEntry.triggerValue.description + " / alarm type: " + alertEntry.alertType.description)
                        default:
                            traceInfo.appendStringAndNewLine("        -> start: " + alertEntry.start.convertMinutesToTimeAsString() + " / value: " +  alertEntry.value.description + " / alarm type: " + alertEntry.alertType.description)
                        }
                    }
                }
            }
            
            traceInfo.appendStringAndNewLine(paragraphSeperator)
        
            // all alert types
            traceInfo.appendStringAndNewLine("List of Alarm Types:\n")
            
            for alertType in alertTypesAccessor.getAllAlertTypes() {
                
                traceInfo.appendStringAndNewLine("    Name: " + alertType.description)
                traceInfo.appendStringAndNewLine("        Enabled: " + alertType.enabled.description)
                traceInfo.appendStringAndNewLine("        Override mute: " + alertType.overridemute.description)
                traceInfo.appendStringAndNewLine("        Vibrate: " + alertType.vibrate.description)
                traceInfo.appendStringAndNewLine("        Snooze via notification: " + alertType.snooze.description)
                traceInfo.appendStringAndNewLine("        Default snooze period: " + alertType.snoozeperiod.description)
                if let soundname = alertType.soundname {
                    traceInfo.appendStringAndNewLine("        Sound: " + soundname)
                } else {
                    traceInfo.appendStringAndNewLine("        Sound: " + "default iOS sound")
                }
                
                traceInfo.appendStringAndNewLine("")
                
            }
        }
        
        return (traceInfo.data(using: .utf8), ConstantsTrace.appInfoFileName)
        
    }
    
    /// NovoPen registrations are stored in settings and are available without Core Data.
    static func novoPenDeviceInfo(in defaults: UserDefaults) -> [String] {
        let pens = defaults.registeredNovoPens.sorted { $0.key < $1.key }
        guard !pens.isEmpty else { return ["", "    " + Texts_NovoPen.noPens] }

        let history = NovoPenScanHistory(defaults: defaults)
        var lines: [String] = []
        for (serial, pen) in pens {
            let insulinName = pen.insulinName?.split(whereSeparator: \.isWhitespace).joined(separator: " ")
            lines.append(contentsOf: [
                "",
                "    \(Texts_NovoPen.penModel): \(pen.model?.title ?? Texts_Common.unknown)",
                "        \(Texts_NovoPen.serialNumber): \(serial)",
                "        \(Texts_NovoPen.penColour): \(pen.colour?.title ?? Texts_Common.unknown)",
                "        \(Texts_NovoPen.treatmentType): \(pen.kind.title)",
                "        \(Texts_NovoPen.insulinName): \(insulinName ?? Texts_NovoPen.notSet)",
                "        \(Texts_NovoPen.importMode): \(pen.importMode.title)",
                "        \(Texts_NovoPen.purgeLimit): \(pen.purgeLimit.title)"
            ])
            if let model = pen.model {
                lines.append("        \(Texts_NovoPen.doseIncrement): \(model.doseIncrement.formatted()) U")
                lines.append("        \(Texts_NovoPen.maximumDose): \(model.maximumDose.formatted()) U")
            }
            if let scan = history.scans(for: serial).first {
                let timestamp = scan.scannedAt.toStringForTrace(timeStyle: .medium, dateStyle: .medium)
                lines.append("        \(Texts_NovoPen.lastScan): \(timestamp) (\(scan.status.title))")
                if let diagnostic = scan.diagnostic {
                    lines.append("        \(Texts_NovoPen.lastScanDiagnostic): \(diagnostic.title) [\(diagnostic.rawValue)]")
                }
            } else {
                lines.append("        \(Texts_NovoPen.lastScan): \(Texts_NovoPen.noneRecorded)")
            }
        }
        return lines
    }

    /// returns tuple, first type is an array of Data, each element is a tracefile converted to Data, second type is String, each element is the name of the tracefile
    static func getTraceFilesInData() -> ([Data], [String]) {
        
        var traceFilesInData = [Data]()
        var traceFileNames = [String]()
        
        for index in 0..<ConstantsTrace.maximumAmountOfTraceFiles {
            
            let filename = ConstantsTrace.traceFileName + "." + index.description + ".log"
            
            let file = getDocumentsDirectory().appendingPathComponent(filename)
            
            if FileHandle(forWritingAtPath: file.path) != nil {

                do {
                    // create traceFile info as data
                    let fileData = try Data(contentsOf: file)
                    traceFilesInData.append(fileData)
                    traceFileNames.append(filename)
                } catch {
                    debuglogging("failed to create data from  " + filename)
                }
                
            }
        }
        
        return (traceFilesInData, traceFileNames)
        
    }
    
}
