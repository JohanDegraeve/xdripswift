//
//  DirectWatchPolicyControls.swift
//  xdripswift
//
//  Created by Reinier Nederstigt on 5/12/26.
//  Copyright © 2026 Johan Degraeve. All rights reserved.
//

// Defines the binding and receipt rules for both Direct to Watch collection modes.

import Foundation

/// The shared facts needed to compare and apply a setup.
protocol DirectWatchSetup: Equatable {
    var connectionIdentity: DirectWatchConnectionIdentity { get }
    var sensorStartDate: Date { get }
}

/// Staged Direct to Watch link policy actions.
enum DirectWatchPolicyControls {
    // MARK: - Binding and setup

    typealias SetupChange<Setup> = (
        configuration: Setup?, clearTelemetry: Bool,
        clearTestingOverrides: Bool, initializeResumed: Bool
    )

    static func bind<Setup: DirectWatchSetup>(
        to configuration: Setup, replacing previous: Setup?,
        allowedBy canBind: (Setup) -> Bool
    ) -> SetupChange<Setup>? {
        guard canBind(configuration) else { return nil }
        return phoneSetupChange(from: previous, to: configuration)
    }

    static func update<Setup: DirectWatchSetup>(from previous: Setup, to configuration: Setup) -> SetupChange<Setup> {
        phoneSetupChange(from: previous, to: configuration)
    }

    static func unbind<Setup: DirectWatchSetup>(from previous: Setup?) -> SetupChange<Setup> {
        phoneSetupChange(from: previous, to: nil)
    }

    // MARK: - Standby

    struct Binding: Codable, Equatable {
        let watchID: String
        let deviceID: String
        let sensorSessionID: String
    }

    struct Standby: Codable {
        struct ID: Codable, Equatable {
            let binding: Binding
            let generation: UUID
            let revision: Double
        }

        enum State: String, Codable { case pending, ready, removed }

        let id: ID
        let state: State
    }

    static func prepareStandby(
        _ candidate: Standby.ID, reusing current: Standby?, currentGrant: Grant?, allowedBy canBind: (Binding) -> Bool
    ) -> Standby? {
        let grantStandby: Standby.ID?
        let revoked: Bool
        switch currentGrant {
        case nil:
            grantStandby = nil
            revoked = false
        case .phone(let id, let phase)?:
            guard phase.isRetired else { return nil }
            grantStandby = id.standby
            revoked = phase == .revoked
        case .watch?: return nil
        }
        guard canBind(candidate.binding) else { return nil }
        if let current, current.state != .removed, current.id.binding == candidate.binding,
           !revoked || grantStandby != current.id {
            return current
        }
        guard canReplaceStandby(with: candidate, previous: current?.id ?? grantStandby) else { return nil }
        return Standby(id: candidate, state: .pending)
    }

    /// Save the accepted Standby before acknowledging it. The Watch owner supplies setup and storage facts.
    /// `current` is the Watch's persisted live or removed Standby.
    static func acceptStandby(
        _ id: Standby.ID, current: Standby?, watchGrant: Grant?, hasCompetingSetup: Bool, storageFailed: Bool
    ) -> Standby? {
        guard !hasCompetingSetup, !storageFailed, canChangeStandby(grant: watchGrant, on: .watch) else { return nil }
        if let current, current.id == id { return current.state == .ready ? current : nil }
        guard canReplaceStandby(with: id, previous: current?.id) else { return nil }
        return Standby(id: id, state: .ready)
    }

    /// The phone keeps its saved preparation until the matching removal reply can be saved.
    static func standbyToRemove(_ current: Standby?, selectedBinding: Binding?, phoneGrant: Grant?) -> Standby.ID? {
        guard let current, current.state == .ready, current.id.binding == selectedBinding,
              canChangeStandby(grant: phoneGrant, on: .phone) else { return nil }
        return current.id
    }

