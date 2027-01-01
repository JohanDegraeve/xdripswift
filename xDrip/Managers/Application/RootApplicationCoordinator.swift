//
//  RootApplicationCoordinator.swift
//  xdrip
//
//  Created by Paul Plant on 12/7/26.
//  Copyright © 2026 Johan Degraeve. All rights reserved.
//

import UIKit
import CoreData
import os
import CoreBluetooth
import UserNotifications
import HealthKitUI
import AVFoundation
import WatchConnectivity
import SwiftUI
import WidgetKit
import AppIntents

/// Owns the long-lived application services previously created by RootViewController.
///
/// SwiftUI owns the complete root view hierarchy. This coordinator remains an NSObject because it
/// receives transmitter, follower, notification and UserDefaults callbacks, none of which require
/// a view-controller lifecycle.
@MainActor final class RootApplicationCoordinator: NSObject {
    private var dexcomG6InitialCalibrationPolicy = DexcomG6InitialCalibrationPolicy()
    private var dexcomG6CalibrationInputID: UUID?
    private weak var dexcomG6CalibrationTransmitter: CGMG5Transmitter?
    private let applicationManagerKeyDexcomG6Calibration = "dexcomG6InitialCalibration"
    
    // MARK: - Constants for ApplicationManager usage
    
    /// constant for key in ApplicationManager.shared.addClosureToRunWhenAppWillEnterForeground - create updateLabelsAndChartTimer
    private let applicationManagerKeyCreateupdateLabelsAndChartTimer = "RootViewController-CreateupdateLabelsAndChartTimer"
    
    /// constant for key in ApplicationManager.shared.addClosureToRunWhenAppDidEnterBackground
    private let applicationManagerKeyInvalidateupdateLabelsAndChartTimerAndCloseSnoozeScreen = "RootViewController-InvalidateupdateLabelsAndChartTimerAndCloseSnoozeScreen"
    
    /// constant for key in ApplicationManager.shared.addClosureToRunWhenAppWillEnterForeground - initial calibration
    private let applicationManagerKeyInitialCalibration = "RootViewController-InitialCalibration"
    
    /// constant for key in ApplicationManager.shared.addClosureToRunWhenAppDidEnterBackground -  isIdleTimerDisabled
    private let applicationManagerKeyIsIdleTimerDisabled = "RootViewController-isIdleTimerDisabled"
    
    /// constant for key in ApplicationManager.shared.addClosureToRunWhenAppDidEnterBackground - trace that app goes to background
    private let applicationManagerKeyTraceAppGoesToBackGround = "applicationManagerKeyTraceAppGoesToBackGround"
    
    /// constant for key in ApplicationManager.shared.addClosureToRunWhenAppWillEnterForeground - trace that app goes to background
    private let applicationManagerKeyTraceAppGoesToForeground = "applicationManagerKeyTraceAppGoesToForeground"
    
    /// constant for key in ApplicationManager.shared.addClosureToRunWhenAppWillTerminate - trace that app goes to background
    private let applicationManagerKeyTraceAppWillTerminate = "applicationManagerKeyTraceAppWillTerminate"
    
    /// constant for key in ApplicationManager.shared.addClosureToRunWhenAppWillEnterForeground - to update labels and chart
    private let applicationManagerKeyUpdateLabelsAndChart = "applicationManagerKeyUpdateLabelsAndChart"
    
    /// constant for key in ApplicationManager.shared.addClosureToRunWhenAppWillEnterForeground - to do a Nightscout Treatment sync
    private let applicationManagerKeyStartNightscoutTreatmentSync = "applicationManagerKeyStartNightscoutTreatmentSync"
    
    
    // MARK: - Properties - other private properties
    
    /// for logging
    nonisolated private let log = OSLog(subsystem: ConstantsLog.subSystem, category: ConstantsLog.categoryRootView)

    // Remember the last widget data and warning so repeated callbacks do not reload the same timeline.
    private var widgetPublication = CompanionPublicationCache<WidgetSharedUserDefaultsModel>()
    private var publishedWidgetKeepAliveMessage: String?
    private var shouldRenewLiveActivityOnActivation = true
    
    /// CoreDataManager to be used throughout the project
    private var coreDataManager: CoreDataManager?
    
    /// to solve problem that sometemes UserDefaults key value changes is triggered twice for just one change
    private let keyValueObserverTimeKeeper: KeyValueObserverTimeKeeper = KeyValueObserverTimeKeeper()

    /// Calibrator to be used for calibration, value will depend on transmitter type
    private var calibrator: Calibrator?
    
    /// BgReadingsAccessor instance
    private var bgReadingsAccessor: BgReadingsAccessor?
    
    /// CalibrationsAccessor instance
    private var calibrationsAccessor: CalibrationsAccessor?
    
    /// TreatmentEntryAccessor instance
    private var treatmentEntryAccessor: TreatmentEntryAccessor?
    
    /// NightscoutSyncManager instance
    private var nightscoutSyncManager: NightscoutSyncManager?
    
    /// AlertManager instance
    private var alertManager: AlertManager?
    
    /// LoopManager instance
    private var loopManager: LoopManager?
    
    /// SoundPlayer instance
    private var soundPlayer: SoundPlayer?

    /// The single application-wide background keep-alive engine shared by all follower managers.
    ///
    /// Keeping this instance at the application root gives both retained silent-audio players, the
    /// one shared timer, keep-alive setting observer, interruption recovery, and foreground/background
    /// callbacks one stable owner for the lifetime of application services. The same instance is
    /// injected into every selectable follower manager below, replacing the separate audio engines
    /// those managers previously owned.
    ///
    /// Individual followers only report when their source becomes operational or stops. They retain
    /// ownership of authentication, downloads, polling cadence, retries, and heartbeat-triggered
    /// work. The choice between one-shot Normal/Aggressive playback and the isolated Continuous
    /// loop remains opaque to them, and none of their networking is initiated or coordinated here.
    private let followerBackgroundKeepAliveManager = FollowerBackgroundKeepAliveManager()
    
    /// NightscoutFollowManager instance
    private var nightscoutFollowManager: NightscoutFollowManager?
    
    /// LibreLinkUpFollowManager instance
    private var libreLinkUpFollowManager: LibreLinkUpFollowManager?
    
    /// DexcomShareFollowManager instance
    private var dexcomShareFollowManager: DexcomShareFollowManager?

    /// MedtrumEasyViewFollowManager instance
    private var medtrumEasyViewFollowManager: MedtrumEasyViewFollowManager?

    /// CalendarFollowManager instance
    private var calendarFollowManager: CalendarFollowManager?

    /// Long-lived CareLink follower manager. Switching sources pauses it without clearing login.
    private var careLinkFollowManager: CareLinkFollowManager?

    /// LoopFollowManager instance
    private var loopFollowManager: LoopFollowManager?
    
    /// DexcomShareUploadManager instance
    private var dexcomShareUploadManager: DexcomShareUploadManager?
    private let dexcomShareUploadState = DexcomShareUploadState()
    
    /// CalendarManager instance
    private var calendarManager: CalendarManager?
    
    /// ContactImageManager  instance
    private var contactImageManager: ContactImageManager?
    
    /// HealthKit manager instance
    private var healthKitManager:HealthKitManager?
    
    /// BG post processing manager instance
    private var bgPostProcessingManager: BgPostProcessingManager?

    /// SensorNoiseManager instance
    private var sensorNoiseManager: SensorNoiseManager?

    /// Owns sensor-health episodes, Home banner state and one-off notification deduplication.
    /// Only confirmed terminal failures cross from this manager into `AlertManager`.
    private let sensorHealthIssueManager = SensorHealthIssueManager()
    private let sensorExpiryReminderManager = SensorExpiryReminderManager()
    private var sensorExpirySourceSnapshot: SensorExpirySnapshot?
    private var sensorExpiryObservers = [NSObjectProtocol]()
    private var sensorExpiryIsReady = false
    private var sensorExpiryRefreshPending = false
    
    /// reference to activeSensor
    private(set) var activeSensor:Sensor?
    
    /// reference to bgReadingSpeaker
    private var bgReadingSpeaker:BGReadingSpeaker?
    
    /// manages bluetoothPeripherals that this app knows
    private var bluetoothPeripheralManager: BluetoothPeripheralManager?
    
    /// statisticsManager instance
    private var statisticsManager: StatisticsManager?

    /// lets us ignore an older calculation when a newer one has already been requested
    private var statisticsRequestGeneration = 0
    /// settings and local day for the latest request, including one which is still calculating
    private var statisticsContext: RootHomeStatisticsContext?
    
    /// watchManager instance
    private var watchManager: WatchManager?
    
    /// housekeeper instance
    private var houseKeeper: HouseKeeper?
    
    /// current value of webOPEnabled, if nil then it means no cgmTransmitter connected yet , false is used as value
    /// - used to detect changes in the value
    ///
    /// in fact it will never be used with a nil value, except when connecting to a cgm transmitter for the first time
    private var webOOPEnabled: Bool?
    
    /// current value of nonFixedSlopeEnabled, if nil then it means no cgmTransmitter connected yet , false is used as value
    /// - used to detect changes in the value
    ///
    /// in fact it will never be used with a nil value, except when connecting to a cgm transmitter for the first time
    private var nonFixedSlopeEnabled: Bool?
    
    /// when was the last notification created with bgreading, setting to 1 1 1970 initially to avoid having to unwrap it
    private var timeStampLastBGNotification = Date(timeIntervalSince1970: 0)
    
    /// to hold the current state of the screen keep-alive
    private var screenIsLocked: Bool = false

    /// True only when screen lock is using the full night layout. The keep-awake variant still
    /// locks interaction but deliberately leaves the normal home sections visible.
    private var screenLockUsesNightLayout = false
    
    /// initiate a Timer object that we will use keep the follower connection status updated every 30 seconds or so
    private var followerConnectionTimer: Timer?
    private var therapyMetricsObserver: NSObjectProtocol?
    private var lastTherapyPublication: TherapyMetricsSnapshot?
    private var lastTherapyPublicationAt = Date.distantPast
    private var pendingTherapyPublication: Task<Void, Never>?
    
    /// Last timestamp when a log line was produced by TransmitterReadSuccessManager
    private var transmitterReadSuccessTimeStampOfLastLogCreated: Date?

    /// Presentation state shared with the native SwiftUI home screen.
    ///
    /// The coordinator owns app services while this model calculates display values directly.
    private let rootHomeStateModel = RootHomeStateModel()

    /// Publishes the services needed by the native SwiftUI tabs after startup completes.
    private weak var rootTabStateModel: RootTabStateModel?

    private var hasStarted = false
    
    override init() { super.init() }

    /// Only what an import of Watch readings needs, without starting the application services.
    init(importingWith coreDataManager: CoreDataManager, activeSensor: Sensor?, nightscout: NightscoutSyncManager,
         dexcomShare: DexcomShareUploadManager?, postProcessing: BgPostProcessingManager, healthKit: HealthKitManager? = nil) {
        super.init()
        self.coreDataManager = coreDataManager
        self.activeSensor = activeSensor
        bgReadingsAccessor = BgReadingsAccessor(coreDataManager: coreDataManager)
        calibrationsAccessor = CalibrationsAccessor(coreDataManager: coreDataManager)
        nightscoutSyncManager = nightscout
        dexcomShareUploadManager = dexcomShare
        bgPostProcessingManager = postProcessing
        healthKitManager = healthKit
    }

    // MARK: - SwiftUI Lifecycle

    /// Runs the refresh work previously triggered by RootViewController's viewWillAppear and viewDidAppear.
    /// RootHomeTabView calls this whenever the Home tab becomes visible.
    func homeDidBecomeVisible() {
        
        // check if allowed to rotate to landscape view
        updateScreenRotationSettings()
        
        // viewWillAppear when user switches eg from Settings Tab to Home Tab - latest reading value
        // needs to be shown on the view, and the live chart should be returned to the real current time.
        updateLabelsAndChart(overrideApplicationState: true, forceReset: true)

        // display the data source info view if applicable
        updateDataSourceInfo()
        
        // update statistics related outlets
        updateStatistics()
        
        watchManager?.updateWatchApp(forceComplicationUpdate: false)
        
        self.updateSnoozeStatus()
        self.updatePostProcessingStatus()
        
        IntentDonationManager.shared.donate(intent: GlucoseIntent())
    }

    /// Starts application services once the SwiftUI root state is available.
    func start(rootTabStateModel: RootTabStateModel) {
        guard !hasStarted else { return }

        hasStarted = true
        self.rootTabStateModel = rootTabStateModel
        startServices()
    }

