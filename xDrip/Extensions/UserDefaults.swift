import Foundation
#if os(iOS)
import UIKit
import ActivityKit

/// Controls how native automatic-basal insulin deliveries are presented on glucose charts.
enum AutomaticBasalRenderingStyle: Int, CaseIterable {
    case deliveredDoses = 0
    case simulatedTempBasals = 1

    var title: String {
        switch self {
        case .deliveredDoses:
            return Texts_SettingsView.careLinkAutomaticBasalDeliveredDoses
        case .simulatedTempBasals:
            return Texts_SettingsView.careLinkAutomaticBasalSimulatedTempBasals
        }
    }
}

#endif

extension UserDefaults {

    #if os(iOS)
    /// shared user defaults
    private static let sharedUserDefaults = UserDefaults(suiteName: Bundle.main.appGroupSuiteName)

    /// common function to be called if user default needs to be stored in shared user defaults
    public static func storeInSharedUserDefaults(value: Any, forKey key: String) {

        // setting to be stored also in shared userdefaults because it's used by the today widget
        if let sharedUserDefaults = sharedUserDefaults {
            sharedUserDefaults.set(value, forKey: key)
        }

    }

    #endif

    /// keys for settings and user defaults. For reading and writing settings, the keys should not be used, the specific functions kan be used.
    public enum Key: String {
        // User configurable Settings

        // Online Help

        /// should the online help by automatically translated?
        case translateOnlineHelp = "translateOnlineHelp"

        // Data Source

        /// is master mode selected?
        case isMaster = "isMaster"
        /// should master data be uploaded to Nightscout?
        case masterUploadDataToNightscout = "masterUploadDataToNightscout"
        /// which follower mode is selected?
        case followerDataSourceType = "followerDataSourceType"
        /// which remote service owns treatment and pump imports?
        case therapyDataSourceType = "therapyDataSourceType"
        /// should follower data (if not from Nightscout) be uploaded to Nightscout?
        case followerUploadDataToNightscout = "followerUploadDataToNightscout"
        /// should we try to keep the follower alive in the background? If so, which type?
        case followerBackgroundKeepAliveType = "followerBackgroundKeepAliveType"
        /// patient name (optional) - useful for users who follow various people
        case followerPatientName = "followerPatientName"
        /// timestamp of last successful connection to follower service
        case timeStampOfLastFollowerConnection = "timeStampOfLastFollowerConnection"

        // LibreLinkUp account info
        /// LibreLinkUp username
        case libreLinkUpEmail = "libreLinkUpEmail"
        /// LibreLinkUp password
        case libreLinkUpPassword = "libreLinkUpPassword"
        /// LibreLinkUp login is allowed, or prevented?
        case libreLinkUpPreventLogin = "libreLinkUpPreventLogin"
        /// The user explicitly ended the local LibreLinkUp session.
        case libreLinkUpManuallyLoggedOut = "libreLinkUpManuallyLoggedOut"
        /// LibreLinkUp region
        case libreLinkUpRegion = "libreLinkUpRegion"
        /// LibreLinkUp countr abbreviation (send in server response)
        case libreLinkUpCountry = "libreLinkUpCountry"
        /// LibreLinkUp version to send in the http header
        case libreLinkUpVersion = "libreLinkUpVersion"
        /// LibreLinkUp terms need to be re-accepted
        case libreLinkUpReAcceptNeeded = "libreLinkUpReAcceptNeeded"
        ///LibreLinkUp is a 15 day "Plus" sensor being used?
        case libreLinkUpIs15DaySensor = "libreLinkUpIs15DaySensor"

        // Medtrum EasyView account info
        /// Medtrum EasyView username/email
        case medtrumEasyViewEmail = "medtrumEasyViewEmail"
        /// Medtrum EasyView password
        case medtrumEasyViewPassword = "medtrumEasyViewPassword"
        /// Medtrum EasyView login is allowed, or prevented?
        case medtrumEasyViewPreventLogin = "medtrumEasyViewPreventLogin"
        /// The user explicitly ended the local Medtrum EasyView session.
        case medtrumEasyViewManuallyLoggedOut = "medtrumEasyViewManuallyLoggedOut"
        /// Medtrum EasyView user type from login response ("P" = patient, "M" = caregiver/monitor)
        case medtrumEasyViewUserType = "medtrumEasyViewUserType"
        /// Cached JSON data of caregiver's patient connections (serialized [MedtrumEasyViewPatientConnection])
        case medtrumEasyViewCachedConnections = "medtrumEasyViewCachedConnections"
        /// Selected patient UID for caregiver accounts (nil = "My Account" / patient mode)
        case medtrumEasyViewSelectedPatientUid = "medtrumEasyViewSelectedPatientUid"
        /// CareLink account username used to pre-fill the Medtronic login page.
        case careLinkUsername = "careLinkUsername"
        /// CareLink account password used to pre-fill the Medtronic login page.
        case careLinkPassword = "careLinkPassword"
        /// Non-secret CareLink environment selected explicitly or inferred on first use.
        case careLinkRegion = "careLinkRegion"
        /// Last proven device clock offsets scoped to region, account and patient.
        case careLinkDeviceOffsets = "careLinkDeviceOffsets"
        /// Non-secret stable identifier for the personal CareLink account represented as a patient.
        case careLinkSelectedPatientID = "careLinkSelectedPatientID"
        /// Store-wide historical repair completed and saved successfully.
        case careLinkTimestampRepairCompleted = "careLinkTimestampRepairCompleted"
        case careLinkHistoryRestoreGeneration = "careLinkHistoryRestoreGeneration"
        /// Corroborated patient namespaces used to deduplicate future imports.
        case careLinkPatientAliases = "careLinkPatientAliases"
        /// CarePartner mobile app version used for discovery and data requests.
        case careLinkVersion = "careLinkVersion"
        /// Flag indicating if the last connections fetch failed (to show error in UI)
        case medtrumEasyViewConnectionsFetchFailed = "medtrumEasyViewConnectionsFetchFailed"

        // General

        /// bloodglucose unit
        case bloodGlucoseUnitIsMgDl = "bloodGlucoseUnit"
        /// should notification be shown with reading yes or no
        case showReadingInNotification = "showReadingInNotification"
        /// should readings be shown in app badge yes or no
        case showReadingInAppBadge = "showReadingInAppBadge"
        /// should reading by multiplied by 10
        case multipleAppBadgeValueWith10 = "multipleAppBadgeValueWith10"
        /// minimum time between two notifications, set by user
        case notificationInterval = "notificationInterval"
        /// should live activities be enabled independently of the selected style?
        case liveActivitiesEnabled = "liveActivitiesEnabled"
        /// which style should be remembered whilst live activities are disabled?
        case liveActivityType = "liveActivityType"
        /// which layout should the small Live Activity family use?
        case carPlayLiveActivityType = "carPlayLiveActivityType"
        case liveActivityShowIOBCOB = "liveActivityShowIOBCOB"
        /// should BG adjustment be enabled?
        case enableAdjustment = "enableAdjustment"
        /// Separate offset and curve controls. enableAdjustment remains the combined processing flag.
        case enableGlucoseAdjustment = "enableGlucoseAdjustment"
        case enableCurveAdjustment = "enableCurveAdjustment"
        /// should BG smoothing be enabled?
        case enableSmoothing = "enableSmoothing"
        /// BG smoothing period in minutes
        case bgSmoothingPeriodInMinutes = "bgSmoothingPeriodInMinutes"
        /// BG smoothing strength
        case bgSmoothingStrength = "bgSmoothingStrength"
        /// BG smoothing algorithm
        case bgSmoothingAlgorithm = "bgSmoothingAlgorithm"
        /// should faster CGM streams be reduced to visible 5 minute readings?
        case useFiveMinuteReadings = "useFiveMinuteReadings"
        /// timestamp from which the current 5 minute readings setting should be applied
        case fiveMinuteReadingsStartTimeStamp = "fiveMinuteReadingsStartTimeStamp"
        /// timestamp from which BG data exists for the current source context
        case postProcessingStartTimeStamp = "postProcessingStartTimeStamp"
        /// timestamp from which the current post processing settings should be applied
        case postProcessingApplyFromTimeStamp = "postProcessingApplyFromTimeStamp"
        /// current source context identifier used by BG post processing
        case postProcessingSourceContextIdentifier = "postProcessingSourceContextIdentifier"
        /// hours to show in the BG post processing preview chart
        case postProcessingPreviewChartHoursToShow = "postProcessingPreviewChartHoursToShow"

        // Home Screen and main chart settings

        /// should the screen/chart be allowed to rotate?
        case showMiniChart = "showMiniChart"
        /// Anchor basal to the top of the main chart.
        case renderBasalDownwards = "renderBasalDownwards"
        /// hours to show on the mini-chart?
        case miniChartHoursToShow = "miniChartHoursToShow"
        /// should the screen/chart be allowed to rotate?
        case allowScreenRotation = "allowScreenRotation"
        /// number of preceding days used by the landscape AGP comparison
        case landscapeComparisonDays = "landscapeComparisonDays"
        /// should the clock view be shown when the screen is locked?
        case showClockWhenScreenIsLocked = "showClockWhenScreenIsLocked"
        /// how (and if) the screen should be dimmed when screen lock is enabled
        case screenLockDimmingType = "screenLockDimmingType"
        /// should the original glucose values be shown on the main chart when post processing is enabled?
        case showOriginalBGReadings = "showOriginalBGReadings"
        /// should visible sensor noise UI be shown?
        case showSensorNoise = "showSensorNoise"
        /// how strictly should stored sensor noise values be interpreted?
        case sensorNoiseSensitivity = "sensorNoiseSensitivity"
        /// should actionable sensor health episodes create system notifications?
        case sensorHealthNotificationsEnabled = "sensorHealthNotificationsEnabled"
        /// show the objective lines in color or grey?
        case urgentHighMarkValue = "urgentHighMarkValue"
        /// high value
        case highMarkValue = "highMarkValue"
        /// low value
        case lowMarkValue = "lowMarkValue"
        /// urgent low value
        case urgentLowMarkValue = "urgentLowMarkValue"
        /// show the target line or hide it?
        case showTarget = "showTarget"
        /// target value
        case targetMarkValue = "targetMarkValue"



        // Treatment settings

        /// should the treatments be shown on the main chart?
        case showTreatmentsOnChart = "showTreatmentsOnChart"
        /// should the treatments be shown on the landscape chart?
        case showTreatmentsOnLandscapeChart = "showTreatmentsOnLandscapeChart"
        /// how native automatic-basal deliveries should be rendered on glucose charts
        case automaticBasalRenderingStyle = "automaticBasalRenderingStyle"
        /// micro-bolus threshold level in units
        case smallBolusTreatmentThreshold = "smallBolusTreatmentThreshold"
        /// carb chart label threshold in grams
        case smallCarbTreatmentThreshold = "smallCarbTreatmentThreshold"
        /// use larger minimum chart markers and narrower dose ranges
        case useSmallDoseTreatmentScale = "useSmallDoseTreatmentScale"
        /// NovoPen registration by NFC serial.
        case novoPenRegistrations = "novoPenRegistrations"
        /// Older settings and backups stored three separate dictionaries.
        case novoPenPenKinds = "novoPenPenKinds"
        case novoPenModels = "novoPenModels"
        case novoPenBodyColours = "novoPenBodyColours"
        /// should the micro-boluses be listed in the treatment list/table?
        case showSmallBolusTreatmentsInList = "showSmallBolusTreatmentsInList"
        /// should the normal boluses be listed in the treatment list/table?
        case showBolusTreatmentsInList = "showBolusTreatmentsInList"
        /// should the carbs be listed in the treatment list/table?
        case showCarbsTreatmentsInList = "showCarbsTreatmentsInList"
        /// should the basal rates be listed in the treatment list/table?
        case showBasalTreatmentsInList = "showBasalTreatmentsInList"
        /// should the BG Checks be listed in the treatment list/table?
        case showBgCheckTreatmentsInList = "showBgCheckTreatmentsInList"
        /// should the notes be listed in the treatment list/table?
        case showKetoneTreatmentsInList
        case hideInactiveBluetoothDevices
        case showNoteTreatmentsInList = "showNoteTreatmentsInList"
        /// should basal injections be listed independently of notes and pump basal?
        case showBasalInjectionTreatmentsInList = "showBasalInjectionTreatmentsInList"
        /// last saved dose used to prefill a new basal injection
        case lastBasalInjectionUnits = "lastBasalInjectionUnits"
        /// last saved insulin type used to prefill a new basal injection
        case lastBasalInjectionInsulinDescription = "lastBasalInjectionInsulinDescription"
        /// override the default canula age value (CAGE = time since site change)?
        case CAGEMaxHours = "CAGEMaxHours"

        // Statistics settings

        /// show the statistics? How many days should we use for the calculations?
        case showStatistics = "showStatistics"
        /// show the objective lines in color or grey?
        case daysToUseStatistics = "daysToUseStatistics"
        /// Use estimated HbA1c instead of GMI in on-screen statistics. Defaults to false.
        case statisticsUseHbA1c = "statisticsUseHbA1c"
        /// Display GMI or estimated HbA1c in IFCC units; retain the original persisted key.
        case useIFCCA1C = "useIFCCA1C"
        /// which type of TIR calculation is selected?
        case timeInRangeType = "timeInRangeType"
        /// should the TIR chart use a dynamic Y axis? If not, then it will be fixed from 0-100%
        case tirChartHasDynamicYAxis = "tirChartHasDynamicYAxis"
        /// no longer used, but will leave it here to prevent compiler coredata warnings
        case useStandardStatisticsRange = "useStandardStatisticsRange"
        /// use the newer TITR of 70-140mg/dL to calculate the statistics? If false, we will use the conventional TIR of 70-180mg/dL
        case useTITRStatisticsRange = "useTITRStatisticsRange"

        // Report settings

        /// patient name printed on generated CGM reports
        case reportPatientName = "reportPatientName"
        /// patient identifier printed on generated CGM reports
        case reportPatientID = "reportPatientID"
        /// preferred PDF paper size for generated CGM reports
        case reportPaperSize = "reportPaperSize"
        /// preferred analysis period for generated CGM reports
        case reportPeriod = "reportPeriod"
        /// preferred language for generated CGM reports
        case reportLanguage = "reportLanguage"

        // Alert settings

        /// when did the user snooze all alarms
        case snoozeAllAlertsFromDate = "snoozeAllAlertsFromDate"
        /// for how long did the user snooze all alarms
        case snoozeAllAlertsUntilDate = "snoozeAllAlertsUntilDate"
        /// whether alert-triggered snooze sheets should use the oversized presentation
        case preferLargeSnoozeScreen = "preferLargeSnoozeScreen"

        // Housekeeper settings

        /// For how many days should we keep Readings, Treatments and Calibrations?
        case retentionPeriodInDays = "retentionPeriodInDays"
        /// Should historical data be removed automatically during housekeeping?
        case automaticHousekeepingEnabled = "automaticHousekeepingEnabled"
        /// When did automatic housekeeping last complete successfully?
        case lastHousekeepingDate = "lastHousekeepingDate"
        /// When was automatic housekeeping last attempted?
        case lastHousekeepingAttemptDate = "lastHousekeepingAttemptDate"
        /// Which retention period was used by the last housekeeping attempt?
        case lastHousekeepingAttemptRetentionPeriodInDays = "lastHousekeepingAttemptRetentionPeriodInDays"
        /// Which retention period was used by the last successful housekeeping run?
        case lastHousekeepingRetentionPeriodInDays = "lastHousekeepingRetentionPeriodInDays"
        /// How many BG readings did the last housekeeping run remove?
        case lastHousekeepingBgReadingsDeleted = "lastHousekeepingBgReadingsDeleted"
        /// How many treatments did the last housekeeping run remove?
        case lastHousekeepingTreatmentsDeleted = "lastHousekeepingTreatmentsDeleted"
        /// How many unused calibrations did the last housekeeping run remove?
        case lastHousekeepingCalibrationsDeleted = "lastHousekeepingCalibrationsDeleted"

        // Sensor Info settings

        /// store the max sensor age in days if applicable to the active sensor type
        case maxSensorAgeInDays = "maxSensorAgeInDays"
        /// active sensor serial number
        case activeSensorSerialNumber = "activeSensorSerialNumber"
        /// active transmitter id
        case activeSensorTransmitterId = "activeSensorTransmitterId"
        /// active sensor description
        case activeSensorDescription = "activeSensorDescription"
        /// confirmed local Dexcom session identity (runtime-only)
        case dexcomSensorSessionIdentityData = "dexcomSensorSessionIdentityData"
        /// active sensor start date
        case activeSensorStartDate = "activeSensorStartDate"
        /// active sensor max days (lifetime)
        case activeSensorMaxSensorAgeInDays = "activeSensorMaxSensorAgeInDays"
        /// overriden active sensor max days (lifetime) - only used for G6 Anubis transmitters
        case activeSensorMaxSensorAgeInDaysOverridenAnubis = "activeSensorMaxSensorAgeInDaysOverridenAnubis"


        // Transmitter

        /// transmitter type
        case transmitterTypeAsString = "transmitterTypeAsString"

        // Nightscout

