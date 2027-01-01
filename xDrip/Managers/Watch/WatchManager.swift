//
//  WatchManager.swift
//  xdrip
//
//  Created by Paul Plant on 9/2/24.
//  Copyright © 2024 Johan Degraeve. All rights reserved.
//

import Combine
import CoreData
import Foundation
import OSLog
import UIKit
import WatchConnectivity
import WidgetKit

struct DirectWatchImportBatch {
    struct Source {
        let transmitterType: CGMTransmitterType
        let deviceName: String
    }

    let readings: [DirectWatchBgReading]
    /// Supplies the already-calibrated source when the phone transmitter is suspended.
    let source: Source?
    let historyOnly: Bool
}

// WatchConnectivity delegate callbacks can trigger async AGP generation
// mutable watch payloads are still committed back on the main queue
final class WatchManager: NSObject, ObservableObject, @unchecked Sendable {
    /// Returns only identities confirmed in the phone's persistent glucose store.
    var importDirectWatchReadings: (([DirectWatchBgReading]) -> [String])?
    private var directWatchObservers: [NSObjectProtocol] = []
    /// Runs while the iPhone lets go of the sensor for the Watch.
    @MainActor private var meetingPause: Task<Void, Never>?
    private var lastWatchUploadStatus: [DirectWatchUploadService: DirectWatchUploadServiceStatus] = [:]
    private static let directWatchUploadSettingsKeys: [UserDefaults.Key] = [
        .nightscoutUrl, .nightscoutPort, .nightscoutAPIKey, .nightscoutToken, .nightscoutUseSchedule, .nightscoutSchedule,
        .nightscoutEnabled, .masterUploadDataToNightscout,
        .uploadReadingstoDexcomShare, .dexcomShareAccountName, .dexcomSharePassword, .dexcomShareUploadSerialNumber,
        .useUSDexcomShareurl, .dexcomShareUploadUseSchedule, .dexcomShareUploadSchedule, .isMaster, .bloodGlucoseUnitIsMgDl
    ]
    /// They change how often the Watch uploads during an automatic handoff.
    private static let uploadSpacingKeys: [UserDefaults.Key] = [.storeFrequentReadingsInNightscout, .useFiveMinuteReadings]
    private var directWatchConfigurationSendScheduled = false
    private var directWatchConfigurationHasPublished = false
    @MainActor private var lastPublishedLibreStandbyGeneration: String?
    private var singleLinkSettingsRefreshPending = false
    let singleLink: DirectWatchSingleLinkPhoneCoordinator
    let autoHandoff: DirectWatchAutoHandoffPhone
    private var autoHandoffTransfer: WCSessionUserInfoTransfer?
    private var autoHandoffMessages = 0

    // MARK: - private properties

    /// a watch connectivity session instance
    private let session: WCSession
    private var singleLinkRecoveryObserver: AnyCancellable?

    // Only the configuration sender's serial queue accesses this transfer. Replace obsolete
    // queued setup snapshots, while leaving reading acknowledgements and log requests alone.
    private var configurationTransfer: WCSessionUserInfoTransfer?
    private lazy var configurationSender = DirectWatchConfigurationSender { [weak self] payload, changed, gate in
        guard let self, self.session.activationState == .activated else { return false }
        let sendIfCurrent = gate ?? { $0() }
        if changed {
            guard sendIfCurrent({
                self.configurationTransfer?.cancel()
                self.configurationTransfer = self.session.transferUserInfo(payload)
                return true
            }) else { return false }
        }
        if self.session.isReachable {
            let sent = sendIfCurrent {
                self.session.sendMessage(payload, replyHandler: nil, errorHandler: nil)
                return true
            }
            return sent || changed
        }
        return true
    }

    /// prevents duplicate activate calls while WatchConnectivity is already processing one
    private let sessionActivationLock = NSLock()
    private var sessionActivationRequested = false

    /// a BgReadingsAccessor instance
    private var bgReadingsAccessor: BgReadingsAccessor

    /// a SensorsAccessor instance
    private var sensorsAccessor: SensorsAccessor

    /// a coreDataManager instance (must be passed from RVC in the initializer)
    private var coreDataManager: CoreDataManager
    private weak var bluetoothPeripheralManager: BluetoothPeripheralManaging?

    /// NightscoutSyncManager instance
    private var nightscoutSyncManager: NightscoutSyncManager

    /// Statistics manager used to build compact AGP backgrounds for the Watch chart
    private var statisticsManager: StatisticsManager

    /// hold the current watch status model
    private var status = WatchStatus()

    private var watchSupportsGlucoseWindows = false
    private var backgroundUpdates = WatchBackgroundUpdates()

    /// hold the current watch BG readings model
    private var bgReadings = WatchBgReadings()

    /// hold the current AGP chart background model
    private var agp = WatchAGP()

    /// keep track of when we last forced a complication update from within the code
    private var lastForcedComplicationUpdateTimeStamp: Date = .distantPast

    /// Sends CareLink connection and pump-status transitions without waiting for the next glucose reading.
    private var careLinkStatusObserver: AnyCancellable?

    /// for logging
    private var log = OSLog(subsystem: ConstantsLog.subSystem, category: ConstantsLog.categoryWatchManager)

    // MARK: - intializer

    /// Recovery events arrive synchronously on the source's callback queue.
    init(
        coreDataManager: CoreDataManager, nightscoutSyncManager: NightscoutSyncManager,
        singleLinkRecoveryEvents: AnyPublisher<Void, Never>,
        bluetoothPeripheralManager: BluetoothPeripheralManaging? = nil, session: WCSession = .default
    ) {
        // set coreDataManager and bgReadingsAccessor
        self.coreDataManager = coreDataManager
        self.bgReadingsAccessor = BgReadingsAccessor(coreDataManager: coreDataManager)
        let sensorsAccessor = SensorsAccessor(coreDataManager: coreDataManager)
        self.sensorsAccessor = sensorsAccessor
        self.nightscoutSyncManager = nightscoutSyncManager
        self.statisticsManager = StatisticsManager(coreDataManager: coreDataManager)
        self.bluetoothPeripheralManager = bluetoothPeripheralManager
        self.session = session
        self.singleLink = DirectWatchSingleLinkPhoneCoordinator(
            session: session, coreDataManager: coreDataManager, sensorsAccessor: sensorsAccessor
        )
        // Created on main, like the rest of this class.
        self.autoHandoff = MainActor.assumeIsolated {
            DirectWatchAutoHandoffPhone(directory: FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0],
                                         numbers: .shared)
        }

        super.init()

        MainActor.assumeIsolated { connectAutoHandoff() }

        singleLink.requestConfigurationRefresh = { [weak self] in
            self?.sendDirectWatchConfiguration(refreshSingleLink: true)
        }
        singleLink.scheduleDeferredRevocationRetry = { [weak self] in
            guard let self else { return }
            Task { await self.retrySingleLinkRevocation() }
        }

        if WCSession.isSupported() {
            session.delegate = self
            activateSessionIfNeeded()
        }

        // add observer to sync to the watch once the device status was updated
        UserDefaults.standard.addObserver(self, forKeyPath: UserDefaults.Key.nightscoutDeviceStatusWasUpdated.rawValue, options: .new, context: nil)
        UserDefaults.standard.addObserver(self, forKeyPath: UserDefaults.Key.activeSensorTransmitterId.rawValue, options: .new, context: nil)
        for key in Self.directWatchUploadSettingsKeys + Self.uploadSpacingKeys {
            UserDefaults.standard.addObserver(self, forKeyPath: key.rawValue, options: .new, context: nil)
        }

        singleLinkRecoveryObserver = singleLinkRecoveryEvents.sink { [weak self] _ in
            guard let self else { return }
            self.singleLink.fenceRecovery()
            Task { await self.retrySingleLinkRevocation() }
            DispatchQueue.main.async { self.autoHandoff.sensorWasScanned() }
        }

        careLinkStatusObserver = CareLinkAccountState.shared.$snapshot
            .removeDuplicates()
            .dropFirst()
            .receive(on: RunLoop.main)
            .sink { [weak self] _ in
                guard UserDefaults.standard.followerDataSourceType == .careLink else { return }
                self?.processWatchUpdate(updateTypes: [.status], forceComplicationUpdate: false)
            }

