//
//  DirectWatchSingleLinkPhoneCoordinator.swift
//  xdripswift
//
//  Created by Reinier Nederstigt on 5/12/26.
//  Copyright © 2026 Johan Degraeve. All rights reserved.
//

import CoreData
import Foundation
import OSLog
import WatchConnectivity

/// Owns the iPhone side of Direct to Watch for Libre 2 EU and Libre 3.
///
/// Add Watch Connection prepares the paired Watch for the selected sensor. The
/// iPhone keeps collecting until both devices can confirm a switch. A queued
/// switch records intent only and can be cancelled before the transfer starts.
///
/// Dexcom uses separate Bluetooth slots. Libre has one collector at a time,
/// so the outgoing device releases Bluetooth before the incoming device
/// can take ownership. The saved grant records that transfer across restarts.
/// Matching receipts make retries safe. A Watch change or sensor recovery
/// invalidates requests tied to the previous selection.
///
/// The Libre phone and Watch adapters own the sensor-specific Bluetooth state.
/// The policy validates the transfer, while this coordinator handles transport,
/// persistence and iPhone collection. The shared Watch collector archives
/// readings, evaluates alerts, and syncs readings back for iPhone admission.
/// Reuse the common Direct to Watch screens and diagnostics for both Libre models.
final class DirectWatchSingleLinkPhoneCoordinator: @unchecked Sendable {
    typealias SingleLinkFence = (selection: UUID, recovery: UUID?)
    typealias CollectingGrant = (id: DirectWatchPolicyControls.Grant.ID, physicalSensorSessionID: String)

    private let session: WCSession
    private let coreDataManager: CoreDataManager
    private let sensorsAccessor: SensorsAccessor
    private let log = OSLog(subsystem: ConstantsLog.subSystem, category: ConstantsLog.categoryWatchManager)

    /// Installed during WatchManager initialization, before WatchConnectivity activation.
    var requestConfigurationRefresh: (@MainActor () -> Void)?
    /// Enqueues the retry on the main actor while retaining the session delegate through completion.
    var scheduleDeferredRevocationRetry: (@MainActor () -> Void)?
    var readWatchCollectionAdjustment: (@MainActor (DirectWatchPolicyControls.Binding) -> WatchCollectionAdjustment?)?

    private let watchSelectionLock = NSLock()
    // The recovery event fences an in-flight handoff before the main actor can record recovery.
    private var singleLinkFence: SingleLinkFence = (UUID(), nil)
    @MainActor private var handledSingleLinkRecoveryGeneration: UUID?
    @MainActor private var unsavedSingleLinkRecoveryID: DirectWatchPolicyControls.Grant.ID?
    @MainActor private var singleLinkRevocationDeferred = false
    @MainActor private var updatingWatchStandby = false
    private struct QueuedHandoff: Equatable {
        let peripheralID: NSManagedObjectID
        let request: DirectWatchPolicyControls.HandoffRequest
        let selection: UUID
        let recovery: UUID?

        var fence: SingleLinkFence { (selection, recovery) }
    }

    @MainActor private var queuedHandoff: QueuedHandoff?
    @MainActor private var failedQueuedHandoff: (intent: QueuedHandoff, message: String)?
    @MainActor private(set) var singleLinkSyncBlockedGrant: DirectWatchPolicyControls.Grant.ID?
    @MainActor private var latestSingleLinkAcknowledgement: (grant: DirectWatchPolicyControls.Grant.ID, measuredAt: Date)?
    @MainActor private var latestConnectionReport: (report: DirectWatchMessages.SingleLinkStatus, selection: UUID)?

    init(
        session: WCSession, coreDataManager: CoreDataManager, sensorsAccessor: SensorsAccessor
    ) {
        self.session = session
        self.coreDataManager = coreDataManager
        self.sensorsAccessor = sensorsAccessor
    }

    // MARK: - Selection and recovery generations

    func invalidateWatchSelection() {
        watchSelectionLock.withLock { singleLinkFence.selection = UUID() }
    }

    func fenceRecovery() {
        watchSelectionLock.withLock { singleLinkFence.recovery = UUID() }
    }

    /// Captures the generations on the WatchConnectivity callback queue, before a handoff can suspend.
    func handoffFenceSnapshot() -> SingleLinkFence {
        watchSelectionLock.withLock { singleLinkFence }
    }

    func isCurrentFence(_ fence: SingleLinkFence) -> Bool {
        watchSelectionLock.withLock { singleLinkFence == fence }
    }

    /// Keep a live enqueue on the same side of Watch selection and recovery as the captured fence.
    func performIfCurrentFence(_ fence: SingleLinkFence, _ enqueue: () -> Bool) -> Bool {
        watchSelectionLock.withLock {
            guard singleLinkFence == fence else { return false }
            return enqueue()
        }
    }

    func performIfSelectedWatch(_ watchID: String, fence: SingleLinkFence, _ enqueue: () -> Bool) -> Bool {
        performIfCurrentFence(fence) {
            selectedStandbyWatchID == watchID && enqueue()
        }
    }

    @MainActor private var canExchangeWatchStandby: Bool {
        session.activationState == .activated && session.isReachable
    }

    typealias PhoneSetupStatus = (policy: DirectWatchSingleLinkPolicy.PhoneStatus, canExchange: Bool,
                                  handoffDirection: DirectWatchPolicyControls.Direction, canHandoff: Bool,
                                  handoffQueued: Bool, queuedHandoffFailure: String?, requiresNativeAlgorithm: Bool)

    private typealias SavedConnection = (standby: DirectWatchPolicyControls.Standby?, handoff: DirectWatchSettings.SingleLinkHandoff?)

    @MainActor private func readSavedConnection() throws -> SavedConnection {
        try (DirectWatchSettings.loadWatchStandby(), DirectWatchSettings.loadSingleLinkHandoff())
    }

    @MainActor func watchStandbyStatus(for peripheralID: NSManagedObjectID, canPrepare: Bool) -> PhoneSetupStatus {
        let canExchange = canExchangeWatchStandby
        let saved = try? readSavedConnection()
        let selection = saved == nil ? nil : readStandbySelection(for: peripheralID).source
        let selectedBinding = selection?.binding
        let status = DirectWatchSingleLinkPolicy.phoneStatus(
            selectedBinding: selectedBinding, standby: saved?.standby, phoneGrant: saved?.handoff?.grant,
            canPrepareBinding: canPrepare, isBusy: updatingWatchStandby,
            matchesSavedDevice: matchesStandbyDevice(saved?.standby, peripheral: selection?.peripheral)
        )
        let request = saved.flatMap { phoneRequest(for: peripheralID, saved: $0) }
        let intent = request.flatMap { status.isPrepared ? makeQueuedHandoff($0, for: peripheralID) : nil }
        let isQueued = intent != nil && queuedHandoff == intent
        let failure = failedQueuedHandoff.flatMap { $0.intent == intent ? $0.message : nil }
        let direction = request?.direction ?? .toWatch
        let requiresNativeAlgorithm = direction == .toWatch && (selection?.peripheral as? Libre2)?.blePeripheral.webOOPEnabled == false
        // A retry can continue after the phone has already released its Bluetooth connection.
        let canRequest = request?.direction == .toPhone ? !updatingWatchStandby : status.handoff.enabled && (status.handoff.isRetry || canPrepare)
        return (status, canExchange, direction, canRequest && intent != nil && !isQueued && !requiresNativeAlgorithm,
                isQueued, failure, requiresNativeAlgorithm)
    }

