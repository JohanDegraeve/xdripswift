import AudioToolbox
import Foundation
import CoreData
import os
import UserNotifications
import SwiftUI

/// Notification operations used by alerts and their tests.
protocol AlertNotificationScheduling: AnyObject {
    func add(_ request: UNNotificationRequest, withCompletionHandler completionHandler: (@Sendable (Error?) -> Void)?)
    func removeDeliveredNotifications(withIdentifiers identifiers: [String])
    func removePendingNotificationRequests(withIdentifiers identifiers: [String])
}

extension UNUserNotificationCenter: AlertNotificationScheduling {}

/// has a function to check if an alert needs to be raised, and also raised the alert notification if needed.
///
/// has all the logic but should be not or almost not aware of the kind of alerts that exists. The logic that is different per type of alert is defined in type AlertKind.
public class AlertManager: NSObject {
    // MARK: - private properties
  
    /// snoozeActionIdentifier for alert notification
    private let snoozeActionIdentifier = "snoozeActionIdentifier"
    
    /// snoozeCategoryIdentifier for alert notification
    private let snoozeCategoryIdentifier = "snoozeCategoryIdentifier"

    /// Keeps Snooze and dismissal handling without invoking the chart content extension.
    private let textOnlySnoozeCategoryIdentifier = "textOnlySnoozeCategoryIdentifier"

    /// Category used when an alert has no Snooze button but dismissal still needs to be observed.
    private let dismissCategoryIdentifier = "dismissCategoryIdentifier"
    
    /// for logging
    private var log = OSLog(subsystem: ConstantsLog.subSystem, category: ConstantsLog.categoryAlertManager)
    
    /// BgReadings instance
    private let bgReadingsAccessor: BgReadingsAccessor
    
    /// Calibrations instance
    private let calibrationsAccessor: CalibrationsAccessor
    
    /// Sensors instance
    private let sensorsAccessor: SensorsAccessor

    /// Provides the active saved Dexcom device's hardware start date. Battery-alert settling must
    /// remain tied to that exact device rather than the global cached battery value alone.
    private let blePeripheralAccessor: BLEPeripheralAccessor
    
    /// for getting alertTypes from coredata
    private var alertTypesAccessor: AlertTypesAccessor
    
    /// for getting alertEntries from coredata
    private var alertEntriesAccessor: AlertEntriesAccessor
    
    /// playSound instance
    private var soundPlayer: SoundPlayer?

    static let playbackCycleKey = "alarmPlaybackCycle"

    private struct AlarmPlayback {
        let kind: AlertKind
        let cycleID: String
        let alertType: AlertType
        let entry: AlertEntry?
        let repeats: Bool
    }

    private var activeAlarm: AlarmPlayback?
    private var alarmConfigurationObserver: NSObjectProtocol?

    /// Rings alarms as Apple alarms. nil leaves every alarm to the app's own sound.
    private let appleAlarmManager: AppleAlarmManager?

    var protectedAlarmNotificationIdentifier: String? {
        guard let activeAlarm, activeAlarm.repeats else { return nil }
        return activeAlarm.kind.notificationIdentifier()
    }

    /// snooze parameters
    private var snoozeParameters = [SnoozeParameters]()
    
    /// helper array with all alert notification identifiers
    private var alertNotificationIdentifers = [String]()
    
    /// permanent reference to notificationcenter
    private let uNUserNotificationCenter: AlertNotificationScheduling

    /// Last immediate Not Looping notification created during this app run.
    /// This throttles repeats without marking the alert as user-snoozed.
    private var notLoopingLastNotificationDate: Date?
    
    // coredataManager instance
    private var coreDataManager: CoreDataManager
    
    /// constant for key in ApplicationManager.shared.addClosureToRunWhenAppWillEnterForeground - for closure that will stop playing sound
    private let applicationManagerKeyStopPlayingSound = "AlertManager-stopplayingsound"
    
    // MARK: - initializer
    
    init(coreDataManager: CoreDataManager, soundPlayer: SoundPlayer?, notificationCenter: AlertNotificationScheduling = UNUserNotificationCenter.current(), appleAlarmManager: AppleAlarmManager? = nil) {
        // initialize properties
        self.bgReadingsAccessor = BgReadingsAccessor(coreDataManager: coreDataManager)
        self.alertTypesAccessor = AlertTypesAccessor(coreDataManager: coreDataManager)
        self.alertEntriesAccessor = AlertEntriesAccessor(coreDataManager: coreDataManager)
        self.calibrationsAccessor = CalibrationsAccessor(coreDataManager: coreDataManager)
        self.sensorsAccessor = SensorsAccessor(coreDataManager: coreDataManager)
        self.blePeripheralAccessor = BLEPeripheralAccessor(coreDataManager: coreDataManager)
        self.soundPlayer = soundPlayer
        self.uNUserNotificationCenter = notificationCenter
        self.appleAlarmManager = appleAlarmManager
        self.coreDataManager = coreDataManager
        
        // call super.init
        super.init()
        
        // initialize snoozeparameters
        self.snoozeParameters = SnoozeParametersAccessor(coreDataManager: coreDataManager).getSnoozeParameters()
        
        //  initialize array of alertNotifications
        initAlertNotificationIdentiferArray()
        
        // need to set the alert notification categories, get the existing categories first, call setAlertNotificationCategories in competionhandler
        UNUserNotificationCenter.current().getNotificationCategories(completionHandler: setAlertNotificationCategories(_:))
        
        // Opening the app acknowledges any sound still playing.
        ApplicationManager.shared.addClosureToRunWhenAppWillEnterForeground(key: applicationManagerKeyStopPlayingSound, closure: { [weak self] in
            self?.stopAlarmSound()
            self?.withAppleAlarms { $0.silence() }
        })

        // Saved settings can disable a repeating alarm between reading checks.
        alarmConfigurationObserver = NotificationCenter.default.addObserver(forName: .NSManagedObjectContextDidSave, object: coreDataManager.mainManagedObjectContext, queue: .main) { [weak self] notification in
            guard let self, let active = self.activeAlarm, active.repeats else { return }
            let changed = [NSUpdatedObjectsKey, NSDeletedObjectsKey].flatMap {
                (notification.userInfo?[$0] as? Set<NSManagedObject>) ?? []
            }
            if changed.contains(where: { $0 === active.alertType || $0 === active.entry }) {
                self.validateRepeatingAlarm()
            }
        }
        
        // add observer for changes in UserDefaults
        addObservers()
    }
    
    // MARK: - public functions
    
    /// check all alerts and fire if needed
    /// - parameters:
    ///     - maxAgeOfLastBgReadingInSeconds : for master mode max 1 minute should be ok, but for follower mode it could be interesting to take a higher value
    /// - returns:
    ///     - if true then an immediate notification is created (immediate being not a future planned, like missed reading), which contains the bg reading in the text - so there's no need to create an additional notificationwith the text in it
    public func checkAlerts(maxAgeOfLastBgReadingInSeconds: Double) -> Bool {
        // Keep the repeating alarm available for snoozing from its notification.
        validateRepeatingAlarm()
        uNUserNotificationCenter.removeDeliveredNotifications(withIdentifiers: alertNotificationIdentifers.filter { $0 != protectedAlarmNotificationIdentifier })
        
        // Do not return early for Snooze All. Each enabled alert must still evaluate its condition so
        // the consumer log can explain that a real alarm condition was suppressed by the snooze.
        if let snoozeAllAlertsUntilDate = UserDefaults.standard.snoozeAllAlertsUntilDate, snoozeAllAlertsUntilDate > Date() {
            // Snooze All still cancels pending alerts, even when the latest reading is stale.
            removePendingAlertsPreservingPlayback()
            trace("in checkAlerts, skipping as Snooze All is enabled for the next %{public}@", log: log, category: ConstantsLog.categoryAlertManager, type: .info, snoozeAllAlertsUntilDate.daysAndHoursRemaining())
        }
        
        /// this is the return value
        var immediateNotificationCreated = false
        
        // get last bgreading, ignore sensor, because it must also work for follower mode
        let latestBgReadings = bgReadingsAccessor.get2LatestBgReadings(minimumTimeIntervalInMinutes: 4.0)
        
        // get latest calibration
        var lastCalibration: Calibration?
        if let latestSensor = sensorsAccessor.fetchActiveSensor() {
            lastCalibration = calibrationsAccessor.lastCalibrationForActiveSensor(withActivesensor: latestSensor)
        }
        
        // get transmitterBatteryInfo
        let transmitterBatteryInfo = UserDefaults.standard.transmitterBatteryInfo
        
        // all alerts will only be created if there's a reading, less than maxAgeOfLastBgReadingInSeconds seconds old
        if latestBgReadings.count > 0 {
            let lastBgReading = latestBgReadings[0]

            if abs(lastBgReading.timeStamp.timeIntervalSinceNow) < maxAgeOfLastBgReadingInSeconds {
                // Only clear pending alerts when we can rebuild them from a fresh reading.
                // Otherwise a stale reading would cancel the planned missed reading alert, including its snooze.
                removePendingAlertsPreservingPlayback()

                // reading is maxAgeOfLastBgReadingInSeconds seconds old, let's check the alerts
                // need to call checkAlert
                
                // if latestBgReadings[1] exists then assign it to lastButOneBgReading
                var lastButOneBgReading: BgReading?
                if latestBgReadings.count > 1 {
                    lastButOneBgReading = latestBgReadings[1]
                }

                // alerts are checked in order of importance - there should be only one alert raised, except missed reading alert which will always be checked.
                
                // create helper to check and fire alerts
                let checkAlertAndFireHelper = { (_ alertKind: AlertKind) -> Bool in self.checkAlertAndFire(alertKind: alertKind, lastBgReading: lastBgReading, lastButOneBgReading: lastButOneBgReading, lastCalibration: lastCalibration, transmitterBatteryInfo: transmitterBatteryInfo) }
                
                // Specify the order in which alerts should be checked and group those with related snoozes.
                var alertGroupsByPreference: [[AlertKind]] = [[.fastdrop], [.verylow, .low], [.fastrise], [.veryhigh, .high], [.calibration]]

                // Select exactly one persisted battery configuration from the received payload.
                // The firing path therefore reads the G7 value from the G7 AlertEntry, the G5 value
                // from the G5 AlertEntry, and a percentage only from the generic AlertEntry. Do not
                // use the configured transmitter type here: a device change can temporarily leave
                // that selection and the last received battery packet out of sync.
                if let batteryAlertKind = AlertKind.batteryAlertKind(for: transmitterBatteryInfo) {
                    alertGroupsByPreference.append([batteryAlertKind])
                }

                alertGroupsByPreference.append([.phonebatterylow])
                
                // only raise first alert group that's been tripped
                // check the result to see if it's an alert kind that creates an immediate notification that contains the reading value
                if let result = alertGroupsByPreference.first(where: { (alertGroup: [AlertKind]) -> Bool in
                    checkAlertGroupAndFire(alertGroup, checkAlertAndFireHelper)
                }) {
                    // in this check were assuming that if there's one alertKind in a group that creates an immediate notification, then also the other(s) do(es)
                    for alertKind in result {
                        if alertKind.createsImmediateNotificationWithBGReading() {
                            immediateNotificationCreated = true
                        }
                    }
                }
                    
                // the missed reading alert will be a future planned alert
                _ = checkAlertAndFireHelper(.missedreading)
                
            } else {
                trace("in checkAlerts, latestBgReadings is older than %{public}@ seconds", log: log, category: ConstantsLog.categoryAlertManager, type: .info, maxAgeOfLastBgReadingInSeconds.description)
            }
        } else {
            trace("in checkAlerts, latestBgReadings.count == 0", log: log, category: ConstantsLog.categoryAlertManager, type: .info)
        }
        
        return immediateNotificationCreated
    }

