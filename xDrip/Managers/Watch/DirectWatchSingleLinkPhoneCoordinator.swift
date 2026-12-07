import CoreData
import Foundation
import OSLog
import WatchConnectivity

/// Coordinates the phone side of single-link collection with the policy and the selected sensor provider.
final class DirectWatchSingleLinkPhoneCoordinator: @unchecked Sendable {
    typealias SingleLinkFence = (selection: UUID, recovery: UUID?)
    typealias CollectingGrant = (id: DirectWatchPolicyControls.Grant.ID, physicalSensorSessionID: String)

    private let session: WCSession
    private let coreDataManager: CoreDataManager
    private let sensorsAccessor: SensorsAccessor
    private let singleLinkPhone: any DirectWatchSingleLinkPhone.Type
    private let log = OSLog(subsystem: ConstantsLog.subSystem, category: ConstantsLog.categoryWatchManager)

    /// Installed during WatchManager initialization, before WatchConnectivity activation.
    var requestConfigurationRefresh: (@MainActor () -> Void)?
    /// Enqueues the retry on the main actor while retaining the session delegate through completion.
    var scheduleDeferredRevocationRetry: (@MainActor () -> Void)?

    private let watchSelectionLock = NSLock()
    // The recovery event fences an in-flight handoff before the main actor can record recovery.
    private var singleLinkFence: SingleLinkFence = (UUID(), nil)
    @MainActor private var handledSingleLinkRecoveryGeneration: UUID?
    @MainActor private var unsavedSingleLinkRecoveryID: DirectWatchPolicyControls.Grant.ID?
    @MainActor private var singleLinkRevocationDeferred = false
    @MainActor private var updatingWatchStandby = false
    @MainActor private(set) var singleLinkSyncBlockedGrant: DirectWatchPolicyControls.Grant.ID?
    @MainActor private var latestSingleLinkAcknowledgement: (grant: DirectWatchPolicyControls.Grant.ID, measuredAt: Date)?
    @MainActor private var latestConnectionReport: (report: DirectWatchMessages.SingleLinkStatus, selection: UUID)?

    init(
        session: WCSession, coreDataManager: CoreDataManager, sensorsAccessor: SensorsAccessor,
        singleLinkPhone: any DirectWatchSingleLinkPhone.Type
    ) {
        self.session = session
        self.coreDataManager = coreDataManager
        self.sensorsAccessor = sensorsAccessor
        self.singleLinkPhone = singleLinkPhone
    }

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

    @MainActor func watchStandbyStatus(
        for peripheralID: NSManagedObjectID, canPrepare: Bool
    ) -> (policy: DirectWatchSingleLinkPolicy.PhoneStatus, canExchange: Bool,
          handoffDirection: DirectWatchPolicyControls.Direction, canHandoff: Bool) {
        let canExchange = canExchangeWatchStandby
        let saved = try? (standby: DirectWatchSettings.loadWatchStandby(), handoff: DirectWatchSettings.loadSingleLinkHandoff())
        let selectedBinding = saved == nil ? nil : readStandbySelection(for: peripheralID).source?.binding
        let status = DirectWatchSingleLinkPolicy.phoneStatus(
            selectedBinding: selectedBinding, standby: saved?.standby, phoneGrant: saved?.handoff?.grant,
            canPrepareBinding: canExchange && canPrepare,
            canRevokeGrant: saved?.handoff?.source.peripheralID == peripheralID.uriRepresentation(), isBusy: updatingWatchStandby
        )
        if status.isPrepared, saved?.handoff?.source.peripheralID == peripheralID.uriRepresentation(),
           DirectWatchSingleLinkPolicy.phoneReturnRequest(for: saved?.standby, current: saved?.handoff?.grant) != nil {
            return (status, canExchange, .toPhone, canExchange && !updatingWatchStandby)
        }
        let canHandoffToWatch = canExchange && status.handoff.enabled
            && DirectWatchSingleLinkPolicy.phoneOutboundRequest(for: saved?.standby, current: saved?.handoff?.grant) != nil
        return (status, canExchange, .toWatch, canHandoffToWatch)
    }