    // MARK: - Queued switch intent

    @MainActor private func phoneRequest(
        _ direction: DirectWatchPolicyControls.Direction? = nil, for peripheralID: NSManagedObjectID?, saved: SavedConnection
    ) -> DirectWatchPolicyControls.HandoffRequest? {
        if direction != .toWatch, let peripheralID, saved.handoff?.source.peripheralID == peripheralID.uriRepresentation(),
           let request = DirectWatchSingleLinkPolicy.phoneReturnRequest(for: saved.standby, current: saved.handoff?.grant) {
            return request
        }
        guard direction != .toPhone else { return nil }
        return DirectWatchSingleLinkPolicy.phoneOutboundRequest(for: saved.standby, current: saved.handoff?.grant)
    }

    @MainActor private func makeQueuedHandoff(_ request: DirectWatchPolicyControls.HandoffRequest,
                                               for peripheralID: NSManagedObjectID) -> QueuedHandoff? {
        let fence = handoffFenceSnapshot()
        guard fence.recovery == handledSingleLinkRecoveryGeneration, unsavedSingleLinkRecoveryID == nil,
              readStandbySelection(for: peripheralID).source?.binding == request.standby.binding,
              isCurrentFence(fence) else { return nil }
        return QueuedHandoff(peripheralID: peripheralID, request: request, selection: fence.selection, recovery: fence.recovery)
    }

    @MainActor private func currentPhoneHandoff(_ direction: DirectWatchPolicyControls.Direction,
                                               for peripheralID: NSManagedObjectID) throws -> QueuedHandoff {
        let saved = try readSavedConnection()
        guard let request = phoneRequest(direction, for: peripheralID, saved: saved),
              let intent = makeQueuedHandoff(request, for: peripheralID) else {
            throw DirectWatchSingleLinkPolicy.HandoffError.unavailable
        }
        return intent
    }

    @MainActor func cancelQueuedHandoff(for peripheralID: NSManagedObjectID) {
        guard queuedHandoff?.peripheralID == peripheralID else { return }
        queuedHandoff = nil
        publishWatchStandbyStatus()
    }

    @MainActor func resumeQueuedHandoffIfReachable(manager: BluetoothPeripheralManaging) async {
        do { try await runQueuedHandoffIfReachable(manager: manager, reportsDeferredFailure: true) }
        catch {
            trace("Queued Direct to Watch switch could not be completed", log: log,
                  category: ConstantsLog.categoryWatchManager, type: .error)
        }
    }

    @MainActor private func runQueuedHandoffIfReachable(
        manager: BluetoothPeripheralManaging, reportsDeferredFailure: Bool = false
    ) async throws {
        guard canExchangeWatchStandby, !updatingWatchStandby, let intent = queuedHandoff else { return }
        queuedHandoff = nil
        publishWatchStandbyStatus()
        defer { publishWatchStandbyStatus() }

        guard (try? currentPhoneHandoff(intent.request.direction, for: intent.peripheralID)) == intent else { return }
        do {
            _ = try await performSingleLinkHandoff(intent.request.direction, for: intent.peripheralID, manager: manager,
                                                  watchRequest: nil, requestFence: intent.fence, expectedPhoneRequest: intent.request)
        } catch {
            let failure = error as NSError
            let linkLost = !canExchangeWatchStandby
                || (failure.domain == WCErrorDomain && failure.code == WCError.Code.notReachable.rawValue)
            if linkLost, (try? currentPhoneHandoff(intent.request.direction, for: intent.peripheralID)) == intent {
                queuedHandoff = intent
                return
            }
            if reportsDeferredFailure {
                let message: String
                if case .blocked(let block) = error as? DirectWatchSingleLinkPolicy.HandoffError {
                    message = block.message
                } else {
                    message = intent.request.direction == .toPhone ? TextsDirectWatch.returnUnconfirmed : TextsDirectWatch.handoffUnconfirmed
                }
                failedQueuedHandoff = (intent, message)
            }
            throw error
        }
    }

    // MARK: - Watch connection setup

    @MainActor func confirmedStandbyGeneration(activeSensorID: String?) -> UUID? {
        guard let saved = try? readSavedConnection() else { return nil }
        return confirmedStandby(activeSensorID: activeSensorID, saved: saved)?.id.generation
    }

    @MainActor private func confirmedStandby(
        activeSensorID: String?, saved: SavedConnection
    ) -> DirectWatchPolicyControls.Standby? {
        guard UserDefaults.standard.isMaster else { return nil }
        return DirectWatchSingleLinkPolicy.confirmedStandby(
            saved.standby, phoneGrant: saved.handoff?.grant,
            activeSensorID: activeSensorID, selectedWatchID: selectedStandbyWatchID
        )
    }

    @MainActor private func matchesStandbyDevice(
        _ standby: DirectWatchPolicyControls.Standby?, peripheral: DirectWatchSingleLinkSelection.Peripheral?
    ) -> Bool {
        guard let standby, standby.state == .ready, let peripheral, !peripheral.isDeleted,
              selectedStandbyWatchID == standby.id.binding.watchID else { return false }
        return peripheral.blePeripheral.sensorSerialNumber == standby.id.binding.deviceID
    }

