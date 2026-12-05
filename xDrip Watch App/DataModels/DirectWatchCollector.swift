//
//  DirectWatchCollector.swift
//  xDrip Watch App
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
    func acceptConfiguredReading(_ reading: DirectWatchBgReading)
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

/// Collects native readings on the Watch and retains them until the phone acknowledges them.
/// Radio effects and collector state are handled on the main actor.
@MainActor final class DirectWatchCollector: NSObject, ObservableObject, DirectWatchConfiguredRadioDelegate {
    struct CollectionFeedback: Equatable { let id = UUID(); let isPaused: Bool }
    @Published private(set) var status = TextsDirectWatch.collectionOff
    @Published private(set) var readings: [DirectWatchBgReading] = []
    @Published private(set) var collectionSessions: [DirectWatchCollectionSession] = []
    @Published private(set) var pendingCount = 0
    @Published private(set) var lastConnectedAt: Date?
    @Published private(set) var phoneBLECollectionPaused = false
    @Published private(set) var collectionControl: DirectWatchCollectionControl?
    @Published private(set) var collectionFeedback: CollectionFeedback?
    // A local Watch choice, independent of phone configuration and collection pause/resume.
    // A missing key defaults to false, including upgrades from the automatic alert.
    @Published private(set) var missedReadingNotificationsEnabled = UserDefaults.standard.bool(forKey: ConstantsDirectWatch.missedReadingNotificationsKey)
    @Published private(set) var urgentLowNotificationsEnabled = UserDefaults.standard.bool(forKey: ConstantsDirectWatch.urgentLowNotificationsKey)
    @Published private(set) var lowNotificationsEnabled = UserDefaults.standard.bool(forKey: ConstantsDirectWatch.lowNotificationsKey)
    let uploadCoordinator: DirectWatchUploadCoordinator
    private var lastPhoneContactAt = UserDefaults.standard.object(forKey: ConstantsDirectWatch.lastPhoneContactKey) as? Date
    private var lastPublishedControlID: String?