    /// Raises the only sensor-health event that belongs in the alarm system.
    ///
    /// A transmitter-reported terminal sensor or transmitter failure needs the user's normal Alerts
    /// screen controls and assigned Alert Type. Calculated noise, flatline and temporary transmitter
    /// issues do not enter this class. They remain sensor-health episodes presented by Home.
    ///
    /// This method creates one notification and applies the configured sound and vibration. It does
    /// not create an alarm cycle, repeat schedule, snooze action or Snooze All state.
    func raiseOneOffSensorFailureAlarm(_ issue: SensorHealthIssue) {
        let alertKind = AlertKind.sensorTransmitterFailure
        let (alertEntry, _) = alertEntriesAccessor.getCurrentAndNextAlertEntry(
            forAlertKind: alertKind,
            forWhen: Date(),
            alertTypesAccessor: alertTypesAccessor
        )

        guard !alertEntry.isDisabled, alertEntry.alertType.enabled else {
            trace(
                "sensor/transmitter failure alarm is disabled",
                log: log,
                category: ConstantsLog.categoryAlertManager,
                type: .info,
                // The sensor-health episode is logged separately with its precise transmitter
                // reason. This second row explains why no configured alarm was delivered.
                troubleshooting: .standard(.alert(
                    kindRawValue: alertKind.rawValue,
                    activity: .disabled
                ))
            )
            return
        }

        let content = UNMutableNotificationContent()
        content.title = issue.title
        content.body = issue.guidance
        content.interruptionLevel = .active
        content.threadIdentifier = "sensorHealth"
        content.userInfo = [
            SensorHealthIssueManager.notificationIsTerminalUserInfoKey: true
        ]

        applyImmediatePresentation(from: alertEntry.alertType, to: content)

        let request = UNNotificationRequest(
            identifier: SensorHealthIssueManager.notificationIdentifierPrefix + issue.id,
            content: content,
            trigger: nil
        )

        uNUserNotificationCenter.add(request) { [weak self] error in
            guard let error else {
                if let self {
                    trace(
                        "raised one-off sensor failure alarm",
                        log: self.log,
                        category: ConstantsLog.categoryAlertManager,
                        type: .info,
                        troubleshooting: .standard(.alert(kindRawValue: AlertKind.sensorTransmitterFailure.rawValue, activity: .raised))
                    )
                }
                return
            }

            guard let self else { return }
            trace(
                "unable to raise one-off sensor failure alarm: %{public}@",
                log: self.log,
                category: ConstantsLog.categoryAlertManager,
                type: .error,
                error.localizedDescription
            )
        }

        if alertEntry.alertType.vibrate {
            AudioServicesPlaySystemSound(kSystemSoundID_Vibrate)
        }
    }

    /// Stops and clears a one-off terminal failure alarm when its notification is opened.
    ///
    /// This performs the same immediate sound cleanup as a conventional alarm response without
    /// creating a snooze picker. Removing both notification states also prevents a delivered or
    /// not-yet-delivered copy from remaining after the app opens.
    func clearOneOffSensorFailureAlarm(notificationIdentifier: String) {
        stopAlarmSound(alertKind: .sensorTransmitterFailure)
        uNUserNotificationCenter.removePendingNotificationRequests(withIdentifiers: [notificationIdentifier])
        uNUserNotificationCenter.removeDeliveredNotifications(withIdentifiers: [notificationIdentifier])
    }

    /// Applies sound behavior from an Alert Type without adding a snooze notification category.
    /// Terminal failures are episode-deduplicated and never repeat or join Snooze All.
    private func applyImmediatePresentation(from alertType: AlertType, to content: UNMutableNotificationContent) {
        presentImmediateSound(alertKind: .sensorTransmitterFailure, alertType: alertType, entry: nil, soundFileName: resolvedSoundFileName(for: alertType), content: content)
    }

    /// Resolves the user-facing Alarm Type sound name to its bundled sound file.
    /// Nil means the default iOS sound and an empty string means no sound.
    func resolvedSoundFileName(for alertType: AlertType) -> String? {
        guard let configuredName = alertType.soundname else { return nil }
        guard !configuredName.isEmpty else { return "" }

        for sound in ConstantsSounds.allCases {
            let components = sound.rawValue.split(separator: "/", maxSplits: 1).map(String.init)
            if components.count == 2, components[0] == configuredName {
                return components[1]
            }
        }

        return "xdripalert.aif"
    }

    /// Check the OS-AID loop-cycle alarm using the latest Nightscout device-status snapshot.
    /// The alarm is only allowed to fire when device-status data itself is fresh.
    func checkNotLoopingAlert(deviceStatus: NotLoopingDeviceStatus?) -> Bool {
        let deviceStatus = deviceStatus?.sanitizingFutureDates()

        guard UserDefaults.standard.dataFlowPolicy.showsAIDData,
              let deviceStatus
        else {
            trace("in checkNotLoopingAlert, skipping because OS-AID status import is disabled or device status is unavailable", log: log, category: ConstantsLog.categoryAlertManager, type: .info)
            clearNotLoopingNotifications()
            resetNotLoopingNotificationThrottle()
            return false
        }

        if let snoozeAllAlertsUntilDate = UserDefaults.standard.snoozeAllAlertsUntilDate, snoozeAllAlertsUntilDate > Date() {
            trace("in checkNotLoopingAlert, skipping because Snooze All is enabled for the next %{public}@", log: log, category: ConstantsLog.categoryAlertManager, type: .info, snoozeAllAlertsUntilDate.daysAndHoursRemaining())
            clearNotLoopingNotifications()
            return false
        }

        let (currentAlertEntry, _) = alertEntriesAccessor.getCurrentAndNextAlertEntry(forAlertKind: .notlooping, forWhen: Date(), alertTypesAccessor: alertTypesAccessor)
        let alertValue = Int(currentAlertEntry.value)
        let threshold = TimeInterval(Double(alertValue) * 60.0)

        trace("in checkNotLoopingAlert, threshold = %{public}@ minutes, last device status check = %{public}@, last loop date = %{public}@", log: log, category: ConstantsLog.categoryAlertManager, type: .info, alertValue.description, deviceStatus.lastCheckedDate.description, deviceStatus.lastLoopDate.description)

        guard !currentAlertEntry.isDisabled,
              currentAlertEntry.alertType.enabled,
              deviceStatus.lastCheckedDate > Date().addingTimeInterval(-threshold),
              deviceStatus.createdAt > Date().addingTimeInterval(-threshold)
        else {
            trace("in checkNotLoopingAlert, skipping because alert is disabled, alert type is disabled, or the downloaded device status is stale", log: log, category: ConstantsLog.categoryAlertManager, type: .info)
            clearNotLoopingNotifications()
            resetNotLoopingNotificationThrottle()
            return false
        }

        let loopIsStale = deviceStatus.lastLoopDate == .distantPast || Date().timeIntervalSince(deviceStatus.lastLoopDate) >= threshold
        guard loopIsStale else {
            trace("in checkNotLoopingAlert, skipping because the latest loop date is still inside the threshold", log: log, category: ConstantsLog.categoryAlertManager, type: .info)
            clearNotLoopingNotifications()
            resetNotLoopingNotificationThrottle()
            return false
        }

        guard notLoopingNotificationThrottleHasExpired() else {
            trace("in checkNotLoopingAlert, skipping because the in-memory repeat throttle has not expired", log: log, category: ConstantsLog.categoryAlertManager, type: .info)
            return false
        }

        clearNotLoopingNotifications()
        let notificationCreated = checkAlertAndFire(alertKind: .notlooping, lastBgReading: nil, lastButOneBgReading: nil, lastCalibration: nil, transmitterBatteryInfo: nil, deviceStatus: deviceStatus)
        if notificationCreated {
            notLoopingLastNotificationDate = Date()
        } else {
            trace("in checkNotLoopingAlert, shared alert path did not create a notification", log: log, category: ConstantsLog.categoryAlertManager, type: .info)
        }

        return notificationCreated
    }
    