        /// should readings be uploaded to nightscout
        case nightscoutEnabled = "nightscoutEnabled"
        /// should we try and follow any specific AID system (Loop, Trio, AAPS, OpenAPS etc)?
        case nightscoutFollowType = "nightscoutFollowType"
        /// should schedule be used for nightscout upload ?
        case nightscoutUseSchedule = "nightscoutUseSchedule"
        /// - schedule for nightscout use, only applicable if nightscoutUseSchedule = true
        /// - string of values, seperate by '-', values are int values and represent minutes
        case nightscoutSchedule = "nightscoutSchedule"
        /// nightscout url
        case nightscoutUrl = "nightscoutUrl"
        /// nightscout api key
        case nightscoutAPIKey = "nightscoutAPIKey"
        /// send sensor start time to nightscout ?
        case uploadSensorStartTimeToNS = "uploadSensorStartTimeToNS"
        /// LibreLinkUp sensor start time most recently uploaded to Nightscout
        case libreLinkUpSensorStartDateUploadedToNS = "libreLinkUpSensorStartDateUploadedToNS"
        /// port number to use, 0 means not set
        case nightscoutPort = "nightscoutPort"
        /// token to use for authentication, 0 means not set
        case nightscoutToken = "nightscoutToken"

        /// is a  nightscout sync of treatments required
        ///
        /// will be set to true in viewcontroller when a treatment is created, modified or deleted. The value will be observed by NightscoutSyncManager and when set to true, the manager knows a new sync is required
        case nightscoutSyncRequired = "nightscoutSyncRequired"

        /// used to trigger view controllers that there's a change in TreatmentEntries
        ///
        /// value will be increased with 1 each time there's an update
        case nightscoutTreatmentsUpdateCounter = "nightscoutTreatmentsUpdateCounter"

        /// Nightscout profile stored as a JSON data object
        case nightscoutProfile = "nightscoutProfile"

        /// Nightscout deviceStatus stored as a JSON data object
        case nightscoutDeviceStatus = "nightscoutDeviceStatus"

        /// Nightscout deviceStatus update flag
        case nightscoutDeviceStatusWasUpdated = "nightscoutDeviceStatusWasUpdated"

        // Dexcom Share

        /// should readings be uploaded to Dexcom share
        case uploadReadingstoDexcomShare = "uploadReadingstoDexcomShare"
        /// dexcom share account name
        case dexcomShareAccountName = "dexcomShareAccountName"
        /// dexcom share password
        case dexcomSharePassword = "dexcomSharePassword"
        /// use US dexcomshare url true or false - used for Dexcom Share upload only
        case useUSDexcomShareurl = "useUSDexcomShareurl"
        /// the region (URL) that will be used for Dexcom Share Follower Mode
        case dexcomShareRegion = "dexcomShareRegion"
        /// the timestamp of the last failed login attempt
        case dexcomShareLoginFailedTimestamp = "dexcomShareLoginFailedTimestamp"
        /// The user explicitly ended the local Dexcom Share session.
        case dexcomShareManuallyLoggedOut = "dexcomShareManuallyLoggedOut"
        /// dexcom share serial number
        case dexcomShareUploadSerialNumber = "dexcomShareUploadSerialNumber"
        /// should schedule be used for dexcom share upload ?
        case dexcomShareUploadUseSchedule = "dexcomShareUploadUseSchedule"
        /// - schedule for dexcomShare upload use, only applicable if dexcomShareUploadUseSchedule = true
        /// - string of values, seperate by '-', values are int values and represent minutes
        case dexcomShareUploadSchedule = "dexcomShareUploadSchedule"

        // Healthkit

        /// should readings be stored in healthkit, true or false
        case storeReadingsInHealthkit = "storeReadingsInHealthkit"

        /// did user authorize the storage of readings in healthkit or not
        case storeReadingsInHealthkitAuthorized = "storeReadingsInHealthkitAuthorized"

        /// timestamp of last bgreading that was stored in healthkit
        case timeStampLatestHealthKitStoreBgReading = "timeStampLatestHealthKitStoreBgReading"
        
        // OpenGlück
        case openGlückEnabled = "openGlückEnabled"
        case openGlückUploadEnabled = "openGlückUploadEnabled"
        case openGlückHostname = "openGlückHostname"
        case openGlückToken = "openGlückToken"
        case timeStampLatestOpenGlückBgReading = "openGlückLastUpload"
        case openGlückUploadAgainSince = "openGlückUploadAgainSince"

        // Speak readings

        /// speak readings
        case speakReadings = "speakReadings"
        case speakReadingsScheduleEnabled = "speakReadingsScheduleEnabled"
        case speakReadingsStartMinute = "speakReadingsStartMinute"
        case speakReadingsEndMinute = "speakReadingsEndMinute"
        /// speak reading language
        case speakReadingLanguageCode = "speakReadingLanguageCode"
        /// speak delta
        case speakDelta = "speakDelta"
        /// speak the opening phrase
        case speakIntroduction = "speakIntroduction"
        /// speak trend
        case speakTrend = "speakTrend"
        /// speak interval
        case speakInterval = "speakInterval"

        // Settings that Keep track of alert and info messages shown to the user ======

        /// message shown when user starts a sensor, which tells that timing should be exact, was it already shown or not
        case startSensorTimeInfoGiven = "startSensorTimeInfoGiven"
        /// license info accepted by user yes or no
        case licenseInfoAccepted = "licenseInfoAccepted"
        /// used to allow the user to dismiss the lock screen warning forever
        case lockScreenDontShowAgain = "lockScreenDontShowAgain"

        // M5Stack

        /// M5Stack blepassword, needed for authenticating App to M5Stack
        case m5StackBlePassword = "M5StackBlePassword"
        /// M5Stack text color
        case m5StackTextColor = "m5StackTextColor"
        /// M5Stack background color
        case m5StackBackGroundColor = "m5StackBackGroundColor"
        // Apple Watch

        /// how often to request a complication update while the Watch app is in the background
        case forceComplicationUpdateInMinutes = "forceComplicationUpdateInMinutes"

        // Calendar Share

        /// create Calendar Share event yes or no
        case createCalendarEvent = "createCalendarEvent"

        /// selected calender id (name of the calendar) in which the Calendar Share event should be created
        case calenderId = "calenderId"

        /// should trend be displayed yes or no
        case displayTrendInCalendarEvent = "displayTrend"
        /// should delta be displayed yes or no
        case displayDeltaInCalendarEvent = "displayDelta"
        /// should units be displayed yes or no
        case displayUnitInCalendarEvent = "displayUnits"

        /// calendar interval
        case calendarInterval = "calendarInterval"

        /// Calendar Share history window in minutes
        case calendarShareHistoryInMinutes = "calendarShareHistoryInMinutes"

        /// should a visual coloured indicator be shown in the calendar title yes or no
        case displayVisualIndicatorInCalendarEvent = "displayVisualIndicator"

        // Calendar Share

        /// alias sent to Calendar Follow devices
        case calendarShareAlias = "calendarShareAlias"

        /// last Calendar Share write status
        case calendarShareStatus = "calendarShareStatus"

        /// last Calendar Share write timestamp
        case calendarShareLastUpload = "calendarShareLastUpload"

        /// selected shared calendar name used by Calendar Follow
        case calendarFollowCalendarId = "calendarFollowCalendarId"

        /// last Calendar Follow read status
        case calendarFollowStatus = "calendarFollowStatus"

        /// last Calendar Follow read timestamp
        case calendarFollowLastRead = "calendarFollowLastRead"

        // Contact image

        /// enable contact image yes or no
        case enableContactImage = "enableContactImage"
        /// should trend be displayed yes or no
        case displayTrendInContactImage = "displayTrendInContactImage"
        /// should a black/white contact image be used? Useful to display nicely in watchfaces with a colour tint (i.e. not multicolor)
        case useHighContrastContactImage = "useHighContrastContactImage"


        // Other Settings (not user configurable)

        /// - in case missed reading alert settings are changed by user, this value will be set to true
        /// - alertmanager will observe that value and when changed, verify if missed reading alert needs to be changed
        case missedReadingAlertChanged = "missedReadingAlertChanged"
        /// - in case Not Looping alert settings are changed by user, this value will be set to true
        /// - alertmanager will observe that value and recheck or clear the Not Looping alert
        case notLoopingAlertChanged = "notLoopingAlertChanged"
        /// when was the app launched, used in trace info that is sent via email. Just to be able to see afterwards if the app ever crashed. Because sometimes users say it crashed, but maybe it just stopped receiving readings and restarted by opening the app, but didn't really crash
        case timeStampAppLaunch = "timeStampAppLaunch"

        // Nightscout
        /// timestamp lastest reading uploaded to Nightscout
        case timeStampLatestNSUploadedBgReadingToNightscout = "timeStampLatestUploadedBgReading"
        /// timestamp lastest treatment sync request to Nightscout
        case timeStampLatestNightscoutSyncRequest = "timeStampLatestNightscoutSyncRequest"
        /// end of the most recent successful incremental Nightscout follower gap-fill audit
        case nightscoutFollowerGapFillLastAuditEndDate = "nightscoutFollowerGapFillLastAuditEndDate"
        /// normalized Nightscout site associated with the follower gap-fill audit timestamp
        case nightscoutFollowerGapFillSite = "nightscoutFollowerGapFillSite"
        /// versioned per-resource coverage for automatic Nightscout follower history recovery
        case nightscoutFollowerGapFillCoverage = "nightscoutFollowerGapFillCoverageV2"
        /// timestamp latest calibration uploaded to Nightscout
        case timeStampLatestNSUploadedCalibrationToNightscout = "timeStampLatestUploadedCalibration"

        // Transmitter
        /// Transmitter Battery Level
        case transmitterBatteryInfo = "transmitterbatteryinfo"
        /// timestamp last battery reading (will only be used for dexcom G5 where we need to explicitly ask for the battery)
        case timeStampOfLastBatteryReading = "timeStampOfLastBatteryReading"

        // Dexcom Share
        /// timestamp of latest reading uploaded to Dexcom Share
        case timeStampLatestDexcomShareUploadedBgReading = "timeStampLatestDexcomShareUploadedBgReading"

        // OS-AID sharing (Loop, iAPS, Trio etc)
        /// dictionary representation of readings that were shared with Loop (or another OS-AID system using the same method). This is not the json representation, it's an array of dictionary
        case readingsStoredInSharedUserDefaultsAsDictionary = "readingsStoredInSharedUserDefaultsAsDictionary"

        // Trace
        /// should debug level logs be added in trace file or not, and also in NSLog
        case addDebugLevelLogsInTraceFileAndNSLog = "addDebugLevelLogsInTraceFileAndNSLog"

        // NFC scan handlers
        /// used to indicate that a Libre 2 NFC pairing scan has failed
        case nfcScanFailed = "nfcScanFailed"

        /// used to indicate that a Libre 2 NFC pairing scan has been successful
        case nfcScanSuccessful = "nfcScanSuccessful"

        /// used to stop the active sensor if an integrated transmitter/sensor is disconnected (e.g. Libre 2)
        case stopActiveSensor = "stopActiveSensor"


        // non fixed slope values for oop web Libre
        /// web oop parameters, only for bubble, miaomiao and Libre 2
        case libre1DerivedAlgorithmParameters = "algorithmParameters"

        // development settings

        /// show Developer Settings
        case showDeveloperSettings = "showDeveloperSettings"
        /// show the active sensor lifetime as time remaining instead of time elapsed
        case preferSensorCountdown = "preferSensorCountdown"
        /// G6 factor1 - for testing G6 scaling
        case G6v2ScalingFactor1 = "G6v2ScalingFactor1"
        /// G6 factor2 - for testing G6 scaling
        case G6v2ScalingFactor2 = "G6v2ScalingFactor2"
        /// NSLog enabled or not
        case NSLogEnabled = "NSLogEnabled"
        /// OSLogEnabled enabled or not
        case OSLogEnabled = "OSLogEnabled"
        /// for Libre 2 : suppress sending unlockPayLoad, this will allow to run xDrip4iOS/Libre 2 in parallel with other app(s)
        case suppressUnLockPayLoad = "suppressUnLockPayLoad"
        /// should the BG values be written to a shared app group?
        case loopShareType = "loopShareType"
        /// should smoothed/final values be shared with OS-AID apps instead of adjusted/calculated values?
        case loopShareSmoothedLatestReading = "loopShareSmoothedLatestReading"
        case loopShareLiveReadings = "loopShareLiveReadings"
        case latestReadingSmoothingStrength = "latestReadingSmoothingStrength"
        case bgAdjustmentEditingPreferences = "bgAdjustmentEditingPreferences"
        case enableLatestReadingSmoothing = "enableLatestReadingSmoothing"
        /// should Medtrum Nano values be shared with OS-AID apps despite accuracy concerns?
        case loopShareMedtrumNano = "loopShareMedtrumNano"
        /// did user authorize the storage of "frequent" writes to Nightscout or not (i.e. every 60 seconds instead of every 5 minutes)
        case storeFrequentReadingsInNightscout = "storeFrequentReadingsInNightscout"
        /// did user authorize the storage of "frequent" readings in healthkit or not (i.e. every 60 seconds instead of every 5 minutes)
        case storeFrequentReadingsInHealthKit = "storeFrequentReadingsInHealthKit"
        /// should a pre-v28 G7 connection use the Dexcom app's authenticated connection?
        case dexcomG7UseOtherApp = "dexcomG7UseOtherApp"
        /// four-digit applicator code required for G7 primary authentication
        case dexcomG7PairingCode = "dexcomG7PairingCode"
        /// G7 primary authentication role, stored per transmitter
        case dexcomG7BluetoothSlot = "dexcomG7BluetoothSlot"
        /// used for Libre data parsing - only for Libre 1 or Libre 2 read via transmitter, ie full NFC block
        case previousRawLibreValues = "previousRawLibreValues"
        /// used for storing data read with Libre 2 direct
        case previousRawGlucoseValues = "previousRawGlucoseValues"
        /// used for storing data read with Libre 2 direct
        case previousRawTemperatureValues = "previousRawTemperatureValues"
        /// used for storing data read with Libre 2 direct
        case previousTemperatureAdjustmentValues = "previousTemperatureAdjustmentValues"
        /// to merge from 3.x to 4.x, can be deleted once 3.x is not used anymore
        case cgmTransmitterDeviceAddress = "cgmTransmitterDeviceAddress"

        /// will be set to true when UIApplication.willEnterForegroundNotification is triggered. And to false when app goes back to background
        ///
        /// Can be used if status needs to be known, app in for or background. UIApplication.shared.applicationState seems to come a bit too late to active, when the app is coming to the foreground, in cases where it's needed, this UserDefaults key can be used
        case appInForeGround = "appInForeGround"

        // Libre
        /// Libre unlock code
        case libreActiveSensorUnlockCode = "activeSensorUnlockCode"
        /// Libre Unlock count
        case libreActiveSensorUnlockCount = "activeSensorUnlockCount"
        /// - Libre sensor id - used in Libre 2 setup
        /// - stored as data as read from transmitter
        case libreSensorUID = "libreSensorUID"
        /// - Libre patch info - used in Libre 2 setup - should be read first eg via bubble or mm and then used in Libre 2 communication
        /// - stored as data as read from transmitter
        case librePatchInfo = "librePatchInfo"

        // heartbeat
        /// the last heartbeat connection timestamp
        case timeStampOfLastHeartBeat = "timeStampOfLastHeartBeat"
        /// how many seconds since the last heartbeat before we raise a disconnection warning
        case secondsUntilHeartBeatDisconnectWarning = "secondsUntilHeartBeatDisconnectWarning"

        // snooze
        /// used by the observer in RVC to update the UI for the snooze status
        case updateSnoozeStatus = "updateSnoozeStatus"
        /// one-time migration marker for the reduced alert snooze-duration options
        case didMigrateAlertSnoozePeriodsToReducedOptions = "didMigrateAlertSnoozePeriodsToReducedOptions"

        /// should the app allow a high contrast mode for the .systemSmall widget when shown in StandBy mode at night?
        case allowStandByHighContrast = "allowStandByHighContrast"

        /// force StandBy mode to show a big number version of the widget
        case forceStandByBigNumbers = "forceStandByBigNumbers"

        /// should the landscape chart view show statistics info or just a large chart
        case showStatisticsOnLandscapeChart = "showStatisticsOnLandscapeChart"
    }

    #if os(iOS)


    // MARK: - =====  User Configurable Settings ======

    // MARK: Help

    /// should the app automatically show the translated version of the online help if English (en) is not the selected app locale?
    @objc dynamic var translateOnlineHelp: Bool {
        // default value for bool in userdefaults is false, as default we want the app to translate automatically
        get {
            return !bool(forKey: Key.translateOnlineHelp.rawValue)
        }
        set {
            set(!newValue, forKey: Key.translateOnlineHelp.rawValue)
        }
    }

    // MARK: Data Source

    /// true if device is master, false if follower
    @objc dynamic var isMaster: Bool {
        // default value for bool in userdefaults is false, false is for master, true is for follower
        get {
            return !bool(forKey: Key.isMaster.rawValue)
        }
        set {
            set(!newValue, forKey: Key.isMaster.rawValue)
        }
    }

    /// should the master CGM data be uploaded to Nightscout?
    @objc dynamic var masterUploadDataToNightscout: Bool {
        // default value for bool in userdefaults is false
        get {
            return !bool(forKey: Key.masterUploadDataToNightscout.rawValue)
        }
        set {
            set(!newValue, forKey: Key.masterUploadDataToNightscout.rawValue)
        }
    }