    /// Disconnecting in Devices can end the app's Sensor row without ending the physical Libre.
    /// Prepare a fresh binding after reconnect, using the existing Watch acknowledgement path.
    @MainActor func restoreStandbyAfterReconnect(manager: BluetoothPeripheralManaging) async {
        let fence = handoffFenceSnapshot()
        guard !updatingWatchStandby, fence.recovery == handledSingleLinkRecoveryGeneration,
              unsavedSingleLinkRecoveryID == nil, let standby = try? DirectWatchSettings.loadWatchStandby(),
              standby.state == .ready, let activeSensor = sensorsAccessor.fetchActiveSensor(),
              activeSensor.id != standby.id.binding.sensorSessionID,
              let peripheralID = DirectWatchLibre3Phone.activePeripheralID(manager: manager)
                ?? DirectWatchLibre2Phone.activePeripheralID(manager: manager),
              let selection = readStandbySelection(for: peripheralID).source,
              matchesStandbyDevice(standby, peripheral: selection.peripheral),
              selection.peripheral?.blePeripheral.shouldconnect == true else { return }
        // An unconfirmed return still needs its matching grant. Leave that transfer available.
        do {
            if let grant = try DirectWatchSettings.loadSingleLinkHandoff()?.grant {
                guard case .phone(_, let phase) = grant, phase.isRetired, phase != .returned(confirmed: false) else { return }
            }
            _ = try await updateWatchStandby(.prepare, for: peripheralID, canPrepare: {
                if peripheralID.entity.name == "Libre3" {
                    return DirectWatchLibre3Phone.activePeripheralID(manager: manager) == peripheralID
                }
                return DirectWatchLibre2Phone.canPrepare(for: peripheralID, manager: manager)
            })
        } catch {
            trace("Direct to Watch could not refresh the Libre standby binding", log: log,
                  category: ConstantsLog.categoryWatchManager, type: .debug)
        }
    }

    @MainActor func updateWatchStandby(
        _ action: DirectWatchSingleLinkPolicy.StandbyAction, for peripheralID: NSManagedObjectID,
        canPrepare: @MainActor () -> Bool
    ) async throws -> Bool {
        typealias Policy = DirectWatchSingleLinkPolicy

        func readSelection() -> (binding: DirectWatchPolicyControls.Binding?, generation: UUID) {
            let current = readStandbySelection(for: peripheralID)
            if action == .remove, let saved = try? DirectWatchSettings.loadWatchStandby(),
               matchesStandbyDevice(saved, peripheral: current.source?.peripheral) {
                return (saved.id.binding, current.generation)
            }
            return (action == .prepare && !canPrepare() ? nil : current.source?.binding, current.generation)
        }

        let selection = readSelection()
        let canExchange = action == .prepare ? selectedStandbyWatchID != nil : canExchangeWatchStandby
        guard !updatingWatchStandby, canExchange, let binding = selection.binding else { throw Policy.StandbyError.unavailable }
        let current = try DirectWatchSettings.loadWatchStandby()
        let handoff = try DirectWatchSettings.loadSingleLinkHandoff()
        let phoneGrant = handoff?.grant
        let fence = handoffFenceSnapshot()
        guard fence.selection == selection.generation else { throw Policy.StandbyError.unavailable }
        let revision = max(Date.now.timeIntervalSince1970, (current?.id.revision ?? 0).nextUp)
        guard revision.isFinite else { throw DirectWatchSingleLinkPolicy.StandbyError.unavailable }
        let candidate = DirectWatchPolicyControls.Standby.ID(binding: binding, generation: UUID(), revision: revision)
        updatingWatchStandby = true
        defer {
            updatingWatchStandby = false
            resumeDeferredSingleLinkRevocation()
            NotificationCenter.default.post(name: DirectWatchSettings.statusChanged, object: nil)
        }

        return try await DirectWatchSingleLinkPolicy.updateWatchStandby(
            action, candidate: candidate, current: current, phoneGrant: phoneGrant, canExchange: canExchange,
            readSelection: readSelection,
            save: { standby in
                try self.watchSelectionLock.withLock {
                    guard self.singleLinkFence == fence else {
                        throw DirectWatchSingleLinkPolicy.StandbyError.unconfirmed
                    }
                    try DirectWatchSettings.saveWatchStandby(standby)
                }
                self.publishWatchStandbyStatus()
                if standby.state == .removed { self.requestConfigurationRefresh?() }
            },
            exchange: { action, id in
                let request = try DirectWatchMessages.StandbyRequest(action: action, id: id)
                if action == .prepare {
                    let queued = performIfSelectedWatch(id.binding.watchID, fence: fence) {
                        if !session.outstandingUserInfoTransfers.contains(where: { request.receipt(in: $0.userInfo) != nil }) {
                            session.transferUserInfo(request.payload)
                        }
                        return true
                    }
                    guard queued else { throw Policy.StandbyError.unconfirmed }
                    trace("Direct to Watch Standby queued", log: log, category: ConstantsLog.categoryWatchManager, type: .info)
                    sendPendingStandbyIfReachable(requiresLibre3Support: peripheralID.entity.name == "Libre3")
                    return .queued
                }
                guard canExchangeWatchStandby, isCurrentFence(fence) else { throw Policy.StandbyError.unavailable }
                return try await withCheckedThrowingContinuation { continuation in
                    session.sendMessage(request.payload, replyHandler: { reply in
                        continuation.resume(returning: .reply(request.receipt(in: reply)))
                    }, errorHandler: { continuation.resume(throwing: $0) })
                }
            }
        )
    }

    @MainActor func sendPendingStandbyIfReachable(requiresLibre3Support: Bool = true) {
        let fence = handoffFenceSnapshot()
        guard canExchangeWatchStandby, let standby = try? DirectWatchSettings.loadWatchStandby(),
              standby.state == .pending, standby.id.binding.sensorSessionID == sensorsAccessor.fetchActiveSensor()?.id,
              let request = try? DirectWatchMessages.StandbyRequest(action: .prepare, id: standby.id) else { return }
        _ = performIfSelectedWatch(standby.id.binding.watchID, fence: fence) {
            session.sendMessage(request.payload, replyHandler: { [weak self] reply in
                DispatchQueue.main.async {
                    guard let self, request.receipt(in: reply) != nil else { return }
                    self.receiveStandbyReceipt(reply, fence: fence, requiresLibre3Support: requiresLibre3Support)
                }
            }, errorHandler: nil)
            return true
        }
    }

    @MainActor func receiveStandbyReceipt(_ payload: [String: Any], fence: SingleLinkFence, requiresLibre3Support: Bool = true) {
        guard !requiresLibre3Support || payload["directWatchLibre3Version"] as? Int == 1,
              let request = DirectWatchMessages.StandbyRequest(payload: payload), request.action == .prepare,
              let standby = try? DirectWatchSettings.loadWatchStandby(), standby.state == .pending,
              let sensor = sensorsAccessor.fetchActiveSensor(), UserDefaults.standard.isMaster,
              sensor.id == standby.id.binding.sensorSessionID,
              let ready = DirectWatchPolicyControls.recordReadiness(
                  .standbySaved(request.id), for: standby, selectedBinding: standby.id.binding
              ) else { return }

        do {
            try watchSelectionLock.withLock {
                guard singleLinkFence == fence, selectedStandbyWatchID == standby.id.binding.watchID else {
                    throw DirectWatchSingleLinkPolicy.StandbyError.unconfirmed
                }
                try DirectWatchSettings.saveWatchStandby(ready)
            }
            trace("Direct to Watch Standby confirmed", log: log, category: ConstantsLog.categoryWatchManager, type: .info)
            publishWatchStandbyStatus()
            requestConfigurationRefresh?()
        } catch {
            trace("Direct to Watch Standby receipt was not saved", log: log, category: ConstantsLog.categoryWatchManager, type: .error)
        }
    }