    /// Recreates the established application manager graph after Core Data is ready, then publishes
    /// only the references required by the SwiftUI root. This remains separate from view creation so
    /// selecting or rebuilding a tab cannot restart application services.
    private func startServices() {
        
        // Run a quick check to see if the currently stored followerDataSourceType is now on the ignore list
        // if so, then reset back to Nightscout. This is unlikely to ever happen, but it *is* possible.
        let storedType = UserDefaults.standard.followerDataSourceType
        if !FollowerDataSourceType.allEnabledCases.contains(storedType) {
            UserDefaults.standard.followerDataSourceType = .nightscout
            trace("in startServices, reset followerDataSourceType from newly ignored %{public}@ to %{public}@", log: self.log, category: ConstantsLog.categoryRootView, type: .info, storedType.description, UserDefaults.standard.followerDataSourceType.description)
        }
        
        // from 5.2.0 the showTarget userdefault will be deprecated
        // showTarget will not be checked by the app any more, it will use targetMarkValue
        // targetMarkValue == 0 for disabled (hide) or targetMarkValue > 0 for enabled (show)
        if !UserDefaults.standard.showTarget {
            UserDefaults.standard.targetMarkValueInUserChosenUnit = 0
        }
        
        // ensure the screen layout
        screenLockUpdate(enabled: false)
        
        // this is to force update of userdefaults that are also stored in the shared user defaults
        // these are used by the today widget. After a year or so (september 2021) this can all be deleted
        UserDefaults.standard.urgentLowMarkValueInUserChosenUnit = UserDefaults.standard.urgentLowMarkValueInUserChosenUnit
        UserDefaults.standard.urgentHighMarkValueInUserChosenUnit = UserDefaults.standard.urgentHighMarkValueInUserChosenUnit
        UserDefaults.standard.lowMarkValueInUserChosenUnit = UserDefaults.standard.lowMarkValueInUserChosenUnit
        UserDefaults.standard.highMarkValueInUserChosenUnit = UserDefaults.standard.highMarkValueInUserChosenUnit
        UserDefaults.standard.bloodGlucoseUnitIsMgDl = UserDefaults.standard.bloodGlucoseUnitIsMgDl
                
        // enable or disable the sensor management button on top, depending on master or follower
        changeButtonsStatusTo(enabled: UserDefaults.standard.isMaster)
        
        // nillify the active sensor start date on start-up
        UserDefaults.standard.activeSensorStartDate = nil
        
        // Setup Core Data Manager - setting up coreDataManager happens asynchronously
        // completion handler is called when finished. This gives the app time to already continue setup which is independent of coredata, like initializing the views
        coreDataManager = CoreDataManager(modelName: ConstantsCoreData.modelName, completion: { _ in
            
            self.setupApplicationData()

            if let coreDataManager = self.coreDataManager,
               let statisticsManager = self.statisticsManager,
               let bgReadingsAccessor = self.bgReadingsAccessor,
               let calibrationsAccessor = self.calibrationsAccessor,
               let treatmentEntryAccessor = self.treatmentEntryAccessor,
               let alertManager = self.alertManager,
               let bgPostProcessingManager = self.bgPostProcessingManager,
               let sensorNoiseManager = self.sensorNoiseManager,
               let bluetoothPeripheralManager = self.bluetoothPeripheralManager,
               let soundPlayer = self.soundPlayer,
               let nightscoutSyncManager = self.nightscoutSyncManager {
                self.rootHomeStateModel.configure(
                    bgReadingsAccessor: bgReadingsAccessor,
                    treatmentEntryAccessor: treatmentEntryAccessor,
                    nightscoutSyncManager: nightscoutSyncManager,
                    bluetoothPeripheralManager: bluetoothPeripheralManager,
                    singleLinkCoordinator: self.watchManager?.singleLink,
                    alertManager: alertManager,
                    bgPostProcessingManager: bgPostProcessingManager
                )

                self.rootTabStateModel?.configure(
                    coreDataManager: coreDataManager,
                    statisticsManager: statisticsManager,
                    bgReadingsAccessor: bgReadingsAccessor,
                    calibrationsAccessor: calibrationsAccessor,
                    treatmentEntryAccessor: treatmentEntryAccessor,
                    alertManager: alertManager,
                    bgPostProcessingManager: bgPostProcessingManager,
                    sensorNoiseManager: sensorNoiseManager,
                    sensorHealthIssueManager: self.sensorHealthIssueManager,
                    bluetoothPeripheralManager: bluetoothPeripheralManager,
                    watchManager: self.watchManager,
                    soundPlayer: soundPlayer,
                    nightscoutSyncManager: nightscoutSyncManager,
                    rootHomeStateModel: self.rootHomeStateModel,
                    rootHomeActions: self.makeRootHomeActions(),
                    activeSensorProvider: { [weak coordinator = self] in coordinator?.activeSensor },
                    transmitterProvider: { [weak coordinator = self] in coordinator?.bluetoothPeripheralManager?.getCGMTransmitter() },
                    startSensor: { [weak coordinator = self] request in
                        coordinator?.startSensorFromManagementView(request: request)
                    },
                    stopSensor: { [weak coordinator = self] in
                        coordinator?.stopSensorFromManagementView()
                    },
                    submitCalibration: { [weak coordinator = self] submission in
                        coordinator?.submitCalibrationFromManagementView(submission)
                    },
                    updateScreenLock: { [weak coordinator = self] overrideCurrentState, nightMode in
                        coordinator?.updateScreenLock(overrideCurrentState: overrideCurrentState, nightMode: nightMode) ?? false
                    },
                    selectedFollowerActions: SelectedFollowerActions(
                        refresh: { [weak coordinator = self] in coordinator?.refreshSelectedFollower() },
                        logIn: { [weak coordinator = self] in coordinator?.logInSelectedFollower() },
                        logOut: { [weak coordinator = self] in coordinator?.logOutSelectedFollower() }
                    ),
                    dexcomShareUploadActions: DexcomShareUploadActions(
                        state: self.dexcomShareUploadState,
                        testConnection: { [weak coordinator = self] in await coordinator?.dexcomShareUploadManager?.testConnection() }
                    ),
                    sensorProvider: self
                )
            }

            // housekeeper should be non nil here, kall housekeeper
            self.houseKeeper?.doAppStartUpHouseKeeping()
            
            // update label texts, minutes ago, diff and value
            self.updateLabelsAndChart(overrideApplicationState: true)
            
            // update the mini-chart
            self.updateMiniChart()
            
            // update data source info
            self.updateDataSourceInfo()
            
            // create badge counter
            self.createBgReadingNotificationAndSetAppBadge(overrideShowReadingInNotification: true)
            
            // if licenseinfo not yet accepted, show license info with only ok button
            if !UserDefaults.standard.licenseInfoAccepted {
                
                self.presentAlert(title: ConstantsHomeView.applicationName, message: Texts_HomeView.licenseInfo + ConstantsHomeView.infoEmailAddress) {
                    // set licenseInfoAccepted to true
                    UserDefaults.standard.licenseInfoAccepted = true

                    // create info screen about transmitters
                    self.presentAlert(title: Texts_HomeView.info, message: Texts_HomeView.transmitterInfo)
                }
                
            }
            
            // launch Nightscout sync
            self.setNightscoutSyncRequiredToTrue(forceNow: true)
            
            self.updateLiveActivityAndWidgets(forceRestart: false)
            
        })
        
        // observe setting changes
        // changing from follower to master or vice versa
        UserDefaults.standard.addObserver(self, forKeyPath: UserDefaults.Key.isMaster.rawValue, options: .new, context: nil)
        
        // see if the user has changed the chart x axis timescale
        UserDefaults.standard.addObserver(self, forKeyPath: UserDefaults.KeysCharts.chartWidthInHours.rawValue, options: .new, context: nil)
        
        // have the mini-chart hours been changed?
        UserDefaults.standard.addObserver(self, forKeyPath: UserDefaults.Key.miniChartHoursToShow.rawValue, options: .new, context: nil)
        
        // showing or hiding the mini-chart
        UserDefaults.standard.addObserver(self, forKeyPath: UserDefaults.Key.showMiniChart.rawValue, options: .new, context: nil)
        
        // Update Home when the statistics estimate or its units change.
        UserDefaults.standard.addObserver(self, forKeyPath: UserDefaults.Key.statisticsUseHbA1c.rawValue, options: .new, context: nil)
        UserDefaults.standard.addObserver(self, forKeyPath: UserDefaults.Key.useIFCCA1C.rawValue, options: .new, context: nil)

        // showing or hiding the statistics view
        UserDefaults.standard.addObserver(self, forKeyPath: UserDefaults.Key.showStatistics.rawValue, options: .new, context: nil)
        
        // showing or hiding the treatments on the chart
        UserDefaults.standard.addObserver(self, forKeyPath: UserDefaults.Key.showTreatmentsOnChart.rawValue, options: .new, context: nil)

        // showing or hiding the original BG readings on the chart
        UserDefaults.standard.addObserver(self, forKeyPath: UserDefaults.Key.showOriginalBGReadings.rawValue, options: .new, context: nil)

        // showing or hiding visible sensor noise UI
        UserDefaults.standard.addObserver(self, forKeyPath: UserDefaults.Key.showSensorNoise.rawValue, options: .new, context: nil)

        // changing how strictly stored sensor noise values are interpreted
        UserDefaults.standard.addObserver(self, forKeyPath: UserDefaults.Key.sensorNoiseSensitivity.rawValue, options: .new, context: nil)
        
        // see if the user has changed the statistic days to use
        UserDefaults.standard.addObserver(self, forKeyPath: UserDefaults.Key.daysToUseStatistics.rawValue, options: .new, context: nil)
        
        // bg reading notification and badge, and multiplication factor
        UserDefaults.standard.addObserver(self, forKeyPath: UserDefaults.Key.showReadingInNotification.rawValue, options: .new, context: nil)
        UserDefaults.standard.addObserver(self, forKeyPath: UserDefaults.Key.showReadingInAppBadge.rawValue, options: .new, context: nil)
        UserDefaults.standard.addObserver(self, forKeyPath: UserDefaults.Key.multipleAppBadgeValueWith10.rawValue, options: .new, context: nil)
        // also update of unit requires update of badge
        UserDefaults.standard.addObserver(self, forKeyPath: UserDefaults.Key.bloodGlucoseUnitIsMgDl.rawValue, options: .new, context: nil)
        // update show clock value for the screen lock function
        UserDefaults.standard.addObserver(self, forKeyPath: UserDefaults.Key.showClockWhenScreenIsLocked.rawValue, options: .new, context: nil)
        // if live action type is updated
        // enablement now starts/stops the activity without changing its remembered style
        UserDefaults.standard.addObserver(self, forKeyPath: UserDefaults.Key.liveActivitiesEnabled.rawValue, options: .new, context: nil)
        UserDefaults.standard.addObserver(self, forKeyPath: UserDefaults.Key.liveActivityType.rawValue, options: .new, context: nil)
        UserDefaults.standard.addObserver(self, forKeyPath: UserDefaults.Key.carPlayLiveActivityType.rawValue, options: .new, context: nil)
        UserDefaults.standard.addObserver(self, forKeyPath: UserDefaults.Key.liveActivityShowIOBCOB.rawValue, options: .new, context: nil)
        
        // high mark , low mark , urgent high mark, urgent low mark. change requires redraw of chart
        UserDefaults.standard.addObserver(self, forKeyPath: UserDefaults.Key.urgentLowMarkValue.rawValue, options: .new, context: nil)
        UserDefaults.standard.addObserver(self, forKeyPath: UserDefaults.Key.lowMarkValue.rawValue, options: .new, context: nil)
        UserDefaults.standard.addObserver(self, forKeyPath: UserDefaults.Key.highMarkValue.rawValue, options: .new, context: nil)
        UserDefaults.standard.addObserver(self, forKeyPath: UserDefaults.Key.urgentHighMarkValue.rawValue, options: .new, context: nil)
        
        // add observer for nightscoutTreatmentsUpdateCounter, to reload the chart whenever a treatment is added or updated or deleted changes
        UserDefaults.standard.addObserver(self, forKeyPath: UserDefaults.Key.nightscoutTreatmentsUpdateCounter.rawValue, options: .new, context: nil)
        
        // add observer for stopActiveSensor, this will reset the active sensor to nil when the user disconnects an intergrated transmitter/sensor (e.g. Libre 2 Direct). This will help ensure that the data source info is updated/disabled until a new sensor is started.
        UserDefaults.standard.addObserver(self, forKeyPath: UserDefaults.Key.stopActiveSensor.rawValue, options: .new, context: nil)
        
        // add observer for followerKeepAliveType, to reset the app badge notification if in follower mode and keep-alive is set to disabled
        UserDefaults.standard.addObserver(self, forKeyPath: UserDefaults.Key.followerBackgroundKeepAliveType.rawValue, options: .new, context: nil)
        
        // add observer for the last heartbeat timestamp in order to update the UI
        UserDefaults.standard.addObserver(self, forKeyPath: UserDefaults.Key.timeStampOfLastHeartBeat.rawValue, options: .new, context: nil)
        
        // force the snooze icon status to be updated
        UserDefaults.standard.addObserver(self, forKeyPath: UserDefaults.Key.updateSnoozeStatus.rawValue, options: .new, context: nil)
        
        // if the snooze all until data changes, update the UI
        UserDefaults.standard.addObserver(self, forKeyPath: UserDefaults.Key.snoozeAllAlertsUntilDate.rawValue, options: .new, context: nil)
        
        // if bg post processing settings change, update the toolbar status
        UserDefaults.standard.addObserver(self, forKeyPath: UserDefaults.Key.enableAdjustment.rawValue, options: .new, context: nil)
        UserDefaults.standard.addObserver(self, forKeyPath: UserDefaults.Key.enableSmoothing.rawValue, options: .new, context: nil)
        
        // if the user changes master or follower source identity details, clear
        // any post processing state so it does not carry over to a different source
        UserDefaults.standard.addObserver(self, forKeyPath: UserDefaults.Key.followerDataSourceType.rawValue, options: .new, context: nil)
        UserDefaults.standard.addObserver(self, forKeyPath: UserDefaults.Key.nightscoutUrl.rawValue, options: .new, context: nil)
        UserDefaults.standard.addObserver(self, forKeyPath: UserDefaults.Key.nightscoutToken.rawValue, options: .new, context: nil)
        UserDefaults.standard.addObserver(self, forKeyPath: UserDefaults.Key.nightscoutAPIKey.rawValue, options: .new, context: nil)
        UserDefaults.standard.addObserver(self, forKeyPath: UserDefaults.Key.libreLinkUpEmail.rawValue, options: .new, context: nil)
        UserDefaults.standard.addObserver(self, forKeyPath: UserDefaults.Key.libreLinkUpPassword.rawValue, options: .new, context: nil)
        UserDefaults.standard.addObserver(self, forKeyPath: UserDefaults.Key.followerPatientName.rawValue, options: .new, context: nil)
        UserDefaults.standard.addObserver(self, forKeyPath: UserDefaults.Key.dexcomShareAccountName.rawValue, options: .new, context: nil)
        UserDefaults.standard.addObserver(self, forKeyPath: UserDefaults.Key.dexcomSharePassword.rawValue, options: .new, context: nil)
        UserDefaults.standard.addObserver(self, forKeyPath: UserDefaults.Key.medtrumEasyViewEmail.rawValue, options: .new, context: nil)
        UserDefaults.standard.addObserver(self, forKeyPath: UserDefaults.Key.medtrumEasyViewPassword.rawValue, options: .new, context: nil)
        UserDefaults.standard.addObserver(self, forKeyPath: UserDefaults.Key.medtrumEasyViewSelectedPatientUid.rawValue, options: .new, context: nil)
        
        // if the Nightscout Follower type changes, update the UI
        UserDefaults.standard.addObserver(self, forKeyPath: UserDefaults.Key.nightscoutFollowType.rawValue, options: .new, context: nil)
        UserDefaults.standard.addObserver(self, forKeyPath: UserDefaults.Key.therapyDataSourceType.rawValue, options: .new, context: nil)
        
        // if the Nightscout device status changes, update the UI
        UserDefaults.standard.addObserver(self, forKeyPath: UserDefaults.Key.nightscoutDeviceStatus.rawValue, options: .new, context: nil)
        
        // if the widget standby options change, update the widget data
        UserDefaults.standard.addObserver(self, forKeyPath: UserDefaults.Key.allowStandByHighContrast.rawValue, options: .new, context: nil)
        UserDefaults.standard.addObserver(self, forKeyPath: UserDefaults.Key.forceStandByBigNumbers.rawValue, options: .new, context: nil)
        
        // if the snooze all until data changes, update the UI
        UserDefaults.standard.addObserver(self, forKeyPath: UserDefaults.Key.snoozeAllAlertsUntilDate.rawValue, options: .new, context: nil)
        
        // if bg post processing changes, update the chart
        NotificationCenter.default.addObserver(self, selector: #selector(handleBgPostProcessingDidUpdate), name: Notification.Name(ConstantsNotifications.NotificationIdentifierForBgPostProcessing.bgPostProcessingDidUpdate), object: nil)
        
        NotificationCenter.default.addObserver(self, selector: #selector(refreshOSAidShare), name: ConstantsNotifications.osAidSharingDidChange, object: nil)
        NotificationCenter.default.addObserver(self, selector: #selector(refreshAfterGlucoseDeletion), name: .bgReadingsDeletedByUser, object: nil)
        NotificationCenter.default.addObserver(self, selector: #selector(refreshAfterHistoricalGlucoseDeletion), name: .historicalGlucoseDataDeleted, object: nil)

        // setup delegate for UNUserNotificationCenter
        UNUserNotificationCenter.current().delegate = self
        
        // check if app is allowed to send local notification and if not ask it
        UNUserNotificationCenter.current().getNotificationSettings { (notificationSettings) in
            switch notificationSettings.authorizationStatus {
            case .notDetermined, .denied:
                UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound, .badge]) { (success, error) in
                    if let error = error {
                        trace("in startServices, request notification authorization failed : %{public}@", log: self.log, category: ConstantsLog.categoryRootView, type: .error, error.localizedDescription)
                    }
                }
            default:
                break
            }
        }
        
        // setup the timer logic for updating the view regularly
        setupUpdateLabelsAndChartTimer()
        
        // setup AVAudioSession
        setupAVAudioSession()
        
        // user may have activated the screen lock function so that the screen stays open, when going back to background, set isIdleTimerDisabled back to false and update the UI so that it's ready to come to foreground when required.
        ApplicationManager.shared.addClosureToRunWhenAppDidEnterBackground(key: applicationManagerKeyIsIdleTimerDisabled, closure: {
            UIApplication.shared.isIdleTimerDisabled = false
            self.screenLockUpdate(enabled: false)
        })
        
        // add tracing when app goes from foreground to background
        ApplicationManager.shared.addClosureToRunWhenAppDidEnterBackground(key: applicationManagerKeyTraceAppGoesToBackGround, closure: {
            if UserDefaults.standard.isMaster {
                trace("Application did enter background, master mode", log: self.log, category: ConstantsLog.categoryRootView, type: .info)
            } else {
                trace("Application did enter background, follower background keep-alive type: %{public}@", log: self.log, category: ConstantsLog.categoryRootView, type: .info, UserDefaults.standard.followerBackgroundKeepAliveType.description)
                
                self.followerConnectionTimer?.invalidate()
                self.followerConnectionTimer = nil
            }
            
            if self.screenIsLocked {
                self.screenLockUpdate(enabled: false)
            }

            self.publishRootHomeState()
        })
        
        // add tracing when app comes to foreground
        ApplicationManager.shared.addClosureToRunWhenAppWillEnterForeground(key: applicationManagerKeyTraceAppGoesToForeground, closure: {
            trace("Application will enter foreground", log: self.log, category: ConstantsLog.categoryRootView, type: .info)
            self.loopManager?.shareMetadata()
            self.refreshSelectedFollower(fillNightscoutGaps: true)
            self.dexcomShareUploadManager?.uploadLatestBgReadings(lastConnectionStatusChangeTimeStamp: self.lastConnectionStatusChangeTimeStamp())
        })
        
        // add tracing when app will terminate - this only works for non-suspended apps, probably (not tested) also works for apps that crash in the background
        ApplicationManager.shared.addClosureToRunWhenAppWillTerminate(key: applicationManagerKeyTraceAppWillTerminate, closure: {
            // force the live activity to end if it exists to prevent it becoming "orphaned" and unclosable by the app
            Task { await LiveActivityManager.shared.endAllActivities() }
            
            trace("*******************************************************************", log: self.log, category: ConstantsLog.categoryRootView, type: .info)
            trace("*** Application will terminate, likely force-closed by the user ***", log: self.log, category: ConstantsLog.categoryRootView, type: .info, troubleshooting: .standard(.app(.terminated)))
            trace("*******************************************************************", log: self.log, category: ConstantsLog.categoryRootView, type: .info)
        })
        
        // Renew as soon as the app is active. Waiting for the delayed screen refresh can miss
        // a short visit to the app, leaving the old activity and its expiry warning in place.
        NotificationCenter.default.addObserver(self, selector: #selector(restartLiveActivityWhenActive), name: UIApplication.didBecomeActiveNotification, object: nil)

        NotificationCenter.default.addObserver(self, selector: #selector(updateStatistics), name: UIApplication.didBecomeActiveNotification, object: nil)

        // update the home screen when returning to the foreground
        ApplicationManager.shared.addClosureToRunWhenAppWillEnterForeground(key: applicationManagerKeyUpdateLabelsAndChart, closure: {
            self.shouldRenewLiveActivityOnActivation = true

            // if view is appeared, view did appear will not get called when app moves to the foreground
            // so need to donate here
            IntentDonationManager.shared.donate(intent: GlucoseIntent())
            
            self.updateSnoozeStatus()
            self.reconcileSensorExpiryReminders(force: true)
            
            // update the connection status immediately (this will give the user a visual feedback that the connection was lost in the background if they have disabled keep-alive)
            self.setFollowerConnectionAndHeartbeatStatus()
            
            // Schedule a call to updateLabelsAndChart when the app comes to the foreground, with a delay of 0.5 seconds. Because the application state is not immediately to .active, as a result, updates may not happen - especially the synctreatments may not happen because this may depend on the application state - by making a call just half a second later, when the status is surely = .active, the UI updates will be done correctly.
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) {
                self.updateLabelsAndChart(overrideApplicationState: true)
                self.updateMiniChart()
                self.updateDataSourceInfo()
                self.updateLiveActivityAndWidgets(forceRestart: false)
                self.updatePumpAndAIDStatusViews()
            }
        })
        
        
        // launch nightscout treatment sync whenever the app comes to the foreground
        ApplicationManager.shared.addClosureToRunWhenAppWillEnterForeground(key: applicationManagerKeyStartNightscoutTreatmentSync, closure: {
            self.setNightscoutSyncRequiredToTrue(forceNow: false)
            self.publishTherapyMetricsIfNeeded()
        })
        
    }

    /// Requests one immediate update from the selected follower whenever the app returns.
    private func refreshSelectedFollower(fillNightscoutGaps: Bool = false) {
        guard !UserDefaults.standard.isMaster else { return }

        switch UserDefaults.standard.followerDataSourceType {
        case .nightscout:
            if fillNightscoutGaps {
                nightscoutFollowManager?.refreshAfterForeground()
            } else {
                nightscoutFollowManager?.download()
            }
        case .libreLinkUp, .libreLinkUpRussia:
            libreLinkUpFollowManager?.download()
        case .dexcomShare:
            dexcomShareFollowManager?.download()
        case .medtrumEasyView:
            medtrumEasyViewFollowManager?.download()
        case .calendar:
            calendarFollowManager?.download()
        case .careLink:
            careLinkFollowManager?.refreshNow()
        }
    }

    private func logInSelectedFollower() {
        guard !UserDefaults.standard.isMaster else { return }
        switch UserDefaults.standard.followerDataSourceType {
        case .libreLinkUp, .libreLinkUpRussia:
            libreLinkUpFollowManager?.logIn()
        case .dexcomShare:
            dexcomShareFollowManager?.logIn()
        case .medtrumEasyView:
            medtrumEasyViewFollowManager?.logIn()
        case .careLink:
            CareLinkAccountState.shared.logIn()
        case .nightscout, .calendar:
            break
        }
    }

    private func logOutSelectedFollower() {
        guard !UserDefaults.standard.isMaster else { return }
        switch UserDefaults.standard.followerDataSourceType {
        case .libreLinkUp, .libreLinkUpRussia:
            libreLinkUpFollowManager?.logOut()
        case .dexcomShare:
            dexcomShareFollowManager?.logOut()
        case .medtrumEasyView:
            medtrumEasyViewFollowManager?.logOut()
        case .careLink:
            CareLinkAccountState.shared.logOut()
        case .nightscout, .calendar:
            break
        }
    }
    
    /// Sets the audio session category and activates it away from the main thread because activation
    /// is a synchronous operation that can block while iOS negotiates the audio route.
    private func setupAVAudioSession() {
        let log = log

        DispatchQueue.global(qos: .utility).async {
            do {
                let audioSession = AVAudioSession.sharedInstance()
                try audioSession.setCategory(.playback, options: .mixWithOthers)
                try audioSession.setActive(true)
            } catch let error {
                trace("in init, could not set AVAudioSession category to playback and mixwithOthers, error = %{public}@", log: log, category: ConstantsLog.categoryRootView, type: .error, error.localizedDescription)
            }
        }
    }
    
    // creates activeSensor, bgreadingsAccessor, calibrationsAccessor, NightscoutSyncManager, soundPlayer, dexcomShareUploadManager, nightscoutFollowManager, alertManager, healthKitManager, bgReadingSpeaker, bluetoothPeripheralManager, calendarManager, housekeeper, contactImageManager
    private func setupApplicationData() {
        
        // setup Trace
        Trace.initialize(coreDataManager: coreDataManager)
        
        // if coreDataManager is nil then there's no reason to continue
        guard let coreDataManager = coreDataManager else {
            fatalError("in setupApplicationData, coreDataManager == nil")
        }

        migrateStoredAlertSnoozePeriodsToReducedOptionsIfNeeded(coreDataManager: coreDataManager)
        
        // get currently active sensor
        TherapyMetricsManager.shared.configure(coreDataManager: coreDataManager) { [weak self] in
            let policy = UserDefaults.standard.dataFlowPolicy
            if policy.importsTherapyFromCareLink { return CareLinkAccountState.shared.snapshot.aidStatus }
            return policy.importsStatusFromNightscout ? self?.nightscoutSyncManager?.deviceStatus.aidStatus : nil
        }
        if therapyMetricsObserver == nil {
            therapyMetricsObserver = NotificationCenter.default.addObserver(forName: TherapyMetricsManager.changed, object: nil, queue: .main) { [weak self] _ in
                Task { @MainActor [weak self] in
                    if UIApplication.shared.applicationState == .active { self?.publishRootHomeState() }
                    self?.publishTherapyMetricsIfNeeded()
                }
            }
        }
        activeSensor = SensorsAccessor.init(coreDataManager: coreDataManager).fetchActiveSensor()
        
        // instantiate bgReadingsAccessor
        bgReadingsAccessor = BgReadingsAccessor(coreDataManager: coreDataManager)
        guard let bgReadingsAccessor = bgReadingsAccessor else {
            fatalError("in setupApplicationData, failed to initialize bgReadings")
        }
        
        // instantiate calibrations
        calibrationsAccessor = CalibrationsAccessor(coreDataManager: coreDataManager)
        
        // instanstiate Housekeeper
        houseKeeper = HouseKeeper(coreDataManager: coreDataManager)
        
        // setup nightscout synchronizer
        nightscoutSyncManager = NightscoutSyncManager(coreDataManager: coreDataManager, messageHandler: { (title:String, message:String) in
            self.presentAlert(title: title, message: message)
        })
        
        // instantiate treatment entry accessor
        treatmentEntryAccessor = TreatmentEntryAccessor(coreDataManager: coreDataManager)
        
        // setup SoundPlayer
        soundPlayer = SoundPlayer()
        
        // setup FollowManager
        guard let soundPlayer = soundPlayer else { fatalError("in setupApplicationData, this looks very in appropriate, shame")}
        
        // setup nightscoutmanager
        nightscoutFollowManager = NightscoutFollowManager(
            coreDataManager: coreDataManager,
            followerDelegate: self,
            backgroundKeepAliveManager: followerBackgroundKeepAliveManager
        )
        
        // Restore the saved sensor details because the display start date is cleared at launch.
        sensorExpirySourceSnapshot = sensorExpiryReminderManager.snapshot
        configureSensorExpiryObservers()

        // setup libreLinkUpFollowManager
        libreLinkUpFollowManager = LibreLinkUpFollowManager(
            coreDataManager: coreDataManager,
            followerDelegate: self,
            backgroundKeepAliveManager: followerBackgroundKeepAliveManager
        )
        
        // setup dexcomShareFollowManager
        dexcomShareFollowManager = DexcomShareFollowManager(
            coreDataManager: coreDataManager,
            followerDelegate: self,
            backgroundKeepAliveManager: followerBackgroundKeepAliveManager
        )

        // setup medtrumEasyViewFollowManager
        medtrumEasyViewFollowManager = MedtrumEasyViewFollowManager(
            coreDataManager: coreDataManager,
            followerDelegate: self,
            backgroundKeepAliveManager: followerBackgroundKeepAliveManager
        )

        // setup calendarFollowManager
        calendarFollowManager = CalendarFollowManager(
            coreDataManager: coreDataManager,
            followerDelegate: self,
            backgroundKeepAliveManager: followerBackgroundKeepAliveManager
        )

        // Set up CareLink beside the other followers so it shares delegate and heartbeat behavior.
        careLinkFollowManager = CareLinkFollowManager(
            coreDataManager: coreDataManager,
            followerDelegate: self,
            backgroundKeepAliveManager: followerBackgroundKeepAliveManager
        )

        // setup loop follow manager
        loopFollowManager = LoopFollowManager(coreDataManager: coreDataManager, followerDelegate: self)
        
        // setup healthkitmanager
        healthKitManager = HealthKitManager(coreDataManager: coreDataManager)
        
        // setup bgPostProcessingManager
        bgPostProcessingManager = BgPostProcessingManager(coreDataManager: coreDataManager, nightscoutSyncManager: nightscoutSyncManager, healthKitManager: healthKitManager)
        if UserDefaults.standard.enableSmoothing || UserDefaults.standard.enableLatestReadingSmoothing {
            bgPostProcessingManager?.refreshLiveReadingForCurrentSource(notify: false)
        }

        // setup sensor noise manager and refresh persisted values for the current algorithm version
        sensorNoiseManager = SensorNoiseManager(
            coreDataManager: coreDataManager,
            bgReadingsAccessor: bgReadingsAccessor,
            sensorHealthIssueManager: sensorHealthIssueManager
        )
        sensorNoiseManager?.update(activeSensor: activeSensor)
        
        // setup bgReadingSpeaker
        bgReadingSpeaker = BGReadingSpeaker(sharedSoundPlayer: soundPlayer, coreDataManager: coreDataManager)
        
        // Some App Store builds cannot support the OS-AID shared app group, so do not start
        // LoopManager and reset any persisted selection from an earlier build.
        if Bundle.main.disableLoopShare {
            UserDefaults.standard.loopShareType = .disabled
        } else {
            // setup loopManager
            loopManager = LoopManager(
                coreDataManager: coreDataManager,
                activeSensorIsAnubisProvider: { [weak self] in
                    self?.bluetoothPeripheralManager?.getCGMTransmitter()?.isAnubisG6() ?? false
                },
                metadataContextProvider: { [weak self] in
                    // A follower must not inherit status or calibration from a retained local CGM.
                    let activeSensor = UserDefaults.standard.isMaster ? self?.activeSensor : nil
                    let transmitter = UserDefaults.standard.isMaster ? self?.bluetoothPeripheralManager?.getCGMTransmitter() : nil
                    let peripheral = (transmitter as? BluetoothTransmitter).flatMap {
                        self?.bluetoothPeripheralManager?.getBluetoothPeripheral(for: $0)
                    }
                    // Raw-calibrated G5/G6 sessions do not use the transmitter's algorithm status.
                    // Firefly-only transmitters use it even if the saved algorithm preference is false.
                    let usesDexcomAlgorithm = transmitter.map { $0.isWebOOPEnabled() || !$0.nonWebOOPAllowed() } ?? false
                    let dexcomStatus = (usesDexcomAlgorithm ? (peripheral as? DexcomG5)?.sensorStatus : nil)
                        ?? (peripheral as? DexcomG7)?.sensorStatus
                    let dexcomAlgorithmState = dexcomStatus.flatMap { status in
                        DexcomAlgorithmState.allCases.first { $0.description == status }
                    }
                    let libreSensorState = (peripheral as? MiaoMiao)?.sensorState
                        ?? (peripheral as? Bubble)?.sensorState
                    let firstCalibration = activeSensor.flatMap {
                        self?.calibrationsAccessor?.firstCalibrationForActiveSensor(withActivesensor: $0)
                    }
                    let lastCalibration = activeSensor.flatMap {
                        self?.calibrationsAccessor?.lastCalibrationForActiveSensor(withActivesensor: $0)
                    }
                    return XDripCGMMetadataContext(
                        activeSensor: activeSensor,
                        transmitter: transmitter,
                        sensorHealthIssue: UserDefaults.standard.isMaster ? self?.sensorHealthIssueManager.visibleIssue : nil,
                        hasInitialCalibration: activeSensor == nil ? nil : firstCalibration != nil,
                        lastCalibrationAt: lastCalibration?.timeStamp,
                        dexcomAlgorithmState: dexcomAlgorithmState,
                        libreSensorState: libreSensorState
                    )
                }
            )
            // Publish the active glucose series and reconstruct Trio metadata after Core Data startup.
            loopManager?.share()
        }
        
        // setup dexcomShareUploadManager
        dexcomShareUploadManager = DexcomShareUploadManager(bgReadingsAccessor: bgReadingsAccessor, state: dexcomShareUploadState, messageHandler: { (title:String, message:String) in
            self.presentAlert(title: title, message: message)
        })
        dexcomShareUploadManager?.uploadLatestBgReadings(lastConnectionStatusChangeTimeStamp: lastConnectionStatusChangeTimeStamp())
        
        /// will be called by BluetoothPeripheralManager if cgmTransmitterType changed and/or webOOPEnabled value changed
        /// - function to be used in BluetoothPeripheralManager init function, and also immediately after having initiliazed BluetoothPeripheralManager (it will not get called from within BluetoothPeripheralManager because didSet function is not called from init
        // The callback also runs once while the manager reconstructs the saved source at launch.
        // Seed the comparison on that first invocation so the developer trace does not describe
        // ordinary startup as a source change. The Activity Log records the more precise Add,
        // Connect, Disconnect and Remove actions at their UI boundaries instead of duplicating them
        // here under the ambiguous phrase "source changed".
        var hasCapturedInitialTroubleshootingCGMSource = false
        var previousTroubleshootingCGMSource: TroubleshootingLogSource?
        let cgmTransmitterInfoChanged = {
            self.watchManager?.sensorLinkMayHaveChanged()
            if self.dexcomG6InitialCalibrationPolicy.requiredState != nil,
               self.bluetoothPeripheralManager?.getCGMTransmitter() as? CGMG5Transmitter !== self.dexcomG6CalibrationTransmitter {
                self.dexcomG6InitialCalibrationPolicy = DexcomG6InitialCalibrationPolicy()
                self.clearDexcomG6CalibrationPrompt()
            }
            // A callback can occur inside BluetoothPeripheralManager.init, before Swift has assigned
            // that finished manager to this coordinator. Do not seed the comparison with a false nil
            // source in that window or the following explicit initialization call would look like a
            // user selecting a CGM at every app launch.
            if let bluetoothPeripheralManager = self.bluetoothPeripheralManager {
                let currentTroubleshootingCGMSource = bluetoothPeripheralManager.getCGMTransmitter().map {
                    TroubleshootingLogSource(
                        directTransmitterType: $0.cgmTransmitterType(),
                        detailedDescription: $0.cgmTransmitterType().detailedDescription()
                    )
                }

                if hasCapturedInitialTroubleshootingCGMSource,
                   currentTroubleshootingCGMSource != previousTroubleshootingCGMSource {
                    if let source = currentTroubleshootingCGMSource {
                        trace(
                            "direct CGM source changed to %{public}@",
                            log: self.log,
                            category: ConstantsLog.categoryRootView,
                            type: .info,
                            source.name
                        )
                    } else {
                        trace(
                            "configured direct CGM was disconnected",
                            log: self.log,
                            category: ConstantsLog.categoryRootView,
                            type: .info
                        )
                    }
                }
                previousTroubleshootingCGMSource = currentTroubleshootingCGMSource
                hasCapturedInitialTroubleshootingCGMSource = true
            }

            // if cgmTransmitter not nil then reassign calibrator and set UserDefaults.standard.transmitterTypeAsString
            if let cgmTransmitter = self.bluetoothPeripheralManager?.getCGMTransmitter() {
                // reassign calibrator, even if the type of calibrator would not change
                self.calibrator = self.getCalibrator(cgmTransmitter: cgmTransmitter)
                
                // check if webOOPEnabled changed and if yes stop the sensor
                if let webOOPEnabled = self.webOOPEnabled, webOOPEnabled != cgmTransmitter.isWebOOPEnabled() {
                    trace("in cgmTransmitterInfoChanged, webOOPEnabled value changed to %{public}@, will stop the sensor", log: self.log, category: ConstantsLog.categoryRootView, type: .info, cgmTransmitter.isWebOOPEnabled().description)
                    
                    self.stopSensor(cGMTransmitter: cgmTransmitter, sendToTransmitter: false)
                }
                
                // check if nonFixedSlopeEnabled changed and if yes stop the sensor
                if let nonFixedSlopeEnabled = self.nonFixedSlopeEnabled, nonFixedSlopeEnabled != cgmTransmitter.isNonFixedSlopeEnabled() {
                    trace("in cgmTransmitterInfoChanged, nonFixedSlopeEnabled value changed to %{public}@, will stop the sensor", log: self.log, category: ConstantsLog.categoryRootView, type: .info, cgmTransmitter.isNonFixedSlopeEnabled().description)
                    
                    self.stopSensor(cGMTransmitter: cgmTransmitter, sendToTransmitter: false)
                }
                
                // check if cgmTransmitterType has changed, if yes reset transmitterBatteryInfo
                if let currentTransmitterType = UserDefaults.standard.cgmTransmitterType, currentTransmitterType != cgmTransmitter.cgmTransmitterType() {
                    UserDefaults.standard.transmitterBatteryInfo = nil
                }
                
                // check if the type of sensor supported by the cgmTransmitterType  has changed, if yes stop the sensor
                if let currentTransmitterType = UserDefaults.standard.cgmTransmitterType, currentTransmitterType.sensorType() != cgmTransmitter.cgmTransmitterType().sensorType() {
                    trace("in cgmTransmitterInfoChanged, sensorType value changed to %{public}@, will stop the sensor", log: self.log, category: ConstantsLog.categoryRootView, type: .info, cgmTransmitter.cgmTransmitterType().sensorType().rawValue)
                    
                    self.stopSensor(cGMTransmitter: cgmTransmitter, sendToTransmitter: false)
                }
                
                // assign the new value of webOOPEnabled
                self.webOOPEnabled = cgmTransmitter.isWebOOPEnabled()
                
                // assign the new value of nonFixedSlopeEnabled
                self.nonFixedSlopeEnabled = cgmTransmitter.isNonFixedSlopeEnabled()
                
                // change value of UserDefaults.standard.transmitterTypeAsString
                UserDefaults.standard.cgmTransmitterTypeAsString = cgmTransmitter.cgmTransmitterType().rawValue
                
                // Algorithm and transmitter identity changes can alter whether
                // BG adjustment is still allowed for the active master source.
                self.bgPostProcessingManager?.refreshSourceContext()
            }

            // Once presentation dependencies are ready, reflect transmitter selection immediately
            // instead of waiting for the regular Home refresh timer or the first connection.
            if self.rootTabStateModel?.dependencies != nil {
                self.publishRootHomeState()
            }
            
        }
        
        // setup bluetoothPeripheralManager
        bluetoothPeripheralManager = BluetoothPeripheralManager(coreDataManager: coreDataManager, cgmTransmitterDelegate: self, messageHandler: { title, message in
            self.presentAlert(title: title, message: message)
        }, heartBeatFunction: {
            self.loopFollowManager?.getReading()
            self.nightscoutFollowManager?.download()
            self.libreLinkUpFollowManager?.download()
            self.dexcomShareFollowManager?.download()
            self.medtrumEasyViewFollowManager?.download()
            self.calendarFollowManager?.download()
            // In heartbeat mode this tick owns CareLink cadence instead of its internal timer.
            self.careLinkFollowManager?.download()
        }, cgmTransmitterInfoChanged: cgmTransmitterInfoChanged, connectionPresentationChanged: { [weak self] in
            self?.publishRootHomeState()
            self?.watchManager?.sensorLinkMayHaveChanged()
        })
        
        // to initialize UserDefaults.standard.transmitterTypeAsString
        cgmTransmitterInfoChanged()
        
        // setup alertmanager
        alertManager = AlertManager(coreDataManager: coreDataManager, soundPlayer: soundPlayer)
        sensorExpiryIsReady = true
        reconcileSensorExpiryReminders()
        if let alertManager {
            sensorHealthIssueManager.configure(oneOffAlarmRaiser: alertManager)
        }
        
        // setup calendarManager
        calendarManager = CalendarManager(coreDataManager: coreDataManager)
        
        // setup contactImageManager
        contactImageManager = ContactImageManager(coreDataManager: coreDataManager)
        
        // initialize statisticsManager
        statisticsManager = StatisticsManager(coreDataManager: coreDataManager)
        
        // initialize watchManager
        watchManager = WatchManager(coreDataManager: coreDataManager, nightscoutSyncManager: nightscoutSyncManager!,
                                    singleLinkRecoveryEvents: DirectWatchLibre2Phone.recoveryEvents(),
                                    bluetoothPeripheralManager: bluetoothPeripheralManager)
        watchManager?.importDirectWatchReadings = { [weak self] readings in
            self?.importDirectWatchReadings(readings) ?? []
        }
        watchManager?.singleLink.readWatchCollectionAdjustment = { [weak self] binding in
            self?.bgPostProcessingManager?.watchCollectionAdjustment(forSensorID: binding.sensorSessionID)
        }
        
    }

    private func checkNotLoopingAlertWithLatestDeviceStatus() {
        guard let deviceStatus = nightscoutSyncManager?.deviceStatus else { return }
        _ = alertManager?.checkNotLoopingAlert(deviceStatus: NotLoopingDeviceStatus(deviceStatus: deviceStatus))
    }

    /// TEMPORARY MIGRATION: remove this function and its UserDefaults flag after the reduced
    /// snooze-duration options have shipped for a couple of versions.
    ///
    /// Existing AlertType records may contain a duration that the consolidated picker no longer
    /// offers. Each unsupported value is rounded down to the nearest supported duration so an
    /// upgrade never silently lengthens an alarm's configured snooze. Values below the new
    /// 10-minute minimum are clamped to 10 minutes because no lower supported option exists.
    private func migrateStoredAlertSnoozePeriodsToReducedOptionsIfNeeded(coreDataManager: CoreDataManager) {
        let userDefaults = UserDefaults.standard
        guard !userDefaults.didMigrateAlertSnoozePeriodsToReducedOptions else { return }

        let supportedDurations = ConstantsAlerts.snoozeValueMinutes
        guard let minimumDuration = supportedDurations.first else { return }

        let context = coreDataManager.mainManagedObjectContext
        var migrationSucceeded = false
        var migratedCount = 0

        context.performAndWait {
            do {
                let alertTypes: [AlertType] = try context.fetch(AlertType.fetchRequest())

                for alertType in alertTypes {
                    let storedDuration = Int(alertType.snoozeperiod)
                    guard !supportedDurations.contains(storedDuration) else { continue }

                    let migratedDuration = supportedDurations.last(where: { $0 <= storedDuration }) ?? minimumDuration
                    alertType.snoozeperiod = Int16(migratedDuration)
                    migratedCount += 1
                }

                if context.hasChanges {
                    try context.save()
                }

                migrationSucceeded = true
            } catch {
                trace(
                    "in migrateStoredAlertSnoozePeriodsToReducedOptionsIfNeeded, migration failed: %{public}@",
                    log: log,
                    category: ConstantsLog.categoryRootView,
                    type: .error,
                    error.localizedDescription
                )
            }
        }

        guard migrationSucceeded else { return }

        userDefaults.didMigrateAlertSnoozePeriodsToReducedOptions = true
        trace(
            "in migrateStoredAlertSnoozePeriodsToReducedOptionsIfNeeded, migrated %{public}d alert snooze periods",
            log: log,
            category: ConstantsLog.categoryRootView,
            type: .info,
            migratedCount
        )
    }

    private func synchronizeDetectedSensorStartDate(sensorAge: TimeInterval?, glucoseData: [GlucoseData], cgmTransmitter: CGMTransmitter, coreDataManager: CoreDataManager) {
        guard let sensorAge = sensorAge, cgmTransmitter.cgmTransmitterType().canDetectNewSensor() else { return }

        let referenceDate = glucoseData.map { $0.timeStamp }.max() ?? Date()
        let detectedStartDate = referenceDate.addingTimeInterval(-sensorAge)

        guard let activeSensor = activeSensor else {
            // no need to send to transmitter, because we received glucose data, so transmitter knows the sensor already
            startSensor(cGMTransmitter: cgmTransmitter, sensorStarDate: detectedStartDate, sensorCode: nil, coreDataManager: coreDataManager, sendToTransmitter: false)
            return
        }

        guard cgmTransmitter.cgmTransmitterType() == .dexcomG7 else { return }

        let sensorStartDateTolerance = TimeInterval(minutes: 5)
        guard abs(activeSensor.startDate.timeIntervalSince(detectedStartDate)) > sensorStartDateTolerance else { return }

        trace(
            "in synchronizeDetectedSensorStartDate, correcting Dexcom G7/ONE+/Stelo active sensor start date from %{public}@ to %{public}@ using transmitter sensor age",
            log: log,
            category: ConstantsLog.categoryRootView,
            type: .info,
            activeSensor.startDate.description(with: .current),
            detectedStartDate.description(with: .current)
        )

        // This is a date correction on the same Sensor, not a new session. Preserve its
        // adjustment history and settings, including the timestamp-based source identity.
        guard bgPostProcessingManager?.correctSensorStartDate(activeSensor, to: detectedStartDate) == true else { return }
        sensorNoiseManager?.update(activeSensor: activeSensor)
        reconcileSensorExpiryReminders()
    }
    
    /// Imports readings through the normal glucose path and acknowledges only saved samples.
    private func importDirectWatchReadings(_ incoming: [DirectWatchBgReading]) -> [String] {
        let earlier = watchManager.map { importEarlierSensorReadings(incoming, autoHandoff: $0.autoHandoff) } ?? ([], [])
        let readings = incoming.filter { !earlier.handled.contains($0.id) }
        let saved = earlier.saved + (!readings.isEmpty || incoming.isEmpty ? importActiveSensorReadings(readings) : [])
        watchManager?.autoHandoff.readingsImported(incoming.filter { saved.contains($0.id) })
        return saved
    }

    /// The Watch can deliver the last readings of a sensor after it was stopped, also when the next one was started. They complete
    /// the history, without alerts.
    func importEarlierSensorReadings(_ readings: [DirectWatchBgReading], autoHandoff: DirectWatchAutoHandoffPhone) -> (handled: Set<String>, saved: [String]) {
        guard UserDefaults.standard.isMaster, let coreDataManager, let bgReadingsAccessor else { return ([], []) }
        var handled = Set<String>()
        var saved = [String]()
        for group in autoHandoff.sort(readings, activeSensorID: activeSensor?.id).earlier {
            handled.formUnion(group.readings.map(\.id))
            guard uploadDestinationsAreKnown() else { continue }
            do {
                let context = coreDataManager.mainManagedObjectContext
                let times = group.readings.map(\.timeStamp)
                let stored = try bgReadingsAccessor.bgReadings(from: times.min()?.addingTimeInterval(-5 * 60), to: times.max()?.addingTimeInterval(5 * 60),
                                                               on: context, includingSuppressed: true, includingEndpoints: true)
                guard let result = try Self.insertEarlierWatchReadings(group.readings, sensorID: group.sensorID, deviceName: group.deviceName,
                                                                       receivedAt: Date(), context: context) else { continue }
                // The next sensor turns the five-minute setting off. Until then it still applies.
                BgPostProcessingManager.hideExtraReadings(result.inserted, among: stored)
                healthKitManager?.takeOverWatchReadings(result.inserted)
                guard coreDataManager.saveChangesSynchronously() else { continue }
                healthKitManager?.retryPendingBgReplacements()
                nightscoutSyncManager?.uploadAutomaticReadings()
                saved += result.confirmed
                guard !result.inserted.isEmpty else { continue }
                statisticsManager?.invalidate()
                rootHomeStateModel.invalidateCharts()
                trace("Direct to Watch import added %{public}@ readings of an earlier sensor", log: log, category: ConstantsLog.categoryRootView,
                      type: .info, result.inserted.count.description)
            } catch {
                trace("Direct to Watch import of an earlier sensor failed: %{public}@", log: log, category: ConstantsLog.categoryRootView,
                      type: .error, error.localizedDescription)
            }
        }
        if !saved.isEmpty { dexcomShareUploadManager?.uploadLatestBgReadings(lastConnectionStatusChangeTimeStamp: lastConnectionStatusChangeTimeStamp()) }
        return (handled, saved)
    }

    /// What the Watch sent went to the current destinations. Without a certain state it is imported later.
    private func uploadDestinationsAreKnown() -> Bool {
        let isNightscoutKnown = nightscoutSyncManager?.checkAutomaticDestination() ?? true
        let isShareKnown = dexcomShareUploadManager?.checkAutomaticDestination() ?? true
        return isNightscoutKnown && isShareKnown
    }

    /// Nil when the sensor no longer exists.
    static func insertEarlierWatchReadings(
        _ readings: [DirectWatchBgReading], sensorID: String, deviceName: String, receivedAt: Date, context: NSManagedObjectContext
    ) throws -> (confirmed: [String], inserted: [BgReading])? {
        guard let sensor = try SensorsAccessor.sensor(id: sensorID, in: context) else { return nil }
        let entries = readings.compactMap { reading in reading.overlapBounds.map { (reading: reading, bounds: $0) } }
            .sorted { $0.reading.timeStamp < $1.reading.timeStamp }
        guard let first = entries.map(\.bounds.lowerBound).min(), let last = entries.map(\.bounds.upperBound).max() else { return ([], []) }
        let request: NSFetchRequest<BgReading> = BgReading.fetchRequest()
        // A little earlier, for the slope of the first one.
        request.predicate = NSPredicate(format: "sensor == %@ AND timeStamp >= %@ AND timeStamp <= %@", sensor,
                                        first.addingTimeInterval(-15 * 60) as NSDate, last as NSDate)
        request.sortDescriptors = [NSSortDescriptor(key: #keyPath(BgReading.timeStamp), ascending: true)]
        var existing = try context.fetch(request)
        var calibrations = [Calibration]()
        var inserted = [BgReading]()
        for (reading, bounds) in entries {
            func isSent(_ service: DirectWatchUploadService) -> Bool { DirectWatchPhoneSettings.isSent(reading, to: service) }
            let idPrefix = BgReading.automaticWatchIDPrefix(for: reading)
            if let row = existing.first(where: { bounds.contains($0.timeStamp) && $0.canBeReading(withIDPrefix: idPrefix) }) {
                // As for the active sensor. Without it, Dexcom Share would skip the row after a change of the account.
                row.recordWatchCollection(at: receivedAt, collectedAt: reading.watchCollectedAt, isBackfill: reading.isWatchBackfill,
                                          allowsSharedCollection: false)
                BgReadingsAccessor.markAsSent(row, nightscout: isSent(.nightscout), dexcomShare: isSent(.dexcomShare),
                                              isAutomatic: true)
                continue
            }
            var previous = Array(existing.filter { $0.timeStamp < reading.timeStamp }.suffix(3).reversed())
            let row = NoCalibrator().createNewBgReading(rawData: reading.mgDl, timeStamp: reading.timeStamp, sensor: sensor, last3Readings: &previous,
                lastCalibrationsForActiveSensorInLastXDays: &calibrations, firstCalibration: nil, lastCalibration: nil, deviceName: deviceName,
                nsManagedObjectContext: context)
            if let idPrefix { row.id = idPrefix + row.id }
            row.valueIsFromWatch = true
            row.watchReceivedAt = receivedAt
            row.watchCollectedAt = reading.watchCollectedAt
            BgReadingsAccessor.markAsSent(row, nightscout: isSent(.nightscout), dexcomShare: isSent(.dexcomShare),
                                          isAutomatic: true)
            if let adjustment = reading.watchAdjustment { row.recordWatchAdjustment(adjustment) }
            row.phoneCollectedLive = false
            row.watchCollectedLive = NSNumber(value: !reading.isWatchBackfill)
            if reading.isWatchBackfill { row.backfilledAt = reading.watchCollectedAt }
            sensor.noiseHistoryIsComplete = false
            inserted.append(row)
            existing.insert(row, at: existing.firstIndex { $0.timeStamp > row.timeStamp } ?? existing.endIndex)
        }
        return (entries.map(\.reading.id), inserted)
    }

    private func importActiveSensorReadings(_ readings: [DirectWatchBgReading]) -> [String] {
        guard UserDefaults.standard.isMaster, let sensor = activeSensor, let coreDataManager, let bgReadingsAccessor else {
            if !readings.isEmpty {
                trace("Direct to Watch import unavailable: phone collection mode, active sensor or glucose store unavailable",
                      log: log, category: ConstantsLog.categoryRootView, type: .info)
            }
            return []
        }

        let batches = Self.importBatches(readings, configured: DirectWatchDexcomPhone.importableReadings(
            readings, calibrator: calibrator, configuration: DirectWatchSettings.configuration, activeSensor: sensor,
            peripheralManager: bluetoothPeripheralManager,
            sensorSessionIdentityData: UserDefaults.standard.dexcomSensorSessionIdentityData
        ), automatic: { automaticHandoffReadings(readings, sensor: sensor) }, manual: {
            watchManager?.singleLink.importableSingleLinkReadings($0, activeSensorID: sensor.id, sensorStartDate: sensor.startDate)
        })
        guard !batches.isEmpty else {
            if !readings.isEmpty {
                trace("Direct to Watch import unavailable: no verified source for the active sensor",
                      log: log, category: ConstantsLog.categoryRootView, type: .info)
            }
            return []
        }
        let count = batches.map(\.readings.count).reduce(0, +)
        if count < readings.count {
            trace("Direct to Watch import skipped %{public}@ readings during source, time or value validation",
                  log: log, category: ConstantsLog.categoryRootView, type: .info, (readings.count - count).description)
        }
        return batches.flatMap { persistWatchReadings($0, sensor: sensor, coreDataManager: coreDataManager, bgReadingsAccessor: bgReadingsAccessor) }
    }

    /// An earlier manual handoff of the same sensor can have left readings that arrive together with automatic ones.
    static func importBatches(_ readings: [DirectWatchBgReading], configured: DirectWatchImportBatch?, automatic: () -> DirectWatchImportBatch?,
                              manual: ([DirectWatchBgReading]) -> DirectWatchImportBatch?) -> [DirectWatchImportBatch] {
        if let configured { return [configured] }
        guard let automatic = automatic() else { return manual(readings).map { [$0] } ?? [] }
        let others = readings.filter { $0.isAutomatic != true }
        return [others.isEmpty ? nil : manual(others), automatic].compactMap { $0 }
    }

    /// A manual handoff that still collects checks its readings itself.
    private func automaticHandoffReadings(_ readings: [DirectWatchBgReading], sensor: Sensor) -> DirectWatchImportBatch? {
        guard let watchManager, watchManager.singleLink.verifiedCollectingSingleLinkGrant() == nil else { return nil }
        return watchManager.autoHandoff.sort(readings, activeSensorID: sensor.id).active
    }

    private struct WatchImportOverlap {
        let fetchBounds: ClosedRange<Date>
        /// What is stored now, with the neighbours that the five-minute setting looks at.
        var stored: [BgReading] = []
        private let boundsByGlucose: [ObjectIdentifier: ClosedRange<Date>]

        init?(ranges: [(glucose: GlucoseData, bounds: ClosedRange<Date>)]) {
            guard let lowerBound = ranges.map({ $0.bounds.lowerBound }).min(),
                  let upperBound = ranges.map({ $0.bounds.upperBound }).max() else { return nil }
            fetchBounds = lowerBound...upperBound
            boundsByGlucose = Dictionary(uniqueKeysWithValues: ranges.map { (ObjectIdentifier($0.glucose), $0.bounds) })
        }

        func matches(_ row: BgReading, for glucose: GlucoseData) -> Bool {
            boundsByGlucose[ObjectIdentifier(glucose)]?.contains(row.timeStamp) == true && row.canBeReading(withIDPrefix: glucose.automaticWatchIDPrefix)
        }
    }

    /// Returns the readings that are saved.
    func persistWatchReadings(_ batch: DirectWatchImportBatch, sensor: Sensor,
                              coreDataManager: CoreDataManager, bgReadingsAccessor: BgReadingsAccessor) -> [String] {
        // Phone receipt time explains provenance. Watch acquisition time alone determines
        // backfill, so an hour of offline delivery does not label normal samples as backfill.
        let receivedAt = Date()
        // The user can have applied changes on the iPhone that the Watch didn't know yet. In an automatic handoff each one counts from
        // its start, or an old adjustment could hide a low.
        let ownAdjustment = bgPostProcessingManager?.adjustmentForWatchReadings(forSensorID: sensor.id)
        let prepared = batch.readings.compactMap { reading -> (reading: DirectWatchBgReading, glucose: GlucoseData, bounds: ClosedRange<Date>)? in
            guard let bounds = reading.overlapBounds else { return nil }
            let glucose = GlucoseData(timeStamp: reading.timeStamp, glucoseLevelRaw: reading.mgDl,
                                      backfilledAt: reading.isWatchBackfill ? reading.watchCollectedAt : nil)
            glucose.valueIsFromWatch = true
            glucose.watchReceivedAt = receivedAt
            glucose.watchCollectedAt = reading.watchCollectedAt
            glucose.watchNightscoutOwned = DirectWatchPhoneSettings.isSent(reading, to: .nightscout)
            glucose.watchDexcomShareOwned = DirectWatchPhoneSettings.isSent(reading, to: .dexcomShare)
            glucose.watchAdjustment = reading.watchAdjustment
            if reading.isAutomatic == true, reading.watchAdjustment != nil, let adjustment = ownAdjustment?(reading) {
                glucose.watchAdjustment = adjustment
                glucose.hasOutdatedWatchAdjustment = glucose.watchAdjustment != reading.watchAdjustment
            }
            glucose.automaticWatchIDPrefix = BgReading.automaticWatchIDPrefix(for: reading)
            return (reading, glucose, bounds)
        }
        guard var overlap = WatchImportOverlap(ranges: prepared.map({ ($0.glucose, $0.bounds) })) else { return [] }
        let hasAutomaticReadings = prepared.contains { $0.reading.isAutomatic == true }
        guard !hasAutomaticReadings || uploadDestinationsAreKnown() else { return [] }
        do {
            overlap.stored = try bgReadingsAccessor.bgReadings(from: overlap.fetchBounds.lowerBound.addingTimeInterval(-5 * 60),
                to: overlap.fetchBounds.upperBound.addingTimeInterval(5 * 60), on: coreDataManager.mainManagedObjectContext,
                includingSuppressed: true, includingEndpoints: true)
        } catch {
            // Otherwise a reading that is stored already would be stored again. The Watch sends them again later.
            trace("Direct to Watch import could not read the glucose store", log: log, category: ConstantsLog.categoryRootView, type: .error)
            return []
        }
        var data = prepared.map(\.glucose).sorted { $0.timeStamp > $1.timeStamp }
        let live = !batch.historyOnly && prepared.contains {
            !$0.reading.isWatchBackfill && receivedAt.timeIntervalSince($0.reading.timeStamp) <= ConstantsDirectWatch.readingDelayedAfter
        }
        processNewGlucoseData(glucoseData: &data, sensorAge: nil, allowLiveDownstream: live,
                              watchImportOverlap: overlap, watchImportSource: batch.source)
        // A saved duplicate is also acknowledged: it confirms secondary Watch collection
        // without replacing the source/value already supplied by the iPhone.
        guard coreDataManager.saveChangesSynchronously() else {
            trace("Direct to Watch import could not save the glucose store", log: log, category: ConstantsLog.categoryRootView, type: .error)
            return []
        }
        let stored = bgReadingsAccessor.getBgReadings(from: overlap.fetchBounds.lowerBound, to: overlap.fetchBounds.upperBound,
            on: coreDataManager.mainManagedObjectContext, includingSuppressed: true, includingEndpoints: true)
            .filter { $0.sensor == sensor && $0.rawData != 0 }
        let confirmed = prepared.filter { entry in stored.contains { overlap.matches($0, for: entry.glucose) } }
            .map { $0.reading }
        // Before the Watch hears that they are saved.
        if hasAutomaticReadings {
            healthKitManager?.retryPendingBgReplacements()
            // Nightscout has these from the Watch with an old adjustment.
            let outdated = prepared.map(\.glucose).filter { $0.hasOutdatedWatchAdjustment && $0.watchNightscoutOwned }
            let rows = stored.filter { row in row.isAutomaticWatchReading && outdated.contains { overlap.matches(row, for: $0) } }
            if !rows.isEmpty {
                nightscoutSyncManager?.replaceBgReadingsInNightscout(bgReadings: rows.filter { !$0.isSuppressedByFiveMinuteCadence },
                                                                     bgReadingsToDelete: rows.filter(\.isSuppressedByFiveMinuteCadence))
            }
            nightscoutSyncManager?.uploadAutomaticReadings()
        }
        if !confirmed.isEmpty {
            dexcomShareUploadManager?.uploadLatestBgReadings(lastConnectionStatusChangeTimeStamp: lastConnectionStatusChangeTimeStamp())
        }
        if batch.historyOnly { return confirmed.map(\.id) }
        // Trio checks source communication separately from glucose freshness. Watch imports
        // bypass the iPhone BLE callback, so its old contact time can otherwise stay stale.
        // Use recent Watch acquisition time, never phone sync time. Old buffered batches and
        // legacy readings without acquisition time must not advertise a fresh connection.
        let latestWatchContact = confirmed.compactMap(\.watchCollectedAt).filter {
            $0.timeIntervalSince1970.isFinite
                && receivedAt.timeIntervalSince($0) <= ConstantsDirectWatch.readingDelayedAfter
                && $0 <= receivedAt.addingTimeInterval(60)
        }.max()
        if let latestWatchContact {
            // Allow the same small clock difference as native reading validation, but do not
            // publish a future connection time to Trio.
            loopManager?.shareMetadata(lastCommunicationAt: min(latestWatchContact, receivedAt))
        }
        return confirmed.map(\.id)
    }

    /// process new glucose data received from transmitter.
    /// - parameters:
    ///     - glucoseData : array with new readings
    ///     - sensorAge : should be present only if it's the first reading(s) being processed for a specific sensor and is needed if it's a transmitterType that returns true to the function canDetectNewSensor
    private func processNewGlucoseData(glucoseData: inout [GlucoseData], sensorAge: TimeInterval?, allowLiveDownstream: Bool = true,
                                       watchImportOverlap: WatchImportOverlap? = nil, watchImportSource: DirectWatchImportBatch.Source? = nil) {
        // Handoff suspends the phone transmitter. A verified Watch source is already calibrated.
        let cgmTransmitter = watchImportSource == nil ? bluetoothPeripheralManager?.getCGMTransmitter() : nil
        guard let calibrationsAccessor, let coreDataManager,
              let transmitterType = watchImportSource?.transmitterType ?? cgmTransmitter?.cgmTransmitterType() else {
            trace("in processNewGlucoseData, calibrationsAccessor or coreDataManager or cgmTransmitter is nil", log: log, category: ConstantsLog.categoryRootView, type: .error)
            return
        }
        let isDexcomG7Backfill = !allowLiveDownstream && cgmTransmitter is CGMG7Transmitter
        var collectionProvenanceChanged = false
        defer {
            // A duplicate-only cycle creates no reading and normally never saves here.
            // Persist the shared-collector confirmation and notify the readings list anyway.
            if collectionProvenanceChanged { _ = coreDataManager.saveChangesSynchronously() }
        }
        
        if let cgmTransmitter {
            synchronizeDetectedSensorStartDate(sensorAge: sensorAge, glucoseData: glucoseData, cgmTransmitter: cgmTransmitter, coreDataManager: coreDataManager)
        }
        
        guard glucoseData.count > 0 else {
            trace("in processNewGlucoseData, glucoseData.count = 0", log: log, category: ConstantsLog.categoryRootView, type: .info)
            return
        }
        
        // also for cases where calibration is not needed, we go through this code
        let readingCalibrator: Calibrator? = watchImportSource == nil ? calibrator : NoCalibrator()
        if let activeSensor = activeSensor, let calibrator = readingCalibrator, let bgReadingsAccessor = bgReadingsAccessor {
            trace("in processNewGlucoseData, calibrator = %{public}@", log: log, category: ConstantsLog.categoryRootView, type: .info, calibrator.description())

            let previousVisibleReadingTimeStamp = latestVisibleReadingTimeStamp()
            
            // initialize help variables
            var lastCalibrationsForActiveSensorInLastXDays = calibrationsAccessor.getLatestCalibrations(howManyDays: 4, forSensor: activeSensor)
            let firstCalibrationForActiveSensor = calibrationsAccessor.firstCalibrationForActiveSensor(withActivesensor: activeSensor)
            let lastCalibrationForActiveSensor = calibrationsAccessor.lastCalibrationForActiveSensor(withActivesensor: activeSensor)
            
            // was a new reading created or not ?
            var newReadingCreated = false
            var acceptedReadings: [(reading: BgReading, acceptedAt: Date)] = []
            
            if isDexcomG7Backfill {
                do {
                    acceptedReadings = try Self.saveG7Backfill(glucoseData, sensor: activeSensor,
                        deviceName: cgmTransmitter.flatMap { getCGMTransmitterDeviceName(for: $0) }, coreDataManager: coreDataManager)
                    trace("G7 Backfill storage received=%{public}d inserted=%{public}d saved=true",
                          log: log, category: ConstantsLog.categoryCGMG7, type: .info, glucoseData.count, acceptedReadings.count)
                    newReadingCreated = !acceptedReadings.isEmpty
                    if newReadingCreated { statisticsManager?.invalidate() }
                } catch {
                    trace("G7 Backfill storage received=%{public}d saved=false error=%{public}@",
                          log: log, category: ConstantsLog.categoryCGMG7, type: .error, glucoseData.count, error.localizedDescription)
                    return
                }
            } else {
                // assign value of timeStampLastBgReading
                var timeStampLastBgReading = Date(timeIntervalSince1970: 0)
                if let lastReading = bgReadingsAccessor.last(forSensor: nil, includingSuppressed: true) {
                    timeStampLastBgReading = lastReading.timeStamp
                }

                let isLibre3 = transmitterType == .Libre3
                let allowsSharedCollection = !isLibre3 && transmitterType != .Libre2
                let coalescesOverlappingReadings = cgmTransmitter is CGMG5Transmitter || cgmTransmitter is CGMG7Transmitter
                    || (watchImportSource != nil && watchImportOverlap != nil)
                let duplicateReadingWindow = isLibre3 ? TimeInterval(10) : ConstantsDirectWatch.nativeReadingDuplicateWindow
                var existingBgReadingsInIncomingRange = [BgReading]()

                if let watchImportOverlap {
                    existingBgReadingsInIncomingRange = watchImportOverlap.stored.filter { watchImportOverlap.fetchBounds.contains($0.timeStamp) }
                } else if let oldestIncomingTimeStamp = glucoseData.map(\.timeStamp).min(),
                          let newestIncomingTimeStamp = glucoseData.map(\.timeStamp).max() {
                    existingBgReadingsInIncomingRange = bgReadingsAccessor.getBgReadings(from: oldestIncomingTimeStamp.addingTimeInterval(-duplicateReadingWindow), to: newestIncomingTimeStamp.addingTimeInterval(duplicateReadingWindow), on: coreDataManager.mainManagedObjectContext, includingSuppressed: true)
                }

                // initialize latest3BgReadings
                var latest3BgReadings = bgReadingsAccessor.getLatestBgReadings(
                    limit: 3, howOld: nil, forSensor: activeSensor, ignoreRawData: false, ignoreCalculatedValue: false, includingSuppressed: true
                )

                // iterate through array, elements are ordered by timestamp, first is the youngest, we need to start with the oldest
                for (index, glucose) in glucoseData.enumerated().reversed() {
                    // we only add new glucose values if 5 minutes - 10 seconds younger than latest already existing reading, or, if it's the latest, it needs to be just younger
                    let checktimestamp = Date(timeInterval: 5.0 * 60.0 - 10.0, since: timeStampLastBgReading)
                    let matchingReading = existingBgReadingsInIncomingRange.filter {
                        guard $0.sensor == activeSensor else { return false }
                        return watchImportOverlap?.matches($0, for: glucose)
                            ?? (abs($0.timeStamp.timeIntervalSince(glucose.timeStamp)) <= duplicateReadingWindow)
                    }.min {
                        abs($0.timeStamp.timeIntervalSince(glucose.timeStamp)) < abs($1.timeStamp.timeIntervalSince(glucose.timeStamp))
                    }
                    let existingReadingInSameSlot = matchingReading != nil
                    // Native Dexcom cycles and verified Watch slots can overlap stored readings.
                    let duplicateReading = coalescesOverlappingReadings && existingReadingInSameSlot
                    if duplicateReading, glucose.valueIsFromWatch, let matchingReading, let receivedAt = glucose.watchReceivedAt {
                        let replacesPhoneBackfill = !allowsSharedCollection && !matchingReading.valueIsFromWatch
                            && matchingReading.phoneCollectedLive?.boolValue == false && !glucose.isHistoricalCollection
                        matchingReading.recordWatchCollection(at: receivedAt, collectedAt: glucose.watchCollectedAt,
                                                               isBackfill: glucose.isHistoricalCollection,
                                                               allowsSharedCollection: allowsSharedCollection)
                        // A live Watch reading takes precedence over a phone-recovered copy of the same Libre minute.
                        if replacesPhoneBackfill, let watchAdjustment = glucose.watchAdjustment {
                            matchingReading.rawData = glucose.glucoseLevelRaw
                            matchingReading.calculatedValue = glucose.glucoseLevelRaw
                            matchingReading.recordWatchAdjustment(watchAdjustment)
                            newReadingCreated = true
                            statisticsManager?.invalidate()
                        }
                        BgReadingsAccessor.markAsSent(matchingReading, nightscout: glucose.watchNightscoutOwned, dexcomShare: glucose.watchDexcomShareOwned,
                                                      isAutomatic: glucose.automaticWatchIDPrefix != nil)
                    } else if duplicateReading, !glucose.valueIsFromWatch, allowsSharedCollection,
                              matchingReading?.recordPhoneCollection(isBackfill: glucose.isHistoricalCollection) == true {
                        collectionProvenanceChanged = true
                    }

                    // Libre 3 reports live and historical samples explicitly at a one-minute cadence.
                    // Keep the five-minute slot fallback for transmitters that use it.
                    let isHistoricalGapFill = !existingReadingInSameSlot
                        && glucose.fillsHistoricalGap(for: transmitterType, slotCutoff: checktimestamp)

                    // timestamp of glucose being processed must be higher (ie more recent) than checktimestamp except if it's the last one (ie the first in the array), because there we don't care if it's less than 5 minutes different with the last but one
                    // adding 10 seconds to timeStampLastBgReading to handle case of G7, with backfills, because the array contains two times the same reading with a timestamp difference of a few seconds
                    // Preserve verified Libre Watch minutes even when a newer row arrived first
                    // through application context. Keep the existing cadence for iPhone Libre 2.
                    let retainsNativeMinutes = isLibre3 || (transmitterType == .Libre2 && glucose.valueIsFromWatch)
                    let shouldInsertReading: Bool
                    if retainsNativeMinutes {
                        shouldInsertReading = !existingReadingInSameSlot
                    } else {
                        shouldInsertReading = !duplicateReading && (glucose.timeStamp > checktimestamp || ((index == 0) && (glucose.timeStamp > timeStampLastBgReading.addingTimeInterval(10))) || isHistoricalGapFill)
                    }
                    if shouldInsertReading {
                        // check on glucoseLevelRaw > 0 because I've had a case where a faulty sensor was giving negative values
                        if glucose.glucoseLevelRaw > 0 {
                            var last3ReadingsForNewReading = latest3BgReadings

                            if isHistoricalGapFill || (retainsNativeMinutes && glucose.valueIsFromWatch && glucose.timeStamp < timeStampLastBgReading) {
                                last3ReadingsForNewReading = Array(existingBgReadingsInIncomingRange.filter { $0.timeStamp < glucose.timeStamp }.reversed().prefix(3))
                            }

                            let deviceName = watchImportSource?.deviceName ?? cgmTransmitter.flatMap { getCGMTransmitterDeviceName(for: $0) }
                            let newReading = calibrator.createNewBgReading(rawData: glucose.glucoseLevelRaw, timeStamp: glucose.timeStamp, sensor: activeSensor, last3Readings: &last3ReadingsForNewReading, lastCalibrationsForActiveSensorInLastXDays: &lastCalibrationsForActiveSensorInLastXDays, firstCalibration: firstCalibrationForActiveSensor, lastCalibration: lastCalibrationForActiveSensor, deviceName: deviceName, nsManagedObjectContext: coreDataManager.mainManagedObjectContext)
                            if let idPrefix = glucose.automaticWatchIDPrefix { newReading.id = idPrefix + newReading.id }
                            newReading.valueIsFromWatch = glucose.valueIsFromWatch
                            newReading.watchReceivedAt = glucose.watchReceivedAt
                            newReading.watchCollectedAt = glucose.watchCollectedAt
                            BgReadingsAccessor.markAsSent(newReading, nightscout: glucose.watchNightscoutOwned, dexcomShare: glucose.watchDexcomShareOwned,
                                                          isAutomatic: glucose.automaticWatchIDPrefix != nil)
                            if let watchAdjustment = glucose.watchAdjustment {
                                newReading.recordWatchAdjustment(watchAdjustment)
                            }
                            // Persist live participation separately from eventual recovery. A phone
                            // backfill after a Watch-only run must not change the collection icon.
                            newReading.phoneCollectedLive = NSNumber(value: !glucose.valueIsFromWatch && !glucose.isHistoricalCollection)
                            newReading.watchCollectedLive = NSNumber(value: glucose.valueIsFromWatch && !glucose.isHistoricalCollection)

                            // Native Libre 2 frames identify history separately from the legacy insertion window.
                            let inferredBackfill = transmitterType != .Libre2 && isHistoricalGapFill && !glucose.valueIsFromWatch
                            if let backfilledAt = glucose.backfilledAt ?? (inferredBackfill ? Date() : nil),
                               backfilledAt.timeIntervalSince(glucose.timeStamp) > ConstantsBloodGlucose.minimumSecondsToConsiderAsBackfillDelay {
                                newReading.backfilledAt = backfilledAt
                                // Rebuild noise history when delayed readings fill a period that was
                                // previously calculated without them.
                                activeSensor.noiseHistoryIsComplete = false
                            }

                            // Keep the acceptance time, but snapshot the Activity Log values only after
                            // adjustment and smoothing have completed for the incoming batch.
                            acceptedReadings.append((newReading, Date()))
                            trace(
                                "in processNewGlucoseData, new reading created, timestamp = %{public}@, calculatedValue = %{public}@",
                                log: self.log,
                                category: ConstantsLog.categoryRootView,
                                type: .debug,
                                newReading.timeStamp.description(with: .current),
                                newReading.calculatedValue.description.replacingOccurrences(of: ".", with: ",")
                            )

                            // save the newly created bgreading permenantly in coredata
                            // Those of an automatic handoff are saved together, once it is decided below which ones are hidden.
                            if glucose.automaticWatchIDPrefix == nil { coreDataManager.saveChanges() }
                            statisticsManager?.invalidate()

                            // a new reading was created
                            newReadingCreated = true

                            // set timeStampLastBgReading to new timestamp
                            if glucose.timeStamp > timeStampLastBgReading {
                                timeStampLastBgReading = glucose.timeStamp
                            }

                            existingBgReadingsInIncomingRange.append(newReading)
                            existingBgReadingsInIncomingRange.sort { $0.timeStamp < $1.timeStamp }

                            latest3BgReadings = bgReadingsAccessor.getLatestBgReadings(
                                limit: 3, howOld: nil, forSensor: activeSensor, ignoreRawData: false, ignoreCalculatedValue: false, includingSuppressed: true
                            )

                        } else {
                            trace("in processNewGlucoseData, reading skipped, rawValue <= 0, looks like a faulty sensor", log: self.log, category: ConstantsLog.categoryRootView, type: .info, troubleshooting: .standard(.sensor(.unusableReading)))
                        }
                    }
                }

            }

            // if a new reading is created, create either initial calibration request or bgreading notification - upload to nightscout and check alerts
            if newReadingCreated {
                let automaticReadings = acceptedReadings.map(\.reading).filter(\.isAutomaticWatchReading)
                BgPostProcessingManager.hideExtraReadings(automaticReadings, among: watchImportOverlap?.stored ?? [])
                // Only the new ones. The user can have deleted an earlier one in Apple Health.
                healthKitManager?.takeOverWatchReadings(automaticReadings)
                let shouldProcessDownstream = bgPostProcessingManager?.processLatestReadings(
                    previousVisibleReadingTimeStamp: previousVisibleReadingTimeStamp
                ).shouldProcessDownstream ?? BgReadingDownstreamPolicy.shouldProcess(
                    previousVisibleReadingTimeStamp: previousVisibleReadingTimeStamp,
                    currentVisibleReadingTimeStamp: latestVisibleReadingTimeStamp()
                )
                for accepted in acceptedReadings {
                    TroubleshootingLogStore.shared.record(.standard(.glucoseAccepted(
                        mgDl: accepted.reading.finalValue,
                        source: TroubleshootingLogSource(directTransmitterType: transmitterType),
                        measuredAt: accepted.reading.timeStamp,
                        originalMgDl: accepted.reading.calculatedValue,
                        isBackfill: isDexcomG7Backfill ? true : nil
                    ), timestamp: accepted.acceptedAt))
                }

                // Suppressed source readings remain stored for post-processing context and diagnostics,
                // but only a newer visible reading may enter the app's downstream processing pipeline.
                if !allowLiveDownstream {
                    if isDexcomG7Backfill {
                        rootHomeStateModel.invalidateCharts()
                        let recovered = acceptedReadings.map(\.reading).filter { !$0.isSuppressedByFiveMinuteCadence }
                        nightscoutSyncManager?.uploadRecoveredDexcomReadings(recovered)
                        healthKitManager?.replaceBgReadingsInHealthKit(bgReadings: recovered)
                        dexcomShareUploadManager?.uploadLatestBgReadings(lastConnectionStatusChangeTimeStamp: lastConnectionStatusChangeTimeStamp())
                        // Share restored recent history only when the current published reading is still current.
                        if let previousVisibleReadingTimeStamp, previousVisibleReadingTimeStamp == latestVisibleReadingTimeStamp() {
                            loopManager?.share()
                        }
                    }
                    updateLabelsAndChart(overrideApplicationState: false)
                    updateLiveActivityAndWidgets(forceRestart: false)
                    watchManager?.updateWatchApp(forceComplicationUpdate: false)
                    nightscoutSyncManager?.uploadLatestBgReadings(lastConnectionStatusChangeTimeStamp: lastConnectionStatusChangeTimeStamp())
                    healthKitManager?.storeBgReadings()
                    return
                }

                // Initial calibration needs raw readings before there is a calculated value to publish.
                let needsInitialCalibration = firstCalibrationForActiveSensor == nil && lastCalibrationForActiveSensor == nil
                    && cgmTransmitter?.isWebOOPEnabled() == false && cgmTransmitter?.overruleIsWebOOPEnabled() == false
                if needsInitialCalibration {
                    // there must be at least 2 readings
                    let latestReadings = bgReadingsAccessor.getLatestBgReadings(limit: 36, howOld: nil, forSensor: activeSensor, ignoreRawData: false, ignoreCalculatedValue: true, includingSuppressed: true)
                    
                    // Suppressed readings count towards the pair, but only an unsuppressed reading advances the timestamp.
                    if latestReadings.count > 1, BgReadingDownstreamPolicy.shouldProcess(
                        previousVisibleReadingTimeStamp: previousVisibleReadingTimeStamp,
                        currentVisibleReadingTimeStamp: latestReadings.first(where: { !$0.isSuppressedByFiveMinuteCadence })?.timeStamp
                    ) {
                        trace("in processNewGlucoseData, calibration : two readings received, no calibrations exist yet and not web oopenabled, request calibation to user", log: self.log, category: ConstantsLog.categoryRootView, type: .info)
                        
                        createInitialCalibrationRequest()
                    }
                }

                guard shouldProcessDownstream else { return }

                sensorNoiseManager?.update(activeSensor: activeSensor)

                // Publish the final stored value before optional downstream consumers perform their work.
                updateLiveActivityAndWidgets(forceRestart: false)

                if !needsInitialCalibration {
                    // check alerts, create notification, set app badge
                    checkAlertsCreateNotificationAndSetAppBadge()
                    rootHomeStateModel.invalidateCharts()
                    
                    // update all text in  first screen
                    updateLabelsAndChart(overrideApplicationState: false)
                    
                    updatePumpAndAIDStatusViews()
                    
                    // update mini-chart
                    updateMiniChart()
                    
                    // update statistics related outlets
                    updateStatistics()
                    
                    // update data source info
                    updateDataSourceInfo()
                }
                
                // Always run the normal latest-reading Nightscout upload path.
                // Historical rewrites may queue an overlapping direct upload until
                // their exact deletions and updates finish. Automatic smoothing
                // leaves the newest reading to this normal path.
                nightscoutSyncManager?.uploadLatestBgReadings(lastConnectionStatusChangeTimeStamp: lastConnectionStatusChangeTimeStamp())
                
                nightscoutSyncManager?.syncAllWithNightscout()
                
                healthKitManager?.storeBgReadings()
                
                bgReadingSpeaker?.speakNewReading(lastConnectionStatusChangeTimeStamp: lastConnectionStatusChangeTimeStamp())
                
                if watchImportSource == nil {
                    dexcomShareUploadManager?.uploadLatestBgReadings(lastConnectionStatusChangeTimeStamp: lastConnectionStatusChangeTimeStamp())
                }
                
                bluetoothPeripheralManager?.sendLatestReading()
                
                calendarManager?.processNewReading(lastConnectionStatusChangeTimeStamp: lastConnectionStatusChangeTimeStamp())
                
                contactImageManager?.processNewReading()
                
                loopManager?.share()
                
                watchManager?.updateWatchApp(forceComplicationUpdate: false)
            }
        }
    }
    
    /// closes the SwiftUI snooze screen if it is currently visible
    private func closeSnoozeScreen() {
        rootTabStateModel?.dismissSnooze()
    }
    
    /// used by observevalue for UserDefaults.KeysCharts
    private func evaluateUserDefaultsChange(keyPathEnumCharts: UserDefaults.KeysCharts) {
        // first check keyValueObserverTimeKeeper
        switch keyPathEnumCharts {
        case UserDefaults.KeysCharts.chartWidthInHours :
            if !keyValueObserverTimeKeeper.verifyKey(forKey: keyPathEnumCharts.rawValue, withMinimumDelayMilliSeconds: 200) {
                return
            }
        }
        
        switch keyPathEnumCharts {
        case UserDefaults.KeysCharts.chartWidthInHours:
            publishRootHomeState()
        }
    }
    
    /// used by observevalue for UserDefaults.Key
    private func evaluateUserDefaultsChange(keyPathEnum: UserDefaults.Key) {
        // first check keyValueObserverTimeKeeper
        switch keyPathEnum {
        case UserDefaults.Key.isMaster, UserDefaults.Key.multipleAppBadgeValueWith10, UserDefaults.Key.showReadingInAppBadge, UserDefaults.Key.followerBackgroundKeepAliveType, UserDefaults.Key.bloodGlucoseUnitIsMgDl, UserDefaults.Key.daysToUseStatistics, UserDefaults.Key.showMiniChart, UserDefaults.Key.activeSensorStartDate :
            // transmittertype change triggered by user, should not be done within 200 ms
            if !keyValueObserverTimeKeeper.verifyKey(forKey: keyPathEnum.rawValue, withMinimumDelayMilliSeconds: 200) {
                return
            }
            
        default:
            break
        }
        
        switch keyPathEnum {
        case UserDefaults.Key.isMaster:
            changeButtonsStatusTo(enabled: UserDefaults.standard.isMaster)
            bgPostProcessingManager?.refreshSourceContext()
            
            guard let cgmTransmitter = self.bluetoothPeripheralManager?.getCGMTransmitter() else {break}
            
            // need to check this in order to disable live activities in follower mode
            updateLiveActivityAndWidgets(forceRestart: false)
            
            // no sensor needed in follower mode, stop it
            stopSensor(cGMTransmitter: cgmTransmitter, sendToTransmitter: false)
            
        case UserDefaults.Key.showReadingInNotification:
            if !UserDefaults.standard.showReadingInNotification {
                // remove existing notification if any
                UNUserNotificationCenter.current().removeDeliveredNotifications(withIdentifiers: [ConstantsNotifications.NotificationIdentifierForBgReading.bgReadingNotificationRequest])
            }
            
        case UserDefaults.Key.multipleAppBadgeValueWith10, UserDefaults.Key.showReadingInAppBadge, UserDefaults.Key.bloodGlucoseUnitIsMgDl, UserDefaults.Key.followerBackgroundKeepAliveType:
            // if showReadingInAppBadge = false, means user set it from true to false
            // set the app badge to 0. This will cause removal of the badge counter, but also removal of any existing notification on the screen
            if !UserDefaults.standard.showReadingInAppBadge || (!UserDefaults.standard.isMaster && UserDefaults.standard.followerBackgroundKeepAliveType == .disabled) {
                // applicationIconBadgeNumber has been deprecated for iOS17 but as we currently have a minimum deployment target of iOS15, let's add a conditional check
                UNUserNotificationCenter.current().setBadgeCount(0)
            }
            
            // make sure that any pending (i.e. already scheduled in the future) missed reading notifications are removed
            if !UserDefaults.standard.isMaster && UserDefaults.standard.followerBackgroundKeepAliveType == .disabled {
                UNUserNotificationCenter.current().removePendingNotificationRequests(withIdentifiers: [ConstantsNotifications.NotificationIdentifiersForAlerts.missedReadingAlert])
            }
            
            // also update Watch App with the new values. (Only really needed for unit change between mg/dl and mmol/l)
            watchManager?.updateWatchApp(forceComplicationUpdate: false)
            
            // this will trigger update of app badge, will also create notification, but as app is most likely in foreground, this won't show up
            createBgReadingNotificationAndSetAppBadge(overrideShowReadingInNotification: true)
            
            updateLiveActivityAndWidgets(forceRestart: false)
            
        case UserDefaults.Key.liveActivitiesEnabled, UserDefaults.Key.liveActivityType, UserDefaults.Key.carPlayLiveActivityType, UserDefaults.Key.liveActivityShowIOBCOB, UserDefaults.Key.allowStandByHighContrast, UserDefaults.Key.forceStandByBigNumbers:
            // check and configure the live activity and widgets if applicable
            updateLiveActivityAndWidgets(forceRestart: false)
            
        case UserDefaults.Key.nightscoutFollowType, UserDefaults.Key.therapyDataSourceType:
            // check and configure the live activity if applicable
            updateLiveActivityAndWidgets(forceRestart: false)

            // Therapy ownership changes pump and OS-AID visibility independently of glucose.
            updatePumpAndAIDStatusViews()
            
            watchManager?.updateWatchApp(forceComplicationUpdate: false)
            
        case UserDefaults.Key.urgentLowMarkValue, UserDefaults.Key.lowMarkValue, UserDefaults.Key.highMarkValue, UserDefaults.Key.urgentHighMarkValue, UserDefaults.Key.nightscoutTreatmentsUpdateCounter:
            // redraw chart is necessary
            updateChartWithResetEndDate()
            
            // redraw mini-chart
            updateMiniChart()
            
            // update Watch App with the new objective values
            watchManager?.updateWatchApp(forceComplicationUpdate: false)
            
            updateLiveActivityAndWidgets(forceRestart: false)
            
        case UserDefaults.Key.showMiniChart:
            publishRootHomeState()
            
        case UserDefaults.Key.miniChartHoursToShow:
            // redraw mini-chart
            updateMiniChart()
            
        case UserDefaults.Key.daysToUseStatistics, UserDefaults.Key.showStatistics, UserDefaults.Key.statisticsUseHbA1c, UserDefaults.Key.useIFCCA1C:
            updateStatistics()
            
        case UserDefaults.Key.showTreatmentsOnChart:
            updateChartWithResetEndDate()

        case UserDefaults.Key.showOriginalBGReadings:
            rootHomeStateModel.invalidateCharts()

        case UserDefaults.Key.showSensorNoise:
            publishRootHomeState()
            watchManager?.updateWatchApp(forceComplicationUpdate: false)
            updateLiveActivityAndWidgets(forceRestart: false)
            updateChartWithResetEndDate()

        case UserDefaults.Key.sensorNoiseSensitivity:
            publishRootHomeState()
            updateChartWithResetEndDate()

        case UserDefaults.Key.showClockWhenScreenIsLocked:
            // refresh screenLock function if it is currently activated in order to show/hide the clock as requested
            if screenIsLocked {
                screenLockUpdate(enabled: true)
            }
            
        case UserDefaults.Key.stopActiveSensor:
            // if stopActiveSensor wasn't changed to true then no further processing
            if UserDefaults.standard.stopActiveSensor {
                sensorStopDetected()
                UserDefaults.standard.activeSensorStartDate = nil
                updateDataSourceInfo()
                UserDefaults.standard.stopActiveSensor = false
            }
            
        case UserDefaults.Key.timeStampOfLastHeartBeat:
            updateDataSourceInfo()
            // warm-up can start or finish without a new glucose reading
            if liveActivitySensorWarmupEndDate() != nil || LiveActivityManager.shared.contentStateForPreview?.sensorWarmupEndDate != nil {
                updateLiveActivityAndWidgets(forceRestart: false)
            }
            
        case UserDefaults.Key.updateSnoozeStatus:
            updateSnoozeStatus()
            
        case UserDefaults.Key.enableAdjustment, UserDefaults.Key.enableSmoothing:
            updatePostProcessingStatus()
            
        case UserDefaults.Key.followerDataSourceType,
             UserDefaults.Key.nightscoutUrl,
             UserDefaults.Key.nightscoutToken,
             UserDefaults.Key.nightscoutAPIKey,
             UserDefaults.Key.libreLinkUpEmail,
             UserDefaults.Key.libreLinkUpPassword,
             UserDefaults.Key.followerPatientName,
             UserDefaults.Key.dexcomShareAccountName,
             UserDefaults.Key.dexcomSharePassword,
             UserDefaults.Key.medtrumEasyViewEmail,
             UserDefaults.Key.medtrumEasyViewPassword,
             UserDefaults.Key.medtrumEasyViewSelectedPatientUid:
            bgPostProcessingManager?.refreshSourceContext()
            
        default:
            break
        }
    }
    
    // MARK:- observe function
    
    override func observeValue(forKeyPath keyPath: String?, of object: Any?, change: [NSKeyValueChangeKey : Any]?, context: UnsafeMutableRawPointer?) {
        guard let keyPath = keyPath else {return}
        
        if let keyPathEnum = UserDefaults.Key(rawValue: keyPath) {
            evaluateUserDefaultsChange(keyPathEnum: keyPathEnum)
        } else if let keyPathEnumCharts = UserDefaults.KeysCharts(rawValue: keyPath) {
            evaluateUserDefaultsChange(keyPathEnumCharts: keyPathEnumCharts)
        }
    }
    
    // MARK: - SwiftUI Home Actions

    private func presentAlert(
        title: String,
        message: String,
        action: @escaping () -> Void = {}
    ) {
        rootTabStateModel?.presentAlert(title: title, message: message, action: action)
    }

    private func presentPicker(_ pickerViewData: PickerViewData) {
        rootTabStateModel?.presentPicker(pickerViewData)
    }

    private func makeRootHomeActions() -> RootHomeActions {
        RootHomeActions(
            toolbarLongPressActivated: {
                UIImpactFeedbackGenerator(style: .medium).impactOccurred()
            },
            refreshPumpAndLoopStatus: { [weak self] in
                self?.rootHomeStateModel.refreshPumpAndLoopStatus()
            },
            statisticsDaysChanged: { [weak self] days in
                self?.setStatisticsDaysFromRootHome(days)
            },
            cycleStatisticsType: { [weak self] in
                self?.cycleTimeInRangeTypeFromRootHome()
            },
            hideFollowerUrl: { [weak self] in
                self?.rootHomeStateModel.hideFollowerURL()
            }
        )
    }

    private func setStatisticsDaysFromRootHome(_ days: Int) {
        guard UserDefaults.standard.daysToUseStatistics != days else { return }

        UserDefaults.standard.daysToUseStatistics = days
    }

    private func cycleTimeInRangeTypeFromRootHome() {
        let previousTimeInRangeType = UserDefaults.standard.timeInRangeType

        if previousTimeInRangeType == TimeInRangeType.allCases.last {
            UserDefaults.standard.timeInRangeType = .standardRange
        } else {
            UserDefaults.standard.timeInRangeType = TimeInRangeType(rawValue: previousTimeInRangeType.rawValue + 1) ?? .tightRange
        }

        updateStatistics()
        publishRootHomeState()
    }

    private func publishRootHomeState() {
        guard hasStarted else { return }

        guard Thread.isMainThread else {
            DispatchQueue.main.async {
                self.publishRootHomeState()
            }

            return
        }

        rootHomeStateModel.refresh(
            activeSensor: activeSensor,
            isScreenLocked: screenIsLocked,
            usesScreenLockNightLayout: screenLockUsesNightLayout
        )
    }

    // MARK: - private helper functions
    
    /// creates notification
    private func createNotification(title: String?, body: String?, identifier: String, sound: UNNotificationSound?) {
        // Create Notification Content
        let notificationContent = UNMutableNotificationContent()
        
        // Configure NotificationContent title
        if let title = title {
            notificationContent.title = title
        }
        
        // Configure NotificationContent body
        if let body = body {
            notificationContent.body = body
        }
        
        // configure sound
        if let sound = sound {
            notificationContent.sound = sound
        }
        
        // Create Notification Request
        let notificationRequest = UNNotificationRequest(identifier: identifier, content: notificationContent, trigger: nil)
        
        // Add Request to User Notification Center
        UNUserNotificationCenter.current().add(notificationRequest) { (error) in
            if let error = error {
                trace("Unable to create notification %{public}@", log: self.log, category: ConstantsLog.categoryRootView, type: .error, error.localizedDescription)
            }
        }
    }
    
    /// will update the chart with endDate = currentDate
    /// - parameters:
    private func updateChartWithResetEndDate() {
        rootHomeStateModel.resetChartsToNow()
    }

    /// switch the main chart between the normal post processed view and a
    /// temporary original-only view while the adjustments button is held down
    private func setShowOriginalGlucoseChartPointsOnly(_ showOriginalGlucoseChartPointsOnly: Bool) {
        rootHomeStateModel.invalidateCharts()
    }
    
    /// launches timer that will do regular screen updates - and adds closure to ApplicationManager : when going to background, stop the timer, when coming to foreground, restart the timer
    ///
    /// should be called only once immediately after app start, ie in viewdidload
    private func setupUpdateLabelsAndChartTimer() {
        // set timeStampAppLaunch to now
        UserDefaults.standard.timeStampAppLaunch = Date()
        
        // this is the actual timer
        var updateLabelsAndChartTimer:Timer?
        
        // create closure to invalide the timer, if it exists
        let invalidateUpdateLabelsAndChartTimer = {
            if let updateLabelsAndChartTimer = updateLabelsAndChartTimer {
                updateLabelsAndChartTimer.invalidate()
            }
            
            updateLabelsAndChartTimer = nil
        }
        
        // create closure that launches the timer to update the first view every x seconds, and returns the created timer
        let createAndScheduleUpdateLabelsAndChartTimer:() -> Timer = {
            // check if timer already exists, if so invalidate it
            invalidateUpdateLabelsAndChartTimer()
            // now recreate, schedule and return
            return Timer.scheduledTimer(timeInterval: ConstantsHomeView.updateHomeViewIntervalInSeconds, target: self, selector: #selector(self.updateLabelsAndChart), userInfo: nil, repeats: true)
        }
        
        // call scheduleUpdateLabelsAndChartTimer function now so that it starts immediately after app launch
        updateLabelsAndChartTimer = createAndScheduleUpdateLabelsAndChartTimer()
        
        // updateLabelsAndChartTimer needs to be created when app comes back from background to foreground
        ApplicationManager.shared.addClosureToRunWhenAppWillEnterForeground(key: applicationManagerKeyCreateupdateLabelsAndChartTimer, closure: {
            updateLabelsAndChartTimer = createAndScheduleUpdateLabelsAndChartTimer()
            
            // Reset the chart when coming to the foreground. Refreshing here also prevents the
            // empty chart that can otherwise occasionally appear after returning to the app.
            self.updateLabelsAndChart(overrideApplicationState: true, forceReset: true)
        })
        
        // when app goes to background
        ApplicationManager.shared.addClosureToRunWhenAppDidEnterBackground(key: applicationManagerKeyInvalidateupdateLabelsAndChartTimerAndCloseSnoozeScreen, closure: {
            // If the snooze screen is visible when the app backgrounds, close it so
            // the alert snooze picker can still be shown when the app reopens.
            self.closeSnoozeScreen()
            
            // updateLabelsAndChartTimer needs to be invalidated when app goes to background
            invalidateUpdateLabelsAndChartTimer()
        })
    }
    
    /// opens an alert, that requests user to enter a calibration value, and calibrates
    /// - parameters:
    ///     - userRequested : if true, it's a requestCalibration initiated by user clicking on the calibrate button in the homescreen
    private func requestCalibration(userRequested:Bool, expectedDexcomInitialCalibrationState: DexcomAlgorithmState? = nil) {
        // unwrap calibrationsAccessor, coreDataManager , bgReadingsAccessor
        guard let calibrationsAccessor = calibrationsAccessor, let coreDataManager = self.coreDataManager, let bgReadingsAccessor = self.bgReadingsAccessor else {
            trace("in requestCalibration, calibrationsAccessor or coreDataManager or bgReadingsAccessor is nil, no further processing", log: log, category: ConstantsLog.categoryRootView, type: .error)
            
            return
        }
        
        // check that there's an active cgmTransmitter (not necessarily connected, just one that is created and configured with shouldconnect = true)
        guard let cgmTransmitter = self.bluetoothPeripheralManager?.getCGMTransmitter(), let bluetoothTransmitter = cgmTransmitter as? BluetoothTransmitter else {
            trace("in requestCalibration, calibrationsAccessor or cgmTransmitter is nil, no further processing", log: log, category: ConstantsLog.categoryRootView, type: .info)
            
            presentAlert(title: Texts_HomeView.info, message: Texts_HomeView.theresNoCGMTransmitterActive)
            
            return
        }
        
        // check if sensor active and if not don't continue
        guard let activeSensor = activeSensor else {
            trace("in requestCalibration, there is no active sensor, no further processing", log: log, category: ConstantsLog.categoryRootView, type: .info)
            
            presentAlert(title: Texts_HomeView.info, message: Texts_HomeView.startSensorBeforeCalibration)
            
            return
        }
        
        // if it's a user requested calibration, but there's no calibration yet, then give info and return - first calibration will be requested by app via notification
        // cgmTransmitter.overruleIsWebOOPEnabled() : that means it's a transmitter that gives calibrated values (ie doesn't need to be calibrated) but it can use calibration
        if calibrationsAccessor.firstCalibrationForActiveSensor(withActivesensor: activeSensor) == nil && userRequested && !cgmTransmitter.overruleIsWebOOPEnabled() {
            presentAlert(title: Texts_HomeView.info, message: Texts_HomeView.thereMustBeAreadingBeforeCalibration)
            
            return
        }
        
        // assign deviceName, needed in the closure when creating alert. As closures can create strong references (to bluetoothTransmitter in this case), I'm fetching the deviceName here
        let deviceName = bluetoothTransmitter.deviceName

        let prefill = expectedDexcomInitialCalibrationState == .SecondofTwoBGsNeeded
            && dexcomG6InitialCalibrationPolicy.matches(sensorStartDate: activeSensor.startDate)
            ? dexcomG6InitialCalibrationPolicy.secondCalibrationPrefill : nil
        let calibrationStage = expectedDexcomInitialCalibrationState.map {
            $0 == .FirstofTwoBGsNeeded ? " (1/2)" : " (2/2)"
        } ?? ""

        let isMgDl = UserDefaults.standard.bloodGlucoseUnitIsMgDl
        rootTabStateModel?.presentTextInput(
            title: Texts_Calibrations.enterCalibrationValue + calibrationStage,
            placeholder: "...",
            usesDecimalKeyboard: !isMgDl,
            initialText: prefill?.valueInMgDl.mgDlToMmolAndToString(mgDl: isMgDl) ?? "",
            message: prefill.map {
                String(format: Texts_Calibrations.previousCalibrationPrefillMessage,
                       $0.enteredAt.toStringInUserLocale(timeStyle: .short, dateStyle: .none))
            }
        ) { text in
            if let expectedDexcomInitialCalibrationState {
                guard self.activeSensor?.id == activeSensor.id,
                      self.bluetoothPeripheralManager?.getCGMTransmitter() as? CGMG5Transmitter === self.dexcomG6CalibrationTransmitter,
                      self.dexcomG6InitialCalibrationPolicy.hasPendingPrompt,
                      self.dexcomG6InitialCalibrationPolicy.matches(sensorStartDate: activeSensor.startDate),
                      self.dexcomG6InitialCalibrationPolicy.requiredState == expectedDexcomInitialCalibrationState else {
                    return
                }
            }
            if let errorMessage = self.submitCalibrationValue(
                text.toDouble(),
                isMgDl: isMgDl,
                calibrationsAccessor: calibrationsAccessor,
                coreDataManager: coreDataManager,
                bgReadingsAccessor: bgReadingsAccessor,
                cgmTransmitter: cgmTransmitter,
                activeSensor: activeSensor,
                deviceName: deviceName
            ) {
                self.presentAlert(title: Texts_Common.warning, message: errorMessage)
            }
        }
        if expectedDexcomInitialCalibrationState != nil {
            dexcomG6CalibrationInputID = rootTabStateModel?.textInputRequest?.id
        }
    }

    private func submitCalibrationValue(
        _ valueAsDouble: Double?,
        isMgDl: Bool,
        readinessEvaluation: CalibrationReadinessEvaluation? = nil,
        calibrationsAccessor: CalibrationsAccessor,
        coreDataManager: CoreDataManager,
        bgReadingsAccessor: BgReadingsAccessor,
        cgmTransmitter: CGMTransmitter,
        activeSensor: Sensor,
        deviceName: String?
    ) -> String? {
        let range = CalibrationInput.range(for: cgmTransmitter)
        guard let valueAsDoubleConvertedToMgDl = CalibrationInput.validatedValue(valueAsDouble, isMgDl: isMgDl, range: range) else {
            return CalibrationInput.rangeMessage(isMgDl: isMgDl, range: range)
        }
        let readinessTrace = readinessEvaluation?.traceDescription ?? "not evaluated by calibration guidance"
        trace(
            "calibration processing started. value = %{public}@ mg/dL, readiness: %{public}@",
            log: self.log,
            category: ConstantsLog.categoryRootView,
            type: .info,
            valueAsDoubleConvertedToMgDl.description,
            readinessTrace
        )

        var latestReadings = bgReadingsAccessor.getLatestBgReadings(limit: 36, howOld: nil, forSensor: activeSensor, ignoreRawData: false, ignoreCalculatedValue: true, includingSuppressed: true)
        var latestCalibrations = calibrationsAccessor.getLatestCalibrations(howManyDays: 4, forSensor: activeSensor)

        guard let calibrator = self.calibrator else {
            return Texts_HomeView.sensorManagementCalibrationUnavailable
        }

        if latestCalibrations.count == 0 {
            trace("calibration : initial calibration, creating two calibrations", log: self.log, category: ConstantsLog.categoryRootView, type: .info)

            let (calibration, _) = calibrator.initialCalibration(firstCalibrationBgValue: valueAsDoubleConvertedToMgDl, firstCalibrationTimeStamp: Date(timeInterval: -(5*60), since: Date()), secondCalibrationBgValue: valueAsDoubleConvertedToMgDl, sensor: activeSensor, lastBgReadingsWithCalculatedValue0AndForSensor: &latestReadings, deviceName: deviceName, nsManagedObjectContext: coreDataManager.mainManagedObjectContext)

            if let calibration = calibration {
                cgmTransmitter.calibrate(calibration: calibration)
                self.alertManager?.snooze(alertKind: .fastdrop, snoozePeriodInMinutes: 9, response: nil)
                self.alertManager?.snooze(alertKind: .fastrise, snoozePeriodInMinutes: 9, response: nil)
            }
        } else if let firstCalibrationForActiveSensor = calibrationsAccessor.firstCalibrationForActiveSensor(withActivesensor: activeSensor) {
            trace("calibration : creating calibration", log: self.log, category: ConstantsLog.categoryRootView, type: .info)

            if let calibration = calibrator.createNewCalibration(bgValue: valueAsDoubleConvertedToMgDl, lastBgReading: latestReadings.count > 0 ? latestReadings[0] : nil, sensor: activeSensor, lastCalibrationsForActiveSensorInLastXDays: &latestCalibrations, firstCalibration: firstCalibrationForActiveSensor, deviceName: deviceName, nsManagedObjectContext: coreDataManager.mainManagedObjectContext) {
                cgmTransmitter.calibrate(calibration: calibration)
                self.alertManager?.snooze(alertKind: .fastdrop, snoozePeriodInMinutes: 9, response: nil)
                self.alertManager?.snooze(alertKind: .fastrise, snoozePeriodInMinutes: 9, response: nil)
            }
        }

        coreDataManager.saveChanges()
        sensorNoiseManager?.update(activeSensor: activeSensor)

        if cgmTransmitter is CGMG5Transmitter {
            dexcomG6InitialCalibrationPolicy.calibrationSubmitted(
                valueInMgDl: dexcomG6InitialCalibrationPolicy.matches(sensorStartDate: activeSensor.startDate)
                    ? valueAsDoubleConvertedToMgDl : nil
            )
            clearDexcomG6CalibrationPrompt()
        }

        // Record the exact immutable snapshot supplied by CalibrationView. Recomputing here after
        // calibration could make the developer trace and Activity Log disagree with what the user saw.
        trace(
            "calibration accepted. value = %{public}@ mg/dL, readiness: %{public}@",
            log: self.log,
            category: ConstantsLog.categoryRootView,
            type: .debug,
            troubleshooting: .standard(.calibrationAccepted(
                mgDl: valueAsDoubleConvertedToMgDl,
                readiness: readinessEvaluation.map(TroubleshootingCalibrationReadiness.init)
            )),
            valueAsDoubleConvertedToMgDl.description,
            readinessTrace
        )

        if let nightscoutSyncManager = self.nightscoutSyncManager {
            nightscoutSyncManager.uploadLatestBgReadings(lastConnectionStatusChangeTimeStamp: self.lastConnectionStatusChangeTimeStamp())
        }

        if let dexcomShareUploadManager = self.dexcomShareUploadManager {
            dexcomShareUploadManager.uploadLatestBgReadings(lastConnectionStatusChangeTimeStamp: self.lastConnectionStatusChangeTimeStamp())
        }

        self.updateLabelsAndChart(overrideApplicationState: false)
        self.bluetoothPeripheralManager?.sendLatestReading()
        self.calendarManager?.processNewReading(lastConnectionStatusChangeTimeStamp: self.lastConnectionStatusChangeTimeStamp())
        self.loopManager?.share()

        return nil
    }
    
    /// this is just some functionality which is used frequently
    private func getCalibrator(cgmTransmitter: CGMTransmitter) -> Calibrator {
        let cgmTransmitterType = cgmTransmitter.cgmTransmitterType()
        
        // initialize return value
        var calibrator: Calibrator = NoCalibrator()
        
        switch cgmTransmitterType {            
        case .dexcom:
            if cgmTransmitter.isWebOOPEnabled() {
                // received values are already calibrated
                calibrator = NoCalibrator()
            } else if cgmTransmitter.isNonFixedSlopeEnabled() {
                // no oop web, fixed slope
                // should not occur, because Dexcom should have nonFixedSlopeEnabled false
                //  if true for dexcom, then someone has set this to true but didn't create a non-fixed slope calibrator
                fatalError("cgmTransmitter.isNonFixedSlopeEnabled returns true for dexcom but there's no NonFixedSlopeCalibrator for Dexcom")
            } else {
                // no oop web, no fixed slope
                calibrator = DexcomCalibrator()
            }
            
        case .dexcomG7, .Libre2Gen2, .Libre3:
            // received values are already calibrated
            calibrator = NoCalibrator()
            
        case .miaomiao, .Bubble, .Libre2:
            if cgmTransmitter.isWebOOPEnabled() {
                // received values are already calibrated
                calibrator = NoCalibrator()
            } else if cgmTransmitter.isNonFixedSlopeEnabled() {
                // no oop web, non-fixed slope
                return Libre1NonFixedSlopeCalibrator()
            } else {
                // no oop web, fixed slope
                calibrator = Libre1Calibrator()
            }

        case .medtrumTouchCareNano:
            // Values arrive already calibrated to mg/dL. The transmitter applies the Medtrum per-sensor
            // calibration factor decoded from each packet, so xDrip should not run its own calibrator.
            calibrator = NoCalibrator()

        }
        
        trace("in getCalibrator, calibrator = %{public}@", log: log, category: ConstantsLog.categoryRootView, type: .info, calibrator.description())
        
        return calibrator
    }
    
    /// creates initial calibration request notification
    private func createInitialCalibrationRequest() {
        // first remove existing notification if any
        UNUserNotificationCenter.current().removeDeliveredNotifications(withIdentifiers: [ConstantsNotifications.NotificationIdentifiersForCalibration.initialCalibrationRequest])
        
        createNotification(title: Texts_Calibrations.calibrationNotificationRequestTitle, body: Texts_Calibrations.calibrationNotificationRequestBody, identifier: ConstantsNotifications.NotificationIdentifiersForCalibration.initialCalibrationRequest, sound: UNNotificationSound(named: UNNotificationSoundName("")))
        
        // we will not just count on it that the user will click the notification to open the app (assuming the app is in the background, if the app is in the foreground, then we come in another flow)
        // whenever app comes from-back to foreground, requestCalibration needs to be called
        ApplicationManager.shared.addClosureToRunWhenAppWillEnterForeground(key: applicationManagerKeyInitialCalibration, closure: {
            // first of all reremove from application key manager
            ApplicationManager.shared.removeClosureToRunWhenAppWillEnterForeground(key: self.applicationManagerKeyInitialCalibration)
            
            // remove existing notification if any
            UNUserNotificationCenter.current().removeDeliveredNotifications(withIdentifiers: [ConstantsNotifications.NotificationIdentifiersForCalibration.initialCalibrationRequest])
            
            // request the calibration
            self.requestCalibration(userRequested: false)
        })
    }
    
    private func clearDexcomG6CalibrationPrompt() {
        let identifier = ConstantsNotifications.NotificationIdentifiersForCalibration.dexcomG6InitialCalibrationRequest
        UNUserNotificationCenter.current().removePendingNotificationRequests(withIdentifiers: [identifier])
        UNUserNotificationCenter.current().removeDeliveredNotifications(withIdentifiers: [identifier])
        ApplicationManager.shared.removeClosureToRunWhenAppWillEnterForeground(key: applicationManagerKeyDexcomG6Calibration)
        if let dexcomG6CalibrationInputID, rootTabStateModel?.textInputRequest?.id == dexcomG6CalibrationInputID {
            rootTabStateModel?.textInputRequest = nil
        }
        dexcomG6CalibrationInputID = nil
    }

    private func presentDexcomG6InitialCalibration() {
        if let dexcomG6CalibrationInputID, rootTabStateModel?.textInputRequest?.id == dexcomG6CalibrationInputID {
            return
        }
        clearDexcomG6CalibrationPrompt()
        guard UserDefaults.standard.isMaster,
              let transmitter = bluetoothPeripheralManager?.getCGMTransmitter() as? CGMG5Transmitter,
              transmitter === dexcomG6CalibrationTransmitter,
              transmitter.needsSensorStartCode(),
              dexcomG6InitialCalibrationPolicy.hasPendingPrompt,
              let activeSensor,
              dexcomG6InitialCalibrationPolicy.matches(sensorStartDate: activeSensor.startDate),
              let state = dexcomG6InitialCalibrationPolicy.requiredState else { return }

        requestCalibration(userRequested: false, expectedDexcomInitialCalibrationState: state)
    }

    private func latestVisibleReadingTimeStamp() -> Date? {
        bgReadingsAccessor?.get2LatestBgReadings(minimumTimeIntervalInMinutes: 4.0).first?.timeStamp
    }

    /// creates bgreading notification, and set app badge to value of reading
    /// - parameters:
    ///     - if overrideShowReadingInNotification then badge counter will be set (if enabled off course) with function UIApplication.shared.applicationIconBadgeNumber. To be used if badge counter is  to be set eg when UserDefaults.standard.showReadingInAppBadge is changed
    private func createBgReadingNotificationAndSetAppBadge(overrideShowReadingInNotification: Bool) {
        // bgReadingsAccessor should not be nil at all, but let's not create a fatal error for that, there's already enough checks for it
        guard let bgReadingsAccessor = bgReadingsAccessor else { return }
        
        let isMgDl = UserDefaults.standard.bloodGlucoseUnitIsMgDl
        
        // get lastReading, with a calculatedValue - no check on activeSensor because in follower mode there is no active sensor
        let lastReading = bgReadingsAccessor.get2LatestBgReadings(minimumTimeIntervalInMinutes: 4.0)
        
        // if there's no reading for active sensor with calculated value , then no reason to continue
        if lastReading.count == 0 {
            trace("in createBgReadingNotificationAndSetAppBadge, lastReading.count = 0", log: log, category: ConstantsLog.categoryRootView, type: .info)
            
            // remove the application badge number. Possibly an old reading is still shown.
            UIApplication.shared.applicationIconBadgeNumber = 0
            
            return
        }
        
        // if reading is older than 4.5 minutes, then also no reason to continue - this may happen eg in case of follower mode
        if Date().timeIntervalSince(lastReading[0].timeStamp) > 4.5 * 60 {
            trace("in createBgReadingNotificationAndSetAppBadge, timestamp of last reading > 4.5 * 60", log: log, category: ConstantsLog.categoryRootView, type: .info)
            
            // remove the application badge number. Possibly the previous value is still shown
            UIApplication.shared.applicationIconBadgeNumber = 0
            
            return
        }
        
        // remove existing notification if any
        UNUserNotificationCenter.current().removeDeliveredNotifications(withIdentifiers: [ConstantsNotifications.NotificationIdentifierForBgReading.bgReadingNotificationRequest])
        
        // also remove the sensor not detected notification, if any
        UNUserNotificationCenter.current().removeDeliveredNotifications(withIdentifiers: [ConstantsNotifications.NotificationIdentifierForSensorNotDetected.sensorNotDetected])
        
        // prepare value for badge
        var readingValueForBadge = lastReading[0].finalValue
        // values lower dan 12 are special values, don't show anything
        guard readingValueForBadge > 12 else { return }
        // high limit to 400
        if readingValueForBadge >= 400.0 { readingValueForBadge = 400.0 }
        // low limit to 40
        if readingValueForBadge <= 40.0 { readingValueForBadge = 40.0 }
        
        // check if notification on home screen is enabled in the settings
        // and also if last notification was long enough ago (longer than UserDefaults.standard.notificationInterval), except if there would have been a disconnect since previous notification (simply because I like getting a new reading with a notification by disabling/reenabling bluetooth
        if UserDefaults.standard.showReadingInNotification && !overrideShowReadingInNotification && (abs(timeStampLastBGNotification.timeIntervalSince(Date())) > Double(UserDefaults.standard.notificationInterval) * 60.0) {
            // Create Notification Content
            let notificationContent = UNMutableNotificationContent()
            
            // set value in badge if required and also only if master, or when background keep alive is enabled for followers
            if UserDefaults.standard.showReadingInAppBadge && (UserDefaults.standard.isMaster || (!UserDefaults.standard.isMaster &&  UserDefaults.standard.followerBackgroundKeepAliveType != .disabled)) {
                
                // rescale if unit is mmol
                if !UserDefaults.standard.bloodGlucoseUnitIsMgDl {
                    readingValueForBadge = readingValueForBadge.mgDlToMmol().round(toDecimalPlaces: 1)
                } else {
                    readingValueForBadge = readingValueForBadge.round(toDecimalPlaces: 0)
                }
                
                notificationContent.badge = NSNumber(value: readingValueForBadge.rawValue)
            }
            
            // Configure notificationContent title, which is bg value in correct unit, add also slopeArrow if !hideSlope and finally the difference with previous reading, if there is one
            var calculatedValueAsString = lastReading[0].unitizedString(unitIsMgDl: isMgDl) + " " + (isMgDl ? Texts_Common.mgdl : Texts_Common.mmol)
            
            if !lastReading[0].hideSlope {
                calculatedValueAsString = calculatedValueAsString + " " + lastReading[0].slopeArrow()
            }
            
            if lastReading.count > 1 {
                //calculatedValueAsString = calculatedValueAsString // + "      " + lastReading[0].unitizedDeltaString(previousBgReading: lastReading[1], showUnit: true, highGranularity: true, mgdl: UserDefaults.standard.bloodGlucoseUnitIsMgDl)
                
                notificationContent.body = lastReading[0].unitizedDeltaString(previousBgReading: lastReading[1], showUnit: true, highGranularity: true, mgDl: isMgDl)
            } else {
                // must set a body otherwise notification doesn't show up on iOS10
                notificationContent.body = " "
            }
            
            notificationContent.title = calculatedValueAsString
            
            // Create Notification Request
            let notificationRequest = UNNotificationRequest(identifier: ConstantsNotifications.NotificationIdentifierForBgReading.bgReadingNotificationRequest, content: notificationContent, trigger: nil)
            
            // Add Request to User Notification Center
            UNUserNotificationCenter.current().add(notificationRequest) { (error) in
                if let error = error {
                    trace("Unable to Add bg reading Notification Request %{public}@", log: self.log, category: ConstantsLog.categoryRootView, type: .error, error.localizedDescription)
                }
            }
            
            // set timeStampLastBGNotification to now
            timeStampLastBGNotification = Date()
            
        } else {
            // notification shouldn't be shown, but maybe the badge counter. Here the badge value needs to be shown in another way and also only if master, or when background keep alive is enabled for followers
            
            if UserDefaults.standard.showReadingInAppBadge && (UserDefaults.standard.isMaster || (!UserDefaults.standard.isMaster && UserDefaults.standard.followerBackgroundKeepAliveType != .disabled)) {
                
                // rescale of unit is mmol
                readingValueForBadge = readingValueForBadge.mgDlToMmol(mgDl: isMgDl)
                
                // if unit is mmol and if value needs to be multiplied by 10, then multiply by 10
                if !UserDefaults.standard.bloodGlucoseUnitIsMgDl && UserDefaults.standard.multipleAppBadgeValueWith10 {
                    readingValueForBadge = readingValueForBadge * 10.0
                }
                
                UIApplication.shared.applicationIconBadgeNumber = Int(round(readingValueForBadge))
            }
        }
    }
    
    @objc private func refreshAfterGlucoseDeletion() {
        loopManager?.clearSharedLoopReadings(preservingLiveValues: true)
        bgPostProcessingManager?.refreshLiveReadingForCurrentSource()
    }

    @objc private func refreshAfterHistoricalGlucoseDeletion() {
        statisticsManager?.invalidate()
        updateLabelsAndChart()
    }

    @objc private func refreshOSAidShare() {
        loopManager?.share()
    }

    @objc private func handleBgPostProcessingDidUpdate() {
        loopManager?.share()
        updateLabelsAndChart(overrideApplicationState: true, forceReset: true)
        updatePostProcessingStatus()
        watchManager?.updateWatchApp(forceComplicationUpdate: true)
        updateLiveActivityAndWidgets(forceRestart: false)
    }
    
    /// - updates the labels and the chart
    /// - but only if the chart is not panned backward
    /// - and if app is in foreground
    /// - and if overrideApplicationState = false
    /// - parameters:
    ///     - overrideApplicationState : if true, then update will be done even if state is not .active
    ///     - forceReset : if true, then force the update to be done even if the main chart is panned back in time (used for the double tap gesture). This will also rescale the chart y-axis.
    private func publishTherapyMetricsIfNeeded() {
        let snapshot = TherapyMetricsManager.shared.snapshot()
        let hasLocalMetrics = (snapshot.iob.source == .local && snapshot.iob.isVisible()) || (snapshot.cob.source == .local && snapshot.cob.isVisible())
        guard hasLocalMetrics || lastTherapyPublication != nil else { return }
        // Coalesce changing amounts too. Source/availability transitions remain immediate.
        if let last = lastTherapyPublication,
           last.iob.source == snapshot.iob.source, last.cob.source == snapshot.cob.source,
           last.iob.reason == snapshot.iob.reason, last.cob.reason == snapshot.cob.reason,
           last.iob.isVisible() == snapshot.iob.isVisible(), last.cob.isVisible() == snapshot.cob.isVisible() {
            let remaining = 60 - Date().timeIntervalSince(lastTherapyPublicationAt)
            if remaining > 0 {
                if pendingTherapyPublication == nil {
                    pendingTherapyPublication = Task { @MainActor [weak self] in
                        try? await Task.sleep(nanoseconds: UInt64(remaining * 1_000_000_000))
                        guard !Task.isCancelled, let self else { return }
                        self.pendingTherapyPublication = nil
                        self.publishTherapyMetricsIfNeeded()
                    }
                }
                return
            }
        }
        pendingTherapyPublication?.cancel()
        pendingTherapyPublication = nil
        lastTherapyPublication = hasLocalMetrics ? snapshot : nil
        lastTherapyPublicationAt = .now
        watchManager?.updateTherapyMetrics(snapshot)
        // The IOB/COB switch applies to every Live Activity family. Widgets do not use
        // therapy data, so only the Watch app needs this update when the switch is off.
        guard UserDefaults.standard.liveActivitiesEnabled, UserDefaults.standard.liveActivityShowIOBCOB else {
            return
        }
        updateLiveActivityAndWidgets(forceRestart: false, therapyMetrics: snapshot)
    }

    @objc private func updateLabelsAndChart(overrideApplicationState: Bool = false, forceReset: Bool = false) {
        setNightscoutSyncRequiredToTrue(forceNow: false)
        publishTherapyMetricsIfNeeded()
        
        // this is not really the nicest place to do this, but it works well
        // take advantage of the timer execution to update the AID status views
        updatePumpAndAIDStatusViews()
        
        guard UIApplication.shared.applicationState == .active || overrideApplicationState else {return}

        refreshStatisticsEasterEgg()

        if forceReset {
            rootHomeStateModel.resetChartsToNow()
        }
        
        // force a snooze status update to see if the current snooze status has changed in the last minutes
        updateSnoozeStatus()
        
        publishRootHomeState()

    }
    
    /// if the user has chosen to show the mini-chart, then update it. If not, just return without doing anything.
    private func updateMiniChart() {
        publishRootHomeState()
    }
    
    private func getCGMTransmitterDeviceName(for cgmTransmitter: CGMTransmitter) -> String? {
        // Gen 2 readings retain their source for sharing checks after switching CGMs.
        if cgmTransmitter.cgmTransmitterType() == .Libre2Gen2 { return CGMTransmitterType.Libre2Gen2.rawValue }
        if let bluetoothTransmitter = cgmTransmitter as? BluetoothTransmitter {
            return bluetoothTransmitter.deviceName
        }
        
        return nil
    }
    
    /// enables or disables the sensor management button on top of the screen
    private func changeButtonsStatusTo(enabled: Bool) {
        publishRootHomeState()
    }
    
    /// call alertManager.checkAlerts, and calls createBgReadingNotificationAndSetAppBadge with overrideShowReadingInNotification true or false, depending if immediate notification was created or not
    private func checkAlertsCreateNotificationAndSetAppBadge() {
        // unwrap alerts and check alerts
        if let alertManager = alertManager {
            // check if an immediate alert went off that shows the current reading
            let immediateGlucoseNotificationCreated = alertManager.checkAlerts(maxAgeOfLastBgReadingInSeconds: ConstantsFollower.maximumBgReadingAgeForAlertsInSeconds)

            // The shared alert pass removes old pending requests before rebuilding them. Check the
            // independent loop alert afterwards so its immediate notification cannot be removed by
            // that cleanup while UNUserNotificationCenter is still processing the request.
            checkNotLoopingAlertWithLatestDeviceStatus()

            if immediateGlucoseNotificationCreated {
                // an immediate alert went off that shows the current reading
                
                // possibly the app is in the foreground now
                // if user has the snooze screen open now, then close it, otherwise the alarm picker view will not be shown
                closeSnoozeScreen()
                
                // only update badge is required, (if enabled offcourse)
                createBgReadingNotificationAndSetAppBadge(overrideShowReadingInNotification: true)
            } else {
                // update notification and app badge
                createBgReadingNotificationAndSetAppBadge(overrideShowReadingInNotification: false)
            }
        }
    }
    
    /// a long function just to get the timestamp of the last disconnect or reconnect. If not known then returns 1 1 1970
    /// - Returns: a timestamp of the last disconnect/reconnect
    private func lastConnectionStatusChangeTimeStamp() -> Date  {
        // this is actually unwrapping of optionals, goal is to get date of last disconnect/reconnect - all optionals should exist so it doesn't matter what is returned true or false
        guard let cgmTransmitter = self.bluetoothPeripheralManager?.getCGMTransmitter(), let bluetoothTransmitter = cgmTransmitter as? BluetoothTransmitter, let bluetoothPeripheral = self.bluetoothPeripheralManager?.getBluetoothPeripheral(for: bluetoothTransmitter), let lastConnectionStatusChangeTimeStamp = bluetoothPeripheral.blePeripheral.lastConnectionStatusChangeTimeStamp else {return Date(timeIntervalSince1970: 0)}
        
        return lastConnectionStatusChangeTimeStamp
    }
    
    
    /// capture the selected period and range so we can recognise a result which is no longer wanted
    private func currentStatisticsContext(now: Date, calendar: Calendar) -> RootHomeStatisticsContext {
        let range = UserDefaults.standard.timeInRangeType
        return RootHomeStatisticsContext(
            days: UserDefaults.standard.daysToUseStatistics, range: range.rawValue,
            lowLimit: range.lowerLimitInMgDl, highLimit: range.higherLimitInMgDl,
            isMgDl: UserDefaults.standard.bloodGlucoseUnitIsMgDl, now: now, calendar: calendar
        )
    }

    /// use the existing foreground timer to check for 16:00, midnight and seasonal changes
    private func refreshStatisticsEasterEgg() {
        guard UserDefaults.standard.showStatistics else { return }
        let now = Date()
        let calendar = Calendar.current
        let context = currentStatisticsContext(now: now, calendar: calendar)
        // a new day or changed settings needs fresh statistics. Otherwise, just recheck the emoji.
        if statisticsContext != context {
            updateStatistics()
        } else {
            rootHomeStateModel.updateStatisticsEasterEgg(days: context.days, now: now, calendar: calendar)
        }
    }

    @objc private func updateStatistics() {
        // Bluetooth can launch the app in the background. A full statistics fetch on the
        // parent context can block the main thread while it reads the latest glucose values.
        guard UIApplication.shared.applicationState == .active, let statisticsManager else { return }

        // Refresh Home before the statistics job can occupy the parent context.
        publishRootHomeState()

        // if the user doesn't want to see the statistics, then just return without doing anything
        if !UserDefaults.standard.showStatistics {
            return
        }
        
        // declare constants/variables
        let now = Date()
        let calendar = Calendar.current
        let context = currentStatisticsContext(now: now, calendar: calendar)
        statisticsContext = context
        statisticsRequestGeneration += 1
        let generation = statisticsRequestGeneration
        let daysToUseStatistics = context.days
        let fromDate: Date
        
        // if the user has selected 0 (to chose "today") then set the fromDate to the previous midnight
        if daysToUseStatistics == 0 {
            fromDate = calendar.startOfDay(for: now)
        } else {
            fromDate = Date(timeIntervalSinceNow: -3600.0 * 24.0 * Double(daysToUseStatistics))
        }

        rootHomeStateModel.setStatisticsLoading()
        statisticsManager.calculateStatistics(fromDate: fromDate, toDate: nil) { [weak self] statistics in
            // don't let an older result bring back the emoji after changing periods or crossing midnight
            guard let self, UserDefaults.standard.showStatistics,
                  generation == self.statisticsRequestGeneration,
                  context == self.currentStatisticsContext(now: Date(), calendar: .current) else { return }
            self.rootHomeStateModel.updateStatistics(statistics)
            self.rootHomeStateModel.updateStatisticsEasterEgg(days: context.days, now: Date(), calendar: .current)
        }
        return
    }
    
    /// swaps status from locked to unlocked or vice versa
    /// - Parameters:
    ///   - overrideCurrentState: if true, then screen will be locked even if it's already locked. If false, then status swaps from locked to unlocked or unlocked to locked
    ///   - nightMode: when true this parameter will be passed to screenLockUpdate and will activate the selected night screen features
    /// - returns: true if screen lock was enabled
    private func updateScreenLock(overrideCurrentState: Bool, nightMode: Bool) -> Bool {
        if !screenIsLocked || overrideCurrentState {
            trace("screen lock : user clicked the lock button or long pressed the value", log: self.log, category: ConstantsLog.categoryRootView, type: .info)

            screenLockUpdate(enabled: true, nightMode: nightMode)
            return true
        } else {
            trace("screen lock : user clicked the unlock button", log: self.log, category: ConstantsLog.categoryRootView, type: .info)

            screenLockUpdate(enabled: false, nightMode: nightMode)
            return false
        }
    }
    
    /// this function will run when the user wants the screen to lock, or whenever the view appears and it will set up the screen correctly for each mode
    /// - parameters :
    ///     - enabled : when true this will force the screen to lock
    ///     - nightMode : when false, this will enable a simple screen lock without changing the UI - useful for keeping the screen open on your desk. True will bring the full screen lock changes to the UI
    private func screenLockUpdate(enabled: Bool = true, nightMode: Bool = true) {
        defer {
            publishRootHomeState()
        }

        if enabled {
            screenLockUsesNightLayout = nightMode

            // play "peek" so that user knows that the screen lock has been activated.
            // we use a soft, short vibration so that it isn't too noisy at night when selected.
            AudioServicesPlaySystemSound(1519)

            if nightMode && UserDefaults.standard.showClockWhenScreenIsLocked {
                rootHomeStateModel.updateClock()
            }
            
            // prevent screen dim/lock
            UIApplication.shared.isIdleTimerDisabled = true
            
            // set the private var so that the coordinator can track the screen lock activation state
            screenIsLocked = true
            
            trace("screen lock : screen lock / keep-awake enabled. Night mode set to '%{public}@'. Dimming type set to '%{public}@'", log: self.log, category: ConstantsLog.categoryRootView, type: .info, nightMode.description, UserDefaults.standard.screenLockDimmingType.description)
        } else {
            screenLockUsesNightLayout = false
            
            // make sure that the screen lock is deactivated
            UIApplication.shared.isIdleTimerDisabled = false
            
            trace("screen lock / keep-awake disabled", log: self.log, category: ConstantsLog.categoryRootView, type: .info)
            
            // set the flag to false. This must be done before we update the views
            screenIsLocked = false
            
            updateDataSourceInfo()
            
            updatePumpAndAIDStatusViews()
        }
    }
    
    /// update the label in the clock view every time this function is called
    @objc private func updateClockView() {
        rootHomeStateModel.updateClock()
        publishRootHomeState()
    }
    
    /// Update reminders when sensor details or alert settings change.
    private func configureSensorExpiryObservers() {
        let center = NotificationCenter.default
        sensorExpiryObservers.append(center.addObserver(forName: SensorExpiryReminderManager.snapshotChanged, object: nil, queue: nil) { [weak self] notification in
            let snapshot = notification.userInfo?[SensorExpiryReminderManager.snapshotKey] as? SensorExpirySnapshot
            let source = notification.userInfo?[SensorExpiryReminderManager.sourceKey] as? String
            Task { @MainActor [weak self] in
                guard let self, !UserDefaults.standard.isMaster,
                      source == SensorExpirySnapshot.currentSource() else { return }
                self.sensorExpirySourceSnapshot = snapshot
                self.reconcileSensorExpiryReminders()
            }
        })
        for name in [UserDefaults.didChangeNotification, NSNotification.Name.NSManagedObjectContextDidSave] {
            sensorExpiryObservers.append(center.addObserver(forName: name, object: nil, queue: nil) { [weak self] notification in
                if name == .NSManagedObjectContextDidSave {
                    let keys = [NSInsertedObjectsKey, NSUpdatedObjectsKey, NSDeletedObjectsKey]
                    let changed = keys.flatMap { (notification.userInfo?[$0] as? Set<NSManagedObject>) ?? [] }
                    guard changed.contains(where: { $0 is AlertEntry || $0 is AlertType }) else { return }
                }
                Task { @MainActor [weak self] in self?.queueSensorExpiryRefresh() }
            })
        }
    }

    private func queueSensorExpiryRefresh() {
        guard sensorExpiryIsReady, !sensorExpiryRefreshPending else { return }
        sensorExpiryRefreshPending = true
        Task { @MainActor [weak self] in
            guard let self else { return }
            self.sensorExpiryRefreshPending = false
            self.reconcileSensorExpiryReminders()
        }
    }

    private func reconcileSensorExpiryReminders(force: Bool = false) {
        guard sensorExpiryIsReady, let coreDataManager else { return }
        let source = SensorExpirySnapshot.currentSource()
        if UserDefaults.standard.isMaster {
            if let source, let activeSensor, activeSensor.endDate == nil {
                let identity = activeSensor.objectID.uriRepresentation().absoluteString
                if let transmitter = bluetoothPeripheralManager?.getCGMTransmitter() {
                    // Check the transmitter still matches the selected source during a source change.
                    sensorExpirySourceSnapshot = transmitter.cgmTransmitterType() == UserDefaults.standard.cgmTransmitterType
                        ? SensorExpirySnapshot(source: source, sessionID: identity,
                            startDate: activeSensor.startDate, lifetimeDays: transmitter.maxSensorAgeInDays() ?? 0)
                        : nil
                } else if sensorExpirySourceSnapshot?.source != source || sensorExpirySourceSnapshot?.sessionID != identity {
                    sensorExpirySourceSnapshot = nil
                }
            } else {
                sensorExpirySourceSnapshot = nil
            }
        } else if let source, let snapshot = sensorExpirySourceSnapshot, snapshot.source == source {
            // Use the LibreLinkUp lifetime setting for the current sensor.
            sensorExpirySourceSnapshot = SensorExpirySnapshot(source: source, sessionID: snapshot.sessionID,
                startDate: snapshot.startDate, lifetimeDays: UserDefaults.standard.libreLinkUpIs15DaySensor
                    ? ConstantsLibreLinkUp.libreLinkUpMaxSensorAgeInDaysLibrePlus : ConstantsLibreLinkUp.libreLinkUpMaxSensorAgeInDays)
        } else {
            sensorExpirySourceSnapshot = nil
        }

        let entries = AlertEntriesAccessor(coreDataManager: coreDataManager)
        let types = AlertTypesAccessor(coreDataManager: coreDataManager)
        let configurations = [AlertKind.sensorEndingSoon, .sensorExpectedExpiry].map { kind in
            let entry = entries.getCurrentAndNextAlertEntry(forAlertKind: kind, forWhen: Date(), alertTypesAccessor: types).currentAlertEntry
            let sound = alertManager?.resolvedSoundFileName(for: entry.alertType)
            return SensorExpiryReminderConfiguration(kind: kind, enabled: !entry.isDisabled && entry.alertType.enabled,
                hoursBefore: Int(entry.value), soundName: sound)
        }
        sensorExpiryReminderManager.reconcile(snapshot: sensorExpirySourceSnapshot, configurations: configurations, force: force)
    }

    /// update the data source information view and also the sensor progress view (if needed)
    private func updateDataSourceInfo() {
        defer {
            publishRootHomeState()
            reconcileSensorExpiryReminders()
        }

        // check if there is an active sensor connected via cgmTransmitter in master mode
        // if so, then use this value to override/set the coredata activeSensorStartDate
        if let startDate = activeSensor?.startDate {
            UserDefaults.standard.activeSensorStartDate = startDate
        }
        
        // check if there is a transmitter connected (needed as Dexcom will only connect briefly every 5 minutes)
        // if there is a transmitter connected, pull the current maxSensorAgeInDays and store in in UserDefaults
        if let cgmTransmitter = self.bluetoothPeripheralManager?.getCGMTransmitter(), let maxDays = cgmTransmitter.maxSensorAgeInDays() {
            UserDefaults.standard.activeSensorMaxSensorAgeInDays = maxDays
            UserDefaults.standard.activeSensorDescription = (cgmTransmitter as? CGMLibre3Transmitter)?.productName ?? cgmTransmitter.cgmTransmitterType().detailedDescription()
        }

        // The state model owns all visible sensor and data-source formatting. The controller keeps
        // only the source metadata and follower timer maintenance that other app services use.
        setFollowerConnectionAndHeartbeatStatus()
        return
    }
    
    /// this should be called when the data source view is refreshed or when called by the followerConnectionTimer object
    @objc private func setFollowerConnectionAndHeartbeatStatus() {
        defer {
            publishRootHomeState()
        }

        // if in master mode, hide the connection status and destroy the timer if it was initialized
        // (for example if the user just changed from follower to master)
        if UserDefaults.standard.isMaster {
            if followerConnectionTimer != nil {
                followerConnectionTimer?.invalidate()
                followerConnectionTimer = nil
            }
            
            return
            
        } else {
            // we're in follower mode so if the timer isn't initialized, then let's start it
            if followerConnectionTimer == nil {
                // set a timer instance to update the connection status for follower modes
                followerConnectionTimer = Timer.scheduledTimer(timeInterval: ConstantsFollower.secondsUsedByFollowerConnectionTimer, target: self, selector: #selector(setFollowerConnectionAndHeartbeatStatus), userInfo: nil, repeats: true)
            }
        }
        
        // if the last heartbeat timestamp is newer than 'x' seconds ago, then show a valid heartbeat icon. If not, show the heartbeat as (temporarily) disconnected
        // if not using a heartbeat (or if we fail to get 'x') then just keep the existing defaults
        if UserDefaults.standard.followerBackgroundKeepAliveType == .heartbeat {
            if let bluetoothPeripherals = bluetoothPeripheralManager?.bluetoothPeripherals {
                // loop through all bluetoothPeripherals
                for bluetoothPeripheral in bluetoothPeripherals {
                    // using bluetoothPeripheralType here so that whenever bluetoothPeripheralType is extended with new cases, we don't forget to handle them
                    switch bluetoothPeripheral.bluetoothPeripheralType() {
                    case .Libre3HeartBeatType:
                        UserDefaults.standard.secondsUntilHeartBeatDisconnectWarning = ConstantsHeartBeat.secondsUntilHeartBeatDisconnectWarningLibre3
                    case .DexcomG7HeartBeatType:
                        UserDefaults.standard.secondsUntilHeartBeatDisconnectWarning = ConstantsHeartBeat.secondsUntilHeartBeatDisconnectWarningDexcomG7
                    case .OmniPodHeartBeatType:
                        UserDefaults.standard.secondsUntilHeartBeatDisconnectWarning = ConstantsHeartBeat.secondsUntilHeartBeatDisconnectWarningOmniPod
                    default:
                        break
                    }
                }
            }
        }
    }
    
    
    /// if allowed set the main screen rotation settings
    fileprivate func updateScreenRotationSettings() {
        // if allowed, then permit the SwiftUI Home tab to rotate left/right to show the landscape view
        if UserDefaults.standard.allowScreenRotation {
            AppDelegate.supportedOrientations = .allButUpsideDown
        } else {
            AppDelegate.supportedOrientations = .portrait
        }
    }
    
    /// creates, persists and assigns a new active Sensor
    /// - sends the existing transmitter start command when sendToTransmitter is true
    private func startSensor(
        cGMTransmitter: CGMTransmitter?,
        sensorStarDate: Date,
        sensorCode: String?,
        coreDataManager: CoreDataManager,
        sendToTransmitter: Bool,
        startRequest: SensorStartRequest? = nil,
        detectedSensorSerialNumber: String? = nil
    ) {
        // A new internal sensor must not inherit a previous Dexcom session identity.
        UserDefaults.standard.dexcomSensorSessionIdentityData = nil
        // create active sensor
        let newSensor = Sensor(startDate: sensorStarDate, nsManagedObjectContext: coreDataManager.mainManagedObjectContext)
        newSensor.sensorSerialNumber = detectedSensorSerialNumber
        if let startRequest {
            newSensor.apply(startRequest: startRequest)
        }
        
        bgPostProcessingManager?.handleSourceContextChanged()
        
        // save the newly created Sensor permanently in Core Data
        coreDataManager.saveChanges()
        
        // send to transmitter
        if let cGMTransmitter = cGMTransmitter, sendToTransmitter {
            cGMTransmitter.startSensor(sensorCode: sensorCode, startDate: sensorStarDate)
        }
        
        // update the activeSensorDescription. Needed as otherwise it won't get done for Libre after an algorithm change
        if let cgmTransmitter = cGMTransmitter {
            UserDefaults.standard.activeSensorDescription = (cgmTransmitter as? CGMLibre3Transmitter)?.productName ?? cgmTransmitter.cgmTransmitterType().detailedDescription()
        }
        
        // assign activeSensor to newSensor
        activeSensor = newSensor
        reconcileSensorExpiryReminders()
        sensorNoiseManager?.update(activeSensor: newSensor)
        loopManager?.shareMetadata(clearReadings: true, clearSensorState: true)
        updateLiveActivityAndWidgets(forceRestart: false)
    }
    
    private func stopSensor(cGMTransmitter: CGMTransmitter?, sendToTransmitter: Bool) {
        // Includes internal stops, source changes and transmitter-reported SessionStopped.
        UserDefaults.standard.dexcomSensorSessionIdentityData = nil
        dexcomG6InitialCalibrationPolicy = DexcomG6InitialCalibrationPolicy()
        dexcomG6CalibrationTransmitter = nil
        clearDexcomG6CalibrationPrompt()
        // create stopDate
        let stopDate = Date()
        
        // send stop sensor command to transmitter, don't check if there's an activeSensor in coredata or not, never know that there's a desync between coredata and transmitter
        if let cGMTransmitter = cGMTransmitter, sendToTransmitter {
            cGMTransmitter.stopSensor(stopDate: stopDate)
        }
        
        // no need to further continue if activeSensor = nil, and at the same time, unwrap coredataManager
        guard let activeSensor = activeSensor, let coreDataManager = coreDataManager else { return }
        
        // set endDate of activeSensor to stopDate
        activeSensor.endDate = stopDate
        
        // nillify all active sensor data in userdefaults. This helps to prevent the sensor view UI from displaying old data.
        UserDefaults.standard.maxSensorAgeInDays = 0
        UserDefaults.standard.activeSensorStartDate = nil
        UserDefaults.standard.activeSensorDescription = nil
        
        // save changes to coreData
        coreDataManager.saveChanges()
        
        // asign nil to activeSensor
        self.activeSensor = nil
        reconcileSensorExpiryReminders()
        loopManager?.shareMetadata(clearReadings: true, sensorState: "stopped")
        
        // now that the activeSensor object has been destroyed, update (hide) the data source info
        updateDataSourceInfo()
    }
    
    private func startSensorFromManagementView(request: SensorStartRequest) {
        guard let coreDataManager = coreDataManager, let cgmTransmitter = self.bluetoothPeripheralManager?.getCGMTransmitter() else { return }

        startSensor(
            cGMTransmitter: cgmTransmitter,
            sensorStarDate: request.startDate,
            sensorCode: request.requestedSensorCode,
            coreDataManager: coreDataManager,
            sendToTransmitter: true,
            startRequest: request
        )

        // Record the exact sensor code submitted by the user when this start route requires one.
        let sensorActivity = request.requestedSensorCode.map {
            TroubleshootingSensorActivity.startedWithCode(sensorCode: $0)
        } ?? .started
        trace(
            "user started a sensor session from Sensor Management, sensor code = %{public}@",
            log: log,
            category: ConstantsLog.categoryRootView,
            type: .info,
            troubleshooting: .standard(.sensor(sensorActivity)),
            request.requestedSensorCode ?? "none"
        )
        updateDataSourceInfo()
        updateLabelsAndChart(overrideApplicationState: false)
    }

    private func stopSensorFromManagementView() {
        guard let cgmTransmitter = self.bluetoothPeripheralManager?.getCGMTransmitter() else { return }

        stopSensor(cGMTransmitter: cgmTransmitter, sendToTransmitter: true)

        // A later transmitter acknowledgement may report the same stop. The store collapses that
        // duplicate, while this entry guarantees the user's deliberate Stop action is recorded now.
        trace(
            "user stopped the sensor session from Sensor Management",
            log: log,
            category: ConstantsLog.categoryRootView,
            type: .info,
            troubleshooting: .standard(.sensor(.stopped))
        )
        updateLabelsAndChart(overrideApplicationState: false)
    }

    private func submitCalibrationFromManagementView(_ submission: CalibrationSubmission) -> String? {
        guard let calibrationsAccessor = calibrationsAccessor, let coreDataManager = self.coreDataManager, let bgReadingsAccessor = self.bgReadingsAccessor else {
            return Texts_HomeView.sensorManagementCalibrationUnavailable
        }

        guard let cgmTransmitter = self.bluetoothPeripheralManager?.getCGMTransmitter(), let bluetoothTransmitter = cgmTransmitter as? BluetoothTransmitter else {
            return Texts_HomeView.theresNoCGMTransmitterActive
        }

        guard let activeSensor = activeSensor else {
            return Texts_HomeView.startSensorBeforeCalibration
        }

        if cgmTransmitter.isWebOOPEnabled() && !cgmTransmitter.overruleIsWebOOPEnabled() {
            return Texts_HomeView.calibrationNotNecessary
        }

        if calibrationsAccessor.firstCalibrationForActiveSensor(withActivesensor: activeSensor) == nil && !cgmTransmitter.overruleIsWebOOPEnabled() {
            return Texts_HomeView.thereMustBeAreadingBeforeCalibration
        }

        return submitCalibrationValue(
            submission.enteredValue,
            isMgDl: submission.isMgDl,
            readinessEvaluation: submission.readiness,
            calibrationsAccessor: calibrationsAccessor,
            coreDataManager: coreDataManager,
            bgReadingsAccessor: bgReadingsAccessor,
            cgmTransmitter: cgmTransmitter,
            activeSensor: activeSensor,
            deviceName: bluetoothTransmitter.deviceName
        )
    }
    
    /// use the same warm-up durations as Home, only for sources with known sensor timing
    private func liveActivitySensorWarmupEndDate(sensorStartDate: Date? = nil) -> Date? {
        let now = Date()
        let transmitter = bluetoothPeripheralManager?.getCGMTransmitter()
        let duration: Double
        var startDate: Date?

        if UserDefaults.standard.isMaster {
            startDate = activeSensor?.startDate
            if let transmitter = transmitter as? CGMG7Transmitter,
               let peripheral = bluetoothPeripheralManager?.getBluetoothPeripheral(for: transmitter) as? DexcomG7 {
                startDate = peripheral.sensorStartDate ?? startDate
            }
            startDate = sensorStartDate ?? startDate
            switch transmitter?.cgmTransmitterType().sensorType() {
            case .Libre:
                duration = transmitter?.sensorWarmupDurationInMinutes() ?? ConstantsMaster.minimumSensorWarmUpRequiredInMinutes
            case .Dexcom:
                if transmitter?.cgmTransmitterType() == .dexcomG7 {
                    duration = ConstantsMaster.minimumSensorWarmUpRequiredInMinutesDexcomG7
                } else {
                    duration = transmitter?.isAnubisG6() == true
                        ? ConstantsMaster.minimumSensorWarmUpRequiredInMinutesDexcomG6Anubis
                        : ConstantsMaster.minimumSensorWarmUpRequiredInMinutesDexcomG5G6
                }
            default:
                return nil
            }
        } else if UserDefaults.standard.followerDataSourceType == .libreLinkUp {
            startDate = UserDefaults.standard.activeSensorStartDate
            duration = ConstantsLibreLinkUp.sensorWarmUpRequiredInMinutesForLibre
        } else {
            return nil
        }

        guard let startDate, startDate <= now else { return nil }
        let endDate = startDate.addingTimeInterval(duration * 60)
        let confirmationUntil = (transmitter as? CGMG5Transmitter)?.sensorWarmupConfirmationUntil(for: startDate, now: now)
        return endDate > now || confirmationUntil != nil ? endDate : nil
    }

    @objc private func restartLiveActivityWhenActive() {
        // only renew once per foreground visit, even if the app becomes active again
        guard shouldRenewLiveActivityOnActivation else { return }
        shouldRenewLiveActivityOnActivation = false
        updateLiveActivityAndWidgets(forceRestart: true)
    }

    /// check if the conditions are correct to start a live activity, update it, or end it
    /// also update the widget data stored in user defaults
    private func updateLiveActivityAndWidgets(forceRestart: Bool, therapyMetrics: TherapyMetricsSnapshot? = nil, sensorStartDate: Date? = nil) {
        let publicationDate = Date()
        let sensorWarmupEndDate = liveActivitySensorWarmupEndDate(sensorStartDate: sensorStartDate)
        let keepAliveDisabledMessage = !UserDefaults.standard.isMaster && UserDefaults.standard.followerBackgroundKeepAliveType == .disabled
            ? "\(Texts_SettingsView.labelfollowerKeepAliveType) \(Texts_SettingsView.followerKeepAliveTypeDisabled)"
            : ""

        // Publish this independently from glucose so a Settings change can add or remove the
        // warning even when there is no fresh reading payload to rebuild.
        var shouldReloadWidgets = forceRestart || publishedWidgetKeepAliveMessage != keepAliveDisabledMessage
        if publishedWidgetKeepAliveMessage != keepAliveDisabledMessage {
            UserDefaults.storeInSharedUserDefaults(
                value: keepAliveDisabledMessage,
                forKey: WidgetSharedUserDefaultsModel.keepAliveDisabledMessageKey(
                    for: Bundle.main.mainAppBundleIdentifier
                )
            )
            publishedWidgetKeepAliveMessage = keepAliveDisabledMessage
        }

        if let bgReadingsAccessor = self.bgReadingsAccessor {
            
            let isMgDl = UserDefaults.standard.bloodGlucoseUnitIsMgDl
            
            // create two simple arrays to send to the live activiy. One with the bg values in mg/dL and another with the corresponding timestamps
            // this is needed due to the not being able to pass structs that are not codable/hashable
            let hoursOfBgReadingsToSend: Double = 12
            
            let allBgReadings = bgReadingsAccessor.getLatestBgReadings(limit: nil, fromDate: Date().addingTimeInterval(-3600 * hoursOfBgReadingsToSend), forSensor: nil, ignoreRawData: true, ignoreCalculatedValue: false)

            // reduce faster reading cadences to the same approximate 5 minute spacing used by
            // post processing. Sources that already provide 5 minute readings remain unchanged.
            let bgReadings = allBgReadings.filter(
                minimumTimeBetweenTwoReadingsInMinutes: ConstantsBgSmoothing.fiveMinuteCadenceMinimumTimeBetweenReadingsInMinutes,
                lastConnectionStatusChangeTimeStamp: nil,
                timeStampLastProcessedBgReading: nil
            )

            // calculate the current value, slope and delta from the same readings used by Home.
            // Chart payload reduction must never change these values.
            let latestBgReadings = bgReadingsAccessor.get2LatestBgReadings(minimumTimeIntervalInMinutes: 4)
            
            if (bgReadings.count > 0 && !latestBgReadings.isEmpty) || sensorWarmupEndDate != nil {
                let slopeOrdinal = latestBgReadings.first?.slopeOrdinal() ?? 0
                var deltaValueInUserUnit: Double = 0
                var bgReadingValues: [Double] = []
                var bgReadingDates: [Date] = []
                
                // add delta if available
                if latestBgReadings.count > 1 {
                    var previousValueInUserUnit: Double = latestBgReadings[1].finalValue.mgDlToMmol(mgDl: isMgDl)
                    var actualValueInUserUnit: Double = latestBgReadings[0].finalValue.mgDlToMmol(mgDl: isMgDl)
                    
                    // if the values are in mmol/L, then round them to the nearest decimal point in order to get the same precision out of the next operation
                    if !isMgDl {
                        previousValueInUserUnit = (previousValueInUserUnit * 10).rounded() / 10
                        actualValueInUserUnit = (actualValueInUserUnit * 10).rounded() / 10
                    }
                    
                    deltaValueInUserUnit = actualValueInUserUnit - previousValueInUserUnit
                }
                
                for bgReading in bgReadings {
                    bgReadingValues.append(bgReading.finalValue)
                    bgReadingDates.append(bgReading.timeStamp)
                }
                
                // Change the displayed source without changing the stored name used by integrations.
                let sensorDescription = bluetoothPeripheralManager?.getCGMTransmitter()?.isAnubisG6() == true
                    ? DexcomProductNameResolver.anubisTitle
                    : UserDefaults.standard.activeSensorDescription ?? ""
                let dataSourceDescription = UserDefaults.standard.isMaster ? sensorDescription : UserDefaults.standard.followerDataSourceType.description
                var sensorNoiseStateRawValue: Int?

                if UserDefaults.standard.isMaster,
                   UserDefaults.standard.showSensorNoise,
                   let activeSensor,
                   activeSensor.noiseAlgorithmVersion == ConstantsSensorNoise.algorithmVersion,
                   let latestReadingAt = activeSensor.noiseLatestReadingAt {
                    let readingAge = Date().timeIntervalSince(latestReadingAt)

                    if readingAge >= -TimeInterval(minutes: 5),
                       readingAge <= ConstantsSensorNoise.rootWarningFreshness {
                        let rawSensorNoiseState = SensorNoiseState(rawValue: activeSensor.noiseStateRaw) ?? .collecting
                        sensorNoiseStateRawValue = Int(
                            ConstantsSensorNoise.displayState(
                                rawState: rawSensorNoiseState,
                                shortTermNoise: activeSensor.shortTermNoise?.doubleValue,
                                longTermNoise: activeSensor.longTermNoise?.doubleValue,
                                sensitivity: UserDefaults.standard.sensorNoiseSensitivity
                            ).rawValue
                        )
                    }
                }
                
                let aidStatus: AIDStatus?
                if UserDefaults.standard.dataFlowPolicy.importsTherapyFromCareLink {
                    aidStatus = CareLinkAccountState.shared.snapshot.aidStatus
                } else if UserDefaults.standard.dataFlowPolicy.showsAIDData,
                          let deviceStatus = nightscoutSyncManager?.deviceStatus as? NightscoutDeviceStatus,
                          deviceStatus.createdAt != .distantPast {
                    aidStatus = deviceStatus.aidStatus
                } else {
                    aidStatus = nil
                }
                
                // show the live activity if we're in master mode or (follower with a heartbeat) and only if the user has requested to show it
                // if we should show it, then let's continue processing the lastReading array to create a valid contentState
                // use enablement here so switching off retains the selected style
                if (UserDefaults.standard.isMaster || (!UserDefaults.standard.isMaster && UserDefaults.standard.followerBackgroundKeepAliveType == .heartbeat)) && UserDefaults.standard.liveActivitiesEnabled {
                    // IOB/COB is shared by all Live Activity families. Do not calculate or send it
                    // when the setting is off; widgets do not use therapy data either.
                    let resolvedTherapyMetrics = UserDefaults.standard.liveActivityShowIOBCOB
                        ? (therapyMetrics ?? TherapyMetricsManager.shared.snapshot()) : nil
                    // create the contentState that will update the dynamic attributes of the Live Activity Widget
                    var contentState = XDripWidgetAttributes.ContentState( bgReadingValues: bgReadingValues, bgReadingDates: bgReadingDates, isMgDl: UserDefaults.standard.bloodGlucoseUnitIsMgDl, slopeOrdinal: slopeOrdinal, deltaValueInUserUnit: deltaValueInUserUnit, urgentLowLimitInMgDl: UserDefaults.standard.urgentLowMarkValue, lowLimitInMgDl: UserDefaults.standard.lowMarkValue, highLimitInMgDl: UserDefaults.standard.highMarkValue, urgentHighLimitInMgDl: UserDefaults.standard.urgentHighMarkValue, liveActivityType: UserDefaults.standard.liveActivityType, carPlayLiveActivityType: UserDefaults.standard.carPlayLiveActivityType, dataSourceDescription: dataSourceDescription, followerPatientName: !UserDefaults.standard.isMaster ? UserDefaults.standard.followerPatientName : nil, sensorNoiseStateRawValue: sensorNoiseStateRawValue, aidStatus: aidStatus, therapyMetrics: resolvedTherapyMetrics)
                    
                    contentState.showIOBCOB = UserDefaults.standard.liveActivityShowIOBCOB
                    contentState.sensorWarmupEndDate = sensorWarmupEndDate
                    if UserDefaults.standard.isMaster,
                       let transmitter = bluetoothPeripheralManager?.getCGMTransmitter() as? CGMG5Transmitter,
                       let startDate = activeSensor?.startDate {
                        contentState.sensorWarmupConfirmationUntil = transmitter.sensorWarmupConfirmationUntil(for: startDate)
                    }
                    LiveActivityManager.shared.update(contentState: contentState, forceRestart: forceRestart)
                } else {
                    Task { await LiveActivityManager.shared.endAllActivities() }
                }
                
                // update the widget data stored in user defaults
                let bgReadingDatesAsDouble = bgReadingDates.map { date in
                    date.timeIntervalSince1970
                }
                
                // Widgets do not display IOB/COB. Including its changing calculation dates
                // defeats unchanged-payload suppression and needlessly reloads their timelines.
                let widgetSharedUserDefaultsModel = WidgetSharedUserDefaultsModel(bgReadingValues: bgReadingValues, bgReadingDatesAsDouble: bgReadingDatesAsDouble, isMgDl: UserDefaults.standard.bloodGlucoseUnitIsMgDl, slopeOrdinal: slopeOrdinal, deltaValueInUserUnit: deltaValueInUserUnit, urgentLowLimitInMgDl: UserDefaults.standard.urgentLowMarkValue, lowLimitInMgDl: UserDefaults.standard.lowMarkValue, highLimitInMgDl: UserDefaults.standard.highMarkValue, urgentHighLimitInMgDl: UserDefaults.standard.urgentHighMarkValue, dataSourceDescription: dataSourceDescription, followerPatientName: !UserDefaults.standard.isMaster ? UserDefaults.standard.followerPatientName : nil, aidStatus: aidStatus, therapyMetrics: nil, allowStandByHighContrast: UserDefaults.standard.allowStandByHighContrast, forceStandByBigNumbers: UserDefaults.standard.forceStandByBigNumbers)
                
                // store the model in the shared user defaults using a name that is uniquely specific to this copy of the app as installed on
                // the user's device - this allows several copies of the app to be installed without cross-contamination of widget data
                // Compare the complete widget model, including history, settings and status.
                if !bgReadingValues.isEmpty,
                   widgetPublication.shouldPublish(widgetSharedUserDefaultsModel, at: publicationDate, force: forceRestart),
                   let widgetData = try? JSONEncoder().encode(widgetSharedUserDefaultsModel) {
                    UserDefaults.storeInSharedUserDefaults(
                        value: widgetData,
                        forKey: WidgetSharedUserDefaultsModel.widgetDataKey(
                            for: Bundle.main.mainAppBundleIdentifier
                        )
                    )
                    widgetPublication.record(widgetSharedUserDefaultsModel, at: publicationDate, refreshDates:
                        companionPublicationRefreshDates(readingDate: bgReadingDates.first, aidStatus: aidStatus, therapyMetrics: nil))
                    shouldReloadWidgets = true
                }
            } else {
                Task { await LiveActivityManager.shared.endAllActivities() }
            }
        }
        // Unchanged data still reloads when a freshness boundary or an explicit refresh requires it.
        if shouldReloadWidgets {
            WidgetCenter.shared.reloadAllTimelines()
        }
    }
    
    // updates the toolbar UI to show the current snooze status of the app
    private func updateSnoozeStatus() {
        publishRootHomeState()
    }
    
    private func updatePostProcessingStatus() {
        publishRootHomeState()
    }
    
    private func setNightscoutSyncRequiredToTrue(forceNow: Bool) {
        if forceNow || (UserDefaults.standard.timeStampLatestNightscoutSyncRequest ?? Date.distantPast).timeIntervalSinceNow < -ConstantsNightscout.minimiumTimeBetweenTwoTreatmentSyncsInSeconds {
            UserDefaults.standard.timeStampLatestNightscoutSyncRequest = .now
            UserDefaults.standard.nightscoutSyncRequired = true
        }
    }
    
    private func updatePumpAndAIDStatusViews() {
        publishRootHomeState()
    }
}

// MARK: - conform to CGMTransmitter protocol

/// conform to CGMTransmitterDelegate
extension RootApplicationCoordinator: @preconcurrency CGMTransmitterDelegate {
    func dexcomG6CalibrationStateReceived(_ state: DexcomAlgorithmState, sensorStartDate: Date, from transmitter: CGMG5Transmitter) {
        guard UserDefaults.standard.isMaster,
              bluetoothPeripheralManager?.getCGMTransmitter() as? CGMG5Transmitter === transmitter,
              transmitter.needsSensorStartCode() else { return }

        if dexcomG6CalibrationTransmitter !== transmitter {
            dexcomG6InitialCalibrationPolicy = DexcomG6InitialCalibrationPolicy()
            clearDexcomG6CalibrationPrompt()
            dexcomG6CalibrationTransmitter = transmitter
        }

        guard let activeSensor,
              abs(activeSensor.startDate.timeIntervalSince(sensorStartDate)) <= CGMG5Transmitter.sensorStartDateTolerance else {
            dexcomG6InitialCalibrationPolicy = DexcomG6InitialCalibrationPolicy()
            clearDexcomG6CalibrationPrompt()
            return
        }

        let shouldPrompt = dexcomG6InitialCalibrationPolicy.update(state: state, sensorStartDate: sensorStartDate)
        guard dexcomG6InitialCalibrationPolicy.requiredState != nil else {
            clearDexcomG6CalibrationPrompt()
            return
        }
        guard shouldPrompt else { return }

        clearDexcomG6CalibrationPrompt()
        if UIApplication.shared.applicationState == .active {
            presentDexcomG6InitialCalibration()
        } else {
            // As with the raw-calibration flow, reopening the app also opens entry without
            // requiring a notification tap. Recheck the live state before presenting it.
            ApplicationManager.shared.addClosureToRunWhenAppWillEnterForeground(key: applicationManagerKeyDexcomG6Calibration) { [weak self] in
                self?.presentDexcomG6InitialCalibration()
            }
            createNotification(
                title: Texts_Calibrations.calibrationNotificationRequestTitle,
                body: Texts_Calibrations.calibrationNotificationRequestBody,
                identifier: ConstantsNotifications.NotificationIdentifiersForCalibration.dexcomG6InitialCalibrationRequest,
                sound: UNNotificationSound(named: UNNotificationSoundName(""))
            )
        }
    }

    func sensorSessionConfirmed(startDate: Date) {
        guard Thread.isMainThread else {
            DispatchQueue.main.async { [weak self] in
                self?.sensorSessionConfirmed(startDate: startDate)
            }
            return
        }

        guard bluetoothPeripheralManager?.getCGMTransmitter()?.needsSensorStartCode() == true,
              let activeSensor,
              let coreDataManager,
              abs(activeSensor.startDate.timeIntervalSince(startDate)) <= CGMG5Transmitter.sensorStartDateTolerance,
              activeSensor.confirmSessionStartedByApp() else {
            return
        }

        trace("validated Dexcom glucose data confirms sensor session started by xDrip with requested code %{public}@", log: log, category: ConstantsLog.categoryRootView, type: .info, activeSensor.requestedSensorCode ?? "none")

        coreDataManager.saveChanges()
        updateLabelsAndChart(overrideApplicationState: false)
    }

    func sensorSessionStartResultReceived(_ result: CGMSensorSessionStartResult) {
        guard Thread.isMainThread else {
            DispatchQueue.main.async { [weak self] in
                self?.sensorSessionStartResultReceived(result)
            }
            return
        }

        guard let transmitter = bluetoothPeripheralManager?.getCGMTransmitter(),
              transmitter.needsSensorStartCode(),
              let coreDataManager else {
            return
        }

        let origin = result.sessionOrigin(tolerance: CGMG5Transmitter.sensorStartDateTolerance)

        // reconcile the provisional local Sensor with an older session reported by the transmitter
        if origin == .existingSessionAdopted,
           activeSensor.map({ abs($0.startDate.timeIntervalSince(result.sessionStartDate)) > CGMG5Transmitter.sensorStartDateTolerance }) == true {
            newSensorDetected(sensorStartDate: result.sessionStartDate)
        }

        guard let activeSensor else { return }

        if origin == .startRejected {
            guard activeSensor.sensorSessionOrigin == .startRequested else { return }
            activeSensor.sensorSessionOrigin = .startRejected
            activeSensor.sensorCalibrationMode = .unknown
        } else {
            activeSensor.sensorSessionOrigin = origin
            activeSensor.sensorCalibrationMode = result.calibrationMode
        }

        coreDataManager.saveChanges()
        updateLabelsAndChart(overrideApplicationState: false)
    }

    func sensorStopDetected() {
        trace("sensor stop detected", log: log, category: ConstantsLog.categoryRootView, type: .info, troubleshooting: .standard(.sensor(.stopped)))
        
        bgPostProcessingManager?.handleSourceContextChanged()
        
        stopSensor(cGMTransmitter: self.bluetoothPeripheralManager?.getCGMTransmitter(), sendToTransmitter: false)
        
        UserDefaults.standard.activeSensorStartDate = nil
        UserDefaults.standard.activeSensorDescription = nil
        updateLiveActivityAndWidgets(forceRestart: false)
    }
    
    func libre2Gen2SensorDetected(serialNumber: String, sensorStartDate: Date, restoringReadings: Bool, from transmitter: CGMLibre2Transmitter) {
        guard let bluetoothPeripheralManager, bluetoothPeripheralManager.getCGMTransmitter() === transmitter else { return }

        if let activeSensor {
            let hadSerial = activeSensor.sensorSerialNumber != nil
            // Older builds saved the reading source but no session serial. Bind it
            // only when restoring the sole saved Gen 2 device that has been collecting.
            if activeSensor.bindLibre2Gen2Session(
                serialNumber: serialNumber,
                adoptUnidentifiedSession: restoringReadings
                    && bgReadingsAccessor?.last(forSensor: activeSensor, includingSuppressed: true)?.isLibre2Gen2 == true
                    && bluetoothPeripheralManager.getBluetoothPeripherals().filter { ($0 as? Libre2)?.usesGen2 == true }.count == 1
            ) {
                if !hadSerial { coreDataManager?.saveChanges() }
                trace("Libre 2 Gen 2 resumed the existing sensor session", log: log, category: ConstantsLog.categoryRootView, type: .info)
                return
            }
        }

        newSensorDetected(sensorStartDate: sensorStartDate, detectedSensorSerialNumber: serialNumber)
    }

    func newSensorDetected(sensorStartDate: Date?) {
        newSensorDetected(sensorStartDate: sensorStartDate, detectedSensorSerialNumber: nil)
    }

    private func newSensorDetected(sensorStartDate: Date?, detectedSensorSerialNumber: String?) {
        trace("new sensor detected", log: log, category: ConstantsLog.categoryRootView, type: .info, troubleshooting: .standard(.sensor(.detected)))

        let transmitter = bluetoothPeripheralManager?.getCGMTransmitter()
        if transmitter?.cgmTransmitterType() == .Libre3,
           let sensorStartDate, let activeSensor,
           abs(activeSensor.startDate.timeIntervalSince(sensorStartDate)) < 60 {
            return
        }
        if transmitter?.needsSensorStartCode() == true,
           let sensorStartDate,
           let activeSensor,
           abs(activeSensor.startDate.timeIntervalSince(sensorStartDate)) <= CGMG5Transmitter.sensorStartDateTolerance {
            return
        }

        bgPostProcessingManager?.handleSourceContextChanged()

        let pendingDexcomSensor = transmitter?.needsSensorStartCode() == true && activeSensor?.sensorSessionOrigin == .startRequested
            ? activeSensor
            : nil
        
        // transmitter can be nil for Libre2 because NFC can detect the sensor before the transmitter is assigned
        stopSensor(cGMTransmitter: transmitter, sendToTransmitter: false)
        
        // if sensorStartDate is given, then unwrap coreDataManager and startSensor
        if let sensorStartDate = sensorStartDate, let coreDataManager = coreDataManager {
            // use sensorCode nil, in the end there will be no start sensor command sent to the transmitter because we just received the sensorStartTime from the transmitter, so it's already started
            startSensor(cGMTransmitter: transmitter, sensorStarDate: sensorStartDate, sensorCode: nil,
                        coreDataManager: coreDataManager, sendToTransmitter: false,
                        detectedSensorSerialNumber: detectedSensorSerialNumber)

            if transmitter?.needsSensorStartCode() == true, let activeSensor {
                // keep request metadata only when replacing a provisional G6/ONE start
                if let pendingDexcomSensor {
                    activeSensor.copyDexcomStartMetadata(from: pendingDexcomSensor)
                    activeSensor.sensorSessionOrigin = .existingSessionAdopted
                } else {
                    activeSensor.sensorSessionOrigin = .transmitterDetected
                }
                coreDataManager.saveChanges()
            }
            
            UserDefaults.standard.activeSensorStartDate = sensorStartDate
        }
    }
    
    func sensorNotDetected() {
        trace("sensor not detected", log: log, category: ConstantsLog.categoryRootView, type: .info, troubleshooting: .standard(.sensor(.notDetected)))

        loopManager?.shareMetadata(clearReadings: true, sensorState: "not_started")

        createNotification(title: Texts_Common.warning, body: Texts_HomeView.sensorNotDetected, identifier: ConstantsNotifications.NotificationIdentifierForSensorNotDetected.sensorNotDetected, sound: nil)
    }
    
    /// Enforces the configured warm-up boundary independently of the value carried in a packet.
    /// A G7 can expose positive internal glucose estimates before warm-up completes. Those values
    /// are not displayable readings and must not reach storage, alerts, widgets, Watch, or AID.
    static func shouldSuppressReadingDuringWarmup(
        sensorAgeInSeconds: TimeInterval,
        minimumWarmUpRequiredInMinutes: Double
    ) -> Bool {
        sensorAgeInSeconds < minimumWarmUpRequiredInMinutes * 60
    }

    func dexcomG7StoredReadingDates(from transmitter: CGMG7Transmitter, sensorStartDate: Date, since: Date) -> [Date]? {
        guard let sensor = activeDexcomG7BackfillSensor(transmitter, sensorStartDate: sensorStartDate),
              let bgReadingsAccessor else { return nil }
        return bgReadingsAccessor.getLatestBgReadings(limit: nil, fromDate: since, forSensor: sensor,
                                                     ignoreRawData: false, ignoreCalculatedValue: false,
                                                     includingSuppressed: true, includingStartDate: true).map(\.timeStamp)
    }

    /// Keep a failed batch out of the contexts used to find missing readings on the next connection.
    static func saveG7Backfill(_ readings: [GlucoseData], sensor: Sensor, deviceName: String?,
                               coreDataManager: CoreDataManager) throws -> [(reading: BgReading, acceptedAt: Date)] {
        let samples = readings.filter { $0.glucoseLevelRaw > 0 && $0.glucoseLevelRaw.isFinite }
            .map { (date: $0.timeStamp, value: $0.glucoseLevelRaw, received: $0.backfilledAt ?? Date()) }
            .sorted { $0.date < $1.date }
        guard let first = samples.first, let last = samples.last else { return [] }
        let sensorID = sensor.objectID
        guard !sensorID.isTemporaryID, !sensor.isDeleted, sensor.endDate == nil else { throw CancellationError() }
        let start = sensor.startDate
        let saved = try coreDataManager.saveImport { context -> [(NSManagedObjectID, Date)] in
            guard let active = try context.existingObject(with: sensorID) as? Sensor,
                  active.endDate == nil, active.startDate == start else { throw CancellationError() }

            let tolerance = ConstantsDirectWatch.nativeReadingDuplicateWindow
            let request = BgReading.fetchRequest()
            request.predicate = NSPredicate(format: "sensor == %@ AND timeStamp >= %@ AND timeStamp <= %@", active,
                                            first.date.addingTimeInterval(-tolerance) as NSDate,
                                            last.date.addingTimeInterval(tolerance) as NSDate)
            request.sortDescriptors = [NSSortDescriptor(key: #keyPath(BgReading.timeStamp), ascending: true)]
            var existing = try context.fetch(request)
            let calibration = Calibration.fetchRequest()
            calibration.predicate = NSPredicate(format: "sensor == %@ AND sensorConfidence != 0 AND slopeConfidence != 0", active)
            calibration.sortDescriptors = [NSSortDescriptor(key: #keyPath(Calibration.timeStamp), ascending: false)]
            calibration.fetchLimit = 1
            let latest = try context.fetch(calibration).first
            let calibrator = NoCalibrator()
            var calibrations = [Calibration]()
            var inserted: [(BgReading, Date)] = []
            for sample in samples {
                guard !existing.contains(where: { abs($0.timeStamp.timeIntervalSince(sample.date)) <= tolerance }) else { continue }
                var previous = Array(existing.lazy.filter { $0.timeStamp < sample.date }.suffix(3).reversed())
                let reading = calibrator.createNewBgReading(rawData: sample.value, timeStamp: sample.date, sensor: active,
                    last3Readings: &previous, lastCalibrationsForActiveSensorInLastXDays: &calibrations, firstCalibration: nil,
                    lastCalibration: latest, deviceName: deviceName, nsManagedObjectContext: context)
                reading.phoneCollectedLive = false
                reading.watchCollectedLive = false
                if sample.received.timeIntervalSince(sample.date) > ConstantsBloodGlucose.minimumSecondsToConsiderAsBackfillDelay {
                    reading.backfilledAt = sample.received
                    active.noiseHistoryIsComplete = false
                }
                inserted.append((reading, Date()))
                existing.insert(reading, at: existing.firstIndex { $0.timeStamp > sample.date } ?? existing.endIndex)
            }
            guard !inserted.isEmpty else { return [] }
            try context.obtainPermanentIDs(for: inserted.map { $0.0 })
            return inserted.map { ($0.0.objectID, $0.1) }
        }
        let main = coreDataManager.mainManagedObjectContext
        return try saved.map { id, acceptedAt in
            guard let reading = try main.existingObject(with: id) as? BgReading else { throw CancellationError() }
            return (reading, acceptedAt)
        }
    }

    func dexcomG7BackfillReceived(_ readings: [GlucoseData], sensorStartDate: Date, from transmitter: CGMG7Transmitter) {
        guard activeDexcomG7BackfillSensor(transmitter, sensorStartDate: sensorStartDate) != nil else {
            trace("G7 Backfill discarded %{public}d readings after active sensor changed",
                  log: log, category: ConstantsLog.categoryCGMG7, type: .info, readings.count)
            return
        }
        var history = readings
        processNewGlucoseData(glucoseData: &history, sensorAge: nil, allowLiveDownstream: false)
    }

    private func activeDexcomG7BackfillSensor(_ transmitter: CGMG7Transmitter, sensorStartDate: Date) -> Sensor? {
        guard bluetoothPeripheralManager?.getCGMTransmitter() as? CGMG7Transmitter === transmitter,
              let activeSensor, abs(activeSensor.startDate.timeIntervalSince(sensorStartDate)) <= 300 else { return nil }
        return activeSensor
    }

    func cgmTransmitterInfoReceived(glucoseData: inout [GlucoseData], transmitterBatteryInfo: TransmitterBatteryInfo?, sensorAge: TimeInterval?) {
        // use the packet timestamp, as delayed readings must not move the warm-up end time
        let sensorStartDate = sensorAge.flatMap { age in
            age.isFinite && age >= 0 ? (glucoseData.map { $0.timeStamp }.max() ?? Date()).addingTimeInterval(-age) : nil
        }
        // update warm-up even when this packet doesn't produce a stored glucose reading
        defer {
            if liveActivitySensorWarmupEndDate(sensorStartDate: sensorStartDate) != nil || LiveActivityManager.shared.contentStateForPreview?.sensorWarmupEndDate != nil {
                updateLiveActivityAndWidgets(forceRestart: false, sensorStartDate: sensorStartDate)
            }
        }
        trace("in cgmTransmitterInfoReceived, transmitterBatteryInfo %{public}@", log: log, category: ConstantsLog.categoryRootView, type: .debug, transmitterBatteryInfo?.description ?? "not received")
        trace("in cgmTransmitterInfoReceived, sensor time in days %{public}@", log: log, category: ConstantsLog.categoryRootView, type: .debug, sensorAge?.days.round(toDecimalPlaces: 1).description ?? "not received")
        trace("in cgmTransmitterInfoReceived, glucoseData array size = %{public}@ values", log: log, category: ConstantsLog.categoryRootView, type: .info, glucoseData.count.description)
        
        // if received transmitterBatteryInfo not nil, then store it
        if let transmitterBatteryInfo = transmitterBatteryInfo {
            UserDefaults.standard.transmitterBatteryInfo = transmitterBatteryInfo
        }

        // Sensor status and battery packets are authoritative source communication even
        // when warmup or an error means no glucose can be stored.
        loopManager?.shareMetadata(lastCommunicationAt: Date())
        
        // list readings
        for (index, glucose) in glucoseData.enumerated() {
            trace("in cgmTransmitterInfoReceived, glucoseData %{public}@, value = %{public}@, timestamp = %{public}@", log: log, category: ConstantsLog.categoryRootView, type: .debug, String(format: "%02d", index), glucose.glucoseLevelRaw.round(toDecimalPlaces: 3).description, glucose.timeStamp.toStringForTrace(timeStyle: .long, dateStyle: .none))
        }
        
        // let's check to ensure that the sensor is not within the minimum warm-up time as defined in ConstantsMaster
        var supressReadingIfSensorIsWarmingUp: Bool = false
        
        if let sensorAgeInSeconds = sensorAge {
            let cgmTransmitterType = bluetoothPeripheralManager?.getCGMTransmitter()?.cgmTransmitterType()
            let minimumWarmUpRequiredInMinutes = bluetoothPeripheralManager?.getCGMTransmitter()?.sensorWarmupDurationInMinutes() ?? (cgmTransmitterType == .dexcomG7 ? ConstantsMaster.minimumSensorWarmUpRequiredInMinutesDexcomG7 : ConstantsMaster.minimumSensorWarmUpRequiredInMinutes)
            let secondsUntilWarmUpComplete = (minimumWarmUpRequiredInMinutes * 60) - sensorAgeInSeconds

            if Self.shouldSuppressReadingDuringWarmup(
                sensorAgeInSeconds: sensorAgeInSeconds,
                minimumWarmUpRequiredInMinutes: minimumWarmUpRequiredInMinutes
            ) {
                supressReadingIfSensorIsWarmingUp = true
                
                let warmupMinutesRemaining = Int(secondsUntilWarmUpComplete / 60)
                trace("in cgmTransmitterInfoReceived, sensor is still warming up. BG reading processing will remain suppressed for another %{public}@ minutes. (%{public}@ minutes warm-up required).", log: log, category: ConstantsLog.categoryRootView, type: .info, troubleshooting: .standard(.sensor(.warmingUp(minutesRemaining: warmupMinutesRemaining))), warmupMinutesRemaining.description, minimumWarmUpRequiredInMinutes.description)
            }
        }
        
        // process new readings if sensor is not still warming up
        if !supressReadingIfSensorIsWarmingUp {
            processNewGlucoseData(glucoseData: &glucoseData, sensorAge: sensorAge)
            
            // now try and log a transmitter read success line to the trace files.
            // this will only happen once per hour after launching the app
            if let activeSensor = activeSensor, let bgReadingsAccessor = bgReadingsAccessor, let transmitterReadSuccessDisplay = TransmitterReadSuccessManager(bgReadingsAccessor: bgReadingsAccessor).getReadSuccessForLogs(forSensor: activeSensor, notBefore: nil, timeStampOfLastLogCreated: transmitterReadSuccessTimeStampOfLastLogCreated), transmitterReadSuccessDisplay.expected24h > 0 {
                let success24h: Double = transmitterReadSuccessDisplay.success24h
                
                // Compute how much history we actually have (after cutoff, capped to 24h)
                let now = Date()
                let hoursAvailable: Double = {
                    guard let earliest = transmitterReadSuccessDisplay.earliestTimestampInLast24h else { return 0 }
                    return min(24.0, max(0, now.timeIntervalSince(earliest) / 3600.0))
                }()
                
                // Decide the window label to use
                let gap = transmitterReadSuccessDisplay.nominalGapInSeconds
                let fullExpected24h = Int(floor((24.0 * 3600.0) / Double(gap)))
                let label: String = (transmitterReadSuccessDisplay.expected24h >= fullExpected24h) ? "24h" : String(format: "~%.0fh", hoursAvailable)
                let windowHours = transmitterReadSuccessDisplay.expected24h >= fullExpected24h
                    ? 24
                    : Int(hoursAvailable.rounded())
                let missedReadings = transmitterReadSuccessDisplay.expected24h - transmitterReadSuccessDisplay.actual24h
                let roundedSuccess = Int(success24h.round(toDecimalPlaces: 2))
                
                trace(
                    "in cgmTransmitterInfoReceived, transmitter Read Success: %{public}@ percent over the last %{public}@. %{public}@ missed readings from %{public}@",
                    log: log,
                    category: ConstantsLog.categoryRootView,
                    type: .info,
                    // Reuse the existing once-per-hour calculation. Only aggregate counts and the
                    // bounded analysis window enter the shareable log. No transmitter identity does.
                    troubleshooting: .standard(.transmitterReadSuccess(
                        percent: roundedSuccess,
                        missedReadings: missedReadings,
                        expectedReadings: transmitterReadSuccessDisplay.expected24h,
                        windowHours: windowHours
                    )),
                    roundedSuccess.description,
                    label,
                    missedReadings.description,
                    transmitterReadSuccessDisplay.expected24h.description
                )
                
                transmitterReadSuccessTimeStampOfLastLogCreated = .now
            } else {
                trace("in cgmTransmitterInfoReceived, cannot calculate hourly transmitter read success", log: log, category: ConstantsLog.categoryRootView, type: .debug)
            }
        }
    }
    
    func errorOccurred(xDripError: XdripError) {
        if xDripError.priority == .HIGH {
            
            createNotification(title: Texts_Common.warning, body: xDripError.errorDescription, identifier: ConstantsNotifications.notificationIdentifierForxCGMTransmitterDelegatexDripError, sound: nil)
        }
    }

    func sensorHealthEventOccurred(_ event: CGMSensorHealthEvent) {
        guard UserDefaults.standard.isMaster else { return }

        sensorHealthIssueManager.report(
            event,
            sensorID: activeSensor?.id,
            sensorStartDate: activeSensor?.startDate
        )
        loopManager?.shareMetadata(clearReadings: sensorHealthIssueManager.visibleIssue?.severity == .terminal)
        // G6 status packets can finish warm-up or report a problem without delivering glucose.
        if bluetoothPeripheralManager?.getCGMTransmitter() is CGMG5Transmitter,
           liveActivitySensorWarmupEndDate() != nil || LiveActivityManager.shared.contentStateForPreview?.sensorWarmupEndDate != nil {
            publishRootHomeState()
            updateLiveActivityAndWidgets(forceRestart: false)
        }
    }
}

// MARK: - conform to UNUserNotificationCenterDelegate protocol

/// conform to UNUserNotificationCenterDelegate, for notifications
extension RootApplicationCoordinator: @preconcurrency UNUserNotificationCenterDelegate {
    // called when notification created while app is in foreground
    func userNotificationCenter(_ center: UNUserNotificationCenter, willPresent notification: UNNotification, withCompletionHandler completionHandler: @escaping (UNNotificationPresentationOptions) -> Void) {
        if notification.request.identifier == ConstantsNotifications.NotificationIdentifiersForCalibration.dexcomG6InitialCalibrationRequest {
            presentDexcomG6InitialCalibration()
            completionHandler([])
            return
        }
        if notification.request.identifier == ConstantsNotifications.NotificationIdentifiersForCalibration.initialCalibrationRequest {
            
            // request calibration
            requestCalibration(userRequested: false)
            
            /// remove applicationManagerKeyInitialCalibration from application key manager - there's no need to initiate the calibration via this closure
            ApplicationManager.shared.removeClosureToRunWhenAppWillEnterForeground(key: self.applicationManagerKeyInitialCalibration)
            
            // call completionhandler to avoid that notification is shown to the user
            completionHandler([])
        } else if notification.request.identifier == ConstantsNotifications.NotificationIdentifierForSensorNotDetected.sensorNotDetected {
            
            // call completionhandler to show the notification even though the app is in the foreground, without sound
            completionHandler([.banner, .list])
        } else if notification.request.identifier == ConstantsNotifications.NotificationIdentifierForTransmitterNeedsPairing.transmitterNeedsPairing {
            
            // so actually the app was in the foreground, at the  moment the Transmitter Class called the cgmTransmitterNeedsPairing function, there's no need to show the notification, we can immediately call back the cgmTransmitter initiatePairing function
            completionHandler([])
            bluetoothPeripheralManager?.initiatePairing()
        } else if notification.request.identifier.hasPrefix(SensorExpiryReminderManager.notificationPrefix) {
            completionHandler([.banner, .list, .sound])
        } else if notification.request.identifier.hasPrefix(SensorHealthIssueManager.notificationIdentifierPrefix) {
            let isTerminal = notification.request.content.userInfo[SensorHealthIssueManager.notificationIsTerminalUserInfoKey] as? Bool == true

            // Home owns the foreground visual for sensor-health episodes. Suppressing the system
            // banner avoids showing the same title and message twice. A terminal failure remains
            // a real alarm, so it may still make its one-off sound and remain in Notification Center.
            completionHandler(isTerminal ? [.sound, .list] : [])
            // this will verify if it concerns an alert notification, if not pickerviewData will be nil
        } else if let pickerViewData = alertManager?.userNotificationCenter(center, willPresent: notification, withCompletionHandler: completionHandler) {
            presentPicker(pickerViewData)
        }  else if notification.request.identifier == ConstantsNotifications.notificationIdentifierForVolumeTest {
            // user is testing iOS Sound volume in the settings. Only the sound should be played, the alert itself will not be shown
            completionHandler([.sound, .list])
        } else if notification.request.identifier == ConstantsNotifications.notificationIdentifierForxCGMTransmitterDelegatexDripError {
            // call completionhandler to show the notification even though the app is in the foreground, without sound
            completionHandler([.banner, .list])
        }
    }
    
    // called when user clicks a notification
    func userNotificationCenter(_ center: UNUserNotificationCenter, didReceive response: UNNotificationResponse, withCompletionHandler completionHandler: @escaping () -> Void) {
        // call completionHandler when exiting function
        defer {
            // call completionhandler
            completionHandler()
        }
        
        if response.notification.request.identifier == ConstantsNotifications.NotificationIdentifiersForCalibration.dexcomG6InitialCalibrationRequest {
            // Foreground entry may already have presented the same request.
            presentDexcomG6InitialCalibration()
        } else if response.notification.request.identifier == ConstantsNotifications.NotificationIdentifiersForCalibration.initialCalibrationRequest {
            // nothing required, the requestCalibration function will be called as it's been added to ApplicationManager
            trace("in userNotificationCenter didReceive, user pressed calibration notification to open the app, requestCalibration should be called because closure is added in ApplicationManager.shared", log: log, category: ConstantsLog.categoryRootView, type: .info)
        } else if response.notification.request.identifier == ConstantsNotifications.NotificationIdentifierForSensorNotDetected.sensorNotDetected {
            // if user clicks notification "sensor not detected", then show uialert with title and body
            presentAlert(title: Texts_Common.warning, message: Texts_HomeView.sensorNotDetected)
        } else if response.notification.request.identifier == ConstantsNotifications.NotificationIdentifierForTransmitterNeedsPairing.transmitterNeedsPairing {
            // nothing required, the pairing function will be called as it's been added to ApplicationManager in function cgmTransmitterNeedsPairing
        } else if response.notification.request.identifier.hasPrefix(SensorExpiryReminderManager.notificationPrefix) {
            let identifier = response.notification.request.identifier
            center.removePendingNotificationRequests(withIdentifiers: [identifier])
            center.removeDeliveredNotifications(withIdentifiers: [identifier])
        } else if response.notification.request.identifier.hasPrefix(SensorHealthIssueManager.notificationIdentifierPrefix) {
            let notificationIdentifier = response.notification.request.identifier
            let isTerminal = response.notification.request.content.userInfo[SensorHealthIssueManager.notificationIsTerminalUserInfoKey] as? Bool == true

            if isTerminal, let alertManager {
                // This branch deliberately bypasses the conventional snooze response. Clear the
                // one-off alarm explicitly so an Override Mute sound cannot continue after Home opens.
                alertManager.clearOneOffSensorFailureAlarm(notificationIdentifier: notificationIdentifier)
            } else {
                center.removePendingNotificationRequests(withIdentifiers: [notificationIdentifier])
                center.removeDeliveredNotifications(withIdentifiers: [notificationIdentifier])
            }

            // Notification taps only return to Home. Direct detail navigation would leave the
            // active banner behind and make the notification and banner behave like separate
            // alerts. The in-app banner remains the single route to the relevant detail view.
            rootTabStateModel?.showHomeForSensorHealthNotification()
        } else {
            // it's not an initial calibration request notification that the user clicked, by calling alertManager?.userNotificationCenter, we check if it was an alert notification that was clicked and if yes pickerViewData will have the list of alert snooze values
            if let pickerViewData = alertManager?.userNotificationCenter(center, didReceive: response) {
                trace("in userNotificationCenter didReceive, user pressed an alert notification to open the app", log: log, category: ConstantsLog.categoryRootView, type: .info)
                presentPicker(pickerViewData)
            } else {
                // it as also not an alert notification that the user clicked, there might come in other types of notifications in the future
            }
        }
    }
}

// MARK: - conform to FollowerDelegate protocol

extension RootApplicationCoordinator: @preconcurrency FollowerDelegate {
    func followerGapFillDidMergeHistory(_ result: NightscoutFollowerGapFillResult) {
        guard !UserDefaults.standard.isMaster,
              UserDefaults.standard.followerDataSourceType == .nightscout
        else { return }

        statisticsManager?.invalidate()
        if result.bgReadingsAdded > 0,
           let startDate = result.bgProcessingStartDate,
           let bgPostProcessingManager {
            _ = bgPostProcessingManager.processBgReadings(
                processingStartDateOverride: startDate,
                allowHistoricalDownstreamRewrite: false
            )
        }
        rootHomeStateModel.invalidateCharts()
        updateMiniChart()
        updateStatistics()
        NotificationCenter.default.post(name: .nightscoutFollowerGapFillDidMergeHistory, object: nil)
    }

    func followerInfoReceived(followGlucoseDataArray: inout [FollowerBgReading]) {
        // Successful follower transactions may contain no new glucose, but still refresh communication state.
        loopManager?.shareMetadata(lastCommunicationAt: UserDefaults.standard.timeStampOfLastFollowerConnection ?? Date())

        if let coreDataManager = coreDataManager, let bgReadingsAccessor = bgReadingsAccessor { //}, let followManager = (UserDefaults.standard.followerDataSourceType == .nightscout ? self.nightscoutFollowManager : self.libreLinkUpFollowManager) {

            let isMgDl = UserDefaults.standard.bloodGlucoseUnitIsMgDl
            let previousVisibleReadingTimeStamp = latestVisibleReadingTimeStamp()
            
            // assign value of timeStampLastBgReading
            var timeStampLastBgReading = Date(timeIntervalSince1970: 0)
            
            // get lastReading, ignore sensor as this should be nil because this is follower mode
            // When follower post processing is reducing faster source data down to
            // 5 minute output, new follower readings must still be compared against
            // the latest stored source reading here. Otherwise a suppressed source
            // reading could look "missing" and get recreated on the next download.
            if let lastReading = bgReadingsAccessor.last(forSensor: nil, includingSuppressed: true) {
                timeStampLastBgReading = lastReading.timeStamp
                
                trace("in followerInfoReceived, timeStampLastBgReading = %{public}@", log: self.log, category: ConstantsLog.categoryRootView, type: .info, timeStampLastBgReading.toStringForTrace(timeStyle: .long, dateStyle: .long))
            }
            
            let previousTimeStampLastBgReading = timeStampLastBgReading
            
            var firstCreatedBgReadingTimeStamp: Date?
            var acceptedReadings: [(reading: BgReading, acceptedAt: Date)] = []

            let duplicateReadingWindow = TimeInterval(minutes: 2.5)
            let oldestIncomingTimeStamp = followGlucoseDataArray.map { $0.timeStamp }.min()
            let newestIncomingTimeStamp = followGlucoseDataArray.map { $0.timeStamp }.max()
            var existingBgReadingsInIncomingRange = [BgReading]()

            if let oldestIncomingTimeStamp = oldestIncomingTimeStamp, let newestIncomingTimeStamp = newestIncomingTimeStamp {
                existingBgReadingsInIncomingRange = bgReadingsAccessor.getBgReadings(from: oldestIncomingTimeStamp.addingTimeInterval(-duplicateReadingWindow), to: newestIncomingTimeStamp.addingTimeInterval(duplicateReadingWindow), on: coreDataManager.mainManagedObjectContext, includingSuppressed: true)
            }
            
            // iterate through array, elements are ordered by timestamp, first is the youngest, let's create first the oldest, although it shouldn't matter in what order the readings are created
            for (_, followGlucoseData) in followGlucoseDataArray.enumerated().reversed() {
                let checktimestamp = Date(timeInterval: 5.0 * 60.0 - 10.0, since: timeStampLastBgReading)
                let existingReadingInSameSlot = existingBgReadingsInIncomingRange.contains { abs($0.timeStamp.timeIntervalSince(followGlucoseData.timeStamp)) <= duplicateReadingWindow }

                // Calendar Follow payloads carry a small history window so the follower can recover
                // missed calendar syncs. Keep the older-than-latest gap-fill rule scoped to Calendar
                // Follow so the behaviour of the other follower sources remains unchanged.
                let isHistoricalGapFill = UserDefaults.standard.followerDataSourceType == .calendar && followGlucoseData.timeStamp <= checktimestamp && !existingReadingInSameSlot

                if followGlucoseData.timeStamp > timeStampLastBgReading || isHistoricalGapFill {
                    var newReading: BgReading?

                    // create a new reading
                    // we'll need to check which should be the active followerManager to know where to call the function
                    switch UserDefaults.standard.followerDataSourceType {
                    case .nightscout:
                        if let followManager = nightscoutFollowManager {
                            newReading = followManager.createBgReading(followGlucoseData: followGlucoseData)
                        }

                    case .libreLinkUp, .libreLinkUpRussia:
                        if let followManager = libreLinkUpFollowManager {
                            newReading = followManager.createBgReading(followGlucoseData: followGlucoseData)
                        }

                    case .dexcomShare:
                        if let followManager = dexcomShareFollowManager {
                            newReading = followManager.createBgReading(followGlucoseData: followGlucoseData)
                        }

                    case .medtrumEasyView:
                        if let followerManager = medtrumEasyViewFollowManager {
                            newReading = followerManager.createBgReading(followGlucoseData: followGlucoseData)
                        }

                    case .calendar:
                        if let followManager = calendarFollowManager {
                            newReading = followManager.createBgReading(followGlucoseData: followGlucoseData)
                        }

                    case .careLink:
                        // Convert through CareLink's follower factory, then continue through the
                        // same Core Data and downstream integration flow as every other source.
                        if let followManager = careLinkFollowManager {
                            newReading = followManager.createBgReading(followGlucoseData: followGlucoseData)
                        }

                    }

                    if let newReading = newReading {
                        // Keep every accepted sample, including backfills, for logging after processing.
                        acceptedReadings.append((newReading, Date()))
                        trace(
                            "in followerInfoReceived, created new bgreading: value = %{public}@ %{public}@, timestamp = %{public}@",
                            log: self.log,
                            category: ConstantsLog.categoryRootView,
                            type: .info,
                            followGlucoseData.sgv.mgDlToMmol(mgDl: isMgDl).bgValueToString(mgDl: isMgDl),
                            isMgDl ? Texts_Common.mgdl : Texts_Common.mmol,
                            followGlucoseData.timeStamp.toStringForTrace(timeStyle: .long, dateStyle: .long)
                        )
                        existingBgReadingsInIncomingRange.append(newReading)
                        existingBgReadingsInIncomingRange.sort { $0.timeStamp < $1.timeStamp }
                    }

                    if firstCreatedBgReadingTimeStamp == nil {
                        firstCreatedBgReadingTimeStamp = followGlucoseData.timeStamp
                    }
                    
                    // set timeStampLastBgReading to new timestamp
                    if followGlucoseData.timeStamp > timeStampLastBgReading {
                        timeStampLastBgReading = followGlucoseData.timeStamp
                    }
                }
            }
            
            if firstCreatedBgReadingTimeStamp != nil {
                trace("in followerInfoReceived, new reading(s) successfully created", log: self.log, category: ConstantsLog.categoryRootView, type: .info)
                
                // save in core data
                coreDataManager.saveChanges()
                statisticsManager?.invalidate()
                
                let shouldProcessDownstream: Bool
                if UserDefaults.standard.followerBackgroundKeepAliveType == .disabled, let firstCreatedBgReadingTimeStamp = firstCreatedBgReadingTimeStamp {
                    let processingStartDateOverride = previousTimeStampLastBgReading.timeIntervalSince1970 > 0 ? min(previousTimeStampLastBgReading.addingTimeInterval(-1.0), firstCreatedBgReadingTimeStamp) : firstCreatedBgReadingTimeStamp
                    if let bgPostProcessingManager = bgPostProcessingManager {
                        shouldProcessDownstream = bgPostProcessingManager.processBgReadings(
                            processingStartDateOverride: processingStartDateOverride,
                            allowHistoricalDownstreamRewrite: bgPostProcessingManager.hasActiveDownstreamPostProcessing(),
                            downstreamGate: .newerVisibleReading(previousTimeStamp: previousVisibleReadingTimeStamp)
                        ).shouldProcessDownstream
                    } else {
                        shouldProcessDownstream = BgReadingDownstreamPolicy.shouldProcess(
                            previousVisibleReadingTimeStamp: previousVisibleReadingTimeStamp,
                            currentVisibleReadingTimeStamp: latestVisibleReadingTimeStamp()
                        )
                    }
                } else {
                    shouldProcessDownstream = bgPostProcessingManager?.processLatestReadings(
                        previousVisibleReadingTimeStamp: previousVisibleReadingTimeStamp
                    ).shouldProcessDownstream ?? BgReadingDownstreamPolicy.shouldProcess(
                        previousVisibleReadingTimeStamp: previousVisibleReadingTimeStamp,
                        currentVisibleReadingTimeStamp: latestVisibleReadingTimeStamp()
                    )
                }

                for accepted in acceptedReadings {
                    TroubleshootingLogStore.shared.record(.standard(.glucoseAccepted(
                        mgDl: accepted.reading.finalValue,
                        source: TroubleshootingLogSource(UserDefaults.standard.followerDataSourceType),
                        measuredAt: accepted.reading.timeStamp,
                        originalMgDl: accepted.reading.calculatedValue
                    ), timestamp: accepted.acceptedAt))
                }

                // Suppressed source readings remain stored for post-processing context and diagnostics,
                // but only a newer visible reading may enter the app's downstream processing pipeline.
                guard shouldProcessDownstream else { return }

                // Publish the final stored value before optional downstream consumers perform their work.
                updateLiveActivityAndWidgets(forceRestart: false)

                rootHomeStateModel.invalidateCharts()

                // update all text in  first screen
                updateLabelsAndChart(overrideApplicationState: false)

                // update the mini-chart
                updateMiniChart()

                // update statistics related outlets
                updateStatistics()

                // update data source info
                updateDataSourceInfo()
                
                // if we're downloading follower data from something other
                // than Nightscout, then let's upload it to Nightscout
                // (this will only happen if we're not following Nightscout
                // and if the user has requested to upload follower BG values
                // to Nightscout
                // Use the same Nightscout upload decision path in follower mode.
                // The manager can safely no-op when nothing new needs uploading,
                // and it avoids RootView having to predict whether a previous
                // post processing pass already covered the newest reading.
                nightscoutSyncManager?.uploadLatestBgReadings(lastConnectionStatusChangeTimeStamp: lastConnectionStatusChangeTimeStamp())
                
                // check alerts, create notification, set app badge
                checkAlertsCreateNotificationAndSetAppBadge()
                
                healthKitManager?.storeBgReadings()
                
                if let bgReadingSpeaker = bgReadingSpeaker {
                    bgReadingSpeaker.speakNewReading(lastConnectionStatusChangeTimeStamp: lastConnectionStatusChangeTimeStamp())
                }
                
                bluetoothPeripheralManager?.sendLatestReading()
                
                // ask calendarManager to process new reading, ignore last connection change timestamp because this is follower mode, there is no connection to a transmitter
                calendarManager?.processNewReading(lastConnectionStatusChangeTimeStamp: nil)
                
                contactImageManager?.processNewReading()
                
                loopManager?.share()
                
                watchManager?.updateWatchApp(forceComplicationUpdate: false)
            }
        }
    }
}

// MARK: - conform to ActiveSensorProviding protocol

extension RootApplicationCoordinator: @preconcurrency ActiveSensorProviding { }
