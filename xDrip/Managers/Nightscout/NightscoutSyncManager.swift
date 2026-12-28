import Combine
import CoreData
import Foundation
import os
import UIKit

public class NightscoutSyncManager: NSObject, ObservableObject {
    
    private struct NightscoutDeleteEntriesResponse: Decodable {
        private struct LegacyResult: Decodable {
            let n: Int?
        }

        let deletedEntriesCount: Int?

        private enum CodingKeys: String, CodingKey {
            case n
            case deletedCount
            case result
        }

        init(from decoder: Decoder) throws {
            let container = try decoder.container(keyedBy: CodingKeys.self)
            let legacyResult = try container.decodeIfPresent(LegacyResult.self, forKey: .result)
            deletedEntriesCount = try container.decodeIfPresent(Int.self, forKey: .n)
                ?? container.decodeIfPresent(Int.self, forKey: .deletedCount)
                ?? legacyResult?.n
        }
    }

    // An overlapping import must repeat its ID lookup if another response inserted treatments
    // while it was waiting. Keep this revision on main with the treatment mutations.
    @MainActor private var treatmentImportRevision = 0

    /// Plain snapshot used by queued historical BG replacement.
    ///
    /// Replacement may wait for an active replacement upload and split a large payload into several
    /// requests. Managed objects may change or fault during that delay, so the queued work receives
    /// the exact timestamp and Nightscout dictionary captured at scheduling time.
    private struct BgReadingReplacementPayload {
        let timeStamp: Date
        let dictionaryRepresentationForNightscoutUpload: [String: Any]
        let revision = UUID()
        var obeysUploadSchedule = false
    }
    
    // MARK: - public properties
    
    /// holds and persists the nightscout profile data
    var profile = NightscoutProfile()
    
    /// holds and persists the nightscout device status data
    @Published var deviceStatus = NightscoutDeviceStatus()
    
    // MARK: - private properties
    
    /// set the shared userdefaults
    private let sharedUserDefaults = UserDefaults(suiteName: Bundle.main.appGroupSuiteName)
    
    /// path for readings and calibrations
    private let nightscoutEntriesPath = "/api/v1/entries"
    private let nightscoutEntriesJsonPath = "/api/v1/entries.json"
    
    /// path for treatments
    private let nightscoutTreatmentPath = "/api/v1/treatments"
    
    /// path for devicestatus
    private let nightscoutDeviceStatusPath = "/api/v1/devicestatus"
    
    /// path to test API Secret
    private let nightscoutAuthTestPath = "/api/v1/experiments/test"
    
    /// path for profile entries
    private let nightscoutProfilePath = "/api/v1/profile"
    
    /// for logging
    private var oslog = OSLog(subsystem: ConstantsLog.subSystem, category: ConstantsLog.categoryNightscoutSyncManager)
    
    /// BgReadingsAccessor instance
    private let bgReadingsAccessor: BgReadingsAccessor
    
    /// SensorsAccessor instance
    private let sensorsAccessor: SensorsAccessor
    
    /// CalibrationsAccessor instance
    private let calibrationsAccessor: CalibrationsAccessor
    
    /// TreatmentEntryAccessor
    private let treatmentEntryAccessor: TreatmentEntryAccessor

    /// NightscoutDeviceStatusAccessor
    private let nightscoutDeviceStatusAccessor: NightscoutDeviceStatusAccessor

    /// NightscoutProfileAccessor
    private let nightscoutProfileAccessor: NightscoutProfileAccessor
    
    /// reference to coreDataManager
    private let coreDataManager: CoreDataManager
    
    /// to solve problem that sometemes UserDefaults key value changes is triggered twice for just one change
    private let keyValueObserverTimeKeeper: KeyValueObserverTimeKeeper = .init()
    
    /// in case errors occur like credential check error, then this closure will be called with title and message
    private let messageHandler: ((String, String) -> Void)?
    
    /// temp storage transmitterBatteryInfo, if changed then upload to Nightscout will be done
    private var latestTransmitterBatteryInfo: TransmitterBatteryInfo?
    
    /// temp storate uploader battery level, if changed then upload to Nightscout will be done
    private var latestUploaderBatteryLevel: Float?
    
    /// timestamp of the last actual sync (for global throttling)
    private var lastActualSyncTime: Date? = nil
    
    // Relaunch debouncing to avoid multiple immediate sync restarts
    private var relaunchScheduled: Bool = false
    private var lastRelaunchAt: Date = .distantPast
    private let relaunchDebounceInterval: TimeInterval = 1.0
    private let idleNightscoutSyncInterval: TimeInterval = 300 // 5 minutes cooldown when the last sync found no changes
    private var lastSyncHadChanges: Bool = true
    private var didUpdateProfileDuringLastSync: Bool = false
    private var didUpdateDeviceStatusDuringLastSync: Bool = false
    private var pendingForegroundSync: Bool = false
    private var lastBackgroundFollowerRefreshAt: Date = .distantPast
    private let backgroundFollowerRefreshCooldown: TimeInterval = 60

    /// Keep replacement requests in scheduling order so a later cadence change
    /// cannot overtake an earlier exact deletion or value update.
    private var bgReadingsReplacementTask: Task<Void, Never>?
    private var bgReadingsReplacementTaskIdentifier: String?
    private var automaticReadingsTask: Task<Void, Never>?
    /// What this address didn't accept.
    private var refusedReadings = (destination: "", readings: DirectWatchRefusedReadings())
    private var bgReadingsReplacementBlocksDirectLiveUpload = false
    private var pendingDirectBgUploadAfterReplacement = false
    private var pendingDirectBgUploadLastConnectionStatusChangeTimeStamp: Date?
    static let historicalBgQueueKey = "nightscoutHistoricalBgQueue"

    private lazy var pendingHistoricalBgReplacements: [Date: BgReadingReplacementPayload] = {
        let queue = UserDefaults.standard.dictionary(forKey: Self.historicalBgQueueKey)
        guard queue?["destination"] as? String == bgUploadDestination,
              let entries = queue?["entries"] as? [[String: Any]] else { return [:] }
        var readings = [Date: BgReadingReplacementPayload]()
        for entry in entries {
            guard let date = entry["timestamp"] as? Date,
                  let payload = entry["payload"] as? [String: Any] else { continue }
            readings[date] = BgReadingReplacementPayload(timeStamp: date, dictionaryRepresentationForNightscoutUpload: payload,
                                                         obeysUploadSchedule: entry["obeysUploadSchedule"] as? Bool ?? false)
        }
        return readings
    }()

    private lazy var pendingHistoricalBgDestination =
        UserDefaults.standard.dictionary(forKey: Self.historicalBgQueueKey)?["destination"] as? String

    private func saveHistoricalBgQueue() {
        // Keep unsent corrections across restarts and scoped to the original site.
        guard let destination = pendingHistoricalBgDestination, !pendingHistoricalBgReplacements.isEmpty else {
            UserDefaults.standard.removeObject(forKey: Self.historicalBgQueueKey)
            return
        }
        let entries = pendingHistoricalBgReplacements.values.map {
            ["timestamp": $0.timeStamp, "payload": $0.dictionaryRepresentationForNightscoutUpload,
             "obeysUploadSchedule": $0.obeysUploadSchedule] as [String: Any]
        }
        UserDefaults.standard.set(["destination": destination, "entries": entries], forKey: Self.historicalBgQueueKey)
    }

    private var bgUploadDestination: String {
        let defaults = UserDefaults.standard
        return "\(defaults.nightscoutUrl ?? "")|\(defaults.nightscoutPort)"
    }

    /// The LibreLinkUp sensor start currently being posted to Nightscout.
    /// This closes the short window between starting the request and persisting its success.
    private var libreLinkUpSensorStartUploadInFlight: Date?
    
    /// - when was the sync of treatments with Nightscout started.
    /// - if nil then there's no sync running
    /// - if not nil then the value tells when nightscout sync was started, without having finished (otherwise it should be nil)
    private var nightscoutSyncStartTimeStamp: Date?
    
    /// if nightscoutSyncStartTimeStamp is not nil, and more than this TimeInterval from now, then we can assume nightscout sync has failed during a previous attempt
    ///
    /// normally nightscoutSyncStartTimeStamp should be nil if it failed, but it could be due to a coding error that the value is not reset to nil
    private let maxDurationNightscoutSync = TimeInterval(minutes: 1)
    
    /// a sync may have started, and while running, the user may have created a new treatment. In that case, a sync will not be restarted, but wait till the previous is finished. This variable is used to verify if a new sync is required after having finished one
    ///
    /// Must be read/written in main thread !!
    private var nightscoutSyncRequired = false
    