    /// Function to be called that receives the notification actions. Will handle the response. - called when user clicks a notification
    ///
    /// this function looks very similar to the function with the same name defined in  UNUserNotificationCenterDelegate, difference is that it returns an optional instance of PickerViewData. This will have the snooze data, ie title, actionHandler, cancelHandler, list of values, etc.  Goal is not to have UI related stuff in AlertManager class. it's the caller that needs to decide how to present the data
    /// - returns:
    ///     - PickerViewData : contains data that user needs to pick from, nil means nothing to pick from
    public func userNotificationCenter(_ center: UNUserNotificationCenter, didReceive response: UNNotificationResponse) -> PickerViewData? {
        // declare returnValue
        var returnValue: PickerViewData?
        
        // loop through alertKinds to find matching notificationIdentifier
        loop: for alertKind in AlertKind.allCases {
            if response.notification.request.identifier == alertKind.notificationIdentifier() {
                // user clicked an alert notification, time to stop playing if play
                stopAlarmSound(alertKind: alertKind, content: response.notification.request.content)
                
                switch response.actionIdentifier {
                case snoozeActionIdentifier:

                    // get the appicable alertEntry so we can find the alertType and default snooze value
                    let (currentAlertEntry, _) = alertEntriesAccessor.getCurrentAndNextAlertEntry(forAlertKind: alertKind, forWhen: Date(), alertTypesAccessor: alertTypesAccessor)
                    
                    trace("in userNotificationCenter, received actionIdentifier : snoozeActionIdentifier, snoozing alert %{public}@ for %{public}@ minutes (3)", log: log, category: ConstantsLog.categoryAlertManager, type: .info, alertKind.descriptionForLogging(), Int(currentAlertEntry.alertType.snoozeperiod).description)
                    
                    snooze(alertKind: alertKind, snoozePeriodInMinutes: Int(currentAlertEntry.alertType.snoozeperiod), response: response)
                    
                    // save changes in coredata
                    coreDataManager.saveChanges()
                    
                case UNNotificationDefaultActionIdentifier:
                    
                    trace("in userNotificationCenter, received actionIdentifier : UNNotificationDefaultActionIdentifier (user clicked the notification which opens the app, but not the snooze action in this notification)", log: log, category: ConstantsLog.categoryAlertManager, type: .info)

                    // create pickerViewData for the alertKind for which alert went off, and return it to the caller who in turn needs to allow the user to select a snoozeperiod
                    returnValue = createPickerViewData(forAlertKind: alertKind, content: response.notification.request.content, actionHandler: nil, cancelHandler: nil)

                case UNNotificationDismissActionIdentifier:
                    trace(
                        "in userNotificationCenter, received actionIdentifier : UNNotificationDismissActionIdentifier for alert %{public}@",
                        log: log,
                        category: ConstantsLog.categoryAlertManager,
                        type: .info,
                        troubleshooting: .standard(.alert(kindRawValue: alertKind.rawValue, activity: .notificationDismissed)),
                        alertKind.descriptionForLogging()
                    )
                    
                    // user is swiping away the notification without opening the app, and not choosing the snooze option even if there would be an option to snooze
                    // if it's a reading alert (low, high, ...) then it will go off again in 5 minutes
                    // if it's a missed reading alert, let's replan it in 5 minutes
                    if alertKind == .missedreading {
                        snooze(alertKind: .missedreading, snoozePeriodInMinutes: 5, response: response)
                        // save changes in coredata
                        coreDataManager.saveChanges()
                    }

                default:
                    
                    trace("in userNotificationCenter, received actionIdentifier %{public}@", log: log, category: ConstantsLog.categoryAlertManager, type: .info, response.actionIdentifier)
                }
                
                break loop
            }
        }
        
        return returnValue
    }
    
    /// get the snoozeParameter for the alertKind
    public func getSnoozeParameters(alertKind: AlertKind) -> SnoozeParameters {
        return snoozeParameters[alertKind.rawValue]
    }
    
    /// check if any alerts are currently snoozed and return the correct status
    public func snoozeStatus() -> AlertSnoozeStatus {
        // set the default value to inactive. We'll then only override it as necessary
        var snoozeStatus: AlertSnoozeStatus = .inactive
        
        if let snoozeAllAlertsUntilDate = UserDefaults.standard.snoozeAllAlertsUntilDate, snoozeAllAlertsUntilDate > Date() {
            return .allSnoozed
        }
        
        // loop through the alertKinds so that we can define if an urgent alert is snoozed, if just a non-urgent one, or none at all.
        // this is used to update the root view controller snooze icon
        for alertKind in AlertKind.allCases {
            switch alertKind.alertUrgencyType() {
            case .urgent:
                if snoozeParameters[alertKind.rawValue].getSnoozeValue().isSnoozed {
                    snoozeStatus = .urgent
                }
            default:
                // only overwrite with non-urgent if urgent hasn't already been assigned
                if snoozeStatus != .urgent && snoozeParameters[alertKind.rawValue].getSnoozeValue().isSnoozed {
                    snoozeStatus = .notUrgent
                }
            }
        }
        
        return snoozeStatus
    }

    /// Function to be called that receives the notification actions. Will handle the response. completionHandler will not necessarily be called. Only if the identifier (response.notification.request.identifier) is one of the alert notification identifers, then it will handle the response and also call completionhandler.
    /// called when notification created while app is in foreground
    ///
    /// this function looks very similar to the UNUserNotificationCenterDelegate function, difference is that it returns an optional instance of PickerViewData. This will have the snooze data, ie title, actionHandler, cancelHandler, list of values, etc.  Goal is not to have UI related stuff in AlertManager class. it's the caller that needs to decide how to present the data
    /// - returns:
    ///     - PickerViewData : contains data that user needs to pick from, nil means nothing to pick from
    public func userNotificationCenter(_ center: UNUserNotificationCenter, willPresent notification: UNNotification, withCompletionHandler completionHandler: @escaping (UNNotificationPresentationOptions) -> Void) -> PickerViewData? {
        // declare returnValue
        var returnValue: PickerViewData?
        
        /// check if it's for one of the alert notification
        loop: for alertKind in AlertKind.allCases {
            if alertKind.notificationIdentifier() == notification.request.identifier {
                // it is possible to play the sound, show the content and/or set the badge counter as explained here https://developer.apple.com/documentation/usernotifications/unnotificationpresentationoptions
                // none of them seems useful here
                completionHandler([])
                
                // create pickerViewData for the alertKind for which alert went off, and return it to the caller who in turn needs to allow the user to select a snoozeperiod
                returnValue = createPickerViewData(forAlertKind: alertKind, content: notification.request.content, actionHandler: nil, cancelHandler: nil)
            }
        }
        return returnValue
    }
    
    /// to unSnooze an already snoozed alert
    public func unSnooze(alertKind: AlertKind) {
        // unsnooze
        getSnoozeParameters(alertKind: alertKind).unSnooze()
        
        // save changes in coredata
        coreDataManager.saveChanges()

        // Clearing the saved snooze must also bring the planned missed reading alert forward.
        if alertKind == .missedreading {
            rescheduleMissedReadingAlert()
        }
    }
    