    /// holds the enum integer of the data source selected when in follower mode
    /// it will default to 0 which is Nightscout
    var followerDataSourceType: FollowerDataSourceType {
        get {
            let followerDataSourceTypeAsInt = integer(forKey: Key.followerDataSourceType.rawValue)
            return FollowerDataSourceType(rawValue: followerDataSourceTypeAsInt) ?? .nightscout
        }
        set {
            set(newValue.rawValue, forKey: Key.followerDataSourceType.rawValue)
        }
    }

    /// Stores the user's therapy-source preference independently of the glucose source.
    /// Automatic is deliberately the default so existing installations adopt the safe routing
    /// rules without a destructive migration or a forced Settings choice.
    var therapyDataSourceType: TherapyDataSourceType {
        get {
            let rawValue = integer(forKey: Key.therapyDataSourceType.rawValue)
            return TherapyDataSourceType(rawValue: rawValue) ?? .automatic
        }
        set {
            set(newValue.rawValue, forKey: Key.therapyDataSourceType.rawValue)
        }
    }

    /// Captures the current settings as one immutable policy for managers and presentation code.
    var dataFlowPolicy: DataFlowPolicy {
        DataFlowPolicy(
            isMaster: isMaster,
            followerDataSource: followerDataSourceType,
            therapyDataSourceSelection: therapyDataSourceType,
            nightscoutEnabled: nightscoutEnabled,
            masterUploadsGlucoseToNightscout: masterUploadDataToNightscout,
            followerUploadsGlucoseToNightscout: followerUploadDataToNightscout,
            nightscoutFollowType: nightscoutFollowType
        )
    }

    /// CareLink account details follow the same UserDefaults storage pattern as other followers.
    @objc dynamic var careLinkUsername: String? {
        get { string(forKey: Key.careLinkUsername.rawValue) }
        set { set(newValue, forKey: Key.careLinkUsername.rawValue) }
    }

    @objc dynamic var careLinkPassword: String? {
        get { string(forKey: Key.careLinkPassword.rawValue) }
        set { set(newValue, forKey: Key.careLinkPassword.rawValue) }
    }

    /// CareLink region and patient selection are non-secret account preferences.
    @objc dynamic var careLinkRegion: String? {
        get { string(forKey: Key.careLinkRegion.rawValue) }
        set { set(newValue, forKey: Key.careLinkRegion.rawValue) }
    }

    @objc dynamic var careLinkSelectedPatientID: String? {
        get { string(forKey: Key.careLinkSelectedPatientID.rawValue) }
        set { set(newValue, forKey: Key.careLinkSelectedPatientID.rawValue) }
    }

    /// Missing clock information must not discard a previously proven offset, including zero.
    func careLinkDeviceOffset(region: CareLinkRegion, account: String?, patientID: String) -> TimeInterval? {
        guard let account, !account.isEmpty else { return nil }
        let offsets = dictionary(forKey: Key.careLinkDeviceOffsets.rawValue) as? [String: [String: [String: Double]]]
        guard let offset = offsets?[region.rawValue]?[account]?[patientID],
              offset.isFinite, abs(offset) <= 14 * 60 * 60 else { return nil }
        return offset
    }

    /// Writes only changed, valid offsets supplied by CareLink for an identified account.
    func storeCareLinkDeviceOffset(_ offset: TimeInterval?, region: CareLinkRegion, account: String?, patientID: String) {
        guard let account, !account.isEmpty, let offset,
              offset.isFinite, abs(offset) <= 14 * 60 * 60,
              careLinkDeviceOffset(region: region, account: account, patientID: patientID) != offset else { return }
        var offsets = dictionary(forKey: Key.careLinkDeviceOffsets.rawValue) as? [String: [String: [String: Double]]] ?? [:]
        offsets[region.rawValue, default: [:]][account, default: [:]][patientID] = offset
        set(offsets, forKey: Key.careLinkDeviceOffsets.rawValue)
    }

    /// CarePartner mobile app version shared by personal and Care Partner account requests.
    @objc dynamic var careLinkVersion: String? {
        get {
            if string(forKey: Key.careLinkVersion.rawValue) == nil {
                set(ConstantsCareLink.carePartnerAppVersionDefault, forKey: Key.careLinkVersion.rawValue)
            }
            return string(forKey: Key.careLinkVersion.rawValue)
        }
        set { set(newValue, forKey: Key.careLinkVersion.rawValue) }
    }

    /// holds the enum integer of the type of follower keep-alive to be used
    /// it would default to 0 (disabled) so to avoid this, we'll manually set it to normal the first time get is called
    var followerBackgroundKeepAliveType: FollowerBackgroundKeepAliveType {
        get {

            // check if the followerBackgroundKeepAliveType key has already been previously set. If not, then configure it as needed for first use
            guard let _ = UserDefaults.standard.object(forKey: "followerBackgroundKeepAliveType") else {

                // this is the first time the keep-alive key has been called, so set it to 1 (normal). Needed because otherwise it would initialize to 0 (disabled).
                set(FollowerBackgroundKeepAliveType.normal.rawValue, forKey: Key.followerBackgroundKeepAliveType.rawValue)

                let followerBackgroundKeepAliveTypeAsInt = integer(forKey: Key.followerBackgroundKeepAliveType.rawValue)
                return FollowerBackgroundKeepAliveType(rawValue: followerBackgroundKeepAliveTypeAsInt) ?? .normal
            }

            let followerBackgroundKeepAliveTypeAsInt = integer(forKey: Key.followerBackgroundKeepAliveType.rawValue)
            return FollowerBackgroundKeepAliveType(rawValue: followerBackgroundKeepAliveTypeAsInt) ?? .normal
        }
        set {
            set(newValue.rawValue, forKey: Key.followerBackgroundKeepAliveType.rawValue)
        }
    }

    /// patient name/alias (optional) - useful for users who follow various people
    var followerPatientName: String? {
        get {
            return string(forKey: Key.followerPatientName.rawValue)
        }
        set {
            set(newValue, forKey: Key.followerPatientName.rawValue)
        }
    }

    /// should the follower CGM data be uploaded to Nightscout?
    @objc dynamic var followerUploadDataToNightscout: Bool {
        get {
            return bool(forKey: Key.followerUploadDataToNightscout.rawValue)
        }
        set {
            set(newValue, forKey: Key.followerUploadDataToNightscout.rawValue)
        }
    }

    /// timestamp of last successful connection to follower service
    var timeStampOfLastFollowerConnection:Date? {
        get {
            return object(forKey: Key.timeStampOfLastFollowerConnection.rawValue) as? Date
        }
        set {
            set(newValue, forKey: Key.timeStampOfLastFollowerConnection.rawValue)
        }
    }

    // MARK: - LibreLinkUp Follower Settings

    /// LibreLinkUp account username
    @objc dynamic var libreLinkUpEmail: String? {
        get {
            return string(forKey: Key.libreLinkUpEmail.rawValue)
        }
        set {
            set(newValue, forKey: Key.libreLinkUpEmail.rawValue)
        }
    }

    /// LibreLinkUp account password
    @objc dynamic var libreLinkUpPassword: String? {
        get {
            return string(forKey: Key.libreLinkUpPassword.rawValue)
        }
        set {
            set(newValue, forKey: Key.libreLinkUpPassword.rawValue)
        }
    }

    /// LibreLinkUp account region. Stored here so that we can show it in the UI.
    var libreLinkUpRegion: LibreLinkUpRegion? {
        get {
            let libreLinkUpRegionAsInt = integer(forKey: Key.libreLinkUpRegion.rawValue)
            return LibreLinkUpRegion(rawValue: libreLinkUpRegionAsInt)
        }
        set {
            set(newValue?.rawValue, forKey: Key.libreLinkUpRegion.rawValue)
        }
    }

    /// LibreLinkUp country abbreviation (sent in server response)
    @objc dynamic var libreLinkUpCountry: String? {
        get {
            return string(forKey: Key.libreLinkUpCountry.rawValue)
        }
        set {
            set(newValue, forKey: Key.libreLinkUpCountry.rawValue)
        }
    }

    /// keep track of if the terms of use must be re-accepted true or false, default false
    @objc dynamic var libreLinkUpReAcceptNeeded: Bool {
        get {
            return bool(forKey: Key.libreLinkUpReAcceptNeeded.rawValue)
        }
        set {
            set(newValue, forKey: Key.libreLinkUpReAcceptNeeded.rawValue)
        }
    }

    /// has the user marked their Libre sensor as the Plus version with a 15 day lifetime?
    @objc dynamic var libreLinkUpIs15DaySensor: Bool {
        get {
            return bool(forKey: Key.libreLinkUpIs15DaySensor.rawValue)
        }
        set {
            set(newValue, forKey: Key.libreLinkUpIs15DaySensor.rawValue)
        }
    }

    /// Used to prevent further login attempts once a failed authentication due to bad credentials has already taken place
    /// This should be reset to false once the user has updated their account information
    @objc dynamic var libreLinkUpPreventLogin: Bool {
        get {
            return bool(forKey: Key.libreLinkUpPreventLogin.rawValue)
        }
        set {
            set(newValue, forKey: Key.libreLinkUpPreventLogin.rawValue)
        }
    }

    @objc dynamic var libreLinkUpManuallyLoggedOut: Bool {
        get { bool(forKey: Key.libreLinkUpManuallyLoggedOut.rawValue) }
        set { set(newValue, forKey: Key.libreLinkUpManuallyLoggedOut.rawValue) }
    }

    // MARK: - Medtrum EasyView Follower Settings

    /// Medtrum EasyView account username/email
    @objc dynamic var medtrumEasyViewEmail: String? {
        get {
            return string(forKey: Key.medtrumEasyViewEmail.rawValue)
        }
        set {
            set(newValue, forKey: Key.medtrumEasyViewEmail.rawValue)
        }
    }

    /// Medtrum EasyView account password
    @objc dynamic var medtrumEasyViewPassword: String? {
        get {
            return string(forKey: Key.medtrumEasyViewPassword.rawValue)
        }
        set {
            set(newValue, forKey: Key.medtrumEasyViewPassword.rawValue)
        }
    }

    /// Used to prevent further login attempts once a failed authentication due to bad credentials has already taken place
    /// This should be reset to false once the user has updated their account information
    @objc dynamic var medtrumEasyViewPreventLogin: Bool {
        get {
            return bool(forKey: Key.medtrumEasyViewPreventLogin.rawValue)
        }
        set {
            set(newValue, forKey: Key.medtrumEasyViewPreventLogin.rawValue)
        }
    }

    @objc dynamic var medtrumEasyViewManuallyLoggedOut: Bool {
        get { bool(forKey: Key.medtrumEasyViewManuallyLoggedOut.rawValue) }
        set { set(newValue, forKey: Key.medtrumEasyViewManuallyLoggedOut.rawValue) }
    }

    /// Medtrum EasyView user type ("P" for patient, "M" for caregiver/monitor)
    @objc dynamic var medtrumEasyViewUserType: String? {
        get {
            return string(forKey: Key.medtrumEasyViewUserType.rawValue)
        }
        set {
            set(newValue, forKey: Key.medtrumEasyViewUserType.rawValue)
        }
    }

    /// Cached patient connections for caregiver accounts (stored as JSON Data)
    var medtrumEasyViewCachedConnections: Data? {
        get {
            return data(forKey: Key.medtrumEasyViewCachedConnections.rawValue)
        }
        set {
            set(newValue, forKey: Key.medtrumEasyViewCachedConnections.rawValue)
        }
    }

    /// Selected patient UID for caregiver mode (nil means "My Account")
    @objc dynamic var medtrumEasyViewSelectedPatientUid: Int {
        get {
            return integer(forKey: Key.medtrumEasyViewSelectedPatientUid.rawValue)
        }
        set {
            set(newValue, forKey: Key.medtrumEasyViewSelectedPatientUid.rawValue)
        }
    }

    /// Flag indicating if connections fetch failed (to show error in settings)
    var medtrumEasyViewConnectionsFetchFailed: Bool {
        get {
            return bool(forKey: Key.medtrumEasyViewConnectionsFetchFailed.rawValue)
        }
        set {
            set(newValue, forKey: Key.medtrumEasyViewConnectionsFetchFailed.rawValue)
        }
    }


    // MARK: General

    /// true if unit is mgdl, false if mmol is used
    @objc dynamic var bloodGlucoseUnitIsMgDl: Bool {
        //default value for bool in userdefaults is false, false is for mgdl, true is for mmol
        get {
            return !bool(forKey: Key.bloodGlucoseUnitIsMgDl.rawValue)
        }
        set {
            set(!newValue, forKey: Key.bloodGlucoseUnitIsMgDl.rawValue)

            // setting to be stored also in shared userdefaults because it's used by the today widget
            UserDefaults.storeInSharedUserDefaults(value: !newValue, forKey: Key.bloodGlucoseUnitIsMgDl.rawValue)

        }
    }

    /// should notification be shown with reading yes or no
    @objc dynamic var showReadingInNotification: Bool {
        // default value for bool in userdefaults is false, as default we want readings to be shown
        get {
            return !bool(forKey: Key.showReadingInNotification.rawValue)
        }
        set {
            set(!newValue, forKey: Key.showReadingInNotification.rawValue)
        }
    }

    /// speak readings interval in minutes
    @objc dynamic var notificationInterval: Int {
        get {
            return integer(forKey: Key.notificationInterval.rawValue)
        }
        set {
            set(newValue, forKey: Key.notificationInterval.rawValue)
        }
    }

    /// should reading be shown in app badge yes or no
    @objc dynamic var showReadingInAppBadge: Bool {
        // default value for bool in userdefaults is false, as default we want readings not to be shown in app badge
        get {
            return bool(forKey: Key.showReadingInAppBadge.rawValue)
        }
        set {
            set(newValue, forKey: Key.showReadingInAppBadge.rawValue)
        }
    }

    /// should reading be multiplied by 10 or not
    @objc dynamic var multipleAppBadgeValueWith10: Bool {
        // default value for bool in userdefaults is false, as default we want readings not to be multiplied by 10
        get {
            return !bool(forKey: Key.multipleAppBadgeValueWith10.rawValue)
        }
        set {
            set(!newValue, forKey: Key.multipleAppBadgeValueWith10.rawValue)
        }
    }

    /// should live activities be enabled? The selected style is retained when switched off.
    @objc dynamic var liveActivitiesEnabled: Bool {
        get {
            migrateLiveActivitySettingsIfNeeded()
            return bool(forKey: Key.liveActivitiesEnabled.rawValue)
        }
        set {
            migrateLiveActivitySettingsIfNeeded()
            set(newValue, forKey: Key.liveActivitiesEnabled.rawValue)
        }
    }

    /// holds the selected live activity style independently of whether it is enabled
    var liveActivityType: LiveActivityType {
        get {
            migrateLiveActivitySettingsIfNeeded()
            let storedType = LiveActivityType(rawValue: integer(forKey: Key.liveActivityType.rawValue)) ?? .normal
            return storedType == .disabled ? .normal : storedType
        }
        set {
            migrateLiveActivitySettingsIfNeeded()
            set(newValue.rawValue, forKey: Key.liveActivityType.rawValue)
        }
    }

    /// split the previous combined setting only once, preserving an explicitly stored false
    private func migrateLiveActivitySettingsIfNeeded() {
        guard object(forKey: Key.liveActivitiesEnabled.rawValue) == nil else { return }
        let previousType = LiveActivityType(rawValue: integer(forKey: Key.liveActivityType.rawValue)) ?? .disabled

        // store enablement before replacing Disabled with the initial Normal style
        set(previousType != .disabled, forKey: Key.liveActivitiesEnabled.rawValue)
        if previousType == .disabled {
            set(LiveActivityType.normal.rawValue, forKey: Key.liveActivityType.rawValue)
        }
    }

    /// Holds the layout used by the small supplemental Live Activity family.
    var carPlayLiveActivityType: CarPlayLiveActivityType {
        get {
            CarPlayLiveActivityType(rawValue: integer(forKey: Key.carPlayLiveActivityType.rawValue)) ?? .chart
        }
        set {
            set(newValue.rawValue, forKey: Key.carPlayLiveActivityType.rawValue)
        }
    }

    /// Shared visibility preference for Lock Screen, CarPlay and Smart Stack therapy metrics.
    @objc dynamic var liveActivityShowIOBCOB: Bool {
        get { object(forKey: Key.liveActivityShowIOBCOB.rawValue) as? Bool ?? true }
        set { set(newValue, forKey: Key.liveActivityShowIOBCOB.rawValue) }
    }

    /// should adjustment be enabled?
    @objc dynamic var enableAdjustment: Bool {
        get {
            return bool(forKey: Key.enableAdjustment.rawValue)
        }
        set {
            set(newValue, forKey: Key.enableAdjustment.rawValue)
        }
    }

    /// Fall back to the combined setting for existing offset adjustments.
    @objc dynamic var enableGlucoseAdjustment: Bool {
        get { object(forKey: Key.enableGlucoseAdjustment.rawValue) as? Bool ?? enableAdjustment }
        set { set(newValue, forKey: Key.enableGlucoseAdjustment.rawValue) }
    }

    /// Curve adjustment is opt-in and defaults to disabled.
    @objc dynamic var enableCurveAdjustment: Bool {
        get { bool(forKey: Key.enableCurveAdjustment.rawValue) }
        set { set(newValue, forKey: Key.enableCurveAdjustment.rawValue) }
    }