    /// Save the tombstone before replying. An exact retry can acknowledge the same saved removal.
    /// `current` is the Watch's persisted live or removed Standby.
    static func removeStandby(_ id: Standby.ID, current: Standby?, watchGrant: Grant?, storageFailed: Bool) -> Standby? {
        guard !storageFailed, canChangeStandby(grant: watchGrant, on: .watch),
              isValidStandbyRevision(id.revision), current == nil || current?.id == id else { return nil }
        if let current, current.state == .removed { return current }
        return Standby(id: id, state: .removed)
    }

    /// The saved Standby acknowledgement prepares the binding. Each grant needs its own Ready receipt.
    static func recordReadiness(_ receipt: Receipt, for current: Standby, selectedBinding: Binding?) -> Standby? {
        guard current.state != .removed, receipt == .standbySaved(current.id),
              current.id.binding == selectedBinding else { return nil }
        return Standby(id: current.id, state: .ready)
    }

    // MARK: - Collection permission

    static func canCollect(configured: Bool, available: Bool, paused: Bool) -> Bool {
        configured && available && !paused
    }

    /// The caller supplies the device ID of the single-link connection resolved by the adapter.
    static func canCollect(grant: Grant?, forDeviceID deviceID: String?) -> Bool {
        guard case .watch(let id, .collecting)? = grant else { return false }
        return id.standby.binding.deviceID == deviceID
    }

    static func canReset(collectionAllowed: Bool, storageFailed: Bool) -> Bool {
        collectionAllowed && !storageFailed
    }

    // MARK: - Collection control

    /// The Watch supplies its current pause state and guards configuration and storage at the call site.
    /// The phone supplies nil for currentlyPaused so repeated requests still create a fresh control.
    static func pause(
        binding: DirectWatchConnectionIdentity?, currentlyPaused: Bool?, previousRevision: Double
    ) -> DirectWatchCollectionControl? {
        makeControl(paused: true, currentlyPaused: currentlyPaused, binding: binding, previousRevision: previousRevision)
    }

    static func resume(
        binding: DirectWatchConnectionIdentity?, currentlyPaused: Bool?, previousRevision: Double
    ) -> DirectWatchCollectionControl? {
        makeControl(paused: false, currentlyPaused: currentlyPaused, binding: binding, previousRevision: previousRevision)
    }

    /// Standalone Watch control callers check that the Watch is configured before accepting a control.
    static func acceptControl(
        _ candidate: DirectWatchCollectionControl?, previous: DirectWatchCollectionControl?,
        binding: DirectWatchConnectionIdentity?
    ) -> DirectWatchCollectionControl? {
        guard let candidate, candidate.supersedes(previous, for: binding) else { return nil }
        return candidate
    }

    // MARK: - Handoff and return

    enum Direction: String, Codable { case toWatch, toPhone }
    enum Device: Equatable { case phone, watch }

    struct HandoffRequest: Codable, Equatable {
        let standby: Standby.ID
        let direction: Direction
        let sequence: UInt64
        let grantGeneration: UUID?
    }

    enum HandoffAdmission { case newGrant, reuseGrant, completed }

    enum Grant: Codable, Equatable {
        struct ID: Codable, Equatable {
            let standby: Standby.ID
            let generation: UUID
            let sequence: UInt64
        }

        enum PhonePhase: Codable, Equatable {
            case releasingPhone(resumeData: Data?), offeringGrant(resumeData: Data), collectingOnWatch
            case releasingWatch, adoptingOnPhone(resumeData: Data), returned(confirmed: Bool)
            case cancelled, revoking, revoked

            var isRetired: Bool {
                switch self {
                case .returned, .cancelled, .revoked: return true
                default: return false
                }
            }

            var allowsLiveWatchReadings: Bool {
                switch self {
                case .offeringGrant, .collectingOnWatch, .releasingWatch: return true
                default: return false
                }
            }

            var isRetry: Bool {
                switch self {
                case .releasingPhone, .offeringGrant, .releasingWatch, .adoptingOnPhone: return true
                default: return false
                }
            }
        }

        enum WatchPhase: Codable, Equatable {
            case collecting, returning(resumeData: Data?), returned(resumeData: Data), revoked

            var isRetired: Bool {
                switch self {
                case .returned, .revoked: return true
                default: return false
                }
            }
        }

        case phone(ID, PhonePhase)
        case watch(ID, WatchPhase)
    }