    /// creates PickerViewData which allows user to snooze an alert.
    /// - parameters:
    ///     - alertKind : alertKind for which PickerViewData should be created
    ///     - content : possible this pickerViewData is requested after user clicked an alert notification, in that case content is the content of that notification. It allows to re-use the sound, delay, etc. If nil then this is used for presnooze
    ///     - actionHandler : optional closure to execute after user clicks the ok button, the snooze it'self will be done by the pickerViewData, can be used for example to change the contents of a cell
    ///     - cancelHandler : optional closure to execute after user clicks the cancel button.
    public func createPickerViewData(forAlertKind alertKind: AlertKind, content: UNNotificationContent?, actionHandler: (() -> Void)?, cancelHandler: (() -> Void)?) -> PickerViewData {
        // find the default snooze period, so we can set selectedRow in the pickerviewdata
        let defaultSnoozePeriodInMinutes = Int(alertEntriesAccessor.getCurrentAndNextAlertEntry(forAlertKind: alertKind, forWhen: Date(), alertTypesAccessor: alertTypesAccessor).currentAlertEntry.alertType.snoozeperiod)
        
        // An older snooze picker must not stop a newer alarm of the same kind.
        let pickerCycleID = content?.userInfo[Self.playbackCycleKey] as? String
            ?? (activeAlarm?.kind == alertKind ? activeAlarm?.cycleID : nil)
            ?? UUID().uuidString
        var defaultRow = 0
        for (index, _) in ConstantsAlerts.snoozeValueMinutes.enumerated() {
            if ConstantsAlerts.snoozeValueMinutes[index] > defaultSnoozePeriodInMinutes {
                break
            } else {
                defaultRow = index
            }
        }
        
        return PickerViewData(withMainTitle: alertKind.configurationTitle(), withSubTitle: Texts_Alerts.selectSnoozeTime, withData: ConstantsAlerts.snoozeValueStrings, selectedRow: defaultRow, withPriority: .high, actionButtonText: Texts_Alerts.snooze, cancelButtonText: Texts_Common.Cancel, isFullScreen: true,
                              onActionClick: {
                                  (snoozeIndex: Int) in
            
                                  // if sound is currently playing then stop it
                                  self.stopAlarmSound(alertKind: alertKind, cycleID: pickerCycleID)
            
                                  // get snooze period
                                  let snoozePeriod = ConstantsAlerts.snoozeValueMinutes[snoozeIndex]
            
                                  // snooze
                                  let troubleshootingActivity: TroubleshootingAlertActivity = content == nil
                                      ? .preSnoozed(minutes: snoozePeriod)
                                      : .snoozed(minutes: snoozePeriod)
                                  trace(
                                      "    snoozing alert '%{public}@' for %{public}@ minutes (1)",
                                      log: self.log,
                                      category: ConstantsLog.categoryAlertManager,
                                      type: .info,
                                      troubleshooting: .standard(.alert(kindRawValue: alertKind.rawValue, activity: troubleshootingActivity)),
                                      alertKind.descriptionForLogging(),
                                      snoozePeriod.description
                                  )
                                  self.getSnoozeParameters(alertKind: alertKind).snooze(snoozePeriodInMinutes: snoozePeriod)
            
                                  // save changes in coredata
                                  self.coreDataManager.saveChanges()
            
                                  // if it's a missed reading alert, then cancel any planned missed reading alerts and reschedule
                                  // if content is not nil, then it means a missed reading alert went off, the user clicked it, app opens, user clicks snooze, snoozing must be set
                                  // if content is nil, use the latest stored reading so the existing alert is replaced with the snoozed schedule.
                                  if alertKind == .missedreading {
                                      if let content = content {
                                          // schedule missed reading alert with same content
                                          self.scheduleMissedReadingAlert(snoozePeriodInMinutes: snoozePeriod, content: content)
                    
                                      } else {
                                          self.rescheduleMissedReadingAlert()
                                      }
                                  }
            
                                  // if actionHandler supplied by caller not nil, then execute it
                                  actionHandler?()
            
                              },
                              onCancelClick: {
                                  () in
            
                                  // if sound is currently playing then stop it
                                  self.stopAlarmSound(alertKind: alertKind, cycleID: pickerCycleID)
            
                                  // if cancelHandler supplied by caller not nil, then execute it
                                  cancelHandler?()
            
                              }, didSelectRowHandler: nil, largePresentationTitle: alertKind.largeSnoozeTitle())
    }
    
    /// Handles a button pressed on an Apple alarm.
    /// - returns:
    ///     - PickerViewData : the snooze periods to pick from after Snooze, nil after Stop
    func appleAlarmButtonPressed(_ button: AppleAlarmManager.Button, alertKind: AlertKind) -> PickerViewData? {
        switch button {
        case .snooze:
            return createPickerViewData(forAlertKind: alertKind, content: nil, actionHandler: nil, cancelHandler: nil)
        case .stop:
            // as when the notification is swiped away: a reading alert goes off again in 5 minutes,
            // and a missed reading alert is replanned in 5 minutes
            if alertKind == .missedreading {
                snooze(alertKind: .missedreading, snoozePeriodInMinutes: 5, response: nil)
            }
            return nil
        }
    }

    /// - if it's a missed reading alert, then reschedule with a delay of snoozePeriodInMinutes, also with a repeat every snoozePeriodInMinutes
    /// - other alerts are snoozed normal
    /// - parameters:
    ///     - alertKind
    ///     - snoozePeriodInMinutes
    ///     - response  the UNNotificationResponse received from iOS when user clicks the notification
    public func snooze(alertKind: AlertKind, snoozePeriodInMinutes: Int, response: UNNotificationResponse?) {
        stopAlarmSound(alertKind: alertKind, content: response?.notification.request.content)
        // A response means the user snoozed a notification that had already fired. Calls without a
        // response prepare the alert ahead of a possible condition, such as the short automatic
        // rise/drop suppression after calibration, and must be described as a pre-snooze.
        let troubleshootingActivity: TroubleshootingAlertActivity = response == nil
            ? .preSnoozed(minutes: snoozePeriodInMinutes)
            : .snoozed(minutes: snoozePeriodInMinutes)
        trace(
            "Applying alert snooze state for '%{public}@' for %{public}@ minutes",
            log: log,
            category: ConstantsLog.categoryAlertManager,
            type: .info,
            troubleshooting: .standard(.alert(kindRawValue: alertKind.rawValue, activity: troubleshootingActivity)),
            alertKind.descriptionForLogging(),
            snoozePeriodInMinutes.description
        )

        // Store the snooze for every alert kind so notification actions and the snooze screen use the same expiry.
        // Missed reading alerts also need this state when a new reading rebuilds their notification.
        getSnoozeParameters(alertKind: alertKind).snooze(snoozePeriodInMinutes: snoozePeriodInMinutes)
        coreDataManager.saveChanges()

        // if it's a missedreading alert, then reschedule the alert with a delay of snoozePeriodInMinutes, repeating, with same content
        if alertKind == .missedreading {
            if let response = response {
                scheduleMissedReadingAlert(snoozePeriodInMinutes: snoozePeriodInMinutes, content: response.notification.request.content)
            } else {
                rescheduleMissedReadingAlert()
            }
            
        } else {
            trace("Snoozing alert '%{public}@' for %{public}@ minutes (2)", log: log, category: ConstantsLog.categoryAlertManager, type: .info, alertKind.descriptionForLogging(), snoozePeriodInMinutes.description)
        }
    }
    
    /// - gets and returns an array of AlertKinds that are 'not Disabled' and returns them in the correct order for UI use
    /// - returns:
    ///     - array of AlertKind type
    public func enabledAlertKinds() -> [AlertKind] {
        let alertEntriesPerAlertKind: [[AlertEntry]] = alertEntriesAccessor.getAllEntriesPerAlertKind(alertTypesAccessor: alertTypesAccessor)
        var orderedEnabledKinds: [AlertKind] = []
        // Use the same active-family presentation order as Alarm Settings. Hidden battery family
        // configurations must not reappear as duplicate rows in the Snooze screen.
        for alertKind in AlertKind.visibleAlertKinds(for: UserDefaults.standard.cgmTransmitterType) {
            if alertKind.supportsSnooze(),
               alertKind.rawValue < alertEntriesPerAlertKind.count,
               let firstEntry = alertEntriesPerAlertKind[alertKind.rawValue].first,
               !firstEntry.isDisabled {
                orderedEnabledKinds.append(alertKind)
            }
        }
        return orderedEnabledKinds
    }

    // MARK: - overriden functions
    
    override public func observeValue(forKeyPath keyPath: String?, of object: Any?, change: [NSKeyValueChangeKey: Any]?, context: UnsafeMutableRawPointer?) {
        if let keyPath = keyPath {
            if let keyPathEnum = UserDefaults.Key(rawValue: keyPath) {
                switch keyPathEnum {
                case UserDefaults.Key.snoozeAllAlertsUntilDate:
                    if let until = UserDefaults.standard.snoozeAllAlertsUntilDate, until > Date() {
                        stopAlarmSound()
                        withAppleAlarms { $0.silence() }
                    }

                case UserDefaults.Key.missedReadingAlertChanged:
                    
                    // if missedReadingAlertChanged didn't change to true then no further processing
                    guard UserDefaults.standard.missedReadingAlertChanged else { return }
                    
                    // Apply the new settings to the pending notification too.
                    rescheduleMissedReadingAlert()

                    UserDefaults.standard.missedReadingAlertChanged = false

                case UserDefaults.Key.notLoopingAlertChanged:
                    guard UserDefaults.standard.notLoopingAlertChanged else { return }
                    stopAlarmSound(alertKind: .notlooping)

                    clearNotLoopingNotifications()
                    resetNotLoopingNotificationThrottle()

                    UserDefaults.standard.notLoopingAlertChanged = false

                case UserDefaults.Key.nightscoutEnabled, UserDefaults.Key.nightscoutFollowType:
                    stopAlarmSound(alertKind: .notlooping)
                    clearNotLoopingNotifications()
                    resetNotLoopingNotificationThrottle()
                    
                default:
                    break
                }
            }
        }
    }

    /// Runs `body` when the user has switched Apple Alarms on. Otherwise, and off the main thread where the
    /// Apple alarm manager cannot be reached, it is not run and alarms stay with the app's own sound.
    @discardableResult
    private func withAppleAlarms<T: Sendable>(_ body: @MainActor (AppleAlarmManager) -> T) -> T? {
        guard let appleAlarmManager, UserDefaults.standard.appleAlarmsEnabled, Thread.isMainThread else { return nil }
        return MainActor.assumeIsolated { body(appleAlarmManager) }
    }