    /// Performs the handoff for the selected saved peripheral.
    // MARK: - Collector handoff

    @MainActor func handoffSingleLink(
        _ direction: DirectWatchPolicyControls.Direction, for peripheralID: NSManagedObjectID, manager: BluetoothPeripheralManaging
    ) async throws {
        guard !updatingWatchStandby else { throw DirectWatchSingleLinkPolicy.HandoffError.unavailable }
        queuedHandoff = try currentPhoneHandoff(direction, for: peripheralID)
        failedQueuedHandoff = nil
        publishWatchStandbyStatus()
        try await runQueuedHandoffIfReachable(manager: manager)
    }

    @MainActor func performSingleLinkHandoff(
        _ direction: DirectWatchPolicyControls.Direction, for requestedPeripheralID: NSManagedObjectID?,
        manager: BluetoothPeripheralManaging, watchRequest: DirectWatchPolicyControls.HandoffRequest?,
        requestFence: SingleLinkFence?, expectedPhoneRequest: DirectWatchPolicyControls.HandoffRequest? = nil
    ) async throws -> DirectWatchSingleLinkPolicy.HandoffResult {
        typealias Policy = DirectWatchSingleLinkPolicy
        typealias Grant = DirectWatchPolicyControls.Grant
        typealias Request = DirectWatchMessages.GrantRequest
        let recovery = watchSelectionLock.withLock { singleLinkFence.recovery }
        guard !updatingWatchStandby, recovery == handledSingleLinkRecoveryGeneration, unsavedSingleLinkRecoveryID == nil,
              requestFence == nil || requestFence?.recovery == recovery, canExchangeWatchStandby else {
            throw Policy.HandoffError.unavailable
        }
        let connection = try readSavedConnection()
        var saved = connection.handoff
        guard let standby = connection.standby,
              let request = watchRequest ?? phoneRequest(direction, for: requestedPeripheralID, saved: connection),
              expectedPhoneRequest == nil || expectedPhoneRequest == request,
              let admission = Policy.admitPhoneHandoff(
                  request, direction: direction, fromWatch: watchRequest != nil, preparation: standby, current: saved?.grant
              ) else { throw Policy.HandoffError.unavailable }

        guard let peripheralID = requestedPeripheralID ?? (admission == .newGrant
            ? (DirectWatchLibre2Phone.activePeripheralID(manager: manager) ?? DirectWatchLibre3Phone.activePeripheralID(manager: manager))
            : DirectWatchLibre2Phone.savedPeripheralID(for: saved?.source.peripheralID, coreDataManager: coreDataManager)
        ) else {
            throw Policy.HandoffError.unavailable
        }
        let selection = readStandbySelection(for: peripheralID)
        guard requestFence == nil || requestFence?.selection == selection.generation,
              let peripheral = selection.source?.peripheral, let binding = selection.source?.binding, standby.id.binding == binding,
              let sensorStartDate = selection.sensorStartDate else { throw Policy.HandoffError.unavailable }
        let fence: SingleLinkFence = (selection.generation, recovery)
        let savedSource = admission == .newGrant ? nil : saved?.source
        let phone = try provider(for: peripheralID).init(for: peripheral, manager: manager, binding: binding,
                                             sensorStartDate: sensorStartDate, savedSource: savedSource, direction: direction)
        let watchCollectionAdjustment: WatchCollectionAdjustment?
        if admission == .newGrant {
            watchCollectionAdjustment = readWatchCollectionAdjustment?(binding)
            guard watchCollectionAdjustment?.isValid != false,
                  watchCollectionAdjustment != nil || !UserDefaults.standard.enableAdjustment else {
                throw Policy.HandoffError.blocked(.watchAdjustmentUnavailable)
            }
        } else {
            watchCollectionAdjustment = saved?.watchCollectionAdjustment
        }

        updatingWatchStandby = true
        defer { finishSingleLinkOperation() }

        func isCurrent(_ grant: Grant?) -> Bool {
            let current = readStandbySelection(for: peripheralID)
            guard current.generation == selection.generation, current.source?.binding == binding,
                  current.source?.peripheral === peripheral, saved?.grant == grant else { return false }
            switch direction {
            case .toWatch:
                guard phone.isCurrent(sensorStartDate: current.sensorStartDate) else { return false }
            case .toPhone:
                guard Policy.isCurrentForPhoneReturn(
                    grant, matchesSource: phone.matchesSource(sensorStartDate: current.sensorStartDate),
                    canRestoreDisabledPhoneLink: phone.canRestoreDisabledPhoneLink,
                    isPhoneLinkAvailableForAdoption: phone.isPhoneLinkAvailableForAdoption
                ) else { return false }
            }
            do {
                let preparation = try DirectWatchSettings.loadWatchStandby()
                let record = try DirectWatchSettings.loadSingleLinkHandoff()
                return record == saved && preparation?.id == standby.id && preparation?.state == .ready
                    && isCurrentFence(fence)
            } catch { return false }
        }

        var receivedWatchReleaseAt: Date?
        var preflightedStartSettings: Request.Settings?

        func save(_ grant: Grant, source: DirectWatchSingleLinkSource) throws {
            guard isCurrent(saved?.grant) else { throw Policy.HandoffError.unconfirmed }
            let watchReleaseReceivedAt = try Policy.watchReleaseTimeForSave(
                grant, previous: saved?.grant, savedReleaseTime: saved?.watchReleaseReceivedAt,
                receivedReleaseTime: receivedWatchReleaseAt
            )
            let record = DirectWatchSettings.SingleLinkHandoff(grant: grant, source: source,
                                                          watchReleaseReceivedAt: watchReleaseReceivedAt,
                                                          watchCollectionAdjustment: watchCollectionAdjustment)
            try watchSelectionLock.withLock {
                guard singleLinkFence == fence else {
                    throw Policy.HandoffError.unconfirmed
                }
                try DirectWatchSettings.saveSingleLinkHandoff(record)
            }
            saved = record
            if case .phone(_, .releasingPhone) = grant { publishWatchStandbyStatus() }
            if case .phone(_, .returned(confirmed: true)) = grant {
                DirectWatchSettings.advanceRevision()
                requestConfigurationRefresh?()
            }
        }

        func exchange(action: Request.Action, id: Request.ID, profile: Data? = nil) async throws -> Request.Receipt? {
            guard canExchangeWatchStandby, isCurrent(saved?.grant) else { throw Policy.HandoffError.unconfirmed }
            if action == .start {
                guard let profile, try phone.canSendStart(profile) else { throw Policy.HandoffError.unconfirmed }
            }
            let settings = action == .start
                ? (preflightedStartSettings ?? makeSingleLinkGrantSettings(for: id, watchCollectionAdjustment: watchCollectionAdjustment)) : nil
            let request = try Request(action: action, id: id, profile: profile, settings: settings)
            let provisioning = action == .ready ? try (phone as? DirectWatchLibre3Phone)?.provisioning(for: id) : nil
            let isLibre3 = phone is DirectWatchLibre3Phone
            let diagnostic = "Libre 3 handoff \(action.rawValue), grant=\(id.generation.uuidString.prefix(8))"
            if isLibre3 {
                trace("%{public}@, sending, provisioningAttached=%{public}@", log: log, category: ConstantsLog.categoryWatchManager,
                      type: .info, diagnostic, String(provisioning != nil))
            }
            do {
                let receipt = try await exchangeSingleLinkGrant(request, fence: fence, libre3Provisioning: provisioning,
                    requiresWatchAdjustmentSupport: action == .ready && watchCollectionAdjustment?.adjustments.isEmpty == false) {
                    isCurrent(saved?.grant)
                }
                if isLibre3 {
                    trace("%{public}@, acknowledged=%{public}@", log: log, category: ConstantsLog.categoryWatchManager,
                          type: .info, diagnostic, String(receipt != nil))
                }
                return receipt
            } catch {
                if isLibre3 {
                    let failure = error as NSError
                    trace("%{public}@, exchange failed, domain=%{public}@, code=%{public}@", log: log,
                          category: ConstantsLog.categoryWatchManager, type: .error, diagnostic, failure.domain, String(failure.code))
                }
                throw error
            }
        }

        let savePhoneChoice = { self.coreDataManager.saveChangesSynchronously() }
        let result = try await Policy.phoneHandoff(
            request, admission: admission, fromWatch: watchRequest != nil, preparation: standby,
            current: saved?.grant, generation: UUID(),
            effects: .init(
                isCurrent: isCurrent,
                saveNewGrant: { try save($0, source: phone.source) },
                saveGrant: {
                    guard let source = saved?.source else { throw Policy.HandoffError.unconfirmed }
                    try save($0, source: source)
                },
                requestReady: { id in
                    do {
                        // Check the settings envelope before disconnecting the phone.
                        if watchCollectionAdjustment != nil {
                            let settings = self.makeSingleLinkGrantSettings(for: id, watchCollectionAdjustment: watchCollectionAdjustment)
                            _ = try Request(action: .start, id: id, profile: phone.source.profileData,
                                            settings: settings)
                            preflightedStartSettings = settings
                        }
                    } catch {
                        try save(.phone(id, .cancelled), source: phone.source)
                        throw Policy.HandoffError.blocked(.watchAdjustmentUnavailable)
                    }
                    do {
                        return try await exchange(action: .ready, id: id, profile: phone.source.profileData)
                    } catch Policy.HandoffError.blocked(let block) {
                        try save(.phone(id, .cancelled), source: phone.source)
                        throw Policy.HandoffError.blocked(block)
                    }
                },
                releasePhone: { _, isCurrent in
                    guard self.canExchangeWatchStandby else { throw Policy.HandoffError.unconfirmed }
                    return try await phone.release(isCurrent: isCurrent, saveDisabledChoice: savePhoneChoice)
                },
                sendStart: { id, data in
                    let offered = Grant.phone(id, .offeringGrant(resumeData: data))
                    try await phone.verifyRelease(isCurrent: { isCurrent(offered) }, saveDisabledChoice: savePhoneChoice)
                    return try await exchange(action: .start, id: id, profile: data)
                },
                requestRelease: { id in
                    let receipt = try await exchange(action: .release, id: id)
                    let receivedAt = Date()
                    guard case .released(_, .watch, let data)? = receipt, phone.acceptsReturnData(data) else { return nil }
                    receivedWatchReleaseAt = receivedAt
                    return receipt
                },
                confirmReturn: { try await exchange(action: .confirmReturn, id: $0) },
                resumePhone: { _, data in phone.resumeAfterHandoff(data, saveChoice: savePhoneChoice) }
            )
        )
        if watchRequest != nil, !isCurrent(saved?.grant) { throw Policy.HandoffError.unconfirmed }
        if direction == .toWatch { requestConfigurationRefresh?() }
        return result
    }

