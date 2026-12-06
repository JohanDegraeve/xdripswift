import Foundation

/// Staged single-link operations for the existing phone and Watch owners.
enum DirectWatchSingleLinkPolicy {
    enum StandbyAction { case prepare, remove }
    enum StandbyError: Error { case unavailable, unconfirmed }

    /// The phone owner supplies reachability and serializes Standby updates with handoff creation across the exchange.
    /// A true result means the final state was saved and the owner can publish it.
    @MainActor static func updateWatchStandby(
        _ action: StandbyAction, candidate: DirectWatchPolicyControls.Standby.ID?,
        current: DirectWatchPolicyControls.Standby?, phoneGrant: DirectWatchPolicyControls.Grant?, canExchange: Bool,
        readSelection: () -> (binding: DirectWatchPolicyControls.Binding?, generation: UUID),
        save: (DirectWatchPolicyControls.Standby) throws -> Void,
        exchange: (StandbyAction, DirectWatchPolicyControls.Standby.ID) async throws -> DirectWatchPolicyControls.Receipt?
    ) async throws -> Bool {
        let selection = readSelection()
        guard canExchange, let binding = selection.binding else { throw StandbyError.unavailable }
        let preparation: DirectWatchPolicyControls.Standby
        switch action {
        case .prepare:
            guard let candidate, let accepted = DirectWatchPolicyControls.prepareStandby(
                candidate, reusing: current, currentGrant: phoneGrant, allowedBy: { $0 == binding }
            ) else { throw StandbyError.unavailable }
            if accepted.state == .ready { return false }
            if current?.id != accepted.id || current?.state != accepted.state { try save(accepted) }
            preparation = accepted
        case .remove:
            guard let current, DirectWatchPolicyControls.standbyToRemove(
                current, selectedBinding: binding, phoneGrant: phoneGrant
            ) != nil else { throw StandbyError.unavailable }
            preparation = current
        }

        let beforeSend = readSelection()
        guard beforeSend.binding == binding, beforeSend.generation == selection.generation else { throw StandbyError.unavailable }
        let receipt = try await exchange(action, preparation.id)
        let afterReply = readSelection()
        guard let receipt, afterReply.binding == binding,
              afterReply.generation == selection.generation else { throw StandbyError.unconfirmed }
        let confirmed: DirectWatchPolicyControls.Standby?
        switch action {
        case .prepare:
            confirmed = DirectWatchPolicyControls.recordReadiness(receipt, for: preparation, selectedBinding: afterReply.binding)
        case .remove:
            confirmed = DirectWatchPolicyControls.confirmReceipt(
                receipt, for: preparation, selectedBinding: afterReply.binding, phoneGrant: phoneGrant
            )
        }
        guard let confirmed else { throw StandbyError.unconfirmed }
        try save(confirmed)
        return true
    }

    static func revocationForStandbyRemoval(
        _ current: Purple.Standby?, selectedBinding: Purple.Binding?, phoneGrant: Purple.Grant?
    ) -> Purple.Grant? {
        guard let current, current.state == .ready, current.id.binding == selectedBinding,
              case .phone(let id, let phase)? = phoneGrant, id.standby == current.id,
              !phase.isRetired else { return nil }
        return .phone(id, .revoking)
    }

    /// The Watch owner supplies its persisted live or removed Standby and saves replacements atomically.
    static func receiveStandby(
        _ action: StandbyAction, id: DirectWatchPolicyControls.Standby.ID, current: DirectWatchPolicyControls.Standby?,
        watchGrant: DirectWatchPolicyControls.Grant?, hasCompetingSetup: Bool, storageFailed: Bool,
        save: (DirectWatchPolicyControls.Standby) -> Bool
    ) -> DirectWatchPolicyControls.Receipt? {
        let accepted: DirectWatchPolicyControls.Standby?
        switch action {
        case .prepare:
            accepted = DirectWatchPolicyControls.acceptStandby(
                id, current: current, watchGrant: watchGrant, hasCompetingSetup: hasCompetingSetup, storageFailed: storageFailed
            )
        case .remove:
            accepted = DirectWatchPolicyControls.removeStandby(id, current: current, watchGrant: watchGrant, storageFailed: storageFailed)
        }
        guard let accepted else { return nil }
        let alreadySaved = current?.id == accepted.id && current?.state == accepted.state
        guard alreadySaved || save(accepted) else { return nil }
        return action == .prepare ? .standbySaved(accepted.id) : .standbyRemoved(accepted.id)
    }