    var isPaused: Bool {
        isConfigured && collectionControl?.connection == connectionIdentity && collectionControl?.isPaused == true
    }
    var collectionResumedAt: Date? { collectionControl?.resumedAt(for: connectionIdentity) }
    // Configured means a binding exists. Enabled additionally requires an available sensor
    // configuration and an unpaused local choice. Keep those states separate during suspension.
    private var configuredRadioIsAvailable: Bool { hasConfiguredRadio }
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
        return uploadCoordinator.cloudUploadEnabled ? Set(supportedUploadServices) : []
    }

    private func mayDeliverUpload(to service: DirectWatchUploadService) -> Bool {
        collectionAllowsCloudUpload && stagingUploadServices.contains(service)
    }

    var activePhysicalSensorSessionId: String? {
        guard isConfigured, let configuration, let sensorSessionBinding,
              sensorSessionBinding.matches(configuration) else { return nil }
        return sensorSessionBinding.physicalSensorSessionId
    }

    func currentReadings(at now: Date = .now) -> LazyFilterSequence<[DirectWatchBgReading]> {
        let sessionId = activePhysicalSensorSessionId
        let latestMeasurement = now.addingTimeInterval(60)
        return readings.lazy.filter { $0.physicalSensorSessionId == sessionId && $0.timeStamp <= latestMeasurement }
    }

    var latestReadingAt: Date? { currentReadings().first?.timeStamp }

    var connectionDetails: [DirectWatchConnectionDetail] { configuredRadio.connectionDetails }
    var displaySettings: DirectWatchDisplaySettings? { configuredRadio.displaySettings }
    var alertSettings: DirectWatchMessages.GrantRequest.Settings.Alerts? {
        return configuration.map { configuredRadio.alertSettings(for: $0) }
    }

    @Published private(set) var isConfigured = false
    private var configuration: DirectWatchConfiguredSetup?
    var radioConfiguration: DirectWatchConfiguredSetup? { configuration }
    var hasConfiguredRadio: Bool { configuration != nil }
    var showsStandby: Bool { configuration == nil && !isConfigured && watchStandby?.state == .ready }
    private var connectionIdentity: DirectWatchConnectionIdentity?
    private(set) var watchStandby: DirectWatchPolicyControls.Standby?
    private var sensorSessionBinding: SensorSessionBinding?
    private let configuredRadio: any DirectWatchConfiguredRadio
    private var liveSyncID: UUID?
    private var liveSyncStartedAt: Date?
    private var liveSyncTimeout: Timer?
    private var lastQueuedBatchData: Data?
    private var lastQueuedBatchAt = Date.distantPast
    private var lastSync = Date.distantPast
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
    private typealias GrantSettings = DirectWatchMessages.GrantRequest.Settings
    private var requestedNotifications = false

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
        var watchStandby: DirectWatchPolicyControls.Standby?
        var isConfigured: Bool?
    }

    // MARK: - Initialization and stored data

    init(
        configuredRadio: any DirectWatchConfiguredRadio,
        uploadCoordinator: DirectWatchUploadCoordinator? = nil
    ) {
        self.configuredRadio = configuredRadio
        self.uploadCoordinator = uploadCoordinator ?? DirectWatchUploadCoordinator()
        super.init()
        configuredRadio.attach(to: self)
        // Pausing collection holds both queues. A request already sent can still finish.
        self.uploadCoordinator.nightscoutUploader.collectionAllowsUpload = { [weak self] in
            self?.mayDeliverUpload(to: .nightscout) == true
        }
        self.uploadCoordinator.dexcomShareUploader.collectionAllowsUpload = { [weak self] in
            self?.mayDeliverUpload(to: .dexcomShare) == true
        }
        self.uploadCoordinator.nightscoutUploader.onDiagnostic = { [weak self] message in
            DispatchQueue.main.async { self?.log(message) }
        }
        self.uploadCoordinator.dexcomShareUploader.onDiagnostic = { [weak self] message in
            DispatchQueue.main.async { self?.log("Dexcom Share: \(message)") }
        }
        do {
            let data = try Data(contentsOf: storeURL)
            restore(try JSONDecoder().decode(Store.self, from: data))
        } catch let error as CocoaError where error.code == .fileReadNoSuchFile || error.code == .fileNoSuchFile {
            // The first launch has no snapshot.
        } catch {
            storageFailed = true
            status = TextsDirectWatch.storageReadFailed
        }
        if let text = try? String(contentsOf: logURL, encoding: .utf8) { journal = text.components(separatedBy: "\n").filter { !$0.isEmpty } }
        if !storageFailed {
            self.uploadCoordinator.reconcileStagedReadings(in: readings)
        }
        configuredRadio.applyConfiguration()
        if configuration == nil && isConfigured { status = TextsDirectWatch.suspendedCheckPhone }
        let build = Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? "unknown"
        log("Direct to Watch collector 11 launched, app build=\(build), pending=\(pendingCount), \(configuredRadio.recoveryDiagnostics)")
        if isPaused {
            status = TextsDirectWatch.paused
            configuredRadio.restoreInactiveConnection()
        }
        if collectionIsEnabled && !storageFailed {
            updateCollectionSessions()
            if save() { start() }
        }
        // Old automatic high and sensor alerts are no longer part of the Watch alert settings.
        clearNotifications(collectionIsEnabled && !storageFailed
                           ? ConstantsDirectWatch.glucoseNotificationIDs + ConstantsDirectWatch.sensorNotificationIDs
                           : ConstantsDirectWatch.notificationIDs)
        // Replace any legacy eleven-minute request, or cancel it for the default-off setting.
        updateMissedReadingNotification()
    }

    // A single snapshot defines both the on-disk format and rollback after a failed save.
    private var storedState: Store {
        let recovery = configuredRadio.recovery
        return Store(collectionControl: collectionControl, collectionSessions: collectionSessions,
                     configuration: configuration, revision: configurationRevision,
                     readings: readings, sensorSessionBinding: sensorSessionBinding, pendingIDs: pendingIDs, peripheralID: recovery.peripheralID,
                     connectionRequestedAt: recovery.connectionRequestedAt, lastConnectedAt: lastConnectedAt,
                     lastCycleCompletedAt: recovery.lastCycleCompletedAt, delayOptionUnavailable: recovery.delayOptionUnavailable,
                     connectionIdentity: connectionIdentity, watchStandby: watchStandby, isConfigured: isConfigured)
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
        pendingIDs = store.pendingIDs
        configuredRadio.recovery.peripheralID = store.peripheralID
        configuredRadio.recovery.connectionRequestedAt = store.connectionRequestedAt
        lastConnectedAt = store.lastConnectedAt
        configuredRadio.recovery.lastCycleCompletedAt = store.lastCycleCompletedAt
        configuredRadio.recovery.delayOptionUnavailable = store.delayOptionUnavailable ?? false
        connectionIdentity = restored.binding
        watchStandby = store.watchStandby
        isConfigured = restored.isConfigured
        sensorSessionBinding = store.sensorSessionBinding?.retained(for: store.configuration, isConfigured: isConfigured)
        pendingCount = pendingIDs.count
    }

    /// A completed atomic write is the boundary for changing controls and acknowledging samples.
    @discardableResult func save() -> Bool {
        do {
            try DirectWatchSettings.writeJSONAtomically(storedState, to: storeURL)
            pendingCount = pendingIDs.count
            return true
        } catch {
            status = String(format: TextsDirectWatch.storageSaveFailedFormat, error.localizedDescription)
            log(status)
            return false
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
        collectionFeedback = CollectionFeedback(isPaused: control.isPaused)
        WKInterfaceDevice.current().play(control.isPaused ? .stop : .start)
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

    func receiveWatchStandby(
        _ action: DirectWatchSingleLinkPolicy.StandbyAction, id: DirectWatchPolicyControls.Standby.ID
    ) -> DirectWatchPolicyControls.Receipt? {
        DirectWatchSingleLinkPolicy.receiveStandby(
            action, id: id, current: watchStandby,
            hasCompetingSetup: isConfigured || configuration != nil, storageFailed: storageFailed
        ) { accepted in
            let previous = watchStandby
            watchStandby = accepted
            if save() { return true }
            watchStandby = previous
            return false
        }
    }

    func receiveConfiguration(_ payload: [String: Any], control: DirectWatchCollectionControl?) -> Bool {
        let unavailableStatus = (payload["directWatchUnavailableReason"] as? String)
            .map { String(format: TextsDirectWatch.suspendedReasonFormat, $0) }
        return DirectWatchDualLinkPolicy.receiveWatchSetup(
            enabled: payload["directWatchEnabled"] as? Bool,
            configuration: {
                (payload["directWatchConfiguration"] as? Data)
                    .flatMap { configuredRadio.decodeConfiguration($0) }
            },
            configured: payload["directWatchConfigured"] as? Bool,
            revision: payload["directWatchRevision"] as? Double, control: control,
            state: setupState,
            isValid: { configuredRadio.isValidConfiguration($0) },
            setupEffects: { configuredRadio.setupEffects($0, $1) },
            beginValidatedSetup: {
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
                uploadCoordinator.receiveConfiguration(payload)
                if isPaused { status = TextsDirectWatch.paused }
                else if let unavailableStatus { status = unavailableStatus }
            },
            applyChangedSetup: { applySetupChange($0, payload: payload, unavailableStatus: unavailableStatus) }
        )
    }

    private func applySetupChange(
        _ change: DirectWatchDualLinkPolicy.WatchSetupChange<DirectWatchConfiguredSetup>, payload: [String: Any], unavailableStatus: String?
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
        uploadCoordinator.receiveConfiguration(payload)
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

    // MARK: - App lifecycle

    func start() {
        guard collectionIsEnabled, let configuration, configuredRadio.isValidConfiguration(configuration), !storageFailed else { return }
        uploadCoordinator.retryPendingUploads()
        requestNotificationAuthorization()
        configuredRadio.start()
    }

    private func stop() {
        configuredRadio.stop()
        clearNotifications(ConstantsDirectWatch.notificationIDs)
    }

    func foreground() {
        configuredRadio.foreground()
        log("App active, status=\(status)")
        if collectionIsEnabled { start() }
        sync()
    }

    func background() {
        configuredRadio.background()
        log("App entered background, status=\(status)")
        flushJournal()
    }

    @MainActor func handleBluetoothBackground() async {
        defer { flushJournal() }
        log("Bluetooth background task started")
        guard collectionIsEnabled else {
            sync()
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

    private func requestNotificationAuthorization() {
        guard !requestedNotifications,
              urgentLowNotificationsEnabled || lowNotificationsEnabled || missedReadingNotificationsEnabled else { return }
        requestedNotifications = true
        UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound]) { [weak self] allowed, error in
            DispatchQueue.main.async {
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
        guard missedReadingNotificationsEnabled, !storageFailed else { return }
        let collectedAt = currentReadings().first?.watchCollectedAt
        guard collectionIsEnabled, configuration != nil,
              let reference = [collectedAt, collectionResumedAt, collectionSessions.last?.startedAt]
                .compactMap({ $0 }).max() else { return }
        let content = UNMutableNotificationContent()
        content.title = TextsDirectWatch.noRecentReading
        content.body = TextsDirectWatch.checkConnection
        content.sound = .default
        let deadline = DirectWatchAlertPolicy.missedReadingDeadline(collectedAt: reference, lastPhoneContact: lastPhoneContactAt)
        center.add(UNNotificationRequest(identifier: "directWatch.missed", content: content,
                                        trigger: UNTimeIntervalNotificationTrigger(timeInterval: max(1, deadline.timeIntervalSinceNow), repeats: false)))
    }

    func acceptConfiguredReading(_ incoming: DirectWatchBgReading) {
        var reading = incoming
        if reading.watchCollectedAt == nil { reading.watchCollectedAt = Date() }
        guard collectionIsEnabled, let admittedConfiguration = configuration else { return }
        let sessionId = activePhysicalSensorSessionId
        let admittedBinding = SensorSessionBinding(physicalSensorSessionId: reading.physicalSensorSessionId,
            connection: admittedConfiguration.connectionIdentity, sensorStartDate: admittedConfiguration.sensorStartDate)
        if let stored = storedReading(withID: reading.id) {
            // A validated replay can recover a missing binding without staging another upload.
            guard sessionId == nil, stored.physicalSensorSessionId == reading.physicalSensorSessionId else { return }
            let previousBinding = sensorSessionBinding
            sensorSessionBinding = admittedBinding
            if save() { updateMissedReadingNotification() }
            else { sensorSessionBinding = previousBinding }
            return
        }
        let collectionSessionId = collectionSessions.last.flatMap { $0.endedAt == nil ? $0.id : nil }
        let alerts = alertSettings
        let saved = storeAndDeliver(reading, collectionSessionId: collectionSessionId, alerts: alerts,
            phoneSyncDisabled: UserDefaults.standard.bool(forKey: DirectWatchUploadSettings.blockPhoneSyncKey)) { [self] in
            if sessionId == nil { sensorSessionBinding = admittedBinding }
        }
        if !saved { configuredRadio.stopScanning() }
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
        let ownership = uploadCoordinator.stageReading(reading, alongside: readings,
            phoneReachable: phoneReachable, phoneSyncDisabled: phoneSyncDisabled, services: stagingUploadServices)
        reading.watchNightscoutOwned = ownership.nightscout
        reading.watchDexcomShareOwned = ownership.dexcomShare
        guard commit(reading, updateSession: updateSession) else {
            clearNotifications(ConstantsDirectWatch.notificationIDs)
            return false
        }
        if ownership.nightscout || ownership.dexcomShare {
            uploadCoordinator.reconcileStagedReadings(in: [reading])
            uploadCoordinator.retryPendingUploads()
        }
        let nightscout = uploadCoordinator.nightscoutUploader
        let share = uploadCoordinator.dexcomShareUploader
        log("Cloud upload route: measuredAt=\(reading.timeStamp.ISO8601Format()), iPhoneReachable=\(phoneReachable), phoneSyncDisabled=\(phoneSyncDisabled), enabled=\(uploadCoordinator.cloudUploadEnabled), Nightscout(queued=\(ownership.nightscout), ready=\(nightscout.isReady), scheduleActive=\(nightscout.scheduleIsActive), pending=\(nightscout.pendingCount)), DexcomShare(queued=\(ownership.dexcomShare), ready=\(share.isReady), scheduleActive=\(share.scheduleIsActive), pending=\(share.pendingCount))")
        reportStoredReading(reading)
        updateMissedReadingNotification()
        let now = Date()
        if let alerts, DirectWatchAlertPolicy.mayNotify(collecting: collectionIsEnabled && !storageFailed,
                                                       lastPhoneContact: lastPhoneContactAt, now: now),
           let alert = DirectWatchAlertPolicy.glucoseAlert(value: reading.mgDl, measuredAt: reading.timeStamp, now: now,
                urgent: DirectWatchAlertEntry.current(in: alerts.urgentLowSchedule, at: now),
                low: DirectWatchAlertEntry.current(in: alerts.lowSchedule, at: now),
                urgentEnabled: urgentLowNotificationsEnabled, lowEnabled: lowNotificationsEnabled,
                lastUrgent: lastUrgentLowAlert, lastLow: lastLowAlert) {
            let value = alerts.isMgDl ? String(format: "%.0f mg/dL", reading.mgDl) : String(format: "%.1f mmol/L", reading.mgDl / 18)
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
        sync()
        return true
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
            if reading.watchNightscoutOwned == true || reading.watchDexcomShareOwned == true {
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
        log("Stored Watch reading at \(reading.timeStamp), mg/dL=\(reading.mgDl), pending=\(pendingCount)")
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

    /// Live messages provide immediate delivery. Queued transfers survive a missing phone.
    /// Keep only one live reading batch in flight, falling back after a bounded reply timeout.
    func sync() {
        publishCollectionControl()
        let session = WCSession.default
        if session.activationState == .activated && session.isReachable {
            session.sendMessage(DirectWatchCompatibility.outgoing(["directWatchStatus": "\(status); pending=\(pendingCount)"].merging(uploadCoordinator.statusPayload, uniquingKeysWith: { _, new in new }).merging(collectionControl?.payload ?? [:], uniquingKeysWith: { _, new in new })
                .merging(connectionEventPayload, uniquingKeysWith: { _, new in new })), replyHandler: { [weak self] response in
                DispatchQueue.main.async {
                    guard let self else { return }
                    self.recordLivePhoneContact()
                    DirectWatchMessages.processInboundPayload(response, receiveControl: self.receiveCollectionControl)
                }
            }, errorHandler: nil)
        }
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
                    self.finishLiveSync(id)
                    DirectWatchMessages.processInboundPayload(
                        response, receiveControl: self.receiveCollectionControl, acknowledgeReadings: self.acknowledgeReadings
                    )
                    if (response["directWatchAcknowledged"] as? [String])?.isEmpty == true {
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

    /// Send oldest unsynced samples first, prioritising the active sensor. Never discard old
    /// pending identities merely because their configuration is temporarily unavailable.
    private func pendingBatch() -> (count: Int, payload: [String: Any])? {
        let pendingIDs = self.pendingIDs
        let current = isConfigured ? Array(currentReadings().filter { pendingIDs.contains($0.id) }) : []
        let pending = current.isEmpty ? readings.filter { pendingIDs.contains($0.id) } : current
        let batch = Array(pending.suffix(ConstantsDirectWatch.maximumSyncBatchReadings))
        let encoder = JSONEncoder()
        encoder.outputFormatting = .sortedKeys
        guard !batch.isEmpty, let data = try? encoder.encode(batch) else { return nil }
        return (batch.count, ["directWatchReadings": data].merging(connectionEventPayload, uniquingKeysWith: { _, new in new }))
    }

    private func queuePendingBatch() {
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
        if save() {
            log("Phone acknowledged \(ids.count) readings, pending=\(pendingCount)")
            if pendingCount > 0 { DispatchQueue.main.asyncAfter(deadline: .now() + 6) { self.sync() } }
        } else { pendingIDs = previous }
    }

    func reportLogReply(requestID: String, offset: Int) -> [String: Any] {
        let now = ProcessInfo.processInfo.systemUptime
        if offset == 0 {
            log("Issue Report log requested")
            reportLogSnapshot = (requestID, Data((journal.joined(separator: "\n") + "\n").utf8), now)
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
            try (journal.joined(separator: "\n") + "\n").write(to: url, atomically: true, encoding: .utf8)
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