        // Alarm edits and sensor changes also need to reach a Watch when no new reading arrives.
        // Inspect saved objects on their context's queue, then build the value snapshot on main.
        directWatchObservers.append(NotificationCenter.default.addObserver(forName: .NSManagedObjectContextDidSave, object: nil, queue: nil) { [weak self] notification in
            let keys = [NSInsertedObjectsKey, NSUpdatedObjectsKey, NSDeletedObjectsKey]
            let objects = keys.flatMap { notification.userInfo?[$0] as? Set<NSManagedObject> ?? [] }
            guard objects.contains(where: { $0 is AlertEntry || $0 is Sensor }) else { return }
            DispatchQueue.main.async { self?.sendDirectWatchConfiguration(refreshSingleLink: true) }
        })
        processWatchUpdate(updateTypes: [.status, .bgReadings], forceComplicationUpdate: false)
        directWatchObservers.append(NotificationCenter.default.addObserver(forName: DirectWatchSettings.changed, object: nil, queue: .main) { [weak self] _ in self?.sendDirectWatchConfiguration() })
        directWatchObservers.append(NotificationCenter.default.addObserver(forName: DirectWatchUploadSettings.changed, object: nil, queue: .main) { [weak self] _ in
            DirectWatchSettings.advanceRevision()
            self?.sendDirectWatchConfiguration(refreshSingleLink: true)
        })
        directWatchObservers.append(NotificationCenter.default.addObserver(forName: DirectWatchSettings.requestLogs, object: nil, queue: .main) { [weak self] notification in
            let requestID = notification.userInfo?[DirectWatchSettings.logRequestIDKey] as? String
            guard let self, self.session.activationState == .activated else {
                DirectWatchSettings.recordLogRequest(queued: false, requestID: requestID)
                return
            }
            var payload: [String: Any] = ["directWatchRequestLogs": true]
            payload[DirectWatchSettings.logRequestIDKey] = requestID
            let request = DirectWatchCompatibility.outgoing(payload)
            DirectWatchSettings.recordLogRequest(queued: true, requestID: requestID)
            if self.session.isReachable, let requestID {
                self.requestReportLog(requestID: requestID, deadline: ProcessInfo.processInfo.systemUptime + DirectWatchLogReply.requestTimeout)
            } else if self.session.isReachable {
                self.session.sendMessage(request, replyHandler: nil, errorHandler: { _ in self.session.transferUserInfo(request) })
            } else { self.session.transferUserInfo(request) }
        })
    }

    /// Later, because a sensor that the user removes is still there during the callback.
    func sensorLinkMayHaveChanged() {
        DispatchQueue.main.async { [weak self] in self?.autoHandoff.linkMayHaveChanged() }
    }

    @MainActor private func connectAutoHandoff() {
        autoHandoff.readSensor = { [weak self] in
            guard let self else { return .unknown }
            return DirectWatchLibre2Phone.automaticSensor(
                manager: self.bluetoothPeripheralManager, readActiveSensor: { try self.sensorsAccessor.activeSensor() },
                watchID: DirectWatchSingleLinkPhoneCoordinator.selectedWatchID(for: self.session),
                savedSerial: self.autoHandoff.savedSerial)
        }
        autoHandoff.isManualHandoffActive = { DirectWatchSettings.requiresLibreReturnBeforePhoneConnection }
        autoHandoff.hasOtherSetup = { DirectWatchSettings.configuration != nil }
        autoHandoff.readLink = { [weak self] in DirectWatchLibre2Phone.isLinkEnabled(self?.bluetoothPeripheralManager?.getBluetoothPeripherals()) }
        autoHandoff.readBluetooth = { [weak self] in
            (self?.bluetoothPeripheralManager?.getCGMTransmitter() as? CGMLibre2Transmitter)?.isBluetoothOn
        }
        autoHandoff.isStillInUse = { [weak self] profile in
            guard let self, let sensor = self.sensorsAccessor.fetchActiveSensor() else { return false }
            return DirectWatchLibre2Phone.isInUse(profile, sensorSessionID: sensor.id, watchID: DirectWatchSingleLinkPhoneCoordinator.selectedWatchID(for: self.session))
        }
        autoHandoff.readSettings = { [weak self] in
            guard let self, let profile = self.autoHandoff.settingsProfile else { return nil }
            return self.singleLink.automaticHandoffSettings(for: profile.binding)
        }
        autoHandoff.readEssentials = { [weak self] in
            guard let self, let profile = self.autoHandoff.settingsProfile else { return nil }
            return self.singleLink.automaticHandoffEssentials(for: profile.binding)
        }
        autoHandoff.readSensorTime = { [weak self] id in
            guard let self else { throw CancellationError() }
            return try SensorsAccessor.sensor(id: id, in: self.coreDataManager.mainManagedObjectContext).map { ($0.startDate, $0.endDate) }
        }
        autoHandoff.latestReading = { [weak self] in
            guard let self, let sensor = self.sensorsAccessor.fetchActiveSensor() else { return nil }
            return self.bgReadingsAccessor.last(forSensor: sensor, includingSuppressed: true).map { ($0.finalValue, $0.timeStamp) }
        }
        autoHandoff.lowLimit = { [weak self] in
            // Zero until the user changes it.
            let mark = UserDefaults.standard.lowMarkValue
            let limit = mark > 0 ? mark : ConstantsBGGraphBuilder.defaultLowMarkInMgdl
            guard let self else { return limit }
            let alerts = DirectWatchPhoneSettings.directWatchAlertSettings(coreDataManager: self.coreDataManager)
            return [alerts.lowSchedule, alerts.urgentLowSchedule].compactMap { DirectWatchAlertEntry.current(in: $0, at: Date())?.threshold }
                .reduce(limit, max)
        }
        autoHandoff.letGo = { [weak self] duration in
            guard let transmitter = self?.bluetoothPeripheralManager?.getCGMTransmitter() as? CGMLibre2Transmitter,
                  transmitter.letGo(for: duration) else { return false }
            // Otherwise iOS could suspend the app at once, and carry out the delayed request minutes late.
            let time = DirectWatchAutoHandoff.BackgroundTime("Libre 2 pause")
            let start = Date()
            self?.meetingPause = Task { @MainActor in
                while !Task.isCancelled, !DirectWatchAutoHandoff.endsMeeting(startedAt: start, now: Date(),
                                                                              backgroundTime: UIApplication.shared.backgroundTimeRemaining) {
                    try? await Task.sleep(for: .seconds(1))
                }
                if !Task.isCancelled {
                    self?.autoHandoff.journal.write("asking for the sensor again after \(Int(Date().timeIntervalSince(start))) s", at: Date())
                    self?.autoHandoff.takeBack()
                }
                time.end()
            }
            return true
        }
        autoHandoff.takeBack = { [weak self] in
            self?.meetingPause?.cancel()
            guard let transmitter = self?.bluetoothPeripheralManager?.getCGMTransmitter() as? CGMLibre2Transmitter else { return }
            // Replacing the request takes a few seconds, and the app must not be suspended before it is done.
            let time = DirectWatchAutoHandoff.BackgroundTime("Libre 2 reconnect")
            transmitter.takeBack()
            Task { @MainActor in
                try? await Task.sleep(for: .seconds(6))
                time.end()
            }
        }
        autoHandoff.readStockNumber = { sensorUID, unlockCode in
            let defaults = UserDefaults.standard
            return defaults.libreSensorUID == sensorUID && defaults.libreActiveSensorUnlockCode == unlockCode ? defaults.libreActiveSensorUnlockCount : 0
        }
        autoHandoff.raiseStockNumber = { number, sensorUID in
            let defaults = UserDefaults.standard
            guard defaults.libreSensorUID == sensorUID else { return }
            defaults.libreActiveSensorUnlockCount = max(defaults.libreActiveSensorUnlockCount, number)
        }
        autoHandoff.send = { [weak self] payload in
            guard let self, self.session.activationState == .activated else { return false }
            self.autoHandoffMessages += 1
            let message = self.autoHandoffMessages
            // The queued copy survives a Watch that is away. Only the newest one matters.
            self.autoHandoffTransfer?.cancel()
            self.autoHandoffTransfer = nil
            guard self.session.isReachable else {
                self.autoHandoffTransfer = self.session.transferUserInfo(payload)
                return true
            }
            self.session.sendMessage(payload, replyHandler: nil, errorHandler: { [weak self] _ in
                DispatchQueue.main.async {
                    // A newer message replaces this one.
                    guard let self, self.autoHandoffMessages == message else { return }
                    self.autoHandoffTransfer = self.session.transferUserInfo(payload)
                }
            })
            return true
        }
        autoHandoff.sendLive = { [weak self] payload in
            guard let self, self.session.activationState == .activated, self.session.isReachable else { return }
            self.session.sendMessage(payload, replyHandler: nil, errorHandler: nil)
        }
        directWatchObservers.append(NotificationCenter.default.addObserver(
            forName: DirectWatchAutoHandoff.PhoneEvent.notification, object: nil, queue: .main) { [weak self] notification in
            guard let event = notification.userInfo?["event"] as? DirectWatchAutoHandoff.PhoneEvent else { return }
            MainActor.assumeIsolated { self?.autoHandoff.handle(event) }
        })
    }

    private func requestReportLog(requestID: String, deadline: TimeInterval, data: Data = Data(), totalBytes: Int? = nil) {
        guard ProcessInfo.processInfo.systemUptime < deadline else { return }
        let payload: [String: Any] = ["directWatchRequestLogs": true, DirectWatchLogReply.requestIDKey: requestID,
                                      DirectWatchLogReply.offsetKey: data.count]
        session.sendMessage(DirectWatchCompatibility.outgoing(payload), replyHandler: { [weak self] reply in
            guard let self else { return }
            guard let assembled = DirectWatchLogReply.append(reply, requestID: requestID, to: data, totalBytes: totalBytes) else {
                DispatchQueue.main.async { DirectWatchSettings.recordLogRequest(queued: false, requestID: requestID) }
                return
            }
            if assembled.data.count == assembled.totalBytes {
                self.importDirectWatchLog(assembled.data, requestID: requestID)
            } else {
                self.requestReportLog(requestID: requestID, deadline: deadline, data: assembled.data, totalBytes: assembled.totalBytes)
            }
        }, errorHandler: { [weak self] _ in
            // An older or unreachable Watch can still provide a queued file for manual sharing.
            let fallback: [String: Any] = ["directWatchRequestLogs": true, DirectWatchLogReply.requestIDKey: requestID]
            self?.session.transferUserInfo(DirectWatchCompatibility.outgoing(fallback))
        })
    }

    private func importDirectWatchLog(_ data: Data, requestID: String?) {
        do {
            guard !data.isEmpty, data.count <= DirectWatchLogReply.maximumBytes else { throw CocoaError(.fileReadCorruptFile) }
            DispatchQueue.main.async {
                let data = self.autoHandoff.journal.appended(to: data)
                do {
                    try data.write(to: DirectWatchSettings.receivedLogURL, options: .atomic)
                    DirectWatchSettings.recordLogsReceived(requestID: requestID, data: data)
                } catch { DirectWatchSettings.recordLogRequest(queued: false, requestID: requestID) }
            }
        } catch {
            DispatchQueue.main.async { DirectWatchSettings.recordLogRequest(queued: false, requestID: requestID) }
            trace("Direct to Watch log import failed: %{public}@", log: log, category: ConstantsLog.categoryWatchManager, type: .error, error.localizedDescription)
        }
    }

    static func directWatchUploadRows(for services: Set<DirectWatchUploadService>, isPaused: Bool, isAvailable: Bool) -> [DirectWatchUploadRow] {
        let defaults = UserDefaults.standard
        return DirectWatchUploadService.allCases.filter { services.contains($0) }.map { service in
            let title: String
            let isReady: Bool
            switch service {
            case .nightscout:
                title = Texts_SettingsView.sectionTitleNightscout
                isReady = DirectWatchPhoneSettings.nightscoutUploadSettings(defaults).isReady
            case .dexcomShare:
                title = Texts_SettingsView.sectionTitleDexcomShareUpload
                isReady = DirectWatchPhoneSettings.dexcomShareUploadSettings(defaults).isReady
            }
            let active = isReady && !isPaused && isAvailable
            let paused = isReady && isPaused
            return DirectWatchUploadRow(service: service, title: title, status: active ? .enabled : paused ? .paused : .disabled)
        }
    }

    private func sendDirectWatchConfiguration(refreshSingleLink: Bool = false) {
        guard Thread.isMainThread else {
            DispatchQueue.main.async { self.sendDirectWatchConfiguration(refreshSingleLink: refreshSingleLink) }
            return
        }
        if refreshSingleLink { singleLinkSettingsRefreshPending = true }
        guard !directWatchConfigurationSendScheduled else { return }
        directWatchConfigurationSendScheduled = true
        // Sensor reconciliation can stop and recreate the internal sensor synchronously.
        // Publish its settled state on the next main-queue turn, not the intermediate nil.
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.directWatchConfigurationSendScheduled = false
            if self.singleLinkSettingsRefreshPending {
                self.singleLinkSettingsRefreshPending = false
                self.singleLink.publishSingleLinkSettings()
            }
            self.publishDirectWatchConfiguration()
        }
    }

    @MainActor private func retrySingleLinkRevocation() async {
        await singleLink.retrySingleLinkRevocation()
        // Keep the session delegate alive across a retry started from WatchManager.
        withExtendedLifetime(self) {}
    }

    @MainActor func hasReadingForActiveDirectWatchSensor() -> Bool {
        guard let sensor = sensorsAccessor.fetchActiveSensor() else { return false }
        return bgReadingsAccessor.last(forSensor: sensor, includingSuppressed: true) != nil
    }

    @MainActor private func publishDirectWatchConfiguration() {
        guard session.activationState == .activated else { return }
        let activeSensor = sensorsAccessor.fetchActiveSensor()
        let libreStandbyGeneration = singleLink.confirmedStandbyGeneration(activeSensorID: activeSensor?.id)?.uuidString ?? ""
        if lastPublishedLibreStandbyGeneration != libreStandbyGeneration {
            lastPublishedLibreStandbyGeneration = libreStandbyGeneration
            DirectWatchSettings.advanceRevision()
            singleLink.publishWatchStandbyStatus()
        }
        if let manager = bluetoothPeripheralManager {
            Task { await singleLink.restoreStandbyAfterReconnect(manager: manager) }
        }
        if !directWatchConfigurationHasPublished {
            // Invalidate snapshots still queued from the previous phone process, including
            // suspension messages emitted by older builds during sensor reconciliation.
            DirectWatchSettings.advanceRevision()
            directWatchConfigurationHasPublished = true
        }
        let saved = DirectWatchSettings.configuration
        var refreshed: DirectWatchConfiguration?
        var unavailableReason: String?
        let activeSensorStart = activeSensor?.startDate
        if var current = saved {
            unavailableReason = DirectWatchDexcomPhone.refreshConfiguration(
                &current, peripherals: BLEPeripheralAccessor(coreDataManager: coreDataManager).getBLEPeripherals(),
                activeSensorStart: activeSensorStart, isMaster: UserDefaults.standard.isMaster
            )
            current.isMgDl = UserDefaults.standard.bloodGlucoseUnitIsMgDl
            current.low = UserDefaults.standard.lowMarkValue
            current.high = UserDefaults.standard.highMarkValue
            let alerts = DirectWatchPhoneSettings.directWatchAlertSettings(coreDataManager: coreDataManager)
            current.urgentLowSchedule = alerts.urgentLowSchedule
            current.lowSchedule = alerts.lowSchedule
            refreshed = current
        }
        let configuration: DirectWatchConfiguration?
        let isConfigured: Bool
        let advanceAvailabilityRevision: Bool
        switch DirectWatchDualLinkPolicy.phoneSetupPublication(
            saved: saved, refreshed: refreshed,
            previousUnavailableReason: UserDefaults.standard.string(forKey: DirectWatchSettings.unavailableReasonKey),
            unavailableReason: unavailableReason
        ) {
        case .refresh(let change):
            DirectWatchSettings.saveSetup(change)
            autoHandoff.refresh()
            return
        case .publish(let availableConfiguration, let hasSetup, let availabilityChanged):
            configuration = availableConfiguration
            isConfigured = hasSetup
            advanceAvailabilityRevision = availabilityChanged
        }
        if advanceAvailabilityRevision {
            trace("Direct to Watch availability: %{public}@", log: log, category: ConstantsLog.categoryWatchManager, type: .info, unavailableReason ?? "ready")
            // Availability transitions must also be ordered, so a delayed suspension cannot
            // override a newer ready configuration received through another WCSession channel.
            DirectWatchSettings.advanceRevision()
        }
        // Its settings need the final revision. The Watch would refuse them after the general ones below.
        autoHandoff.refresh()
        UserDefaults.standard.set(unavailableReason, forKey: DirectWatchSettings.unavailableReasonKey)
        if advanceAvailabilityRevision {
            NotificationCenter.default.post(name: DirectWatchSettings.statusChanged, object: nil)
        }
        DirectWatchSettings.resetTestingOverridesIfCollectionUnavailable()
        var payload: [String: Any] = ["directWatchEnabled": configuration != nil,
                                      "directWatchLibreStandbyGeneration": libreStandbyGeneration,
                                      "directWatchConfigured": isConfigured,
                                      "directWatchCollectionViewAvailable": configuration != nil,
                                      "directWatchRevision": UserDefaults.standard.double(forKey: DirectWatchSettings.revisionKey),
                                      "directWatchPhoneSyncDisabled": DirectWatchSettings.readingImportBlocked,
                                      "directWatchPhonePaused": DirectWatchDexcomPhone.configuredPhoneCollectionPaused()]
        // The sender compares the encoded data byte for byte. Ignore JSON key ordering.
        let encoder = DirectWatchConfigurationSender.encoder()
        if let control = DirectWatchSettings.collectionControl {
            payload["directWatchCollectionControl"] = try? encoder.encode(control)
        }
        if let unavailableReason { payload["directWatchUnavailableReason"] = unavailableReason }
        if let configuration, let data = try? encoder.encode(configuration) { payload["directWatchConfiguration"] = data }
        let defaults = UserDefaults.standard
        let returnedGrant = isConfigured ? nil : singleLink.confirmedReturnedGrant()
        let cloudUploadRequested = defaults.bool(forKey: DirectWatchUploadSettings.enabledKey)
        let cloudUploadEnabled = (isConfigured || returnedGrant != nil) && cloudUploadRequested
        payload[DirectWatchUploadSettings.enabledKey] = cloudUploadEnabled
        // The value above is also false when only the setup is missing. This one is the user's choice.
        payload[DirectWatchUploadSettings.allowedKey] = cloudUploadRequested

        let (nightscout, credentials) = DirectWatchPhoneSettings.nightscoutConfiguration(
            defaults, cloudUploadEnabled: cloudUploadEnabled, returnedGrantID: returnedGrant?.id
        )
        if let data = try? encoder.encode(nightscout) { payload[DirectWatchUploadSettings.nightscoutConfigurationKey] = data }
        if nightscout.enabled, let data = try? encoder.encode(credentials) { payload[DirectWatchUploadSettings.nightscoutCredentialsKey] = data }

        let (share, shareCredentials) = DirectWatchPhoneSettings.dexcomShareConfiguration(
            defaults, cloudUploadEnabled: cloudUploadEnabled, returnedGrantID: returnedGrant?.id
        )
        if let data = try? encoder.encode(share) { payload[DirectWatchUploadSettings.dexcomShareConfigurationKey] = data }
        if let shareCredentials, let data = try? encoder.encode(shareCredentials) {
            payload[DirectWatchUploadSettings.dexcomShareCredentialsKey] = data
        }
        payload = DirectWatchCompatibility.outgoing(payload)
        // Device crash reports show updateApplicationContext blocking inside WCSession's
        // synchronous applicationContext getter until iOS kills the main thread. Use the
        // existing queued-message receiver instead, with revisions still ordering snapshots.
        // Build the payload on main, where its Core Data inputs belong, then send only values.
        let gate: DirectWatchConfigurationSender.SendGate? = returnedGrant.map { grant in
            { [weak singleLink = self.singleLink] send in
                singleLink?.performIfSelectedWatch(grant.id.standby.binding.watchID, fence: grant.fence, send) ?? false
            }
        }
        configurationSender.enqueue(payload, sendIfCurrent: gate)
        trace("Watch cloud upload configuration queued: revision=%{public}@, enabled=%{public}@, Nightscout=%{public}@, Dexcom Share=%{public}@", log: log, category: ConstantsLog.categoryWatchManager, type: .debug, nightscout.revision.description, cloudUploadEnabled.description, nightscout.enabled.description, share.enabled.description)
    }

    private func receiveDirectWatchPayload(
        _ payload: [String: Any], reply: (([String: Any]) -> Void)? = nil,
        statusFence: DirectWatchSingleLinkPhoneCoordinator.SingleLinkFence? = nil,
        contextFence: DirectWatchSingleLinkPhoneCoordinator.SingleLinkFence? = nil
    ) {
        let payload = DirectWatchCompatibility.normalized(payload)
        let receivedAt = Date()
        DispatchQueue.main.async {
            if let contextFence {
                guard self.session.activationState == .activated, self.singleLink.isCurrentFence(contextFence) else { return }
            }
            if payload["directWatchLogFailed"] as? Bool == true,
               let requestID = payload[DirectWatchSettings.logRequestIDKey] as? String {
                DirectWatchSettings.recordLogRequest(queued: false, requestID: requestID)
            }
            if let control = DirectWatchCollectionControl.decode(payload) {
                DirectWatchSettings.receiveCollectionControl(control)
            }
            if let event = DirectWatchConnectionEvent.decode(payload) { DirectWatchSettings.recordConnection(event) }
            if let status = payload["directWatchStatus"] as? String {
                UserDefaults.standard.set(String(status.prefix(500)), forKey: DirectWatchSettings.lastStatusKey)
                UserDefaults.standard.set(Date(), forKey: DirectWatchSettings.lastStatusDateKey)
                DirectWatchSettings.recordContact()
                if let statusFence, let report = DirectWatchMessages.SingleLinkStatus.decode(payload, receivedAt: receivedAt) {
                    self.singleLink.recordConnectionReport(report, fence: statusFence)
                }
            }
            if let services = payload[DirectWatchUploadSettings.statusKey] as? [String: [String: Any]] {
                self.traceWatchUploadStatus(services)
            }
            let autoReport = DirectWatchAutoHandoff.WatchReport.decode(payload)
            if let autoReport { self.autoHandoff.receive(autoReport) }
            if let request = DirectWatchAutoHandoff.MeetingRequest.decode(payload) { self.autoHandoff.receive(request) }
            guard let data = payload["directWatchReadings"] as? Data, data.count <= 100_000,
                  let readings = try? JSONDecoder().decode([DirectWatchBgReading].self, from: data),
                  contextFence == nil ? readings.count <= ConstantsDirectWatch.maximumSyncBatchReadings : readings.count == 1 else {
                reply?(DirectWatchCompatibility.outgoing(DirectWatchSettings.collectionControl?.payload ?? [:])
                    .merging(self.autoHandoff.replyPayload(to: autoReport), uniquingKeysWith: { _, new in new }))
                return
            }
            let singleLinkGrant = self.singleLink.verifiedCollectingSingleLinkGrant()
            var admitted = readings
            if let singleLinkGrant, self.singleLink.singleLinkSyncBlockedGrant == singleLinkGrant.id {
                admitted.removeAll { $0.physicalSensorSessionId == singleLinkGrant.physicalSensorSessionID }
            }
            let acknowledged = DirectWatchSettings.readingImportBlocked ? [] : (self.importDirectWatchReadings?(admitted) ?? [])
            let confirmed = admitted.filter { acknowledged.contains($0.id) }
            // Either transport can confirm a saved reading for the current grant.
            self.singleLink.recordAcknowledgedReadings(confirmed, for: singleLinkGrant)
            if let latest = confirmed.map(\.timeStamp).max() {
                DirectWatchSettings.recordContact(latestReadingAt: latest)
            }
            if contextFence == nil {
                var feedback: [String: Any] = ["directWatchAcknowledged": acknowledged]
                let wantsBatchFeedback = payload["directWatchWantsBatchFeedback"] as? Bool == true
                if wantsBatchFeedback {
                    let savedIDs = Set(acknowledged)
                    feedback["directWatchUnacknowledged"] = readings.map(\.id).filter { !savedIDs.contains($0) }
                    let blocked = DirectWatchSettings.readingImportBlocked ? readings.count : readings.count - admitted.count
                    trace("Direct to Watch batch: %{public}@ backfilled, %{public}@ blocked by import controls, %{public}@ unconfirmed after import",
                          log: self.log, category: ConstantsLog.categoryWatchManager, type: .info,
                          readings.filter(\.isWatchBackfill).count.description, blocked.description,
                          max(0, readings.count - blocked - acknowledged.count).description)
                }
                let refused = DirectWatchSettings.readingImportBlocked ? [] : self.autoHandoff.sort(
                    admitted, activeSensorID: self.sensorsAccessor.fetchActiveSensor()?.id).refused
                let response = DirectWatchCompatibility.outgoing(feedback.merging(DirectWatchSettings.collectionControl?.payload ?? [:], uniquingKeysWith: { _, new in new }))
                    .merging(self.autoHandoff.replyPayload(to: autoReport), uniquingKeysWith: { _, new in new })
                    .merging(refused.isEmpty ? [:] : [DirectWatchAutoHandoff.refusedReadingsKey: refused], uniquingKeysWith: { _, new in new })
                if let reply { reply(response) }
                else if !acknowledged.isEmpty || wantsBatchFeedback { self.session.transferUserInfo(response) }
                trace("Direct to Watch batch received: %{public}@ readings, %{public}@ acknowledged", log: self.log, category: ConstantsLog.categoryWatchManager, type: .info, readings.count.description, acknowledged.count.description)
            } else if !confirmed.isEmpty {
                trace("Direct to Watch latest reading confirmed from context", log: self.log, category: ConstantsLog.categoryWatchManager, type: .info)
            }
            self.processWatchUpdate(updateTypes: [.status, .bgReadings], forceComplicationUpdate: false)
        }
    }

    // MARK: - overriden functions

    /// when one of the observed settings get changed, possible actions to take
    override public func observeValue(forKeyPath keyPath: String?, of object: Any?, change: [NSKeyValueChangeKey: Any]?, context: UnsafeMutableRawPointer?) {
        guard let keyPath, let key = UserDefaults.Key(rawValue: keyPath) else { return }
        if key == .nightscoutDeviceStatusWasUpdated {
            // Reset the flag only after observing true to avoid a get-set loop.
            if UserDefaults.standard.nightscoutDeviceStatusWasUpdated {
                DispatchQueue.main.async { [weak self] in
                    self?.processWatchUpdate(updateTypes: [.status], forceComplicationUpdate: false)
                }
                UserDefaults.standard.nightscoutDeviceStatusWasUpdated = false
            }
        } else if key == .activeSensorTransmitterId {
            sendDirectWatchConfiguration()
        } else if Self.directWatchUploadSettingsKeys.contains(key) {
            DispatchQueue.main.async { [weak self] in
                DirectWatchSettings.advanceRevision()
                self?.sendDirectWatchConfiguration(refreshSingleLink: true)
            }
        } else if Self.uploadSpacingKeys.contains(key) {
            DispatchQueue.main.async { [weak self] in self?.autoHandoff.refresh() }
        }
    }

    /// The Watch sends these summaries with its regular status. Keep only the last logged value per service.
    private func traceWatchUploadStatus(_ services: [String: [String: Any]]) {
        for service in DirectWatchUploadService.allCases {
            guard let summary = services[service.rawValue],
                  let isReady = summary["enabled"] as? Bool,
                  let pending = summary["pending"] as? Int, pending >= 0 else { continue }
            let lastUpload = (summary["lastUpload"] as? Double).flatMap {
                $0.isFinite ? Date(timeIntervalSince1970: $0) : nil
            }
            let status = DirectWatchUploadServiceStatus(service: service, isReady: isReady, pending: pending,
                hasError: summary["hasError"] as? Bool ?? false, lastUpload: lastUpload)
            guard status != lastWatchUploadStatus[service] else { continue }
            lastWatchUploadStatus[service] = status
            trace("Watch cloud upload status: service=%{public}@, ready=%{public}@, pending=%{public}@, hasError=%{public}@, lastUpload=%{public}@",
                  log: log, category: ConstantsLog.categoryWatchManager, type: .debug, service.rawValue,
                  isReady.description, pending.description, status.hasError.description, lastUpload?.ISO8601Format() ?? "none")
        }
    }

    // MARK: - private functions

    private enum WatchUpdateType: Hashable {
        case status
        case bgReadings
        case agp
    }

    private func activateSessionIfNeeded() {
        sessionActivationLock.lock()
        let shouldActivate = !sessionActivationRequested
        sessionActivationRequested = true
        sessionActivationLock.unlock()

        if shouldActivate {
            session.activate()
        }
    }

    private func completeSessionActivationRequest() {
        sessionActivationLock.lock()
        sessionActivationRequested = false
        sessionActivationLock.unlock()
    }

    private func processWatchUpdate(updateTypes: Set<WatchUpdateType>, forceComplicationUpdate: Bool, therapyMetrics: TherapyMetricsSnapshot? = nil) {
        // KVO and WatchConnectivity may enter on a background queue. Status providers
        // and UI-owned state are read on main without blocking the notifying writer.
        guard Thread.isMainThread else {
            DispatchQueue.main.async { [weak self] in
                self?.processWatchUpdate(updateTypes: updateTypes, forceComplicationUpdate: forceComplicationUpdate, therapyMetrics: therapyMetrics)
            }
            return
        }
        if updateTypes.contains(.status) {
            status = currentStatus(therapyMetrics: therapyMetrics)
        }

        if updateTypes.contains(.bgReadings) {
            bgReadings = currentBgReadings()
        }

        sendDirectWatchConfiguration()
        sendUpdateToWatch(updateTypes: updateTypes, forceComplicationUpdate: forceComplicationUpdate)
    }

    private func currentBgReadings() -> WatchBgReadings {
        // create two simple arrays to send to the watch. One with the bg values in mg/dL and another with the corresponding timestamps
        // this is needed due to the not being able to pass structs that are not codable/hashable
        let hoursOfBgReadingsToSend: Double = 12

        let isMgDl = UserDefaults.standard.bloodGlucoseUnitIsMgDl

        let bgReadingSnapshots = bgReadingsAccessor.getLatestBgReadingSnapshots(limit: nil, fromDate: .now.addingTimeInterval(-3600 * hoursOfBgReadingsToSend), forSensor: nil, ignoreRawData: true, ignoreCalculatedValue: false)

        let slopeOrdinal: Int = !bgReadingSnapshots.isEmpty ? bgReadingSnapshots[0].slopeOrdinal() : 1

        var previousValueInUserUnit = 0.0
        var actualValueInUserUnit = 0.0
        var deltaValueInUserUnit = 0.0

        // add delta if available
        if bgReadingSnapshots.count > 1 {
            previousValueInUserUnit = bgReadingSnapshots[1].finalValue.mgDlToMmol(mgDl: isMgDl)
            actualValueInUserUnit = bgReadingSnapshots[0].finalValue.mgDlToMmol(mgDl: isMgDl)

            // if the values are in mmol/L, then round them to the nearest decimal point in order to get the same precision out of the next operation
            if !isMgDl {
                previousValueInUserUnit = (previousValueInUserUnit * 10).rounded() / 10
                actualValueInUserUnit = (actualValueInUserUnit * 10).rounded() / 10
            }

            deltaValueInUserUnit = actualValueInUserUnit - previousValueInUserUnit
        }

        var bgReadingValues: [Double] = []
        var bgReadingDatesAsDouble: [Double] = []

        for bgReading in bgReadingSnapshots {
            bgReadingValues.append(bgReading.finalValue)
            bgReadingDatesAsDouble.append(bgReading.timeStamp.timeIntervalSince1970)
        }

        return WatchBgReadings(generatedAt: Date().timeIntervalSince1970, hoursIncluded: hoursOfBgReadingsToSend, bgReadingValues: bgReadingValues, bgReadingDatesAsDouble: bgReadingDatesAsDouble, slopeOrdinal: slopeOrdinal, deltaValueInUserUnit: deltaValueInUserUnit)
    }

    private func currentStatus(therapyMetrics: TherapyMetricsSnapshot? = nil) -> WatchStatus {
        var status = WatchStatus()

        status.generatedAt = Date().timeIntervalSince1970
        status.isMgDl = UserDefaults.standard.bloodGlucoseUnitIsMgDl
        status.urgentLowLimitInMgDl = UserDefaults.standard.urgentLowMarkValue
        status.lowLimitInMgDl = UserDefaults.standard.lowMarkValue
        status.highLimitInMgDl = UserDefaults.standard.highMarkValue
        status.urgentHighLimitInMgDl = UserDefaults.standard.urgentHighMarkValue
        status.activeSensorDescription = UserDefaults.standard.activeSensorDescription
        if UserDefaults.standard.isMaster {
            coreDataManager.mainManagedObjectContext.performAndWait {
                let peripherals = BLEPeripheralAccessor(coreDataManager: coreDataManager).getBLEPeripherals()
                if let description = DirectWatchDexcomPhone.selectedAnubisDescription(peripherals: peripherals) {
                    status.activeSensorDescription = description
                }
            }
        }
        if UserDefaults.standard.isMaster {
            let peripherals = BLEPeripheralAccessor(coreDataManager: coreDataManager).getBLEPeripherals()
            if let paused = DirectWatchDexcomPhone.selectedPhoneCollectionPaused(peripherals: peripherals) {
                status.phoneBLECollectionPaused = paused
            }
        }
        status.preferSensorCountdown = UserDefaults.standard.preferSensorCountdown
        status.isMaster = UserDefaults.standard.isMaster
        status.followerDataSourceTypeRawValue = UserDefaults.standard.followerDataSourceType.rawValue
        status.followerBackgroundKeepAliveTypeRawValue = UserDefaults.standard.followerBackgroundKeepAliveType.rawValue
        status.followerConnectionStatusRawValue = UserDefaults.standard.followerDataSourceType == .careLink
            ? CareLinkAccountState.shared.snapshot.status.rawValue
            : nil
        status.keepAliveIsDisabled = !UserDefaults.standard.isMaster && UserDefaults.standard.followerBackgroundKeepAliveType == .disabled

        if let sensorStartDate = UserDefaults.standard.activeSensorStartDate {
            let minutes = Calendar.current.dateComponents([.minute], from: sensorStartDate, to: .now).minute ?? 0
            status.sensorAgeInMinutes = Double(minutes)
        } else {
            status.sensorAgeInMinutes = 0
        }

        status.sensorMaxAgeInMinutes = (UserDefaults.standard.activeSensorMaxSensorAgeInDays ?? 0) * 24 * 60

        if status.isMaster,
           UserDefaults.standard.showSensorNoise,
           let activeSensor = sensorsAccessor.fetchActiveSensor(),
           activeSensor.noiseAlgorithmVersion == ConstantsSensorNoise.algorithmVersion,
           let latestReadingAt = activeSensor.noiseLatestReadingAt {
            let readingAge = Date().timeIntervalSince(latestReadingAt)

            if readingAge >= -TimeInterval(minutes: 5),
               readingAge <= ConstantsSensorNoise.rootWarningFreshness {
                let rawSensorNoiseState = SensorNoiseState(rawValue: activeSensor.noiseStateRaw) ?? .collecting
                status.sensorNoiseStateRawValue = Int(
                    ConstantsSensorNoise.displayState(
                        rawState: rawSensorNoiseState,
                        shortTermNoise: activeSensor.shortTermNoise?.doubleValue,
                        longTermNoise: activeSensor.longTermNoise?.doubleValue,
                        sensitivity: UserDefaults.standard.sensorNoiseSensitivity
                    ).rawValue
                )
            }
        }

        // let's set the state values if we're using a heartbeat
        if let timeStampOfLastHeartBeat = UserDefaults.standard.timeStampOfLastHeartBeat?.timeIntervalSince1970, let secondsUntilHeartBeatDisconnectWarning = UserDefaults.standard.secondsUntilHeartBeatDisconnectWarning {
            status.secondsUntilHeartBeatDisconnectWarning = Int(secondsUntilHeartBeatDisconnectWarning)
            status.timeStampOfLastHeartBeat = timeStampOfLastHeartBeat
        }

        // let's set the follower server connection values if we're using follower mode
        if let timeStampOfLastFollowerConnection = UserDefaults.standard.timeStampOfLastFollowerConnection?.timeIntervalSince1970 {
            status.secondsUntilFollowerDisconnectWarning = UserDefaults.standard.followerDataSourceType.secondsUntilFollowerDisconnectWarning
            status.timeStampOfLastFollowerConnection = timeStampOfLastFollowerConnection
        }

        // CareLink has no Nightscout device-status record, so both sources are normalized before
        // crossing the Watch boundary rather than making the Watch understand either protocol.
        if UserDefaults.standard.dataFlowPolicy.importsTherapyFromCareLink {
            status.aidStatus = CareLinkAccountState.shared.snapshot.aidStatus
        } else if !UserDefaults.standard.dataFlowPolicy.showsAIDData {
            status.aidStatus = nil
        } else if UserDefaults.standard.nightscoutEnabled, UserDefaults.standard.nightscoutUrl != nil, nightscoutSyncManager.deviceStatus.createdAt != .distantPast {
            status.aidStatus = nightscoutSyncManager.deviceStatus.aidStatus
        } else {
            status.aidStatus = nil
        }

        status.therapyMetrics = therapyMetrics ?? TherapyMetricsManager.shared.snapshot()
        return status
    }

    private func currentAGP(requestID: Double, visibleStartDate: Date, visibleEndDate: Date) async -> WatchAGP {
        guard visibleStartDate < visibleEndDate else {
            return WatchAGP(generatedAt: Date().timeIntervalSince1970, requestID: requestID, visibleStartDateAsDouble: visibleStartDate.timeIntervalSince1970, visibleEndDateAsDouble: visibleEndDate.timeIntervalSince1970)
        }

        // use the same AGP calculation as the iOS landscape comparison chart
        // for the Watch app, keep the baseline focused on recent days and only send the compact
        // minute-of-day profile. The Watch maps that profile onto its current chart window locally.
        let baseline = await statisticsManager.landscapeBaseline(referenceDate: visibleEndDate, daysBack: ConstantsGlucoseChartSwiftUI.agpDaysBackWatchApp)
        let agpPoints = GlucoseReportAGPDisplayPoints.smoothedDisplayPoints(from: baseline.agpPoints)

        return WatchAGP(
            generatedAt: Date().timeIntervalSince1970,
            requestID: requestID,
            visibleStartDateAsDouble: visibleStartDate.timeIntervalSince1970,
            visibleEndDateAsDouble: visibleEndDate.timeIntervalSince1970,
            dayCount: baseline.dayCount,
            minuteOfDayValues: agpPoints.map(\.minuteOfDay),
            p5Values: agpPoints.map(\.p5MgDl),
            p25Values: agpPoints.map(\.p25MgDl),
            medianValues: agpPoints.map(\.medianMgDl),
            p75Values: agpPoints.map(\.p75MgDl),
            p95Values: agpPoints.map(\.p95MgDl)
        )
    }

    private func payload(updateTypes: Set<WatchUpdateType>) -> [String: Any]? {
        var payload: [String: Any] = [:]

        if updateTypes.contains(.status), let statusDictionary = status.asDictionary {
            payload["status"] = statusDictionary
        }

        if updateTypes.contains(.bgReadings), let bgReadingsDictionary = bgReadings.asDictionary {
            payload["bgReadings"] = bgReadingsDictionary
        }

        if updateTypes.contains(.agp), let agpDictionary = agp.asDictionary {
            payload["agp"] = agpDictionary
        }

        return payload.isEmpty ? nil : payload
    }

    private func sendUpdateToWatch(updateTypes: Set<WatchUpdateType>, forceComplicationUpdate: Bool) {
        // Pairing and installation state are only valid after WatchConnectivity has activated
        guard session.activationState == .activated else {
            let activationStateString = "\(session.activationState)"
            trace("watch session activationState = %{public}@. Reactivating", log: log, category: ConstantsLog.categoryWatchManager, type: .debug, activationStateString)
            activateSessionIfNeeded()
            return
        }

        guard session.isPaired else {
            trace("no Watch is paired", log: log, category: ConstantsLog.categoryWatchManager, type: .debug)
            return
        }

        guard session.isWatchAppInstalled else {
            trace("watch app is not installed", log: log, category: ConstantsLog.categoryWatchManager, type: .debug)
            return
        }

        // Use the live message path to refresh the full Watch chart.
        if let userInfo = payload(updateTypes: updateTypes) {
            if session.isReachable {
                backgroundUpdates = WatchBackgroundUpdates()
                trace("sending foreground watch update", log: log, category: ConstantsLog.categoryWatchManager, type: .debug)
                session.sendMessage(userInfo, replyHandler: nil, errorHandler: { [weak self] error in
                    guard let self = self else { return }
                    trace("error sending watch update, error = %{public}@", log: self.log, category: ConstantsLog.categoryWatchManager, type: .error, troubleshooting: .detailed(.integration(name: .watch, activity: .failed)), error.localizedDescription)
                })
            } else {
                let hasGlucose = userInfo["bgReadings"] != nil
                let priorityDue = session.isComplicationEnabled && lastForcedComplicationUpdateTimeStamp
                    < .now.addingTimeInterval(-Double(UserDefaults.standard.forceComplicationUpdateInMinutes * 60))
                if hasGlucose && (priorityDue || forceComplicationUpdate) {
                    let updateType: String = forceComplicationUpdate ? "forcing" : "sending"

                    trace("%{public}@ background complication update every %{public}@ minutes", log: log, category: ConstantsLog.categoryWatchManager, type: .info, updateType, UserDefaults.standard.forceComplicationUpdateInMinutes.description)

                    let pending = session.outstandingUserInfoTransfers.filter { $0.userInfo["glucoseWindow"] as? String == "priority" }
                    // A forced refresh can rewrite older points. Keep sending the full chart until it leaves the queue.
                    let needsFullChart = forceComplicationUpdate || pending.contains { $0.userInfo["fullGlucoseRefresh"] as? Bool == true }
                    var update: [String: Any]
                    if watchSupportsGlucoseWindows && !needsFullChart {
                        update = backgroundGlucoseWindow(userInfo, priority: true)
                    } else {
                        update = userInfo
                        update["glucoseWindow"] = "priority"
                        if needsFullChart { update["fullGlucoseRefresh"] = true }
                    }
                    pending.forEach { $0.cancel() }
                    traceGlucoseTransfer(update, kind: "priority")
                    session.transferCurrentComplicationUserInfo(update)
                    backgroundUpdates = WatchBackgroundUpdates()
                    if userInfo["status"] != nil {
                        _ = backgroundUpdates.update(bgReadings.backgroundWindow(lookback: ordinaryGlucoseLookback), status: status)
                    }
                    lastForcedComplicationUpdateTimeStamp = .now
                } else {
                    if hasGlucose {
                        guard watchSupportsGlucoseWindows else { return }
                        if let statusPayload = userInfo["status"] {
                            switch backgroundUpdates.update(bgReadings.backgroundWindow(lookback: ordinaryGlucoseLookback), status: status) {
                            case .unchanged: return
                            case .statusOnly:
                                session.transferUserInfo(["status": statusPayload])
                                return
                            case .glucose: break
                            }
                        } else {
                            // Always honour an explicit chart request, even if reachability just changed.
                            backgroundUpdates = WatchBackgroundUpdates()
                        }
                        let update = backgroundGlucoseWindow(userInfo, priority: false)
                        cancelPendingGlucoseWindow(kind: "ordinary")
                        traceGlucoseTransfer(update, kind: "ordinary")
                        session.transferUserInfo(update)
                        return
                    }

                    trace("sending background watch update", log: log, category: ConstantsLog.categoryWatchManager, type: .debug)

                    if userInfo["status"] != nil { backgroundUpdates.lastStatus = status }
                    session.transferUserInfo(userInfo)
                }
            }
        }
    }

    // WatchConnectivity scopes this directory to the selected Watch and removes it after uninstall.
    private var glucoseWindowSupportFile: URL? {
        session.watchDirectoryURL?.appendingPathComponent("glucose-windows")
    }

    private var ordinaryGlucoseLookback: TimeInterval {
        UserDefaults.standard.enableSmoothing ? ConstantsBgSmoothing.automaticDownstreamRewriteLookbackInterval : 0
    }

    private func backgroundGlucoseWindow(_ payload: [String: Any], priority: Bool) -> [String: Any] {
        let lookback = priority ? ConstantsGlucoseChartSwiftUI.hoursToShowWatchAccessoryRectangular * 3600 : ordinaryGlucoseLookback
        let window = bgReadings.backgroundWindow(lookback: lookback)
        guard var readings = payload["bgReadings"] as? [String: Any],
              let latest = window.bgReadingDatesAsDouble.first else { return payload }
        readings["bgReadingDatesAsDouble"] = window.bgReadingDatesAsDouble
        readings["bgReadingValues"] = window.bgReadingValues
        readings["replaceFrom"] = latest - lookback

        var update = payload
        update["bgReadings"] = readings
        update["glucoseWindow"] = priority ? "priority" : "ordinary"
        return update
    }

    // Supersede only glucose windows in the same lane. Keep control transfers independent.
    private func cancelPendingGlucoseWindow(kind: String) {
        for transfer in session.outstandingUserInfoTransfers where transfer.userInfo["glucoseWindow"] as? String == kind {
            transfer.cancel()
        }
    }

    private func traceGlucoseTransfer(_ payload: [String: Any], kind: String) {
        guard let readings = payload["bgReadings"] as? [String: Any],
              let dates = readings["bgReadingDatesAsDouble"] as? [Double],
              let latest = dates.first else { return }
        trace("watch glucose submission %{public}@ latest=%{public}@ points=%{public}@ queued=%{public}@ priorityRemaining=%{public}@", log: log, category: ConstantsLog.categoryWatchManager, type: .info, kind, String(latest), String(dates.count), String(session.outstandingUserInfoTransfers.count), String(session.remainingComplicationUserInfoTransfers))
    }

    // MARK: - Public functions

    func updateTherapyMetrics(_ snapshot: TherapyMetricsSnapshot) {
        processWatchUpdate(updateTypes: [.status], forceComplicationUpdate: false, therapyMetrics: snapshot)
    }

    func updateWatchApp(forceComplicationUpdate: Bool) {
        processWatchUpdate(updateTypes: [.status, .bgReadings], forceComplicationUpdate: forceComplicationUpdate)
    }

    deinit {
        directWatchObservers.forEach { NotificationCenter.default.removeObserver($0) }
        for key in Self.directWatchUploadSettingsKeys + Self.uploadSpacingKeys {
            UserDefaults.standard.removeObserver(self, forKeyPath: key.rawValue)
        }
        UserDefaults.standard.removeObserver(self, forKeyPath: UserDefaults.Key.nightscoutDeviceStatusWasUpdated.rawValue)
        UserDefaults.standard.removeObserver(self, forKeyPath: UserDefaults.Key.activeSensorTransmitterId.rawValue)
    }
}