    /// should smoothing be enabled?
    @objc dynamic var enableSmoothing: Bool {
        get {
            return bool(forKey: Key.enableSmoothing.rawValue)
        }
        set {
            set(newValue, forKey: Key.enableSmoothing.rawValue)
        }
    }

    /// smoothing period in minutes
    @objc dynamic var bgSmoothingPeriodInMinutes: Int {
        get {
            let smoothingPeriodInMinutes = integer(forKey: Key.bgSmoothingPeriodInMinutes.rawValue)
            return smoothingPeriodInMinutes > 0 ? smoothingPeriodInMinutes : ConstantsBgSmoothing.defaultSmoothingPeriodInMinutes
        }
        set {
            set(newValue, forKey: Key.bgSmoothingPeriodInMinutes.rawValue)
        }
    }

    /// smoothing strength
    @objc dynamic var bgSmoothingStrength: Int {
        get {
            if object(forKey: Key.bgSmoothingStrength.rawValue) == nil {
                return ConstantsBgSmoothing.defaultSmoothingStrength
            }

            return integer(forKey: Key.bgSmoothingStrength.rawValue)
        }
        set {
            set(newValue, forKey: Key.bgSmoothingStrength.rawValue)
        }
    }

    /// smoothing algorithm
    var bgSmoothingAlgorithm: BgSmoothingAlgorithm {
        get {
            guard let smoothingAlgorithmRawValue = string(forKey: Key.bgSmoothingAlgorithm.rawValue) else {
                return ConstantsBgSmoothing.defaultSmoothingAlgorithm
            }

            return BgSmoothingAlgorithm(rawValue: smoothingAlgorithmRawValue) ?? ConstantsBgSmoothing.defaultSmoothingAlgorithm
        }
        set {
            set(newValue.rawValue, forKey: Key.bgSmoothingAlgorithm.rawValue)
        }
    }

    /// The Hampel variant now uses the existing Savitzky-Golay selection.
    func migrateLegacySmoothingAlgorithm() {
        guard string(forKey: Key.bgSmoothingAlgorithm.rawValue) == "hampelSavitzkyGolay" else { return }
        bgSmoothingAlgorithm = .savitzkyGolay
    }

    /// should faster CGM streams be reduced to visible 5 minute readings?
    @objc dynamic var useFiveMinuteReadings: Bool {
        get {
            if object(forKey: Key.useFiveMinuteReadings.rawValue) == nil {
                return ConstantsBgSmoothing.defaultUseFiveMinuteReadings
            }

            return bool(forKey: Key.useFiveMinuteReadings.rawValue)
        }
        set {
            set(newValue, forKey: Key.useFiveMinuteReadings.rawValue)
        }
    }

    /// timestamp from which the current 5 minute readings setting should be applied
    @objc dynamic var fiveMinuteReadingsStartTimeStamp: Date? {
        get {
            return object(forKey: Key.fiveMinuteReadingsStartTimeStamp.rawValue) as? Date
        }
        set {
            set(newValue, forKey: Key.fiveMinuteReadingsStartTimeStamp.rawValue)
        }
    }

    /// timestamp from which BG data exists for the current source context
    @objc dynamic var postProcessingStartTimeStamp: Date? {
        get {
            return object(forKey: Key.postProcessingStartTimeStamp.rawValue) as? Date
        }
        set {
            set(newValue, forKey: Key.postProcessingStartTimeStamp.rawValue)
        }
    }

    /// timestamp from which the current post processing settings should be applied
    @objc dynamic var postProcessingApplyFromTimeStamp: Date? {
        get {
            return object(forKey: Key.postProcessingApplyFromTimeStamp.rawValue) as? Date
        }
        set {
            set(newValue, forKey: Key.postProcessingApplyFromTimeStamp.rawValue)
        }
    }

    /// current source context identifier used by BG post processing
    @objc dynamic var postProcessingSourceContextIdentifier: String? {
        get {
            return string(forKey: Key.postProcessingSourceContextIdentifier.rawValue)
        }
        set {
            set(newValue, forKey: Key.postProcessingSourceContextIdentifier.rawValue)
        }
    }

    /// hours to show in the BG post processing preview chart
    @objc dynamic var postProcessingPreviewChartHoursToShow: Int {
        get {
            let hoursToShow = integer(forKey: Key.postProcessingPreviewChartHoursToShow.rawValue)
            return hoursToShow > 0 ? hoursToShow : ConstantsBgAdjustment.defaultPreviewChartHoursToShow
        }
        set {
            set(newValue, forKey: Key.postProcessingPreviewChartHoursToShow.rawValue)
        }
    }

    // MARK: Home Screen Settings

    /// the amount of hours to show in the mini-chart. Usually 24 hours but can be set to 48 hours by the user
    @objc dynamic var miniChartHoursToShow: Double {
        get {
            let returnValue = double(forKey: Key.miniChartHoursToShow.rawValue)
            // if 0 set to defaultvalue
            if returnValue == 0 {
                set(ConstantsGlucoseChart.miniChartHoursToShow1, forKey: Key.miniChartHoursToShow.rawValue)
            }

            return returnValue
        }
        set {

            set(newValue, forKey: Key.miniChartHoursToShow.rawValue)
        }
    }

    /// should the mini-chart be shown on the home screen?
    @objc dynamic var showMiniChart: Bool {

        get {

            // check if the showMiniChart key has already been previously set. If so, then just return it
            if let _ = UserDefaults.standard.object(forKey: "showMiniChart") {

                return !bool(forKey: Key.showMiniChart.rawValue)

            } else {

                // this means that this is the first time setting the showMiniChart key. To to avoid crowding the screen we want to only show the mini-chart by default if the user has display zoom disabled
                if UIScreen.main.scale < UIScreen.main.nativeScale {

                    set(true, forKey: Key.showMiniChart.rawValue)

                } else {

                    // if not, then hide it by default

                    set(false, forKey: Key.showMiniChart.rawValue)

                }

                return !bool(forKey: Key.showMiniChart.rawValue)

            }
        }
        set {

            set(!newValue, forKey: Key.showMiniChart.rawValue)
        }
    }

    /// the urgenthighmarkvalue in unit selected by user ie, mgdl or mmol
    @objc dynamic var urgentHighMarkValueInUserChosenUnit:Double {
        get {
            //read currentvalue in mgdl
            var returnValue = double(forKey: Key.urgentHighMarkValue.rawValue)
            // if 0 set to defaultvalue
            if returnValue == 0.0 {
                returnValue = ConstantsBGGraphBuilder.defaultUrgentHighMarkInMgdl
            }
            if !bloodGlucoseUnitIsMgDl {
                returnValue = returnValue.mgDlToMmol()
            }
            return returnValue
        }
        set {
            // store in mgdl
            set(bloodGlucoseUnitIsMgDl ? newValue:newValue.mmolToMgdl(), forKey: Key.urgentHighMarkValue.rawValue)

            // setting to be stored also in shared userdefaults because it's used by the today widget
            UserDefaults.storeInSharedUserDefaults(value: bloodGlucoseUnitIsMgDl ? newValue:newValue.mmolToMgdl(), forKey: Key.urgentHighMarkValue.rawValue)

        }
    }

    /// the highmarkvalue in unit selected by user ie, mgdl or mmol
    @objc dynamic var highMarkValueInUserChosenUnit:Double {
        get {
            //read currentvalue in mgdl
            var returnValue = double(forKey: Key.highMarkValue.rawValue)
            // if 0 set to defaultvalue
            if returnValue == 0.0 {
                returnValue = ConstantsBGGraphBuilder.defaultHighMarkInMgdl
            }
            if !bloodGlucoseUnitIsMgDl {
                returnValue = returnValue.mgDlToMmol()
            }
            return returnValue
        }
        set {
            // store in mgdl
            set(bloodGlucoseUnitIsMgDl ? newValue:newValue.mmolToMgdl(), forKey: Key.highMarkValue.rawValue)

            // setting to be stored also in shared userdefaults because it's used by the today widget
            UserDefaults.storeInSharedUserDefaults(value: bloodGlucoseUnitIsMgDl ? newValue:newValue.mmolToMgdl(), forKey: Key.highMarkValue.rawValue)

        }
    }

    /// the highMarkValue in mgdl
    @objc dynamic var highMarkValue: Double {
        get {

            //read currentvalue in mgdl
            return double(forKey: Key.highMarkValue.rawValue)

        }

    }

    /// the targetvalue in unit selected by user ie, mgdl or mmol
    @objc dynamic var targetMarkValueInUserChosenUnit:Double {
        get {
            //read currentvalue in mgdl
            var returnValue = double(forKey: Key.targetMarkValue.rawValue)
            if !bloodGlucoseUnitIsMgDl {
                returnValue = returnValue.mgDlToMmol()
            }
            return returnValue
        }
        set {
            // store in mgdl
            set(bloodGlucoseUnitIsMgDl ? newValue:newValue.mmolToMgdl(), forKey: Key.targetMarkValue.rawValue)
        }
    }

    /// the lowmarkvalue in unit selected by user ie, mgdl or mmol
    @objc dynamic var lowMarkValueInUserChosenUnit:Double {
        get {
            //read currentvalue in mgdl
            var returnValue = double(forKey: Key.lowMarkValue.rawValue)
            // if 0 set to defaultvalue
            if returnValue == 0.0 {
                returnValue = ConstantsBGGraphBuilder.defaultLowMarkInMgdl
            }
            if !bloodGlucoseUnitIsMgDl {
                returnValue = returnValue.mgDlToMmol()
            }
            return returnValue
        }
        set {
            // store in mgdl
            set(bloodGlucoseUnitIsMgDl ? newValue:newValue.mmolToMgdl(), forKey: Key.lowMarkValue.rawValue)

            // setting to be stored also in shared userdefaults because it's used by the today widget
            UserDefaults.storeInSharedUserDefaults(value: bloodGlucoseUnitIsMgDl ? newValue:newValue.mmolToMgdl(), forKey: Key.lowMarkValue.rawValue)

        }
    }

    /// the lowmarkvalue in mgdl
    @objc dynamic var lowMarkValue: Double {
        get {

            //read currentvalue in mgdl
            return double(forKey: Key.lowMarkValue.rawValue)

        }

    }

    /// the urgentlowmarkvalue in unit selected by user ie, mgdl or mmol
    @objc dynamic var urgentLowMarkValueInUserChosenUnit:Double {
        get {
            //read currentvalue in mgdl
            var returnValue = double(forKey: Key.urgentLowMarkValue.rawValue)
            // if 0 set to defaultvalue
            if returnValue == 0.0 {
                returnValue = ConstantsBGGraphBuilder.defaultUrgentLowMarkInMgdl
            }
            if !bloodGlucoseUnitIsMgDl {
                returnValue = returnValue.mgDlToMmol()
            }
            return returnValue
        }
        set {
            // store in mgdl
            set(bloodGlucoseUnitIsMgDl ? newValue:newValue.mmolToMgdl(), forKey: Key.urgentLowMarkValue.rawValue)

            // setting to be stored also in shared userdefaults because it's used by the today widget
            UserDefaults.storeInSharedUserDefaults(value: bloodGlucoseUnitIsMgDl ? newValue:newValue.mmolToMgdl(), forKey: Key.urgentLowMarkValue.rawValue)

        }
    }

    /// the urgentLowMarkValue in mgdl
    @objc dynamic var urgentLowMarkValue: Double {
        get {

            //read currentvalue in mgdl
            return double(forKey: Key.urgentLowMarkValue.rawValue)

        }

    }

    /// the urgenthighmarkvalue in unit selected by user ie, mgdl or mmol - rounded
    @objc dynamic var urgentHighMarkValueInUserChosenUnitRounded:String {
        get {
            return urgentHighMarkValueInUserChosenUnit.bgValueToString(mgDl: bloodGlucoseUnitIsMgDl)
        }
        set {
            var value = newValue.toDouble()
            if !bloodGlucoseUnitIsMgDl {
                value = value?.mmolToMgdl()
            }
            set(value, forKey: Key.urgentHighMarkValue.rawValue)

            // setting to be stored also in shared userdefaults because it's used by the today widget
            if let value = value {
                UserDefaults.storeInSharedUserDefaults(value: value, forKey: Key.urgentHighMarkValue.rawValue)
            }

        }
    }

    /// the urgentHighMarkValue in mgdl
    @objc dynamic var urgentHighMarkValue: Double {
        get {

            //read currentvalue in mgdl
            return double(forKey: Key.urgentHighMarkValue.rawValue)

        }

    }

    /// the highmarkvalue in unit selected by user ie, mgdl or mmol - rounded
    @objc dynamic var highMarkValueInUserChosenUnitRounded:String {
        get {
            return highMarkValueInUserChosenUnit.bgValueToString(mgDl: bloodGlucoseUnitIsMgDl)
        }
        set {
            var value = newValue.toDouble()
            if !bloodGlucoseUnitIsMgDl {
                value = value?.mmolToMgdl()
            }
            set(value, forKey: Key.highMarkValue.rawValue)

            // setting to be stored also in shared userdefaults because it's used by the today widget
            if let value = value {
                UserDefaults.storeInSharedUserDefaults(value: value, forKey: Key.highMarkValue.rawValue)
            }

        }
    }

    /// the targetmarkvalue in unit selected by user ie, mgdl or mmol - rounded
    @objc dynamic var targetMarkValueInUserChosenUnitRounded:String {
        get {
            return targetMarkValueInUserChosenUnit.bgValueToString(mgDl: bloodGlucoseUnitIsMgDl)
        }
        set {
            var value = newValue.toDouble()
            if !bloodGlucoseUnitIsMgDl {
                value = value?.mmolToMgdl()
            }
            set(value, forKey: Key.targetMarkValue.rawValue)
        }
    }

    /// the lowmarkvalue in unit selected by user ie, mgdl or mmol - rounded
    @objc dynamic var lowMarkValueInUserChosenUnitRounded:String {
        get {
            return lowMarkValueInUserChosenUnit.bgValueToString(mgDl: bloodGlucoseUnitIsMgDl)
        }
        set {
            var value = newValue.toDouble()
            if !bloodGlucoseUnitIsMgDl {
                value = value?.mmolToMgdl()
            }
            set(value, forKey: Key.lowMarkValue.rawValue)

            // setting to be stored also in shared userdefaults because it's used by the today widget
            if let value = value {
                UserDefaults.storeInSharedUserDefaults(value: value, forKey: Key.lowMarkValue.rawValue)
            }

        }
    }

    /// the urgentlowmarkvalue in unit selected by user ie, mgdl or mmol - rounded
    @objc dynamic var urgentLowMarkValueInUserChosenUnitRounded:String {
        get {
            return urgentLowMarkValueInUserChosenUnit.bgValueToString(mgDl: bloodGlucoseUnitIsMgDl)
        }
        set {
            var value = newValue.toDouble()
            if !bloodGlucoseUnitIsMgDl {
                value = value?.mmolToMgdl()
            }
            set(value, forKey: Key.urgentLowMarkValue.rawValue)

            // setting to be stored also in shared userdefaults because it's used by the today widget
            if let value = value {
                UserDefaults.storeInSharedUserDefaults(value: value, forKey: Key.urgentLowMarkValue.rawValue)
            }

        }
    }

    /// should the target line (always shown in green) be shown on the graph?
    @objc dynamic var showTarget: Bool {
        // default value for bool in userdefaults is false, by default we will hide the target line as it could confuse users
        get {
            return !bool(forKey: Key.showTarget.rawValue)
        }
        set {
            set(!newValue, forKey: Key.showTarget.rawValue)
        }
    }

    /// should the home screen be allowed to rotate to show a landscape glucose chart?
    @objc dynamic var allowScreenRotation: Bool {
        // default value for bool in userdefaults is false, as default we want the chart to be able to rotate and show the 24hr view
        get {
            return !bool(forKey: Key.allowScreenRotation.rawValue)
        }
        set {
            set(!newValue, forKey: Key.allowScreenRotation.rawValue)
        }
    }

    /// number of preceding days used by the landscape AGP comparison, or zero to hide it
    var landscapeComparisonDays: Int {
        get {
            guard object(forKey: Key.landscapeComparisonDays.rawValue) != nil else { return 7 }

            let storedValue = integer(forKey: Key.landscapeComparisonDays.rawValue)
            return [0, 3, 7, 30, 60, 90].contains(storedValue) ? storedValue : 7
        }
        set {
            let validatedValue = [0, 3, 7, 30, 60, 90].contains(newValue) ? newValue : 7
            set(validatedValue, forKey: Key.landscapeComparisonDays.rawValue)
        }
    }

    /// should the clock view be shown when the screen is locked?
    @objc dynamic var showClockWhenScreenIsLocked: Bool {
        // default value for bool in userdefaults is false, as default we want the clock to show when the screen is locked
        get {
            return !bool(forKey: Key.showClockWhenScreenIsLocked.rawValue)
        }
        set {
            set(!newValue, forKey: Key.showClockWhenScreenIsLocked.rawValue)
        }
    }

    /// holds the enum integer of the screen dimming type selected for the screen lock
    /// it will default to 0 which is disabled
    var screenLockDimmingType: ScreenLockDimmingType {
        get {
            let screenLockDimmingTypeAsInt = integer(forKey: Key.screenLockDimmingType.rawValue)
            return ScreenLockDimmingType(rawValue: screenLockDimmingTypeAsInt) ?? .disabled
        }
        set {
            set(newValue.rawValue, forKey: Key.screenLockDimmingType.rawValue)
        }
    }

