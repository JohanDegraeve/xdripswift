//
//  DirectWatchCollector.swift
//  xDrip4iOS Watch app
//
//  Created by Paul Plant on 12/10/26.
//  Copyright © 2026 Johan Degraeve. All rights reserved.
//

import Foundation
import Combine
import UserNotifications
import WatchConnectivity
import WatchKit

struct DirectWatchConnectionDetail {
    let title: String
    let value: String
}

struct DirectWatchDisplaySettings {
    let sensorStartDate: Date
    let isMgDl: Bool
    let low: Double
    let high: Double
}

/// Synchronous services used by the configured Watch radio on the main actor.
@MainActor protocol DirectWatchConfiguredRadioDelegate: AnyObject {
    var radioConfiguration: DirectWatchConfiguredSetup? { get }
    var collectionIsEnabled: Bool { get }
    var isPaused: Bool { get }
    var storageFailed: Bool { get }
    var status: String { get }

    func setConfiguredRadioStatus(_ status: String)
    func recordConfiguredConnection(at date: Date)
    func start()
    func save() -> Bool
    func log(_ message: String)
    func sync()
    @discardableResult func acceptConfiguredReading(_ reading: DirectWatchBgReading) -> Bool
    func configuredBackfillContext(for sensorSessionID: String) -> (startedAt: Date, readingTimes: [Date])?
}

/// Native state stored alongside the configured binding across Watch launches.
struct DirectWatchConfiguredRadioRecovery {
    var peripheralID: UUID?
    var connectionRequestedAt: Date?
    var lastCycleCompletedAt: Date?
    var delayOptionUnavailable = false
}

@MainActor protocol DirectWatchConfiguredRadio: AnyObject {
    var recovery: DirectWatchConfiguredRadioRecovery { get set }
    var recoveryDiagnostics: String { get }
    var connectionDetails: [DirectWatchConnectionDetail] { get }
    var displaySettings: DirectWatchDisplaySettings? { get }
    var backgroundReadFinished: Bool { get }
    var uploadServices: [DirectWatchUploadService] { get }

    func attach(to delegate: any DirectWatchConfiguredRadioDelegate)
    func decodeConfiguration(_ data: Data) -> DirectWatchConfiguredSetup?
    func isValidConfiguration(_ configuration: DirectWatchConfiguredSetup) -> Bool
    func setupEffects(_ previous: DirectWatchConfiguredSetup?, _ next: DirectWatchConfiguredSetup?)
        -> (restartBluetooth: Bool, credentialsChanged: Bool)
    func setupDiagnostics(for configuration: DirectWatchConfiguredSetup?) -> String
    func alertSettings(for configuration: DirectWatchConfiguredSetup) -> DirectWatchMessages.GrantRequest.Settings.Alerts
    func updateCredentials(for configuration: DirectWatchConfiguredSetup?)
    func applyConfiguration()
    func forgetSavedPeripheral()
    func clearLastCompletedCycle()
    func restoreInactiveConnection()
    func start()
    func stop()
    func foreground()
    func background()
    func connect()
    func stopScanning()
    func resetBluetoothConnection() -> Bool
}

@MainActor protocol DirectWatchSingleLinkRadio: AnyObject {
    var deviceID: String { get }
    var sensorStartDate: Date { get }
    var physicalSensorSessionId: String { get }
    var uploadServices: Set<DirectWatchUploadService> { get }
    var connection: DirectWatchSingleLinkConnection { get }
    var onConnectionChange: ((DirectWatchSingleLinkConnection.State) -> Void)? { get set }
    var canReset: Bool { get }
    /// False while something that it needs can't be read, so that it has to be tried again.
    func start() -> Bool
    func resume(peripheralID: UUID?) -> Bool
    func setBackfillStart(_ startedAt: Date)
    func readCurrentPeripheralID(_ receive: @escaping @MainActor (UUID) -> Void)
    func handleBluetoothWake(isCurrent: () -> Bool, log: (String) -> Void) async
    func retryStalledReconnect(peripheralID: UUID) async -> Bool
    func prepareForReset() async -> Bool
    func startAfterReset() -> Bool
    func releaseForHandoff(recordStoppedPeripheral: (UUID, DirectWatchStoppedPeripheralEvidence) -> Void) async -> Data?
    func stopForRevocation() async
}

extension DirectWatchSingleLinkRadio {
    func setBackfillStart(_ startedAt: Date) {}
}

@MainActor protocol DirectWatchSingleLinkRadioFactory {
    static var restartRecordFileName: String { get }

    static func isValidAdoption(_ adoption: Data, for binding: DirectWatchPolicyControls.Binding) -> Bool
    /// Validate and prepare the radio without starting Bluetooth.
    static func prepare(
        for binding: DirectWatchPolicyControls.Binding, adoption: Data,
        log: @escaping @MainActor @Sendable (String) -> Void,
        onSample: @escaping (any DirectWatchSingleLinkRadio, DirectWatchBgReading) -> Void
    ) -> (any DirectWatchSingleLinkRadio)?
    static func matchesStoppedPeripheral(
        _ evidence: DirectWatchStoppedPeripheralEvidence, adoption: Data, for binding: DirectWatchPolicyControls.Binding
    ) -> Bool
    static func releaseAfterRestart(
        adoption: Data, for binding: DirectWatchPolicyControls.Binding, peripheralID: UUID, evidence: DirectWatchStoppedPeripheralEvidence
    ) async -> Data?
}

/// Collects native readings on the Watch and retains them until the phone acknowledges them.
/// Radio effects and collector state are handled on the main actor.
/// Owns the Watch reading archive, alerts, uploads and iPhone acknowledgement queue.
///
/// Dexcom can start or pause its own Bluetooth slot locally. Libre 2 EU and
/// Libre 3 start after the current collector has released the sensor and a
/// matching grant has been saved. Both paths commit readings through the same
/// archive before sending them to the iPhone or evaluating Watch alerts.
@MainActor final class DirectWatchCollector: NSObject, ObservableObject, DirectWatchConfiguredRadioDelegate {
    struct CollectionFeedback: Equatable {
        let id = UUID()
        let symbol: String
        let accessibilityLabel: String
        let drawsOuterRing: Bool
    }
    @Published private(set) var status = TextsDirectWatch.collectionOff
    @Published private(set) var readings: [DirectWatchBgReading] = []
    @Published private(set) var collectionSessions: [DirectWatchCollectionSession] = []
    @Published private(set) var pendingCount = 0
    @Published private(set) var lastConnectedAt: Date?
    @Published private(set) var phoneBLECollectionPaused = false
    @Published private var confirmedStandbyGeneration = UserDefaults.standard
        .string(forKey: ConstantsDirectWatch.confirmedLibreStandbyKey).flatMap(UUID.init(uuidString:))
    @Published private(set) var collectionControl: DirectWatchCollectionControl?
    @Published private(set) var collectionFeedback: CollectionFeedback?
    // A local Watch choice, independent of phone configuration and collection pause/resume.
    // A missing key defaults to false, including upgrades from the automatic alert.
    @Published private(set) var missedReadingNotificationsEnabled = UserDefaults.standard.bool(forKey: ConstantsDirectWatch.missedReadingNotificationsKey)
    private var missedReadingNotificationsTurnedOnAt: Date?
    @Published private(set) var urgentLowNotificationsEnabled = UserDefaults.standard.bool(forKey: ConstantsDirectWatch.urgentLowNotificationsKey)
    @Published private(set) var lowNotificationsEnabled = UserDefaults.standard.bool(forKey: ConstantsDirectWatch.lowNotificationsKey)
    let uploadCoordinator: DirectWatchUploadCoordinator
    /// Takes a Libre 2 sensor over while the iPhone cannot collect. Separate from a manual handoff.
    let autoHandoff: DirectWatchAutoHandoffController
    private var isInForeground = false
    private var sensorFinder: DirectWatchSensorFinder?
    /// The sensor this opening of the app already looked for.
    private var searchedGeneration: UUID?
    private var meetingRetry: Task<Void, Never>?
    /// Why the iPhone didn't let go of the sensor.
    @Published private(set) var meetingRefusal: DirectWatchAutoHandoff.MeetingRefusal?
    private var hasAskedPhoneToLetGo = false
    private var lastPhoneContactAt = UserDefaults.standard.object(forKey: ConstantsDirectWatch.lastPhoneContactKey) as? Date
    private var lastPublishedControlID: String?

    var isPaused: Bool {
        isConfigured && collectionControl?.connection == connectionIdentity && collectionControl?.isPaused == true
    }
    var collectionResumedAt: Date? { collectionControl?.resumedAt(for: connectionIdentity) }
    // Configured means a binding exists. Enabled additionally requires an available sensor
    // configuration and an unpaused local choice. Keep those states separate during suspension.
    private var configuredRadioIsAvailable: Bool { hasConfiguredRadio && !singleLinkBlocksConfiguredRadio }
    var collectionIsEnabled: Bool {
        DirectWatchPolicyControls.canCollect(configured: isConfigured, available: configuredRadioIsAvailable, paused: isPaused)
    }
    var watchActions: DirectWatchPolicyControls.ActionAvailability {
        DirectWatchPolicyControls.watchActions(configured: isConfigured, available: configuredRadioIsAvailable, paused: isPaused,
                                               binding: connectionIdentity, storageFailed: storageFailed)
    }
    var collectionAllowsCloudUpload: Bool { collectionIsEnabled && !storageFailed }
    var supportedUploadServices: [DirectWatchUploadService] { configuredRadio.uploadServices }
    private var stagingUploadServices: Set<DirectWatchUploadService> {
        if let activeSingleLink {
            guard activeSingleLink.alerts != nil, uploadCoordinator.cloudUploadEnabled,
                  let revision = activeSingleLink.settings?.revision else { return [] }
            return activeSingleLink.radio.uploadServices.intersection(uploadCoordinator.singleLinkReadyServices(revision: revision))
        }
        if canUseAutoHandoff, let revision = autoHandoff.saved?.uploadRevision {
            guard uploadCoordinator.cloudUploadEnabled else { return [] }
            return DirectWatchLibre2Profile.uploadServices.intersection(uploadCoordinator.singleLinkReadyServices(revision: revision))
        }
        return uploadCoordinator.cloudUploadEnabled ? Set(supportedUploadServices) : []
    }

    private func mayDeliverUpload(to service: DirectWatchUploadService) -> Bool {
        (collectionAllowsCloudUpload || activeSingleLink != nil || (canUseAutoHandoff && autoHandoff.saved?.uploadRevision != nil))
            && stagingUploadServices.contains(service)
    }

    private var returnedUploadGrantID: DirectWatchPolicyControls.Grant.ID? {
        guard !storageFailed, !retiringSingleLinkGrant, case .watch(let id, .returned)? = watchGrant,
              DirectWatchSingleLinkPolicy.hasReadyStandby(watchStandby, for: id) else { return nil }
        return id
    }

    private func returnedReadingIDs(
        for id: DirectWatchPolicyControls.Grant.ID, revision: Double, ownership: KeyPath<DirectWatchBgReading, Bool?>
    ) -> Set<String>? {
        guard !isConfigured, configuration == nil, returnedUploadGrantID == id,
              configurationRevision == revision, uploadCoordinator.allowsReturnedUpload(at: revision) else { return nil }
        return Set(readings.lazy.filter { $0.collectionSessionId == id.generation && $0[keyPath: ownership] == true }.map(\.id))
    }

    var activeSingleLinkSensorStartDate: Date? { activeSingleLink?.radio.sensorStartDate ?? autoHandoff.profile?.sensorStartDate }
    var activeLibreCollectionID: UUID? { activeSingleLink?.id.generation ?? autoHandoff.collectingEpisode }

    var activePhysicalSensorSessionId: String? {
        if let activeSingleLink { return activeSingleLink.radio.physicalSensorSessionId }
        // Also while the iPhone collects, so that the screens show the readings of both devices.
        if let profile = autoHandoff.profile { return profile.physicalSensorSessionId }
        guard isConfigured, let configuration, let sensorSessionBinding,
              sensorSessionBinding.matches(configuration) else { return nil }
        return sensorSessionBinding.physicalSensorSessionId
    }

    /// After the clock was set back, earlier readings have a later time than the current one.
    func latestMeasurement(at now: Date) -> Date {
        let latest = now.addingTimeInterval(60)
        guard autoHandoff.collectingEpisode != nil, let prefix = autoHandoff.profile?.readingIDPrefix,
              let reading = DirectWatchAutoHandoff.latestLiveReading(in: readings, prefix: prefix) else { return latest }
        return min(latest, reading.timeStamp)
    }

    func currentReadings(at now: Date = .now) -> LazyFilterSequence<[DirectWatchBgReading]> {
        let sessionId = activePhysicalSensorSessionId
        let latestMeasurement = latestMeasurement(at: now)
        return readings.lazy.filter { $0.physicalSensorSessionId == sessionId && $0.timeStamp <= latestMeasurement }
    }

    var latestReadingAt: Date? { currentReadings().first?.timeStamp }

    struct SingleLinkConnectionStatus {
        let link: DirectWatchSingleLinkConnection
        let latestReadingAt: Date?
        let uploadServices: [DirectWatchUploadService]
        let collectionAllowsUpload: Bool

        func readingStatus(at now: Date) -> DirectWatchReadingStatus {
            DirectWatchReadingStatus(singleLinkConnection: link, latestReadingAt: latestReadingAt, now: now)
        }
    }

    var showsCollectionView: Bool { hasConfiguredRadio || showsLibreConnection || showsAutoHandoff }
    var showsAutoHandoff: Bool { autoHandoff.isEnabled || autoHandoff.state == .unreadable }

    func readingStatus(at now: Date) -> DirectWatchReadingStatus {
        if let singleLink = singleLinkConnectionStatus(at: now) { return singleLink.readingStatus(at: now) }
        if autoHandoff.isHolding {
            return DirectWatchReadingStatus(isConfigured: true, isSuspended: false, latestReadingAt: latestReadingAt, now: now)
        }
        if showsLibreConnection {
            let status = handoffStatus(pending: nil)
            if status.isInStandby { return .phoneCollecting }
            return status.needsRecovery ? .suspended : .connecting
        }
        return DirectWatchReadingStatus(isConfigured: isConfigured, isSuspended: !hasConfiguredRadio,
                                        latestReadingAt: latestReadingAt, now: now, isPaused: isPaused,
                                        resumedAt: collectionResumedAt, lastConnectedAt: lastConnectedAt)
    }