    enum Receipt: Equatable {
        case standbySaved(Standby.ID)
        case standbyRemoved(Standby.ID)
        case ready(Grant.ID)
        case released(Grant.ID, by: Device, resumeData: Data)
        case started(Grant.ID)
        case returnConfirmed(Grant.ID)
        case revoked(Grant.ID)
    }

    static func handoffRequest(for preparation: Standby?, phoneGrant: Grant?) -> HandoffRequest? {
        guard let preparation, preparation.state == .ready else { return nil }
        let standby = preparation.id
        guard let phoneGrant else { return HandoffRequest(standby: standby, direction: .toWatch, sequence: 1, grantGeneration: nil) }
        guard case .phone(let id, let phase) = phoneGrant else { return nil }
        guard id.standby == standby else {
            guard phase.isRetired else { return nil }
            return HandoffRequest(standby: standby, direction: .toWatch, sequence: 1, grantGeneration: nil)
        }
        switch phase {
        case .releasingPhone, .offeringGrant, .cancelled:
            return HandoffRequest(standby: standby, direction: .toWatch, sequence: id.sequence, grantGeneration: nil)
        case .collectingOnWatch, .releasingWatch, .adoptingOnPhone:
            return HandoffRequest(standby: standby, direction: .toPhone, sequence: id.sequence, grantGeneration: id.generation)
        case .returned:
            return outboundRequest(after: id)
        case .revoking, .revoked:
            return nil
        }
    }

    /// Preserve an eligible pending request when a completed operation's reply was lost.
    static func handoffRequest(for savedStandby: Standby?, watchGrant: Grant?, pending: HandoffRequest?) -> HandoffRequest? {
        guard let savedStandby, savedStandby.state == .ready else { return nil }
        let standby = savedStandby.id
        let next: HandoffRequest?
        switch watchGrant {
        case nil:
            next = HandoffRequest(standby: standby, direction: .toWatch, sequence: 1, grantGeneration: nil)
        case .phone?: return nil
        case .watch(let id, let phase)? where id.standby != standby:
            guard phase.isRetired else { return nil }
            next = HandoffRequest(standby: standby, direction: .toWatch, sequence: 1, grantGeneration: nil)
        case .watch(let id, let phase)?:
            switch phase {
            case .collecting, .returning:
                next = HandoffRequest(standby: standby, direction: .toPhone, sequence: id.sequence, grantGeneration: id.generation)
            case .returned:
                next = outboundRequest(after: id)
            case .revoked:
                return nil
            }
        }
        guard let pending else { return next }
        if pending == next { return pending }
        guard pending.standby == standby, case .watch(let id, let phase)? = watchGrant,
              requestMatchesGrant(pending, id: id) else { return nil }
        switch (pending.direction, phase) {
        case (.toWatch, .collecting), (.toPhone, .returned): return pending
        default: return nil
        }
    }

    static func acceptHandoff(
        _ request: HandoffRequest, preparation: Standby, selectedBinding: Binding?, phoneGrant: Grant?
    ) -> HandoffAdmission? {
        guard preparation.state == .ready, preparation.id == request.standby,
              preparation.id.binding == selectedBinding else { return nil }
        let expected = handoffRequest(for: preparation, phoneGrant: phoneGrant)
        if case .phone(let id, let phase)? = phoneGrant, requestMatchesGrant(request, id: id) {
            switch (request.direction, phase) {
            case (.toWatch, .collectingOnWatch), (.toPhone, .returned): return .completed
            // The Watch saved Start even though its reply did not reach the phone.
            case (.toPhone, .offeringGrant): return .reuseGrant
            default:
                guard request == expected else { return nil }
                return phase == .cancelled ? .newGrant : .reuseGrant
            }
        }
        return request == expected ? .newGrant : nil
    }

    static func readyReceipt(
        for id: Grant.ID, savedStandby: Standby?, current: Grant?, canPrepare: Bool
    ) -> Receipt? {
        guard canPrepare, watchAdmission(for: id, standby: savedStandby, current: current) != nil else { return nil }
        return .ready(id)
    }