// A status change can arrive between sensor readings. Keep the pending glucose transfer
// intact unless the readings themselves changed, including corrections to earlier values.
struct WatchBackgroundUpdates {
    private var lastReadings: WatchBgReadings?
    var lastStatus: WatchStatus?
    enum Update { case glucose, statusOnly, unchanged }

    mutating func update(_ readings: WatchBgReadings, status: WatchStatus) -> Update {
        defer { lastStatus = status }
        let latest = readings.bgReadingDatesAsDouble.first
        let last = lastReadings?.bgReadingDatesAsDouble.first
        // New minute readings can wait for the next ordinary update. Corrections to the
        // last submitted reading and retries still go through as soon as they are seen.
        if let latest, let last, latest > last, latest - last < WatchBgReadings.backgroundReadingSpacing {
            return statusUpdate(status)
        }
        var previous = lastReadings
        previous?.generatedAt = readings.generatedAt
        guard previous == readings else {
            lastReadings = readings
            return .glucose
        }
        return statusUpdate(status)
    }

    private func statusUpdate(_ status: WatchStatus) -> Update {
        // Missing metrics use the time of each snapshot, even when nothing has changed.
        var previousStatus = lastStatus
        previousStatus?.generatedAt = status.generatedAt
        if let metrics = status.therapyMetrics {
            if metrics.iob.amount == nil { previousStatus?.therapyMetrics?.iob.referenceDate = metrics.iob.referenceDate }
            if metrics.cob.amount == nil { previousStatus?.therapyMetrics?.cob.referenceDate = metrics.cob.referenceDate }
        }
        return previousStatus == status ? .unchanged : .statusOnly
    }