    func singleLinkConnectionStatus(at now: Date) -> SingleLinkConnectionStatus? {
        guard !retiringSingleLinkGrant, let grant = activeSingleLink else { return nil }
        let latestMeasurement = now.addingTimeInterval(60)
        let latestReadingAt = readings.first {
            $0.timeStamp <= latestMeasurement &&
                $0.belongsToSingleLinkCollection(grant.id.generation, physicalSensorSessionID: grant.radio.physicalSensorSessionId)
        }?.timeStamp
        return SingleLinkConnectionStatus(link: grant.radio.connection, latestReadingAt: latestReadingAt,
                                          uploadServices: Array(grant.radio.uploadServices),
                                          collectionAllowsUpload: !stagingUploadServices.isEmpty)
    }

    var connectionDetails: [DirectWatchConnectionDetail] { configuredRadio.connectionDetails }
    var displaySettings: DirectWatchDisplaySettings? { configuredRadio.displaySettings }
    var alertSettings: DirectWatchMessages.GrantRequest.Settings.Alerts? {
        if let activeSingleLink { return activeSingleLink.alerts }
        if autoHandoff.isEnabled { return autoHandoff.alerts }
        return configuration.map { configuredRadio.alertSettings(for: $0) }
    }

    @Published private(set) var isConfigured = false
    private var configuration: DirectWatchConfiguredSetup?
    var radioConfiguration: DirectWatchConfiguredSetup? { configuration }
    var hasConfiguredRadio: Bool { configuration != nil }
    private var showsLibreConnection: Bool {
        !hasConfiguredRadio && !isConfigured && DirectWatchSingleLinkPolicy.showsWatchConnection(
            standby: watchStandby, watchGrant: watchGrant, confirmedStandbyGeneration: confirmedStandbyGeneration
        )
    }
    private var connectionIdentity: DirectWatchConnectionIdentity?
    private var sensorSessionBinding: SensorSessionBinding?
    private let configuredRadio: any DirectWatchConfiguredRadio
    private let singleLinkRadioFactory: any DirectWatchSingleLinkRadioFactory.Type
    private var isSyncPlanned = false
    private var stateAtFrameSync: DirectWatchAutoHandoff.WatchState?
    private var liveSyncID: UUID?
    private var liveSyncStartedAt: Date?
    private var liveSyncTimeout: Timer?
    private var lastQueuedBatchData: Data?
    private var lastQueuedBatchAt = Date.distantPast
    private var deferredSyncReadingIDs: [String: Date] = [:]
    private var deferredSyncRetryTimer: Timer?
    private var lastSync = Date.distantPast
    private let readingContextQueue = DispatchQueue(label: "DirectWatchCollector.readingContext", qos: .utility)
    private var readingContextInFlight = false
    private var lastReadingContextSubmissionID: String?
    // Separate timers let an Urgent Low alert follow a Low alert immediately.
    private var lastUrgentLowAlert = UserDefaults.standard.object(forKey: ConstantsDirectWatch.lastUrgentLowAlertKey) as? Date
    private var lastLowAlert = UserDefaults.standard.object(forKey: ConstantsDirectWatch.lastLowAlertKey) as? Date
    private static let maximumJournalLines = 3000
    private static let journalFlushDelay: UInt64 = 1_000_000_000
    private var journal: [String] = []
    private var journalFlushTask: Task<Void, Never>?
    private var reportLogSnapshot: (id: String, data: Data, createdAt: TimeInterval)?
    private var pendingIDs: Set<String> = []
    private var configurationRevision: Double = 0
    private(set) var storageFailed = false
    private(set) var watchStandby: DirectWatchPolicyControls.Standby?
    private(set) var watchGrant: DirectWatchPolicyControls.Grant?
    private typealias GrantSettings = DirectWatchMessages.GrantRequest.Settings
    private struct SingleLinkRestart: Codable, Equatable {
        struct Settings: Codable, Equatable {
            let revision: Double
            let alerts: GrantSettings.Alerts?
            var phoneSyncDisabled: Bool? = nil

            var isValid: Bool { revision.isFinite && revision > 0 && (alerts?.isValid ?? true) }
        }