    /// Default applies to new and upgraded installations until a preference is saved.
    @objc dynamic var renderBasalDownwards: Bool {
        get { object(forKey: Key.renderBasalDownwards.rawValue) == nil || bool(forKey: Key.renderBasalDownwards.rawValue) }
        set { set(newValue, forKey: Key.renderBasalDownwards.rawValue) }
    }

    /// should the app show the original glucose values on the main chart when post processing is enabled?
    @objc dynamic var showOriginalBGReadings: Bool {
        // default value for bool in userdefaults is false, as default we want the app to show the original BG readings
        get {
            return !bool(forKey: Key.showOriginalBGReadings.rawValue)
        }
        set {
            set(!newValue, forKey: Key.showOriginalBGReadings.rawValue)
        }
    }

    /// should the app show visible sensor noise UI?
    @objc dynamic var showSensorNoise: Bool {
        // default value for bool in userdefaults is false, as default we want the app to show sensor noise
        get {
            return !bool(forKey: Key.showSensorNoise.rawValue)
        }
        set {
            set(!newValue, forKey: Key.showSensorNoise.rawValue)
        }
    }

    /// how strictly should stored sensor noise values be interpreted?
    var sensorNoiseSensitivity: SensorNoiseSensitivity {
        get {
            guard object(forKey: Key.sensorNoiseSensitivity.rawValue) != nil else { return .normal }

            let sensitivityAsInt = integer(forKey: Key.sensorNoiseSensitivity.rawValue)
            return SensorNoiseSensitivity(rawValue: sensitivityAsInt) ?? .normal
        }
        set {
            set(newValue.rawValue, forKey: Key.sensorNoiseSensitivity.rawValue)
        }
    }

    /// Should actionable sensor health episodes create system notifications?
    @objc dynamic var sensorHealthNotificationsEnabled: Bool {
        get {
            guard object(forKey: Key.sensorHealthNotificationsEnabled.rawValue) != nil else { return true }
            return bool(forKey: Key.sensorHealthNotificationsEnabled.rawValue)
        }
        set {
            set(newValue, forKey: Key.sensorHealthNotificationsEnabled.rawValue)
        }
    }


    // MARK: Treatments Settings

    /// should the app show the treatments on the main chart?
    @objc dynamic var showTreatmentsOnChart: Bool {
        // default value for bool in userdefaults is false, as default we want the app to show the treatments on the chart
        get {
            return !bool(forKey: Key.showTreatmentsOnChart.rawValue)
        }
        set {
            set(!newValue, forKey: Key.showTreatmentsOnChart.rawValue)
        }
    }

    /// should the app show the treatments on the landscape chart?
    @objc dynamic var showTreatmentsOnLandscapeChart: Bool {
        // default value for bool in userdefaults is false, as default we want the app to hide the treatments
        // on the landscape chart even if they are shown on the main screen/chart
        get {
            return bool(forKey: Key.showTreatmentsOnLandscapeChart.rawValue)
        }
        set {
            set(newValue, forKey: Key.showTreatmentsOnLandscapeChart.rawValue)
        }
    }

    /// Native delivered-dose pulses are the default for sources that expose automatic basal amounts.
    var automaticBasalRenderingStyle: AutomaticBasalRenderingStyle {
        get {
            AutomaticBasalRenderingStyle(rawValue: integer(forKey: Key.automaticBasalRenderingStyle.rawValue)) ?? .deliveredDoses
        }
        set {
            set(newValue.rawValue, forKey: Key.automaticBasalRenderingStyle.rawValue)
        }
    }

    /// should the app show the micro-bolus treatments in the treatments list/table?
    @objc dynamic var showSmallBolusTreatmentsInList: Bool {
        // default value for bool in userdefaults is false, by default we want the app to *hide* the micro-bolus treatments in the treatments table
        get {
            return bool(forKey: Key.showSmallBolusTreatmentsInList.rawValue)
        }
        set {
            set(newValue, forKey: Key.showSmallBolusTreatmentsInList.rawValue)
        }
    }

    /// should the app show the normal bolus treatments in the treatments list/table?
    @objc dynamic var showBolusTreatmentsInList: Bool {
        // default value for bool in userdefaults is false, by default we want the app to *show* the normal bolus treatments in the treatments table
        get {
            return !bool(forKey: Key.showBolusTreatmentsInList.rawValue)
        }
        set {
            set(!newValue, forKey: Key.showBolusTreatmentsInList.rawValue)
        }
    }

    /// should the app show the normal bolus treatments in the treatments list/table?
    @objc dynamic var showCarbsTreatmentsInList: Bool {
        // default value for bool in userdefaults is false, by default we want the app to *show* the normal bolus treatments in the treatments table
        get {
            return !bool(forKey: Key.showCarbsTreatmentsInList.rawValue)
        }
        set {
            set(!newValue, forKey: Key.showCarbsTreatmentsInList.rawValue)
        }
    }

    /// should the app show the basal rate treatments in the treatments list/table?
    @objc dynamic var showBasalTreatmentsInList: Bool {
        // default value for bool in userdefaults is true, by default we want the app to *hide* the basal treatments in the treatments table
        get {
            return bool(forKey: Key.showBasalTreatmentsInList.rawValue)
        }
        set {
            set(newValue, forKey: Key.showBasalTreatmentsInList.rawValue)
        }
    }

    /// should the app show the BG Check treatments in the treatments list/table?
    @objc dynamic var showBgCheckTreatmentsInList: Bool {
        // default value for bool in userdefaults is false, by default we want the app to *show* the BG Check treatments in the treatments table
        get {
            return !bool(forKey: Key.showBgCheckTreatmentsInList.rawValue)
        }
        set {
            set(!newValue, forKey: Key.showBgCheckTreatmentsInList.rawValue)
        }
    }

    /// New injections start with the last explicitly saved dose, never with an automatic submission.
    var lastBasalInjectionUnits: Double {
        get { double(forKey: Key.lastBasalInjectionUnits.rawValue) }
        set { set(newValue, forKey: Key.lastBasalInjectionUnits.rawValue) }
    }

    /// Last saved insulin name, or an empty field before the first basal injection.
    var lastBasalInjectionInsulinDescription: String {
        get { string(forKey: Key.lastBasalInjectionInsulinDescription.rawValue) ?? "" }
        set { set(newValue, forKey: Key.lastBasalInjectionInsulinDescription.rawValue) }
    }

    /// Invert the stored flag so injections are visible before a filter preference has been saved.
    @objc dynamic var showBasalInjectionTreatmentsInList: Bool {
        get { !bool(forKey: Key.showBasalInjectionTreatmentsInList.rawValue) }
        set { set(!newValue, forKey: Key.showBasalInjectionTreatmentsInList.rawValue) }
    }

    /// should the app show the Note treatments in the treatments list/table?
    var showKetoneTreatmentsInList: Bool {
        get { object(forKey: Key.showKetoneTreatmentsInList.rawValue) as? Bool ?? true }
        set { set(newValue, forKey: Key.showKetoneTreatmentsInList.rawValue) }
    }

    var hideInactiveBluetoothDevices: Bool {
        get { object(forKey: Key.hideInactiveBluetoothDevices.rawValue) as? Bool ?? false }
        set { set(newValue, forKey: Key.hideInactiveBluetoothDevices.rawValue) }
    }

    @objc dynamic var showNoteTreatmentsInList: Bool {
        // default value for bool in userdefaults is false, by default we want the app to *show* the Note treatments in the treatments table
        get {
            return !bool(forKey: Key.showNoteTreatmentsInList.rawValue)
        }
        set {
            set(!newValue, forKey: Key.showNoteTreatmentsInList.rawValue)
        }
    }

    /// Small-bolus threshold in units. A stored zero means None; only an absent value uses the default.
    @objc dynamic var smallBolusTreatmentThreshold: Double {
        get {
            guard object(forKey: Key.smallBolusTreatmentThreshold.rawValue) != nil else {
                return ConstantsGlucoseChart.defaultSmallBolusTreatmentThreshold
            }
            return double(forKey: Key.smallBolusTreatmentThreshold.rawValue)
        }
        set {
            set(newValue, forKey: Key.smallBolusTreatmentThreshold.rawValue)
        }
    }

    /// Small-carb chart label threshold in grams. Zero means None; an absent value defaults to 5g.
    @objc dynamic var smallCarbTreatmentThreshold: Double {
        get {
            guard object(forKey: Key.smallCarbTreatmentThreshold.rawValue) != nil else {
                return ConstantsGlucoseChart.defaultSmallCarbTreatmentThreshold
            }
            return double(forKey: Key.smallCarbTreatmentThreshold.rawValue)
        }
        set {
            set(newValue, forKey: Key.smallCarbTreatmentThreshold.rawValue)
        }
    }

    /// Standard is the default. Small Doses changes chart marker sizing without changing labels or treatments.
    @objc dynamic var useSmallDoseTreatmentScale: Bool {
        get { bool(forKey: Key.useSmallDoseTreatmentScale.rawValue) }
        set { set(newValue, forKey: Key.useSmallDoseTreatmentScale.rawValue) }
    }

    @objc dynamic var novoPenRegistrations: [String: [String: String]] {
        get { dictionary(forKey: Key.novoPenRegistrations.rawValue) as? [String: [String: String]] ?? [:] }
        set { set(newValue, forKey: Key.novoPenRegistrations.rawValue) }
    }

    var registeredNovoPens: [String: NovoPenRegistration] {
        get { novoPenRegistrations.compactMapValues(NovoPenRegistration.init(storedValues:)) }
        set { novoPenRegistrations = newValue.mapValues(\.storedValues) }
    }

    /// Imports legacy records on upgrade or restore. Existing unified registrations take precedence.
    func migrateLegacyNovoPenRegistrations() {
        let kinds = dictionary(forKey: Key.novoPenPenKinds.rawValue) as? [String: String] ?? [:]
        let models = dictionary(forKey: Key.novoPenModels.rawValue) as? [String: String] ?? [:]
        let colours = dictionary(forKey: Key.novoPenBodyColours.rawValue) as? [String: String] ?? [:]
        var registrations = registeredNovoPens

        for (serial, kind) in kinds where registrations[serial] == nil {
            registrations[serial] = NovoPenRegistration(storedValues: [
                "kind": kind, "model": models[serial] ?? "", "colour": colours[serial] ?? ""
            ])
        }

        if registrations != registeredNovoPens { registeredNovoPens = registrations }
        for key in [Key.novoPenPenKinds, .novoPenModels, .novoPenBodyColours] {
            if object(forKey: key.rawValue) != nil { removeObject(forKey: key.rawValue) }
        }
    }

    /// max canula age (CAGE) as Int - if nil, return default value
    @objc dynamic var CAGEMaxHours: Int {
        get {
            var returnValue = integer(forKey: Key.CAGEMaxHours.rawValue)
            // if 0 set to defaultvalue
            if returnValue == 0 {
                returnValue = ConstantsHomeView.CAGEDefaultMaxHours
            }

            return returnValue
        }

        set {
            set(newValue, forKey: Key.CAGEMaxHours.rawValue)
        }
    }


    // MARK: Statistics Settings


    /// should the statistics view be shown on the home screen?
    @objc dynamic var showStatistics: Bool {
        // default value for bool in userdefaults is false, by default we want the statistics view to show (true)
        get {
            // check if the showStatistics key has already been previously set. If so, then just return it
            if let _ = UserDefaults.standard.object(forKey: "showStatistics") {
                return !bool(forKey: Key.showStatistics.rawValue)
            } else {
                // this means that this is the first time setting the showStatistics key. To to avoid crowding the screen we want to only show the statistics view by default if the user has display zoom disabled
                if UIScreen.main.scale < UIScreen.main.nativeScale {
                    set(true, forKey: Key.showStatistics.rawValue)
                } else {
                    // if not, then hide it by default
                    set(false, forKey: Key.showStatistics.rawValue)
                }
                return !bool(forKey: Key.showStatistics.rawValue)
            }
        }
        set {
            set(!newValue, forKey: Key.showStatistics.rawValue)
        }
    }

    /// days to use for the statistics calculations
    @objc dynamic var daysToUseStatistics: Int {
        get {
            return integer(forKey: Key.daysToUseStatistics.rawValue)
        }
        set {
            set(newValue, forKey: Key.daysToUseStatistics.rawValue)
        }
    }

    /// GMI remains the default for both new and existing users.
    @objc dynamic var statisticsUseHbA1c: Bool {
        get { bool(forKey: Key.statisticsUseHbA1c.rawValue) }
        set { set(newValue, forKey: Key.statisticsUseHbA1c.rawValue) }
    }

    /// Display GMI or estimated HbA1c in mmol/mol instead of a percentage.
    @objc dynamic var useIFCCA1C: Bool {
        // Default false displays GMI as a percentage. Keep this key for existing preferences.
        get {
            return bool(forKey: Key.useIFCCA1C.rawValue)
        }
        set {
            set(newValue, forKey: Key.useIFCCA1C.rawValue)
        }
    }

    /// holds the enum integer of the time in range calculation type
    /// it will default to 0 which is standard
    var timeInRangeType: TimeInRangeType {
        get {
            let timeInRangeTypeAsInt = integer(forKey: Key.timeInRangeType.rawValue)
            return TimeInRangeType(rawValue: timeInRangeTypeAsInt) ?? .standardRange
        }
        set {
            set(newValue.rawValue, forKey: Key.timeInRangeType.rawValue)
        }
    }

    /// should the TIR chart use a dynamic Y axis? If not, then it will be fixed from 0-100%
    @objc dynamic var tirChartHasDynamicYAxis: Bool {
        // default value for bool in userdefaults is false, by default we want the the dynamic y-axis to be fixed (false)
        get {
            return bool(forKey: Key.tirChartHasDynamicYAxis.rawValue)
        }
        set {
            set(newValue, forKey: Key.tirChartHasDynamicYAxis.rawValue)
        }
    }


    // MARK: Alert Settings

    /// when did the user snooze all alerts. If this is nil, then the snooze all isn't activated
    @objc dynamic var snoozeAllAlertsFromDate: Date? {
        get {
            return object(forKey: Key.snoozeAllAlertsFromDate.rawValue) as? Date
        }
        set {
            set(newValue, forKey: Key.snoozeAllAlertsFromDate.rawValue)
        }
    }

    /// until when did the user snooze all alerts, can be nil until it's first set but unless snoozeAllAlertsDate != nil we'll ignore this value anyway
    @objc dynamic var snoozeAllAlertsUntilDate: Date? {
        get {
            return object(forKey: Key.snoozeAllAlertsUntilDate.rawValue) as? Date
        }
        set {
            set(newValue, forKey: Key.snoozeAllAlertsUntilDate.rawValue)
        }
    }

    /// Whether alerts use the oversized snooze sheet. Missing values default to true
    /// so existing installs retain the easy-to-hit alert presentation.
    var preferLargeSnoozeScreen: Bool {
        get {
            guard object(forKey: Key.preferLargeSnoozeScreen.rawValue) != nil else { return true }
            return bool(forKey: Key.preferLargeSnoozeScreen.rawValue)
        }
        set {
            set(newValue, forKey: Key.preferLargeSnoozeScreen.rawValue)
        }
    }


    // MARK: Sensor Info Settings

    /// active sensor serial number. Optional as should be set to nil if no successful login has happened and/or if no active sensor is returned
    @objc dynamic var activeSensorSerialNumber: String? {
        get {
            return string(forKey: Key.activeSensorSerialNumber.rawValue)
        }
        set {
            set(newValue, forKey: Key.activeSensorSerialNumber.rawValue)
        }
    }

    /// active sensor description. Optional as should be set to nil if no successful login has happened and/or if no active sensor is returned
    @objc dynamic var activeSensorDescription: String? {
        get {
            return string(forKey: Key.activeSensorDescription.rawValue)
        }
        set {
            set(newValue, forKey: Key.activeSensorDescription.rawValue)
        }
    }

    #endif

    /// active transmitter ID. Optional as should be set to nil if there is no transmitter connected. Used for the UI to configure sensor type in case no sensor serial number is availabel (for example Dexcom).
    @objc dynamic var activeSensorTransmitterId: String? {
        get {
            return string(forKey: Key.activeSensorTransmitterId.rawValue)
        }
        set {
            set(newValue, forKey: Key.activeSensorTransmitterId.rawValue)
        }
    }

    #if os(iOS)
    /// Local session identity only; never exported or restored onto another app/device.
    var dexcomSensorSessionIdentityData: Data? {
        get { data(forKey: Key.dexcomSensorSessionIdentityData.rawValue) }
        set { set(newValue, forKey: Key.dexcomSensorSessionIdentityData.rawValue) }
    }

    /// active sensor start date. Optional as should be set to nil if there is no sensor connected or if no successful follower login has happened and/or if no active sensor is returned
    @objc dynamic var activeSensorStartDate: Date? {
        get {
            return object(forKey: Key.activeSensorStartDate.rawValue) as? Date
        }
        set {
            set(newValue, forKey: Key.activeSensorStartDate.rawValue)
        }
    }

    #endif