    mutating func failed(generatedAt: Double) {
        if lastReadings?.generatedAt == generatedAt { lastReadings = nil }
    }
}

// MARK: - conform to WCSessionDelegate protocol

extension WatchManager: WCSessionDelegate {
    func session(_: WCSession, didFinish userInfoTransfer: WCSessionUserInfoTransfer, error: Error?) {
        guard error != nil, let readings = userInfoTransfer.userInfo["bgReadings"] as? [String: Any],
              let generatedAt = readings["generatedAt"] as? Double else { return }
        DispatchQueue.main.async { [weak self] in
            self?.backgroundUpdates.failed(generatedAt: generatedAt)
        }
    }

    func sessionDidBecomeInactive(_: WCSession) {
        singleLink.invalidateWatchSelection()
        singleLink.publishWatchStandbyStatus()
    }

    func sessionDidDeactivate(_: WCSession) {
        singleLink.invalidateWatchSelection()
        session.delegate = self
        activateSessionIfNeeded()
    }

    func session(_ session: WCSession, activationDidCompleteWith activationState: WCSessionActivationState, error: Error?) {
        completeSessionActivationRequest()
        sendDirectWatchConfiguration(refreshSingleLink: true)
        singleLink.publishWatchStandbyStatus()

        if let error {
            trace("watch session activation failed, error = %{public}@", log: log, category: ConstantsLog.categoryWatchManager, type: .error, troubleshooting: .detailed(.integration(name: .watch, activity: .failed)), error.localizedDescription)
            return
        }

        guard activationState == .activated else { return }

        // send the update that was deferred while the session was activating
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.backgroundUpdates = WatchBackgroundUpdates()
            self.watchSupportsGlucoseWindows = self.glucoseWindowSupportFile
                .map { FileManager.default.fileExists(atPath: $0.path) } ?? false
            self.processWatchUpdate(updateTypes: [.status, .bgReadings], forceComplicationUpdate: false)
            Task { await self.retrySingleLinkRevocation() }
        }
    }

    // process any received messages from the watch app
    func session(_ session: WCSession, didReceiveMessage message: [String: Any]) {
        receiveDirectWatchPayload(message)
        // A standalone upload summary is telemetry. It does not request setup or glucose.
        if message.count == 1 && message[DirectWatchUploadSettings.statusKey] != nil { return }
        sendDirectWatchConfiguration()
        // check which type of update the Watch is requesting and call the correct sending function as needed
        if let requestWatchUpdate = message["requestWatchUpdate"] as? String {
            switch requestWatchUpdate {
            case "status":
                DispatchQueue.main.async {
                    self.processWatchUpdate(updateTypes: [.status], forceComplicationUpdate: false)
                }
            case "bgReadings":
                let supportsGlucoseWindows = message["supportsGlucoseWindows"] as? Bool == true
                DispatchQueue.main.async {
                    if self.watchSupportsGlucoseWindows != supportsGlucoseWindows {
                        self.watchSupportsGlucoseWindows = supportsGlucoseWindows
                        if let file = self.glucoseWindowSupportFile {
                            do {
                                if supportsGlucoseWindows {
                                    try Data().write(to: file)
                                } else if FileManager.default.fileExists(atPath: file.path) {
                                    try FileManager.default.removeItem(at: file)
                                }
                            } catch {
                                trace("Could not save Watch glucose capability: %{public}@", log: self.log, category: ConstantsLog.categoryWatchManager, type: .error, error.localizedDescription)
                            }
                        }
                    }
                    self.processWatchUpdate(updateTypes: [.bgReadings], forceComplicationUpdate: false)
                }
            case "agp":
                // the Watch sends the current visible range so iOS can calculate the AGP baseline
                // with the same reference date. The reply is still a compact minute-of-day profile.
                let requestID = message["requestID"] as? Double ?? 0
                let visibleStartDate = Date(timeIntervalSince1970: message["visibleStartDate"] as? Double ?? Date().addingTimeInterval(-12 * 60 * 60).timeIntervalSince1970)
                let visibleEndDate = Date(timeIntervalSince1970: message["visibleEndDate"] as? Double ?? Date().timeIntervalSince1970)

                Task { [weak self] in
                    guard let self else { return }

                    let agp = await self.currentAGP(requestID: requestID, visibleStartDate: visibleStartDate, visibleEndDate: visibleEndDate)

                    DispatchQueue.main.async {
                        self.agp = agp
                        self.sendUpdateToWatch(updateTypes: [.agp], forceComplicationUpdate: false)
                    }
                }
            default:
                break
            }
        }
    }

    func session(_ session: WCSession, didReceiveUserInfo userInfo: [String: Any] = [:]) {
        let payload = DirectWatchCompatibility.normalized(userInfo)
        if DirectWatchMessages.StandbyRequest.isStandbyPayload(payload) {
            guard session === self.session else { return }
            let fence = singleLink.handoffFenceSnapshot()
            DispatchQueue.main.async { self.singleLink.receiveStandbyReceipt(payload, fence: fence) }
            return
        }
        if payload["directWatchReadings"] is Data {
            trace("Direct to Watch readings received via queued user info", log: log, category: ConstantsLog.categoryWatchManager, type: .info)
        }
        receiveDirectWatchPayload(userInfo)
    }

    func session(_ session: WCSession, didReceiveApplicationContext applicationContext: [String: Any]) {
        let fence = singleLink.handoffFenceSnapshot()
        guard session === self.session,
              let data = DirectWatchCompatibility.normalized(applicationContext)["directWatchReadings"] as? Data else { return }
        trace("Direct to Watch readings received via application context", log: log, category: ConstantsLog.categoryWatchManager, type: .info)
        receiveDirectWatchPayload(["directWatchReadings": data], contextFence: fence)
    }

    func session(_ session: WCSession, didReceiveMessage message: [String: Any], replyHandler: @escaping ([String: Any]) -> Void) {
        let message = DirectWatchCompatibility.normalized(message)
        if DirectWatchMessages.HandoffRequest.isHandoffPayload(message) {
            // A request already delivered before NFC recovery or a Watch switch cannot start a new handoff.
            let fence = singleLink.handoffFenceSnapshot()
            guard session === self.session, let request = DirectWatchMessages.HandoffRequest(payload: message) else {
                replyHandler([:])
                return
            }
            Task { @MainActor in
                guard let manager = self.bluetoothPeripheralManager else {
                    replyHandler([:])
                    return
                }
                var reply: [String: Any] = [:]
                do {
                    let result = try await self.singleLink.performSingleLinkHandoff(
                        request.request.direction, for: nil, manager: manager, watchRequest: request.request, requestFence: fence
                    )
                    if case .completed(let completed) = result, completed == request.request {
                        reply = request.payload
                    }
                } catch DirectWatchSingleLinkPolicy.HandoffError.blocked(let block) {
                    reply = request.reply(blockedBy: block)
                } catch {
                    // An unconfirmed request has no reply payload.
                }
                let isCurrent = self.singleLink.isCurrentFence(fence)
                replyHandler(isCurrent ? reply : [:])
            }
            return
        }
        if let probe = message["directWatchLinkProbe"] as? Double {
            DispatchQueue.main.async {
                if let control = DirectWatchCollectionControl.decode(message) {
                    DirectWatchSettings.receiveCollectionControl(control)
                }
                if let event = DirectWatchConnectionEvent.decode(message) { DirectWatchSettings.recordConnection(event) }
                DirectWatchSettings.recordContact()
                let response: [String: Any] = ["directWatchLinkProbe": probe]
                    .merging(DirectWatchSettings.collectionControl?.payload ?? [:], uniquingKeysWith: { _, new in new })
                replyHandler(DirectWatchCompatibility.outgoing(response))
            }
            return
        }
        let statusFence = session === self.session ? singleLink.handoffFenceSnapshot() : nil
        receiveDirectWatchPayload(message, reply: replyHandler, statusFence: statusFence)
    }

    func session(_: WCSession, didReceive file: WCSessionFile) {
        guard DirectWatchCompatibility.normalized(file.metadata ?? [:])["directWatchLog"] as? Bool == true else { return }
        let requestID = DirectWatchCompatibility.normalized(file.metadata ?? [:])[DirectWatchSettings.logRequestIDKey] as? String
        do {
            let attributes = try FileManager.default.attributesOfItem(atPath: file.fileURL.path)
            guard let size = (attributes[.size] as? NSNumber)?.intValue, size > 0, size <= DirectWatchLogReply.maximumBytes else {
                throw CocoaError(.fileReadCorruptFile)
            }
            // WCSession owns this URL only during the callback. Read it before returning.
            importDirectWatchLog(try Data(contentsOf: file.fileURL), requestID: requestID)
        } catch {
            DispatchQueue.main.async { DirectWatchSettings.recordLogRequest(queued: false, requestID: requestID) }
            trace("Direct to Watch log import failed: %{public}@", log: log, category: ConstantsLog.categoryWatchManager, type: .error, error.localizedDescription)
        }
    }

    func session(_: WCSession, didReceiveMessageData _: Data) {}

    func sessionReachabilityDidChange(_ session: WCSession) {
        singleLink.publishWatchStandbyStatus()
        if session.isReachable {
            DispatchQueue.main.async {
                self.singleLink.sendPendingStandbyIfReachable()
                if let manager = self.bluetoothPeripheralManager {
                    Task { await self.singleLink.resumeQueuedHandoffIfReachable(manager: manager) }
                }
                self.singleLink.publishSingleLinkSettings()
                self.processWatchUpdate(updateTypes: [.status, .bgReadings], forceComplicationUpdate: false)
                Task { await self.retrySingleLinkRevocation() }
            }
        }
    }

    func sessionWatchStateDidChange(_: WCSession) {
        singleLink.publishWatchStandbyStatus()
    }
}