    /// Save a new fence before either source releases its radio. A retry reuses the saved ID.
    /// An exact outbound retry already collecting on the Watch reports completion to the owner.
    static func fenceSource(_ id: Grant.ID, direction: Direction, preparation: Standby, current: Grant?) -> Grant? {
        guard preparation.state == .ready, id.standby == preparation.id else { return nil }
        if case .watch? = current { return nil }
        switch direction {
        case .toPhone:
            guard case .phone(let active, let phase)? = current, active == id else { return nil }
            switch phase {
            case .collectingOnWatch, .offeringGrant: return .phone(id, .releasingWatch)
            case .releasingWatch, .adoptingOnPhone, .returned: return current
            default: return nil
            }
        case .toWatch:
            if case .phone(let active, let phase)? = current, active.standby == id.standby {
                switch phase {
                case .releasingPhone, .offeringGrant, .collectingOnWatch:
                    return active == id ? current : nil
                case .cancelled:
                    guard id.generation != active.generation, id.sequence == active.sequence else { return nil }
                case .returned(let confirmed):
                    guard confirmed, id.generation != active.generation, follows(id, after: active) else { return nil }
                default: return nil
                }
            } else {
                if case .phone(_, let phase)? = current, !phase.isRetired { return nil }
                guard id.sequence == 1 else { return nil }
            }
            return .phone(id, .releasingPhone(resumeData: nil))
        }
    }

    static func fenceSource(_ id: Grant.ID, onWatch current: Grant) -> Grant? {
        guard case .watch(let active, let phase) = current, active == id else { return nil }
        switch phase {
        case .collecting: return .watch(id, .returning(resumeData: nil))
        case .returning, .returned: return current
        case .revoked: return nil
        }
    }

    /// The owner checks current authority before and after releasing a radio and matches Ready before
    /// releasing the phone. Save a Watch release receipt before resuming the iPhone adapter.
    static func acceptRelease(_ receipt: Receipt, for current: Grant, ready: Receipt? = nil) -> Grant? {
        guard case .phone(let id, let phase) = current,
              case .released(let releasedID, let source, let data) = receipt, releasedID == id else { return nil }
        switch (source, phase) {
        case (.phone, .releasingPhone(let saved)):
            guard ready == .ready(id), saved == nil || saved == data else { return nil }
            return .phone(id, .releasingPhone(resumeData: data))
        case (.phone, .offeringGrant(let saved)), (.watch, .adoptingOnPhone(let saved)):
            return saved == data ? current : nil
        case (.watch, .releasingWatch):
            return .phone(id, .adoptingOnPhone(resumeData: data))
        default: return nil
        }
    }

    static func acceptRelease(_ receipt: Receipt, onWatch current: Grant) -> Grant? {
        guard case .watch(let id, let phase) = current,
              case .released(let releasedID, .watch, let data) = receipt, releasedID == id else { return nil }
        switch phase {
        case .returning(nil): return .watch(id, .returning(resumeData: data))
        case .returning(let saved?), .returned(let saved): return saved == data ? current : nil
        default: return nil
        }
    }

    /// Save the offer before sending Start. A retry carries the same saved release evidence.
    static func issueGrant(_ current: Grant) -> Grant? {
        guard case .phone(let id, let phase) = current else { return nil }
        switch phase {
        case .releasingPhone(let data?): return .phone(id, .offeringGrant(resumeData: data))
        case .offeringGrant: return current
        default: return nil
        }
    }

    /// A fresh Start requires a validated adapter setup. A replay confirms the exact live grant.
    /// The owner resolves canReceiveStart from storage health and the absence of a configured Dexcom setup.
    static func adoptGrant(
        _ id: Grant.ID, release: Receipt?, savedStandby: Standby?, current: Grant?,
        canReceiveStart: Bool, canStart: Bool, radioIsLive: Bool
    ) -> (grant: Grant, replay: Bool)? {
        guard canReceiveStart, let admission = watchAdmission(for: id, standby: savedStandby, current: current) else { return nil }
        switch admission {
        case .fresh:
            guard canStart, case .released(let releasedID, .phone, _)? = release, releasedID == id else { return nil }
            return (.watch(id, .collecting), false)
        case .replay:
            guard radioIsLive, let current else { return nil }
            return (current, true)
        }
    }