    @MainActor private func exchangeSingleLinkGrant(
        _ request: DirectWatchMessages.GrantRequest, fence: SingleLinkFence, libre3Provisioning: Data? = nil,
        requiresWatchAdjustmentSupport: Bool = false, isCurrent: () -> Bool
    ) async throws -> DirectWatchPolicyControls.Receipt? {
        var payload = request.payload
        if let libre3Provisioning { payload[DirectWatchLibre3Profile.credentialMessageKey] = libre3Provisioning }
        return try await withCheckedThrowingContinuation { continuation in
            guard canExchangeWatchStandby, isCurrent() else {
                continuation.resume(throwing: DirectWatchSingleLinkPolicy.HandoffError.unconfirmed)
                return
            }
            watchSelectionLock.withLock {
                // In particular, a successful NFC callback must win against any later Start enqueue.
                guard singleLinkFence == fence else {
                    continuation.resume(throwing: DirectWatchSingleLinkPolicy.HandoffError.unconfirmed)
                    return
                }
                session.sendMessage(payload, replyHandler: { reply in
                    let receipt = request.receipt(in: reply)
                    if requiresWatchAdjustmentSupport, receipt != nil, !request.confirmsWatchAdjustmentSupport(in: reply) {
                        continuation.resume(throwing: DirectWatchSingleLinkPolicy.HandoffError.blocked(.watchAdjustmentUnavailable))
                    } else {
                        continuation.resume(returning: receipt)
                    }
                },
                                    errorHandler: { continuation.resume(throwing: $0) })
            }
        }
    }

    @MainActor private func finishSingleLinkOperation() {
        updatingWatchStandby = false
        resumeDeferredSingleLinkRevocation()
        publishWatchStandbyStatus()
    }

    @MainActor private func resumeDeferredSingleLinkRevocation() {
        guard singleLinkRevocationDeferred else { return }
        singleLinkRevocationDeferred = false
        scheduleDeferredRevocationRetry?()
    }

    @discardableResult
    // MARK: - Sensor recovery and revocation