/// Builds alert and upload settings for both direct collection modes.
enum DirectWatchPhoneSettings {
    static func directWatchAlertSettings(coreDataManager: CoreDataManager) -> DirectWatchMessages.GrantRequest.Settings.Alerts {
        let entries = AlertEntriesAccessor(coreDataManager: coreDataManager)
        let types = AlertTypesAccessor(coreDataManager: coreDataManager)
        func schedule(_ kind: AlertKind) -> [DirectWatchAlertEntry] {
            entries.getAllEntries(forAlertKind: kind, alertTypesAccessor: types).map {
                DirectWatchAlertEntry(startMinute: Int($0.start), threshold: Double($0.value))
            }
        }
        return .init(isMgDl: UserDefaults.standard.bloodGlucoseUnitIsMgDl,
                     urgentLowSchedule: schedule(.verylow), lowSchedule: schedule(.low))
    }

    static func nightscoutConfiguration(
        _ defaults: UserDefaults, cloudUploadEnabled: Bool, returnedGrantID: DirectWatchPolicyControls.Grant.ID? = nil
    ) -> (DirectWatchNightscoutConfiguration, DirectWatchNightscoutCredentials) {
        let masterEnabledSince = defaults.object(forKey: DirectWatchUploadSettings.enabledSinceKey) as? Date ?? .distantPast
        let (destination, apiKey, token, nightscoutReady) = Self.nightscoutUploadSettings(defaults)
        let nightscoutSince = providerEnabledSince(DirectWatchUploadSettings.nightscoutEnabledSinceKey,
                                                   eligible: nightscoutReady, in: defaults)
        let nightscout = DirectWatchNightscoutConfiguration(version: DirectWatchNightscoutConfiguration.version,
            revision: defaults.double(forKey: DirectWatchSettings.revisionKey), enabled: cloudUploadEnabled && nightscoutReady,
            destination: destination, schedule: defaults.nightscoutUseSchedule ? defaults.nightscoutSchedule : nil,
            enabledSince: max(masterEnabledSince, nightscoutSince), returnedGrantID: returnedGrantID)
        return (nightscout, DirectWatchNightscoutCredentials(secretHash: apiKey?.sha1(), token: token))
    }