    static func adoptGrant(_ current: Grant, restoredPhoneLinkFor id: Grant.ID) -> Grant? {
        guard case .phone(let active, let phase) = current, active == id else { return nil }
        switch phase {
        case .adoptingOnPhone: return .phone(id, .returned(confirmed: false))
        case .returned: return current
        default: return nil
        }
    }

    // MARK: - Recovery

    /// A matching radio still counts as present while its Bluetooth connection is down.
    static func needsRecovery(watchGrant: Grant?, hasMatchingRadio: Bool) -> Bool {
        guard !hasMatchingRadio, case .watch(_, let phase)? = watchGrant else { return false }
        switch phase {
        case .collecting, .returning(nil): return true
        default: return false
        }
    }

    static func revokeGrant(_ current: Grant, recoverySucceeded: Bool) -> Grant? {
        guard recoverySucceeded, case .phone(let id, let phase) = current, !phase.isRetired else { return nil }
        if case .releasingPhone = phase { return .phone(id, .cancelled) }
        return .phone(id, .revoking)
    }

    /// The Watch owner saves the revoked grant and retires only its matching live Standby.
    static func revokeGrant(_ id: Grant.ID, savedStandby: Standby?, current: Grant?) -> Grant? {
        if case .watch(let active, _)? = current, active == id { return .watch(id, .revoked) }
        guard watchAdmission(for: id, standby: savedStandby, current: current) != nil else { return nil }
        return .watch(id, .revoked)
    }

    // MARK: - Confirmation

    static func confirmReceipt(
        _ receipt: Receipt, for current: Standby, selectedBinding: Binding?, phoneGrant: Grant?
    ) -> Standby? {
        guard current.id.binding == selectedBinding, receipt == .standbyRemoved(current.id),
              canChangeStandby(grant: phoneGrant, on: .phone) else { return nil }
        switch current.state {
        case .ready: return Standby(id: current.id, state: .removed)
        case .removed: return current
        case .pending: return nil
        }
    }

    static func confirmReceipt(_ receipt: Receipt, for current: Grant) -> Grant? {
        guard case .phone(let id, let phase) = current else { return nil }
        switch (receipt, phase) {
        case (.started(id), .offeringGrant): return .phone(id, .collectingOnWatch)
        case (.returnConfirmed(id), .returned(confirmed: false)): return .phone(id, .returned(confirmed: true))
        case (.revoked(id), .revoking): return .phone(id, .revoked)
        case (.started(id), .collectingOnWatch), (.returnConfirmed(id), .returned(confirmed: true)), (.revoked(id), .revoked):
            return current
        default: return nil
        }
    }

    /// The Watch retains its saved release so an exact late Release can still be answered.
    static func confirmReceipt(_ receipt: Receipt, onWatch current: Grant) -> Grant? {
        guard case .watch(let id, let phase) = current, receipt == .returnConfirmed(id) else { return nil }
        switch phase {
        case .returning(let data?): return .watch(id, .returned(resumeData: data))
        case .returned: return current
        default: return nil
        }
    }

    // MARK: - Collection run and saved state

    /// The collector supplies the local application time and handles run retention after updating.
    static func updateRun(
        _ sessions: inout [DirectWatchCollectionSession], collecting: Bool,
        binding: DirectWatchConnectionIdentity?, paused: Bool, now: Date
    ) {
        DirectWatchCollectionSession.update(&sessions, collecting: collecting, connection: binding, paused: paused, now: now)
    }

    /// The caller stages its own snapshot and supplies the appropriate rollback. Explicit Pause/Resume
    /// saves before radio changes. Setup replacement can stop Bluetooth before reaching this commit.
    static func commit(save: () -> Bool, restoreOnFailure: () -> Void) -> Bool {
        guard save() else {
            restoreOnFailure()
            return false
        }
        return true
    }