    typealias Purple = DirectWatchPolicyControls

    enum HandoffError: Error {
        case unavailable, unconfirmed, blocked(Purple.HandoffBlock)
    }

    enum HandoffResult {
        case completed(Purple.HandoffRequest)
        case returnConfirmationPending
    }

    struct PhoneHandoffEffects {
        // Compare selection, recovery fence, current binding, and the expected persisted grant and phase.
        let isCurrent: (Purple.Grant?) -> Bool
        let saveNewGrant: (Purple.Grant) throws -> Void // Captures and saves the owner's adapter source with the fence.
        let saveGrant: (Purple.Grant) throws -> Void
        // Validate the saved adapter source before asking the Watch to prepare.
        let requestReady: (Purple.Grant.ID) async throws -> Purple.Receipt?
        let releasePhone: (Purple.Grant.ID, () -> Bool) async throws -> Data
        // Check the saved adapter's eligibility and canStartWatch immediately before every send, including retries.
        let sendStart: (Purple.Grant.ID, Data) async throws -> Purple.Receipt?
        let requestRelease: (Purple.Grant.ID) async throws -> Purple.Receipt?
        let confirmReturn: (Purple.Grant.ID) async throws -> Purple.Receipt?
        let resumePhone: (Purple.Grant.ID, Data) -> Bool
    }

    /// The phone owner serializes the operation with Standby changes and checks transport availability.
    /// Use the preflight request and admission after the owner validates the live binding.
    @MainActor static func phoneHandoff(
        _ request: Purple.HandoffRequest, admission: Purple.HandoffAdmission, fromWatch: Bool, preparation: Purple.Standby,
        current: Purple.Grant?, generation: UUID, effects: PhoneHandoffEffects
    ) async throws -> HandoffResult {
        guard effects.isCurrent(current) else { throw HandoffError.unavailable }
        if admission == .completed {
            if request.direction == .toPhone, let current { _ = try await confirmPhoneReturn(current, effects: effects) }
            return .completed(request)
        }
        var previous = current
        let id: Purple.Grant.ID
        switch admission {
        case .newGrant:
            if case .phone(let old, .returned)? = previous, old.standby == request.standby, let earlier = previous {
                previous = try await confirmPhoneReturn(earlier, effects: effects)
            }
            id = Purple.Grant.ID(standby: request.standby, generation: generation, sequence: request.sequence)
        case .reuseGrant:
            guard case .phone(let existing, _)? = previous else { throw HandoffError.unconfirmed }
            id = existing
        case .completed:
            return .completed(request)
        }
        guard effects.isCurrent(previous),
              let fence = Purple.fenceSource(id, direction: request.direction, preparation: preparation, current: previous) else {
            throw HandoffError.unconfirmed
        }
        if admission == .newGrant { try effects.saveNewGrant(fence) }
        else if case .phone(_, .releasingWatch) = fence { try effects.saveGrant(fence) }
        switch request.direction {
        case .toWatch:
            try await handoffToWatch(id, fenced: fence, effects: effects)
        case .toPhone:
            let returned = try await returnToPhone(id, fenced: fence, effects: effects)
            do { _ = try await confirmPhoneReturn(returned, effects: effects) }
            catch {
                guard !fromWatch, case .phone(let returnedID, .returned(confirmed: false)) = returned,
                      returnedID == id, effects.isCurrent(returned) else { throw error }
                return .returnConfirmationPending
            }
        }
        return .completed(request)
    }

    static func phoneReturnRequest(for preparation: Purple.Standby?, current: Purple.Grant?) -> Purple.HandoffRequest? {
        guard let preparation, preparation.state == .ready, case .phone(let id, let phase)? = current,
              id.standby == preparation.id else { return nil }
        switch phase {
        case .collectingOnWatch, .releasingWatch, .adoptingOnPhone, .returned(false):
            return Purple.HandoffRequest(standby: id.standby, direction: .toPhone,
                                         sequence: id.sequence, grantGeneration: id.generation)
        default:
            return nil
        }
    }