    @MainActor func retrySingleLinkRevocation(
        for removal: (id: DirectWatchPolicyControls.Grant.ID, fence: SingleLinkFence)? = nil
    ) async -> DirectWatchPolicyControls.Grant.ID? {
        typealias Policy = DirectWatchSingleLinkPolicy
        typealias Grant = DirectWatchPolicyControls.Grant
        let fence = watchSelectionLock.withLock { singleLinkFence }
        if let removal, removal.fence != fence { return nil }
        if updatingWatchStandby { singleLinkRevocationDeferred = true }

        do {
            guard var saved = try DirectWatchSettings.loadSingleLinkHandoff() else {
                handledSingleLinkRecoveryGeneration = fence.recovery
                return nil
            }

            func persist(_ grant: Grant) throws {
                let record = DirectWatchSettings.SingleLinkHandoff(grant: grant, source: saved.source,
                                                                  watchCollectionAdjustment: saved.watchCollectionAdjustment)
                try DirectWatchSettings.saveSingleLinkHandoff(record)
                saved = record
                unsavedSingleLinkRecoveryID = nil
                publishWatchStandbyStatus()
            }

            if fence.recovery != handledSingleLinkRecoveryGeneration {
                handledSingleLinkRecoveryGeneration = fence.recovery
                // Recovery retires the saved single-link grant even after a replacement sensor scan.
                try Policy.recordRecovery(saved.grant, fenceRecovery: { unsavedSingleLinkRecoveryID = $0 }, saveGrant: persist)
            }

            guard !updatingWatchStandby, let id = Policy.pendingRevocationID(
                for: saved.grant, requiredID: removal?.id, recoveredID: unsavedSingleLinkRecoveryID
            ) else { return nil }
            let watchID = id.standby.binding.watchID
            let canExchange = canExchangeWatchStandby && selectedStandbyWatchID == watchID
            updatingWatchStandby = true
            defer { finishSingleLinkOperation() }

            func isCurrent(_ grant: Grant) -> Bool {
                guard saved.grant == grant, selectedStandbyWatchID == watchID,
                      (try? DirectWatchSettings.loadSingleLinkHandoff()) == saved else { return false }
                return isCurrentFence(fence)
            }

            func commit(requiresOwningWatch: Bool, save: () throws -> Void) throws {
                if requiresOwningWatch, selectedStandbyWatchID != watchID { throw Policy.HandoffError.unconfirmed }
                try watchSelectionLock.withLock {
                    guard singleLinkFence.recovery == fence.recovery,
                          !requiresOwningWatch || singleLinkFence.selection == fence.selection,
                          try DirectWatchSettings.loadSingleLinkHandoff() == saved else { throw Policy.HandoffError.unconfirmed }
                    try save()
                }
            }

            return try await Policy.retryRevocation(
                saved.grant, recoveredID: unsavedSingleLinkRecoveryID, canExchange: canExchange, isCurrent: isCurrent,
                readStandby: { try? DirectWatchSettings.loadWatchStandby() },
                saveStandby: { standby in
                    try commit(requiresOwningWatch: true) {
                        guard try DirectWatchSettings.loadWatchStandby()?.id == standby.id else {
                            throw Policy.HandoffError.unconfirmed
                        }
                        try DirectWatchSettings.saveWatchStandby(standby)
                    }
                },
                saveGrant: { grant in
                    // A retry can first need to persist the local fence, even without the owning Watch.
                    let confirmsRevocation = grant == .phone(id, .revoked)
                    try commit(requiresOwningWatch: confirmsRevocation) {
                        // A retry can finish an already saved tombstone. A read failure must leave the grant pending.
                        if confirmsRevocation, let standby = try DirectWatchSettings.loadWatchStandby(),
                           standby.id == id.standby, standby.state != .removed {
                            throw Policy.HandoffError.unconfirmed
                        }
                        try persist(grant)
                    }
                },
                exchange: { id in
                    let request = try DirectWatchMessages.GrantRequest(action: .revoke, id: id)
                    return try await self.exchangeSingleLinkGrant(request, fence: fence) {
                        isCurrent(.phone(id, .revoking))
                    }
                }
            )
        } catch {
            trace("Direct to Watch Libre 2 revocation remains unconfirmed", log: log, category: ConstantsLog.categoryWatchManager, type: .error)
            return nil
        }
    }

    // MARK: - Reading admission and status

    @MainActor func importableSingleLinkReadings(
        _ readings: [DirectWatchBgReading], activeSensorID: String, sensorStartDate: @autoclosure () -> Date
    ) -> DirectWatchImportBatch? {
        guard let record = try? DirectWatchSettings.loadSingleLinkHandoff(),
              let authority = DirectWatchSingleLinkPolicy.phoneImportAuthority(
                  for: record.grant, watchReleaseReceivedAt: record.watchReleaseReceivedAt
              ) else { return nil }
        let binding = authority.id.standby.binding
        guard binding.sensorSessionID == activeSensorID else { return nil }
        guard let peripheralID = DirectWatchLibre2Phone.savedPeripheralID(for: record.source.peripheralID, coreDataManager: coreDataManager) else { return nil }
        let admittedReadings = readings.filter { reading in
            if reading.collectionSessionId != authority.id.generation {
                // Earlier grants for the same verified sensor can still have buffered readings.
                return reading.watchAdjustment == nil || (reading.collectionSessionId != nil && reading.watchAdjustment?.isValid == true)
            }
            guard let watchAdjustment = reading.watchAdjustment else {
                return record.watchCollectionAdjustment?.adjustments.isEmpty != false
            }
            return watchAdjustment == record.watchCollectionAdjustment?.result(for: reading)
        }
        return provider(for: peripheralID).importableReadings(
            admittedReadings, source: record.source, binding: binding, sensorStartDate: sensorStartDate,
            watchReleaseReceivedAt: authority.watchReleaseReceivedAt, coreDataManager: coreDataManager,
            readSelection: { readStandbySelection(for: $0).source }
        )
    }

    @MainActor func verifiedCollectingSingleLinkGrant(
        for peripheralID: NSManagedObjectID? = nil
    ) -> CollectingGrant? {
        guard let saved = try? readSavedConnection() else { return nil }
        return verifiedCollectingGrant(for: peripheralID, saved: saved)
    }