    /// Resolves the collection fields from a decoded Watch store, including defaults for older stores.
    static func restore<Setup: DirectWatchSetup>(
        configuration: Setup?, control: DirectWatchCollectionControl?, revision: Double,
        savedBinding: DirectWatchConnectionIdentity?, savedIsConfigured: Bool?, sessions: [DirectWatchCollectionSession]?
    ) -> (configuration: Setup?, control: DirectWatchCollectionControl?, revision: Double,
          binding: DirectWatchConnectionIdentity?, isConfigured: Bool, sessions: [DirectWatchCollectionSession]) {
        (configuration, control, revision, savedBinding ?? configuration?.connectionIdentity,
         savedIsConfigured ?? (configuration != nil), sessions ?? [])
    }

    // MARK: - Available actions

    enum AvailableAction: Hashable {
        case bind, unbind, pause, resume, reset, setPhoneOverride, setSyncOverride
    }

    typealias ActionAvailability = (configured: Bool, suspended: Bool, paused: Bool, actions: Set<AvailableAction>)

    /// Uses phone facts resolved for this settings page, including a transmitter and family match.
    /// Lists the link controls enabled for this page. Override commands can still clear an inactive override.
    static func phoneActions(
        matchingSetup: Bool, canAdd: Bool, suspended: Bool, paused: Bool, watchCollectionActive: Bool
    ) -> ActionAvailability {
        var actions: Set<AvailableAction> = []
        if matchingSetup {
            actions = [.unbind, paused ? .resume : .pause]
        } else if canAdd {
            actions.insert(.bind)
        }
        if watchCollectionActive {
            actions.formUnion([.setPhoneOverride, .setSyncOverride])
        }
        return (matchingSetup, suspended, paused, actions)
    }

    /// On the Watch, suspension permits Pause/Resume on the retained binding. Reset requires active collection.
    static func watchActions(
        configured: Bool, available: Bool, paused: Bool, binding: DirectWatchConnectionIdentity?, storageFailed: Bool
    ) -> ActionAvailability {
        var actions: Set<AvailableAction> = []
        if configured, binding != nil, !storageFailed {
            actions.insert(paused ? .resume : .pause)
        }
        let collectionAllowed = canCollect(configured: configured, available: available, paused: paused)
        if canReset(collectionAllowed: collectionAllowed, storageFailed: storageFailed) {
            actions.insert(.reset)
        }
        return (configured, configured && !available, paused, actions)
    }

    enum HandoffBlock: String {
        case nativeAlgorithmRequired
        case watchAdjustmentUnavailable

        var message: String {
            switch self {
            case .nativeAlgorithmRequired: TextsDirectWatch.handoffRequiresNativeAlgorithm
            case .watchAdjustmentUnavailable: TextsDirectWatch.handoffWatchAdjustmentUnavailable
            }
        }
    }

    struct HandoffAvailability {
        let isRetry: Bool
        let enabled: Bool
    }

    static func handoffAvailability(
        for binding: Binding?, preparation: Standby?, phoneGrant: Grant?, isBusy: Bool
    ) -> HandoffAvailability {
        let isRetry: Bool
        if case .phone(let id, let phase)? = phoneGrant {
            isRetry = id.standby.binding == binding && phase.isRetry
        } else {
            isRetry = false
        }
        guard let preparation, preparation.id.binding == binding,
              handoffRequest(for: preparation, phoneGrant: phoneGrant) != nil else {
            return HandoffAvailability(isRetry: isRetry, enabled: false)
        }
        return HandoffAvailability(isRetry: isRetry, enabled: !isBusy)
    }

    /// The Watch owner shows the control in its prepared Standby context and resolves recovery status.
    static func handoffAvailability(watchGrant: Grant?, hasPendingRequest: Bool, needsRecovery: Bool) -> HandoffAvailability {
        if case .phone? = watchGrant { return HandoffAvailability(isRetry: false, enabled: false) }
        let isReturning: Bool
        if case .watch(_, .returning)? = watchGrant { isReturning = true } else { isReturning = false }
        return HandoffAvailability(isRetry: hasPendingRequest || isReturning, enabled: !needsRecovery)
    }

    // MARK: - Connection feedback