    /// Keep independent reminders and the active repeating alarm when rebuilding pending alerts.
    private func removePendingAlertsPreservingPlayback() {
        let protected = protectedAlarmNotificationIdentifier
        let identifiers = alertNotificationIdentifers + [AlertKind.notlooping.notificationIdentifier()]
        uNUserNotificationCenter.removePendingNotificationRequests(withIdentifiers: identifiers.filter { $0 != protected })
        // Missed Reading is the only alarm planned ahead as an Apple alarm.
        withAppleAlarms { $0.remove(kind: .missedreading) }
    }

    /// Keep a repeating alarm audible unless an equally urgent or more urgent sound replaces it.
    func presentImmediateSound(alertKind: AlertKind, alertType: AlertType, entry: AlertEntry?, soundFileName: String?, content: UNMutableNotificationContent) {
        presentImmediateSound(alertKind: alertKind, alertType: alertType, entry: entry, soundFileName: soundFileName, content: content, cycleID: UUID().uuidString, asAppleAlarm: true)
    }

    /// `asAppleAlarm` is false when iOS did not set the Apple alarm, and the app then plays the sound itself under the same `cycleID`.
    private func presentImmediateSound(alertKind: AlertKind, alertType: AlertType, entry: AlertEntry?, soundFileName: String?, content: UNMutableNotificationContent, cycleID: String, asAppleAlarm: Bool) {
        guard soundFileName != "" else { return }
        if let active = activeAlarm, active.repeats {
            if active.kind == alertKind {
                soundPlayer?.retryInterruptedPlayback()
                return
            }
            guard alertKind.alertUrgencyType().rawValue <= active.kind.alertUrgencyType().rawValue else { return }
        }

        stopAlarmSound()
        guard alertType.overridemute else {
            content.sound = soundFileName.map { UNNotificationSound(named: UNNotificationSoundName($0)) } ?? .default
            return
        }
        guard let soundPlayer else { return }
        // The notification is sent before iOS answers about an Apple alarm, so it carries the cycle from the start.
        content.userInfo[Self.playbackCycleKey] = cycleID
        if asAppleAlarm {
            let rings = withAppleAlarms {
                $0.ring(kind: alertKind, title: content.title, soundFileName: soundFileName ?? "xdripalert.aif") { [weak self] in
                    self?.presentImmediateSound(alertKind: alertKind, alertType: alertType, entry: entry, soundFileName: soundFileName, content: content, cycleID: cycleID, asAppleAlarm: false)
                }
            }
            if rings == true { return }
        }
        let repeats = alertType.repeatSound && alertKind != .sensorTransmitterFailure
            && !alertKind.isSensorExpiryReminder && alertKind != .missedreading
        activeAlarm = AlarmPlayback(kind: alertKind, cycleID: cycleID, alertType: alertType, entry: entry, repeats: repeats)
        let repeatVibration: (() -> Void)? = alertType.vibrate ? { [weak alertType] in
            if alertType?.vibrate == true { AudioServicesPlaySystemSound(kSystemSoundID_Vibrate) }
        } : nil
        soundPlayer.playSound(soundFileName: soundFileName ?? "xdripalert.aif", repeatSound: repeats, repeatVibration: repeatVibration, minimumVolume: Float(UserDefaults.standard.alarmMinimumVolume) / 100) { [weak self] in
            guard let self, self.activeAlarm?.cycleID == cycleID else { return }
            self.activeAlarm = nil
        }
    }

    /// Ignore actions from notifications or pickers created for an older alarm.
    func stopAlarmSound(alertKind: AlertKind? = nil, cycleID: String? = nil, content: UNNotificationContent? = nil) {
        if let alertKind {
            // An Apple alarm rings without an active alarm here, so it is silenced first.
            withAppleAlarms { $0.silence(kind: alertKind) }
            guard let active = activeAlarm, active.kind == alertKind else { return }
            let expectedCycleID = cycleID ?? (content?.userInfo[Self.playbackCycleKey] as? String)
            if let expectedCycleID, expectedCycleID != active.cycleID { return }
            if content != nil && expectedCycleID == nil && active.repeats { return }
        }
        activeAlarm = nil
        soundPlayer?.stopPlaying()
    }

    /// Check saved settings and retry interrupted playback without changing the snooze.
    func validateRepeatingAlarm() {
        guard let active = activeAlarm, active.repeats else { return }
        let type = active.alertType
        if type.isDeleted || !type.enabled || !type.overridemute || !type.repeatSound || type.soundname == ""
            || active.entry?.isDeleted == true || active.entry?.isDisabled == true
            || (active.entry != nil && active.entry?.alertType !== type) {
            stopAlarmSound(alertKind: active.kind, cycleID: active.cycleID)
        } else {
            soundPlayer?.retryInterruptedPlayback()
        }
    }

    // MARK: - private helper functions
    
    /// Checks group of alerts - Not to be used for alerts with delay (ie missedreading)
    /// - parameters:
    ///     - alertGroup : array of AlertKind, function loops through alerts, as soon as one of them is snoozed, returns false. This is for example to allow that low alert goes off while very low is snoozed. In this case the array will be .verylow, .low  .verylow will be checked first
    ///     - checkAlertAndFireHelper : a function that will check the alert and if necessary fire (or plan it if for example missed reading alert)
    /// - returns:
    ///     - returns false early as soon as it finds a snoozed alert
    ///     - if no alert is snoozed, then returns true if as soon as one of the  alerts in the array is triggered
    private func checkAlertGroupAndFire(_ alertGroup: [AlertKind], _ checkAlertAndFireHelper: (_: AlertKind) -> Bool) -> Bool {
        for alertKind in alertGroup {
            // first check if the alert needs to fire, even if the alert would be snoozed, this will ensure logging.
            if checkAlertAndFireHelper(alertKind) { return true }
            
            if let remainingSeconds = getSnoozeParameters(alertKind: alertKind).getSnoozeValue().remainingSeconds {
                trace("in checkAlertGroupAndFire before calling getSnoozeValue for alert '%{public}@', remaining seconds = %{public}@", log: log, category: ConstantsLog.categoryAlertManager, type: .debug, alertKind.descriptionForLogging(), remainingSeconds.description)
            }
            
            // if alertKind is snoozed then we don't want to check the next alert (example if verylow is snoozed then don't check low)
            if getSnoozeParameters(alertKind: alertKind).getSnoozeValue().isSnoozed { return false }
        }
        
        return false
    }
    
    /// Recalculates the missed reading notification after its settings or saved snooze have changed.
    private func rescheduleMissedReadingAlert() {
        // Remove the previous schedule even if the alert is now disabled or no reading is available.
        uNUserNotificationCenter.removeDeliveredNotifications(withIdentifiers: [AlertKind.missedreading.notificationIdentifier()])
        uNUserNotificationCenter.removePendingNotificationRequests(withIdentifiers: [AlertKind.missedreading.notificationIdentifier()])
        withAppleAlarms { $0.remove(kind: .missedreading) }

        // Ignore sensor and age so pre-snooze and unsnooze also work while readings are missing.
        let latestBgReadings = bgReadingsAccessor.getLatestBgReadings(limit: 1, howOld: nil, forSensor: nil, ignoreRawData: true, ignoreCalculatedValue: false)
        if let lastBgReading = latestBgReadings.first {
            _ = checkAlertAndFire(alertKind: .missedreading, lastBgReading: lastBgReading, lastButOneBgReading: nil, lastCalibration: nil, transmitterBatteryInfo: nil)
        }
    }

    /// will
    /// - remove any pending missed reading alert
    /// - create a new one repeating, repeat time will be equal to delay of first alert (that's what iOS allows us to do)
    private func scheduleMissedReadingAlert(snoozePeriodInMinutes: Int, content: UNNotificationContent) {
        // Missed-reading alerts report missing data, so they do not need a generated trend image.
        // Keep snoozed alerts text-only too, including notifications created by an older build.
        guard let content = content.mutableCopy() as? UNMutableNotificationContent else { return }
        content.attachments = []
        if content.categoryIdentifier == snoozeCategoryIdentifier {
            content.categoryIdentifier = textOnlySnoozeCategoryIdentifier
        }

        // remove any planned missed reading alerts
        uNUserNotificationCenter.removePendingNotificationRequests(withIdentifiers: [AlertKind.missedreading.notificationIdentifier()])

        // The Apple alarm follows the notification to the end of the snooze.
        withAppleAlarms { appleAlarms in
            appleAlarms.remove(kind: .missedreading)
            let alertType = alertEntriesAccessor.getCurrentAndNextAlertEntry(forAlertKind: .missedreading, forWhen: Date(), alertTypesAccessor: alertTypesAccessor).currentAlertEntry.alertType
            let soundFileName = resolvedSoundFileName(for: alertType)
            if alertType.overridemute, soundFileName != "" {
                appleAlarms.plan(kind: .missedreading, title: content.title, soundFileName: soundFileName, afterSeconds: snoozePeriodInMinutes * 60)
            }
        }
        
        // replan missed reading alert, repeating with delay of snoozePeriodInMinutes
        let trigger = UNTimeIntervalNotificationTrigger(timeInterval: TimeInterval(Double(snoozePeriodInMinutes) * 60.0), repeats: true)
        
        // create the notificationrequest
        let notificationRequest = UNNotificationRequest(identifier: AlertKind.missedreading.notificationIdentifier(), content: content, trigger: trigger)
        
        // Add Request to User Notification Center
        uNUserNotificationCenter.add(notificationRequest) { error in
            if let error = error {
                trace("Unable to Add Notification Request %{public}@", log: self.log, category: ConstantsLog.categoryAlertManager, type: .error, error.localizedDescription)
            } else {
                trace("Scheduled missed reading alert with delay (and repeat) %{public}@ minutes", log: self.log, category: ConstantsLog.categoryAlertManager, type: .info, snoozePeriodInMinutes.description)
            }
        }
    }
    