    /// dateFormatter to correctly decode the received timestamps into UTC
    private lazy var dateFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "M/d/yyyy h:mm:ss a"
        formatter.timeZone = TimeZone(abbreviation: "UTC")
        return formatter
    }()
    
    /// generic jsonDecoder to format correctly the timestamps
    private lazy var jsonDecoder: JSONDecoder? = {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .formatted(dateFormatter)
        return decoder
    }()
    
    // MARK: - initializer
    
    /// initializer
    /// - parameters:
    ///     - coreDataManager : needed to get latest readings
    ///     - messageHandler : to show the result of the sync to the user. this closure will be called with title and message
    init(coreDataManager: CoreDataManager, messageHandler: ((_ timessageHandlertle: String, _ message: String) -> Void)?) {
        // init properties
        self.coreDataManager = coreDataManager
        self.bgReadingsAccessor = BgReadingsAccessor(coreDataManager: coreDataManager)
        self.calibrationsAccessor = CalibrationsAccessor(coreDataManager: coreDataManager)
        self.messageHandler = messageHandler
        self.sensorsAccessor = SensorsAccessor(coreDataManager: coreDataManager)
        self.treatmentEntryAccessor = TreatmentEntryAccessor(coreDataManager: coreDataManager)
        self.nightscoutDeviceStatusAccessor = NightscoutDeviceStatusAccessor(coreDataManager: coreDataManager)
        self.nightscoutProfileAccessor = NightscoutProfileAccessor(coreDataManager: coreDataManager)
        
        super.init()

        NotificationCenter.default.addObserver(self, selector: #selector(handleAppDidBecomeActive), name: UIApplication.didBecomeActiveNotification, object: nil)
        
        // let's try and import the nightscout profile data if stored in userdefaults
        // we can do this as the profile isn't expected to change very often
        if let profileData = sharedUserDefaults?.object(forKey: "nightscoutProfile") as? Data, let nightscoutProfile = try? JSONDecoder().decode(NightscoutProfile.self, from: profileData) {
            self.profile = nightscoutProfile
        }
        
        var initialDeviceStatus = NightscoutDeviceStatus()
        initialDeviceStatus.lastCheckedDate = .distantPast
        initialDeviceStatus.updatedDate = .distantPast
        deviceStatus = initialDeviceStatus
        
        // add observers for nightscout settings which may require testing and/or start upload
        UserDefaults.standard.addObserver(self, forKeyPath: UserDefaults.Key.nightscoutAPIKey.rawValue, options: .new, context: nil)
        UserDefaults.standard.addObserver(self, forKeyPath: UserDefaults.Key.nightscoutUrl.rawValue, options: .new, context: nil)
        UserDefaults.standard.addObserver(self, forKeyPath: UserDefaults.Key.nightscoutPort.rawValue, options: .new, context: nil)
        UserDefaults.standard.addObserver(self, forKeyPath: UserDefaults.Key.nightscoutEnabled.rawValue, options: .new, context: nil)
        UserDefaults.standard.addObserver(self, forKeyPath: UserDefaults.Key.nightscoutUseSchedule.rawValue, options: .new, context: nil)
        UserDefaults.standard.addObserver(self, forKeyPath: UserDefaults.Key.nightscoutSchedule.rawValue, options: .new, context: nil)
        UserDefaults.standard.addObserver(self, forKeyPath: UserDefaults.Key.nightscoutToken.rawValue, options: .new, context: nil)
        UserDefaults.standard.addObserver(self, forKeyPath: UserDefaults.Key.nightscoutSyncRequired.rawValue, options: .new, context: nil)
        UserDefaults.standard.addObserver(self, forKeyPath: UserDefaults.Key.followerUploadDataToNightscout.rawValue, options: .new, context: nil)
        UserDefaults.standard.addObserver(self, forKeyPath: UserDefaults.Key.nightscoutFollowType.rawValue, options: .new, context: nil)
        UserDefaults.standard.addObserver(self, forKeyPath: UserDefaults.Key.therapyDataSourceType.rawValue, options: .new, context: nil)
    }
    
    deinit {
        // remove KVO observers added in init to avoid crashes
        UserDefaults.standard.removeObserver(self, forKeyPath: UserDefaults.Key.nightscoutAPIKey.rawValue)
        UserDefaults.standard.removeObserver(self, forKeyPath: UserDefaults.Key.nightscoutUrl.rawValue)
        UserDefaults.standard.removeObserver(self, forKeyPath: UserDefaults.Key.nightscoutPort.rawValue)
        UserDefaults.standard.removeObserver(self, forKeyPath: UserDefaults.Key.nightscoutEnabled.rawValue)
        UserDefaults.standard.removeObserver(self, forKeyPath: UserDefaults.Key.nightscoutUseSchedule.rawValue)
        UserDefaults.standard.removeObserver(self, forKeyPath: UserDefaults.Key.nightscoutSchedule.rawValue)
        UserDefaults.standard.removeObserver(self, forKeyPath: UserDefaults.Key.nightscoutToken.rawValue)
        UserDefaults.standard.removeObserver(self, forKeyPath: UserDefaults.Key.nightscoutSyncRequired.rawValue)
        UserDefaults.standard.removeObserver(self, forKeyPath: UserDefaults.Key.followerUploadDataToNightscout.rawValue)
        UserDefaults.standard.removeObserver(self, forKeyPath: UserDefaults.Key.nightscoutFollowType.rawValue)
        UserDefaults.standard.removeObserver(self, forKeyPath: UserDefaults.Key.therapyDataSourceType.rawValue)
        NotificationCenter.default.removeObserver(self)
    }
    
    // MARK: - public functions

    public func shouldAllowNightscoutBgWrites() -> Bool {
        UserDefaults.standard.dataFlowPolicy.exportsGlucoseToNightscout
    }
    
    public func shouldAllowNightscoutBgPostProcessingWrites() -> Bool {
        UserDefaults.standard.dataFlowPolicy.exportsGlucoseToNightscout
    }

    public func replacePostProcessingNotesInNightscout(notesToDelete: [TreatmentEntry], noteToUpload: TreatmentEntry) {
        if !Thread.isMainThread {
            DispatchQueue.main.async { [weak self] in
                self?.replacePostProcessingNotesInNightscout(notesToDelete: notesToDelete, noteToUpload: noteToUpload)
            }
            return
        }

        guard UserDefaults.standard.nightscoutEnabled,
              UserDefaults.standard.nightscoutUrl != nil,
              UserDefaults.standard.nightscoutAPIKey != nil || UserDefaults.standard.nightscoutToken != nil,
              shouldAllowNightscoutBgWrites(),
              shouldAllowNightscoutBgPostProcessingWrites()
        else { return }

        var remainingNotesToDelete = notesToDelete

        func uploadNewNote() {
            uploadTreatmentsToNightscout(treatmentsToUpload: [noteToUpload]) { nightscoutResult in
                if !nightscoutResult.successFull() {
                    UserDefaults.standard.nightscoutSyncRequired = true
                }
            }
        }

        func deleteNextNote() {
            guard let noteToDelete = remainingNotesToDelete.first else {
                uploadNewNote()
                return
            }

            remainingNotesToDelete.removeFirst()

            guard noteToDelete.id != TreatmentEntry.EmptyId && noteToDelete.id.count > 0 else {
                noteToDelete.uploaded = true
                coreDataManager.saveChanges()
                deleteNextNote()
                return
            }

            deleteTreatmentAtNightscout(treatmentToDelete: noteToDelete) { nightscoutResult in
                DispatchQueue.main.async {
                    if !nightscoutResult.successFull() {
                        UserDefaults.standard.nightscoutSyncRequired = true
                    }

                    deleteNextNote()
                }
            }
        }

        deleteNextNote()
    }
    
    /// Public wrapper to allow external sync requests (e.g. after new BG reading)
    /// will always be forced to enact
    public func syncAllWithNightscout() {
        self.syncWithNightscout(overrideAppState: true)
    }
    
    /// uploads latest BgReadings, calibrations, active sensor and battery status to Nightscout, only if nightscout enabled, not master, url and key defined, if schedule enabled then check also schedule
    /// - parameters:
    ///     - lastConnectionStatusChangeTimeStamp : when was the last transmitter dis/reconnect
    public func uploadLatestBgReadings(lastConnectionStatusChangeTimeStamp: Date?) {
        // check that Nightscout is enabled
        // and nightscoutURL exists
        guard UserDefaults.standard.nightscoutEnabled, UserDefaults.standard.nightscoutUrl != nil else {
            trace("in uploadLatestBgReadings, returning because Nightscout is disabled or URL is missing", log: oslog, category: ConstantsLog.categoryNightscoutSyncManager, type: .info)
            return
        }
        
        // check and exit without uploading BG values if any of the following conditions are true:
        // - follower mode but the follower source is also Nightscout
        // - follower mode but upload follower data to Nightscout if false
        // - master mode but upload master to Nightscout is false
        if !shouldAllowNightscoutBgWrites() {
            trace("in uploadLatestBgReadings, returning because BG writes are not allowed. isMaster = %{public}@, masterUploadDataToNightscout = %{public}@, followerDataSourceType = %{public}@, followerUploadDataToNightscout = %{public}@", log: oslog, category: ConstantsLog.categoryNightscoutSyncManager, type: .info, UserDefaults.standard.isMaster.description, UserDefaults.standard.masterUploadDataToNightscout.description, UserDefaults.standard.followerDataSourceType.description, UserDefaults.standard.followerUploadDataToNightscout.description)
            return
        }
        
        // check that either the API_SECRET or Token exists, if both are nil then return
        if UserDefaults.standard.nightscoutAPIKey == nil && UserDefaults.standard.nightscoutToken == nil {
            trace("in uploadLatestBgReadings, returning because neither API secret nor token is configured", log: oslog, category: ConstantsLog.categoryNightscoutSyncManager, type: .info)
            return
        }
        
        // if schedule is on, check if upload is needed according to schedule
        if UserDefaults.standard.nightscoutUseSchedule {
            if let schedule = UserDefaults.standard.nightscoutSchedule {
                if !schedule.indicatesOn(forWhen: Date()) {
                    trace("in uploadLatestBgReadings, returning because the Nightscout upload schedule is currently off", log: oslog, category: ConstantsLog.categoryNightscoutSyncManager, type: .info)
                    return
                }
            }
        }

        trace("in uploadLatestBgReadings, proceeding with direct BG upload evaluation", log: oslog, category: ConstantsLog.categoryNightscoutSyncManager, type: .info)
        
        let minimumInterval = lastSyncHadChanges ? ConstantsNightscout.minimiumTimeBetweenTwoTreatmentSyncsInSeconds : idleNightscoutSyncInterval
        if (UserDefaults.standard.timeStampLatestNightscoutSyncRequest ?? Date.distantPast).timeIntervalSinceNow < -minimumInterval {
            trace("in uploadLatestBgReadings, setting nightscoutSyncRequired to true (minInterval=%{public}@ seconds, lastSyncHadChanges=%{public}@)", log: oslog, category: ConstantsLog.categoryNightscoutSyncManager, type: .info, String(format: "%.0f", minimumInterval), String(lastSyncHadChanges))
            
            UserDefaults.standard.timeStampLatestNightscoutSyncRequest = .now
            UserDefaults.standard.nightscoutSyncRequired = true
        }
        
        // A historical rewrite may overlap the newest reading, so keep its direct
        // upload behind that replacement. Automatic smoothing does not own the
        // newest reading and must not stall normal live upload in the background.
        if bgReadingsReplacementTaskIdentifier != nil && bgReadingsReplacementBlocksDirectLiveUpload {
            trace("in uploadLatestBgReadings, pending BG replacement task detected, queuing direct BG upload until replacement completes", log: oslog, category: ConstantsLog.categoryNightscoutSyncManager, type: .info)

            pendingDirectBgUploadAfterReplacement = true

            if let lastConnectionStatusChangeTimeStamp = lastConnectionStatusChangeTimeStamp {
                pendingDirectBgUploadLastConnectionStatusChangeTimeStamp = lastConnectionStatusChangeTimeStamp
            }

        } else {
            uploadBgReadingsToNightscout(lastConnectionStatusChangeTimeStamp: lastConnectionStatusChangeTimeStamp)
        }
        
        // upload calibrations
        uploadCalibrationsToNightscout()
        
        // upload the active sensor if needed
        if UserDefaults.standard.uploadSensorStartTimeToNS {
            if UserDefaults.standard.isMaster,
               let activeSensor = sensorsAccessor.fetchActiveSensor(),
               !activeSensor.uploadedToNS {
                trace("in uploadLatestBgReadings, activeSensor not yet uploaded to NS", log: oslog, category: ConstantsLog.categoryNightscoutSyncManager, type: .info)

                uploadActiveSensorToNightscout(sensor: activeSensor)
            } else if !UserDefaults.standard.isMaster,
                      UserDefaults.standard.followerDataSourceType == .libreLinkUp || UserDefaults.standard.followerDataSourceType == .libreLinkUpRussia,
                      let sensorStartDate = UserDefaults.standard.activeSensorStartDate,
                      UserDefaults.standard.libreLinkUpSensorStartDateUploadedToNS != sensorStartDate,
                      libreLinkUpSensorStartUploadInFlight != sensorStartDate {
                uploadLibreLinkUpSensorStartToNightscout(startDate: sensorStartDate)
            }
        }
        
        // upload transmitter battery info if needed, also upload uploader battery level
        UIDevice.current.isBatteryMonitoringEnabled = true
        if UserDefaults.standard.transmitterBatteryInfo != latestTransmitterBatteryInfo || latestUploaderBatteryLevel != UIDevice.current.batteryLevel {
            if let transmitterBatteryInfo = UserDefaults.standard.transmitterBatteryInfo {
                uploadTransmitterBatteryInfoToNightscout(transmitterBatteryInfo: transmitterBatteryInfo)
            }
        }
    }
    
    /// tries to delete any entries from Nightscout that fall in the default reading window around the timestamp that is passed
    /// - parameters:
    ///     - timeStampOfBgReadingToDelete : the timestamp of the BG reading that we want to try and remove
    public func deleteBgReadingFromNightscout(timeStampOfBgReadingToDelete: Date) {
        // Historical replacement uses the same master BG write gate as direct upload.
        guard UserDefaults.standard.nightscoutEnabled,
              UserDefaults.standard.nightscoutUrl != nil,
              shouldAllowNightscoutBgWrites(),
              shouldAllowNightscoutBgPostProcessingWrites()
        else { return }

        if pendingHistoricalBgReplacements.removeValue(forKey: timeStampOfBgReadingToDelete) != nil {
            saveHistoricalBgQueue()
        }
        Task {
            let defaultHalfWindowInSeconds = ConstantsNightscout.minimiumTimeBetweenTwoReadingsInMinutes * 60.0 / 2.0
            await deleteBgReadingEntriesAtNightscout(fromTimeStamp: timeStampOfBgReadingToDelete.addingTimeInterval(-defaultHalfWindowInSeconds), toTimeStamp: timeStampOfBgReadingToDelete.addingTimeInterval(defaultHalfWindowInSeconds))
        }
    }
    
    public func replaceBgReadingsInNightscout(bgReadings: [BgReading], bgReadingsToDelete: [BgReading] = [], blocksDirectLiveUpload: Bool = false) {
        // Use the same BG write gate as the direct upload path.
        // If master BG upload is disabled, no adjusted, smoothed or rewritten
        // BG values should be sent to Nightscout either.
        guard UserDefaults.standard.nightscoutEnabled,
              UserDefaults.standard.nightscoutUrl != nil,
              shouldAllowNightscoutBgWrites(),
              shouldAllowNightscoutBgPostProcessingWrites()
        else { return }
        
        // Build plain payload snapshots before the queued async work starts.
        // The historical replacement path may need to wait for an earlier replacement task
        // and then split a large upload
        // into several Nightscout requests. Keeping managed objects alive across
        // that whole delayed path caused crashes when the dictionary payload was
        // rebuilt later on.
        let dateFormatter = Date.ISODateFormatter()
        // After a change of the address, the new one doesn't have the automatic readings yet.
        let isDestinationChecked = bgReadingsAccessor.checkedReadings(for: .nightscout, destination: bgUploadDestination, since: earliestAutomaticReading,
                                                                      lastUpload: UserDefaults.standard.timeStampLatestNightscoutUploadedBgReading) != nil
        // The Watch owns delivery of its adjusted value. Local smoothing may still update the iPhone's history.
        func iPhoneCanRewrite(_ reading: BgReading) -> Bool {
            // Nightscout gets the first value of an automatic reading from its own upload.
            if reading.isAutomaticWatchReading { return isDestinationChecked && reading.watchNightscoutOwned }
            return !(reading.watchNightscoutOwned && reading.watchAdjustedValue != nil)
        }
        // A correction would become a second entry next to the one of the Watch.
        let sentByWatch = BgReadingsAccessor.sentByWatch(to: .nightscout)
        let bgReadingsToReplace = bgReadings
            .filter { !NightscoutImportService.isImportedBgReadingID($0.id) && !sentByWatch.contains($0.timeStamp) }
            .filter(iPhoneCanRewrite)
            .sorted { $0.timeStamp < $1.timeStamp }
            .map {
                var dictionaryRepresentation = $0.dictionaryRepresentationForNightscoutUpload(reuseDateFormatter: dateFormatter)
                // Preserve Nightscout's sysTime + type upsert behavior.
                dictionaryRepresentation.removeValue(forKey: "_id")
                return BgReadingReplacementPayload(timeStamp: $0.timeStamp, dictionaryRepresentationForNightscoutUpload: dictionaryRepresentation)
            }
        let bgReadingTimeStampsToDelete = Set(bgReadingsToDelete
            .filter(iPhoneCanRewrite)
            .map(\.timeStamp)).sorted()
        let hidden = bgReadingsToDelete.filter { $0.isAutomaticWatchReading && iPhoneCanRewrite($0) }
        if !hidden.isEmpty {
            hidden.forEach { $0.watchNightscoutOwned = false }
            coreDataManager.saveChanges()
        }
        enqueueBgReadingReplacements(bgReadingsToReplace, deletions: bgReadingTimeStampsToDelete, blocksDirectLiveUpload: blocksDirectLiveUpload)
    }

    /// Recovered sensor readings can arrive after the normal upload cursor has passed them.
    func uploadRecoveredDexcomReadings(_ readings: [BgReading]) {
        guard UserDefaults.standard.nightscoutEnabled, UserDefaults.standard.nightscoutUrl != nil,
              UserDefaults.standard.nightscoutAPIKey != nil || UserDefaults.standard.nightscoutToken != nil,
              shouldAllowNightscoutBgWrites() else { return }
        let formatter = Date.ISODateFormatter()
        let payloads = readings.filter {
            $0.calculatedValue > 0 && !$0.isSuppressedByFiveMinuteCadence && !$0.watchNightscoutOwned
        }.map { reading in
            let trend = bgReadingsAccessor.historicalUploadTrend(for: reading)
            var payload = reading.dictionaryRepresentationForNightscoutUpload(
                reuseDateFormatter: formatter, direction: BgReading.slopeName(slope: trend.slope, hidden: trend.hidden)
            )
            // Use the same timestamp and type upsert as historical replacements.
            payload.removeValue(forKey: "_id")
            return BgReadingReplacementPayload(timeStamp: reading.timeStamp, dictionaryRepresentationForNightscoutUpload: payload,
                                               obeysUploadSchedule: true)
        }
        guard !payloads.isEmpty else { return }
        trace("Nightscout queued %{public}d recovered G7 readings", log: oslog, category: ConstantsLog.categoryNightscoutSyncManager,
              type: .info, payloads.count)
        let destination = bgUploadDestination
        if pendingHistoricalBgDestination != destination {
            pendingHistoricalBgReplacements.removeAll()
            pendingHistoricalBgDestination = destination
        }
        for payload in payloads { pendingHistoricalBgReplacements[payload.timeStamp] = payload }
        saveHistoricalBgQueue()
        if historicalBgUploadScheduleAllowsWrites { enqueueBgReadingReplacements([]) }
    }

    private var historicalBgUploadScheduleAllowsWrites: Bool {
        let defaults = UserDefaults.standard
        return !defaults.nightscoutUseSchedule || defaults.nightscoutSchedule?.indicatesOn(forWhen: Date()) != false
    }

    private func enqueueBgReadingReplacements(_ readings: [BgReadingReplacementPayload], deletions: [Date] = [], blocksDirectLiveUpload: Bool = false) {
        let destination = bgUploadDestination
        guard !readings.isEmpty || !deletions.isEmpty ||
                (pendingHistoricalBgDestination == destination && !pendingHistoricalBgReplacements.isEmpty) else { return }


        let previousReplacementTask = bgReadingsReplacementTask
        let replacementTaskIdentifier = UUID().uuidString

        bgReadingsReplacementTaskIdentifier = replacementTaskIdentifier
        bgReadingsReplacementBlocksDirectLiveUpload = bgReadingsReplacementBlocksDirectLiveUpload || blocksDirectLiveUpload

        bgReadingsReplacementTask = Task { @MainActor [weak self] in
            _ = await previousReplacementTask?.result

            guard let self = self else { return }
            // The user can turn off Nightscout BG upload while a replacement task is queued.
            // Re-check the write permission after waiting so the delayed task
            // does not continue uploading BG values anyway.
            guard self.bgUploadDestination == destination, self.shouldAllowNightscoutBgWrites() else {
                if self.bgReadingsReplacementTaskIdentifier == replacementTaskIdentifier {
                    self.bgReadingsReplacementTask = nil
                    self.bgReadingsReplacementTaskIdentifier = nil
                    self.bgReadingsReplacementBlocksDirectLiveUpload = false
                    self.pendingDirectBgUploadAfterReplacement = false
                    self.pendingDirectBgUploadLastConnectionStatusChangeTimeStamp = nil
                }
                return
            }

            if self.pendingHistoricalBgDestination != destination {
                self.pendingHistoricalBgReplacements.removeAll()
                self.pendingHistoricalBgDestination = destination
            }
            for var reading in readings {
                if self.pendingHistoricalBgReplacements[reading.timeStamp]?.obeysUploadSchedule == true {
                    reading.obeysUploadSchedule = true
                }
                self.pendingHistoricalBgReplacements[reading.timeStamp] = reading
            }
            for date in deletions {
                self.pendingHistoricalBgReplacements.removeValue(forKey: date)
            }

            self.saveHistoricalBgQueue()

            // Wait for Nightscout to acknowledge a newer direct upload before changing its current reading.
            await self.deleteBgReadingEntriesAtNightscout(timeStamps: deletions, destination: destination)
            let scheduleAllowsWrites = self.historicalBgUploadScheduleAllowsWrites
            let eligible = self.replacementsOfUploadedReadings()
                .filter { !$0.obeysUploadSchedule || scheduleAllowsWrites }
                .sorted { $0.timeStamp < $1.timeStamp }
            if await self.uploadBgReadingsReplacementChunksToNightscout(bgReadings: eligible, destination: destination),
               self.pendingHistoricalBgDestination == destination, self.bgUploadDestination == destination {
                for reading in eligible where self.pendingHistoricalBgReplacements[reading.timeStamp]?.revision == reading.revision {
                    self.pendingHistoricalBgReplacements.removeValue(forKey: reading.timeStamp)
                }
                self.saveHistoricalBgQueue()
            }

            guard self.bgReadingsReplacementTaskIdentifier == replacementTaskIdentifier else { return }

            self.bgReadingsReplacementTask = nil
            self.bgReadingsReplacementTaskIdentifier = nil
            self.bgReadingsReplacementBlocksDirectLiveUpload = false

            if self.pendingDirectBgUploadAfterReplacement {
                let pendingDirectBgUploadLastConnectionStatusChangeTimeStamp = self.pendingDirectBgUploadLastConnectionStatusChangeTimeStamp

                self.pendingDirectBgUploadAfterReplacement = false
                self.pendingDirectBgUploadLastConnectionStatusChangeTimeStamp = nil

                trace("in replaceBgReadingsInNightscout, replacement finished, continuing with queued direct BG upload", log: self.oslog, category: ConstantsLog.categoryNightscoutSyncManager, type: .info)

                self.uploadBgReadingsToNightscout(lastConnectionStatusChangeTimeStamp: pendingDirectBgUploadLastConnectionStatusChangeTimeStamp)
            }
        }
    }
    
    private func replacementsOfUploadedReadings() -> [BgReadingReplacementPayload] {
        // The Watch can have reported its copy after the correction was queued.
        for date in BgReadingsAccessor.sentByWatch(to: .nightscout) { pendingHistoricalBgReplacements.removeValue(forKey: date) }
        guard !pendingHistoricalBgReplacements.isEmpty else { return [] }
        let latestUploaded = UserDefaults.standard.timeStampLatestNightscoutUploadedBgReading ?? .distantPast
        // Nightscout has these already, although the iPhone's own uploads are older.
        let sentLater = Set(bgReadingsAccessor.automaticReadingsInNightscout(since: max(latestUploaded, earliestAutomaticReading)).map(\.timeStamp))
        return pendingHistoricalBgReplacements.values.filter { $0.timeStamp < latestUploaded || sentLater.contains($0.timeStamp) }
    }

    // MARK: - overriden functions
    
    /// when one of the observed settings get changed, possible actions to take
    override public func observeValue(forKeyPath keyPath: String?, of object: Any?, change: [NSKeyValueChangeKey: Any]?, context: UnsafeMutableRawPointer?) {
        if let keyPath = keyPath {
            if let keyPathEnum = UserDefaults.Key(rawValue: keyPath) {
                switch keyPathEnum {
                case UserDefaults.Key.nightscoutUrl, UserDefaults.Key.nightscoutAPIKey, UserDefaults.Key.nightscoutToken, UserDefaults.Key.nightscoutPort:
                    // Reset deviceStatus and profile to empty when Nightscout connection settings change
                    DispatchQueue.main.async {
                        self.deviceStatus = NightscoutDeviceStatus()
                        self.profile = NightscoutProfile()
                        if keyPathEnum == .nightscoutUrl || keyPathEnum == .nightscoutPort {
                            self.pendingHistoricalBgReplacements.removeAll()
                            self.pendingHistoricalBgDestination = nil
                            self.saveHistoricalBgQueue()
                            UserDefaults.standard.timeStampLatestNightscoutUploadedBgReading = nil
                        }
                    }
                    // apikey or nightscout api key change is triggered by user, should not be done within 200 ms
                    if keyValueObserverTimeKeeper.verifyKey(forKey: keyPathEnum.rawValue, withMinimumDelayMilliSeconds: 200) {
                        // if master is set (or if we're in follower mode other than Nightscout and we want to upload to Nightscout), siteURL exists and either API_SECRET or a token is entered, then test credentials
                        if UserDefaults.standard.nightscoutUrl != nil && (UserDefaults.standard.isMaster || (!UserDefaults.standard.isMaster && UserDefaults.standard.followerDataSourceType != .nightscout && UserDefaults.standard.followerUploadDataToNightscout)) && (UserDefaults.standard.nightscoutAPIKey != nil || UserDefaults.standard.nightscoutToken != nil) {
                            testNightscoutCredentials { success, error in
                                DispatchQueue.main.async {
                                    self.callMessageHandler(withCredentialVerificationResult: success, error: error)
                                    if success {
                                        // set lastConnectionStatusChangeTimeStamp to as late as possible, to make sure that the most recent reading is uploaded if user is testing the credentials
                                        self.uploadLatestBgReadings(lastConnectionStatusChangeTimeStamp: Date())
                                    } else {
                                        trace("in observeValue, Nightscout credential check failed", log: self.oslog, category: ConstantsLog.categoryNightscoutSyncManager, type: .info)
                                    }
                                }
                            }
                        }
                    }
                    
                case UserDefaults.Key.nightscoutEnabled, UserDefaults.Key.nightscoutUseSchedule, UserDefaults.Key.nightscoutSchedule, UserDefaults.Key.followerUploadDataToNightscout:
                    
                    // if changing to enabled, then do a credentials test and if ok start upload, in case of failure don't give warning, that's the only difference with previous cases
                    if keyValueObserverTimeKeeper.verifyKey(forKey: keyPathEnum.rawValue, withMinimumDelayMilliSeconds: 200) {
                        // if master is set (or if we're in follower mode other than Nightscout and we want to upload to Nightscout), siteURL exists and either API_SECRET or a token is entered, then test credentials
                        if UserDefaults.standard.nightscoutUrl != nil && (UserDefaults.standard.isMaster || (!UserDefaults.standard.isMaster && UserDefaults.standard.followerDataSourceType != .nightscout && UserDefaults.standard.followerUploadDataToNightscout)) && (UserDefaults.standard.nightscoutAPIKey != nil || UserDefaults.standard.nightscoutToken != nil) {
                            testNightscoutCredentials { success, _ in
                                DispatchQueue.main.async {
                                    if success {
                                        // set lastConnectionStatusChangeTimeStamp to as late as possible, to make sure that the most recent reading is uploaded if user is testing the credentials
                                        self.uploadLatestBgReadings(lastConnectionStatusChangeTimeStamp: Date())
                                        
                                    } else {
                                        trace("in observeValue, Nightscout credential check failed", log: self.oslog, category: ConstantsLog.categoryNightscoutSyncManager, type: .info)
                                    }
                                }
                            }
                        }
                    }
                    
                case UserDefaults.Key.nightscoutSyncRequired:
                    
                    if keyValueObserverTimeKeeper.verifyKey(forKey: keyPathEnum.rawValue, withMinimumDelayMilliSeconds: 200) {
                        // if nightscoutSyncRequired didn't change to true then no further processing
                        guard UserDefaults.standard.nightscoutSyncRequired else { return }
                        
                        UserDefaults.standard.nightscoutSyncRequired = false
                        // Debounce and coalesce relaunch requests
                        DispatchQueue.main.async { [weak self] in
                            self?.scheduleNightscoutSyncRelaunch()
                        }
                    }
                    
                case UserDefaults.Key.nightscoutFollowType, UserDefaults.Key.therapyDataSourceType:
                    // nillify the deviceStatus to force a new sync/parse using the new model selected
                    DispatchQueue.main.async {
                        self.deviceStatus = NightscoutDeviceStatus()
                        self.profile = NightscoutProfile()
                    }
                    
                    DispatchQueue.main.async { [weak self] in
                        self?.syncWithNightscout()
                    }
                    
                default:
                    break
                }
            }
        }
    }
    
    // MARK: - private functions
    
    /// synchronize all treatments and other information with Nightscout
    private func syncWithNightscout(overrideAppState: Bool = false) {
        // Keep UIKit state checks and sync bookkeeping on the main thread.
        if !Thread.isMainThread {
            DispatchQueue.main.async { [weak self] in
                self?.syncWithNightscout(overrideAppState: overrideAppState)
            }
            return
        }

        if UIApplication.shared.applicationState == .background && !overrideAppState {
            trace("in syncWithNightscout, aborted because app is backgrounded and not overriden", log: oslog, category: ConstantsLog.categoryNightscoutSyncManager, type: .debug)
            performBackgroundFollowerRefreshIfNeeded()
            pendingForegroundSync = true
            nightscoutSyncRequired = true
            return
        }
        
        pendingForegroundSync = false
        // Global throttle: do not allow sync more often than the minimum interval
        if let last = lastActualSyncTime, Date().timeIntervalSince(last) < ConstantsNightscout.minimiumTimeBetweenTwoTreatmentSyncsInSeconds {
            return
        }

        // Only update lastActualSyncTime after a real sync is about to start
        lastActualSyncTime = Date()

        // check that Nightscout is enabled
        // and nightscoutURL exists
        guard UserDefaults.standard.nightscoutEnabled, UserDefaults.standard.nightscoutUrl != nil else { return }
        
        updateProfile()
        
        updateDeviceStatus()
        
        // if sync already running, then set nightscoutSyncRequired to true
        // sync is running already, once stopped it will rerun
        if let nightscoutSyncStartTimeStamp = nightscoutSyncStartTimeStamp {
            if Date().timeIntervalSince(nightscoutSyncStartTimeStamp) < maxDurationNightscoutSync {
                // Coalesce multiple relaunch requests within same active sync window
                trace("in syncWithNightscout, previous sync still running. Marking required = true for coalesced relaunch", log: oslog, category: ConstantsLog.categoryNightscoutSyncManager, type: .debug)
                nightscoutSyncRequired = true
                
                return
            }
        }
        
        // set nightscoutSyncStartTimeStamp to now, because nightscout sync will start
        nightscoutSyncStartTimeStamp = Date()
        
        /// to keep track if one of the downloads resulted in creation or update of treatments
        var treatmentsLocallyCreatedOrUpdated = false
        
        // get the latest treatments from the last maxTreatmentsDaysToUpload days
        // this includes treatments in with treatmentDeleted = true
        let treatmentsToSync = treatmentEntryAccessor.getLatestTreatments(limit: ConstantsNightscout.maxTreatmentsToUpload, nightscoutOnly: true)
        
        // **************************************************************************************************
        // start with uploading treatments that are in status not uploaded and have no id yet (ie never uploaded to NS before) - and off course not deleted
        // **************************************************************************************************
        trace("in syncWithNightscout, calling uploadTreatmentsToNightscout", log: oslog, category: ConstantsLog.categoryNightscoutSyncManager, type: .debug)
        
        uploadTreatmentsToNightscout(treatmentsToUpload: treatmentsToSync.filter { treatment in treatment.id == TreatmentEntry.EmptyId && !treatment.uploaded && !treatment.treatmentdeleted }) { nightscoutResult in
            
            trace("in syncWithNightscout, uploadTreatmentsToNightscout result = %{public}@", log: self.oslog, category: ConstantsLog.categoryNightscoutSyncManager, type: .debug, nightscoutResult.description())
            
            // possibly not running on main thread here
            DispatchQueue.main.async {
                // *********************************************************************
                // update treatments to nightscout
                // now filter on treatments that are in status not uploaded and have an id. These are treatments are already uploaded but need update @ Nightscout
                // *********************************************************************
                
                // create new array of treatmentEntries to update - they will be processed one by one, a processed element is removed from treatmentsToUpdate
                var treatmentsToUpdate = treatmentsToSync.filter { treatment in treatment.id != TreatmentEntry.EmptyId && !treatment.uploaded && !treatment.treatmentdeleted }
                
                if treatmentsToUpdate.count > 0 {
                    trace("in syncWithNightscout, uploadTreatmentsToNightscout, there are %{public}@ treatments to be updated", log: self.oslog, category: ConstantsLog.categoryNightscoutSyncManager, type: .info, treatmentsToUpdate.count.description)
                }
                
                // function to update the treatments one by one, it will call itself after having updated an entry, to process the next entry or to proceed with the next step in the sync process
                func updateTreatment() {
                    if let treatmentToUpdate = treatmentsToUpdate.first {
                        // remove the treatment from the array, so it doesn't get processed again next run
                        treatmentsToUpdate.removeFirst()
                        
                        trace("in updateTreatment, calling updateTreatmentToNightscout", log: self.oslog, category: ConstantsLog.categoryNightscoutSyncManager, type: .info)
                        
                        self.updateTreatmentToNightscout(treatmentToUpdate: treatmentToUpdate, completionHandler: { nightscoutResult in
                            
                            trace("in updateTreatment, updateTreatmentToNightscout result = %{public}@", log: self.oslog, category: ConstantsLog.categoryNightscoutSyncManager, type: .debug, nightscoutResult.description())
                            
                            // by calling updateTreatment(), the next treatment to update will be processed, or go to the next step in the sync process
                            // better to start in main thread
                            DispatchQueue.main.async {
                                updateTreatment()
                            }
                        })
                        
                    } else {
                        // *********************************************************************
                        // download treatments from nightscout
                        // *********************************************************************
                        trace("in updateTreatment, calling getLatestTreatmentsNSResponses", log: self.oslog, category: ConstantsLog.categoryNightscoutSyncManager, type: .debug)
                        
                        self.getLatestTreatmentsNSResponses(treatmentsToSync: treatmentsToSync) { nightscoutResult in
                            
                            trace("in updateTreatment, getLatestTreatmentsNSResponses result = %{public}@", log: self.oslog, category: ConstantsLog.categoryNightscoutSyncManager, type: .debug, nightscoutResult.description())
                            
                            // if there's treatments created or updated, then set treatmentsLocallyCreatedOrUpdated to true
                            treatmentsLocallyCreatedOrUpdated = nightscoutResult.amountOfNewOrUpdatedTreatments() > 0
                            
                            DispatchQueue.main.async {
                                // *********************************************************************
                                // delete treatments
                                // *********************************************************************
                                // create new array of treatmentEntries to delete - they will be processed one by one, a processed element is removed from treatmentsToDelete
                                var treatmentsToDelete = treatmentsToSync.filter { treatment in treatment.treatmentdeleted && !treatment.uploaded }
                                
                                if treatmentsToDelete.count > 0 {
                                    trace("in updateTreatment, there are %{public}@ treatments to be deleted", log: self.oslog, category: ConstantsLog.categoryNightscoutSyncManager, type: .info, treatmentsToDelete.count.description)
                                }
                                
                                // function to delete the treatments one by one, it will call itself after having deleted an entry, to process the next entry or to proceed with the next step in the sync process
                                func deleteTreatment() {
                                    if let treatmentToDelete = treatmentsToDelete.first {
                                        // remove the treatment from the array, so it doesn't get processed again next run
                                        treatmentsToDelete.removeFirst()
                                        
                                        trace("in deleteTreatment, calling deleteTreatmentAtNightscout", log: self.oslog, category: ConstantsLog.categoryNightscoutSyncManager, type: .info)
                                        
                                        self.deleteTreatmentAtNightscout(treatmentToDelete: treatmentToDelete, completionHandler: { nightscoutResult in
                                            
                                            trace("in deleteTreatment, deleteTreatmentAtNightscout result = %{public}@", log: self.oslog, category: ConstantsLog.categoryNightscoutSyncManager, type: .debug, nightscoutResult.description())
                                            
                                            // by calling deleteTreatment(), the next treatment to delete will be processed, or go to the next step in the sync process
                                            // better to start in main thread
                                            DispatchQueue.main.async {
                                                // if delete was successful, then also uploaded attribute is changed in the treatment object, savechangesis required
                                                if nightscoutResult.successFull() {
                                                    self.coreDataManager.saveChanges()
                                                }
                                                
                                                deleteTreatment()
                                            }
                                        })
                                        
                                    } else {
                                        if treatmentsLocallyCreatedOrUpdated {
                                            UserDefaults.standard.nightscoutTreatmentsUpdateCounter = UserDefaults.standard.nightscoutTreatmentsUpdateCounter + 1
                                        }
                                        
                                        // this sync session has finished, set nightscoutSyncStartTimeStamp to nil
                                        self.nightscoutSyncStartTimeStamp = nil
                                        self.lastSyncHadChanges = treatmentsLocallyCreatedOrUpdated || self.didUpdateProfileDuringLastSync || self.didUpdateDeviceStatusDuringLastSync
                                        self.didUpdateProfileDuringLastSync = false
                                        self.didUpdateDeviceStatusDuringLastSync = false
                                        
                                        // ********************************************************************************************
                                        // next step in the sync process
                                        // sync again if necessary (user may have created or updated treatments while previous sync was running)
                                        // ********************************************************************************************
                                        if self.nightscoutSyncRequired {
                                            // set to false to avoid it starts again after having restarted it (unless off course it's set to true in another place by the time the sync has finished
                                            self.nightscoutSyncRequired = false
                                            // Schedule relaunch on main after short delay to avoid immediate recursion and allow UI/main-thread breathing room
                                            trace("in deleteTreatment, relaunching nightscoutsync (coalesced)", log: self.oslog, category: ConstantsLog.categoryNightscoutSyncManager, type: .debug)
                                            DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { [weak manager = self] in
                                                manager?.syncWithNightscout()
                                            }
                                        }
                                    }
                                }
                                
                                // call the function delete Treatment a first time
                                // it will call itself per Treatment to be deleted at Nightscout, or, if there aren't any to delete, it will continue with the next step
                                deleteTreatment()
                            }
                        }
                    }
                }
                
                // call the function update Treatment a first time
                // it will call itself per Treatment to be updated at Nightscout, or, if there aren't any to update, it will continue with the next step
                updateTreatment()
                
                // force the flag back to false to prevent the sync from stalling
                UserDefaults.standard.nightscoutSyncRequired = false
            }
        }
    }
    
    @MainActor private func deleteBgReadingEntriesAtNightscout(fromTimeStamp: Date, toTimeStamp: Date) async {
        let typedQueries = [
            URLQueryItem(name: "find[type]", value: "sgv"),
            URLQueryItem(name: "find[date][$gte]", value: String(fromTimeStamp.toMillisecondsAsInt64())),
            URLQueryItem(name: "find[date][$lte]", value: String(toTimeStamp.toMillisecondsAsInt64()))
        ]

        do {
            let typedResponse = try await nightscoutRequest(path: nightscoutEntriesJsonPath, queryItems: typedQueries, httpMethod: "DELETE", responseType: NightscoutDeleteEntriesResponse.self)

            if let deletedEntriesCount = typedResponse?.deletedEntriesCount, deletedEntriesCount > 0 {
                trace("in deleteBgReadingEntriesAtNightscout, deleted %{public}@ matching SGV entries in range %{public}@ to %{public}@", log: self.oslog, category: ConstantsLog.categoryNightscoutSyncManager, type: .info, deletedEntriesCount.description, fromTimeStamp.description, toTimeStamp.description)
            } else {
                trace("in deleteBgReadingEntriesAtNightscout, no matching SGV entries found in range %{public}@ to %{public}@", log: self.oslog, category: ConstantsLog.categoryNightscoutSyncManager, type: .info, fromTimeStamp.description, toTimeStamp.description)
            }
        } catch {
            trace("in deleteBgReadingEntriesAtNightscout, failed to delete entries in range %{public}@ to %{public}@: %{public}@", log: self.oslog, category: ConstantsLog.categoryNightscoutSyncManager, type: .error, fromTimeStamp.description, toTimeStamp.description, error.localizedDescription)
        }
    }

    /// Deletes only the exact SGV timestamps hidden by a user-requested five-minute cadence rebuild.
    /// Chunking keeps historical Apply requests below common proxy URL limits.
    @MainActor private func deleteBgReadingEntriesAtNightscout(timeStamps: [Date], destination: String) async {
        let maximumTimeStampsPerRequest = 50
        for chunkStartIndex in stride(from: 0, to: timeStamps.count, by: maximumTimeStampsPerRequest) {
            // Another address can have readings of its own at these times.
            guard bgUploadDestination == destination else { return }
            let chunkEndIndex = min(chunkStartIndex + maximumTimeStampsPerRequest, timeStamps.count)
            var queries = [URLQueryItem(name: "find[type]", value: "sgv")]
            queries.append(contentsOf: timeStamps[chunkStartIndex..<chunkEndIndex].map {
                URLQueryItem(name: "find[date][$in][]", value: String($0.toMillisecondsAsInt64()))
            })

            do {
                let response = try await nightscoutRequest(path: nightscoutEntriesJsonPath, queryItems: queries, httpMethod: "DELETE", responseType: NightscoutDeleteEntriesResponse.self)
                let deletedEntriesCount = response?.deletedEntriesCount ?? 0
                trace("in deleteBgReadingEntriesAtNightscout, deleted %{public}@ suppressed SGV entries", log: self.oslog, category: ConstantsLog.categoryNightscoutSyncManager, type: .info, deletedEntriesCount.description)
            } catch {
                trace("in deleteBgReadingEntriesAtNightscout, failed to delete suppressed SGV entries: %{public}@", log: self.oslog, category: ConstantsLog.categoryNightscoutSyncManager, type: .error, error.localizedDescription)
            }
        }
    }
    
    /// Schedules a Nightscout sync relaunch respecting debounce interval.
    private func scheduleNightscoutSyncRelaunch() {
        if Thread.isMainThread == false {
            DispatchQueue.main.async { [weak self] in
                self?.scheduleNightscoutSyncRelaunch()
            }
            return
        }
        if UIApplication.shared.applicationState == .background {
            trace("in scheduleNightscoutSyncRelaunch, app backgrounded, deferring until active", log: oslog, category: ConstantsLog.categoryNightscoutSyncManager, type: .debug)
            performBackgroundFollowerRefreshIfNeeded()
            pendingForegroundSync = true
            nightscoutSyncRequired = true
            return
        }
        // If a relaunch is already scheduled or we've relaunched very recently, skip.
        if relaunchScheduled || Date().timeIntervalSince(lastRelaunchAt) < relaunchDebounceInterval {
            trace("in scheduleNightscoutSyncRelaunch, skipping (scheduled = %{public}@, sinceLast = %{public}@s)", log: oslog, category: ConstantsLog.categoryNightscoutSyncManager, type: .debug, relaunchScheduled.description, String(format: "%.2f", Date().timeIntervalSince(lastRelaunchAt)))
            return
        }
        relaunchScheduled = true
        let workItem = DispatchWorkItem { [weak self] in
            guard let self = self else { return }
            self.relaunchScheduled = false
            self.lastRelaunchAt = Date()
            trace("in scheduleNightscoutSyncRelaunch, performing relaunch", log: self.oslog, category: ConstantsLog.categoryNightscoutSyncManager, type: .debug)
            self.syncWithNightscout()
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.3, execute: workItem)
    }

    @objc private func handleAppDidBecomeActive() {
        DispatchQueue.main.async { [weak self] in
            guard let self = self else { return }
            if self.pendingForegroundSync {
                self.pendingForegroundSync = false
                self.scheduleNightscoutSyncRelaunch()
            }
        }
    }

    /// Allows follower-mode downloads while backgrounded so Loop data stays fresh when BLE wakes the app.
    private func performBackgroundFollowerRefreshIfNeeded() {
        guard UserDefaults.standard.dataFlowPolicy.importsStatusFromNightscout else { return }
        let now = Date()
        if now.timeIntervalSince(lastBackgroundFollowerRefreshAt) < backgroundFollowerRefreshCooldown {
            return
        }
        lastBackgroundFollowerRefreshAt = now
        trace("in performBackgroundFollowerRefreshIfNeeded, refreshing Nightscout follow data while backgrounded", log: oslog, category: ConstantsLog.categoryNightscoutSyncManager, type: .debug)
        updateProfile()
        updateDeviceStatus()
    }
    
    /// check if a new profile update is required, see if the downloaded response is newer than the stored one and then import it if necessary
    private func updateProfile() {
        // Only the authoritative therapy service may publish profile and pump state.
        guard UserDefaults.standard.dataFlowPolicy.importsStatusFromNightscout else { return }
        
        guard UserDefaults.standard.nightscoutUrl != nil else {
            trace("in updateProfile, nightscoutURL is nil", log: oslog, category: ConstantsLog.categoryNightscoutSyncManager, type: .info)
            return
        }
        
        // just check in case there is something wrong with the dates (i.e. a phone setting change)
        // if we detect this then reset the dates back to force a profile download and overwrite
        if profile.startDate > Date() || profile.updatedDate > Date() {
            profile.startDate = .distantPast
            profile.updatedDate = .distantPast
        }
        
        // only allow the update check to happen if it's been at least 30 seconds since the last one.
        // no need to update it too much as it doesn't generally change that often.
        if Date().timeIntervalSince(profile.updatedDate) < 30 {
            return
        }
        
        Task {
            do {
                let profileResponses: [NightscoutProfileResponse]? = try await nightscoutRequest(path: nightscoutProfilePath, responseType: [NightscoutProfileResponse].self)
                guard UserDefaults.standard.dataFlowPolicy.importsStatusFromNightscout else { return }
                if let profileResponse = profileResponses?.first {
                    let newProfile = NightscoutProfile(from: profileResponse)
                    let shouldPersistProfile = await MainActor.run { () -> Bool in
                        guard newProfile.startDate > self.profile.startDate else { return false }

                        if self.profile.startDate == .distantPast {
                            trace("in updateProfile, no profile is stored yet. Importing Nightscout profile with date = %{public}@", log: self.oslog, category: ConstantsLog.categoryNightscoutSyncManager, type: .info, self.profile.startDate.formatted(date: .abbreviated, time: .shortened))
                        } else {
                            trace("in updateProfile, found a newer Nightscout profile online with date = %{public}@, old profile date = %{public}@", log: self.oslog, category: ConstantsLog.categoryNightscoutSyncManager, type: .info, newProfile.startDate.formatted(date: .abbreviated, time: .shortened), self.profile.startDate.formatted(date: .abbreviated, time: .shortened))
                        }

                        return true
                    }

                    if shouldPersistProfile {
                        guard await self.nightscoutProfileAccessor.upsert(newProfile) else { return }
                        await MainActor.run {
                            // Another overlapping response may have published an even newer profile
                            // while Core Data was saving. Never move the live value backwards.
                            guard newProfile.startDate > self.profile.startDate else { return }
                            self.profile = newProfile
                            self.didUpdateProfileDuringLastSync = true

                            // Store in UserDefaults only after the durable history save succeeds.
                            if let profileData = try? JSONEncoder().encode(newProfile) {
                                UserDefaults.standard.nightscoutProfile = profileData
                            }
                        }
                    }
                }
            } catch {
                trace("in updateProfile, error = %{public}@", log: self.oslog, category: ConstantsLog.categoryNightscoutSyncManager, type: .error, error.localizedDescription)
            }
        }
    }
    
    /// check if a new deviceStatus update is required, see if the downloaded response is newer than the stored one and then import it if necessary
    private func updateDeviceStatus() {
        guard UserDefaults.standard.dataFlowPolicy.importsStatusFromNightscout else { return }
        guard UserDefaults.standard.nightscoutUrl != nil else {
            trace("in updateDeviceStatus, nightscoutURL is nil", log: oslog, category: ConstantsLog.categoryNightscoutSyncManager, type: .info)
            return
        }
        let currentDate = Date().addingTimeInterval(20)
        var currentDeviceStatus = deviceStatus
        if currentDeviceStatus.createdAt > currentDate || currentDeviceStatus.updatedDate > currentDate || currentDeviceStatus.lastLoopDate > currentDate {
            currentDeviceStatus.createdAt = .distantPast
            currentDeviceStatus.updatedDate = .distantPast
            currentDeviceStatus.lastLoopDate = .distantPast
            let resetDeviceStatus = currentDeviceStatus
            DispatchQueue.main.async {
                self.deviceStatus = resetDeviceStatus
            }
        }
        Task {
            do {
                let unifiedResponses: [NightscoutDeviceStatusResponse]? = try await nightscoutRequest(path: nightscoutDeviceStatusPath, responseType: [NightscoutDeviceStatusResponse].self)
                guard UserDefaults.standard.dataFlowPolicy.importsStatusFromNightscout else { return }
                guard let unifiedResponses = unifiedResponses, let latest = unifiedResponses.sorted(by: { ($0.createdAt ?? "") > ($1.createdAt ?? "") }).first else {
                    trace("in updateDeviceStatus, no valid device status found in Nightscout response", log: oslog, category: ConstantsLog.categoryNightscoutSyncManager, type: .info)
                    return
                }
                var deviceStatus = NightscoutDeviceStatus(from: latest)
                let deviceStatusesByCreatedAt = unifiedResponses
                    .map { NightscoutDeviceStatus(from: $0) }
                    .sorted { $0.createdAt > $1.createdAt }
                
                // The newest Nightscout devicestatus row is not always the richest row. Fill any
                // missing display values from nearby rows before publishing, so a heartbeat-style
                // update does not briefly clear pump, IOB/COB or detailed AID fields.
                deviceStatusesByCreatedAt.forEach { fallbackDeviceStatus in
                    deviceStatus.fillMissingDisplayValues(from: fallbackDeviceStatus)
                }
                
                // --- Aggregate for most recent temp basal rate/duration, uploader battery, and pump battery from all entries (all systems) ---
                // 1. Temp basal rate/duration
                let tempBasalCandidates = unifiedResponses.compactMap { resp -> (rate: Double, duration: Int, date: Date)? in
                    // Trio: use openAPS.enacted only (not suggested)
                    if resp.device == "Trio", let enacted = resp.openAPS?.enacted,
                       let rate = enacted.rate, let duration = enacted.duration, let ts = enacted.timestamp,
                       let date = ISO8601DateFormatter.withFractionalSeconds.date(from: ts) ?? ISO8601DateFormatter.withoutFractionalSeconds.date(from: ts)
                    {
                        return (rate, duration, date)
                    }
                    // iAPS: use openAPS.suggested or enacted
                    if resp.device == "iAPS", let aps = resp.openAPS?.suggested ?? resp.openAPS?.enacted,
                       let rate = aps.rate, let duration = aps.duration, let ts = aps.timestamp,
                       let date = ISO8601DateFormatter.withFractionalSeconds.date(from: ts) ?? ISO8601DateFormatter.withoutFractionalSeconds.date(from: ts)
                    {
                        return (rate, duration, date)
                    }
                    // OpenAPS/AAPS: use openAPS.suggested or enacted
                    if let device = resp.device, device.starts(with: "openaps://") || device == "AAPS", let aps = resp.openAPS?.suggested ?? resp.openAPS?.enacted,
                       let rate = aps.rate, let duration = aps.duration, let ts = aps.timestamp,
                       let date = ISO8601DateFormatter.withFractionalSeconds.date(from: ts) ?? ISO8601DateFormatter.withoutFractionalSeconds.date(from: ts)
                    {
                        return (rate, duration, date)
                    }
                    // Loop: use loop.enacted
                    if let enacted = resp.loop?.enacted,
                       let rate = enacted.rate, let duration = enacted.duration, let ts = enacted.timestamp,
                       let date = ISO8601DateFormatter.withFractionalSeconds.date(from: ts) ?? ISO8601DateFormatter.withoutFractionalSeconds.date(from: ts)
                    {
                        return (rate, duration, date)
                    }
                    return nil
                }
                if let mostRecent = tempBasalCandidates.sorted(by: { $0.date > $1.date }).first {
                    deviceStatus.rate = mostRecent.rate
                    deviceStatus.duration = mostRecent.duration
                }
                
                // 2. Uploader battery (always from uploader.battery)
                let uploaderBatteryCandidates = unifiedResponses.compactMap { resp -> (percent: Int, date: Date)? in
                    if let percent = resp.uploader?.battery, let ts = resp.uploader?.timestamp,
                       let date = ISO8601DateFormatter.withFractionalSeconds.date(from: ts) ?? ISO8601DateFormatter.withoutFractionalSeconds.date(from: ts)
                    {
                        return (percent, date)
                    }
                    return nil
                }
                if let mostRecent = uploaderBatteryCandidates.sorted(by: { $0.date > $1.date }).first {
                    deviceStatus.uploaderBatteryPercent = mostRecent.percent
                }
                
                // 3. Pump battery (always from pump.battery.percent)
                let pumpBatteryCandidates = unifiedResponses.compactMap { resp -> (percent: Int, date: Date)? in
                    if let percent = resp.pump?.battery?.percent, let clock = resp.pump?.clock,
                       let date = ISO8601DateFormatter.withFractionalSeconds.date(from: clock) ?? ISO8601DateFormatter.withoutFractionalSeconds.date(from: clock)
                    {
                        return (percent, date)
                    }
                    return nil
                }
                if let mostRecent = pumpBatteryCandidates.sorted(by: { $0.date > $1.date }).first {
                    deviceStatus.pumpBatteryPercent = mostRecent.percent
                }

                // Nightscout can briefly return a fresh device-status document whose embedded
                // loop/openAPS timestamp is older than a nearby document. The status row should
                // follow the most recent valid loop timestamp, not regress just because `created_at`
                // advanced on a heartbeat/status-only update.
                let mostRecentLoopDate = unifiedResponses
                    .flatMap { loopDates(from: $0) }
                    .filter { $0 <= Date().addingTimeInterval(20) }
                    .max() ?? .distantPast
                deviceStatus.lastLoopDate = max(deviceStatus.lastLoopDate, mostRecentLoopDate)
                deviceStatus.sanitizingFutureDates()

                let downloadedDeviceStatus = deviceStatus
                let candidate = await MainActor.run { () -> (status: NightscoutDeviceStatus, storedStatus: NightscoutDeviceStatus, signatureChanged: Bool) in
                    var mergedDeviceStatus = downloadedDeviceStatus
                    var storedDeviceStatus = self.deviceStatus
                    storedDeviceStatus.sanitizingFutureDates()
                    
                    // Merge against the currently published value at publish time, not the value
                    // captured before the async request started. This keeps overlapping Nightscout
                    // requests from overwriting fresh complete data with an older partial response.
                    if storedDeviceStatus.createdAt > Date().addingTimeInterval(-ConstantsHomeView.loopShowNoDataAfterMinutes) {
                        mergedDeviceStatus.fillMissingDisplayValues(from: storedDeviceStatus)
                    }
                    mergedDeviceStatus.lastLoopDate = max(mergedDeviceStatus.lastLoopDate, storedDeviceStatus.lastLoopDate)
                    mergedDeviceStatus.sanitizingFutureDates()
                    
                    let signatureChanged = mergedDeviceStatus.hasPersistedChanges(comparedTo: storedDeviceStatus)
                    mergedDeviceStatus.lastCheckedDate = .now
                    mergedDeviceStatus.updatedDate = .now

                    return (mergedDeviceStatus, storedDeviceStatus, signatureChanged)
                }

                if candidate.signatureChanged {
                    guard await self.nightscoutDeviceStatusAccessor.upsert(candidate.status) else {
                        await MainActor.run {
                            var currentDeviceStatus = self.deviceStatus
                            currentDeviceStatus.lastCheckedDate = .now
                            self.deviceStatus = currentDeviceStatus
                        }
                        return
                    }
                }

                await MainActor.run {
                    // If another request published materially different status while this save was
                    // in flight, leave that newer state in place. Its own successful transaction is
                    // authoritative, and the next poll can reconsider this response if still useful.
                    guard !self.deviceStatus.hasPersistedChanges(comparedTo: candidate.storedStatus) else {
                        var currentDeviceStatus = self.deviceStatus
                        currentDeviceStatus.lastCheckedDate = .now
                        self.deviceStatus = currentDeviceStatus
                        return
                    }

                    let mergedDeviceStatus = candidate.status

                    trace("in updateDeviceStatus, updated device status with createdAt = %{public}@. Last looping date = %{public}@", log: self.oslog, category: ConstantsLog.categoryNightscoutSyncManager, type: .debug, mergedDeviceStatus.createdAt.formatted(date: .abbreviated, time: .shortened), mergedDeviceStatus.lastLoopDate.formatted(date: .abbreviated, time: .shortened))
                    trace("in updateDeviceStatus, deviceStatus data = %{public}@", log: self.oslog, category: ConstantsLog.categoryNightscoutSyncManager, type: .debug, String(describing: mergedDeviceStatus))

                    self.deviceStatus = mergedDeviceStatus
                    self.didUpdateDeviceStatusDuringLastSync = candidate.signatureChanged
                }
            } catch {
                trace("in updateDeviceStatus, error = %{public}@", log: self.oslog, category: ConstantsLog.categoryNightscoutSyncManager, type: .error, error.localizedDescription)
                await MainActor.run {
                    var currentDeviceStatus = self.deviceStatus
                    currentDeviceStatus.lastCheckedDate = .now
                    self.deviceStatus = currentDeviceStatus
                }
            }
        }

        func loopDates(from response: NightscoutDeviceStatusResponse) -> [Date] {
            var dates = [
                response.openAPS?.enacted?.timestamp,
                response.loop?.enacted?.timestamp,
                response.loop?.timestamp
            ]

            if let suggested = response.openAPS?.suggested, shouldUseSuggestedAsLoopDate(response: response, suggested: suggested) {
                dates.append(suggested.timestamp)
            }

            return dates.compactMap { date(from: $0) }
        }

        func shouldUseSuggestedAsLoopDate(response: NightscoutDeviceStatusResponse, suggested: NightscoutDeviceStatusResponse.OpenAPS.APSuggestion) -> Bool {
            switch response.device {
            case "Trio", "iAPS":
                return suggested.wasReceived
            default:
                return true
            }
        }

        func date(from string: String?) -> Date? {
            guard let string = string else { return nil }

            return ISO8601DateFormatter.withFractionalSeconds.date(from: string) ?? ISO8601DateFormatter.withoutFractionalSeconds.date(from: string)
        }
    }
    
    // MARK: - - download from Nightscout
    
    /// Gets the latest treatments from Nightscout, and do local sync: create new entries and update existing entries
    /// - parameters:
    ///     - completionHandler : handler that will be called with the result TreatmentNSResponse array
    ///     - treatmentsToSync : main goal of the function is not to upload, but to download. However the response will be used to verify if it has any of the treatments that has no id yet and also to verify if existing treatments have changed
    private func getLatestTreatmentsNSResponses(treatmentsToSync: [TreatmentEntry], completionHandler: @escaping (_ result: NightscoutResult) -> Void) {
        // Nightscout may remain enabled as an export destination while CareLink owns therapy data.
        // In that mode, skipping the GET prevents exported CareLink treatments from immediately
        // returning through a second authoritative import path.
        guard UserDefaults.standard.dataFlowPolicy.importsTreatmentsFromNightscout else {
            completionHandler(.success(0))
            return
        }

        // Keep the source which this response belongs to. Reading it only after the HTTP reply
        // would allow a previous server's treatments to be imported after a settings change.
        let sourceURL = UserDefaults.standard.nightscoutUrl
        let sourcePort = UserDefaults.standard.nightscoutPort

        // query for treatments older than maxHoursTreatmentsToDownload
        let queries = [URLQueryItem(name: "find[created_at][$gte]", value: String(Date(timeIntervalSinceNow: TimeInterval(hours: -ConstantsNightscout.maxHoursTreatmentsToDownload)).ISOStringFromDate()))]
        
        performHTTPRequest(path: nightscoutTreatmentPath, queries: queries, httpMethod: nil) { (data: Data?, nightscoutResult: NightscoutResult) in
            guard UserDefaults.standard.dataFlowPolicy.importsTreatmentsFromNightscout else {
                completionHandler(.success(0))
                return
            }
            
            guard nightscoutResult.successFull() else {
                trace("in getLatestTreatmentsNSResponses, result is not success", log: self.oslog, category: ConstantsLog.categoryNightscoutSyncManager, type: .error)
                completionHandler(nightscoutResult)
                return
            }
            
            guard let data = data else {
                trace("in getLatestTreatmentsNSResponses, data is nil", log: self.oslog, category: ConstantsLog.categoryNightscoutSyncManager, type: .error)
                completionHandler(.failed)
                return
            }
            
            do {
                // Try to serialize the data
                if let treatmentNSResponses = try TreatmentNSResponse.arrayFromData(data) {
                    // Per-treatment existence fetches here blocked main long enough for a scene
                    // update watchdog termination. Resolve IDs on the private context, then return
                    // to main for the existing mutation, save and reconciliation steps.
                    Task { @MainActor in
                        do {
                            if treatmentNSResponses.count > 0 {
                                trace("in getLatestTreatmentsNSResponses, %{public}@ treatments downloaded", log: self.oslog, category: ConstantsLog.categoryNightscoutSyncManager, type: .debug, treatmentNSResponses.count.description)
                            }
                            let deviceTreatments = treatmentsToSync.filter {
                                $0.managedObjectContext != nil && !$0.isDeleted && ($0.meterReadingIdentifier != nil || $0.penDoseIdentifier != nil)
                            }
                            let amountOfNewTreatments = try await self.newTreatmentsIfRequired(
                                treatmentNSResponses: treatmentNSResponses,
                                sourceURL: sourceURL, sourcePort: sourcePort,
                                pendingDeviceUploads: deviceTreatments
                            )

                            if amountOfNewTreatments > 0 {
                                trace("in getLatestTreatmentsNSResponses, %{public}@ new treatmentEntries created", log: self.oslog, category: ConstantsLog.categoryNightscoutSyncManager, type: .info, amountOfNewTreatments.description)
                            }
                        
                            let liveTreatments = treatmentsToSync.filter { $0.managedObjectContext != nil && !$0.isDeleted }
                            let amountMarkedAsUploaded = self.acknowledgeUploadedTreatments(
                                liveTreatments.filter { $0.meterReadingIdentifier == nil && $0.penDoseIdentifier == nil },
                                responses: treatmentNSResponses,
                                excluding: Set(deviceTreatments.filter { $0.managedObjectContext != nil && !$0.isDeleted }.map(\.id))
                            ).count
                        
                            if amountMarkedAsUploaded > 0 {
                                trace("in getLatestTreatmentsNSResponses, %{public}@ treatmentEntries found in response which were not yet marked as uploaded", log: self.oslog, category: ConstantsLog.categoryNightscoutSyncManager, type: .info, amountMarkedAsUploaded.description)
                            }
                        
                            let amountOfUpdatedTreatments = self.checkIfChangedAtNightscout(forTreatmentEntries: liveTreatments, inTreatmentNSResponses: treatmentNSResponses)
                        
                            if amountOfUpdatedTreatments > 0 {
                                trace("in getLatestTreatmentsNSResponses, %{public}@ treatmentEntries found that were updated at NS and updated locally", log: self.oslog, category: ConstantsLog.categoryNightscoutSyncManager, type: .info, amountOfUpdatedTreatments.description)
                            }
                        
                            // Bulk results may be truncated. Confirm missing records individually before
                            // applying remote deletions to local treatments.
                            let totalActivity = amountOfNewTreatments + amountMarkedAsUploaded + amountOfUpdatedTreatments
                            if totalActivity > 0 {
                                trace("in getLatestTreatmentsNSResponses, Nightscout sync summary: new = %{public}@, markedUploaded = %{public}@, updated = %{public}@", log: self.oslog, category: ConstantsLog.categoryNightscoutSyncManager, type: .info, amountOfNewTreatments.description, amountMarkedAsUploaded.description, amountOfUpdatedTreatments.description)
                            }
                        
                            self.coreDataManager.saveChanges()
                        
                            let siteURL = UserDefaults.standard.nightscoutUrl
                            let sitePort = UserDefaults.standard.nightscoutPort
                            self.reconcileRemoteTreatmentDeletions(treatments: liveTreatments, downloaded: treatmentNSResponses, lookup: { remoteID, finished in
                                let queries = [URLQueryItem(name: "find[_id]", value: remoteID), URLQueryItem(name: "count", value: "1")]
                                self.performHTTPRequest(path: self.nightscoutTreatmentPath, queries: queries, httpMethod: "GET") { data, result in
                                    // A response from a previous source must not remove current local data.
                                    guard UserDefaults.standard.nightscoutUrl == siteURL,
                                          UserDefaults.standard.nightscoutPort == sitePort,
                                          UserDefaults.standard.dataFlowPolicy.importsTreatmentsFromNightscout else {
                                        finished(nil, false)
                                        return
                                    }
                                    finished(data, result.successFull())
                                }
                            }) { deleted in
                                // Include deletions so the normal sync completion refreshes the list and chart.
                                completionHandler(.success(amountOfUpdatedTreatments + amountOfNewTreatments + deleted))
                            }
                        } catch {
                            // A failed ID lookup must not be treated as an empty database, which
                            // would import existing treatments a second time. Leave this pass failed.
                            trace("in getLatestTreatmentsNSResponses, treatment import failed: %{public}@", log: self.oslog, category: ConstantsLog.categoryNightscoutSyncManager, type: .error, error.localizedDescription)
                            completionHandler(.failed)
                        }
                    }

                } else {
                    if let dataAsString = String(bytes: data, encoding: .utf8) {
                        trace("in getLatestTreatmentsNSResponses, JSON serialization failed. data = %{public}@", log: self.oslog, category: ConstantsLog.categoryNightscoutSyncManager, type: .info, dataAsString)
                        
                        completionHandler(.failed)
                    }
                }
                
            } catch {
                trace("in getLatestTreatmentsNSResponses, error at JSONSerialization : %{public}@", log: self.oslog, category: ConstantsLog.categoryNightscoutSyncManager, type: .error, error.localizedDescription)
                
                completionHandler(.failed)
            }
        }
    }
    
    /// Unified async/await Nightscout HTTP request function for all downloads/uploads/deletes.
    /// - Parameters:
    ///   - path: API path (e.g. /api/v1/entries)
    ///   - queryItems: URL query items
    ///   - httpMethod: GET/POST/PUT/DELETE (default GET)
    ///   - body: Optional HTTP body (for uploads)
    ///   - responseType: Decodable type to decode (optional)
    /// - Returns: Decoded response if responseType is provided, otherwise Data
    @discardableResult
    private func nightscoutRequest<T: Decodable>(path: String, queryItems: [URLQueryItem]? = nil, httpMethod: String = "GET", body: Data? = nil, responseType: T.Type? = nil) async throws -> T? {
        guard let baseUrl = UserDefaults.standard.nightscoutUrl else {
            throw NSError(domain: "Nightscout", code: 1, userInfo: [NSLocalizedDescriptionKey: "Nightscout URL not set"])
        }
        var urlComponents = URLComponents(string: baseUrl + path)
        if UserDefaults.standard.nightscoutPort != 0 {
            urlComponents?.port = UserDefaults.standard.nightscoutPort
        }
        if let queryItems = queryItems {
            urlComponents?.queryItems = queryItems
        }
        guard let url = urlComponents?.url else {
            throw NSError(domain: "Nightscout", code: 2, userInfo: [NSLocalizedDescriptionKey: "Invalid Nightscout URL"])
        }
        
        var request = URLRequest(url: url)
        request.httpMethod = httpMethod
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        request.cachePolicy = .reloadIgnoringLocalCacheData
        if let apiKey = UserDefaults.standard.nightscoutAPIKey {
            request.addValue(apiKey.sha1(), forHTTPHeaderField: "API-SECRET")
        }
        if let token = UserDefaults.standard.nightscoutToken {
            let sep = url.query == nil ? "?" : "&"
            request.url = URL(string: url.absoluteString + "\(sep)token=\(token)")
        }
        if let body = body {
            request.httpBody = body
        }
        
        let (data, response) = try await URLSession.shared.data(for: request)
        guard let httpResponse = response as? HTTPURLResponse, (200 ... 299).contains(httpResponse.statusCode) else {
            throw NSError(domain: "Nightscout", code: 3, userInfo: [NSLocalizedDescriptionKey: "Nightscout request failed"])
        }
        markNightscoutConnectionSucceeded()
        
        if let responseType = responseType {
            // Special case: if T is Data, just return the raw data
            if responseType == Data.self, let raw = data as? T {
                return raw
            }
            
            let decoder = JSONDecoder()
            decoder.dateDecodingStrategy = .iso8601
            
            do {
                return try decoder.decode(responseType, from: data)
            } catch {
                // Try to decode as a single object if not an array
                if let single = try? decoder.decode(T.self, from: data) {
                    return [single] as? T
                }
                throw error
            }
        }
        return nil
    }
    
    /// A missing bulk result is only a candidate for deletion. An exact-id GET must return an
    /// empty array before we hide it locally. Keep failed lookups and pending local edits intact.
    /// The lookup closure lets tests exercise reconciliation without contacting a real server.
    func reconcileRemoteTreatmentDeletions(treatments: [TreatmentEntry], downloaded: [TreatmentNSResponse], lookup: @escaping (String, @escaping (Data?, Bool) -> Void) -> Void, completion: @escaping (Int) -> Void) {
        let presentIDs = Set(downloaded.map(\.id))
        // Use the same time window as the download. Older history is outside this sync pass.
        let earliestDate = Date().addingTimeInterval(-ConstantsNightscout.maxHoursTreatmentsToDownload * 3600)
        let candidates = treatments.filter {
            $0.uploaded && !$0.treatmentdeleted && !$0.isDeleted && $0.id != TreatmentEntry.EmptyId
                && $0.date >= earliestDate && !presentIDs.contains($0.id)
        }
        // A Nightscout record can have several local components. Check its id only once.
        // Remove only our suffix so hyphens inside a remote UUID remain intact.
        let grouped = Dictionary(grouping: candidates) { treatment in
            String(treatment.id.dropLast(treatment.treatmentType.idExtension().count))
        }
        let remoteIDs = grouped.keys.filter { !$0.isEmpty }.sorted()
        var deletedCount = 0

        // Run lookups one at a time rather than starting a request for every missing entry at once.
        func checkNext(_ index: Int) {
            guard index < remoteIDs.count else {
                completion(deletedCount)
                return
            }
            let remoteID = remoteIDs[index]
            lookup(remoteID) { data, succeeded in
                self.coreDataManager.mainManagedObjectContext.performAndWait {
                    if succeeded, let data,
                       let records = try? JSONSerialization.jsonObject(with: data) as? [Any], records.isEmpty {
                        for treatment in grouped[remoteID] ?? [] {
                            // The user may have edited or deleted the entry while the request ran.
                            guard !treatment.isDeleted, treatment.uploaded, !treatment.treatmentdeleted,
                                  treatment.id == remoteID + treatment.treatmentType.idExtension() else { continue }
                            // Keep uploaded true: the remote deletion is confirmed, so no DELETE is queued.
                            treatment.treatmentdeleted = true
                            deletedCount += 1
                        }
                        self.coreDataManager.saveChanges()
                    }
                    checkNext(index + 1)
                }
            }
        }
        checkNext(0)
    }

    /// Backward-compatible callback-based HTTP request (replaces performHTTPRequest)
    private func performHTTPRequest(path: String, queries: [URLQueryItem], httpMethod: String?, completionHandler: @escaping ((Data?, NightscoutResult) -> Void)) {
        Task {
            do {
                let method = httpMethod ?? "GET"
                let data = try await nightscoutRequest(path: path, queryItems: queries, httpMethod: method, responseType: Data.self)
                completionHandler(data, .success(0))
            } catch {
                completionHandler(nil, .failed)
            }
        }
    }
    
    // MARK: - - upload to Nightscout
    
    /// upload battery level to nightscout
    /// - parameters:
    ///     - transmitterBatteryInfosensor: setransmitterBatteryInfosensornsor to upload
    private func uploadTransmitterBatteryInfoToNightscout(transmitterBatteryInfo: TransmitterBatteryInfo) {
        trace("in uploadTransmitterBatteryInfoToNightscout, preparing to upload transmitterBatteryInfo", log: oslog, category: ConstantsLog.categoryNightscoutSyncManager, type: .info)
        
        // enable battery monitoring on iOS device
        UIDevice.current.isBatteryMonitoringEnabled = true
        
        // https://testhdsync.herokuapp.com/api-docs/#/Devicestatus/addDevicestatuses
        let transmitterBatteryInfoAsKeyValue = transmitterBatteryInfo.batteryLevel
        
        // not very clear here how json should look alike. For dexcom it seems to work with "battery":"the battery level off the iOS device" and "batteryVoltage":"Dexcom voltage"
        // while for other devices like MM and Bubble, there's no batterVoltage but also a battery, so for this case I'm using "battery":"transmitter battery level", otherwise there's two "battery" keys which causes a crash - I'll hear if if it's not ok
        // first assign dataToUpload assuming the key for transmitter battery will be "battery" (ie it's not a dexcom)
        var dataToUpload = [
            "uploader": [
                "name": "transmitter",
                "battery": transmitterBatteryInfoAsKeyValue.value
            ]
        ] as [String: Any]
        
        // now check if the key for transmitter battery is not "battery" and if so reassign dataToUpload now with battery being the iOS devices battery level
        if transmitterBatteryInfoAsKeyValue.key != "battery" {
            dataToUpload = [
                "uploader": [
                    "name": "transmitter",
                    "battery": Int(UIDevice.current.batteryLevel * 100.0),
                    transmitterBatteryInfoAsKeyValue.key: transmitterBatteryInfoAsKeyValue.value
                ]
            ]
        }
        
        uploadData(dataToUpload: dataToUpload, httpMethod: nil, path: nightscoutDeviceStatusPath, completionHandler: {
            // sensor successfully uploaded, change value in coredata
            trace("in uploadTransmitterBatteryInfoToNightscout, transmitterBatteryInfo uploaded to NS", log: self.oslog, category: ConstantsLog.categoryNightscoutSyncManager, type: .info)
            
            self.latestTransmitterBatteryInfo = transmitterBatteryInfo
            self.latestUploaderBatteryLevel = UIDevice.current.batteryLevel
            
        })
    }
    
    /// upload sensor to nightscout
    /// - parameters:
    ///     - sensor: sensor to upload
    private func uploadActiveSensorToNightscout(sensor: Sensor) {
        trace("in uploadActiveSensorToNightscout, preparing to upload activeSensor", log: oslog, category: ConstantsLog.categoryNightscoutSyncManager, type: .info)
        
        let dataToUpload = [
            "_id": sensor.id,
            "eventType": "Sensor Start",
            "created_at": sensor.startDate.ISOStringFromDate(),
            "enteredBy": ConstantsHomeView.applicationName
        ]
        
        uploadData(dataToUpload: dataToUpload, httpMethod: nil, path: nightscoutTreatmentPath, completionHandler: {
            // sensor successfully uploaded, change value in coredata
            trace("in uploadActiveSensorToNightscout, activeSensor uploaded to NS", log: self.oslog, category: ConstantsLog.categoryNightscoutSyncManager, type: .info)
            
            DispatchQueue.main.async {
                sensor.uploadedToNS = true
                self.coreDataManager.saveChanges()
            }
        })
    }

    /// Upload the server-provided LibreLinkUp sensor start to Nightscout.
    ///
    /// Follower readings deliberately have no local `Sensor` object, so this mirrors the
    /// master-mode upload while using the LibreLinkUp timestamp held in UserDefaults.
    private func uploadLibreLinkUpSensorStartToNightscout(startDate: Date) {
        trace("in uploadLibreLinkUpSensorStartToNightscout, preparing to upload follower sensor start", log: oslog, category: ConstantsLog.categoryNightscoutSyncManager, type: .info)

        libreLinkUpSensorStartUploadInFlight = startDate

        let dataToUpload = [
            // A deterministic identifier makes a retry idempotent if Nightscout accepted the
            // request but its response was lost before the local success marker was stored.
            "_id": libreLinkUpSensorStartNightscoutIdentifier(startDate: startDate),
            "eventType": "Sensor Start",
            "created_at": startDate.ISOStringFromDate(),
            "enteredBy": ConstantsHomeView.applicationName
        ]

        uploadDataAndGetResponse(dataToUpload: dataToUpload, httpMethod: nil, path: nightscoutTreatmentPath) { _, nightscoutResult in
            DispatchQueue.main.async {
                self.libreLinkUpSensorStartUploadInFlight = nil

                guard nightscoutResult.successFull() else {
                    trace("in uploadLibreLinkUpSensorStartToNightscout, follower sensor start upload failed", log: self.oslog, category: ConstantsLog.categoryNightscoutSyncManager, type: .error)
                    return
                }

                UserDefaults.standard.libreLinkUpSensorStartDateUploadedToNS = startDate
                trace("in uploadLibreLinkUpSensorStartToNightscout, follower sensor start uploaded to NS", log: self.oslog, category: ConstantsLog.categoryNightscoutSyncManager, type: .info)
            }
        }
    }

    /// Build a stable 24-character identifier in the same shape as locally created
    /// Nightscout object identifiers. The prefix namespaces the millisecond timestamp
    /// to LibreLinkUp sensor starts without including the sensor serial number.
    private func libreLinkUpSensorStartNightscoutIdentifier(startDate: Date) -> String {
        let timestampInMilliseconds = Int64(startDate.timeIntervalSince1970 * 1000)
        let timestampComponent = UInt64(bitPattern: timestampInMilliseconds) & 0x0000FFFFFFFFFFFF

        return String(format: "6c6c75000000%012llx", timestampComponent)
    }
    
    /// upload latest readings to nightscout
    /// - parameters:
    ///     - lastConnectionStatusChangeTimeStamp : if there's not been a disconnect in the last 5 minutes, then the latest reading will be uploaded only if the time difference with the latest but one reading is at least 5 minutes.
    private func uploadBgReadingsToNightscout(lastConnectionStatusChangeTimeStamp: Date?) {
        // The queued direct upload handoff can call into this function after the
        // original public guard already ran. Check again here so turning off the
        // master Nightscout BG upload switch immediately stops all BG writes.
        guard shouldAllowNightscoutBgWrites() else { return }

        // First, because the new address also needs some readings that the old one got from the Watch.
        let isDestinationChecked = checkAutomaticDestination(beforeImport: false)
        uploadAutomaticReadings()
        // Otherwise this upload would pass a reading that only the old address has, and never return to it.
        guard isDestinationChecked || !BgReadingsAccessor.hasUploadState(for: .nightscout) else { return }

        // Retry corrections even when there are no new readings left to upload.
        if bgReadingsReplacementTask == nil, !replacementsOfUploadedReadings().isEmpty {
            enqueueBgReadingReplacements([])
        }

        // get readings to upload, limit to x days, x = ConstantsNightscout.maxBgReadingsDaysToUpload
        var timeStamp = Date(timeIntervalSinceNow: TimeInterval(-ConstantsNightscout.maxBgReadingsDaysToUpload))
        
        if let timeStampLatestNightscoutUploadedBgReading = UserDefaults.standard.timeStampLatestNightscoutUploadedBgReading {
            if timeStampLatestNightscoutUploadedBgReading > timeStamp {
                timeStamp = timeStampLatestNightscoutUploadedBgReading
            }
        }
        
        let minimiumTimeBetweenTwoReadingsInMinutes = UserDefaults.standard.storeFrequentReadingsInNightscout ? ConstantsNightscout.minimiumTimeBetweenTwoReadingsInMinutesFrequentUploads : ConstantsNightscout.minimiumTimeBetweenTwoReadingsInMinutes
        
        // get latest readings, filter : minimiumTimeBetweenTwoReadingsInMinutes beteen two readings, except for the first if a dis/reconnect occured since the latest reading
        // Historical records imported from this same Nightscout site are local read-only copies.
        // Excluding their namespaced IDs prevents a download/upload feedback loop when the normal
        // uploader cursor is older than the newly imported range.
        var watchOwnedCount = 0
        let uploadCandidates = bgReadingsAccessor
            .getLatestBgReadings(limit: nil, fromDate: timeStamp, forSensor: nil, ignoreRawData: true, ignoreCalculatedValue: false)
            .filter {
                guard !NightscoutImportService.isImportedBgReadingID($0.id), !$0.isAutomaticWatchReading else { return false }
                let eligible = DirectWatchUploadRouting.shouldUploadFromPhone(service: .nightscout,
                    watchNightscoutOwned: $0.watchNightscoutOwned,
                    watchDexcomShareOwned: $0.watchDexcomShareOwned)
                if !eligible { watchOwnedCount += 1 }
                return eligible
            }
        if watchOwnedCount > 0 {
            trace("iPhone Nightscout upload skipped %{public}@ Watch-owned readings", log: oslog, category: ConstantsLog.categoryNightscoutSyncManager, type: .debug, watchOwnedCount.description)
        }
        let filteredBgReadingsToUpload = uploadCandidates.filter(minimumTimeBetweenTwoReadingsInMinutes: minimiumTimeBetweenTwoReadingsInMinutes, lastConnectionStatusChangeTimeStamp: lastConnectionStatusChangeTimeStamp, timeStampLastProcessedBgReading: timeStamp)
        var bgReadingsToUpload = Array(filteredBgReadingsToUpload.reversed())
        
        if bgReadingsToUpload.count > 0 {
            trace("in uploadBgReadingsToNightscout, number of readings to upload : %{public}@", log: oslog, category: ConstantsLog.categoryNightscoutSyncManager, type: .debug, bgReadingsToUpload.count.description)
            
            // there's a limit of payload size to upload to Nightscout
            // if size is > maximum, then we'll have to call the upload function again, this variable will be used in completionHandler
            let callAgainNeeded = bgReadingsToUpload.count > ConstantsNightscout.maxReadingsToUpload
            
            if callAgainNeeded {
                trace("in uploadBgReadingsToNightscout, restricting readings to upload to %{public}@", log: oslog, category: ConstantsLog.categoryNightscoutSyncManager, type: .debug, ConstantsNightscout.maxReadingsToUpload.description)
            }
            
            // limit the amount of readings to upload to avoid passing this limit
            // start with the oldest readings so the upload timestamp can move forward safely
            bgReadingsToUpload = Array(bgReadingsToUpload.prefix(ConstantsNightscout.maxReadingsToUpload))
            
            // map readings to dictionaryRepresentation
            let dateFormatter = Date.ISODateFormatter()
            // After an automatic handoff, this address can have some of them from the Watch, with another id. See checkedReadings.
            let canHaveWatchEntries = BgReadingsAccessor.hasUploadState(for: .nightscout)
            let bgReadingsDictionaryRepresentation = bgReadingsToUpload.map { reading in
                let trend = bgReadingsAccessor.historicalUploadTrend(for: reading)
                var payload = reading.dictionaryRepresentationForNightscoutUpload(
                    reuseDateFormatter: dateFormatter, direction: BgReading.slopeName(slope: trend.slope, hidden: trend.hidden)
                )
                if canHaveWatchEntries { payload.removeValue(forKey: "_id") }
                return payload
            }
            
            // store the timestamp of the newest reading in this uploaded batch
            // the array is sorted oldest first at this point
            let timeStampLastReadingToUpload = bgReadingsToUpload.last?.timeStamp
            
            let destination = bgUploadDestination
            uploadData(dataToUpload: bgReadingsDictionaryRepresentation, httpMethod: nil, path: nightscoutEntriesPath, completionHandler: {
                // change timeStampLatestNightscoutUploadedBgReading
                if let timeStampLastReadingToUpload = timeStampLastReadingToUpload {
                    trace("iPhone Nightscout upload accepted: readings=%{public}@, newest=%{public}@", log: self.oslog, category: ConstantsLog.categoryNightscoutSyncManager, type: .info, troubleshooting: .detailed(.integration(name: .nightscout, activity: .succeeded(itemCount: bgReadingsToUpload.count))), bgReadingsToUpload.count.description, timeStampLastReadingToUpload.ISO8601Format())
                    
                    DispatchQueue.main.async {
                        guard self.bgUploadDestination == destination else { return }
                        let previousUpload = UserDefaults.standard.timeStampLatestNightscoutUploadedBgReading ?? .distantPast
                        UserDefaults.standard.timeStampLatestNightscoutUploadedBgReading = max(previousUpload, timeStampLastReadingToUpload)
                        if self.pendingHistoricalBgReplacements.keys.contains(where: { $0 < timeStampLastReadingToUpload }) {
                            self.enqueueBgReadingReplacements([])
                        }
                        if callAgainNeeded {
                            self.uploadBgReadingsToNightscout(lastConnectionStatusChangeTimeStamp: lastConnectionStatusChangeTimeStamp)
                        }
                    }
                }
            })
        } else {
            trace("in uploadBgReadingsToNightscout, no readings to upload", log: oslog, category: ConstantsLog.categoryNightscoutSyncManager, type: .debug)
        }
    }
    
    private var earliestAutomaticReading: Date { Date(timeIntervalSinceNow: -ConstantsNightscout.maxBgReadingsDaysToUpload) }

    /// Before an import, also while nothing may be sent: what arrives belongs to this address. False when that isn't certain now.
    func checkAutomaticDestination(beforeImport: Bool = true) -> Bool {
        bgReadingsAccessor.checkedReadings(for: .nightscout, destination: bgUploadDestination, since: earliestAutomaticReading,
                                           lastUpload: UserDefaults.standard.timeStampLatestNightscoutUploadedBgReading, beforeImport: beforeImport) != nil
    }

    /// Readings of an automatic handoff that the Watch didn't send. The normal upload skips them, so its cursor says nothing about them.
    func uploadAutomaticReadings() {
        guard automaticReadingsTask == nil, hasNightscoutAccess else { return }
        automaticReadingsTask = Task { @MainActor [weak self] in
            // One request at a time. After each one, the next readings are chosen with the settings of that moment.
            var size = ConstantsNightscout.maxReadingsToUpload
            var refusals = 0
            while await self?.uploadNextAutomaticReadings(size: &size, refusals: &refusals) == true {}
            self?.automaticReadingsTask = nil
        }
    }

    private var hasNightscoutAccess: Bool {
        let defaults = UserDefaults.standard
        return defaults.nightscoutUrl != nil && (defaults.nightscoutAPIKey != nil || defaults.nightscoutToken != nil)
    }

    /// Returns false when there is nothing left to do now, or after three readings that were refused.
    @MainActor private func uploadNextAutomaticReadings(size: inout Int, refusals: inout Int) async -> Bool {
        // Also while nothing may be sent, so that a later change of the address is noticed.
        _ = checkAutomaticDestination(beforeImport: false)
        // A rebuilt history first deletes what it no longer shows.
        _ = await bgReadingsReplacementTask?.result
        guard UserDefaults.standard.nightscoutEnabled, hasNightscoutAccess, shouldAllowNightscoutBgWrites(),
              historicalBgUploadScheduleAllowsWrites else { return false }
        let destination = bgUploadDestination
        if refusedReadings.destination != destination { refusedReadings = (destination, .init()) }
        let readings = bgReadingsAccessor.automaticReadingsToUpload(
            to: .nightscout, destination: destination, since: earliestAutomaticReading, lastUpload: UserDefaults.standard.timeStampLatestNightscoutUploadedBgReading,
            minutesApart: DirectWatchSingleLinkPhoneCoordinator.uploadSpacing().nightscoutMinutes, refused: refusedReadings.readings.dates
        ).prefix(size).map { (reading: $0, value: $0.historicalValue, date: $0.timeStamp) }
        guard !readings.isEmpty else {
            refusedReadings.readings.forgetWhenDue()
            return false
        }
        let formatter = Date.ISODateFormatter()
        let payloads = readings.map { entry -> [String: Any] in
            let trend = bgReadingsAccessor.historicalUploadTrend(for: entry.reading)
            var payload = entry.reading.dictionaryRepresentationForNightscoutUpload(
                reuseDateFormatter: formatter, direction: BgReading.slopeName(slope: trend.slope, hidden: trend.hidden))
            // The Watch may have sent it too. Nightscout replaces an entry with the same time and type, but not with another id.
            payload.removeValue(forKey: "_id")
            return payload
        }
        let (answer, result) = await withCheckedContinuation { continuation in
            uploadDataAndGetResponse(dataToUpload: payloads, httpMethod: "POST", path: nightscoutEntriesPath) { continuation.resume(returning: ($0, $1)) }
        }
        if result == .refused {
            // Smaller requests find the reading that is to blame, so that it doesn't hold back the others.
            size = readings.count > 1 ? readings.count / 2 : ConstantsNightscout.maxReadingsToUpload
            if readings.count == 1 {
                refusedReadings.readings.insert(readings[0].date)
                refusals += 1
            }
            return refusals < 3
        }
        // Nightscout answers with the saved entries. A login page, for example, also has a successful status.
        guard result.successFull() else { return false }
        let entries = answer.flatMap { try? JSONSerialization.jsonObject(with: $0) } as? [Any] ?? []
        let saved = Set(entries.compactMap { $0 as? [String: Any] }.filter { $0["type"] as? String == "sgv" }.compactMap { ($0["date"] as? NSNumber)?.int64Value })
        guard readings.contains(where: { saved.contains($0.date.toMillisecondsAsInt64()) }) else {
            trace("Nightscout answered without the saved entries, the Watch readings are sent again later", log: oslog, category: ConstantsLog.categoryNightscoutSyncManager, type: .error)
            return false
        }
        guard bgUploadDestination == destination else { return false }
        // During the request it can be hidden or deleted, or get another value, which is then corrected.
        func isGone(_ reading: BgReading) -> Bool {
            reading.managedObjectContext == nil || reading.isDeleted || reading.isSuppressedByFiveMinuteCadence
        }
        let present = readings.filter { saved.contains($0.date.toMillisecondsAsInt64()) && !isGone($0.reading) }
        let changed = present.filter { $0.reading.historicalValue != $0.value }.map(\.reading)
        let gone = readings.filter { isGone($0.reading) }
        present.forEach { $0.reading.watchNightscoutOwned = true }
        gone.filter { $0.reading.managedObjectContext != nil }.forEach { $0.reading.watchNightscoutOwned = false }
        trace("Nightscout accepted %{public}d Watch readings", log: oslog, category: ConstantsLog.categoryNightscoutSyncManager, type: .info, present.count)
        // Otherwise the same ones would be sent again at once, without an end.
        let mayContinue = coreDataManager.saveChangesSynchronously() && !present.isEmpty
        // Nightscout has the old value of these. As a correction, the upload interval can't leave them out.
        if !changed.isEmpty { replaceBgReadingsInNightscout(bgReadings: changed) }
        await deleteBgReadingEntriesAtNightscout(timeStamps: gone.map(\.date), destination: destination)
        return mayContinue
    }

    /// common functionality to upload data to nightscout
    /// - parameters:
    ///     - dataToUpload : data to upload
    ///     - completionHandler : will be executed if upload was successful
    ///
    /// only used by functions to upload bg reading, calibrations, active sensor, battery status
    private func uploadData(dataToUpload: Any, httpMethod: String?, path: String, completionHandler: (() -> Void)?) {
        uploadDataAndGetResponse(dataToUpload: dataToUpload, httpMethod: httpMethod, path: path) { _, nightscoutResult in
            
            // completion handler to be called only if upload as successful
            if let completionHandler = completionHandler, nightscoutResult.successFull() {
                completionHandler()
            }
        }
    }

    private func uploadDataAsync(dataToUpload: Any, httpMethod: String?, path: String) async -> Bool {
        await withCheckedContinuation { continuation in
            uploadDataAndGetResponse(dataToUpload: dataToUpload, httpMethod: httpMethod, path: path) { _, nightscoutResult in
                continuation.resume(returning: nightscoutResult.successFull())
            }
        }
    }

    private func uploadBgReadingsReplacementChunksToNightscout(bgReadings: [BgReadingReplacementPayload], destination: String) async -> Bool {
        guard bgReadings.count > 0 else { return true }

        for chunkStartIndex in stride(from: 0, to: bgReadings.count, by: ConstantsNightscout.maxReadingsToUpload) {
            guard bgUploadDestination == destination, shouldAllowNightscoutBgWrites() else { return false }
            let chunkEndIndex = min(chunkStartIndex + ConstantsNightscout.maxReadingsToUpload, bgReadings.count)
            let bgReadingsChunk = Array(bgReadings[chunkStartIndex..<chunkEndIndex])
            let bgReadingsDictionaryRepresentation = bgReadingsChunk.map { $0.dictionaryRepresentationForNightscoutUpload }

            trace("in uploadBgReadingsReplacementChunksToNightscout, uploading BG replacement chunk %{public}@-%{public}@ of %{public}@", log: oslog, category: ConstantsLog.categoryNightscoutSyncManager, type: .info, (chunkStartIndex + 1).description, chunkEndIndex.description, bgReadings.count.description)

            let uploadSucceeded = await uploadDataAsync(dataToUpload: bgReadingsDictionaryRepresentation, httpMethod: "POST", path: nightscoutEntriesPath)

            if !uploadSucceeded {
                trace("in uploadBgReadingsReplacementChunksToNightscout, BG replacement upload failed for chunk %{public}@-%{public}@", log: oslog, category: ConstantsLog.categoryNightscoutSyncManager, type: .error, (chunkStartIndex + 1).description, chunkEndIndex.description)
                return false
            }
        }

        return true
    }
    
    /// common functionality to upload data to nightscout and get response
    /// - parameters:
    ///     - dataToUpload : data to upload
    ///     - path : the path (like /api/v1/treatments)
    ///     - httpMethod : method to use, default POST
    ///     - completionHandler : will be executed with the response Data? and NightscoutResult
    private func uploadDataAndGetResponse(dataToUpload: Any, httpMethod: String?, path: String, completionHandler: @escaping ((Data?, NightscoutResult) -> Void)) {
        do {
            // transform dataToUpload to json
            let dataToUploadAsJSON = try JSONSerialization.data(withJSONObject: dataToUpload, options: [])
            
            // trace size of data
            trace("in uploadDataAndGetResponse, size of data to upload : %{public}@", log: oslog, category: ConstantsLog.categoryNightscoutSyncManager, type: .debug, dataToUploadAsJSON.count.description)
            
            // trace data to upload as string in debug  mode
            if path != nightscoutEntriesPath, let dataToUploadAsJSONAsString = String(bytes: dataToUploadAsJSON, encoding: .utf8) {
                trace("in uploadDataAndGetResponse, data to upload : %{public}@", log: oslog, category: ConstantsLog.categoryNightscoutSyncManager, type: .debug, dataToUploadAsJSONAsString)
            }
            
            if let nightscoutURL = UserDefaults.standard.nightscoutUrl, let url = URL(string: nightscoutURL), var urlComponents = URLComponents(url: url.appendingPathComponent(path), resolvingAgainstBaseURL: false) {
                if UserDefaults.standard.nightscoutPort != 0 {
                    urlComponents.port = UserDefaults.standard.nightscoutPort
                }
                
                // if token not nil, then add also the token
                if let token = UserDefaults.standard.nightscoutToken {
                    let queryItems = [URLQueryItem(name: "token", value: token)]
                    urlComponents.queryItems = queryItems
                }
                
                if let url = urlComponents.url {
                    // Create Request
                    var request = URLRequest(url: url)
                    request.httpMethod = httpMethod ?? "POST"
                    request.setValue("application/json", forHTTPHeaderField: "Content-Type")
                    request.setValue("application/json", forHTTPHeaderField: "Accept")
                    
                    if let apiKey = UserDefaults.standard.nightscoutAPIKey {
                        request.setValue(apiKey.sha1(), forHTTPHeaderField: "api-secret")
                    }
                    
                    // Create upload Task
                    let urlSessionUploadTask = URLSession.shared.uploadTask(with: request, from: dataToUploadAsJSON, completionHandler: { [weak self] data, response, error in
                        guard let self = self else {
                            completionHandler(data, .failed)
                            return
                        }
                        trace("in uploadDataAndGetResponse, finished upload", log: self.oslog, category: ConstantsLog.categoryNightscoutSyncManager, type: .debug)
                        
                        var dataAsString = "NO DATA RECEIVED"
                        if let data = data {
                            if let text = String(bytes: data, encoding: .utf8) {
                                dataAsString = text
                            }
                        }
                        
                        // will contain result of nightscount sync
                        var nightscoutResult = NightscoutResult.success(0)
                        
                        // before leaving the function, call completionhandler with result
                        // also trace either debug or error, depending on result
                        defer {
                            if path == self.nightscoutEntriesPath {
                                trace("iPhone Nightscout entries response: HTTP=%{public}@, bytes=%{public}@", log: self.oslog, category: ConstantsLog.categoryNightscoutSyncManager, type: .debug, (response as? HTTPURLResponse)?.statusCode.description ?? "none", (data?.count ?? 0).description)
                            } else if !nightscoutResult.successFull() {
                                trace("in uploadDataAndGetResponse, data received = %{public}@", log: self.oslog, category: ConstantsLog.categoryNightscoutSyncManager, type: .error, dataAsString)
                                
                            } else {
                                // add data received in debug level
                                trace("in uploadDataAndGetResponse, data received = %{public}@", log: self.oslog, category: ConstantsLog.categoryNightscoutSyncManager, type: .debug, dataAsString)
                            }
                            
                            completionHandler(data, nightscoutResult)
                        }
                        
                        // error cases
                        if let error = error {
                            let diagnostic = error as NSError
                            trace("in uploadDataAndGetResponse, failed to upload, error = %{public}@ code=%{public}@", log: self.oslog, category: ConstantsLog.categoryNightscoutSyncManager, type: .error, troubleshooting: .detailed(.integration(name: .nightscout, activity: .failed)), diagnostic.domain, diagnostic.code.description)
                            
                            nightscoutResult = NightscoutResult.failed
                            
                            return
                        }
                        
                        // check that response is HTTPURLResponse and error code between 200 and 299
                        if let response = response as? HTTPURLResponse {
                            guard (200 ... 299).contains(response.statusCode) else {
                                // if the statuscode = 500 and if data has error code 66 then consider this as successful
                                // it seems to happen sometimes that an attempt is made to re-upload readings that were already uploaded (meaning with same id). That gives error 66
                                // in that case consider the upload as successful
                                if response.statusCode == 500 {
                                    do {
                                        if let data = data, let json = try JSONSerialization.jsonObject(with: data, options: []) as? [String: Any] {
                                            // try to read description
                                            if let description = json["description"] as? [String: Any] {
                                                // try to read the code
                                                if let code = description["code"] as? Int {
                                                    if code == 66 {
                                                        trace("in uploadDataAndGetResponse, found code = 66, considering the upload as successful", log: self.oslog, category: ConstantsLog.categoryNightscoutSyncManager, type: .error)
                                                        
                                                        self.markNightscoutConnectionSucceeded()
                                                        nightscoutResult = NightscoutResult.success(0)
                                                        
                                                        return
                                                    }
                                                }
                                            }
                                        }
                                        
                                    } catch {
                                        // json decode fails, upload will be considered as failed
                                        nightscoutResult = NightscoutResult.failed
                                        return
                                    }
                                }
                                
                                trace("in uploadDataAndGetResponse, failed to upload, statuscode = %{public}@", log: self.oslog, category: ConstantsLog.categoryNightscoutSyncManager, type: .error, troubleshooting: .detailed(.integration(name: .nightscout, activity: .failed)), response.statusCode.description)
                                
                                nightscoutResult = [400, 413, 422].contains(response.statusCode) ? .refused : .failed
                                
                                return
                            }
                        } else {
                            trace("in uploadDataAndGetResponse, response is not HTTPURLResponse", log: self.oslog, category: ConstantsLog.categoryNightscoutSyncManager, type: .error)
                            
                            nightscoutResult = NightscoutResult.failed
                            
                            return
                        }
                        
                        // successful cases
                        self.markNightscoutConnectionSucceeded()
                        nightscoutResult = NightscoutResult.success(0)
                    })
                    
                    trace("in uploadDataAndGetResponse, calling urlSessionUploadTask.resume", log: oslog, category: ConstantsLog.categoryNightscoutSyncManager, type: .debug)
                    urlSessionUploadTask.resume()
                    
                } else {
                    // case where url is nil, which should normally not happen
                    completionHandler(nil, NightscoutResult.failed)
                }
                
            } else {
                // case where nightscoutURL is nil, which should normally not happen because nightscoutURL was checked before calling this function
                completionHandler(nil, NightscoutResult.failed)
            }
            
        } catch {
            trace("in uploadDataAndGetResponse, error : %{public}@", log: oslog, category: ConstantsLog.categoryNightscoutSyncManager, type: .info, error.localizedDescription)
            
            completionHandler(nil, NightscoutResult.failed)
        }
    }

    /// Stores the time of the last confirmed Nightscout server response. The
    /// Settings UI uses this same timestamp for the connection indicator, so
    /// master-mode uploads/downloads should update it just like follower-mode
    /// downloads and the manual Test Connection action do.
    private func markNightscoutConnectionSucceeded() {
        UserDefaults.standard.timeStampOfLastFollowerConnection = Date()
    }
    
    /// Upload treatments to nightscout, receives the JSON response with the asigned id's and sets the id's in Coredata.
    /// - parameters:
    ///     - completionHandler : to be called after completion, takes NightscoutResult as argument
    ///     - treatmentsToUpload : Treatments to upload
    private func uploadTreatmentsToNightscout(treatmentsToUpload: [TreatmentEntry], completionHandler: @escaping (_ nightscoutResult: NightscoutResult) -> Void) {
        guard treatmentsToUpload.count > 0 else {
            trace("in uploadTreatmentsToNightscout, no treatments to upload", log: oslog, category: ConstantsLog.categoryNightscoutSyncManager, type: .debug)
            
            completionHandler(NightscoutResult.success(0))
            
            return
        }
        
        trace("in uploadTreatmentsToNightscout, number of treatments to upload : %{public}@", log: oslog, category: ConstantsLog.categoryNightscoutSyncManager, type: .debug, treatmentsToUpload.count.description)
        
        // map treatments to dictionaryRepresentation
        let dateFormatter = Date.ISODateFormatter()
        let treatmentsDictionaryRepresentation = treatmentsToUpload.map { $0.dictionaryRepresentationForNightscoutUpload(reuseDateFormatter: dateFormatter) }
        let sourceURL = UserDefaults.standard.nightscoutUrl
        let sourcePort = UserDefaults.standard.nightscoutPort
        
        // The responsedata will contain, in serialized json, the treatments ids assigned by the server.
        uploadDataAndGetResponse(dataToUpload: treatmentsDictionaryRepresentation, httpMethod: nil, path: nightscoutTreatmentPath) { (responseData: Data?, result: NightscoutResult) in
            
            // if result of uploadDataAndGetResponse is not success then just return the result without further processing
            guard result.successFull() else {
                completionHandler(result)
                return
            }
            
            do {
                guard let responseData = responseData else {
                    trace("in uploadTreatmentsToNightscout, responseData is nil", log: self.oslog, category: ConstantsLog.categoryNightscoutSyncManager, type: .info)
                    
                    completionHandler(NightscoutResult.failed)
                    
                    return
                }
                
                // Try to serialize the data
                if let treatmentNSresponses = try TreatmentNSResponse.arrayFromData(responseData) {
                    // run in main thread because TreatmenEntry instances are craeted or updated
                    self.coreDataManager.mainManagedObjectContext.performAndWait {
                        guard UserDefaults.standard.nightscoutUrl == sourceURL, UserDefaults.standard.nightscoutPort == sourcePort else {
                            completionHandler(.failed)
                            return
                        }
                        let amount = self.acknowledgeUploadedTreatments(treatmentsToUpload, responses: treatmentNSresponses).count
                        
                        trace("in uploadTreatmentsToNightscout, %{public}@ treatmentEntries uploaded", log: self.oslog, category: ConstantsLog.categoryNightscoutSyncManager, type: .debug, amount.description)
                        
                        self.coreDataManager.saveChanges()
                        
                        // there's no treatmententries locally created or changed, so the amount in the result is 0
                        completionHandler(NightscoutResult.success(0))
                    }
                    
                } else {
                    if let responseDataAsString = String(bytes: responseData, encoding: .utf8) {
                        trace("in uploadTreatmentsToNightscout, JSON serialization failed. responseData = %{public}@", log: self.oslog, category: ConstantsLog.categoryNightscoutSyncManager, type: .info, responseDataAsString)
                    }
                    
                    // json serialization failed, so call completionhandler with success = false
                    completionHandler(.failed)
                }
                
            } catch {
                trace("in uploadTreatmentsToNightscout, error at JSONSerialization : %{public}@", log: self.oslog, category: ConstantsLog.categoryNightscoutSyncManager, type: .error, error.localizedDescription)
                
                completionHandler(.failed)
            }
        }
    }
    
    /// upload latest calibrations to nightscout
    /// - parameters:
    private func uploadCalibrationsToNightscout() {
        // get the calibrations from the last maxDaysToUpload days
        let calibrations = calibrationsAccessor.getLatestCalibrations(howManyDays: Int(ConstantsNightscout.maxBgReadingsDaysToUpload.days), forSensor: nil)
        
        var calibrationsToUpload: [Calibration] = []
        if let timeStampLatestNightscoutUploadedCalibration = UserDefaults.standard.timeStampLatestNightscoutUploadedCalibration {
            // select calibrations that are more recent than the latest uploaded calibration
            calibrationsToUpload = calibrations.filter { $0.timeStamp > timeStampLatestNightscoutUploadedCalibration }
        } else {
            // or all calibrations if there is no previously uploaded calibration
            calibrationsToUpload = calibrations
        }
        
        if calibrationsToUpload.count > 0 {
            trace("in uploadCalibrationsToNightscout, number of calibrations to upload : %{public}@", log: oslog, category: ConstantsLog.categoryNightscoutSyncManager, type: .info, calibrationsToUpload.count.description)
            
            // map calibrations to dictionaryRepresentation
            // 2 records are uploaded to nightscout for each calibration: a cal record and a mbg record
            let calibrationsDictionaryRepresentation = calibrationsToUpload.map { $0.dictionaryRepresentationForCalRecordNightscoutUpload } + calibrationsToUpload.map { $0.dictionaryRepresentationForMbgRecordNightscoutUpload }
            
            // store the timestamp of the last calibration to upload, here in the main thread, because we use a Calibration for it, which is retrieved in the main mangedObjectContext
            let timeStampLastCalibrationToUpload = calibrationsToUpload.first?.timeStamp
            
            uploadData(dataToUpload: calibrationsDictionaryRepresentation, httpMethod: nil, path: nightscoutEntriesPath, completionHandler: {
                // change timeStampLatestNightscoutUploadedCalibration
                if let timeStampLastCalibrationToUpload = timeStampLastCalibrationToUpload {
                    trace("in uploadCalibrationsToNightscout, upload succeeded, setting timeStampLatestNightscoutUploadedCalibration to %{public}@", log: self.oslog, category: ConstantsLog.categoryNightscoutSyncManager, type: .info, timeStampLastCalibrationToUpload.description(with: .current))
                    
                    UserDefaults.standard.timeStampLatestNightscoutUploadedCalibration = timeStampLastCalibrationToUpload
                }
            })
            
        } else {
            trace("in uploadCalibrationsToNightscout, no calibrations to upload", log: oslog, category: ConstantsLog.categoryNightscoutSyncManager, type: .info)
        }
    }
    
    // MARK: - - update Nightscout
    
    /// update one single treatment to nightscout
    /// - parameters:
    ///     - completionHandler : to be called after completion, takes NightscoutResult as argument
    ///     - treatmentToUpdate : Treatment to update
    private func updateTreatmentToNightscout(treatmentToUpdate: TreatmentEntry, completionHandler: @escaping (_ nightscoutResult: NightscoutResult) -> Void) {
        trace("in updateTreatmentsToNightscout", log: oslog, category: ConstantsLog.categoryNightscoutSyncManager, type: .info)
        
        // treatmentToUpdate as dictionary
        var treatmentToUploadToNightscoutAsDictionary = treatmentToUpdate.dictionaryRepresentationForNightscoutUpload()
        
        // check if there's other treatmenentries that have the same id and if yes add them to treatmentToUploadToNightscout
        // filter on items that have treatmentdeleted to false
        // in case the treatmentToUpdate would not yet have been uploaded to NS, then the id will be an empty string and split will return a zero length array. Check that first
        var otherTreatmentEntries: [TreatmentEntry] = []
        let treatmentToUpdateIdSplitted = treatmentToUpdate.id.split(separator: "-")
        if treatmentToUpdateIdSplitted.count > 0 {
            otherTreatmentEntries = treatmentEntryAccessor.getTreatments(thatContainId: String(treatmentToUpdateIdSplitted[0])).filter { treatment in !treatment.treatmentdeleted && treatment.canSyncWithNightscout }
        }
        
        // iterate through otherTreatmentEntries with the same starting id (ie id that starts with same string ad treatment to delete)
        for otherTreatmentEntry in otherTreatmentEntries {
            // no need to add treatmentToUpdate. This is also in the list otherTreatmentEntries
            if otherTreatmentEntry.id != treatmentToUpdate.id {
                switch otherTreatmentEntry.treatmentType {
                case .Insulin:
                    treatmentToUploadToNightscoutAsDictionary["insulin"] = otherTreatmentEntry.value
                    if treatmentToUploadToNightscoutAsDictionary["notes"] == nil {
                        treatmentToUploadToNightscoutAsDictionary["notes"] = otherTreatmentEntry.notesForNightscoutSync
                    }
                case .Carbs:
                    treatmentToUploadToNightscoutAsDictionary["carbs"] = otherTreatmentEntry.value
                case .Exercise:
                    treatmentToUploadToNightscoutAsDictionary["duration"] = otherTreatmentEntry.value
                case .BgCheck:
                    treatmentToUploadToNightscoutAsDictionary["glucose"] = otherTreatmentEntry.value
                    treatmentToUploadToNightscoutAsDictionary["units"] = ConstantsNightscout.mgDlNightscoutUnitString
                    treatmentToUploadToNightscoutAsDictionary["glucoseType"] = "Finger" + String(!UserDefaults.standard.bloodGlucoseUnitIsMgDl ? ": " + otherTreatmentEntry.value.mgDlToMmolAndToString(mgDl: UserDefaults.standard.bloodGlucoseUnitIsMgDl) + " " + Texts_Common.mmol : "")
                default:
                    break
                }
            }
        }
        
        uploadDataAndGetResponse(dataToUpload: treatmentToUploadToNightscoutAsDictionary, httpMethod: "PUT", path: nightscoutTreatmentPath) { (_: Data?, nightscoutResult: NightscoutResult) in
            self.coreDataManager.mainManagedObjectContext.performAndWait {
                if nightscoutResult.successFull() {
                    treatmentToUpdate.uploaded = true
                    self.coreDataManager.saveChanges()
                }
            }
            completionHandler(nightscoutResult)
        }
    }
    
    // MARK: - - delete from Nightscout
    
    /// delete one single treatment at nightscout
    /// - parameters:
    ///     - completionHandler : to be called after completion, takes NightscoutResult as argument
    ///     - treatmentToDelete : Treatment to delete
    private func deleteTreatmentAtNightscout(treatmentToDelete: TreatmentEntry, completionHandler: @escaping (_ nightscoutResult: NightscoutResult) -> Void) {
        trace("in deleteTreatmentAtNightscout", log: oslog, category: ConstantsLog.categoryNightscoutSyncManager, type: .info)
        
        // before deleting, check first if there's treatmenentries that have the same id (id sthat starts with same string) and if yes add them to treatmentToUploadToNightscout
        // filter on items that have treatmentdeleted to false (except if treatmentToDelete)
        // check if there's other treatmenentries that have the same id and if yes add them to treatmentToUploadToNightscout
        // filter on items that have treatmentdeleted to false
        var otherTreatmentEntries: [TreatmentEntry] = []
        let treatmentToDeleteIdSplitted = treatmentToDelete.id.split(separator: "-")
        if treatmentToDeleteIdSplitted.count > 0 {
            otherTreatmentEntries = treatmentEntryAccessor.getTreatments(thatContainId: String(treatmentToDeleteIdSplitted[0])).filter { treatment in treatment.canSyncWithNightscout && (!treatment.treatmentdeleted || treatment.id == treatmentToDelete.id) }
        }
        
        // if otherTreatmentEntries size > 1, then the treatmentToDelete will not be deleted, but an update will be sent to Nightscout, with the other treatments with same starting id, in this update, and wihtout the treatment to be deleted
        // as a result, the treatmentToDelete will be deleted at Nightscout
        if otherTreatmentEntries.count > 1 {
            // so we won't send a delete, but an update with other (remaining) entries in it
            // this will represent the update as dictionary
            var treatmentToUpdateAsDictionary: [String: Any]?
            
            // iterate through otherTreatmentEntries with the same starting id (ie id that starts with same string as treatment to delete)
            for otherTreatmentEntry in otherTreatmentEntries {
                // no need to add treatmentToDelete.
                if otherTreatmentEntry.id != treatmentToDelete.id {
                    // Add another treatment entry when one already exists. Otherwise create it.
                    if treatmentToUpdateAsDictionary != nil {
                        treatmentToUpdateAsDictionary?[otherTreatmentEntry.treatmentType.nightscoutFieldname()] = otherTreatmentEntry.value
                        if otherTreatmentEntry.treatmentType == .Insulin, treatmentToUpdateAsDictionary?["notes"] == nil {
                            treatmentToUpdateAsDictionary?["notes"] = otherTreatmentEntry.notesForNightscoutSync
                        }
                    } else {
                        treatmentToUpdateAsDictionary = otherTreatmentEntry.dictionaryRepresentationForNightscoutUpload()
                    }
                }
            }
            
            // send update to NS
            if let treatmentToUpdateAsDictionary = treatmentToUpdateAsDictionary {
                uploadDataAndGetResponse(dataToUpload: treatmentToUpdateAsDictionary, httpMethod: "PUT", path: nightscoutTreatmentPath) { (_: Data?, nightscoutResult: NightscoutResult) in
                    self.coreDataManager.mainManagedObjectContext.performAndWait {
                        if nightscoutResult.successFull() {
                            treatmentToDelete.uploaded = true
                            self.coreDataManager.saveChanges()
                        }
                    }
                    completionHandler(nightscoutResult)
                }
                return
            }
        }
        
        // there's no other treatmentEntries with the same id, so it's ok to delete it
        
        // check that id exists, if not then it's never been uploaded, and so makes no sense to delete
        guard treatmentToDelete.id != TreatmentEntry.EmptyId && treatmentToDelete.id.count > 0 else {
            completionHandler(.success(0))
            return
        }
        
        performHTTPRequest(path: nightscoutTreatmentPath + "/" + treatmentToDelete.id.split(separator: "-")[0], queries: [], httpMethod: "DELETE", completionHandler: { (_: Data?, nightscoutResult: NightscoutResult) in
            self.coreDataManager.mainManagedObjectContext.performAndWait {
                if nightscoutResult.successFull() {
                    treatmentToDelete.uploaded = true
                    self.coreDataManager.saveChanges()
                }
            }
            completionHandler(nightscoutResult)
        })
    }
    
    // MARK: - private helper functions
    
    private func testNightscoutCredentials(_ completion: @escaping (_ success: Bool, _ error: Error?) -> Void) {
        // don't run the test if one of the authentication methods is missing. This can happen because the user has input the URL but hasn't added auth yet.
        if UserDefaults.standard.nightscoutAPIKey == nil && UserDefaults.standard.nightscoutToken == nil {
            return
        }
        
        Task { [weak self] in
            guard let self = self else {
                completion(false, NSError(domain: "", code: -999, userInfo: [NSLocalizedDescriptionKey: "NightscoutSyncManager deallocated"]))
                return
            }
            do {
                _ = try await self.nightscoutRequest(
                    path: self.nightscoutAuthTestPath,
                    httpMethod: "GET",
                    responseType: Data.self
                )
                completion(true, nil)
            } catch {
                completion(false, error)
            }
        }
    }
    
    /// Verifies for each treatmentEntriy, that is already uploaded, if any of the attributes has different values and if yes updates the TreatmentEntry locally
    /// - parameters:
    ///     - forTreatmentEntries : treatmentEntries to check if they have new values
    ///     - inTreatmentNSResponses : responses downloaded from NS, in which to search for the treatmentEntries
    /// - returns:amount of locally updated treatmentEntries
    ///
    /// - !! does not save to coredata
    private func checkIfChangedAtNightscout(forTreatmentEntries treatmentEntries: [TreatmentEntry], inTreatmentNSResponses treatmentNSResponses: [TreatmentNSResponse]) -> Int {
        // used to trace how many new treatmenEntries are locally updated
        var amountOfUpdatedTreatmentEntries = 0
        
        // iterate through treatmentEntries
        for treatmentEntry in treatmentEntries {
            // only handle treatmentEntries that are already uploaded
            if treatmentEntry.uploaded && treatmentEntry.id != TreatmentEntry.EmptyId {
                for treatmentNSResponse in treatmentNSResponses {
                    // iterate through treatmentEntries
                    // find matching id
                    if treatmentNSResponse.id == treatmentEntry.id {
                        var treatmentUpdated = false
                        
                        if treatmentEntry.treatmentdeleted {
                            treatmentUpdated = true
                            treatmentEntry.treatmentdeleted = false
                        }

                        // check value, type and date. If NS has any difference, then update locally
                        
                        if treatmentNSResponse.value != treatmentEntry.value {
                            treatmentUpdated = true
                            treatmentEntry.value = treatmentNSResponse.value
                        }

                        if (treatmentNSResponse.valueSecondary ?? 0) != treatmentEntry.valueSecondary {
                            treatmentUpdated = true
                            treatmentEntry.valueSecondary = treatmentNSResponse.valueSecondary ?? 0
                        }
                        
                        if treatmentNSResponse.eventType != treatmentEntry.treatmentType {
                            treatmentUpdated = true
                            treatmentEntry.treatmentType = treatmentNSResponse.eventType
                        }
                        
                        if treatmentNSResponse.createdAt.toMillisecondsAsInt64() != treatmentEntry.date.toMillisecondsAsInt64() {
                            treatmentUpdated = true
                            treatmentEntry.date = treatmentNSResponse.createdAt
                        }

                        if treatmentNSResponse.enteredBy != treatmentEntry.enteredBy {
                            treatmentUpdated = true
                            treatmentEntry.enteredBy = treatmentNSResponse.enteredBy
                        }

                        if treatmentNSResponse.notes != treatmentEntry.notesForNightscoutSync {
                            treatmentUpdated = true
                            treatmentEntry.notes = treatmentNSResponse.notes
                        }
                        
                        if treatmentUpdated {
                            amountOfUpdatedTreatmentEntries = amountOfUpdatedTreatmentEntries + 1
                            trace("in checkIfChangedAtNightscout, localupdate done for treatment with date %{public}@", log: oslog, category: ConstantsLog.categoryNightscoutSyncManager, type: .debug, treatmentNSResponse.createdAt.toStringForTrace(timeStyle: .long, dateStyle: .long))
                        }
                        
                        break
                    }
                }
            }
        }
        
        return amountOfUpdatedTreatmentEntries
    }
    
    /// Assigns each Nightscout response ID to at most one local treatment, without saving.
    func acknowledgeUploadedTreatments(_ treatments: [TreatmentEntry], responses: [TreatmentNSResponse], excluding knownIDs: Set<String> = []) -> Set<String> {
        let liveTreatments = treatments.filter { $0.managedObjectContext != nil && !$0.isDeleted }
        var claimedIDs = knownIDs.union(liveTreatments.map(\.id))
        var acknowledgedIDs = Set<String>()
        for treatment in liveTreatments where !treatment.uploaded && treatment.id == TreatmentEntry.EmptyId {
            guard let response = responses.first(where: { response in
                guard !claimedIDs.contains(response.id) else { return false }
                if treatment.penDoseIdentifier != nil || treatment.meterReadingIdentifier != nil {
                    guard response.enteredBy == treatment.enteredBy else { return false }
                }
                return response.matchesTreatmentEntry(treatment)
            }) else {
                continue
            }

            // A deletion made during the upload still needs the server ID for its DELETE request.
            treatment.uploaded = !treatment.treatmentdeleted
            treatment.id = response.id
            claimedIDs.insert(response.id)
            acknowledgedIDs.insert(response.id)
        }
        return acknowledgedIDs
    }
    
    /// Resolves existing IDs off-main, then creates missing treatments on main without saving.
    /// The caller retains the existing save, upload acknowledgement and deletion reconciliation order.
    @MainActor func newTreatmentsIfRequired(
        treatmentNSResponses: [TreatmentNSResponse],
        sourceURL: String? = UserDefaults.standard.nightscoutUrl,
        sourcePort: Int = UserDefaults.standard.nightscoutPort,
        pendingDeviceUploads: [TreatmentEntry] = []
    ) async throws -> Int {
        let mainContext = coreDataManager.mainManagedObjectContext
        let context = coreDataManager.privateManagedObjectContext
        let downloadedIDs = treatmentNSResponses.map(\.id)
        let pendingTreatments = mainContext.insertedObjects.union(mainContext.updatedObjects)
            .union(mainContext.deletedObjects).compactMap { $0 as? TreatmentEntry }

        // This replaces one main-thread SQL lookup per downloaded treatment with one private
        // fetch for the response's IDs. Do not use treatmentsToSync as the existence set: it only
        // contains the latest 50 entries, while a download can contain hundreds of older entries.
        var existingIDs: [NSManagedObjectID: String]
        var revision: Int
        repeat {
            try Task.checkCancellation()
            revision = treatmentImportRevision
            existingIDs = try await context.perform {
                let request: NSFetchRequest<TreatmentEntry> = TreatmentEntry.fetchRequest()
                request.predicate = NSPredicate(format: "id IN %@", downloadedIDs)
                request.returnsObjectsAsFaults = false
                let treatments = try context.fetch(request)
                // Return values and object IDs only. Include soft-deleted entries, as the previous
                // existence check did, and include pending parent changes before its asynchronous save.
                return Dictionary(uniqueKeysWithValues: treatments.map { ($0.objectID, $0.id) })
            }
            // Awaiting the store allows another response to insert and save on main. Its save
            // can clear insertedObjects before this response resumes, so the pending-object
            // overlay alone is insufficient. Refresh only a lookup made stale by that insertion.
        } while revision != treatmentImportRevision
        try Task.checkCancellation()
        // The HTTP request and the private lookup both yield. Reject a response from an old
        // source before creating anything or continuing with acknowledgements and deletions.
        guard UserDefaults.standard.nightscoutUrl == sourceURL,
              UserDefaults.standard.nightscoutPort == sourcePort,
              UserDefaults.standard.dataFlowPolicy.importsTreatmentsFromNightscout else {
            throw CancellationError()
        }

        // A local insertion or ID edit may not have reached the parent yet. Overlay main's
        // pending objects after the fetch, including changes made while that fetch was waiting.
        let pending = Set(pendingTreatments).union(mainContext.insertedObjects.compactMap { $0 as? TreatmentEntry })
            .union(mainContext.updatedObjects.compactMap { $0 as? TreatmentEntry })
            .union(mainContext.deletedObjects.compactMap { $0 as? TreatmentEntry })
        for treatment in pending {
            existingIDs.removeValue(forKey: treatment.objectID)
            if treatment.managedObjectContext != nil, !treatment.isDeleted {
                existingIDs[treatment.objectID] = treatment.id
            }
        }
        var knownIDs = Set(existingIDs.values)
        // A retry can find the upload in the download before the original reply arrived.
        let acknowledgedIDs = acknowledgeUploadedTreatments(pendingDeviceUploads, responses: treatmentNSResponses, excluding: knownIDs)
        knownIDs.formUnion(acknowledgedIDs)
        var numberOfNewTreatments = 0
        for treatmentNSResponse in treatmentNSResponses {
            if !knownIDs.contains(treatmentNSResponse.id) {
                if treatmentNSResponse.asNewTreatmentEntry(nsManagedObjectContext: mainContext) != nil {
                    // The old fetch saw earlier insertions in this same pass. Preserve that
                    // behaviour for duplicate response IDs without performing another SQL query.
                    knownIDs.insert(treatmentNSResponse.id)
                    numberOfNewTreatments += 1
                    trace("in newTreatmentsIfRequired, new treatmentEntry created with id %{public}@ and date %{public}@", log: oslog, category: ConstantsLog.categoryNightscoutSyncManager, type: .debug, treatmentNSResponse.id, treatmentNSResponse.createdAt.toStringForTrace(timeStyle: .long, dateStyle: .long))
                }
            }
        }
        if numberOfNewTreatments > 0 || !acknowledgedIDs.isEmpty {
            treatmentImportRevision += 1
        }
        return numberOfNewTreatments
    }

    private func callMessageHandler(withCredentialVerificationResult success: Bool, error: Error?) {
        // define the title text
        var title = TextsNightscout.verificationSuccessfulAlertTitle
        if !success {
            title = TextsNightscout.verificationErrorAlertTitle
        }
        
        // define the message text
        var message = TextsNightscout.verificationSuccessfulAlertBody
        if !success {
            if let error = error {
                message = error.localizedDescription
            } else {
                message = "unknown error" // shouldn't happen
            }
        }
        
        // call messageHandler
        if let messageHandler = messageHandler {
            messageHandler(title, message)
        }
    }
    
    /// generic decoding function for all JSON struct types
    private func decode<T: Decodable>(_ type: T.Type, data: Data) throws -> T {
        guard let jsonDecoder = jsonDecoder else {
            throw NightscoutSyncError.decodingError
        }
        
        return try jsonDecoder.decode(T.self, from: data)
    }
}