    static func phoneOutboundRequest(for preparation: Purple.Standby?, current: Purple.Grant?) -> Purple.HandoffRequest? {
        switch current {
        case nil, .phone(_, .releasingPhone(nil))?, .phone(_, .offeringGrant)?,
             .phone(_, .returned(confirmed: true))?, .phone(_, .cancelled)?, .phone(_, .revoked)?: break
        default: return nil
        }
        guard let request = Purple.handoffRequest(for: preparation, phoneGrant: current),
              request.direction == .toWatch else { return nil }
        return request
    }

    /// Preliminary admission selects the saved source or a new source. Handoff rechecks the live binding.
    static func admitPhoneHandoff(
        _ request: Purple.HandoffRequest, direction: Purple.Direction, fromWatch: Bool,
        preparation: Purple.Standby, current: Purple.Grant?
    ) -> Purple.HandoffAdmission? {
        guard request.direction == direction,
              let admission = Purple.acceptHandoff(request, preparation: preparation,
                                                  selectedBinding: preparation.id.binding, phoneGrant: current) else { return nil }
        if fromWatch, direction == .toWatch, admission != .completed,
           phoneOutboundRequest(for: preparation, current: current) != request {
            // The next sequence can confirm the previous Return before fencing a new grant.
            guard admission == .newGrant, case .phone(let previous, .returned(confirmed: false))? = current,
                  previous.standby == request.standby else { return nil }
        }
        return admission
    }

    /// Native checks are evaluated only for the current phase and in source-check order.
    @MainActor static func isCurrentForPhoneReturn(
        _ grant: Purple.Grant?, matchesSource: @autoclosure () -> Bool,
        canRestoreDisabledPhoneLink: @autoclosure () -> Bool, isPhoneLinkAvailableForAdoption: @autoclosure () -> Bool
    ) -> Bool {
        guard case .phone(_, let phase)? = grant, matchesSource() else { return false }
        switch phase {
        case .offeringGrant, .collectingOnWatch, .releasingWatch:
            return canRestoreDisabledPhoneLink()
        case .adoptingOnPhone:
            return isPhoneLinkAvailableForAdoption()
        case .returned:
            return true
        default:
            return false
        }
    }

    static func watchReleaseTimeForSave(
        _ next: Purple.Grant, previous: Purple.Grant?, savedReleaseTime: Date?, receivedReleaseTime: Date?
    ) throws -> Date? {
        guard case .phone(let id, let phase) = next, case .phone(id, let previousPhase)? = previous else { return nil }
        switch (previousPhase, phase) {
        case (.releasingWatch, .adoptingOnPhone):
            // Commit the verified receipt before the phone resumes.
            guard let receivedReleaseTime else { throw HandoffError.unconfirmed }
            return receivedReleaseTime
        case (.adoptingOnPhone, .returned), (.returned, .returned):
            return savedReleaseTime
        default:
            return nil
        }
    }

    /// A finite release receipt time limits import to history after adoption.
    static func phoneImportAuthority(
        for grant: Purple.Grant, watchReleaseReceivedAt: Date?
    ) -> (id: Purple.Grant.ID, watchReleaseReceivedAt: Date?)? {
        guard case .phone(let id, let phase) = grant else { return nil }
        switch phase {
        case .adoptingOnPhone, .returned:
            guard let watchReleaseReceivedAt, watchReleaseReceivedAt.timeIntervalSinceReferenceDate.isFinite else { return nil }
            return (id, watchReleaseReceivedAt)
        default:
            guard phase.allowsLiveWatchReadings else { return nil }
            return (id, nil)
        }
    }

    static func watchCollectionGrantID(for grant: Purple.Grant) -> Purple.Grant.ID? {
        guard case .phone(let id, .collectingOnWatch) = grant else { return nil }
        return id
    }