    static func dexcomShareConfiguration(
        _ defaults: UserDefaults, cloudUploadEnabled: Bool, returnedGrantID: DirectWatchPolicyControls.Grant.ID? = nil
    ) -> (DirectWatchDexcomShareConfiguration, DirectWatchDexcomShareCredentials?) {
        let (username, password, serialNumber, baseURL, ready) = dexcomShareUploadSettings(defaults)
        let masterEnabledSince = defaults.object(forKey: DirectWatchUploadSettings.enabledSinceKey) as? Date ?? .distantPast
        let shareSince = providerEnabledSince(DirectWatchUploadSettings.dexcomShareEnabledSinceKey, eligible: ready, in: defaults)
        let configuration = DirectWatchDexcomShareConfiguration(
            version: DirectWatchDexcomShareConfiguration.version, revision: defaults.double(forKey: DirectWatchSettings.revisionKey),
            enabled: cloudUploadEnabled && ready, baseURL: ready ? baseURL : nil, username: username, serialNumber: serialNumber,
            schedule: defaults.dexcomShareUploadUseSchedule ? defaults.dexcomShareUploadSchedule : nil,
            enabledSince: max(masterEnabledSince, shareSince), returnedGrantID: returnedGrantID
        )
        guard configuration.enabled, let username, let password else { return (configuration, nil) }
        return (configuration, .init(username: username, password: password))
    }