    /// will check if the alert of type alertKind needs to be fired and also fires it, plays the sound, and if yes returns true, otherwise false
    private func checkAlertAndFire(alertKind: AlertKind, lastBgReading: BgReading?, lastButOneBgReading: BgReading?, lastCalibration: Calibration?, transmitterBatteryInfo: TransmitterBatteryInfo?, deviceStatus: NotLoopingDeviceStatus? = nil) -> Bool {
        /// This is only for missed reading alert. How many minutes between now and the moment the snooze expires (meaning when is it not snoozed anymore)
        ///
        /// will be initialized later
        var minimumDelayInSecondsToUse: Int?
        
        let isMgDl = UserDefaults.standard.bloodGlucoseUnitIsMgDl
        let snoozeValue = getSnoozeParameters(alertKind: alertKind).getSnoozeValue()
        let snoozeAllIsActive = UserDefaults.standard.snoozeAllAlertsUntilDate.map { $0 > Date() } ?? false
        var conditionIsSuppressedBySnooze = snoozeAllIsActive
        
        if let remainingSeconds = getSnoozeParameters(alertKind: alertKind).getSnoozeValue().remainingSeconds {
            // snoozed state is informational, not an actual alert. Moved to .debug
            trace("in checkAlertAndFire before calling getSnoozeValue for alert '%{public}@', remaining seconds = %{public}@", log: log, category: ConstantsLog.categoryAlertManager, type: .debug, alertKind.descriptionForLogging(), remainingSeconds.description)
        }

        // check if snoozed
        if snoozeValue.isSnoozed {
            // depending on alertKind, check if the alert is snoozed. For missedreading, behaviour for snoozed alert is different than for the other alerts
            switch alertKind {
            case .missedreading: // any alert type that would be configured with a delay
                if getSnoozeParameters(alertKind: alertKind).snoozePeriodInMinutes > 0, let snoozeTimeStamp = getSnoozeParameters(alertKind: alertKind).snoozeTimeStamp {
                    // Round up so rebuilding the notification cannot make it fire before snooze expiry.
                    minimumDelayInSecondsToUse = Int(ceil(Date(timeInterval: TimeInterval(Double(getSnoozeParameters(alertKind: alertKind).snoozePeriodInMinutes) * 60.0), since: snoozeTimeStamp).timeIntervalSinceNow))
                    trace("in checkAlertAndFire, minimumDelayInSecondsToUse = %{public}@", log: log, category: ConstantsLog.categoryAlertManager, type: .info, minimumDelayInSecondsToUse!.description)
                } // if snoozePeriodInMinutes or snoozeTimeStamp is nil (which shouldn't be the case) continue without taking into account the snooze status
                
            default:
                trace("in checkAlertAndFire, alert '%{public}@' is currently snoozed", log: log, category: ConstantsLog.categoryAlertManager, type: .info, alertKind.descriptionForLogging())
                conditionIsSuppressedBySnooze = true
            }
        }
        
        // get the applicable current and next alertType from core data
        let (currentAlertEntry, nextAlertEntry) = alertEntriesAccessor.getCurrentAndNextAlertEntry(forAlertKind: alertKind, forWhen: Date(), alertTypesAccessor: alertTypesAccessor)
        
        validateRepeatingAlarm()
        if activeAlarm?.kind == alertKind, activeAlarm?.repeats == true { return false }

        // first we'll check if the user has intentionally disabled the alert kind. If so, then just return without doing any more
        if currentAlertEntry.isDisabled {
            trace("in checkAlertAndFire, alert '%{public}@' is disabled", log: log, category: ConstantsLog.categoryAlertManager, type: .info, alertKind.descriptionForLogging())
            return false
        }
        
        // check if alert is required
        let (alertNeeded, alertBody, alertTitle, delayInSeconds) = alertKind.alertNeeded(currentAlertEntry: currentAlertEntry, nextAlertEntry: nextAlertEntry, lastBgReading: lastBgReading, lastButOneBgReading, lastCalibration: lastCalibration, transmitterBatteryInfo: transmitterBatteryInfo, deviceStatus: deviceStatus)

        // A low initial Voltage B is not trustworthy during the configured initial period of Dexcom
        // hardware life. G5/G6/ONE use the transmitter start date. G7/ONE+/Stelo use the sensor
        // start date. This gate affects only notification firing. The raw response remains available
        // to device details, Battery History, Loop metadata and Nightscout.
        if alertNeeded,
           let transmitterBatteryInfo = transmitterBatteryInfo,
           case .dexcom(let family, _, _, _, _, _) = transmitterBatteryInfo,
           DexcomBatteryAlertPolicy.shouldSuppress(
               alertKind: alertKind,
               hardwareStartDate: blePeripheralAccessor.activeDexcomBatteryStartDate(for: family)
            ) {
            trace(
                "alert '%{public}@' condition was met but the Dexcom battery is still within its initial %{public}@-hour settling period",
                log: log,
                category: ConstantsLog.categoryAlertManager,
                type: .info,
                alertKind.descriptionForLogging(),
                ConstantsAlerts.dexcomBatteryAlertSuppressionPeriodInHours.description
            )
            return false
        }

        if alertNeeded, conditionIsSuppressedBySnooze {
            trace(
                "alert '%{public}@' condition was met but the alert is snoozed",
                log: log,
                category: ConstantsLog.categoryAlertManager,
                type: .info,
                troubleshooting: .standard(.alert(kindRawValue: alertKind.rawValue, activity: .suppressedBySnooze)),
                alertKind.descriptionForLogging()
            )
            return false
        }
        
        // create a new property for delayInSeconds, if it's nil then set to 0 - because returnvalue might either be nil or 0, to be treated in the same way
        var delayInSecondsToUse = delayInSeconds == nil ? 0 : delayInSeconds!
        
        // if it's a delayed alert and if the alert is snoozed, then delay is either the momoment the alert expires, or the calculated delay, the maximu of the to values
        if let minimumDelayInSecondsToUse = minimumDelayInSecondsToUse {
            if minimumDelayInSecondsToUse > delayInSecondsToUse {
                // internal scheduling detail moved to debug
                trace("    increasing delayInSecondsToUse to %{public}@, because the alert is snoozed", log: log, category: ConstantsLog.categoryAlertManager, type: .debug, minimumDelayInSecondsToUse.description)
                delayInSecondsToUse = minimumDelayInSecondsToUse
            }
        }
        
        // A missed reading alert may already be overdue when it is unsnoozed or its settings change.
        // Keep it repeating, with the minimum 60-second interval allowed by iOS.
        if alertKind == .missedreading {
            delayInSecondsToUse = max(60, delayInSecondsToUse)
        }

        let alertMayFire = UserDefaults.standard.isMaster || (!UserDefaults.standard.isMaster && UserDefaults.standard.followerBackgroundKeepAliveType != .disabled)
        if alertNeeded && alertMayFire {
            // alert needs to be raised
            
            // the applicable alertentry
            var applicableAlertType = currentAlertEntry.alertType
            
            // if delayInSecondsToUse > 0, then possibly we need to use another alertType
            if delayInSecondsToUse > 0, let nextAlertEntry = nextAlertEntry {
                // if start of nextAlertEntry < start of currentAlertEntry, then ad 24 hours, because it means the nextAlertEntry is actually the one of the day after
                var nextAlertEntryStartValueToUse = nextAlertEntry.start
                if nextAlertEntry.start < currentAlertEntry.start {
                    nextAlertEntryStartValueToUse += nextAlertEntryStartValueToUse + 24 * 60
                }

                // check if current time + delayInSeconds falls within timezone of nextAlertEntry
                if Date().minutesSinceMidNightLocalTime() + delayInSecondsToUse / 60 > nextAlertEntryStartValueToUse {
                    applicableAlertType = nextAlertEntry.alertType
                }
            }

            // create the content for the alert notification, set body and text, category and also attachments and userInfo dict if available
            let content = UNMutableNotificationContent()
            
            // keep not looping minimal. Other alerts keep the shared prefix, title and value format
            if let alertTitle = alertTitle, let alertBody = alertBody {
                if alertKind == .notlooping {
                    content.title = alertTitle
                } else {
                    content.title = alertKind.alertUrgencyType().alertTitlePrefix + " " + alertTitle.uppercased() + " " + alertBody
                }
            }
            
            // Only glucose thresholds and rate-of-change alerts need glucose context.
            // Device, calibration and missing-data warnings remain text-only.
            let includesGlucose: Bool
            switch alertKind {
            case .verylow, .low, .high, .veryhigh, .fastdrop, .fastrise:
                includesGlucose = true
            case .missedreading, .calibration, .batterylow, .phonebatterylow, .notlooping,
                 .sensorTransmitterFailure, .dexcomG5BatteryLow, .dexcomG7BatteryLow, .sensorEndingSoon, .sensorExpectedExpiry:
                includesGlucose = false
            }

            // now let's start creating the custom content
            var alertNotificationDictionary = AlertNotificationDictionary()
            
            alertNotificationDictionary.alertTitle = alertKind.alertTitle().uppercased()
            alertNotificationDictionary.alertUrgencyTypeRawValue = alertKind.alertUrgencyType().rawValue
            
            // Supply glucose values and timestamps only to alerts that use the expanded chart.
            let hoursOfBgReadingsToSend: Double = ConstantsGlucoseChartSwiftUI.hoursToShowNotificationExpanded
            
            let bgReadings = includesGlucose ? bgReadingsAccessor.getLatestBgReadings(limit: nil, fromDate: Date().addingTimeInterval(-3600 * hoursOfBgReadingsToSend), forSensor: nil, ignoreRawData: true, ignoreCalculatedValue: false) : []
            
            if bgReadings.count > 0 {
                alertNotificationDictionary.isMgDl = isMgDl
                alertNotificationDictionary.slopeOrdinal = 0
                alertNotificationDictionary.deltaValueInUserUnit = 0
                alertNotificationDictionary.urgentLowLimitInMgDl = UserDefaults.standard.urgentLowMarkValue
                alertNotificationDictionary.lowLimitInMgDl = UserDefaults.standard.lowMarkValue
                alertNotificationDictionary.urgentHighLimitInMgDl = UserDefaults.standard.urgentHighMarkValue
                alertNotificationDictionary.highLimitInMgDl = UserDefaults.standard.highMarkValue
                
                // add delta and slope if available
                if bgReadings.count > 1 {
                    var previousValueInUserUnit = 0.0
                    var actualValueInUserUnit = 0.0
                    
                    previousValueInUserUnit = bgReadings[1].finalValue.mgDlToMmol(mgDl: isMgDl)
                    actualValueInUserUnit = bgReadings[0].finalValue.mgDlToMmol(mgDl: isMgDl)
                    
                    // if the values are in mmol/L, then round them to the nearest decimal point in order to get the same precision out of the next operation
                    if !isMgDl {
                        previousValueInUserUnit = (previousValueInUserUnit * 10).rounded() / 10
                        actualValueInUserUnit = (actualValueInUserUnit * 10).rounded() / 10
                    }
                    
                    alertNotificationDictionary.deltaValueInUserUnit = actualValueInUserUnit - previousValueInUserUnit
                    
                    alertNotificationDictionary.slopeOrdinal = bgReadings[0].slopeOrdinal()
                }
                
                // create a new array, append all data and then assign that to the dictionary
                var bgReadingValues: [Double] = []
                var bgReadingDatesAsDouble: [Double] = []
                
                for bgReading in bgReadings {
                    bgReadingValues.append(bgReading.finalValue)
                    bgReadingDatesAsDouble.append(bgReading.timeStamp.timeIntervalSince1970)
                }
                
                alertNotificationDictionary.bgReadingValues = bgReadingValues
                alertNotificationDictionary.bgReadingDatesAsDouble = bgReadingDatesAsDouble
            }
            
            // check that we can correctly serialize the dictionary data and if so, add it to the notification content
            if let userInfo = alertNotificationDictionary.asDictionary {
                content.userInfo = userInfo
            }
            
            // Render only for a glucose alert that will actually be submitted. A failed render
            // must omit the thumbnail rather than attach an image from an earlier reading.
            // Rendering is optional: never block a background caller waiting for the UI thread.
            if includesGlucose, !bgReadings.isEmpty, Thread.isMainThread {
                // Reuse the expanded-chart fetch, but retain the thumbnail's shorter history window.
                let thumbnailStart = Date().addingTimeInterval(-3600 * ConstantsGlucoseChartSwiftUI.hoursToShowNotificationThumbnailImage)
                let thumbnailReadings = bgReadings.filter { $0.timeStamp >= thumbnailStart }
                let chart = GlucoseChartView(glucoseChartType: .notificationImageThumbnail,
                    bgReadingValues: thumbnailReadings.map(\.finalValue), bgReadingDates: thumbnailReadings.map(\.timeStamp),
                    isMgDl: isMgDl, urgentLowLimitInMgDl: UserDefaults.standard.urgentLowMarkValue,
                    lowLimitInMgDl: UserDefaults.standard.lowMarkValue, highLimitInMgDl: UserDefaults.standard.highMarkValue,
                    urgentHighLimitInMgDl: UserDefaults.standard.urgentHighMarkValue, liveActivityType: .normal,
                    hoursToShowScalingHours: nil, glucoseCircleDiameterScalingHours: nil, overrideChartHeight: nil,
                    overrideChartWidth: nil, highContrast: nil)
                let imageData = thumbnailReadings.isEmpty ? nil : MainActor.assumeIsolated { ImageRenderer(content: chart).uiImage?.pngData() }
                if let imageData {
                    let thumbnailURL = URL.documentsDirectory.appendingPathComponent("\(ConstantsGlucoseChartSwiftUI.filenameNotificationThumbnailImage).png")
                    do {
                        try imageData.write(to: thumbnailURL)
                        content.attachments = [try UNNotificationAttachment(identifier: "thumbnail", url: thumbnailURL, options: [UNNotificationAttachmentOptionsThumbnailHiddenKey: false])]
                    } catch {
                        trace("in checkAlerts, failed to create notification thumbnail: %{public}@", log: log, category: ConstantsLog.categoryAlertManager, type: .error, error.localizedDescription)
                    }
                }
            }

            // Every alert category requests dismissal callbacks so an explicit swipe-away can enter
            // the Activity Log. Alerts configured for snooze additionally expose the Snooze action.
            content.categoryIdentifier = applicableAlertType.snooze
                ? (includesGlucose ? snoozeCategoryIdentifier : textOnlySnoozeCategoryIdentifier)
                : dismissCategoryIdentifier

            // The sound
            // depending on mute override off or on, the sound will either be added to the notification content, or will be played by code here respectively - except if delayInSecondsToUse > 0, in which case we must use the sound in the notification
            //
            // soundToSet is the sound that will be played,
            // if soundToSet is nil ==> then default sound must be used,
            // if soundToSet = "" , empty string ==> no sound needs to be played
            // Start with default sound
            var soundToSet: String?
            
            // if applicableAlertType.soundname is nil, then keep soundToSet nil, otherwise find the sound file name
            if let alertTypeSoundName = applicableAlertType.soundname {
                if alertTypeSoundName == "" {
                    // no sound to play
                    soundToSet = ""
                } else {
                    // a sound name has been found in the alertType different from empty string (ie a sound must be played and it's not the default iOS sound)
                    // need to find the corresponding sound file name in ConstantsSounds
                    // start by setting it to to xdripalert, because the soundname found in the alert type might not be found in the list of sounds stored in the resources (although that shouldn't happen)
                    soundToSet = "xdripalert.aif"
                    soundloop: for sound in ConstantsSounds.allCases {
                        // ConstantsSounds defines available sounds. Per case there a string which is the soundname as shown in the UI and the filename of the sound in the Resources folder, seperated by backslash
                        // get array of indexes, of location of "/"
                        let indexOfBackSlash = sound.rawValue.indexes(of: "/")
                        // define range to get the soundname (as shown in UI)
                        let soundNameRange = sound.rawValue.startIndex..<indexOfBackSlash[0]
                        // now get the soundName in a string
                        let soundName = String(sound.rawValue[soundNameRange])
                        // check if it matches the soundname in the alerttype
                        if soundName == alertTypeSoundName {
                            // get indexOfBackSlash[0] + 1 because we don't need to backslash
                            let indexOfBackSlashPlusOne = sound.rawValue.index(after: indexOfBackSlash[0])
                            // get the range of the filename where the sound is stored
                            let soundFileNameRange = indexOfBackSlashPlusOne..<sound.rawValue.endIndex
                            // now get the filename
                            soundToSet = String(sound.rawValue[soundFileNameRange])
                            break soundloop
                        }
                    }
                }
            }
            // now we have the name of the file that has the soundfilename, we'll use it later to assign it to the content
            
            // if soundToSet == nil, it means user selected the default iOS sound in the alert type, however we don't have the mp3, so if override mute is on and delayInSeconds = nil, then we need to be able to play the sound here with the soundplayer, so we set soundToSet to xdrip sound
            if soundToSet == nil && applicableAlertType.overridemute && delayInSecondsToUse == 0 {
                soundToSet = "xdripalert.aif"
            }
            
            if delayInSecondsToUse == 0 {
                presentImmediateSound(alertKind: alertKind, alertType: applicableAlertType, entry: currentAlertEntry, soundFileName: soundToSet, content: content)
            } else if let soundToSet {
                if !soundToSet.isEmpty {
                    content.sound = UNNotificationSound(named: UNNotificationSoundName(soundToSet))
                }
            } else {
                content.sound = UNNotificationSound(named: UNNotificationSoundName(""))
            }

            // A Missed Reading alarm that overrides mute is planned as an Apple alarm too, for the moment of its notification.
            if alertKind == .missedreading, delayInSecondsToUse > 0, applicableAlertType.overridemute, soundToSet != "" {
                withAppleAlarms { $0.plan(kind: .missedreading, title: content.title, soundFileName: soundToSet, afterSeconds: delayInSecondsToUse) }
            }

            // create the trigger, only for notifications with delay
            var trigger: UNTimeIntervalNotificationTrigger?
            if delayInSecondsToUse > 0 {
                // set repeats to true
                trigger = UNTimeIntervalNotificationTrigger(timeInterval: TimeInterval(Double(delayInSecondsToUse)), repeats: true)
            }
            
            // create the notificationrequest
            let notificationRequest = UNNotificationRequest(identifier: alertKind.notificationIdentifier(), content: content, trigger: trigger)
            
            // Add Request to User Notification Center
            uNUserNotificationCenter.add(notificationRequest) { error in
                if let error = error {
                    trace("Unable to Add Notification Request %{public}@", log: self.log, category: ConstantsLog.categoryAlertManager, type: .error, error.localizedDescription)
                    if !content.attachments.isEmpty {
                        content.attachments = []
                        let fallbackNotificationRequest = UNNotificationRequest(identifier: alertKind.notificationIdentifier(), content: content, trigger: notificationRequest.trigger)
                        self.uNUserNotificationCenter.add(fallbackNotificationRequest) { fallbackError in
                            if let fallbackError = fallbackError {
                                trace("Unable to Add Notification Request without attachment %{public}@", log: self.log, category: ConstantsLog.categoryAlertManager, type: .error, fallbackError.localizedDescription)
                            } else {
                                trace("in checkAlert, added notification request without attachment for alert '%{public}@'", log: self.log, category: ConstantsLog.categoryAlertManager, type: .info, alertKind.descriptionForLogging())
                            }
                        }
                    }
                } else {
                    trace("in checkAlert, added notification request for alert '%{public}@'", log: self.log, category: ConstantsLog.categoryAlertManager, type: .info, alertKind.descriptionForLogging())
                }
            }
            
            // snooze default period, to avoid that alert goes off every minute for Libre 2, except if it's a delayed alert (for delayed alerts it looks a bit risky to me)
            if delayInSecondsToUse == 0, alertKind != .notlooping {
                trace("in checkAlert, snoozing alert '%{public}@' for %{public}@ minutes", log: log, category: ConstantsLog.categoryAlertManager, type: .info, alertKind.descriptionForLogging(), ConstantsAlerts.defaultDelayBetweenAlertsOfSameKindInMinutes.description)
                
                getSnoozeParameters(alertKind: alertKind).snooze(snoozePeriodInMinutes: ConstantsAlerts.defaultDelayBetweenAlertsOfSameKindInMinutes)
            }
            
            // if vibrate required , and if delay is nil, then vibrate
            if delayInSecondsToUse == 0, currentAlertEntry.alertType.vibrate {
                AudioServicesPlaySystemSound(kSystemSoundID_Vibrate)
            }
            
            // log the result
            if delayInSecondsToUse == 0 {
                trace("in checkAlert, raising alert '%{public}@'", log: log, category: ConstantsLog.categoryAlertManager, type: .info, troubleshooting: .standard(.alert(kindRawValue: alertKind.rawValue, activity: .raised)), alertKind.descriptionForLogging())
            } else {
                let delayInMinutes = Int(round(Double(delayInSecondsToUse) / 60.0))
                trace("in checkAlert, scheduling future alert '%{public}@' with a delay of %{public}@ minutes", log: log, category: ConstantsLog.categoryAlertManager, type: .info, troubleshooting: .standard(.alert(kindRawValue: alertKind.rawValue, activity: .scheduled(minutes: delayInMinutes))), alertKind.descriptionForLogging(), (Int(round(Double(delayInSecondsToUse) / 60 * 10)) / 10).description)
            }

            // check if app is allowed to send local notification and if not write info to trace
            UNUserNotificationCenter.current().getNotificationSettings { notificationSettings in
                
                switch notificationSettings.authorizationStatus {
                case .denied:
                    trace("   notificationSettings.authorizationStatus = denied", log: self.log, category: ConstantsLog.categoryAlertManager, type: .info, troubleshooting: .standard(.alert(kindRawValue: alertKind.rawValue, activity: .notificationsDenied)))
                case .notDetermined:
                    trace("   notificationSettings.authorizationStatus = notDetermined", log: self.log, category: ConstantsLog.categoryAlertManager, type: .info)
                case .authorized, .ephemeral:
                    break
                case .provisional:
                    trace("   notificationSettings.authorizationStatus = provisional", log: self.log, category: ConstantsLog.categoryAlertManager, type: .info)
                @unknown default:
                    trace("   notificationSettings.authorizationStatus is not recognised by this app version", log: self.log, category: ConstantsLog.categoryAlertManager, type: .error)
                }
            }
            
            return true
            
        } else {
            if !UserDefaults.standard.isMaster && UserDefaults.standard.followerBackgroundKeepAliveType == .disabled {
                trace("in checkAlert, there's no need to raise alert '%{public}@' because we're in follower mode and keep-alive is disabled", log: log, category: ConstantsLog.categoryAlertManager, type: .debug, alertKind.descriptionForLogging())
            } else {
                trace("in checkAlert, there's no need to raise alert '%{public}@'", log: log, category: ConstantsLog.categoryAlertManager, type: .debug, alertKind.descriptionForLogging())
            }
            return false
        }
    }
    