    static func blocksConfiguredRadio(_ grant: Purple.Grant?) -> Bool {
        switch grant {
        case nil: return false
        case .watch(_, let phase)?: return !phase.isRetired
        case .phone?: return true
        }
    }

    static func watchGrantID(for grant: Purple.Grant?) -> Purple.Grant.ID? {
        guard case .watch(let id, _)? = grant else { return nil }
        return id
    }

    static func collectingGrantID(onWatch grant: Purple.Grant?) -> Purple.Grant.ID? {
        guard case .watch(let id, .collecting)? = grant else { return nil }
        return id
    }

    /// Only a Return with no saved release data still needs native teardown evidence.
    static func pendingWatchReturnID(for grant: Purple.Grant?) -> Purple.Grant.ID? {
        guard case .watch(let id, .returning(nil))? = grant else { return nil }
        return id
    }

    static func hasReadyStandby(_ standby: Purple.Standby?, for id: Purple.Grant.ID) -> Bool {
        standby?.id == id.standby && standby?.state == .ready
    }

    static func watchRun(for grant: Purple.Grant) -> (generation: UUID, collecting: Bool)? {
        guard let id = watchGrantID(for: grant) else { return nil }
        return (generation: id.generation, collecting: collectingGrantID(onWatch: grant) != nil)
    }

    static func standbyRetiredByRevocation(_ standby: Purple.Standby?, for id: Purple.Grant.ID) -> Purple.Standby? {
        guard standby?.id == id.standby, standby?.state != .removed else { return nil }
        return .init(id: id.standby, state: .removed)
    }

    @MainActor static func requestHandoffFromWatch(
        standby: Purple.Standby?, watchGrant: Purple.Grant?, canExchange: Bool, needsRecovery: Bool,
        readPending: () -> Purple.HandoffRequest?, setPending: (Purple.HandoffRequest?) -> Void,
        exchange: (Purple.HandoffRequest) async throws -> (echoed: Purple.HandoffRequest?, block: Purple.HandoffBlock?)
    ) async throws {
        guard canExchange, !needsRecovery,
              let request = Purple.handoffRequest(for: standby, watchGrant: watchGrant, pending: readPending()) else {
            throw HandoffError.unavailable
        }
        setPending(request)
        let reply = try await exchange(request)
        if let block = reply.block {
            if readPending() == request { setPending(nil) }
            throw HandoffError.blocked(block)
        }
        guard reply.echoed == request else { throw HandoffError.unconfirmed }
        if readPending() == request { setPending(nil) }
    }

    static func receiveReady(
        _ id: Purple.Grant.ID, standby: Purple.Standby?, current: Purple.Grant?, canReceiveReady: Bool,
        prepareAdapter: () -> Bool
    ) -> Purple.Receipt? {
        guard let receipt = Purple.readyReceipt(for: id, savedStandby: standby, current: current, canPrepare: canReceiveReady),
              prepareAdapter() else { return nil }
        return receipt
    }

    /// Preparing the adapter has no radio effects. Commit the proposed grant before attaching and starting it.
    @MainActor static func receiveStart(
        _ id: Purple.Grant.ID, release: Purple.Receipt?, standby: Purple.Standby?, current: Purple.Grant?,
        canReceiveStart: Bool, radioIsLive: Bool, prepareAdapter: (Data) -> (attach: () -> Void, start: () -> Void)?,
        save: (Purple.Grant) -> Bool, refreshSettings: () -> Void
    ) -> Purple.Receipt? {
        guard let proposal = Purple.adoptGrant(id, release: release, savedStandby: standby, current: current,
                                               canReceiveStart: canReceiveStart, canStart: true, radioIsLive: radioIsLive) else { return nil }
        if proposal.replay {
            refreshSettings()
            return .started(id)
        }
        guard case .released(_, .phone, let data)? = release, let adapter = prepareAdapter(data), save(proposal.grant) else { return nil }
        adapter.attach()
        refreshSettings()
        adapter.start()
        return .started(id)
    }

    static let knownReconnectWithoutSavedReadingLimit: Duration = .seconds(15 * 60)