    static func dexcomShareUploadSettings(_ defaults: UserDefaults)
        -> (username: String?, password: String?, serialNumber: String?, baseURL: String, isReady: Bool) {
        let username = defaults.dexcomShareAccountName?.trimmingCharacters(in: .whitespacesAndNewlines).toNilIfLength0()
        let password = defaults.dexcomSharePassword?.toNilIfLength0()
        let serialNumber = defaults.dexcomShareUploadSerialNumber?.trimmingCharacters(in: .whitespacesAndNewlines).toNilIfLength0()
        let baseURL = defaults.useUSDexcomShareurl ? ConstantsDexcomShare.usBaseShareUrl : ConstantsDexcomShare.globalBaseShareUrl
        let isReady = defaults.uploadReadingstoDexcomShare && defaults.isMaster
            && username != nil && password != nil && serialNumber != nil
        return (username, password, serialNumber, baseURL, isReady)
    }

    static func nightscoutUploadSettings(_ defaults: UserDefaults)
        -> (destination: String?, apiKey: String?, token: String?, isReady: Bool) {
        let destination = DirectWatchNightscoutConfiguration.normalizedDestination(
            defaults.nightscoutUrl?.trimmingCharacters(in: .whitespacesAndNewlines), port: defaults.nightscoutPort)
        let apiKey = defaults.nightscoutAPIKey?.trimmingCharacters(in: .whitespacesAndNewlines).toNilIfLength0()
        let token = defaults.nightscoutToken?.trimmingCharacters(in: .whitespacesAndNewlines).toNilIfLength0()
        let isReady = defaults.dataFlowPolicy.exportsGlucoseToNightscout && destination != nil && (apiKey != nil || token != nil)
        return (destination, apiKey, token, isReady)
    }