    @MainActor private func verifiedCollectingGrant(for peripheralID: NSManagedObjectID?, saved: SavedConnection) -> CollectingGrant? {
        let recovery = watchSelectionLock.withLock { singleLinkFence.recovery }
        guard recovery == handledSingleLinkRecoveryGeneration, unsavedSingleLinkRecoveryID == nil,
              let record = saved.handoff,
              let id = DirectWatchSingleLinkPolicy.watchCollectionGrantID(for: record.grant),
              peripheralID == nil || record.source.peripheralID == peripheralID?.uriRepresentation(),
              DirectWatchSingleLinkPolicy.hasReadyStandby(saved.standby, for: id),
              let savedID = DirectWatchLibre2Phone.savedPeripheralID(for: record.source.peripheralID, coreDataManager: coreDataManager),
              let physicalSensorSessionID = provider(for: savedID).verifiedSessionID(
                  record.source, for: id.standby.binding, coreDataManager: coreDataManager,
                  readSelection: { readStandbySelection(for: $0).source }
              ),
              watchSelectionLock.withLock({ singleLinkFence.recovery == recovery }) else { return nil }
        return (id, physicalSensorSessionID)
    }

    @MainActor func confirmedReturnedGrant() -> (id: DirectWatchPolicyControls.Grant.ID, fence: SingleLinkFence)? {
        let fence = handoffFenceSnapshot()
        guard fence.recovery == handledSingleLinkRecoveryGeneration, unsavedSingleLinkRecoveryID == nil,
              let saved = try? readSavedConnection(),
              case .phone(let id, .returned(confirmed: true))? = saved.handoff?.grant,
              id.standby.binding.watchID == selectedStandbyWatchID,
              DirectWatchSingleLinkPolicy.hasReadyStandby(saved.standby, for: id),
              isCurrentFence(fence) else { return nil }
        return (id, fence)
    }

    @MainActor func singleLinkReadingStatus(for peripheralID: NSManagedObjectID? = nil, at date: Date = .now) -> DirectWatchReadingStatus {
        guard let saved = try? readSavedConnection() else { return .off }
        guard let grant = verifiedCollectingGrant(for: peripheralID, saved: saved) else {
            guard let standby = confirmedStandby(activeSensorID: sensorsAccessor.fetchActiveSensor()?.id, saved: saved) else {
                return .off
            }
            if let peripheralID {
                guard readStandbySelection(for: peripheralID).source?.binding == standby.id.binding else { return .off }
            }

            if case .phone(let id, let phase)? = saved.handoff?.grant, id.standby == standby.id {
                switch phase {
                case .collectingOnWatch: return .suspended
                case .releasingPhone, .offeringGrant, .releasingWatch, .adoptingOnPhone: return .connecting
                case .revoking, .revoked: return .off
                case .returned, .cancelled: break
                }
            }
            return .phoneCollecting
        }
        let latest = latestSingleLinkAcknowledgement.flatMap { $0.grant == grant.id ? $0.measuredAt : nil }
        let fence = handoffFenceSnapshot()
        let connection = latestConnectionReport.flatMap {
            $0.selection == fence.selection && $0.report.id == grant.id ? $0.report.connection : nil
        }
        return DirectWatchReadingStatus(singleLinkConnection: connection, latestReadingAt: latest, now: date)
    }

    @MainActor func recordConnectionReport(_ report: DirectWatchMessages.SingleLinkStatus, fence: SingleLinkFence) {
        guard isCurrentFence(fence), verifiedCollectingSingleLinkGrant()?.id == report.id else { return }
        if let latest = latestConnectionReport?.report, latest.id == report.id, latest.reportedAt >= report.reportedAt { return }
        guard isCurrentFence(fence) else { return }
        latestConnectionReport = (report, fence.selection)
        publishWatchStandbyStatus()
    }

    @MainActor func singleLinkConnectionReport(for peripheralID: NSManagedObjectID) -> DirectWatchMessages.SingleLinkStatus? {
        let fence = handoffFenceSnapshot()
        guard let latest = latestConnectionReport, latest.selection == fence.selection,
              verifiedCollectingSingleLinkGrant(for: peripheralID)?.id == latest.report.id, isCurrentFence(fence) else { return nil }
        return latest.report
    }

    @MainActor func singleLinkSyncOverride(for peripheralID: NSManagedObjectID) -> Bool? {
        verifiedCollectingSingleLinkGrant(for: peripheralID).map { $0.id == singleLinkSyncBlockedGrant }
    }

    @MainActor func setSingleLinkSyncBlocked(_ blocked: Bool, for peripheralID: NSManagedObjectID) {
        guard let grant = verifiedCollectingSingleLinkGrant(for: peripheralID),
              blocked != (singleLinkSyncBlockedGrant == grant.id) else { return }
        singleLinkSyncBlockedGrant = blocked ? grant.id : nil
        requestConfigurationRefresh?()
        publishWatchStandbyStatus()
    }

    @MainActor func recordAcknowledgedReadings(_ readings: [DirectWatchBgReading], for grant: CollectingGrant?) {
        if let grant, let latest = readings.lazy.filter({
            $0.belongsToSingleLinkCollection(grant.id.generation, physicalSensorSessionID: grant.physicalSensorSessionID)
        })
            .map(\.timeStamp).max() {
            let previous = latestSingleLinkAcknowledgement.flatMap { $0.grant == grant.id ? $0.measuredAt : nil }
            guard previous.map({ latest > $0 }) ?? true else { return }
            latestSingleLinkAcknowledgement = (grant.id, latest)
            publishWatchStandbyStatus()
        }
    }

    // MARK: - Peripheral and Watch identity

    @MainActor private func readStandbySelection(
        for peripheralID: NSManagedObjectID
    ) -> (source: DirectWatchSingleLinkSelection?, generation: UUID, sensorStartDate: Date?) {
        let generation = watchSelectionLock.withLock { singleLinkFence.selection }
        guard let watchID = selectedStandbyWatchID, !peripheralID.isTemporaryID else { return (nil, generation, nil) }
        let (source, sensor) = provider(for: peripheralID).readSelection(for: peripheralID, in: coreDataManager.mainManagedObjectContext,
                                                             watchID: watchID, readActiveSensor: { sensorsAccessor.fetchActiveSensor() })
        guard watchSelectionLock.withLock({ singleLinkFence.selection == generation }) else { return (nil, generation, nil) }
        return (source, generation, source.binding.flatMap { _ in sensor?.startDate })
    }

    private func provider(for peripheralID: NSManagedObjectID) -> any DirectWatchSingleLinkPhone.Type {
        if peripheralID.entity.name == "Libre3" { return DirectWatchLibre3Phone.self }
        return DirectWatchLibre2Phone.self
    }

    private var selectedStandbyWatchID: String? {
        Self.selectedWatchID(for: session)
    }

    static func selectedWatchID(for session: WCSession) -> String? {
        guard WCSession.isSupported(), session.activationState == .activated, session.isPaired, session.isWatchAppInstalled,
              let directory = session.watchDirectoryURL, directory.isFileURL else { return nil }
        let home = URL(fileURLWithPath: NSHomeDirectory(), isDirectory: true).resolvingSymlinksInPath().path
        let path = directory.resolvingSymlinksInPath().path
        // Use a container-relative path when available so a container move preserves the identifier.
        let identifierPath = path.hasPrefix(home + "/") ? String(path.dropFirst(home.count + 1)) : path
        return identifierPath.sha256()
    }