        let id: DirectWatchPolicyControls.Grant.ID
        let adoption: Data
        var collectionStartedAt: Date? = nil
        var peripheralID: UUID? = nil
        var stoppedPeripheral: DirectWatchStoppedPeripheralEvidence? = nil
        var settings: Settings? = nil
        var watchCollectionAdjustment: WatchCollectionAdjustment? = nil
        var stalledReconnectAttemptedForReadingID: String? = nil
        /// Set until the radio has started once. Before that it must start after a relaunch, and not resume.
        var awaitsStart: Bool? = nil
    }
    private struct LiveSingleLinkGrant {
        var restart: SingleLinkRestart
        var id: DirectWatchPolicyControls.Grant.ID { restart.id }
        let radio: any DirectWatchSingleLinkRadio
        let activatedAt = Date.now
        let collectionStartedAt: Date
        var settings: SingleLinkRestart.Settings? { restart.settings.flatMap { $0.isValid ? $0 : nil } }
        var alerts: GrantSettings.Alerts?
    }
    private var liveSingleLinkGrant: LiveSingleLinkGrant? {
        willSet {
            if newValue?.alerts != liveSingleLinkGrant?.alerts { objectWillChange.send() }
        }
    }
    private var retiringSingleLinkGrant = false
    private var startingRadio: Task<Bool, Never>?
    /// The last live reading of the automatic mode, when it could not be saved.
    private var unsavedReading: DirectWatchBgReading?
    private var singleLinkReset: Task<Bool, Never>?
    private var stalledReconnectCheck: Task<Void, Never>?
    private var recoveringStalledReconnect = false
    private var activeSingleLink: LiveSingleLinkGrant? {
        guard !storageFailed, let grant = liveSingleLinkGrant,
              DirectWatchSingleLinkPolicy.collectingGrantID(onWatch: watchGrant) == grant.id else { return nil }
        return grant
    }
    private var singleLinkBlocksConfiguredRadio: Bool { DirectWatchSingleLinkPolicy.blocksConfiguredRadio(watchGrant) }
    private var requestedNotifications = false
    /// False until watchOS says so.
    private var notificationsAllowed = false
    private let storeURL = DirectWatchCompatibility.collectorStoreURL(in: FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0])
    private let logURL = DirectWatchCompatibility.logURL(in: FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0])

    private struct SensorSessionBinding: Codable {
        let physicalSensorSessionId: String
        let connection: DirectWatchConnectionIdentity
        let sensorStartDate: Date

        func matches(_ configuration: DirectWatchConfiguredSetup) -> Bool {
            connection == configuration.connectionIdentity && sensorStartDate == configuration.sensorStartDate
        }

        func retained(for configuration: DirectWatchConfiguredSetup?, isConfigured: Bool) -> Self? {
            guard isConfigured, configuration.map(matches) != false else { return nil }
            return self
        }
    }

    // Bluetooth objects are transient. Persist only their identifier and recovery clocks so
    // watchOS restoration can reuse the same pending connection after an app update.
    private struct Store: Codable {
        var collectionControl: DirectWatchCollectionControl?
        var collectionSessions: [DirectWatchCollectionSession]?
        var configuration: DirectWatchConfiguredSetup?
        var revision: Double
        var readings: [DirectWatchBgReading]
        var sensorSessionBinding: SensorSessionBinding?
        var pendingIDs: Set<String>
        var peripheralID: UUID?
        var connectionRequestedAt: Date?
        var lastConnectedAt: Date?
        var lastCycleCompletedAt: Date?
        var delayOptionUnavailable: Bool?
        var connectionIdentity: DirectWatchConnectionIdentity?
        var isConfigured: Bool?
        var watchStandby: DirectWatchPolicyControls.Standby?
        var watchGrant: DirectWatchPolicyControls.Grant?
    }

    private lazy var archive = DirectWatchArchive<Store>(url: storeURL)

    // MARK: - Initialization and stored data

    init(
        configuredRadio: any DirectWatchConfiguredRadio,
        singleLinkRadioFactory: any DirectWatchSingleLinkRadioFactory.Type,
        uploadCoordinator: DirectWatchUploadCoordinator? = nil
    ) {
        self.configuredRadio = configuredRadio
        self.singleLinkRadioFactory = singleLinkRadioFactory
        self.uploadCoordinator = uploadCoordinator ?? DirectWatchUploadCoordinator()
        autoHandoff = DirectWatchAutoHandoffController(directory: storeURL.deletingLastPathComponent()) { profile, peripheralID, log in
            DirectWatchLibre2Radio.automatic(profile: profile, peripheralID: peripheralID, log: log)
        }
        super.init()
        configuredRadio.attach(to: self)
        connectAutoHandoff()
        readNotificationPermission()
        // Pausing collection holds both queues. A request already sent can still finish.
        self.uploadCoordinator.nightscoutUploader.collectionAllowsUpload = { [weak self] in
            self?.mayDeliverUpload(to: .nightscout) == true
        }
        self.uploadCoordinator.nightscoutUploader.returnedGrantReadingIDs = { [weak self] id, revision in
            self?.returnedReadingIDs(for: id, revision: revision, ownership: \.watchNightscoutOwned)
        }
        self.uploadCoordinator.dexcomShareUploader.collectionAllowsUpload = { [weak self] in
            self?.mayDeliverUpload(to: .dexcomShare) == true
        }
        self.uploadCoordinator.nightscoutUploader.onDiagnostic = { [weak self] message in
            DispatchQueue.main.async { self?.log(message) }
        }
        self.uploadCoordinator.dexcomShareUploader.returnedGrantReadingIDs = { [weak self] id, revision in
            self?.returnedReadingIDs(for: id, revision: revision, ownership: \.watchDexcomShareOwned)
        }
        self.uploadCoordinator.dexcomShareUploader.onDiagnostic = { [weak self] message in
            DispatchQueue.main.async { self?.log("Dexcom Share: \(message)") }
        }
        do {
            try readArchive()
        } catch {
            storageFailed = true
            status = TextsDirectWatch.storageReadFailed
        }
        if let text = try? String(contentsOf: logURL, encoding: .utf8) { journal = text.components(separatedBy: "\n").filter { !$0.isEmpty } }
        if archive.wasDamaged { log("The saved state was damaged. It is kept as a copy, and the Watch starts from nothing") }
        startFromArchive()
        // Replace any legacy eleven-minute request, or cancel it for the default-off setting.
        updateMissedReadingNotification()
    }

    private func readArchive() throws {
        // The first launch has no snapshot.
        if let store = try archive.read() { restore(store) }
        storageFailed = false
    }

    /// Tries again when the storage failed. Returns false while the saved state can't be read. Until then nothing is known
    /// about it, so nothing is changed.
    @discardableResult func openArchive() -> Bool {
        if archive.isRead {
            // After a failed save, the state in memory is still complete.
            if storageFailed, save() { updateMissedReadingNotification() }
            return true
        }
        guard (try? readArchive()) != nil else { return false }
        status = TextsDirectWatch.collectionOff
        log("The saved state can be read again\(archive.wasDamaged ? ", but it was damaged" : "")")
        startFromArchive()
        updateMissedReadingNotification()
        // The messages that were ignored until now.
        sync()
        return true
    }

    /// Starts what the saved state asks for.
    private func startFromArchive() {
        if !storageFailed {
            uploadCoordinator.readQueuesAgain(in: readings, pendingIDs: pendingIDs)
            uploadCoordinator.compareQueues(with: readings, pendingIDs: pendingIDs)
        }
        configuredRadio.applyConfiguration()
        if configuration == nil && isConfigured { status = TextsDirectWatch.suspendedCheckPhone }
        let build = Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? "unknown"
        log("Direct to Watch collector 11 launched, app build=\(build), handoff version \(DirectWatchAutoHandoff.version), pending=\(pendingCount), \(configuredRadio.recoveryDiagnostics)")
        if isPaused {
            status = TextsDirectWatch.paused
            configuredRadio.restoreInactiveConnection()
        }
        if collectionIsEnabled && !storageFailed {
            updateCollectionSessions()
            if save() { start() }
        }
        if singleLinkBlocksConfiguredRadio { uploadCoordinator.restoreSingleLinkUploads(revision: nil) }
        restoreSingleLinkRadio()
        if canUseAutoHandoff { autoHandoff.compareUploadSettings(with: uploadCoordinator.settingsRevisions) }
        if canUseAutoHandoff, let revision = autoHandoff.saved?.uploadRevision {
            uploadCoordinator.restoreSingleLinkUploads(revision: revision)
        }
        autoHandoff.launch(isAllowed: autoHandoffPermission)
        if let grant = activeSingleLink, grant.restart.awaitsStart == true { startAfterAutoHandoff(grant.radio, for: grant.id) }
        if returnedUploadGrantID != nil { uploadCoordinator.retryPendingUploads() }
        // Old automatic high and sensor alerts are no longer part of the Watch alert settings.
        // The one about missed readings stays while something collects. The automatic mode also does that without storage.
        clearNotifications((collectionIsEnabled && !storageFailed) || autoHandoff.isEnabled
                           ? ConstantsDirectWatch.glucoseNotificationIDs + ConstantsDirectWatch.sensorNotificationIDs
                           : ConstantsDirectWatch.notificationIDs)
    }

    // A single snapshot defines both the on-disk format and rollback after a failed save.
    private var storedState: Store {
        let recovery = configuredRadio.recovery
        return Store(collectionControl: collectionControl, collectionSessions: collectionSessions,
                     configuration: configuration, revision: configurationRevision,
                     readings: readings, sensorSessionBinding: sensorSessionBinding, pendingIDs: pendingIDs, peripheralID: recovery.peripheralID,
                     connectionRequestedAt: recovery.connectionRequestedAt, lastConnectedAt: lastConnectedAt,
                     lastCycleCompletedAt: recovery.lastCycleCompletedAt, delayOptionUnavailable: recovery.delayOptionUnavailable,
                     connectionIdentity: connectionIdentity, isConfigured: isConfigured, watchStandby: watchStandby,
                     watchGrant: watchGrant)
    }

    private func restore(_ store: Store) {
        let restored = DirectWatchPolicyControls.restore(
            configuration: store.configuration, control: store.collectionControl, revision: store.revision,
            savedBinding: store.connectionIdentity, savedIsConfigured: store.isConfigured, sessions: store.collectionSessions
        )
        collectionControl = restored.control
        collectionSessions = restored.sessions
        configuration = restored.configuration
        configurationRevision = restored.revision
        readings = store.readings
        // Keep any archived readings for diagnosis, but do not resend history from
        // before the Watch took over collection.
        pendingIDs = store.pendingIDs.intersection(readingsWithinSessions.map(\.id))
        configuredRadio.recovery.peripheralID = store.peripheralID
        configuredRadio.recovery.connectionRequestedAt = store.connectionRequestedAt
        lastConnectedAt = store.lastConnectedAt
        configuredRadio.recovery.lastCycleCompletedAt = store.lastCycleCompletedAt
        configuredRadio.recovery.delayOptionUnavailable = store.delayOptionUnavailable ?? false
        connectionIdentity = restored.binding
        isConfigured = restored.isConfigured
        watchStandby = store.watchStandby
        watchGrant = store.watchGrant
        sensorSessionBinding = store.sensorSessionBinding?.retained(for: store.configuration, isConfigured: isConfigured)
        pendingCount = pendingIDs.count
    }

    /// A completed atomic write is the boundary for changing controls and acknowledging samples.
    @discardableResult func save() -> Bool {
        do {
            try archive.write(storedState)
            storageFailed = false
            pendingCount = pendingIDs.count
            return true
        } catch {
            status = String(format: TextsDirectWatch.storageSaveFailedFormat, error.localizedDescription)
            log(status)
            return false
        }
    }

    private var singleLinkRestartURL: URL {
        storeURL.deletingLastPathComponent().appendingPathComponent(singleLinkRadioFactory.restartRecordFileName)
    }

    private func readSingleLinkRestart() throws -> SingleLinkRestart {
        try JSONDecoder().decode(SingleLinkRestart.self, from: Data(contentsOf: singleLinkRestartURL))
    }

    private func saveSingleLinkRestart(_ restart: SingleLinkRestart) -> Bool {
        do {
            try DirectWatchSettings.writeJSONAtomically(restart, to: singleLinkRestartURL)
            return true
        } catch {
            log("Single-link restart record save failed: \(error.localizedDescription)")
            return false
        }
    }

    private func invalidateSingleLinkRestart(for id: DirectWatchPolicyControls.Grant.ID) {
        do {
            guard try readSingleLinkRestart().id == id else { return }
            try FileManager.default.removeItem(at: singleLinkRestartURL)
        } catch let error as CocoaError where error.code == .fileReadNoSuchFile || error.code == .fileNoSuchFile {
            return
        } catch {
            log("Single-link restart record invalidation failed: \(error.localizedDescription)")
        }
    }

    func log(_ message: String) {
        journal.append("\(ISO8601DateFormatter().string(from: Date())) \(message)")
        if journal.count > Self.maximumJournalLines {
            journal.removeFirst(journal.count - Self.maximumJournalLines)
        }
        // Keep the journal available for export immediately. Batch disk writes during a burst of BLE or upload events.
        guard journalFlushTask == nil else { return }
        journalFlushTask = Task { [weak self] in
            do { try await Task.sleep(nanoseconds: Self.journalFlushDelay) } catch { return }
            self?.flushJournal()
        }
    }

    private func flushJournal() {
        guard let journalFlushTask else { return }
        journalFlushTask.cancel()
        self.journalFlushTask = nil
        try? (journal.joined(separator: "\n") + "\n").write(to: logURL, atomically: true, encoding: .utf8)
    }

    func recordPhoneLinkDiagnostic(_ message: String) {
        log("Phone link: \(message)")
    }

    // MARK: - Collection control

    private var setupState: DirectWatchDualLinkPolicy.WatchSetupState<DirectWatchConfiguredSetup> {
        .init(configuration: configuration, revision: configurationRevision, isConfigured: isConfigured,
              binding: connectionIdentity, control: collectionControl, storageFailed: storageFailed)
    }

    func setPaused(_ paused: Bool) {
        if DirectWatchDualLinkPolicy.setWatchPaused(
            paused, state: setupState, currentlyPaused: isPaused, applyControl: applyCollectionControl
        ) {
            publishCollectionControl()
        }
    }

    func receiveCollectionControl(_ control: DirectWatchCollectionControl) {
        if let appliedID = DirectWatchDualLinkPolicy.receiveWatchControl(
            control, state: setupState, applyControl: applyCollectionControl
        ) {
            lastPublishedControlID = appliedID
        }
    }

    /// Save the choice and its Watch-applied boundary before affecting Bluetooth.
    /// A failed write leaves the previous choice available for retry, rather than acknowledging it.
    @discardableResult private func applyCollectionControl(_ control: DirectWatchCollectionControl) -> Bool {
        let previous = collectionControl
        let previouslyPaused = isPaused
        let previousSessions = collectionSessions
        collectionControl = control
        updateCollectionSessions()
        guard save() else {
            collectionControl = previous
            collectionSessions = previousSessions
            return false
        }
        if isPaused {
            stop()
            status = TextsDirectWatch.paused
        } else { start() }
        updateMissedReadingNotification()
        log("Watch collection paused=\(isPaused), control=\(control.id)")
        publishCollectionFeedback(previouslyPaused: previouslyPaused)
        return true
    }

    private func publishCollectionFeedback(previouslyPaused: Bool) {
        guard isConfigured, let control = collectionControl, control.connection == connectionIdentity,
              control.isPaused != previouslyPaused else { return }
        publishCollectionFeedback(
            symbol: control.isPaused ? ConstantsDirectWatch.pauseSymbol : ConstantsDirectWatch.resumeSymbol,
            accessibilityLabel: control.isPaused ? TextsDirectWatch.paused : TextsDirectWatch.resume,
            haptic: control.isPaused ? .stop : .start
        )
    }

    private func publishCollectionFeedback(
        symbol: String, accessibilityLabel: String, haptic: WKHapticType, drawsOuterRing: Bool = false
    ) {
        collectionFeedback = CollectionFeedback(symbol: symbol, accessibilityLabel: accessibilityLabel, drawsOuterRing: drawsOuterRing)
        WKInterfaceDevice.current().play(haptic)
    }

    private func updateCollectionSessions() {
        DirectWatchPolicyControls.updateRun(&collectionSessions, collecting: collectionIsEnabled,
                                            binding: connectionIdentity, paused: isPaused, now: Date())
        trimCollectionSessions()
    }

    private func trimCollectionSessions() {
        // Retain recent empty sessions and every session referenced by stored readings.
        let referenced = Set(readings.compactMap(\.collectionSessionId))
        let recent = Set(collectionSessions.suffix(ConstantsDirectWatch.maximumRecentCollectionSessions).map(\.id))
        collectionSessions.removeAll { !recent.contains($0.id) && !referenced.contains($0.id) }
    }

    private func publishCollectionControl() {
        let session = WCSession.default
        guard let control = collectionControl, control.connection == connectionIdentity,
              control.id != lastPublishedControlID, session.activationState == .activated else { return }
        let payload = DirectWatchCompatibility.outgoing(control.payload)
        // Queue the choice even when the phone is away. A live message provides immediate feedback.
        session.transferUserInfo(payload)
        if session.isReachable {
            session.sendMessage(payload, replyHandler: { [weak self] response in
                DispatchQueue.main.async {
                    guard let self else { return }
                    self.recordLivePhoneContact()
                    DirectWatchMessages.processInboundPayload(response, receiveControl: self.receiveCollectionControl)
                }
            }, errorHandler: nil)
        }
        lastPublishedControlID = control.id
    }

    // MARK: - Configuration

    private func prepareSingleLinkRadio(for id: DirectWatchPolicyControls.Grant.ID, adoption: Data) -> (any DirectWatchSingleLinkRadio)? {
        let radio = singleLinkRadioFactory.prepare(for: id.standby.binding, adoption: adoption, log: { [weak self] message in
            self?.log(message)
        }) { [weak self] radio, reading in
            self?.acceptSingleLinkReading(reading, from: radio, grantID: id)
        }
        var previousConnectionState: DirectWatchSingleLinkConnection.State?
        radio?.onConnectionChange = { [weak self, weak radio] state in
            guard let self, let radio, !self.retiringSingleLinkGrant, let grant = self.activeSingleLink,
                  grant.id == id, grant.radio === radio else { return }
            if state != previousConnectionState {
                previousConnectionState = state
                self.log("Single-link Bluetooth state: \(state.rawValue)")
                self.scheduleStalledReconnectCheck()
            }
            self.objectWillChange.send()
            self.sendStatus()
        }
        return radio
    }

    private func restoreSingleLinkRadio() {
        guard !storageFailed, !isConfigured, configuration == nil,
              let id = DirectWatchSingleLinkPolicy.collectingGrantID(onWatch: watchGrant),
              DirectWatchSingleLinkPolicy.hasReadyStandby(watchStandby, for: id),
              let restart = try? readSingleLinkRestart(), restart.id == id,
              restart.watchCollectionAdjustment?.isValid != false,
              let radio = prepareSingleLinkRadio(for: id, adoption: restart.adoption) else { return }
        let startedAt = collectionSessions.last(where: { $0.id == id.generation })?.startedAt ?? restart.collectionStartedAt ?? .now
        radio.setBackfillStart(startedAt)
        // The app ended while the automatic radio was stopping. `launch` stops that one first.
        guard restart.awaitsStart == true || radio.resume(peripheralID: restart.peripheralID) else { return }
        liveSingleLinkGrant = LiveSingleLinkGrant(restart: restart, radio: radio, collectionStartedAt: startedAt)
        scheduleStalledReconnectCheck()
        guard let settings = activeSingleLink?.settings, let alerts = settings.alerts,
              settings.revision >= uploadCoordinator.nightscoutUploader.configurationRevision else { return }
        liveSingleLinkGrant?.alerts = alerts
        uploadCoordinator.restoreSingleLinkUploads(revision: settings.revision)
        if uploadCoordinator.cloudUploadEnabled { uploadCoordinator.retryPendingUploads() }
    }

    var canRequestHandoff: Bool { !storageFailed && !retiringSingleLinkGrant }

    func handoffStatus(pending: DirectWatchPolicyControls.HandoffRequest?) -> DirectWatchSingleLinkPolicy.WatchStatus {
        let radio = liveSingleLinkGrant
        let hasMatchingRadio = DirectWatchSingleLinkPolicy.watchGrantID(for: watchGrant).map { radio?.id == $0 } ?? false
        let canRetryColdReturn = DirectWatchSingleLinkPolicy.pendingWatchReturnID(for: watchGrant)
            .map { coldSingleLinkReturnRecord(for: $0) != nil } ?? false
        return DirectWatchSingleLinkPolicy.watchStatus(
            standby: watchStandby, watchGrant: watchGrant, pending: pending,
            hasCompetingConfiguredBinding: isConfigured || configuration != nil,
            hasConfiguration: radio != nil, configuredDeviceID: radio?.radio.deviceID,
            hasMatchingRadio: hasMatchingRadio, canRetryColdReturn: canRetryColdReturn, storageFailed: storageFailed,
            confirmedStandbyGeneration: confirmedStandbyGeneration
        )
    }

    func receiveWatchStandby(
        _ action: DirectWatchSingleLinkPolicy.StandbyAction, id: DirectWatchPolicyControls.Standby.ID
    ) -> DirectWatchPolicyControls.Receipt? {
        DirectWatchSingleLinkPolicy.receiveStandby(
            action, id: id, current: watchStandby, watchGrant: watchGrant,
            hasCompetingSetup: isConfigured || configuration != nil, storageFailed: storageFailed
        ) { accepted in
            let previous = watchStandby
            watchStandby = accepted
            if save() { return true }
            watchStandby = previous
            return false
        }
    }

    func receiveLibre3Provisioning(_ data: Data, id: DirectWatchPolicyControls.Grant.ID, profile: Data?) -> Bool {
        guard data.count <= DirectWatchLibre3Profile.maximumProvisioningBytes, let profile,
              let decoded = DirectWatchLibre3Profile.decode(profile, binding: id.standby.binding),
              let provisioning = try? JSONDecoder().decode(DirectWatchLibre3Profile.Provisioning.self, from: data),
              provisioning.grant == id, decoded.matches(provisioning.record) else {
            log("Libre 3 Watch pairing rejected: invalid or mismatched provisioning, grant=\(id.generation.uuidString.prefix(8))")
            return false
        }
        let receipt = DirectWatchSingleLinkPolicy.receiveReady(id, standby: watchStandby, current: watchGrant,
                                                               canReceiveReady: !storageFailed && !isConfigured && configuration == nil) {
            do {
                if let saved = try decoded.store.load(serial: decoded.binding.deviceID), decoded.matches(saved) { return true }
                try decoded.store.save(provisioning.record)
                return true
            } catch {
                let failure = error as NSError
                log("Libre 3 Watch pairing storage failed, domain=\(failure.domain), code=\(failure.code)")
                return false
            }
        }
        log("Libre 3 Watch pairing accepted=\(receipt != nil), grant=\(id.generation.uuidString.prefix(8))")
        return receipt != nil
    }

    func receiveWatchGrant(
        _ action: DirectWatchMessages.GrantRequest.Action, id: DirectWatchPolicyControls.Grant.ID, profile: Data?,
        settings: DirectWatchMessages.GrantRequest.Settings? = nil
    ) -> DirectWatchPolicyControls.Receipt? {
        let canReceive = !storageFailed && !isConfigured && configuration == nil
        switch action {
        case .ready:
            guard let profile else { return nil }
            return DirectWatchSingleLinkPolicy.receiveReady(id, standby: watchStandby, current: watchGrant,
                                                           canReceiveReady: canReceive) {
                singleLinkRadioFactory.isValidAdoption(profile, for: id.standby.binding)
            }
        case .start:
            guard let profile else { return nil }
            let adjustment = settings?.watchCollectionAdjustment
            guard activeSingleLink?.id != id || activeSingleLink?.restart.watchCollectionAdjustment == adjustment else { return nil }
            let startedAt = Date.now
            let restart = SingleLinkRestart(id: id, adoption: profile, collectionStartedAt: startedAt,
                                            watchCollectionAdjustment: adjustment, awaitsStart: autoHandoff.holdsBackOtherRadio ? true : nil)
            let radioIsLive = activeSingleLink?.id == id && activeSingleLink?.restart.adoption == profile
                && singleLinkRadioFactory.isValidAdoption(profile, for: id.standby.binding)
            let receipt = DirectWatchSingleLinkPolicy.receiveStart(
                id, release: .released(id, by: .phone, resumeData: profile),
                standby: watchStandby, current: watchGrant, canReceiveStart: canReceive, radioIsLive: radioIsLive,
                prepareAdapter: { data in
                    guard let radio = prepareSingleLinkRadio(for: id, adoption: data) else { return nil }
                    return (attach: {
                        self.uploadCoordinator.restoreSingleLinkUploads(revision: nil)
                        radio.setBackfillStart(startedAt)
                        self.liveSingleLinkGrant = LiveSingleLinkGrant(restart: restart, radio: radio, collectionStartedAt: startedAt)
                    }, start: {
                        self.autoHandoff.turnOff("manual collection started")
                        self.startAfterAutoHandoff(radio, for: id)
                        self.publishCollectionFeedback(symbol: ConstantsDirectWatch.watchSymbol,
                                                       accessibilityLabel: TextsDirectWatch.watchOwnsCollection, haptic: .start, drawsOuterRing: true)
                    })
                },
                // A restart record left by an interrupted save is inert without the matching collecting grant.
                save: { saveSingleLinkRestart(restart) && saveWatchGrant($0) },
                refreshSettings: {
                    if !receiveSingleLinkSettings(settings, for: id) { closeSingleLinkSettings(for: id) }
                }
            )
            return receipt
        case .confirmReturn:
            guard !storageFailed, let watchGrant else { return nil }
            return DirectWatchSingleLinkPolicy.receiveReturnConfirmation(
                .returnConfirmed(id), current: watchGrant, save: { grant in
                    guard saveWatchGrant(grant) else { return false }
                    publishCollectionFeedback(symbol: "iphone", accessibilityLabel: TextsDirectWatch.phoneOwnsCollection,
                                              haptic: .stop, drawsOuterRing: true)
                    return true
                }
            )
        case .release, .revoke, .settings:
            return nil
        }
    }

    func receiveSingleLinkSettings(
        _ settings: DirectWatchMessages.GrantRequest.Settings?, for id: DirectWatchPolicyControls.Grant.ID
    ) -> Bool {
        guard !retiringSingleLinkGrant, let grant = activeSingleLink, grant.id == id, let settings, settings.isValid else { return false }
        guard settings.nightscout.returnedGrantID == nil else { return false }
        let next = SingleLinkRestart.Settings(revision: settings.nightscout.revision, alerts: settings.alerts,
                                              phoneSyncDisabled: settings.phoneSyncDisabled == true ? true : nil)
        guard next.revision >= max(configurationRevision, grant.settings?.revision ?? 0,
                                   uploadCoordinator.nightscoutUploader.configurationRevision) else { return false }
        if let current = grant.settings, current.revision == next.revision {
            guard (current.phoneSyncDisabled == true) == (next.phoneSyncDisabled == true),
                  current.alerts == nil || current.alerts == next.alerts else { return false }
        }
        var restart = grant.restart
        restart.settings = next
        let grantSaved = restart == grant.restart || saveSingleLinkRestart(restart)
        liveSingleLinkGrant?.alerts = grantSaved ? settings.alerts : nil
        if grantSaved {
            liveSingleLinkGrant?.restart = restart
            requestNotificationAuthorization()
        }
        updateMissedReadingNotification()
        // A newly saved uploader revision also fences an older restart record if that write failed.
        uploadCoordinator.receiveSingleLinkUploadConfiguration(settings, grantSaved: grantSaved)
        return grantSaved
    }

    private func closeSingleLinkSettings(for id: DirectWatchPolicyControls.Grant.ID) {
        guard let grant = activeSingleLink, grant.id == id else { return }
        liveSingleLinkGrant?.alerts = nil
        uploadCoordinator.restoreSingleLinkUploads(revision: nil)
        updateMissedReadingNotification()
        guard let settings = grant.settings, settings.alerts != nil else { return }
        var restart = grant.restart
        restart.settings = .init(revision: settings.revision, alerts: nil, phoneSyncDisabled: settings.phoneSyncDisabled)
        if saveSingleLinkRestart(restart) { liveSingleLinkGrant?.restart = restart }
    }

    func releaseWatchGrant(_ id: DirectWatchPolicyControls.Grant.ID) async -> DirectWatchPolicyControls.Receipt? {
        guard !retiringSingleLinkGrant else { return nil }
        retiringSingleLinkGrant = true
        defer { retiringSingleLinkGrant = false }

        let radio = liveSingleLinkGrant?.id == id ? liveSingleLinkGrant?.radio : nil
        let restart = radio == nil ? coldSingleLinkReturnRecord(for: id) : nil
        return await DirectWatchSingleLinkPolicy.releaseWatch(
            id, current: watchGrant, storageFailed: storageFailed,
            isCurrent: { fence in
                guard !storageFailed, watchGrant == fence else { return false }
                if let radio { return liveSingleLinkGrant?.radio === radio }
                guard let restart else { return false }
                return coldSingleLinkReturnRecord(for: id) == restart
            },
            save: saveWatchGrant,
            release: {
                updateMissedReadingNotification()
                if let radio {
                    if let reset = singleLinkReset { _ = await reset.value }
                    return await radio.releaseForHandoff { peripheralID, evidence in
                        saveStoppedPeripheral(peripheralID, evidence: evidence, for: id, radio: radio)
                    }
                }
                guard let restart, let peripheralID = restart.peripheralID, let evidence = restart.stoppedPeripheral else { return nil }
                return await singleLinkRadioFactory.releaseAfterRestart(adoption: restart.adoption, for: id.standby.binding,
                                                                         peripheralID: peripheralID, evidence: evidence)
            },
            detach: detachSingleLinkRadio
        )
    }

    private func coldSingleLinkReturnRecord(for id: DirectWatchPolicyControls.Grant.ID) -> SingleLinkRestart? {
        guard !storageFailed, liveSingleLinkGrant == nil, !isConfigured, configuration == nil,
              DirectWatchSingleLinkPolicy.pendingWatchReturnID(for: watchGrant) == id,
              DirectWatchSingleLinkPolicy.hasReadyStandby(watchStandby, for: id),
              let restart = try? readSingleLinkRestart(), restart.id == id,
              restart.peripheralID != nil, let evidence = restart.stoppedPeripheral,
              singleLinkRadioFactory.matchesStoppedPeripheral(evidence, adoption: restart.adoption, for: id.standby.binding) else { return nil }
        return restart
    }

    private func saveStoppedPeripheral(
        _ peripheralID: UUID, evidence: DirectWatchStoppedPeripheralEvidence,
        for id: DirectWatchPolicyControls.Grant.ID, radio: any DirectWatchSingleLinkRadio
    ) {
        guard !storageFailed, DirectWatchSingleLinkPolicy.pendingWatchReturnID(for: watchGrant) == id,
              let grant = liveSingleLinkGrant, grant.id == id, grant.radio === radio,
              grant.restart.peripheralID == peripheralID, grant.restart.stoppedPeripheral == nil,
              (try? readSingleLinkRestart()) == grant.restart else { return }
        var restart = grant.restart
        restart.stoppedPeripheral = evidence
        if saveSingleLinkRestart(restart) { liveSingleLinkGrant?.restart = restart }
    }

    func revokeWatchGrant(_ id: DirectWatchPolicyControls.Grant.ID) async -> DirectWatchPolicyControls.Receipt? {
        guard !retiringSingleLinkGrant else { return nil }
        retiringSingleLinkGrant = true
        defer { retiringSingleLinkGrant = false }

        let radio = liveSingleLinkGrant?.id == id ? liveSingleLinkGrant?.radio : nil
        return await DirectWatchSingleLinkPolicy.receiveRevocation(
            id, standby: watchStandby, current: watchGrant,
            save: { revoked in
                invalidateSingleLinkRestart(for: id)
                guard !storageFailed else { return false }
                let previousGrant = watchGrant
                let previousStandby = watchStandby
                let previousSessions = collectionSessions
                let retiredStandby = DirectWatchSingleLinkPolicy.standbyRetiredByRevocation(previousStandby, for: id)
                if previousGrant == revoked && retiredStandby == nil { return true }

                applyWatchGrant(revoked)
                if let retiredStandby { watchStandby = retiredStandby }
                return DirectWatchPolicyControls.commit(save: save, restoreOnFailure: {
                    watchGrant = previousGrant
                    watchStandby = previousStandby
                    collectionSessions = previousSessions
                })
            },
            stopMatchingRadio: {
                guard let radio, liveSingleLinkGrant?.radio === radio else { return }
                detachSingleLinkRadio()
                updateMissedReadingNotification()
                if let reset = singleLinkReset { _ = await reset.value }
                await radio.stopForRevocation()
            }
        )
    }

    private func detachSingleLinkRadio() {
        stalledReconnectCheck?.cancel()
        stalledReconnectCheck = nil
        liveSingleLinkGrant = nil
        uploadCoordinator.restoreSingleLinkUploads(revision: nil)
    }

    private func saveWatchGrant(_ grant: DirectWatchPolicyControls.Grant) -> Bool {
        let previous = watchGrant
        let previousSessions = collectionSessions
        applyWatchGrant(grant)
        return DirectWatchPolicyControls.commit(save: save, restoreOnFailure: {
            watchGrant = previous
            collectionSessions = previousSessions
        })
    }

    private func applyWatchGrant(_ grant: DirectWatchPolicyControls.Grant) {
        watchGrant = grant
        guard let run = DirectWatchSingleLinkPolicy.watchRun(for: grant) else { return }
        DirectWatchCollectionSession.updateSingleLink(&collectionSessions, grantGeneration: run.generation,
                                                      collecting: run.collecting, now: .now)
        trimCollectionSessions()
    }

    func receiveConfiguration(_ payload: [String: Any], control: DirectWatchCollectionControl?) -> Bool {
        guard !singleLinkBlocksConfiguredRadio, let revision = payload["directWatchRevision"] as? Double else { return false }
        let enabled = payload["directWatchEnabled"] as? Bool
        let configured = payload["directWatchConfigured"] as? Bool
        guard !DirectWatchAutoHandoff.isOutdatedSetup(isEnabled: enabled, isConfigured: configured, revision: revision,
                                                       activeMode: autoHandoff.saved?.record.mode) else {
            log("Configuration ignored, the automatic handoff was turned on later")
            return false
        }
        let returnedGrantID = returnedUploadGrantID
        let isReturnedSetup = enabled == false && configured != true && returnedGrantID != nil
        let holdsReturnedSettings = isReturnedSetup || (returnedGrantID != nil && !isConfigured && configuration == nil)
        let receivedNightscout = DirectWatchNightscoutUploader.configuration(in: payload)
        if let grantID = receivedNightscout?.returnedGrantID {
            guard isReturnedSetup, grantID == returnedGrantID else { return false }
        }
        if let share = DirectWatchDexcomShareUploader.configuration(in: payload), let grantID = share.returnedGrantID {
            guard isReturnedSetup, grantID == returnedGrantID, share.revision == revision else { return false }
        }
        if isReturnedSetup, revision < uploadCoordinator.returnedUploadSettingsRevision { return false }
        let hasReturnedSettings = configured == false && receivedNightscout?.returnedGrantID != nil
            && receivedNightscout?.revision == revision
        let nightscout = !isReturnedSetup || hasReturnedSettings ? receivedNightscout : nil
        // Without a Dexcom setup, the general message says that uploads are off. The automatic mode has its own settings.
        let uploadSettings = DirectWatchAutoHandoff.GeneralUploadSettings(
            isEnabled: enabled, isAllowed: payload[DirectWatchUploadSettings.allowedKey] as? Bool,
            isForReturnedGrant: hasReturnedSettings && !autoHandoff.isEnabled, revision: revision,
            automaticRevision: autoHandoff.saved?.uploadRevision)
        let keepsAutoUploads = uploadSettings == .ignore
        // This message can arrive before the settings of the mode. Until those are here, nothing goes to the earlier address or account.
        if keepsAutoUploads, revision > autoHandoff.saved?.uploadRevision ?? .infinity, uploadCoordinator.hasOtherDestination(than: payload) {
            autoHandoff.compareUploadSettings(with: [revision])
        }
        let applyUploadSettings = { [self] in
            guard !keepsAutoUploads else { return }
            autoHandoff.uploadSettingsReplaced()
            uploadCoordinator.receiveConfiguration(payload, nightscout: nightscout, forReturnedGrant: isReturnedSetup)
        }
        let unavailableStatus = (payload["directWatchUnavailableReason"] as? String)
            .map { String(format: TextsDirectWatch.suspendedReasonFormat, $0) }
        let accepted = DirectWatchDualLinkPolicy.receiveWatchSetup(
            enabled: enabled,
            configuration: {
                (payload["directWatchConfiguration"] as? Data)
                    .flatMap { configuredRadio.decodeConfiguration($0) }
            },
            configured: configured, revision: revision, control: control,
            state: setupState,
            isValid: { configuredRadio.isValidConfiguration($0) },
            setupEffects: { configuredRadio.setupEffects($0, $1) },
            beginValidatedSetup: {
                if holdsReturnedSettings, !keepsAutoUploads, revision > uploadCoordinator.returnedUploadSettingsRevision {
                    uploadCoordinator.holdReturnedUploadConfiguration(at: revision)
                }
                if let phoneSyncDisabled = payload["directWatchPhoneSyncDisabled"] as? Bool {
                    UserDefaults.standard.set(phoneSyncDisabled, forKey: DirectWatchUploadSettings.blockPhoneSyncKey)
                }
                if let paused = payload["directWatchPhonePaused"] as? Bool, paused != phoneBLECollectionPaused {
                    phoneBLECollectionPaused = paused
                    log("Phone BLE collection paused=\(paused)")
                }
                if let unavailableStatus, status != unavailableStatus { log(unavailableStatus) }
            },
            finishValidatedSetup: {
                // A setup transfer also wakes collection. start() respects pause and suspension.
                start()
                updateMissedReadingNotification()
            },
            applyControl: applyCollectionControl,
            finishUnchangedSetup: { appliedID in
                if let appliedID { lastPublishedControlID = appliedID }
                applyUploadSettings()
                if isPaused { status = TextsDirectWatch.paused }
                else if let unavailableStatus { status = unavailableStatus }
            },
            applyChangedSetup: { applySetupChange($0, unavailableStatus: unavailableStatus, applyUploadSettings: applyUploadSettings) }
        )
        if accepted, let value = payload["directWatchLibreStandbyGeneration"] as? String {
            let confirmed = UUID(uuidString: value)
            if confirmed != confirmedStandbyGeneration {
                confirmedStandbyGeneration = confirmed
                UserDefaults.standard.set(confirmed?.uuidString, forKey: ConstantsDirectWatch.confirmedLibreStandbyKey)
            }
        }
        return accepted
    }

    private func applySetupChange(
        _ change: DirectWatchDualLinkPolicy.WatchSetupChange<DirectWatchConfiguredSetup>, unavailableStatus: String?,
        applyUploadSettings: () -> Void
    ) -> Bool {
        let next = change.configuration
        let previousState = storedState
        let previouslyPaused = isPaused
        let previousConnection = connectionIdentity
        if change.restartBluetooth { stop() }
        if change.credentialsChanged { configuredRadio.updateCredentials(for: next) }
        // Suspension stops collection but keeps the binding for the same transmitter and slot.
        if change.connectionChanged {
            configuredRadio.forgetSavedPeripheral()
            connectionIdentity = next?.connectionIdentity
        }
        if change.connectionChanged || change.sensorChanged {
            // A retained BLE target can be reused, but the previous sensor's connection time
            // must not count as a connection made for this sensor's new configuration.
            lastConnectedAt = nil
            configuredRadio.clearLastCompletedCycle()
        }
        configuration = next
        isConfigured = change.isConfigured
        sensorSessionBinding = sensorSessionBinding?.retained(for: next, isConfigured: change.isConfigured)
        if change.restartBluetooth { configuredRadio.applyConfiguration() }
        configurationRevision = change.revision
        // Apply configuration and any newer pause choice in one durable snapshot. In particular,
        // do not briefly start a newly received configuration whose accompanying choice is paused.
        let controlChanged = change.acceptedControl != nil
        if let acceptedControl = change.acceptedControl { collectionControl = acceptedControl }
        updateCollectionSessions()
        guard save() else {
            // Leave the revision retryable. Without rollback an identical retransmission would
            // look already applied even though the new setup had never reached the disk.
            restore(previousState)
            configuredRadio.applyConfiguration()
            return false
        }
        applyUploadSettings()
        if let acceptedControl = change.acceptedControl { lastPublishedControlID = acceptedControl.id }
        log("Configuration received, \(configuredRadio.setupDiagnostics(for: next))")
        if isPaused {
            stop()
            status = TextsDirectWatch.paused
        } else if next != nil && (change.restartBluetooth || controlChanged) { start() }
        else if let unavailableStatus { status = unavailableStatus }
        // Only a pause/resume command on the current connection gets feedback. Initial
        // configuration and a new transmitter binding remain silent.
        if controlChanged && previousConnection == connectionIdentity {
            publishCollectionFeedback(previouslyPaused: previouslyPaused)
        }
        return true
    }

    // MARK: - Automatic handoff

    /// Two radios of this Watch must not use the same sensor at once.
    private func startAfterAutoHandoff(_ radio: any DirectWatchSingleLinkRadio, for id: DirectWatchPolicyControls.Grant.ID) {
        startingRadio = autoHandoff.startOther { [weak self] in
            guard let self, let grant = self.liveSingleLinkGrant, grant.id == id, grant.radio === radio else { return false }
            // A return that comes first either ends this grant or fails, and then the radio is still needed.
            guard !self.retiringSingleLinkGrant, radio.start() else { return nil }
            // If this fails, a relaunch starts it again, which does no harm.
            self.setAwaitsStart(nil, for: id)
            return true
        }
        if startingRadio != nil { setAwaitsStart(true, for: id) }
    }

    private func setAwaitsStart(_ awaitsStart: Bool?, for id: DirectWatchPolicyControls.Grant.ID) {
        guard var restart = liveSingleLinkGrant?.restart, restart.id == id, restart.awaitsStart != awaitsStart else { return }
        restart.awaitsStart = awaitsStart
        _ = saveSingleLinkRestart(restart)
        liveSingleLinkGrant?.restart = restart
    }

    /// Nil when the manual collection already asks for the sensor. Otherwise the iPhone gets its answer only after that.
    func pendingStart(of id: DirectWatchPolicyControls.Grant.ID) -> Task<Bool, Never>? {
        liveSingleLinkGrant?.id == id && liveSingleLinkGrant?.restart.awaitsStart == true ? startingRadio : nil
    }

    private var canUseAutoHandoff: Bool {
        !storageFailed && !hasOtherCollection
    }

    private var hasOtherCollection: Bool {
        liveSingleLinkGrant != nil || isConfigured || configuration != nil
            || DirectWatchSingleLinkPolicy.collectingGrantID(onWatch: watchGrant) != nil
            || DirectWatchSingleLinkPolicy.pendingWatchReturnID(for: watchGrant) != nil
    }

    /// Nil while the storage fails. That is not another collection, so it must not turn the mode off.
    private var autoHandoffPermission: Bool? { storageFailed ? nil : canUseAutoHandoff }

    private func connectAutoHandoff() {
        autoHandoff.log = { [weak self] in self?.log($0) }
        autoHandoff.battery = {
            let device = WKInterfaceDevice.current()
            device.isBatteryMonitoringEnabled = true
            defer { device.isBatteryMonitoringEnabled = false }
            return device.batteryLevel < 0 ? "battery unknown" : "battery \(Int((device.batteryLevel * 100).rounded()))%"
        }
        autoHandoff.beforeSuspension = { work in
            let task = Task { @MainActor in await work() }
            // Keeps the app running while the block runs. It is called again, or only once, when the time is over.
            ProcessInfo.processInfo.performExpiringActivity(withReason: "Libre 2 first reading") { isExpired in
                if isExpired { task.cancel() }
                let finished = DispatchSemaphore(value: 0)
                Task.detached {
                    await task.value
                    finished.signal()
                }
                finished.wait()
            }
        }
        autoHandoff.isLow = { [weak self] in self?.isLow(at: .now, afterRelease: true) ?? false }
        autoHandoff.canAlertLow = { [weak self] in
            guard let self else { return false }
            return self.notificationsAllowed && DirectWatchAlertPolicy.mayNotify(collecting: true, lastPhoneContact: self.lastPhoneContactAt, now: .now)
                && self.isLow(at: .now, urgentEnabled: self.urgentLowNotificationsEnabled, lowEnabled: self.lowNotificationsEnabled)
        }
        autoHandoff.isAllowed = { [weak self] in self?.autoHandoffPermission }
        autoHandoff.onChange = { [weak self] in
            self?.objectWillChange.send()
            // watchOS may say only after the app was opened that it doesn't know the sensor.
            if self?.autoHandoff.state == .notMet { self?.meetSensorIfNeeded() }
        }
        autoHandoff.onStopped = { [weak self] in self?.sendAutoHandoffReport() }
        autoHandoff.deliver = { [weak self] in self?.acceptAutoHandoffReading($0, episode: $1) ?? false }
        autoHandoff.onEpisodeEnded = { [weak self] episode in
            guard let self else { return }
            DirectWatchCollectionSession.updateSingleLink(&self.collectionSessions, grantGeneration: episode, collecting: false, now: .now)
            self.save()
            self.updateMissedReadingNotification()
        }
    }

    /// Uses the limits of the Watch's alerts, but not its switches: without readings the iPhone can't alert either.
    /// - parameter afterRelease: also true when glucose falls so fast that it can be low before the next reading
    private func isLow(at now: Date, urgentEnabled: Bool = true, lowEnabled: Bool = true, afterRelease: Bool = false) -> Bool {
        let readings = readings + [unsavedReading].compactMap { $0 }
        guard let alerts = alertSettings, let prefix = autoHandoff.profile?.readingIDPrefix,
              let value = afterRelease ? DirectWatchAutoHandoff.glucoseAfterRelease(in: readings, prefix: prefix)
                : DirectWatchAutoHandoff.latestLiveReading(in: readings, prefix: prefix)?.effectiveGlucoseInMgDl else { return false }
        return DirectWatchAlertPolicy.level(value: value,
                                            urgent: DirectWatchAlertEntry.current(in: alerts.urgentLowSchedule, at: now),
                                            low: DirectWatchAlertEntry.current(in: alerts.lowSchedule, at: now),
                                            urgentEnabled: urgentEnabled, lowEnabled: lowEnabled) != nil
    }

    /// Returns false only when the reading could not be saved.
    private func acceptAutoHandoffReading(_ incoming: DirectWatchBgReading, episode: UUID) -> Bool {
        openArchive()
        // While the storage fails, a low must still be noticed.
        guard !hasOtherCollection else { return false }
        guard storedReading(withID: incoming.id) == nil else { return true }
        // The keychain can have been locked at launch.
        readUploadQueuesAgain()
        if !uploadCoordinator.cloudUploadEnabled, let revision = autoHandoff.saved?.uploadRevision {
            uploadCoordinator.restoreSingleLinkUploads(revision: revision)
        }
        var reading = incoming
        reading.watchAdjustment = autoHandoff.saved?.adjustment?.result(for: reading)
        let isSaved = storeAndDeliver(reading, collectionSessionId: episode, alerts: alertSettings, phoneSyncDisabled: false) { [self] in
            DirectWatchCollectionSession.updateSingleLink(&collectionSessions, grantGeneration: episode, collecting: true, now: .now)
            trimCollectionSessions()
        }
        if !reading.isWatchBackfill { unsavedReading = isSaved ? nil : reading }
        return isSaved
    }

    /// A queue that could not be read at launch can have newer settings than the saved state.
    private func readUploadQueuesAgain() {
        guard !storageFailed, uploadCoordinator.readQueuesAgain(in: readings, pendingIDs: pendingIDs), canUseAutoHandoff else { return }
        autoHandoff.compareUploadSettings(with: uploadCoordinator.settingsRevisions)
    }

    /// Handles the automatic part of any message from the iPhone.
    func receiveAutoHandoff(_ payload: [String: Any]) {
        guard openArchive() else { return }
        dropRefusedReadings(DirectWatchAutoHandoff.refusedReadings(in: payload, readings: readings, pendingIDs: pendingIDs))
        if let answer = DirectWatchAutoHandoff.MeetingAnswer.decode(payload) { receive(answer) }
        guard let message = DirectWatchAutoHandoff.PhoneMessage.decode(payload) else {
            // Any message wakes the app, so it can also find a silent link.
            autoHandoff.check("message")
            return
        }
        // It would refuse the settings.
        readUploadQueuesAgain()
        let missedReadingReference = autoHandoff.missedReadingReference
        defer {
            // An unchanged one keeps its notification, which may already have been shown.
            if autoHandoff.missedReadingReference != missedReadingReference { updateMissedReadingNotification() }
        }
        let isNewer = message.mode.revision > autoHandoff.saved?.record.mode.revision ?? 0
        let previousState = autoHandoff.state
        var received: DirectWatchAutoHandoffController.Settings?
        if canUseAutoHandoff, autoHandoff.acceptsSettings(of: message),
           let data = payload[DirectWatchAutoHandoff.PhoneMessage.settingsKey] as? Data,
           let settings = try? JSONDecoder().decode(GrantSettings.self, from: data), settings.isValid {
            received = uploadCoordinator.receiveAutomaticSettings(settings, savedRevision: autoHandoff.saved?.uploadRevision)
            if received?.wasRefused == true { log("Auto handoff: the upload settings were not accepted, asking for them again") }
        } else if let essentials = DirectWatchAutoHandoff.EssentialSettings.decode(payload) {
            received = .init(alerts: essentials.alerts, adjustment: essentials.adjustment, isComplete: false)
        }
        let sensor = DirectWatchAutoHandoff.KnownSensor.load()
        autoHandoff.receive(message, settings: received, knownPeripheralID: sensor?.uid == message.mode.sensorUID ? sensor?.peripheralID : nil,
                             isAllowed: autoHandoffPermission)
        autoHandoff.check("message")
        if received != nil { uploadCoordinator.retryPendingUploads() }
        // Without the mode, the Watch has no permission of its own to upload. The readings still reach the iPhone.
        if autoHandoff.isEnabled { requestNotificationAuthorization() } else { giveBackUploads() }
        if DirectWatchAutoHandoff.answersWithReport(isNewer: isNewer, isEnabled: message.mode.isEnabled, from: previousState, to: autoHandoff.state) {
            sendAutoHandoffReport()
        }
        meetSensorIfNeeded()
    }

    /// Once per opening, because the iPhone has no readings while the Watch looks for the sensor.
    func meetSensorIfNeeded() {
        // Just after opening, the iPhone is often not reachable yet.
        if let sensorFinder { return sensorFinder.isSearching ? askPhoneToLetGo() : () }
        guard isInForeground, canUseAutoHandoff, meetingRetry == nil, let sensor = autoHandoff.sensorToMeet,
              sensor.generation != searchedGeneration, let uid = autoHandoff.profile?.sensorUID else { return }
        searchedGeneration = sensor.generation
        hasAskedPhoneToLetGo = false
        log("Auto handoff: looking for the sensor")
        sensorFinder = DirectWatchSensorFinder(name: sensor.name, duration: DirectWatchAutoHandoff.Limits.meetingSearch, onStart: { [weak self] in
            self?.askPhoneToLetGo()
        }) { [weak self] id in
            guard let self else { return }
            self.sensorFinder = nil
            if let id {
                self.meetingRefusal = nil
                DirectWatchAutoHandoff.KnownSensor(uid: uid, peripheralID: id).save()
                self.autoHandoff.sensorMet(id, generation: sensor.generation)
            } else {
                self.log("Auto handoff: the sensor was not found")
            }
            if self.hasAskedPhoneToLetGo { _ = self.sendMeetingRequest(isFinished: true) }
            // Also after the iPhone let go: its pause can end early. It refuses the next one until enough time has passed.
            if id == nil { self.retryMeeting() } else { self.sendAutoHandoffReport() }
        }
    }

    /// When the iPhone keeps the sensor, this search can't succeed and doesn't count.
    private func receive(_ answer: DirectWatchAutoHandoff.MeetingAnswer) {
        guard sensorFinder != nil, answer.generation == searchedGeneration else { return }
        log("Auto handoff: the iPhone doesn't let go of the sensor, \(answer.refusal.rawValue)")
        meetingRefusal = answer.refusal
        guard answer.refusal.endsSearch else { return }
        hasAskedPhoneToLetGo = false
        sensorFinder?.stop()
    }

    private func retryMeeting() {
        searchedGeneration = nil
        meetingRetry?.cancel()
        guard isInForeground else { return meetingRetry = nil }
        meetingRetry = Task { [weak self] in
            do { try await Task.sleep(for: .seconds(DirectWatchAutoHandoff.Limits.meetingRetryAfter)) } catch { return }
            self?.meetingRetry = nil
            self?.meetSensorIfNeeded()
        }
    }

    private func askPhoneToLetGo() {
        guard !hasAskedPhoneToLetGo, sendMeetingRequest(isFinished: false) else { return }
        hasAskedPhoneToLetGo = true
        // The search can have run for a while, but the pause of the iPhone starts now.
        sensorFinder?.startTime()
        log("Auto handoff: asked the iPhone to let go of the sensor")
    }

    private func sendMeetingRequest(isFinished: Bool) -> Bool {
        let session = WCSession.default
        guard let generation = searchedGeneration, session.activationState == .activated, session.isReachable else { return false }
        session.sendMessage(DirectWatchAutoHandoff.MeetingRequest(generation: generation, isFinished: isFinished).payload,
                            replyHandler: nil, errorHandler: nil)
        return true
    }

    private var autoHandoffReport: [String: Any] {
        archive.isRead ? autoHandoff.report(hasNoUploadSettings: uploadCoordinator.hasNoSettings)?.payload ?? [:] : [:]
    }

    /// The iPhone waits for the report that the mode is off. It must also arrive when the iPhone is away now.
    private func sendAutoHandoffReport() {
        let session = WCSession.default
        let payload = autoHandoffReport
        guard !payload.isEmpty, session.activationState == .activated else { return }
        if session.isReachable {
            session.sendMessage(payload, replyHandler: nil, errorHandler: { [weak self] _ in
                // With the state of that moment, which can be newer.
                DispatchQueue.main.async { if let payload = self?.autoHandoffReport { session.transferUserInfo(payload) } }
            })
        } else { session.transferUserInfo(payload) }
    }

    // MARK: - App lifecycle

    func start() {
        guard collectionIsEnabled, let configuration, configuredRadio.isValidConfiguration(configuration), !storageFailed else { return }
        autoHandoff.turnOff("another Watch collection started")
        uploadCoordinator.retryPendingUploads()
        requestNotificationAuthorization()
        configuredRadio.start()
    }

    private func stop() {
        configuredRadio.stop()
        clearNotifications(ConstantsDirectWatch.notificationIDs)
    }

    func foreground() {
        openArchive()
        configuredRadio.foreground()
        log("App active, status=\(status)")
        scheduleStalledReconnectCheck(trigger: "foreground")
        autoHandoff.foreground()
        if !isInForeground { (searchedGeneration, meetingRefusal) = (nil, nil) }
        isInForeground = true
        meetSensorIfNeeded()
        if collectionIsEnabled { start() }
        sync()
    }

    func background() {
        configuredRadio.background()
        log("App entered background, status=\(status)")
        isInForeground = false
        meetingRetry?.cancel()
        meetingRetry = nil
        sensorFinder?.stop()
        autoHandoff.background()
        flushJournal()
    }

    @MainActor func handleBluetoothBackground() async {
        defer { flushJournal() }
        log("Bluetooth background task started")
        // Without its request nothing may wake the app again, so this wake is used to try again.
        for _ in 0..<10 where !openArchive() { try? await Task.sleep(for: .seconds(1)) }
        if activeSingleLink?.restart.awaitsStart == true {
            // Without its request nothing would wake the app again.
            await autoHandoff.waitUntilStopped()
            try? await Task.sleep(for: .milliseconds(500))
        }
        if !retiringSingleLinkGrant, let grant = activeSingleLink {
            func isCurrent() -> Bool {
                !Task.isCancelled && singleLinkReset == nil && !retiringSingleLinkGrant && activeSingleLink?.id == grant.id
                    && activeSingleLink?.radio === grant.radio
            }
            log("Bluetooth wake routed to active single-link collection")
            await recoverStalledReconnect(trigger: "Bluetooth wake")
            guard isCurrent() else { return }
            await grant.radio.handleBluetoothWake(isCurrent: isCurrent, log: log)
            guard isCurrent() else { return }
            uploadCoordinator.retryPendingUploads()
            sync()
            log("Bluetooth background task completed, single-link collection active")
            return
        }
        stateAtFrameSync = nil
        await autoHandoff.handleWake()
        guard collectionIsEnabled else {
            // The iPhone heard all of it with the reading of this wake.
            if stateAtFrameSync == nil || stateAtFrameSync != autoHandoff.state { sync() }
            log("Bluetooth background task completed, collection inactive")
            return
        }
        configuredRadio.connect()
        uploadCoordinator.retryPendingUploads()
        // Keep the granted task alive briefly for the asynchronous auth/time/glucose exchange.
        // This does not extend watchOS's Bluetooth budget or create additional runtime.
        for _ in 0..<15 {
            if Task.isCancelled || !collectionIsEnabled { break }
            do { try await Task.sleep(nanoseconds: 1_000_000_000) } catch { break }
            if configuredRadio.backgroundReadFinished && !uploadCoordinator.isUploading { break }
        }
        sync()
        log("Bluetooth background task completed")
    }

    private var resettableSingleLinkGrant: LiveSingleLinkGrant? {
        guard singleLinkReset == nil, !retiringSingleLinkGrant, let grant = activeSingleLink, grant.radio.canReset else { return nil }
        return grant
    }

    var singleLinkResetGrantID: DirectWatchPolicyControls.Grant.ID? { resettableSingleLinkGrant?.id }

    private func lastFreshReading(for grant: LiveSingleLinkGrant) -> DirectWatchBgReading? {
        readings.first {
            !$0.isWatchBackfill &&
                $0.belongsToSingleLinkCollection(grant.id.generation, physicalSensorSessionID: grant.radio.physicalSensorSessionId)
        }
    }

    private func stalledReconnectCandidate() -> (grant: LiveSingleLinkGrant, peripheralID: UUID, reading: DirectWatchBgReading, deadline: Date)? {
        guard let grant = resettableSingleLinkGrant, let peripheralID = grant.restart.peripheralID,
              let reading = lastFreshReading(for: grant),
              let deadline = DirectWatchSingleLinkPolicy.stalledReconnectDeadline(
                isReconnecting: grant.radio.connection.state == .reconnecting, lastFreshReading: reading,
                attemptedForReadingID: grant.restart.stalledReconnectAttemptedForReadingID
              ) else { return nil }
        return (grant, peripheralID, reading, deadline)
    }

    private func scheduleStalledReconnectCheck(trigger: String = "Bluetooth state") {
        stalledReconnectCheck?.cancel()
        stalledReconnectCheck = nil
        guard let candidate = stalledReconnectCandidate() else { return }
        let delay = candidate.deadline.timeIntervalSinceNow
        if trigger == "Bluetooth state" {
            log("Libre stalled reconnect check scheduled, eligibleAt=\(candidate.deadline.ISO8601Format())")
        }
        stalledReconnectCheck = Task { [weak self] in
            // A timer can become due during suspension. Foreground and Bluetooth wakes also check it.
            if delay > 0 {
                do { try await Task.sleep(for: .seconds(delay)) } catch { return }
            }
            guard !Task.isCancelled, let self else { return }
            self.stalledReconnectCheck = nil
            await self.recoverStalledReconnect(trigger: delay > 0 ? "timer" : trigger)
        }
    }

    private func recoverStalledReconnect(trigger: String) async {
        guard !Task.isCancelled, let candidate = stalledReconnectCandidate(), candidate.deadline <= .now else { return }
        var restart = candidate.grant.restart
        // Record the attempt before touching Bluetooth, so a relaunch cannot repeat it.
        restart.stalledReconnectAttemptedForReadingID = candidate.reading.id
        let grant = candidate.grant.id.generation.uuidString.prefix(8)
        guard saveSingleLinkRestart(restart) else {
            log("Libre stalled reconnect recovery skipped, grant=\(grant), could not save attempt")
            return
        }
        liveSingleLinkGrant?.restart = restart
        let overdueSeconds = Int(max(0, -candidate.deadline.timeIntervalSinceNow))
        log("Libre stalled reconnect recovery started, grant=\(grant), trigger=\(trigger), overdue=\(overdueSeconds)s")
        recoveringStalledReconnect = true
        let retry = Task {
            guard !self.retiringSingleLinkGrant, self.activeSingleLink?.id == candidate.grant.id else { return false }
            return await candidate.grant.radio.retryStalledReconnect(peripheralID: candidate.peripheralID)
        }
        singleLinkReset = retry
        let submitted = await retry.value
        singleLinkReset = nil
        recoveringStalledReconnect = false
        if submitted {
            log("Libre stalled reconnect submitted a known peripheral connect, grant=\(grant)")
        } else {
            log("Libre stalled reconnect did not submit a connect, grant=\(grant), waiting for the next usable Bluetooth or app wake")
            if !retiringSingleLinkGrant, let current = activeSingleLink, current.id == candidate.grant.id {
                var restart = current.restart
                restart.stalledReconnectAttemptedForReadingID = nil
                if saveSingleLinkRestart(restart) { liveSingleLinkGrant?.restart = restart }
            }
        }
        flushJournal()
    }

    func resetSingleLinkBluetoothConnection(for id: DirectWatchPolicyControls.Grant.ID) async -> Bool {
        guard let grant = resettableSingleLinkGrant, grant.id == id else { return false }
        let reset = Task {
            await DirectWatchSingleLinkPolicy.resetWatchConnection(
                id, current: { self.watchGrant },
                // Return fences the saved phase before joining this task. Revocation detaches first.
                hasCurrentRadio: { self.activeSingleLink?.radio === grant.radio },
                prepare: { await grant.radio.prepareForReset() },
                startDiscovery: { grant.radio.startAfterReset() }
            )
        }
        singleLinkReset = reset
        defer { singleLinkReset = nil }
        log("Single-link Bluetooth Reset requested")
        let started = await reset.value
        log(started ? "Single-link Bluetooth Reset submitted discovery" : "Single-link Bluetooth Reset ended before discovery")
        return started
    }

    @discardableResult func resetBluetoothConnection() -> Bool {
        guard DirectWatchPolicyControls.canReset(collectionAllowed: collectionIsEnabled, storageFailed: storageFailed) else { return false }
        return configuredRadio.resetBluetoothConnection()
    }

    func setConfiguredRadioStatus(_ status: String) { self.status = status }

    func recordConfiguredConnection(at date: Date) { lastConnectedAt = date }

    // MARK: - Readings and local notifications

    /// Called only by live message receipts and replies, never delayed background transfers.
    /// Keep missed-reading delivery outside the sixty-second phone contact window even when
    /// watchOS suspends the app before the next transmitter cycle.
    func recordLivePhoneContact(at date: Date = .now) {
        lastPhoneContactAt = date
        // Preserve recent contact across a Watch process restart. A delayed transfer cannot
        // update this value, and no explicit disk flush is needed on the live-message path.
        UserDefaults.standard.set(date, forKey: ConstantsDirectWatch.lastPhoneContactKey)
        clearNotifications(ConstantsDirectWatch.glucoseNotificationIDs)
        UNUserNotificationCenter.current().removeDeliveredNotifications(withIdentifiers: DirectWatchCompatibility.missedReadingNotificationIDs)
        updateMissedReadingNotification()
    }

    private func readNotificationPermission() {
        UNUserNotificationCenter.current().getNotificationSettings { [weak self] settings in
            let isAllowed = settings.authorizationStatus == .authorized
            DispatchQueue.main.async { self?.notificationsAllowed = isAllowed }
        }
    }

    private func requestNotificationAuthorization() {
        guard !requestedNotifications,
              urgentLowNotificationsEnabled || lowNotificationsEnabled || missedReadingNotificationsEnabled else { return }
        requestedNotifications = true
        UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound]) { [weak self] allowed, error in
            DispatchQueue.main.async {
                self?.notificationsAllowed = allowed
                self?.log("Local notifications allowed=\(allowed), error=\(error?.localizedDescription ?? "none")")
                if allowed { self?.updateMissedReadingNotification() }
            }
        }
    }

    private func clearNotifications(_ identifiers: [String]) {
        let center = UNUserNotificationCenter.current()
        center.removePendingNotificationRequests(withIdentifiers: identifiers)
        center.removeDeliveredNotifications(withIdentifiers: identifiers)
    }

    func setUrgentLowNotificationsEnabled(_ enabled: Bool) {
        urgentLowNotificationsEnabled = enabled
        UserDefaults.standard.set(enabled, forKey: ConstantsDirectWatch.urgentLowNotificationsKey)
        if !enabled { clearNotifications(["directWatch.urgentLow"]) }
        else { requestNotificationAuthorization() }
    }

    func setLowNotificationsEnabled(_ enabled: Bool) {
        lowNotificationsEnabled = enabled
        UserDefaults.standard.set(enabled, forKey: ConstantsDirectWatch.lowNotificationsKey)
        if !enabled { clearNotifications(["directWatch.low"]) }
        else { requestNotificationAuthorization() }
    }

    func setMissedReadingNotificationsEnabled(_ enabled: Bool) {
        guard enabled != missedReadingNotificationsEnabled else { return }
        missedReadingNotificationsEnabled = enabled
        missedReadingNotificationsTurnedOnAt = enabled ? .now : nil
        UserDefaults.standard.set(enabled, forKey: ConstantsDirectWatch.missedReadingNotificationsKey)
        log("Missed reading notifications enabled=\(enabled)")
        if !enabled { clearNotifications(DirectWatchCompatibility.missedReadingNotificationIDs) }
        else { requestNotificationAuthorization() }
        updateMissedReadingNotification()
    }

    /// Use Watch receipt time, never phone sync time. A new session starts its own deadline
    /// even if it has not collected a first reading. Opening a screen cannot restart it.
    private func updateMissedReadingNotification() {
        let center = UNUserNotificationCenter.current()
        center.removePendingNotificationRequests(withIdentifiers: DirectWatchCompatibility.missedReadingNotificationIDs)
        // The automatic mode goes on without storage.
        guard missedReadingNotificationsEnabled, !storageFailed || autoHandoff.isEnabled else { return }
        let collectedAt = currentReadings().first { !$0.isWatchBackfill }?.watchCollectedAt
        let reference: Date
        if let activeSingleLink, activeSingleLink.alerts != nil {
            reference = max(activeSingleLink.activatedAt, collectedAt ?? .distantPast)
        } else if autoHandoff.isEnabled {
            guard autoHandoff.alerts != nil, let last = autoHandoff.missedReadingReference,
                  // Without this, each start of the app would show it again.
                  DirectWatchAlertPolicy.schedulesMissedReading(
                    deadline: DirectWatchAlertPolicy.missedReadingDeadline(collectedAt: last, lastPhoneContact: lastPhoneContactAt),
                    turnedOnAt: missedReadingNotificationsTurnedOnAt, now: .now) else { return }
            reference = last
        } else {
            guard collectionIsEnabled, configuration != nil,
                  let configuredReference = [collectedAt, collectionResumedAt, collectionSessions.last?.startedAt]
                    .compactMap({ $0 }).max() else { return }
            reference = configuredReference
        }
        let content = UNMutableNotificationContent()
        content.title = TextsDirectWatch.noRecentReading
        content.body = TextsDirectWatch.checkConnection
        content.sound = .default
        let deadline = DirectWatchAlertPolicy.missedReadingDeadline(collectedAt: reference, lastPhoneContact: lastPhoneContactAt)
        center.add(UNNotificationRequest(identifier: "directWatch.missed", content: content,
                                        trigger: UNTimeIntervalNotificationTrigger(timeInterval: max(1, deadline.timeIntervalSinceNow), repeats: false)))
    }

    private func acceptSingleLinkReading(
        _ incoming: DirectWatchBgReading, from radio: any DirectWatchSingleLinkRadio, grantID: DirectWatchPolicyControls.Grant.ID
    ) {
        // A guarded automatic reset may find that Bluetooth has just recovered. Keep a sample
        // already delivered by the valid radio while its teardown check runs.
        guard singleLinkReset == nil || recoveringStalledReconnect,
              let activeSingleLink, activeSingleLink.id == grantID, activeSingleLink.radio === radio else {
            log("Single-link reading skipped: grant or radio unavailable")
            return
        }
        guard incoming.physicalSensorSessionId == radio.physicalSensorSessionId, storedReading(withID: incoming.id) == nil else {
            log("Single-link reading skipped: session mismatch or duplicate")
            return
        }
        guard DirectWatchCollectionSession.permitsBackfill(incoming, startedAt: activeSingleLink.collectionStartedAt) else { return }
        var reading = incoming
        reading.watchAdjustment = activeSingleLink.restart.watchCollectionAdjustment?.result(for: reading)
        let rearmedRecovery = !reading.isWatchBackfill && activeSingleLink.restart.stalledReconnectAttemptedForReadingID
            .map { $0 == lastFreshReading(for: activeSingleLink)?.id } == true
        let saved = storeAndDeliver(reading, collectionSessionId: grantID.generation, alerts: alertSettings,
                                    phoneSyncDisabled: activeSingleLink.settings?.phoneSyncDisabled == true) { [self] in
            // An upgraded collecting grant gains a run with its first newly saved sample.
            if collectionSessions.last?.id != grantID.generation {
                DirectWatchCollectionSession.updateSingleLink(&collectionSessions, grantGeneration: grantID.generation,
                                                              collecting: true, now: activeSingleLink.collectionStartedAt)
                trimCollectionSessions()
            }
        }
        guard saved, !retiringSingleLinkGrant else { return }
        if rearmedRecovery { log("Libre stalled reconnect recovery rearmed after a fresh Watch reading") }
        radio.readCurrentPeripheralID { [weak self, weak radio] peripheralID in
            guard let self, let radio, self.singleLinkReset == nil, !self.retiringSingleLinkGrant,
                  let grant = self.activeSingleLink, grant.id == grantID, grant.radio === radio,
                  grant.restart.peripheralID != peripheralID, (try? self.readSingleLinkRestart()) == grant.restart else { return }
            var restart = grant.restart
            restart.peripheralID = peripheralID
            if self.saveSingleLinkRestart(restart) {
                self.liveSingleLinkGrant?.restart = restart
                self.scheduleStalledReconnectCheck()
            }
        }
    }

    var readingsWithinSessions: [DirectWatchBgReading] {
        DirectWatchCollectionSession.readingsWithinSessions(readings, sessions: collectionSessions)
    }

    func configuredBackfillContext(for sensorSessionID: String) -> (startedAt: Date, readingTimes: [Date])? {
        guard let session = collectionSessions.last, session.endedAt == nil, session.connection == connectionIdentity,
              session.connection != nil else { return nil }
        let times = readings.compactMap { reading in
            reading.collectionSessionId == session.id && reading.physicalSensorSessionId == sensorSessionID &&
                reading.timeStamp >= session.startedAt ? reading.timeStamp : nil
        }
        return (session.startedAt, times)
    }

    @discardableResult func acceptConfiguredReading(_ incoming: DirectWatchBgReading) -> Bool {
        var reading = incoming
        if reading.watchCollectedAt == nil { reading.watchCollectedAt = Date() }
        guard collectionIsEnabled, let admittedConfiguration = configuration else { return false }
        let sessionId = activePhysicalSensorSessionId
        if reading.watchBackfilled == true {
            guard let session = collectionSessions.last, session.endedAt == nil,
                  DirectWatchCollectionSession.permitsBackfill(reading, startedAt: session.startedAt) else { return false }
            // A live replay can differ from its history packet by a few seconds.
            guard sessionId == reading.physicalSensorSessionId,
                  !readings.contains(where: {
                      $0.physicalSensorSessionId == sessionId &&
                          abs($0.timeStamp.timeIntervalSince(reading.timeStamp)) < ConstantsDirectWatch.nativeReadingDuplicateWindow
                  }) else { return false }
        }
        let admittedBinding = SensorSessionBinding(physicalSensorSessionId: reading.physicalSensorSessionId,
            connection: admittedConfiguration.connectionIdentity, sensorStartDate: admittedConfiguration.sensorStartDate)
        if let stored = storedReading(withID: reading.id) {
            // A validated replay can recover a missing binding without staging another upload.
            guard sessionId == nil, stored.physicalSensorSessionId == reading.physicalSensorSessionId else { return false }
            let previousBinding = sensorSessionBinding
            sensorSessionBinding = admittedBinding
            if save() { updateMissedReadingNotification() }
            else { sensorSessionBinding = previousBinding }
            return false
        }
        let collectionSessionId = collectionSessions.last.flatMap { $0.endedAt == nil ? $0.id : nil }
        let alerts = alertSettings
        let saved = storeAndDeliver(reading, collectionSessionId: collectionSessionId, alerts: alerts,
            phoneSyncDisabled: UserDefaults.standard.bool(forKey: DirectWatchUploadSettings.blockPhoneSyncKey)) { [self] in
            if sessionId == nil { sensorSessionBinding = admittedBinding }
        }
        if !saved { configuredRadio.stopScanning() }
        return saved
    }

    private func recordFirstReading(of reading: DirectWatchBgReading) {
        guard let index = collectionSessions.indices.last, collectionSessions[index].endedAt == nil,
              collectionSessions[index].id == reading.collectionSessionId, collectionSessions[index].firstReadingID == nil,
              !readings.contains(where: { $0.collectionSessionId == collectionSessions[index].id }) else { return }
        // Older sessions without this field retain their existing, unknown first boundary.
        collectionSessions[index].firstReadingID = reading.id
    }

    @discardableResult private func storeAndDeliver(_ incoming: DirectWatchBgReading, collectionSessionId: UUID?,
                                                    alerts: GrantSettings.Alerts?, phoneSyncDisabled: Bool,
                                                    updateSession: () -> Void) -> Bool {
        var reading = incoming
        reading.collectionSessionId = collectionSessionId
        let phoneReachable = WCSession.default.activationState == .activated && WCSession.default.isReachable
        let isAutomatic = reading.isAutomatic == true
        let ownership = isAutomatic
            ? uploadCoordinator.stageAutomaticReading(reading, alongside: readings, phoneReachable: phoneReachable,
                                                      services: stagingUploadServices, spacing: autoHandoff.saved?.uploadSpacing)
            : uploadCoordinator.stageReading(reading, alongside: readings,
                phoneReachable: phoneReachable, phoneSyncDisabled: phoneSyncDisabled, services: stagingUploadServices)
        reading.watchNightscoutOwned = ownership.nightscout
        reading.watchDexcomShareOwned = ownership.dexcomShare
        guard commit(reading, updateSession: updateSession) else {
            // The automatic mode goes on, so its earlier alerts stay.
            if isAutomatic { updateMissedReadingNotification() } else { clearNotifications(ConstantsDirectWatch.notificationIDs) }
            // A low must be noticed also when it can't be saved.
            alertIfLow(reading, alerts: alerts)
            // The user can have changed it since the launch. It counts for the next reading.
            readNotificationPermission()
            return false
        }
        if isAutomatic || ownership.nightscout || ownership.dexcomShare {
            uploadCoordinator.reconcileStagedReadings(in: [reading])
            uploadCoordinator.retryPendingUploads()
        }
        let nightscout = uploadCoordinator.nightscoutUploader
        let share = uploadCoordinator.dexcomShareUploader
        // For an automatic reading, the ownership only says that it is left out.
        let queued = isAutomatic ? DirectWatchUploadOwnership(nightscout: nightscout.readingStatus(forId: reading.id) == .pending,
                                                              dexcomShare: share.readingStatus(forId: reading.id) == .pending) : ownership
        log("Cloud upload route: measuredAt=\(reading.timeStamp.ISO8601Format()), iPhoneReachable=\(phoneReachable), phoneSyncDisabled=\(phoneSyncDisabled), enabled=\(uploadCoordinator.cloudUploadEnabled), Nightscout(queued=\(queued.nightscout), ready=\(nightscout.isReady), scheduleActive=\(nightscout.scheduleIsActive), pending=\(nightscout.pendingCount)), DexcomShare(queued=\(queued.dexcomShare), ready=\(share.isReady), scheduleActive=\(share.scheduleIsActive), pending=\(share.pendingCount))")
        reportStoredReading(reading)
        updateMissedReadingNotification()
        alertIfLow(reading, alerts: alerts)
        if isAutomatic { syncOnce() } else { sync() }
        return true
    }

    /// Once for all readings of a frame, which arrive together.
    private func syncOnce() {
        guard !isSyncPlanned else { return }
        isSyncPlanned = true
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.isSyncPlanned = false
            self.stateAtFrameSync = self.autoHandoff.state
            self.sync()
        }
    }

    private func alertIfLow(_ reading: DirectWatchBgReading, alerts: GrantSettings.Alerts?) {
        let now = Date()
        if let alerts, DirectWatchAlertPolicy.mayNotify(collecting: collectionIsEnabled || liveSingleLinkGrant != nil || autoHandoff.isHolding,
                                                       lastPhoneContact: lastPhoneContactAt, now: now),
           let alert = DirectWatchAlertPolicy.glucoseAlert(value: reading.effectiveGlucoseInMgDl, measuredAt: reading.timeStamp, now: now,
                isBackfill: reading.isWatchBackfill,
                urgent: DirectWatchAlertEntry.current(in: alerts.urgentLowSchedule, at: now),
                low: DirectWatchAlertEntry.current(in: alerts.lowSchedule, at: now),
                urgentEnabled: urgentLowNotificationsEnabled, lowEnabled: lowNotificationsEnabled,
                lastUrgent: lastUrgentLowAlert, lastLow: lastLowAlert) {
            let value = alerts.isMgDl ? String(format: "%.0f mg/dL", reading.effectiveGlucoseInMgDl)
                : String(format: "%.1f mmol/L", reading.effectiveGlucoseInMgDl / 18)
            notify(title: alert == .urgentLow ? TextsDirectWatch.urgentLowGlucose : TextsDirectWatch.lowGlucose,
                   body: value, identifier: "directWatch.\(alert.rawValue)")
            if alert == .urgentLow {
                lastUrgentLowAlert = now
                UserDefaults.standard.set(now, forKey: ConstantsDirectWatch.lastUrgentLowAlertKey)
            } else {
                lastLowAlert = now
                UserDefaults.standard.set(now, forKey: ConstantsDirectWatch.lastLowAlertKey)
            }
        }
    }

    private func storedReading(withID id: String) -> DirectWatchBgReading? {
        readings.first { $0.id == id }
    }

    /// Save the reading and pending ID together. Restore staged state if the atomic write fails.
    private func commit(_ reading: DirectWatchBgReading, updateSession: () -> Void) -> Bool {
        let previousReadings = readings
        let previousPending = pendingIDs
        let previousSessions = collectionSessions
        let previousBinding = sensorSessionBinding
        updateSession()
        recordFirstReading(of: reading)
        readings.append(reading)
        readings.sort { $0.timeStamp > $1.timeStamp }
        pendingIDs.insert(reading.id)
        readings.removeAll { $0.timeStamp < Date().addingTimeInterval(-ConstantsDirectWatch.localReadingRetention) && !pendingIDs.contains($0.id) }
        guard save() else {
            if reading.isAutomatic == true || reading.watchNightscoutOwned == true || reading.watchDexcomShareOwned == true {
                uploadCoordinator.reconcileStagedReadings(in: [])
            }
            readings = previousReadings
            pendingIDs = previousPending
            collectionSessions = previousSessions
            sensorSessionBinding = previousBinding
            storageFailed = true
            return false
        }
        return true
    }

    private func reportStoredReading(_ reading: DirectWatchBgReading) {
        status = TextsDirectWatch.readingReceived
        let adjustment = reading.watchAdjustment?.adjustedValue.map { ", adjusted mg/dL=\($0)" } ?? ""
        log("Stored Watch reading at \(reading.timeStamp), mg/dL=\(reading.mgDl)\(adjustment), backfill=\(reading.isWatchBackfill), pending=\(pendingCount)")
    }

    private func notify(title: String, body: String, identifier: String) {
        let content = UNMutableNotificationContent()
        content.title = title
        content.body = body
        content.sound = .default
        UNUserNotificationCenter.current().add(UNNotificationRequest(identifier: identifier, content: content, trigger: nil))
        log("Local alert queued: \(identifier), \(body)")
    }

    var connectionEventPayload: [String: Any] {
        guard isConfigured, let connectionIdentity, let lastConnectedAt else { return [:] }
        return DirectWatchConnectionEvent(connection: connectionIdentity, connectedAt: lastConnectedAt,
                                          controlID: collectionControl?.id).payload
    }

    // MARK: - Phone sync and diagnostics

    func sendStatus(replyHandler: @escaping ([String: Any]) -> Void = { _ in }) {
        let session = WCSession.default
        guard session.activationState == .activated, session.isReachable else { return }
        var payload: [String: Any] = ["directWatchStatus": "\(status); pending=\(pendingCount)"]
        payload.merge(uploadCoordinator.statusPayload, uniquingKeysWith: { _, new in new })
        payload.merge(collectionControl?.payload ?? [:], uniquingKeysWith: { _, new in new })
        payload.merge(connectionEventPayload, uniquingKeysWith: { _, new in new })
        payload.merge(autoHandoffReport, uniquingKeysWith: { _, new in new })
        if !retiringSingleLinkGrant, let grant = activeSingleLink {
            let report = DirectWatchMessages.SingleLinkStatus(id: grant.id, connection: grant.radio.connection, reportedAt: .now)
            payload.merge(report.payload, uniquingKeysWith: { _, new in new })
        }
        session.sendMessage(DirectWatchCompatibility.outgoing(payload), replyHandler: replyHandler, errorHandler: nil)
    }

    /// Live messages provide immediate delivery. Queued transfers survive a missing phone.
    /// Keep only one live reading batch in flight, falling back after a bounded reply timeout.
    func sync() {
        publishCollectionControl()
        sendStatus { [weak self] response in
            DispatchQueue.main.async {
                guard let self else { return }
                self.recordLivePhoneContact()
                self.receiveAutoHandoff(DirectWatchMessages.processInboundPayload(response, receiveControl: self.receiveCollectionControl))
            }
        }
        offerLatestReadingContext()
        sendPendingBatch()
    }

    /// At once, because watchOS can suspend the app after this answer. It ends when each reading is confirmed, refused or deferred.
    private func sendNextBatch() {
        // First the rest of the answer is handled, which can defer readings.
        DispatchQueue.main.async { [weak self] in
            self?.lastSync = .distantPast
            self?.sendPendingBatch()
        }
    }

    private func sendPendingBatch() {
        let session = WCSession.default
        if let id = liveSyncID, let startedAt = liveSyncStartedAt, Date().timeIntervalSince(startedAt) >= DirectWatchCollectionPolicy.liveSyncReplyTimeout {
            expireLiveSync(id)
            return
        }
        guard session.activationState == .activated, liveSyncID == nil, Date().timeIntervalSince(lastSync) > 5 else { return }
        guard let batch = pendingBatch() else { return }
        let payload = batch.payload
        lastSync = Date()
        if session.isReachable {
            let id = UUID()
            liveSyncID = id
            liveSyncStartedAt = .now
            liveSyncTimeout?.invalidate()
            liveSyncTimeout = scheduleDirectWatchTimer(after: DirectWatchCollectionPolicy.liveSyncReplyTimeout) { [weak self] in
                self?.expireLiveSync(id)
            }
            log("Sending live batch, count=\(batch.count)")
            session.sendMessage(DirectWatchCompatibility.outgoing(payload), replyHandler: { [weak self] response in
                DispatchQueue.main.async {
                    guard let self else { return }
                    self.recordLivePhoneContact()
                    let isCurrentBatch = self.liveSyncID == id
                    self.finishLiveSync(id)
                    let response = DirectWatchMessages.processInboundPayload(
                        response, receiveControl: self.receiveCollectionControl, acknowledgeReadings: self.acknowledgeReadings
                    )
                    self.receiveAutoHandoff(response)
                    // A late save acknowledgement is still valid. Rejections from an older
                    // attempt should not delay a batch that was sent after it timed out.
                    guard isCurrentBatch else { return }
                    if let ids = response["directWatchUnacknowledged"] as? [String] {
                        self.deferUnacknowledgedReadings(ids)
                    } else if (response["directWatchAcknowledged"] as? [String])?.isEmpty == true {
                        self.log("Phone did not acknowledge batch, verify active sensor and native transmitter configuration")
                    }

                }
            }, errorHandler: { [weak self] error in
                DispatchQueue.main.async {
                    guard let self, self.liveSyncID == id else { return }
                    self.finishLiveSync(id)
                    self.log("Live sync failed: \(error.localizedDescription)")
                    self.queuePendingBatch()
                }
            })
        } else { queueBatch(payload) }
    }

    private func offerLatestReadingContext() {
        guard !readingContextInFlight, WCSession.default.activationState == .activated else { return }
        let grantGeneration = activeSingleLink?.id.generation
        // Select the latest in this collection scope before checking whether it is still pending.
        let latest = currentReadings().first { grantGeneration == nil || $0.collectionSessionId == grantGeneration }
        guard let reading = latest, pendingIDs.contains(reading.id), reading.id != lastReadingContextSubmissionID,
              let data = encodeForPhone([reading]) else { return }
        let readingID = reading.id
        readingContextInFlight = true
        let complete: @MainActor @Sendable (Bool) -> Void = { [weak self] submitted in
            guard let self else { return }
            self.readingContextInFlight = false
            guard submitted else {
                self.log("Latest reading context submission failed")
                return
            }
            self.lastReadingContextSubmissionID = readingID
            self.log("Submitted latest reading context")
            self.offerLatestReadingContext()
        }
        readingContextQueue.async {
            let session = WCSession.default
            var submitted = false
            if session.activationState == .activated {
                let context = DirectWatchCompatibility.outgoing(["directWatchReadings": data])
                submitted = (try? session.updateApplicationContext(context)) != nil
            }
            let didSubmit = submitted
            DispatchQueue.main.async { complete(didSubmit) }
        }
    }

    // A late reply can still acknowledge its own saved identities, but must not end a newer
    // batch's timeout. The UUID scopes completion independently of the actual reading IDs.
    private func finishLiveSync(_ id: UUID) {
        guard liveSyncID == id else { return }
        liveSyncTimeout?.invalidate()
        liveSyncTimeout = nil
        liveSyncID = nil
        liveSyncStartedAt = nil
    }

    private func expireLiveSync(_ id: UUID) {
        guard liveSyncID == id else { return }
        finishLiveSync(id)
        log("Live sync reply overdue, retaining readings and using queued transfer")
        queuePendingBatch()
    }

    /// The phone can still import this sensor's history after a confirmed handback.
    private var singleLinkSyncSensorID: String? {
        if let activeSingleLink { return activeSingleLink.radio.physicalSensorSessionId }
        guard let returnedUploadGrantID else { return nil }
        return readings.first { $0.collectionSessionId == returnedUploadGrantID.generation }?.physicalSensorSessionId
    }

    /// An unanswered or rejected row stays pending. Give other readings a turn before retrying it.
    func deferUnacknowledgedReadings(_ ids: [String]) {
        let pending = pendingIDs.intersection(ids)
        guard !pending.isEmpty else { return }
        let retryAt = Date.now.addingTimeInterval(60)
        for id in pending { deferredSyncReadingIDs[id] = retryAt }
        log("Phone left \(pending.count) readings unacknowledged, retry deferred")
        scheduleDeferredSyncRetry()
        sendNextBatch()
    }

    private func scheduleDeferredSyncRetry() {
        deferredSyncRetryTimer?.invalidate()
        deferredSyncRetryTimer = nil
        let now = Date.now
        guard let nextRetry = deferredSyncReadingIDs.lazy
            .filter({ self.pendingIDs.contains($0.key) && $0.value > now })
            .map(\.value).min() else { return }
        // The last rejected batch still needs a retry when collection has stopped.
        deferredSyncRetryTimer = scheduleDirectWatchTimer(after: nextRetry.timeIntervalSince(now)) { [weak self] in
            guard let self else { return }
            self.sync()
            self.scheduleDeferredSyncRetry()
        }
    }

    /// Send the oldest eligible readings for the verified sensor first, including across handoffs.
    private func pendingBatch() -> (count: Int, payload: [String: Any])? {
        let now = Date.now
        let pendingIDs = self.pendingIDs
        deferredSyncReadingIDs = deferredSyncReadingIDs.filter { pendingIDs.contains($0.key) && $0.value > now }
        let sensorID = singleLinkSyncSensorID ?? activePhysicalSensorSessionId
        let batch = DirectWatchSingleLinkPolicy.pendingSyncBatch(
            readings, pendingIDs: pendingIDs, deferredIDs: Set(deferredSyncReadingIDs.keys), preferredSensorID: sensorID, now: now
        )
        guard !batch.isEmpty, let encoded = DirectWatchBgReading.encodeSyncBatch(
            newestFirst: batch.map { uploadCoordinator.forPhone($0) }, maximumBytes: ConstantsDirectWatch.maximumSyncBatchBytes) else { return nil }
        let payload: [String: Any] = ["directWatchReadings": encoded.data, "directWatchWantsBatchFeedback": true]
        return (encoded.count, payload.merging(connectionEventPayload, uniquingKeysWith: { _, new in new })
            .merging(autoHandoffReport, uniquingKeysWith: { _, new in new }))
    }

    private func encodeForPhone(_ readings: some Sequence<DirectWatchBgReading>) -> Data? {
        DirectWatchBgReading.encodeSyncBatch(readings.map { uploadCoordinator.forPhone($0) })
    }

    /// The next batch waits for the end of the transfer before it.
    func queuePendingBatch() {
        if let batch = pendingBatch() { queueBatch(batch.payload) }
    }

    private func queueBatch(_ payload: [String: Any]) {
        let session = WCSession.default
        guard session.activationState == .activated else { return }
        guard !session.outstandingUserInfoTransfers.contains(where: { DirectWatchCompatibility.normalized($0.userInfo)["directWatchReadings"] != nil }) else { return }
        // Delivery may finish before the phone's acknowledgement returns. Avoid queuing
        // the same batch on every Bluetooth callback while preserving retry after a minute.
        let data = payload["directWatchReadings"] as? Data
        guard data != lastQueuedBatchData || Date().timeIntervalSince(lastQueuedBatchAt) >= 60 else { return }
        session.transferUserInfo(DirectWatchCompatibility.outgoing(payload))
        lastQueuedBatchData = data
        lastQueuedBatchAt = .now
        log("Queued batch for phone")
    }

    /// Transfer completion alone is not delivery confirmation: only the phone's post-save
    /// identities remove samples from the durable queue. Roll back the queue if saving fails.
    func acknowledgeReadings(_ ids: [String]) {
        let previous = pendingIDs
        pendingIDs.subtract(ids)
        guard pendingIDs != previous else { return }
        // Also when saving fails, because the iPhone uploads them from now on.
        giveBackUploads(previous.subtracting(pendingIDs))
        if save() {
            scheduleDeferredSyncRetry()
            log("Phone acknowledged \(ids.count) readings, pending=\(pendingCount)")
            sendNextBatch()
        } else { pendingIDs = previous }
    }

    private func giveBackUploads(_ ids: Set<String>? = nil) {
        uploadCoordinator.giveBack(Set(readings.lazy.filter { $0.isAutomatic == true && ids?.contains($0.id) != false }.map(\.id)))
    }

    /// The iPhone will never accept these. They stay in the Watch's own history.
    private func dropRefusedReadings(_ refused: Set<String>) {
        guard !refused.isEmpty else { return }
        pendingIDs.subtract(refused)
        giveBackUploads(refused)
        guard save() else { return pendingIDs.formUnion(refused) }
        log("The iPhone refused \(refused.count) readings for good, they are not sent any more")
        sendNextBatch()
    }

    func reportLogReply(requestID: String, offset: Int) -> [String: Any] {
        let now = ProcessInfo.processInfo.systemUptime
        if offset == 0 {
            log("Issue Report log requested")
            reportLogSnapshot = (requestID, DirectWatchLogReply.snapshot(lines: journal), now)
        }
        guard let snapshot = reportLogSnapshot, snapshot.id == requestID, now - snapshot.createdAt < DirectWatchLogReply.requestTimeout,
              let reply = DirectWatchLogReply.payload(data: snapshot.data, requestID: requestID, offset: offset) else {
            return ["directWatchLogFailed": true, DirectWatchLogReply.requestIDKey: requestID]
        }
        if offset + DirectWatchLogReply.chunkBytes >= snapshot.data.count { reportLogSnapshot = nil }
        return reply
    }

    @discardableResult func sendLogs(requestID: String? = nil) -> Bool {
        guard WCSession.default.activationState == .activated else { return false }
        log("Log export requested")
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("Direct-to-Watch-\(UUID().uuidString).log")
        do {
            try DirectWatchLogReply.snapshot(lines: journal).write(to: url, options: .atomic)
            var metadata: [String: Any] = ["directWatchLog": true]
            metadata["directWatchLogRequestID"] = requestID
            WCSession.default.transferFile(url, metadata: DirectWatchCompatibility.outgoing(metadata))
            // A queued transfer can wait for the phone. Only the phone can confirm receipt.
            return true
        } catch {
            status = String(format: TextsDirectWatch.exportFailedFormat, error.localizedDescription)
            return false
        }
    }
}