    @MainActor static func resetWatchConnection(
        _ id: Purple.Grant.ID, current: () -> Purple.Grant?, hasCurrentRadio: () -> Bool,
        prepare: () async -> Bool, restart: () -> Bool
    ) async -> Bool {
        guard collectingGrantID(onWatch: current()) == id, hasCurrentRadio(),
              await prepare(), collectingGrantID(onWatch: current()) == id, hasCurrentRadio() else { return false }
        return restart()
    }

    /// `isCurrent` matches the saved grant and the captured live radio's identity across suspension.
    @MainActor static func releaseWatch(
        _ id: Purple.Grant.ID, current: Purple.Grant?, storageFailed: Bool, isCurrent: (Purple.Grant) -> Bool,
        save: (Purple.Grant) -> Bool, release: () async -> Data?, detach: () -> Void
    ) async -> Purple.Receipt? {
        guard !storageFailed, let current, let fence = Purple.fenceSource(id, onWatch: current) else { return nil }
        switch fence {
        case .watch(_, .returning(let saved?)), .watch(_, .returned(let saved)):
            return .released(id, by: .watch, resumeData: saved)
        default: break
        }
        guard isCurrent(current), save(fence), isCurrent(fence),
              let data = await release(), isCurrent(fence) else { return nil }
        let receipt = Purple.Receipt.released(id, by: .watch, resumeData: data)
        guard let released = Purple.acceptRelease(receipt, onWatch: fence), save(released) else { return nil }
        detach()
        return receipt
    }

    static func receiveReturnConfirmation(
        _ receipt: Purple.Receipt, current: Purple.Grant, save: (Purple.Grant) -> Bool
    ) -> Purple.Receipt? {
        guard let confirmed = Purple.confirmReceipt(receipt, onWatch: current) else { return nil }
        if case .watch(_, .returned) = current { return receipt }
        return save(confirmed) ? receipt : nil
    }

    /// The owner serializes revocation and saves the exact revoked grant and matching live Standby retirement together.
    /// It stops only the captured matching radio, including on save failure.
    @MainActor static func receiveRevocation(
        _ id: Purple.Grant.ID, standby: Purple.Standby?, current: Purple.Grant?,
        save: (Purple.Grant) -> Bool, stopMatchingRadio: () async -> Void
    ) async -> Purple.Receipt? {
        guard let revoked = Purple.revokeGrant(id, savedStandby: standby, current: current) else { return nil }
        let saved = save(revoked)
        if watchGrantID(for: current) == id { await stopMatchingRadio() }
        return saved ? .revoked(id) : nil
    }

    /// Called after successful ordinary NFC recovery. The in-memory fence survives a failed first write.
    static func recordRecovery(
        _ current: Purple.Grant, fenceRecovery: (Purple.Grant.ID) -> Void, saveGrant: (Purple.Grant) throws -> Void
    ) throws {
        guard case .phone(_, let phase) = current, phase != .revoking,
              let retired = Purple.revokeGrant(current, recoverySucceeded: true), case .phone(let id, _) = retired else { return }
        fenceRecovery(id)
        try saveGrant(retired)
    }

    static func pendingRevocationID(
        for grant: Purple.Grant, requiredID: Purple.Grant.ID?, recoveredID: Purple.Grant.ID?
    ) -> Purple.Grant.ID? {
        guard case .phone(let id, let phase) = grant, requiredID == nil || requiredID == id,
              phase == .revoking || recoveredID == id else { return nil }
        return id
    }

    /// The owner serializes each retry, checks reachability, and compares selection and the persisted grant.
    /// Returns the grant ID only after saving the confirmed revocation.
    @MainActor static func retryRevocation(
        _ current: Purple.Grant, recoveredID: Purple.Grant.ID?, canExchange: Bool, isCurrent: (Purple.Grant) -> Bool,
        readStandby: () -> Purple.Standby?, saveStandby: (Purple.Standby) throws -> Void,
        saveGrant: (Purple.Grant) throws -> Void, exchange: (Purple.Grant.ID) async throws -> Purple.Receipt?
    ) async throws -> Purple.Grant.ID? {
        guard case .phone(let id, let phase) = current else { return nil }
        var pending = current
        if recoveredID == id, phase != .revoking, let retired = Purple.revokeGrant(current, recoverySucceeded: true) {
            try saveGrant(retired)
            pending = retired
        }
        guard case .phone(_, .revoking) = pending, canExchange, isCurrent(pending) else { return nil }
        guard let receipt = try await exchange(id), isCurrent(pending),
              let revoked = Purple.confirmReceipt(receipt, for: pending) else { throw HandoffError.unconfirmed }
        if let standby = standbyRetiredByRevocation(readStandby(), for: id) {
            try saveStandby(standby)
        }
        guard isCurrent(pending) else { throw HandoffError.unconfirmed }
        try saveGrant(revoked)
        return id
    }