    /// Returns the matching connection time to record. DirectWatchSettings owns storage and status updates.
    static func recordConnection<Setup: DirectWatchSetup>(
        _ event: DirectWatchConnectionEvent, configuration: Setup?,
        control: DirectWatchCollectionControl?, lastConnectedAt: Date?, now: Date
    ) -> Date? {
        guard let configuration, event.matches(configuration, control: control, now: now),
              event.connectedAt > (lastConnectedAt ?? .distantPast) else { return nil }
        return event.connectedAt
    }

    // MARK: - Testing overrides

    static func canSetTestingOverride(_ enabled: Bool, watchCollectionActive: @autoclosure () -> Bool) -> Bool {
        !enabled || watchCollectionActive()
    }

    static func shouldClearOverrides(storedPhonePauseID: String?, readingImportBlocked: Bool) -> Bool {
        storedPhonePauseID != nil || readingImportBlocked
    }

    // MARK: - Helpers

    /// DirectWatchSettings owns persistence, revision updates, and notifications.
    private static func phoneSetupChange<Setup: DirectWatchSetup>(from previous: Setup?, to next: Setup?) -> SetupChange<Setup> {
        let bindingChanged = previous?.connectionIdentity != next?.connectionIdentity
        let sensorChanged = previous?.sensorStartDate != next?.sensorStartDate
        return (configuration: next, clearTelemetry: bindingChanged || sensorChanged,
                clearTestingOverrides: next == nil || bindingChanged,
                initializeResumed: next != nil && bindingChanged)
    }

    private static func makeControl(
        paused: Bool, currentlyPaused: Bool?, binding: DirectWatchConnectionIdentity?, previousRevision: Double
    ) -> DirectWatchCollectionControl? {
        guard let binding, paused != currentlyPaused else { return nil }
        return DirectWatchCollectionControl(connection: binding, isPaused: paused, previousRevision: previousRevision)
    }

    private static func canReplaceStandby(with candidate: Standby.ID, previous: Standby.ID?) -> Bool {
        guard isValidStandbyRevision(candidate.revision) else { return false }
        guard let previous else { return true }
        return candidate.generation != previous.generation && candidate.revision > previous.revision
    }

    private static func isValidStandbyRevision(_ revision: Double) -> Bool {
        revision.isFinite && revision > 0
    }

    private static func canChangeStandby(grant: Grant?, on device: Device) -> Bool {
        switch (device, grant) {
        case (_, nil): return true
        case (.phone, .phone(_, let phase)?): return phase.isRetired
        case (.watch, .watch(_, let phase)?): return phase.isRetired
        default: return false
        }
    }

    private static func outboundRequest(after id: Grant.ID) -> HandoffRequest? {
        guard id.sequence < UInt64.max else { return nil }
        return HandoffRequest(standby: id.standby, direction: .toWatch, sequence: id.sequence + 1, grantGeneration: nil)
    }

    private static func requestMatchesGrant(_ request: HandoffRequest, id: Grant.ID) -> Bool {
        guard request.standby == id.standby, request.sequence == id.sequence else { return false }
        return request.grantGeneration == (request.direction == .toPhone ? id.generation : nil)
    }

    private enum WatchAdmission { case fresh, replay }

    /// The Watch's saved Standby is ready locally even if the phone has not received its acknowledgement.
    private static func watchAdmission(for id: Grant.ID, standby: Standby?, current: Grant?) -> WatchAdmission? {
        guard let standby, standby.state == .ready, standby.id == id.standby else { return nil }
        switch current {
        case nil: return id.sequence == 1 ? .fresh : nil
        case .phone?: return nil
        case .watch(let active, let phase)?:
            if active == id {
                if case .collecting = phase { return .replay }
                return nil
            }
            switch phase {
            case .returned:
                let expected = active.standby == id.standby ? follows(id, after: active) : id.sequence == 1
                return expected ? .fresh : nil
            case .revoked: return active.standby != id.standby && id.sequence == 1 ? .fresh : nil
            case .collecting, .returning: return nil
            }
        }
    }

    private static func follows(_ id: Grant.ID, after previous: Grant.ID) -> Bool {
        previous.sequence < UInt64.max && id.sequence == previous.sequence + 1
    }
}