    /// active sensor max sensor days. Optional as should be set to nil if no successful login has happened and/or if no active sensor is returned
    var activeSensorMaxSensorAgeInDays: Double? {
        get {
            return double(forKey: Key.activeSensorMaxSensorAgeInDays.rawValue)
        }
        set {
            set(newValue, forKey: Key.activeSensorMaxSensorAgeInDays.rawValue)
        }
    }

    #if os(iOS)
    /// overriden active sensor max sensor days. Optional as should be set to nil if the user isn't using a G6 and hasn't overriden manually the max days
    var activeSensorMaxSensorAgeInDaysOverridenAnubis: Double? {
        get {
            return double(forKey: Key.activeSensorMaxSensorAgeInDaysOverridenAnubis.rawValue)
        }
        set {
            set(newValue, forKey: Key.activeSensorMaxSensorAgeInDaysOverridenAnubis.rawValue)
        }
    }

    // MARK: Housekeeper Settings

    /// For how many days data should be stored, normalized to a supported housekeeping block.
    @objc dynamic var retentionPeriodInDays: Int {
        get {
            ConstantsHousekeeping.normalizedRetentionPeriodInDays(
                integer(forKey: Key.retentionPeriodInDays.rawValue)
            )
        }
        set {
            set(
                ConstantsHousekeeping.normalizedRetentionPeriodInDays(newValue),
                forKey: Key.retentionPeriodInDays.rawValue
            )
        }
    }

    /// Whether automatic housekeeping should remove historical data when the app starts.
    var automaticHousekeepingEnabled: Bool {
        get {
            guard object(forKey: Key.automaticHousekeepingEnabled.rawValue) != nil else { return true }
            return bool(forKey: Key.automaticHousekeepingEnabled.rawValue)
        }
        set {
            set(newValue, forKey: Key.automaticHousekeepingEnabled.rawValue)
        }
    }

    /// The most recent successful automatic housekeeping run on this device.
    var lastHousekeepingDate: Date? {
        get {
            return object(forKey: Key.lastHousekeepingDate.rawValue) as? Date
        }
        set {
            set(newValue, forKey: Key.lastHousekeepingDate.rawValue)
        }
    }

    var lastHousekeepingAttemptDate: Date? {
        get {
            return object(forKey: Key.lastHousekeepingAttemptDate.rawValue) as? Date
        }
        set {
            set(newValue, forKey: Key.lastHousekeepingAttemptDate.rawValue)
        }
    }

    var lastHousekeepingAttemptRetentionPeriodInDays: Int {
        get { return integer(forKey: Key.lastHousekeepingAttemptRetentionPeriodInDays.rawValue) }
        set { set(newValue, forKey: Key.lastHousekeepingAttemptRetentionPeriodInDays.rawValue) }
    }

    var lastHousekeepingRetentionPeriodInDays: Int {
        get { return integer(forKey: Key.lastHousekeepingRetentionPeriodInDays.rawValue) }
        set { set(newValue, forKey: Key.lastHousekeepingRetentionPeriodInDays.rawValue) }
    }

    var lastHousekeepingBgReadingsDeleted: Int {
        get { return integer(forKey: Key.lastHousekeepingBgReadingsDeleted.rawValue) }
        set { set(newValue, forKey: Key.lastHousekeepingBgReadingsDeleted.rawValue) }
    }

    var lastHousekeepingTreatmentsDeleted: Int {
        get { return integer(forKey: Key.lastHousekeepingTreatmentsDeleted.rawValue) }
        set { set(newValue, forKey: Key.lastHousekeepingTreatmentsDeleted.rawValue) }
    }

    var lastHousekeepingCalibrationsDeleted: Int {
        get { return integer(forKey: Key.lastHousekeepingCalibrationsDeleted.rawValue) }
        set { set(newValue, forKey: Key.lastHousekeepingCalibrationsDeleted.rawValue) }
    }

    // MARK: Transmitter Settings

    /// cgm ransmittertype currently active
    var cgmTransmitterType:CGMTransmitterType? {
        get {
            if let transmitterTypeAsString = cgmTransmitterTypeAsString {
                return CGMTransmitterType(rawValue: transmitterTypeAsString)
            } else {
                return nil
            }
        }
    }

    /// transmittertype as String, just to be able to define dynamic dispatch and obj-c visibility
    @objc dynamic var cgmTransmitterTypeAsString:String? {
        get {
            return string(forKey: Key.transmitterTypeAsString.rawValue)
        }
        set {
            // if transmittertype has changed then also reset the transmitter id to nil
            // this is also a check to see if transmitterTypeAsString has really changed, because just calling a set without a new value may cause a transmittertype reset in other parts of the call (inclusive stopping sensor etc.)
            if newValue != string(forKey: Key.transmitterTypeAsString.rawValue) {
                set(newValue, forKey: Key.transmitterTypeAsString.rawValue)
            }
        }
    }

    // MARK: Nightscout Settings

    /// nightscout enabled ? this impacts follower mode (download) and master mode (upload)
    @objc dynamic var nightscoutEnabled: Bool {
        get {
            return bool(forKey: Key.nightscoutEnabled.rawValue)
        }
        set {
            set(newValue, forKey: Key.nightscoutEnabled.rawValue)
        }
    }

    /// holds the enum integer of the type of nightscout follower type to be shown, if any
    /// default to 0 (basic type - just standard treatments and basal from NS)
    var nightscoutFollowType: NightscoutFollowType {
        get {
            let nightscoutFollowTypeAsInt = integer(forKey: Key.nightscoutFollowType.rawValue)
            return NightscoutFollowType(rawValue: nightscoutFollowTypeAsInt) ?? .none
        }
        set {
            set(newValue.rawValue, forKey: Key.nightscoutFollowType.rawValue)
        }
    }

    /// use schedule for nightscoutupload ?
    @objc dynamic var nightscoutUseSchedule: Bool {
        get {
            return bool(forKey: Key.nightscoutUseSchedule.rawValue)
        }
        set {
            set(newValue, forKey: Key.nightscoutUseSchedule.rawValue)
        }
    }

    /// send sensor start time to nightscout ?
    @objc dynamic var uploadSensorStartTimeToNS: Bool {
        get {
            return bool(forKey: Key.uploadSensorStartTimeToNS.rawValue)
        }
        set {
            set(newValue, forKey: Key.uploadSensorStartTimeToNS.rawValue)
        }
    }

    /// LibreLinkUp sensor start time most recently uploaded to Nightscout.
    ///
    /// Unlike a locally managed sensor, a follower sensor has no Core Data object whose
    /// `uploadedToNS` flag can be set. Keeping its exact server-provided timestamp here
    /// prevents the same sensor start being uploaded after every follower refresh.
    var libreLinkUpSensorStartDateUploadedToNS: Date? {
        get {
            return object(forKey: Key.libreLinkUpSensorStartDateUploadedToNS.rawValue) as? Date
        }
        set {
            set(newValue, forKey: Key.libreLinkUpSensorStartDateUploadedToNS.rawValue)
        }
    }

    /// Nightscout port number, 0 means not set
    @objc dynamic var nightscoutPort: Int {
        get {
            return integer(forKey: Key.nightscoutPort.rawValue)
        }
        set {
            set(newValue, forKey: Key.nightscoutPort.rawValue)
        }
    }

    /// Nightscout token, 0 means not set
    @objc dynamic var nightscoutToken:String? {
        get {
            return string(forKey: Key.nightscoutToken.rawValue)
        }
        set {
            set(newValue, forKey: Key.nightscoutToken.rawValue)
        }
    }

    /// the nightscout url - starts with http
    ///
    /// when assigning a new value, it will be checked if it starts with http, if not then automatically https:// will be added
    @objc dynamic var nightscoutUrl:String? {
        get {
            return string(forKey: Key.nightscoutUrl.rawValue)
        }
        set {
            set(newValue, forKey: Key.nightscoutUrl.rawValue)
        }
    }

    /// - schedule for nightscout use, only applicable if nightscoutUseSchedule = true
    /// - string of values, seperate by '-', values are int values and represent minutes
    var nightscoutSchedule: String? {
        get {
            return string(forKey: Key.nightscoutSchedule.rawValue)
        }
        set {
            set(newValue, forKey: Key.nightscoutSchedule.rawValue)
        }
    }


    /// the nightscout api key
    @objc dynamic var nightscoutAPIKey:String? {
        get {
            return string(forKey: Key.nightscoutAPIKey.rawValue)
        }
        set {
            set(newValue, forKey: Key.nightscoutAPIKey.rawValue)
        }
    }

    /// is a  nightscout sync of treatments required
    ///
    /// will be set to true in viewcontroller when a treatment is created, modified or deleted. The value will be observed by NightscoutSyncManager and when set to true, the manager knows a new sync is required
    @objc dynamic var nightscoutSyncRequired: Bool {
        get {
            return bool(forKey: Key.nightscoutSyncRequired.rawValue)
        }
        set {
            set(newValue, forKey: Key.nightscoutSyncRequired.rawValue)
        }
    }

    /// timestamp lastest reading uploaded to Nightscout
    var timeStampLatestNightscoutSyncRequest: Date? {
        get {
            return object(forKey: Key.timeStampLatestNightscoutSyncRequest.rawValue) as? Date
        }
        set {
            set(newValue, forKey: Key.timeStampLatestNightscoutSyncRequest.rawValue)
        }
    }

    /// End of the most recent successful Nightscout follower gap-fill audit.
    var nightscoutFollowerGapFillLastAuditEndDate: Date? {
        get {
            object(forKey: Key.nightscoutFollowerGapFillLastAuditEndDate.rawValue) as? Date
        }
        set {
            set(newValue, forKey: Key.nightscoutFollowerGapFillLastAuditEndDate.rawValue)
        }
    }

    /// Normalized Nightscout site associated with the follower gap-fill audit timestamp.
    var nightscoutFollowerGapFillSite: String? {
        get {
            string(forKey: Key.nightscoutFollowerGapFillSite.rawValue)
        }
        set {
            set(newValue, forKey: Key.nightscoutFollowerGapFillSite.rawValue)
        }
    }

    /// Versioned per-resource Nightscout follower recovery coverage.
    var nightscoutFollowerGapFillCoverage: Data? {
        get {
            data(forKey: Key.nightscoutFollowerGapFillCoverage.rawValue)
        }
        set {
            set(newValue, forKey: Key.nightscoutFollowerGapFillCoverage.rawValue)
        }
    }

    /// used to trigger view controllers that there's a change in TreatmentEntries
    ///
    /// value will be increased with 1 each time there's an update
    @objc dynamic var nightscoutTreatmentsUpdateCounter: Int {
        get {
            return integer(forKey: Key.nightscoutTreatmentsUpdateCounter.rawValue)
        }
        set {
            set(newValue, forKey: Key.nightscoutTreatmentsUpdateCounter.rawValue)
        }
    }

    /// Nightscout profile stored as a JSON data object
    var nightscoutProfile: Data? {
        get {
            if let data = object(forKey: Key.nightscoutProfile.rawValue) as? Data {
                return data
            } else {
                return nil
            }
        }
        set {
            set(newValue, forKey: Key.nightscoutProfile.rawValue)
        }
    }

    /// Nightscout device status stored as a JSON data object
    @objc dynamic var nightscoutDeviceStatus: Data? {
        get {
            if let data = object(forKey: Key.nightscoutDeviceStatus.rawValue) as? Data {
                return data
            } else {
                return nil
            }
        }
        set {
            set(newValue, forKey: Key.nightscoutDeviceStatus.rawValue)
        }
    }

    /// will be set to true when the nightscout device status has been updated fully
    @objc dynamic var nightscoutDeviceStatusWasUpdated: Bool {
        get {
            return bool(forKey: Key.nightscoutSyncRequired.rawValue)
        }
        set {
            set(newValue, forKey: Key.nightscoutSyncRequired.rawValue)
        }
    }

    // MARK: Dexcom Share Settings

    /// should readings be uploaded to Dexcom share server, true or false
    @objc dynamic var uploadReadingstoDexcomShare:Bool {
        get {
            return bool(forKey: Key.uploadReadingstoDexcomShare.rawValue)
        }
        set {
            set(newValue, forKey: Key.uploadReadingstoDexcomShare.rawValue)
        }
    }

    /// dexcom share account name
    @objc dynamic var dexcomShareAccountName:String? {
        get {
            return string(forKey: Key.dexcomShareAccountName.rawValue)
        }
        set {
            set(newValue, forKey: Key.dexcomShareAccountName.rawValue)
        }
    }

    /// dexcom share password
    @objc dynamic var dexcomSharePassword:String? {
        get {
            return string(forKey: Key.dexcomSharePassword.rawValue)
        }
        set {
            set(newValue, forKey: Key.dexcomSharePassword.rawValue)
        }
    }

    /// use US dexcomshare url true or false
    @objc dynamic var useUSDexcomShareurl:Bool {
        get {
            return bool(forKey: Key.useUSDexcomShareurl.rawValue)
        }
        set {
            set(newValue, forKey: Key.useUSDexcomShareurl.rawValue)
        }
    }

    /// holds the enum integer of the dexcom share region as detected during the login workflow
    /// set to none by default
    var dexcomShareRegion: DexcomShareRegion {
        get {
            let dexcomShareRegionAsInt = integer(forKey: Key.dexcomShareRegion.rawValue)
            return DexcomShareRegion(rawValue: dexcomShareRegionAsInt) ?? .none
        }
        set {
            set(newValue.rawValue, forKey: Key.dexcomShareRegion.rawValue)

        }
    }

    /// timestamp of the last failed login attempt to Dexcom Share
    var dexcomShareLoginFailedTimestamp: Date? {
        get {
            return object(forKey: Key.dexcomShareLoginFailedTimestamp.rawValue) as? Date
        }
        set {
            set(newValue, forKey: Key.dexcomShareLoginFailedTimestamp.rawValue)
        }
    }

    var dexcomShareManuallyLoggedOut: Bool {
        get { bool(forKey: Key.dexcomShareManuallyLoggedOut.rawValue) }
        set { set(newValue, forKey: Key.dexcomShareManuallyLoggedOut.rawValue) }
    }

    /// dexcom share serial number
    @objc dynamic var dexcomShareUploadSerialNumber:String? {
        get {
            return string(forKey: Key.dexcomShareUploadSerialNumber.rawValue)
        }
        set {
            set(newValue, forKey: Key.dexcomShareUploadSerialNumber.rawValue)
        }
    }

    /// - schedule for dexcomShare use, only applicable if dexcomShareUploadUseSchedule = true
    /// - string of values, seperate by '-', values are int values and represent minutes
    var dexcomShareUploadSchedule: String? {
        get {
            return string(forKey: Key.dexcomShareUploadSchedule.rawValue)
        }
        set {
            set(newValue, forKey: Key.dexcomShareUploadSchedule.rawValue)
        }
    }

    /// use schedule for dexcomShareupload ?
    @objc dynamic var dexcomShareUploadUseSchedule: Bool {
        get {
            return bool(forKey: Key.dexcomShareUploadUseSchedule.rawValue)
        }
        set {
            set(newValue, forKey: Key.dexcomShareUploadUseSchedule.rawValue)
        }
    }

    // MARK: Healthkit Settings

    /// should readings be stored in healthkit ? true or false
    ///
    /// This is just the user selection, it doesn't say if user has authorized storage of readings in Healthkit - for that use storeReadingsInHealthkitAuthorized
    @objc dynamic var storeReadingsInHealthkit: Bool {
        get {
            return bool(forKey: Key.storeReadingsInHealthkit.rawValue)
        }
        set {
            set(newValue, forKey: Key.storeReadingsInHealthkit.rawValue)
        }
    }
    
    // MARK: OpenGlück Settings

    /// is OpenGlück enabled?
    @objc dynamic var openGlückEnabled: Bool {
        get {
            return bool(forKey: Key.openGlückEnabled.rawValue)
        }
        set {
            set(newValue, forKey: Key.openGlückEnabled.rawValue)
        }
    }

    /// is OpenGlück upload enabled?
    @objc dynamic var openGlückUploadEnabled: Bool {
        get {
            return bool(forKey: Key.openGlückUploadEnabled.rawValue)
        }
        set {
            set(newValue, forKey: Key.openGlückUploadEnabled.rawValue)
        }
    }

    /// OpenGlück hostname
    @objc dynamic var openGlückHostname: String? {
        get {
            return string(forKey: Key.openGlückHostname.rawValue)
        }
        set {
            set(newValue, forKey: Key.openGlückHostname.rawValue)
        }
    }

    /// OpenGlück token
    @objc dynamic var openGlückToken: String? {
        get {
            return string(forKey: Key.openGlückToken.rawValue)
        }
        set {
            set(newValue, forKey: Key.openGlückToken.rawValue)
        }
    }

    /// OpenGlück last upload
    @objc dynamic var timeStampLatestOpenGlückBgReading: Date? {
        get {
            return object(forKey: Key.timeStampLatestOpenGlückBgReading.rawValue) as? Date
        }
        set {
            set(newValue, forKey: Key.timeStampLatestOpenGlückBgReading.rawValue)
        }
    }

    /// OpenGlück, oldest reading that arrived after more recent ones were uploaded, nil if there is none
    var openGlückUploadAgainSince: Date? {
        get {
            return object(forKey: Key.openGlückUploadAgainSince.rawValue) as? Date
        }
        set {
            set(newValue, forKey: Key.openGlückUploadAgainSince.rawValue)
        }
    }

    // MARK: Speak Settings