    @MainActor private static func handoffToWatch(
        _ id: Purple.Grant.ID, fenced: Purple.Grant, effects: PhoneHandoffEffects
    ) async throws {
        var offered = fenced
        if case .phone(_, .releasingPhone) = fenced {
            guard effects.isCurrent(fenced), let ready = try await effects.requestReady(id), ready == .ready(id),
                  effects.isCurrent(fenced) else { throw HandoffError.unconfirmed }
            let data = try await effects.releasePhone(id) { effects.isCurrent(fenced) }
            guard effects.isCurrent(fenced),
                  let released = Purple.acceptRelease(.released(id, by: .phone, resumeData: data), for: fenced, ready: ready),
                  let issued = Purple.issueGrant(released) else { throw HandoffError.unconfirmed }
            try effects.saveGrant(issued)
            offered = issued
        }
        guard case .phone(_, .offeringGrant(let data)) = offered, effects.isCurrent(offered),
              let receipt = try await effects.sendStart(id, data), effects.isCurrent(offered),
              let started = Purple.confirmReceipt(receipt, for: offered) else { throw HandoffError.unconfirmed }
        try effects.saveGrant(started)
    }

    @MainActor private static func returnToPhone(
        _ id: Purple.Grant.ID, fenced: Purple.Grant, effects: PhoneHandoffEffects
    ) async throws -> Purple.Grant {
        var adopting = fenced
        if case .phone(_, .releasingWatch) = fenced {
            guard effects.isCurrent(fenced), let receipt = try await effects.requestRelease(id), effects.isCurrent(fenced),
                  let released = Purple.acceptRelease(receipt, for: fenced) else { throw HandoffError.unconfirmed }
            try effects.saveGrant(released)
            adopting = released
        }
        guard case .phone(_, .adoptingOnPhone(let data)) = adopting, effects.isCurrent(adopting),
              effects.resumePhone(id, data), effects.isCurrent(adopting),
              let returned = Purple.adoptGrant(adopting, restoredPhoneLinkFor: id) else { throw HandoffError.unconfirmed }
        try effects.saveGrant(returned)
        return returned
    }

    @MainActor private static func confirmPhoneReturn(
        _ current: Purple.Grant, effects: PhoneHandoffEffects
    ) async throws -> Purple.Grant {
        guard case .phone(let id, .returned(let confirmed)) = current, effects.isCurrent(current) else { throw HandoffError.unconfirmed }
        guard let reply = try await effects.confirmReturn(id), effects.isCurrent(current),
              let acknowledged = Purple.confirmReceipt(reply, for: current) else { throw HandoffError.unconfirmed }
        if !confirmed { try effects.saveGrant(acknowledged) }
        return acknowledged
    }
}

extension DirectWatchSingleLinkPolicy {
    enum PhonePhaseStatus {
        case noConnection, preparingStandby, standby, handoffPending, collecting
        case returning, returnConfirmationPending, returned, revoking
    }

    struct PhoneStatus {
        let phase: PhonePhaseStatus
        let isPrepared: Bool
        let canPrepare: Bool
        let canRemove: Bool
        let handoff: Purple.HandoffAvailability
    }