    func publishWatchStandbyStatus() {
        DispatchQueue.main.async {
            NotificationCenter.default.post(name: DirectWatchSettings.statusChanged, object: nil)
        }
    }

    // MARK: - Collection settings

    @MainActor func publishSingleLinkSettings() {
        let fence = watchSelectionLock.withLock { singleLinkFence }
        guard canExchangeWatchStandby, let grant = verifiedCollectingSingleLinkGrant(),
              let request = try? DirectWatchMessages.GrantRequest(action: .settings, id: grant.id,
                                                                  settings: makeSingleLinkGrantSettings(for: grant.id)) else { return }
        watchSelectionLock.withLock {
            guard singleLinkFence == fence else { return }
            session.sendMessage(request.payload, replyHandler: { _ in }, errorHandler: nil)
        }
    }

    @MainActor private func makeSingleLinkGrantSettings(for id: DirectWatchPolicyControls.Grant.ID,
                                                        watchCollectionAdjustment: WatchCollectionAdjustment? = nil) -> DirectWatchMessages.GrantRequest.Settings {
        DirectWatchSettings.advanceRevision()
        return Self.makeSettings(alerts: DirectWatchPhoneSettings.directWatchAlertSettings(coreDataManager: coreDataManager),
                                 phoneSyncDisabled: singleLinkSyncBlockedGrant == id, watchCollectionAdjustment: watchCollectionAdjustment)
    }

    /// The same settings for the automatic handoff. The revision stays, so equal data means that nothing changed.
    @MainActor func automaticHandoffSettings(for binding: DirectWatchPolicyControls.Binding) -> Data? {
        if UserDefaults.standard.double(forKey: DirectWatchSettings.revisionKey) <= 0 { DirectWatchSettings.advanceRevision() }
        let settings = Self.makeAutomaticSettings(alerts: DirectWatchPhoneSettings.directWatchAlertSettings(coreDataManager: coreDataManager),
                                                  watchCollectionAdjustment: readWatchCollectionAdjustment?(binding))
        guard settings.isValid else { return nil }
        return try? DirectWatchConfigurationSender.encoder().encode(settings)
    }

    @MainActor func automaticHandoffEssentials(for binding: DirectWatchPolicyControls.Binding) -> DirectWatchAutoHandoff.EssentialSettings {
        .init(alerts: DirectWatchPhoneSettings.directWatchAlertSettings(coreDataManager: coreDataManager),
              adjustment: readWatchCollectionAdjustment?(binding))
    }

    @MainActor static func makeAutomaticSettings(alerts: DirectWatchMessages.GrantRequest.Settings.Alerts,
                                                 watchCollectionAdjustment: WatchCollectionAdjustment?) -> DirectWatchMessages.GrantRequest.Settings {
        var settings = makeSettings(alerts: alerts, phoneSyncDisabled: false, watchCollectionAdjustment: watchCollectionAdjustment)
        settings.uploadSpacing = uploadSpacing()
        // Also while Dexcom Share is off, because what the Watch sent to one region is missing in the other one.
        settings.dexcomShare?.baseURL = DirectWatchPhoneSettings.dexcomShareUploadSettings(.standard).baseURL
        return settings
    }

    static func uploadSpacing(_ defaults: UserDefaults = .standard) -> DirectWatchUploadSpacing {
        .init(nightscoutMinutes: defaults.storeFrequentReadingsInNightscout && !defaults.useFiveMinuteReadings
                ? ConstantsNightscout.minimiumTimeBetweenTwoReadingsInMinutesFrequentUploads : ConstantsNightscout.minimiumTimeBetweenTwoReadingsInMinutes,
              dexcomShareMinutes: ConstantsDexcomShare.minimiumTimeBetweenTwoReadingsInMinutes)
    }

    /// One place for manual and automatic handoffs, so that both upload to the same services.
    @MainActor static func makeSettings(alerts: DirectWatchMessages.GrantRequest.Settings.Alerts, defaults: UserDefaults = .standard,
                                        phoneSyncDisabled: Bool,
                                        watchCollectionAdjustment: WatchCollectionAdjustment?) -> DirectWatchMessages.GrantRequest.Settings {
        let cloudUploadEnabled = defaults.bool(forKey: DirectWatchUploadSettings.enabledKey)
        let (nightscout, credentials) = DirectWatchPhoneSettings.nightscoutConfiguration(defaults, cloudUploadEnabled: cloudUploadEnabled)
        let (share, shareCredentials) = DirectWatchPhoneSettings.dexcomShareConfiguration(defaults, cloudUploadEnabled: cloudUploadEnabled)
        return .init(
            alerts: alerts,
            nightscout: nightscout, credentials: nightscout.enabled ? credentials : nil,
            phoneSyncDisabled: phoneSyncDisabled,
            dexcomShare: share, dexcomShareCredentials: shareCredentials,
            watchCollectionAdjustment: watchCollectionAdjustment
        )
    }
}

extension DirectWatchSettings {
    /// Report a Libre binding and phase without including its saved source or pairing data.
    @MainActor static func libreDiagnosticLines(
        serialNumber: String?, peripheralID: URL, selectedWatchID: String?, reachable: Bool
    ) -> [String] {
        let record = try? loadSingleLinkHandoff()
        let standby = try? loadWatchStandby()
        let matchingGrant = record?.source.peripheralID == peripheralID ? record?.grant : nil
        guard let standby, standby.state != .removed,
              standby.id.binding.deviceID == serialNumber else {
            return ["Direct to Watch: not configured for this peripheral"]
        }
        let status = DirectWatchSingleLinkPolicy.phoneStatus(
            selectedBinding: standby.id.binding, standby: standby, phoneGrant: matchingGrant,
            canPrepareBinding: false, isBusy: false
        )
        let defaults = UserDefaults.standard
        func date(_ key: String) -> String {
            (defaults.object(forKey: key) as? Date)?.ISO8601Format() ?? "nil"
        }
        return [
            "Direct to Watch: Libre single-link",
            "Watch setup: \(standby.state.rawValue)",
            "Watch setup matches selected Watch: \(standby.id.binding.watchID == selectedWatchID)",
            "Collection phase: \(status.phase.rawValue)",
            "Watch reachable now: \(reachable)",
            "Watch last contact: \(date(lastContactDateKey))",
            "Watch logs requested: \(date(logsRequestedDateKey))",
            "Watch logs received: \(date(logsReceivedDateKey))",
            "Watch log request failed: \(defaults.bool(forKey: logsFailedKey))"
        ]
    }
}