    @MainActor func updateWatchStandby(
        _ action: DirectWatchSingleLinkPolicy.StandbyAction, for peripheralID: NSManagedObjectID,
        canPrepare: @MainActor () -> Bool
    ) async throws -> Bool {
        typealias Policy = DirectWatchSingleLinkPolicy

        func readSelection() -> (binding: DirectWatchPolicyControls.Binding?, generation: UUID) {
            let current = readStandbySelection(for: peripheralID)
            return (action == .prepare && !canPrepare() ? nil : current.source?.binding, current.generation)
        }

        let selection = readSelection()
        guard !updatingWatchStandby, canExchangeWatchStandby,
              let binding = selection.binding else { throw Policy.StandbyError.unavailable }
        let current = try DirectWatchSettings.loadWatchStandby()
        let handoff = try DirectWatchSettings.loadSingleLinkHandoff()
        if action == .remove, let handoff, let pending = Policy.revocationForStandbyRemoval(
            current, selectedBinding: binding, phoneGrant: handoff.grant
        ), case .phone(let id, _) = pending {
            guard handoff.source.peripheralID == peripheralID.uriRepresentation(), selectedStandbyWatchID == binding.watchID else {
                throw Policy.StandbyError.unavailable
            }
            let fence = try watchSelectionLock.withLock {
                let fence = singleLinkFence
                guard fence.selection == selection.generation, fence.recovery == handledSingleLinkRecoveryGeneration,
                      unsavedSingleLinkRecoveryID == nil, try DirectWatchSettings.loadSingleLinkHandoff() == handoff,
                      try Policy.hasReadyStandby(DirectWatchSettings.loadWatchStandby(), for: id) else {
                    throw Policy.StandbyError.unavailable
                }
                if handoff.grant != pending {
                    try DirectWatchSettings.saveSingleLinkHandoff(.init(grant: pending, source: handoff.source))
                }
                return fence
            }
            if handoff.grant != pending { publishWatchStandbyStatus() }
            guard await retrySingleLinkRevocation(for: (id, fence)) == id else {
                throw Policy.StandbyError.unconfirmed
            }
            return true
        }
        let phoneGrant = handoff?.grant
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
            action, candidate: candidate, current: current, phoneGrant: phoneGrant, canExchange: canExchangeWatchStandby,
            readSelection: readSelection,
            save: { standby in
                try self.watchSelectionLock.withLock {
                    guard self.singleLinkFence.selection == selection.generation else {
                        throw DirectWatchSingleLinkPolicy.StandbyError.unconfirmed
                    }
                    try DirectWatchSettings.saveWatchStandby(standby)
                }
                self.publishWatchStandbyStatus()
            },
            exchange: { action, id in
                let request = try DirectWatchMessages.StandbyRequest(action: action, id: id)
                guard self.canExchangeWatchStandby,
                      self.watchSelectionLock.withLock({ self.singleLinkFence.selection == selection.generation }) else {
                    throw DirectWatchSingleLinkPolicy.StandbyError.unavailable
                }
                return try await withCheckedThrowingContinuation { continuation in
                    self.session.sendMessage(request.payload, replyHandler: { reply in
                        continuation.resume(returning: request.receipt(in: reply))
                    }, errorHandler: { continuation.resume(throwing: $0) })
                }
            }
        )
    }

    /// Performs the handoff for the selected saved peripheral.
    @MainActor func handoffSingleLink(
        _ direction: DirectWatchPolicyControls.Direction, for peripheralID: NSManagedObjectID, manager: BluetoothPeripheralManaging
    ) async throws {
        _ = try await performSingleLinkHandoff(direction, for: peripheralID, manager: manager, watchRequest: nil, watchFence: nil)
    }

    @MainActor func performSingleLinkHandoff(
        _ direction: DirectWatchPolicyControls.Direction, for requestedPeripheralID: NSManagedObjectID?,
        manager: BluetoothPeripheralManaging, watchRequest: DirectWatchPolicyControls.HandoffRequest?,
        watchFence: SingleLinkFence?
    ) async throws -> DirectWatchSingleLinkPolicy.HandoffResult {
        typealias Policy = DirectWatchSingleLinkPolicy
        typealias Purple = DirectWatchPolicyControls
        typealias Grant = Purple.Grant
        typealias Request = DirectWatchMessages.GrantRequest
        let recovery = watchSelectionLock.withLock { singleLinkFence.recovery }
        guard !updatingWatchStandby, recovery == handledSingleLinkRecoveryGeneration, unsavedSingleLinkRecoveryID == nil,
              watchFence == nil || watchFence?.recovery == recovery,
              canExchangeWatchStandby, let standby = try DirectWatchSettings.loadWatchStandby() else {
            throw Policy.HandoffError.unavailable
        }
        var saved = try DirectWatchSettings.loadSingleLinkHandoff()
        let phoneRequest: Purple.HandoffRequest?
        if watchRequest != nil {
            phoneRequest = nil
        } else {
            switch direction {
            case .toWatch:
                phoneRequest = Policy.phoneOutboundRequest(for: standby, current: saved?.grant)
            case .toPhone:
                guard saved?.source.peripheralID == requestedPeripheralID?.uriRepresentation() else {
                    throw Policy.HandoffError.unavailable
                }
                phoneRequest = Policy.phoneReturnRequest(for: standby, current: saved?.grant)
            }
        }
        guard let request = watchRequest ?? phoneRequest,
              let admission = Policy.admitPhoneHandoff(
                  request, direction: direction, fromWatch: watchRequest != nil, preparation: standby, current: saved?.grant
              ) else { throw Policy.HandoffError.unavailable }

        guard let peripheralID = requestedPeripheralID ?? (admission == .newGrant
            ? singleLinkPhone.activePeripheralID(manager: manager)
            : singleLinkPhone.savedPeripheralID(for: saved?.source.peripheralID, coreDataManager: coreDataManager)
        ) else {
            throw Policy.HandoffError.unavailable
        }
        let selection = readStandbySelection(for: peripheralID)
        guard watchFence == nil || watchFence?.selection == selection.generation,
              let peripheral = selection.source?.peripheral, let binding = selection.source?.binding, standby.id.binding == binding,
              let sensorStartDate = selection.sensorStartDate else { throw Policy.HandoffError.unavailable }
        let fence: SingleLinkFence = (selection.generation, recovery)
        let savedSource = admission == .newGrant ? nil : saved?.source
        let phone = try singleLinkPhone.init(for: peripheral, manager: manager, binding: binding,
                                             sensorStartDate: sensorStartDate, savedSource: savedSource, direction: direction)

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

        func save(_ grant: Grant, source: DirectWatchSingleLinkSource) throws {
            guard isCurrent(saved?.grant) else { throw Policy.HandoffError.unconfirmed }
            let watchReleaseReceivedAt = try Policy.watchReleaseTimeForSave(
                grant, previous: saved?.grant, savedReleaseTime: saved?.watchReleaseReceivedAt,
                receivedReleaseTime: receivedWatchReleaseAt
            )
            let record = DirectWatchSettings.SingleLinkHandoff(grant: grant, source: source,
                                                          watchReleaseReceivedAt: watchReleaseReceivedAt)
            try watchSelectionLock.withLock {
                guard singleLinkFence == fence else {
                    throw Policy.HandoffError.unconfirmed
                }
                try DirectWatchSettings.saveSingleLinkHandoff(record)
            }
            saved = record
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
            let settings = action == .start ? makeSingleLinkGrantSettings(for: id) : nil
            let request = try Request(action: action, id: id, profile: profile, settings: settings)
            return try await exchangeSingleLinkGrant(request, fence: fence) {
                isCurrent(saved?.grant)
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
                requestReady: { try await exchange(action: .ready, id: $0, profile: phone.source.profileData) },
                releasePhone: { _, isCurrent in try await phone.release(isCurrent: isCurrent, saveDisabledChoice: savePhoneChoice) },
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
        _ request: DirectWatchMessages.GrantRequest, fence: SingleLinkFence, isCurrent: () -> Bool
    ) async throws -> DirectWatchPolicyControls.Receipt? {
        let payload = request.payload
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
                session.sendMessage(payload, replyHandler: { continuation.resume(returning: request.receipt(in: $0)) },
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
                let record = DirectWatchSettings.SingleLinkHandoff(grant: grant, source: saved.source)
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

    @MainActor func importableSingleLinkReadings(
        _ readings: [DirectWatchBgReading], activeSensorID: String, sensorStartDate: @autoclosure () -> Date
    ) -> DirectWatchImportBatch? {
        guard let record = try? DirectWatchSettings.loadSingleLinkHandoff(),
              let authority = DirectWatchSingleLinkPolicy.phoneImportAuthority(
                  for: record.grant, watchReleaseReceivedAt: record.watchReleaseReceivedAt
              ) else { return nil }
        let binding = authority.id.standby.binding
        guard binding.sensorSessionID == activeSensorID else { return nil }
        return singleLinkPhone.importableReadings(
            readings, source: record.source, binding: binding, sensorStartDate: sensorStartDate,
            watchReleaseReceivedAt: authority.watchReleaseReceivedAt, coreDataManager: coreDataManager,
            readSelection: { readStandbySelection(for: $0).source }
        )
    }

    @MainActor func verifiedCollectingSingleLinkGrant(
        for peripheralID: NSManagedObjectID? = nil
    ) -> CollectingGrant? {
        let recovery = watchSelectionLock.withLock { singleLinkFence.recovery }
        guard recovery == handledSingleLinkRecoveryGeneration, unsavedSingleLinkRecoveryID == nil,
              let record = try? DirectWatchSettings.loadSingleLinkHandoff(),
              let id = DirectWatchSingleLinkPolicy.watchCollectionGrantID(for: record.grant),
              peripheralID == nil || record.source.peripheralID == peripheralID?.uriRepresentation(),
              DirectWatchSingleLinkPolicy.hasReadyStandby(try? DirectWatchSettings.loadWatchStandby(), for: id),
              let physicalSensorSessionID = singleLinkPhone.verifiedSessionID(
                  record.source, for: id.standby.binding, coreDataManager: coreDataManager,
                  readSelection: { readStandbySelection(for: $0).source }
              ),
              watchSelectionLock.withLock({ singleLinkFence.recovery == recovery }) else { return nil }
        return (id, physicalSensorSessionID)
    }

    @MainActor func confirmedReturnedGrant() -> (id: DirectWatchPolicyControls.Grant.ID, fence: SingleLinkFence)? {
        let fence = handoffFenceSnapshot()
        guard fence.recovery == handledSingleLinkRecoveryGeneration, unsavedSingleLinkRecoveryID == nil,
              let record = try? DirectWatchSettings.loadSingleLinkHandoff(),
              case .phone(let id, .returned(confirmed: true)) = record.grant,
              id.standby.binding.watchID == selectedStandbyWatchID,
              DirectWatchSingleLinkPolicy.hasReadyStandby(try? DirectWatchSettings.loadWatchStandby(), for: id),
              isCurrentFence(fence) else { return nil }
        return (id, fence)
    }

    @MainActor func singleLinkReadingStatus(for peripheralID: NSManagedObjectID, at date: Date) -> DirectWatchReadingStatus {
        guard let grant = verifiedCollectingSingleLinkGrant(for: peripheralID) else { return .off }
        let latest = latestSingleLinkAcknowledgement.flatMap { $0.grant == grant.id ? $0.measuredAt : nil }
        return DirectWatchReadingStatus(isConfigured: true, isSuspended: false, latestReadingAt: latest, now: date)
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
        if let grant, let latest = readings.filter({ $0.physicalSensorSessionId == grant.physicalSensorSessionID })
            .map(\.timeStamp).max() {
            let previous = latestSingleLinkAcknowledgement.flatMap { $0.grant == grant.id ? $0.measuredAt : nil }
            latestSingleLinkAcknowledgement = (grant.id, max(previous ?? latest, latest))
        }
    }

    @MainActor private func readStandbySelection(
        for peripheralID: NSManagedObjectID
    ) -> (source: DirectWatchSingleLinkSelection?, generation: UUID, sensorStartDate: Date?) {
        let generation = watchSelectionLock.withLock { singleLinkFence.selection }
        guard let watchID = selectedStandbyWatchID, !peripheralID.isTemporaryID else { return (nil, generation, nil) }
        let (source, sensor) = singleLinkPhone.readSelection(for: peripheralID, in: coreDataManager.mainManagedObjectContext,
                                                             watchID: watchID, readActiveSensor: { sensorsAccessor.fetchActiveSensor() })
        guard watchSelectionLock.withLock({ singleLinkFence.selection == generation }) else { return (nil, generation, nil) }
        return (source, generation, source.binding.flatMap { _ in sensor?.startDate })
    }

    private var selectedStandbyWatchID: String? {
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

    @MainActor private func makeSingleLinkGrantSettings(for id: DirectWatchPolicyControls.Grant.ID) -> DirectWatchMessages.GrantRequest.Settings {
        let defaults = UserDefaults.standard
        DirectWatchSettings.advanceRevision(in: defaults)
        let (nightscout, credentials) = DirectWatchPhoneSettings.nightscoutConfiguration(
            defaults, cloudUploadEnabled: defaults.bool(forKey: DirectWatchUploadSettings.enabledKey))
        return .init(
            alerts: DirectWatchPhoneSettings.directWatchAlertSettings(coreDataManager: coreDataManager),
            nightscout: nightscout, credentials: nightscout.enabled ? credentials : nil,
            phoneSyncDisabled: singleLinkSyncBlockedGrant == id
        )
    }
}