    /// should readings be spoken or not
    @objc dynamic var speakReadings: Bool {
        get {
            return bool(forKey: Key.speakReadings.rawValue)
        }
        set {
            set(newValue, forKey: Key.speakReadings.rawValue)
        }
    }

    /// An optional daily limit on speech. Enabling it does not turn on the master switch.
    var speakReadingsScheduleEnabled: Bool {
        get { bool(forKey: Key.speakReadingsScheduleEnabled.rawValue) }
        set { set(newValue, forKey: Key.speakReadingsScheduleEnabled.rawValue) }
    }

    /// Wall-clock minutes, not absolute dates: the daily window follows the phone's local time zone.
    var speakReadingsStartMinute: Int {
        get { object(forKey: Key.speakReadingsStartMinute.rawValue) as? Int ?? 9 * 60 }
        set { set(newValue, forKey: Key.speakReadingsStartMinute.rawValue) }
    }

    /// End of the daily window, excluded from the speaking period. Defaults to 22:00.
    var speakReadingsEndMinute: Int {
        get { object(forKey: Key.speakReadingsEndMinute.rawValue) as? Int ?? 22 * 60 }
        set { set(newValue, forKey: Key.speakReadingsEndMinute.rawValue) }
    }

    /// The schedule only restricts speech; it never changes the master switch used by Siri,
    /// Home Screen actions, and Settings. Evaluate at each reading rather than relying on a
    /// background timer. Calendar components follow local time, including daylight-saving changes.
    func shouldSpeakReadings(at date: Date = Date(), calendar: Calendar = .current) -> Bool {
        guard speakReadings else { return false }
        guard speakReadingsScheduleEnabled else { return true }
        let start = speakReadingsStartMinute
        let end = speakReadingsEndMinute
        // The UI rejects equal times. Treat invalid imported values as a closed window too.
        guard (0..<1440).contains(start), (0..<1440).contains(end), start != end else { return false }
        let minute = calendar.component(.hour, from: date) * 60 + calendar.component(.minute, from: date)
        // Include the enable minute and exclude the disable minute, also across midnight.
        return start < end ? (minute >= start && minute < end) : (minute >= start || minute < end)
    }

    /// speakReading languageCode, eg "en" or "en-US"
    @objc dynamic var speakReadingLanguageCode: String? {
        get {
            return string(forKey: Key.speakReadingLanguageCode.rawValue)
        }
        set {
            set(newValue, forKey: Key.speakReadingLanguageCode.rawValue)
        }
    }

    /// Include the opening phrase unless the user explicitly disables it.
    @objc dynamic var speakIntroduction: Bool {
        get { object(forKey: Key.speakIntroduction.rawValue) as? Bool ?? true }
        set { set(newValue, forKey: Key.speakIntroduction.rawValue) }
    }

    /// should trend be spoken or not
    @objc dynamic var speakTrend: Bool {
        get {
            return bool(forKey: Key.speakTrend.rawValue)
        }
        set {
            set(newValue, forKey: Key.speakTrend.rawValue)
        }
    }

    /// should delta be spoken or not
    @objc dynamic var speakDelta: Bool {
        get {
            return bool(forKey: Key.speakDelta.rawValue)
        }
        set {
            set(newValue, forKey: Key.speakDelta.rawValue)
        }
    }

    /// speak readings interval in minutes
    @objc dynamic var speakInterval: Int {
        get {
            return integer(forKey: Key.speakInterval.rawValue)
        }
        set {
            set(newValue, forKey: Key.speakInterval.rawValue)
        }
    }

    // MARK: - Keep track of alert and info messages shown to the user

    /// message shown when user starts a sensor, which tells that timing should be exact, was it already shown or not
    var startSensorTimeInfoGiven:Bool {
        get {
            return bool(forKey: Key.startSensorTimeInfoGiven.rawValue)
        }
        set {
            set(newValue, forKey: Key.startSensorTimeInfoGiven.rawValue)
        }
    }

    /// license info accepted by user yes or no
    var licenseInfoAccepted:Bool {
        get {
            return bool(forKey: Key.licenseInfoAccepted.rawValue)
        }
        set {
            set(newValue, forKey: Key.licenseInfoAccepted.rawValue)
        }
    }

    /// did the user ask to not show the lock screen warning dialog again?
    var lockScreenDontShowAgain:Bool {
        get {
            return bool(forKey: Key.lockScreenDontShowAgain.rawValue)
        }
        set {
            set(newValue, forKey: Key.lockScreenDontShowAgain.rawValue)
        }
    }

    // MARK: - M5Stack

    /// M5StackBlePassword, used for authenticating xdrip app towards M5Stack
    var m5StackBlePassword: String? {
        get {
            return string(forKey: Key.m5StackBlePassword.rawValue)
        }
        set {
            set(newValue, forKey: Key.m5StackBlePassword.rawValue)
        }
    }

    /// M5 Stack text color, this is the default text color for new m5Stacks. Per M5Stack it is possible to change the textcolor
    var m5StackTextColor: M5StackColor? {
        get {
            let textColorAsInt = integer(forKey: Key.m5StackTextColor.rawValue)
            if textColorAsInt > 0 {
                return M5StackColor(forUInt16: UInt16(textColorAsInt))
            } else {
                return nil
            }
        }
        set {
            let newValueAsInt:Int? = {if let newValue = newValue {return Int(newValue.rawValue)} else {return nil}}()
            set(newValueAsInt, forKey: Key.m5StackTextColor.rawValue)
        }
    }

    // MARK: - Apple Watch

    /// every how many minutes should we request a complication update
    var forceComplicationUpdateInMinutes: Int {
        get {
            //read currentvalue in mgdl
            var returnValue = integer(forKey: Key.forceComplicationUpdateInMinutes.rawValue)
            // if 0 set to defaultvalue
            if returnValue == 0 {
                returnValue = ConstantsWidget.defaultForceComplicationRefreshTimeInMinutes
            }
            return returnValue
        }
        set {
            set(newValue, forKey: Key.forceComplicationUpdateInMinutes.rawValue)
        }
    }

    // MARK: - Calendar Share

    /// create Calendar Share event yes or no, default false
    @objc dynamic var createCalendarEvent: Bool {
        get {
            return bool(forKey: Key.createCalendarEvent.rawValue)
        }
        set {
            set(newValue, forKey: Key.createCalendarEvent.rawValue)
        }
    }

    /// selected calender id (name of the calendar) in which the Calendar Share event should be created
    @objc dynamic var calenderId: String? {
        get {
            return string(forKey: Key.calenderId.rawValue)
        }
        set {
            set(newValue, forKey: Key.calenderId.rawValue)
        }
    }

    /// this is for showing readings on watch via the calendar. Should trend be displayed  in calendar event, yes or no, default no
    @objc dynamic var displayTrendInCalendarEvent: Bool {
        get {
            return bool(forKey: Key.displayTrendInCalendarEvent.rawValue)
        }
        set {
            set(newValue, forKey: Key.displayTrendInCalendarEvent.rawValue)
        }
    }

    /// this is for showing readings on watch via the calendar. Should delta be displayed in calendar event, yes or no, default no
    @objc dynamic var displayDeltaInCalendarEvent: Bool {
        get {
            return bool(forKey: Key.displayDeltaInCalendarEvent.rawValue)
        }
        set {
            set(newValue, forKey: Key.displayDeltaInCalendarEvent.rawValue)
        }
    }

    /// this is for showing readings on watch via the calendar. Should unit be displayed in calendar event,  yes or no, default no
    @objc dynamic var displayUnitInCalendarEvent: Bool {
        get {
            return bool(forKey: Key.displayUnitInCalendarEvent.rawValue)
        }
        set {
            set(newValue, forKey: Key.displayUnitInCalendarEvent.rawValue)
        }
    }

    /// speak readings interval in minutes
    @objc dynamic var calendarInterval: Int {
        get {
            return integer(forKey: Key.calendarInterval.rawValue)
        }
        set {
            set(newValue, forKey: Key.calendarInterval.rawValue)
        }
    }

    /// Calendar Share history window in minutes, default 60
    @objc dynamic var calendarShareHistoryInMinutes: Int {
        get {
            guard object(forKey: Key.calendarShareHistoryInMinutes.rawValue) != nil else {
                return 60
            }
            return integer(forKey: Key.calendarShareHistoryInMinutes.rawValue)
        }
        set {
            set(newValue, forKey: Key.calendarShareHistoryInMinutes.rawValue)
        }
    }

    /// should a visual coloured indicator be shown in the calendar title,  yes or no, default no
    @objc dynamic var displayVisualIndicatorInCalendarEvent: Bool {
        get {
            return bool(forKey: Key.displayVisualIndicatorInCalendarEvent.rawValue)
        }
        set {
            set(newValue, forKey: Key.displayVisualIndicatorInCalendarEvent.rawValue)
        }
    }

    // MARK: - Calendar Share

    /// alias sent to Calendar Follow devices
    @objc dynamic var calendarShareAlias: String {
        get {
            if let value = string(forKey: Key.calendarShareAlias.rawValue), !value.isEmpty {
                return value
            }
            return Bundle.main.object(forInfoDictionaryKey: "CFBundleDisplayName") as? String ??
                Bundle.main.object(forInfoDictionaryKey: "CFBundleName") as? String ??
                "Calendar Share"
        }
        set {
            set(newValue, forKey: Key.calendarShareAlias.rawValue)
        }
    }

    /// last Calendar Share write status
    @objc dynamic var calendarShareStatus: String {
        get {
            return string(forKey: Key.calendarShareStatus.rawValue) ?? CalendarShareStatus.notConfigured.rawValue
        }
        set {
            set(newValue, forKey: Key.calendarShareStatus.rawValue)
        }
    }

    /// last Calendar Share write timestamp
    @objc dynamic var calendarShareLastUpload: Date? {
        get {
            return object(forKey: Key.calendarShareLastUpload.rawValue) as? Date
        }
        set {
            set(newValue, forKey: Key.calendarShareLastUpload.rawValue)
        }
    }

    /// selected shared calendar name used by Calendar Follow
    @objc dynamic var calendarFollowCalendarId: String? {
        get {
            return string(forKey: Key.calendarFollowCalendarId.rawValue)
        }
        set {
            set(newValue, forKey: Key.calendarFollowCalendarId.rawValue)
        }
    }

    /// last Calendar Follow read status
    @objc dynamic var calendarFollowStatus: String {
        get {
            return string(forKey: Key.calendarFollowStatus.rawValue) ?? CalendarShareStatus.notConfigured.rawValue
        }
        set {
            set(newValue, forKey: Key.calendarFollowStatus.rawValue)
        }
    }

    /// last Calendar Follow read timestamp
    @objc dynamic var calendarFollowLastRead: Date? {
        get {
            return object(forKey: Key.calendarFollowLastRead.rawValue) as? Date
        }
        set {
            set(newValue, forKey: Key.calendarFollowLastRead.rawValue)
        }
    }

    // MARK: - Contact image

    /// enable the contact image yes or no, default false
    @objc dynamic var enableContactImage: Bool {
        get {
            return bool(forKey: Key.enableContactImage.rawValue)
        }
        set {
            set(newValue, forKey: Key.enableContactImage.rawValue)
        }
    }

    /// this is for showing readings on watch via the contact image. Should trend be displayed in the contact, yes or no, default no
    @objc dynamic var displayTrendInContactImage: Bool {
        get {
            return bool(forKey: Key.displayTrendInContactImage.rawValue)
        }
        set {
            set(newValue, forKey: Key.displayTrendInContactImage.rawValue)
        }
    }

    /// should a black/white contact image be used? Useful to display nicely in watchfaces with a colour tint (i.e. not multicolor), default false
    @objc dynamic var useHighContrastContactImage: Bool {
        get {
            return bool(forKey: Key.useHighContrastContactImage.rawValue)
        }
        set {
            set(newValue, forKey: Key.useHighContrastContactImage.rawValue)
        }
    }

    // MARK: - =====  Other Settings ======

    /// - in case missed reading alert settings are changed by user, this value will be set to true
    /// - alertmanager will observe that value and when changed, verify if missed reading alert needs to be changed
    @objc dynamic var missedReadingAlertChanged: Bool {
        get {
            return bool(forKey: Key.missedReadingAlertChanged.rawValue)
        }
        set {
            set(newValue, forKey: Key.missedReadingAlertChanged.rawValue)
        }
    }

    @objc dynamic var notLoopingAlertChanged: Bool {
        get {
            return bool(forKey: Key.notLoopingAlertChanged.rawValue)
        }
        set {
            set(newValue, forKey: Key.notLoopingAlertChanged.rawValue)
        }
    }

    /// when was the app launched, used in trace info that is sent via email. Just to be able to see afterwards if the app ever crashed. Because sometimes users say it crashed, but maybe it just stopped receiving readings and restarted by opening the app, but didn't really crash
    var timeStampAppLaunch:Date? {
        get {
            return object(forKey: Key.timeStampAppLaunch.rawValue) as? Date
        }
        set {
            set(newValue, forKey: Key.timeStampAppLaunch.rawValue)
        }
    }

    /// timestamp lastest reading uploaded to Nightscout
    var timeStampLatestNightscoutUploadedBgReading:Date? {
        get {
            return object(forKey: Key.timeStampLatestNSUploadedBgReadingToNightscout.rawValue) as? Date
        }
        set {
            set(newValue, forKey: Key.timeStampLatestNSUploadedBgReadingToNightscout.rawValue)
        }
    }

    /// timestamp latest calibration uploaded to Nightscout
    var timeStampLatestNightscoutUploadedCalibration:Date? {
        get {
            return object(forKey: Key.timeStampLatestNSUploadedCalibrationToNightscout.rawValue) as? Date
        }
        set {
            set(newValue, forKey: Key.timeStampLatestNSUploadedCalibrationToNightscout.rawValue)
        }
    }

    /// transmitterBatteryInfo, this should be the transmitter battery info of the latest active cgmTransmitter
    var transmitterBatteryInfo:TransmitterBatteryInfo? {
        get {
            if let data = object(forKey: Key.transmitterBatteryInfo.rawValue) as? Data {
                return TransmitterBatteryInfo(data: data)
            } else {
                return nil
            }

        }
        set {
            if let newValue = newValue {
                set(newValue.toData(), forKey: Key.transmitterBatteryInfo.rawValue)
            } else {
                set(nil, forKey: Key.transmitterBatteryInfo.rawValue)
            }
            timeStampOfLastBatteryReading = Date()
        }
    }

    /// timestamp latest calibration uploaded to Nightscout
    var timeStampOfLastBatteryReading:Date? {
        get {
            return object(forKey: Key.timeStampOfLastBatteryReading.rawValue) as? Date
        }
        set {
            set(newValue, forKey: Key.timeStampOfLastBatteryReading.rawValue)
        }
    }

    /// did user authorize the storage of readings in healthkit or not - this setting is actually only used to allow the HealthKitManager to listen for changes in the authorization status
    var storeReadingsInHealthkitAuthorized:Bool {
        get {
            return bool(forKey: Key.storeReadingsInHealthkitAuthorized.rawValue)
        }
        set {
            set(newValue, forKey: Key.storeReadingsInHealthkitAuthorized.rawValue)
        }
    }

    /// timestamp of last bgreading that was stored in healthkit
    var timeStampLatestHealthKitStoreBgReading:Date? {
        get {
            return object(forKey: Key.timeStampLatestHealthKitStoreBgReading.rawValue) as? Date
        }
        set {
            set(newValue, forKey: Key.timeStampLatestHealthKitStoreBgReading.rawValue)
        }
    }

    /// timestamp lastest reading uploaded to Dexcom Share
    var timeStampLatestDexcomShareUploadedBgReading:Date? {
        get {
            return object(forKey: Key.timeStampLatestDexcomShareUploadedBgReading.rawValue) as? Date
        }
        set {
            set(newValue, forKey: Key.timeStampLatestDexcomShareUploadedBgReading.rawValue)
        }
    }


    /// store the maximum sensor life if applicable
    var maxSensorAgeInDays: Int {
        get {
            return integer(forKey: Key.maxSensorAgeInDays.rawValue)
        }
        set {
            set(newValue, forKey: Key.maxSensorAgeInDays.rawValue)
        }
    }

    // MARK: - =====  OS-AID (Loop/iAPS/Trio) App Group Share variables ======

    /// dictionary representation of readings that were shared with a looping system. This is not the json representation, it's an array of dictionary
    var readingsStoredInSharedUserDefaultsAsDictionary: [Dictionary<String, Any>]? {
        get {
            return object(forKey: Key.readingsStoredInSharedUserDefaultsAsDictionary.rawValue) as? [Dictionary<String, Any>]
        }
        set {
            set(newValue, forKey: Key.readingsStoredInSharedUserDefaultsAsDictionary.rawValue)
        }
    }


    // MARK: - =====  Developer Settings ======

    /// showDeveloperSettings - default false
    /// we'll reset this to false anyway every time the app is opened
    var showDeveloperSettings: Bool {
        get {
            return bool(forKey: Key.showDeveloperSettings.rawValue)
        }
        set {
            set(newValue, forKey: Key.showDeveloperSettings.rawValue)
        }
    }

    /// preferSensorCountdown - default false
    var preferSensorCountdown: Bool {
        get {
            return bool(forKey: Key.preferSensorCountdown.rawValue)
        }
        set {
            set(newValue, forKey: Key.preferSensorCountdown.rawValue)
        }
    }