    /// The Watch may have sent an automatic reading to the address before a change. The new one doesn't have it.
    static func isSent(_ reading: DirectWatchBgReading, to service: DirectWatchUploadService, _ defaults: UserDefaults = .standard) -> Bool {
        guard (service == .nightscout ? reading.watchNightscoutOwned : reading.watchDexcomShareOwned) == true else { return false }
        guard reading.isAutomatic == true else { return true }
        let destination: String
        switch service {
        case .nightscout:
            destination = DirectWatchUploadDestination.name(nightscoutUploadSettings(defaults).destination)
        case .dexcomShare:
            let share = dexcomShareUploadSettings(defaults)
            destination = DirectWatchUploadDestination.name(share.baseURL, share.username, share.serialNumber)
        }
        return reading.uploadDestinations?.contains(destination) == true
    }

    private static func providerEnabledSince(_ key: String, eligible: Bool, in defaults: UserDefaults) -> Date {
        guard eligible else {
            defaults.removeObject(forKey: key)
            return .distantPast
        }
        if let saved = defaults.object(forKey: key) as? Date { return saved }
        let now = Date()
        defaults.set(now, forKey: key)
        return now
    }
}

/// Keep framework calls off main and retain at most the latest waiting configuration.
/// The lock protects the handoff only. A slow framework call never holds it, so UI and
/// Bluetooth callers can continue replacing the pending snapshot without waiting.
final class DirectWatchConfigurationSender {
    static func encoder() -> JSONEncoder {
        let encoder = JSONEncoder()
        encoder.outputFormatting = .sortedKeys
        return encoder
    }

    typealias SendGate = (_ send: () -> Bool) -> Bool

    private struct Snapshot {
        let payload: [String: Any]
        let sendIfCurrent: SendGate?
    }

    private let queue = DispatchQueue(label: "DirectWatchConfigurationSender", qos: .utility)
    private let lock = NSLock()
    private var pending: Snapshot?
    private var sending = false
    private var lastSent: [String: Any]?
    private let send: ([String: Any], Bool, SendGate?) -> Bool

    /// The changed flag requests replacement of the queued configuration. Return false
    /// when the session is inactive, so the next activation can retry the same snapshot.
    convenience init(send: @escaping ([String: Any], Bool) -> Bool) {
        self.init { payload, changed, gate in
            let sendSnapshot = { send(payload, changed) }
            return gate?(sendSnapshot) ?? sendSnapshot()
        }
    }

    init(send: @escaping ([String: Any], Bool, SendGate?) -> Bool) { self.send = send }

    func enqueue(_ payload: [String: Any], sendIfCurrent: SendGate? = nil) {
        lock.lock()
        pending = Snapshot(payload: payload, sendIfCurrent: sendIfCurrent)
        let shouldStart = !sending
        sending = true
        lock.unlock()
        if shouldStart { queue.async { self.drain() } }
    }

    private func drain() {
        while true {
            lock.lock()
            guard let snapshot = pending else {
                sending = false
                lock.unlock()
                return
            }
            pending = nil
            lock.unlock()
            // Refresh requests may resend an unchanged live message, but must not keep
            // cancelling and recreating an identical background configuration transfer.
            let changed = lastSent.map { !NSDictionary(dictionary: $0).isEqual(to: snapshot.payload) } ?? true
            // Activation can disappear between main's snapshot and this queue's send.
            // Do not suppress the background retry when activation completes again.
            if send(snapshot.payload, changed, snapshot.sendIfCurrent) { lastSent = snapshot.payload }
        }
    }
}