    // helper method used during intialization of AlertManager
    private func initAlertNotificationIdentiferArray() {
        for alertKind in AlertKind.allCases {
            guard alertKind != .notlooping, !alertKind.isSensorExpiryReminder else { continue }
            alertNotificationIdentifers.append(alertKind.notificationIdentifier())
        }
    }
    
    /// adds the alert notification categories to the existing categories
    /// - parameters:
    ///     - existingCategories : notification categories that currently exist
    private func setAlertNotificationCategories(_ existingCategories: Set<UNNotificationCategory>) {
        // create var equal to existingCategories so we can add new categories
        var mutableExistingCategories = existingCategories
        
        // create the snooze action
        let action = UNNotificationAction(identifier: snoozeActionIdentifier, title: Texts_Alerts.snooze, options: [])
        
        // create the category - add option customDismissAction, this to make sure userNotificationCenter with didReceive will be called, which in turn will stop the soundPlayer, otherwise the user would dismiss the notification but in case off override mute, the sound keeps on playing
        let generalCategory = UNNotificationCategory(identifier: snoozeCategoryIdentifier, actions: [action], intentIdentifiers: [], options: [.customDismissAction])

        // A category is still required to receive dismiss callbacks when the alert's configured type
        // does not expose a Snooze action. This changes no visible notification controls.
        let dismissCategory = UNNotificationCategory(
            identifier: dismissCategoryIdentifier,
            actions: [],
            intentIdentifiers: [],
            options: [.customDismissAction]
        )
        
        // add the category to the UNUserNotificationCenter
        mutableExistingCategories.insert(UNNotificationCategory(identifier: textOnlySnoozeCategoryIdentifier, actions: [action], intentIdentifiers: [], options: [.customDismissAction]))
        mutableExistingCategories.insert(generalCategory)
        mutableExistingCategories.insert(dismissCategory)
        
        // get UNUserNotificationCenter and set new list of categories
        UNUserNotificationCenter.current().setNotificationCategories(mutableExistingCategories)
    }