    /// OSLogEnabled - default false
    var OSLogEnabled: Bool {
        get {
            return bool(forKey: Key.OSLogEnabled.rawValue)
        }
        set {
            set(newValue, forKey: Key.OSLogEnabled.rawValue)
        }
    }

    /// NSLogEnabled - default false
    var NSLogEnabled: Bool {
        get {
            return bool(forKey: Key.NSLogEnabled.rawValue)
        }
        set {
            set(newValue, forKey: Key.NSLogEnabled.rawValue)
        }
    }

    /// should the BG values be shared with a specified app group
    var loopShareType: LoopShareType {
        get {
            let loopShareTypeAsInt = integer(forKey: Key.loopShareType.rawValue)
            return LoopShareType(rawValue: loopShareTypeAsInt) ?? .disabled
        }
        set {
            set(newValue.rawValue, forKey: Key.loopShareType.rawValue)
            loopShareSmoothedLatestReading = false
            loopShareMedtrumNano = false
        }
    }

    @objc dynamic var enableLatestReadingSmoothing: Bool {
        get { bool(forKey: Key.enableLatestReadingSmoothing.rawValue) }
        set {
            set(newValue, forKey: Key.enableLatestReadingSmoothing.rawValue)
            if !newValue {
                loopShareSmoothedLatestReading = false
            }
        }
    }

    var latestReadingSmoothingMode: LatestReadingSmoothing.Mode {
        get {
            guard enableLatestReadingSmoothing else { return .off }
            let strength = string(forKey: Key.latestReadingSmoothingStrength.rawValue).flatMap(LatestReadingSmoothing.Mode.init(rawValue:))
            return strength.flatMap { $0.isEnabled ? $0 : nil } ?? .medium
        }
        set {
            if newValue.isEnabled {
                set(newValue.rawValue, forKey: Key.latestReadingSmoothingStrength.rawValue)
            }
            enableLatestReadingSmoothing = newValue.isEnabled
        }
    }

    var loopShareSmoothedLatestReading: Bool {
        get {
            bool(forKey: Key.loopShareSmoothedLatestReading.rawValue)
                && enableLatestReadingSmoothing && canPublishOSAidData
        }
        set {
            let enabled = newValue && enableLatestReadingSmoothing && canPublishOSAidData
            set(enabled, forKey: Key.loopShareSmoothedLatestReading.rawValue)
            if !enabled {
                removeObject(forKey: Key.loopShareLiveReadings.rawValue)
            }
        }
    }

    /// Safety policy for the active direct or follower CGM source.
    /// An unconfigured direct source remains allowed, matching the default for existing sources.
    var activeOSAidSharingPolicy: OSAidSharingPolicy {
        if isMaster {
            return cgmTransmitterType?.osAidSharingPolicy ?? .allowed
        }

        return followerDataSourceType.osAidSharingPolicy
    }

    /// Whether the selected source may expose the OS-AID target controls.
    var canConfigureOSAidSharing: Bool {
        activeOSAidSharingPolicy != .blocked
    }

    /// Whether the current source and consent state permit an app-group publication.
    var canPublishOSAidData: Bool {
        guard loopShareType != .disabled else { return false }
        return activeOSAidSharingPolicy.permitsSharing(hasExplicitConsent: loopShareMedtrumNano)
    }

    /// True when EasyView follower data is selected and its explicit OS-AID consent can be shown.
    var loopShareMedtrumNanoAvailable: Bool {
        return loopShareType != .disabled
            && activeOSAidSharingPolicy == .requiresExplicitConsent
    }

    /// Share Medtrum Nano glucose values with OS-AID app groups.
    /// Default false. Reset to false when the OS-AID target is changed.
    var loopShareMedtrumNano: Bool {
        get {
            return bool(forKey: Key.loopShareMedtrumNano.rawValue) && loopShareMedtrumNanoAvailable
        }
        set {
            set(newValue && loopShareMedtrumNanoAvailable, forKey: Key.loopShareMedtrumNano.rawValue)
        }
    }

    #endif

    /// for Libre 2 : suppress sending unlockPayLoad, this will allow to run xDrip4iOS/Libre 2 in parallel with other app(s)
    var suppressUnLockPayLoad: Bool {
        get {
            return bool(forKey: Key.suppressUnLockPayLoad.rawValue)
        }
        set {
            set(newValue, forKey: Key.suppressUnLockPayLoad.rawValue)
        }
    }

    #if os(iOS)

    /// LibreLinkUp version
    @objc dynamic var libreLinkUpVersion: String? {
        get {
            var returnValue = string(forKey: Key.libreLinkUpVersion.rawValue)

            // if nil set to defaultvalue
            if returnValue == nil {

                set(ConstantsLibreLinkUp.libreLinkUpVersionDefault, forKey: Key.libreLinkUpVersion.rawValue)

                returnValue = string(forKey: Key.libreLinkUpVersion.rawValue)

            }

            return returnValue
        }
        set {
            set(newValue, forKey: Key.libreLinkUpVersion.rawValue)
        }
    }

    /// should the app allow a high contrast mode for the .systemSmall widget when shown in StandBy mode at night?
    var allowStandByHighContrast: Bool {
        // default value for bool in userdefaults is false, as default we want the app to allow high contrast for StandBy as needed
        get {
            return !bool(forKey: Key.allowStandByHighContrast.rawValue)
        }
        set {
            set(!newValue, forKey: Key.allowStandByHighContrast.rawValue)
        }
    }

    /// force StandBy mode to show a big number version of the widget
    var forceStandByBigNumbers: Bool {
        // default value for bool in userdefaults is false, as default we want the app to not show big numbers
        get {
            return bool(forKey: Key.forceStandByBigNumbers.rawValue)
        }
        set {
            set(newValue, forKey: Key.forceStandByBigNumbers.rawValue)
        }
    }

    /// should the landscape chart view show statistics info or just a large chart
    var showStatisticsOnLandscapeChart: Bool {
        // default value for bool in userdefaults is false, as default we want the landscape chart view to show the statistics
        get {
            return !bool(forKey: Key.showStatisticsOnLandscapeChart.rawValue)
        }
        set {
            set(!newValue, forKey: Key.showStatisticsOnLandscapeChart.rawValue)
        }
    }

    /// should readings be stored much more frequentyly in Nightscout ? true or false
    ///
    /// Only really useful for master with Libre 2 Direct connection (60 second readings). Default is false/disabled.
    @objc dynamic var storeFrequentReadingsInNightscout: Bool {
        get {
            return bool(forKey: Key.storeFrequentReadingsInNightscout.rawValue)
        }
        set {
            set(newValue, forKey: Key.storeFrequentReadingsInNightscout.rawValue)
        }
    }

    /// should readings be stored much more frequentyly in healthkit ? true or false
    ///
    /// Only really useful for master with Libre 2 Direct connection (60 second readings). Default is false/disabled.
    @objc dynamic var storeFrequentReadingsInHealthKit: Bool {
        get {
            return bool(forKey: Key.storeFrequentReadingsInHealthKit.rawValue)
        }
        set {
            set(newValue, forKey: Key.storeFrequentReadingsInHealthKit.rawValue)
        }
    }

    /// G7 defaults to the established coexistence path for existing and new installations.
    @objc dynamic var dexcomG7UseOtherApp: Bool {
        get {
            return object(forKey: Key.dexcomG7UseOtherApp.rawValue) as? Bool ?? true
        }
        set {
            set(newValue, forKey: Key.dexcomG7UseOtherApp.rawValue)
        }
    }

    /// Returns the applicator code only for the sensor that supplied it.
    func dexcomG7PairingCode(for transmitterID: String?) -> String? {
        guard let transmitterID, !transmitterID.isEmpty,
              let value = string(forKey: "\(Key.dexcomG7PairingCode.rawValue)-\(transmitterID)"),
              value.count == 4,
              value.allSatisfy(\.isNumber) else { return nil }
        return value
    }

    func setDexcomG7PairingCode(_ pairingCode: String, for transmitterID: String?) {
        guard let transmitterID, !transmitterID.isEmpty else { return }
        set(pairingCode, forKey: "\(Key.dexcomG7PairingCode.rawValue)-\(transmitterID)")
    }

    func dexcomG7BluetoothSlot(for transmitterID: String?) -> DexcomG7BluetoothSlot {
        guard let transmitterID, !transmitterID.isEmpty else { return .defaultSlot }
        let rawValue = integer(forKey: "\(Key.dexcomG7BluetoothSlot.rawValue)-\(transmitterID)")
        return DexcomG7BluetoothSlot(rawValue: UInt8(clamping: rawValue)) ?? .defaultSlot
    }

    func setDexcomG7BluetoothSlot(_ slot: DexcomG7BluetoothSlot, for transmitterID: String?) {
        guard let transmitterID, !transmitterID.isEmpty else { return }
        set(Int(slot.rawValue), forKey: "\(Key.dexcomG7BluetoothSlot.rawValue)-\(transmitterID)")
    }


    // MARK: - =====  technical settings for testing ======

    /// G6 factor 1
    @objc dynamic var G6v2ScalingFactor1:String? {
        get {
            return string(forKey: Key.G6v2ScalingFactor1.rawValue)
        }
        set {
            set(newValue, forKey: Key.G6v2ScalingFactor1.rawValue)
        }
    }

    /// G6 factor 2
    @objc dynamic var G6v2ScalingFactor2:String? {
        get {
            return string(forKey: Key.G6v2ScalingFactor2.rawValue)
        }
        set {
            set(newValue, forKey: Key.G6v2ScalingFactor2.rawValue)
        }
    }

    /// used for Libre data parsing - for processing in LibreDataParser which is only in case of reading with NFC (ie bubble etc)
    var previousRawLibreValues: [Double] {
        get {
            if let data = object(forKey: Key.previousRawLibreValues.rawValue) as? [Double] {
                return data as [Double]
            } else {
                return [Double]()
            }

        }
        set {
            set(newValue, forKey: Key.previousRawLibreValues.rawValue)
        }
    }

    #endif

    /// used for storing data read with Libre 2 direct
    var previousRawGlucoseValues: [Int]? {
        get {
            if let data = object(forKey: Key.previousRawGlucoseValues.rawValue) as? [Int] {
                return data as [Int]
            } else {
                return nil
            }

        }
        set {
            set(newValue, forKey: Key.previousRawGlucoseValues.rawValue)
        }
    }

    /// used for storing data read with Libre 2 direct
    var previousRawTemperatureValues: [Int]? {
        get {
            if let data = object(forKey: Key.previousRawTemperatureValues.rawValue) as? [Int] {
                return data as [Int]
            } else {
                return nil
            }

        }
        set {
            set(newValue, forKey: Key.previousRawTemperatureValues.rawValue)
        }
    }

    /// used for storing data read with Libre 2 direct
    var previousTemperatureAdjustmentValues: [Int]? {
        get {
            if let data = object(forKey: Key.previousTemperatureAdjustmentValues.rawValue) as? [Int] {
                return data as [Int]
            } else {
                return nil
            }

        }
        set {
            set(newValue, forKey: Key.previousTemperatureAdjustmentValues.rawValue)
        }
    }

    #if os(iOS)

    /// addDebugLevelLogsInTraceFileAndNSLog - default false
    var addDebugLevelLogsInTraceFileAndNSLog: Bool {
        get {
            return bool(forKey: Key.addDebugLevelLogsInTraceFileAndNSLog.rawValue)
        }
        set {
            set(newValue, forKey: Key.addDebugLevelLogsInTraceFileAndNSLog.rawValue)
        }
    }

    #endif

    /// will be set to true when UIApplication.willEnterForegroundNotification is triggered. And to false when app goes back to background
    ///
    /// Can be used if status needs to be known, app in for or background. UIApplication.shared.applicationState seems to come a bit too late to active, when the app is coming to the foreground, in cases where it's needed, this UserDefaults key can be used. Default false
    var appInForeGround: Bool {
        get {
            return bool(forKey: Key.appInForeGround.rawValue)
        }
        set {
            set(newValue, forKey: Key.appInForeGround.rawValue)
        }
    }

    #if os(iOS)

    /// to merge from 3.x to 4.x, can be deleted once 3.x is not used anymore
    var cgmTransmitterDeviceAddress: String? {
        get {
            return string(forKey: Key.cgmTransmitterDeviceAddress.rawValue)
        }
        set {
            set(newValue, forKey: Key.cgmTransmitterDeviceAddress.rawValue)
        }
    }

    #endif

    /// web oop parameters, only for bubble, miaomiao and Libre 2
    var libre1DerivedAlgorithmParameters: Libre1DerivedAlgorithmParameters? {
        get {
            guard let jsonString = string(forKey: Key.libre1DerivedAlgorithmParameters.rawValue) else { return nil }
            guard let jsonData = jsonString.data(using: .utf8) else { return nil }
            guard let value = try? JSONDecoder().decode(Libre1DerivedAlgorithmParameters.self, from: jsonData) else { return nil }
            return value
        }
        set {
            let encoder = JSONEncoder()
            guard let jsonData = try? encoder.encode(newValue) else { return }
            let jsonString = String(bytes: jsonData, encoding: .utf8)
            set(jsonString, forKey: Key.libre1DerivedAlgorithmParameters.rawValue)
        }
    }

    /// Libre Unlock code
    var libreActiveSensorUnlockCode: UInt32 {
        get {

            let value = UInt32(integer(forKey: Key.libreActiveSensorUnlockCode.rawValue))

            if value == 0 {
                return 42
            }

            return UInt32(integer(forKey: Key.libreActiveSensorUnlockCode.rawValue))

        }
        set {
            set(newValue, forKey: Key.libreActiveSensorUnlockCode.rawValue)
        }
    }

    /// Libre Unlock count
    var libreActiveSensorUnlockCount: UInt16 {
        get {
            return UInt16(integer(forKey: Key.libreActiveSensorUnlockCount.rawValue))
        }
        set {
            set(newValue, forKey: Key.libreActiveSensorUnlockCount.rawValue)
        }
    }

    /// Libre sensor id
    var libreSensorUID: Data? {
        get {
            if let data = object(forKey: Key.libreSensorUID.rawValue) as? Data {
                return data
            } else {
                return nil
            }
        }
        set {
            set(newValue, forKey: Key.libreSensorUID.rawValue)
        }
    }

    /// Libre librePatchInfo
    var librePatchInfo: Data? {
        get {
            if let data = object(forKey: Key.librePatchInfo.rawValue) as? Data {
                return data
            } else {
                return nil
            }
        }
        set {
            set(newValue, forKey: Key.librePatchInfo.rawValue)
        }
    }

    /// in case an NFC scan fails, this value will be set to true.
    /// bluetoothPeripheralViewController will observe this value and if it becomes set to true, it should disconnect the transmitter and offer to scan again
    @objc dynamic var nfcScanFailed: Bool {
        get {
            return bool(forKey: Key.nfcScanFailed.rawValue)
        }
        set {
            set(newValue, forKey: Key.nfcScanFailed.rawValue)
        }
    }

    /// in case an NFC completes successfuly, this value will be set to true.
    /// bluetoothPeripheralViewController will observe this value and if it becomes set to true, it will advise the user and launch BLE scanning from the superclass
    @objc dynamic var nfcScanSuccessful: Bool {
        get {
            return bool(forKey: Key.nfcScanSuccessful.rawValue)
        }
        set {
            set(newValue, forKey: Key.nfcScanSuccessful.rawValue)
        }
    }

    #if os(iOS)

    /// in case the user disconnects a transmitter with integrated sensor (e.g. Libre 2), this value will be set to true.
    /// RootViewController will observe this value and if it becomes set to true, it will stop the active sensor session
    @objc dynamic var stopActiveSensor: Bool {
        get {
            return bool(forKey: Key.stopActiveSensor.rawValue)
        }
        set {
            set(newValue, forKey: Key.stopActiveSensor.rawValue)
        }
    }


    // MARK: - Heartbeat

    /// timestamp of last successful connection to follower service
    @objc dynamic var timeStampOfLastHeartBeat: Date? {
        get {
            return object(forKey: Key.timeStampOfLastHeartBeat.rawValue) as? Date
        }
        set {
            set(newValue, forKey: Key.timeStampOfLastHeartBeat.rawValue)
        }
    }

    /// how many seconds should be considered as the maximum since the last heartbeat before we show a warning/error?
    var secondsUntilHeartBeatDisconnectWarning: Double? {
        get {
            return double(forKey: Key.secondsUntilHeartBeatDisconnectWarning.rawValue)
        }
        set {
            set(newValue, forKey: Key.secondsUntilHeartBeatDisconnectWarning.rawValue)
        }
    }

    // MARK: - Snooze

    /// used by the observer in RVC to update the UI for the snooze status
    @objc dynamic var updateSnoozeStatus: Bool {
        get {
            return bool(forKey: Key.updateSnoozeStatus.rawValue)
        }
        set {
            set(newValue, forKey: Key.updateSnoozeStatus.rawValue)
        }
    }

    /// Defaults to false when absent and is set after the temporary snooze-period migration succeeds.
    var didMigrateAlertSnoozePeriodsToReducedOptions: Bool {
        get {
            return bool(forKey: Key.didMigrateAlertSnoozePeriodsToReducedOptions.rawValue)
        }
        set {
            set(newValue, forKey: Key.didMigrateAlertSnoozePeriodsToReducedOptions.rawValue)
        }
    }
    #endif
}