    static func phoneStatus(
        selectedBinding: Purple.Binding?, standby: Purple.Standby?, phoneGrant: Purple.Grant?,
        canPrepareBinding: Bool, canRevokeGrant: Bool, isBusy: Bool
    ) -> PhoneStatus {
        let selected = standby?.id.binding == selectedBinding ? standby : nil
        let ready = selected?.state == .ready ? selected : nil
        let saved: (id: Purple.Grant.ID, phase: Purple.Grant.PhonePhase)?
        if case .phone(let id, let phase)? = phoneGrant { saved = (id, phase) } else { saved = nil }
        let matchingPhase = saved?.id.standby == ready?.id ? saved?.phase : nil
        let phase: PhonePhaseStatus
        switch matchingPhase {
        case .releasingPhone?, .offeringGrant?: phase = .handoffPending
        case .collectingOnWatch?: phase = .collecting
        case .releasingWatch?, .adoptingOnPhone?: phase = .returning
        case .returned(let confirmed)?: phase = confirmed ? .returned : .returnConfirmationPending
        case .revoking?: phase = .revoking
        case .cancelled?, .revoked?, nil:
            if ready != nil { phase = .standby }
            else if selected?.state == .pending { phase = .preparingStandby }
            else { phase = .noConnection }
        }
        let canPrepare = selectedBinding != nil && ready == nil && canPrepareBinding && !isBusy
            && (phoneGrant == nil || saved?.phase.isRetired == true)
        let canRemove = !isBusy && (
            Purple.standbyToRemove(ready, selectedBinding: selectedBinding, phoneGrant: phoneGrant) != nil
            || (canRevokeGrant && revocationForStandbyRemoval(ready, selectedBinding: selectedBinding, phoneGrant: phoneGrant) != nil)
        )
        let handoff = Purple.handoffAvailability(
            for: selectedBinding, preparation: ready, phoneGrant: phoneGrant, isBusy: isBusy
        )
        return PhoneStatus(
            phase: phase, isPrepared: ready != nil, canPrepare: canPrepare, canRemove: canRemove, handoff: handoff
        )
    }

    struct WatchStatus {
        let showsSingleLinkControls: Bool
        let isInStandby: Bool
        let needsRecovery: Bool
        let canCollect: Bool
        let canReset: Bool
        let handoff: Purple.HandoffAvailability
        let handoffRequest: Purple.HandoffRequest?
    }

    /// The owner supplies radio presence and the device ID of the adapter-resolved configuration.
    /// A disconnected matching radio still counts as present.
    static func watchStatus(
        standby: Purple.Standby?, watchGrant: Purple.Grant?, pending: Purple.HandoffRequest?,
        hasCompetingConfiguredBinding: Bool, hasConfiguration: Bool, configuredDeviceID: String?,
        hasMatchingRadio: Bool, canRetryColdReturn: Bool, storageFailed: Bool
    ) -> WatchStatus {
        let showsSingleLinkControls = standby?.state == .ready && !hasCompetingConfiguredBinding
        let hasNoActiveGrant = !blocksConfiguredRadio(watchGrant)
        let collectionAllowed = hasConfiguration && hasMatchingRadio
            && Purple.canCollect(grant: watchGrant, forDeviceID: configuredDeviceID)
        let request = showsSingleLinkControls
            ? Purple.handoffRequest(for: standby, watchGrant: watchGrant, pending: pending) : nil
        let canRetryReturn = pendingWatchReturnID(for: watchGrant) != nil
            && canRetryColdReturn && !storageFailed && request?.direction == .toPhone
        let needsRecovery = Purple.needsRecovery(watchGrant: watchGrant, hasMatchingRadio: hasMatchingRadio) && !canRetryReturn
        let handoff = Purple.handoffAvailability(
            watchGrant: watchGrant, hasPendingRequest: pending != nil && request == pending, needsRecovery: needsRecovery
        )
        let handoffEnabled = handoff.enabled && request != nil
        return WatchStatus(
            showsSingleLinkControls: showsSingleLinkControls,
            isInStandby: showsSingleLinkControls && !hasConfiguration && hasNoActiveGrant,
            needsRecovery: needsRecovery, canCollect: collectionAllowed && !storageFailed,
            canReset: Purple.canReset(collectionAllowed: collectionAllowed, storageFailed: storageFailed),
            handoff: Purple.HandoffAvailability(isRetry: handoff.isRetry, enabled: handoffEnabled),
            handoffRequest: handoffEnabled ? request : nil
        )
    }
}