// MARK: - NightscoutResult

/// nightscout result
private enum NightscoutResult: Equatable {
    /// successful up or download with NS, with amount of locally updated or downloaded treatments
    case success(Int)
    
    /// failed up or download with NS
    case failed
    
    /// NS works, but doesn't accept what was sent
    case refused
    
    func description() -> String {
        switch self {
        case .success(let amount):
            return "success - \(amount) treatment entries locally stored or updated"
            
        case .failed, .refused:
            return "failed"
        }
    }
    
    /// returns result as bool, allows to check if successful or not without looking at details
    func successFull() -> Bool {
        switch self {
        case .success:
            return true
        case .failed, .refused:
            return false
        }
    }
    
    func amountOfNewOrUpdatedTreatments() -> Int {
        switch self {
        case .failed, .refused:
            return 0
            
        case .success(let amount):
            return amount
        }
    }
}

// MARK: - NightscoutSyncError

/// error throwing types for the follower
private enum NightscoutSyncError: Error {
    case generalError
    case missingCredentials
    case urlError
    case decodingError
    case missingPayLoad
}

// MARK: CustomStringConvertible

/// make a custom description property to correctly log the error types
extension NightscoutSyncError: CustomStringConvertible {
    var description: String {
        switch self {
        case .generalError:
            return "General Error"
        case .missingCredentials:
            return "Missing Credentials"
        case .urlError:
            return "URL Error"
        case .decodingError:
            return "Error decoding JSON response"
        case .missingPayLoad:
            return "Either the user id or the authentication payload was missing or invalid"
        }
    }
}