    /// when user changes M5Stack related settings, then the transmitter need to get that info, add observers
    private func addObservers() {
        UserDefaults.standard.addObserver(self, forKeyPath: UserDefaults.Key.snoozeAllAlertsUntilDate.rawValue, options: .new, context: nil)
        UserDefaults.standard.addObserver(self, forKeyPath: UserDefaults.Key.missedReadingAlertChanged.rawValue, options: .new, context: nil)
        UserDefaults.standard.addObserver(self, forKeyPath: UserDefaults.Key.notLoopingAlertChanged.rawValue, options: .new, context: nil)
        UserDefaults.standard.addObserver(self, forKeyPath: UserDefaults.Key.nightscoutEnabled.rawValue, options: .new, context: nil)
        UserDefaults.standard.addObserver(self, forKeyPath: UserDefaults.Key.nightscoutFollowType.rawValue, options: .new, context: nil)
    }

    private func clearNotLoopingNotifications() {
        guard protectedAlarmNotificationIdentifier != AlertKind.notlooping.notificationIdentifier() else { return }
        uNUserNotificationCenter.removeDeliveredNotifications(withIdentifiers: [AlertKind.notlooping.notificationIdentifier()])
        uNUserNotificationCenter.removePendingNotificationRequests(withIdentifiers: [AlertKind.notlooping.notificationIdentifier()])
    }

    private func notLoopingNotificationThrottleHasExpired() -> Bool {
        guard let notLoopingLastNotificationDate else { return true }

        return Date().timeIntervalSince(notLoopingLastNotificationDate) >= TimeInterval(ConstantsAlerts.defaultDelayBetweenAlertsOfSameKindInMinutes * 60)
    }

    private func resetNotLoopingNotificationThrottle() {
        notLoopingLastNotificationDate = nil
    }

    deinit {
        if let alarmConfigurationObserver { NotificationCenter.default.removeObserver(alarmConfigurationObserver) }
        ApplicationManager.shared.removeClosureToRunWhenAppWillEnterForeground(key: applicationManagerKeyStopPlayingSound)
        UserDefaults.standard.removeObserver(self, forKeyPath: UserDefaults.Key.snoozeAllAlertsUntilDate.rawValue)
        UserDefaults.standard.removeObserver(self, forKeyPath: UserDefaults.Key.missedReadingAlertChanged.rawValue)
        UserDefaults.standard.removeObserver(self, forKeyPath: UserDefaults.Key.notLoopingAlertChanged.rawValue)
        UserDefaults.standard.removeObserver(self, forKeyPath: UserDefaults.Key.nightscoutEnabled.rawValue)
        UserDefaults.standard.removeObserver(self, forKeyPath: UserDefaults.Key.nightscoutFollowType.rawValue)
    }
}

extension AlertManager: SensorHealthOneOffAlarmRaising {}
