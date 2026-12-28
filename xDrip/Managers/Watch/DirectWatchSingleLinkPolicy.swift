//
//  DirectWatchSingleLinkPolicy.swift
//  xdripswift
//
//  Created by Reinier Nederstigt on 5/12/26.
//  Copyright © 2026 Johan Degraeve. All rights reserved.
//

// Orders the release, adoption and confirmation steps for exclusive Libre ownership.

import Foundation

/// Staged single-link operations for the existing phone and Watch owners.
enum DirectWatchSingleLinkPolicy {
    enum StandbyAction { case prepare, remove }
    enum StandbyError: Error { case unavailable, unconfirmed }
    enum StandbyExchange {
        case queued
        case reply(DirectWatchPolicyControls.Receipt?)
    }

    /// The phone owner serializes Standby updates with handoff creation. Preparation can wait for a queued receipt.
    @MainActor static func updateWatchStandby(
        _ action: StandbyAction, candidate: DirectWatchPolicyControls.Standby.ID?,
        current: DirectWatchPolicyControls.Standby?, phoneGrant: DirectWatchPolicyControls.Grant?, canExchange: Bool,
        readSelection: () -> (binding: DirectWatchPolicyControls.Binding?, generation: UUID),
        save: (DirectWatchPolicyControls.Standby) throws -> Void,
        exchange: (StandbyAction, DirectWatchPolicyControls.Standby.ID) async throws -> StandbyExchange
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
        let delivery = try await exchange(action, preparation.id)
        if case .queued = delivery, action == .prepare { return true }
        guard case .reply(let receipt) = delivery else { throw StandbyError.unconfirmed }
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
        _ current: Controls.Standby?, selectedBinding: Controls.Binding?, phoneGrant: Controls.Grant?
    ) -> Controls.Grant? {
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

    typealias Controls = DirectWatchPolicyControls

    enum HandoffError: Error {
        case unavailable, unconfirmed, blocked(Controls.HandoffBlock)
    }

    enum HandoffResult {
        case completed(Controls.HandoffRequest)
        case returnConfirmationPending
    }

    struct PhoneHandoffEffects {
        // Compare selection, recovery fence, current binding, and the expected persisted grant and phase.
        let isCurrent: (Controls.Grant?) -> Bool
        let saveNewGrant: (Controls.Grant) throws -> Void // Captures and saves the owner's adapter source with the fence.
        let saveGrant: (Controls.Grant) throws -> Void
        // Validate the saved adapter source before asking the Watch to prepare.
        let requestReady: (Controls.Grant.ID) async throws -> Controls.Receipt?
        let releasePhone: (Controls.Grant.ID, () -> Bool) async throws -> Data
        // Check the saved adapter's eligibility and canStartWatch immediately before every send, including retries.
        let sendStart: (Controls.Grant.ID, Data) async throws -> Controls.Receipt?
        let requestRelease: (Controls.Grant.ID) async throws -> Controls.Receipt?
        let confirmReturn: (Controls.Grant.ID) async throws -> Controls.Receipt?
        let resumePhone: (Controls.Grant.ID, Data) -> Bool
    }

    /// The phone owner serializes the operation with Standby changes and checks transport availability.
    /// Use the preflight request and admission after the owner validates the live binding.
    @MainActor static func phoneHandoff(
        _ request: Controls.HandoffRequest, admission: Controls.HandoffAdmission, fromWatch: Bool, preparation: Controls.Standby,
        current: Controls.Grant?, generation: UUID, effects: PhoneHandoffEffects
    ) async throws -> HandoffResult {
        guard effects.isCurrent(current) else { throw HandoffError.unavailable }
        if admission == .completed {
            if request.direction == .toPhone, let current { _ = try await confirmPhoneReturn(current, effects: effects) }
            return .completed(request)
        }
        var previous = current
        let id: Controls.Grant.ID
        switch admission {
        case .newGrant:
            if case .phone(let old, .returned)? = previous, old.standby == request.standby, let earlier = previous {
                previous = try await confirmPhoneReturn(earlier, effects: effects)
            }
            id = Controls.Grant.ID(standby: request.standby, generation: generation, sequence: request.sequence)
        case .reuseGrant:
            guard case .phone(let existing, _)? = previous else { throw HandoffError.unconfirmed }
            id = existing
        case .completed:
            return .completed(request)
        }
        guard effects.isCurrent(previous),
              let fence = Controls.fenceSource(id, direction: request.direction, preparation: preparation, current: previous) else {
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

    static func phoneReturnRequest(for preparation: Controls.Standby?, current: Controls.Grant?) -> Controls.HandoffRequest? {
        guard let preparation, preparation.state == .ready, case .phone(let id, let phase)? = current,
              id.standby == preparation.id else { return nil }
        switch phase {
        case .collectingOnWatch, .releasingWatch, .adoptingOnPhone, .returned(false):
            return Controls.HandoffRequest(standby: id.standby, direction: .toPhone,
                                         sequence: id.sequence, grantGeneration: id.generation)
        default:
            return nil
        }
    }

    static func phoneOutboundRequest(for preparation: Controls.Standby?, current: Controls.Grant?) -> Controls.HandoffRequest? {
        switch current {
        case nil, .phone(_, .releasingPhone(nil))?, .phone(_, .offeringGrant)?,
             .phone(_, .returned(confirmed: true))?, .phone(_, .cancelled)?, .phone(_, .revoked)?: break
        default: return nil
        }
        guard let request = Controls.handoffRequest(for: preparation, phoneGrant: current),
              request.direction == .toWatch else { return nil }
        return request
    }

    /// Preliminary admission selects the saved source or a new source. Handoff rechecks the live binding.
    static func admitPhoneHandoff(
        _ request: Controls.HandoffRequest, direction: Controls.Direction, fromWatch: Bool,
        preparation: Controls.Standby, current: Controls.Grant?
    ) -> Controls.HandoffAdmission? {
        guard request.direction == direction,
              let admission = Controls.acceptHandoff(request, preparation: preparation,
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
        _ grant: Controls.Grant?, matchesSource: @autoclosure () -> Bool,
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
        _ next: Controls.Grant, previous: Controls.Grant?, savedReleaseTime: Date?, receivedReleaseTime: Date?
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
        for grant: Controls.Grant, watchReleaseReceivedAt: Date?
    ) -> (id: Controls.Grant.ID, watchReleaseReceivedAt: Date?)? {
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

    static func watchCollectionGrantID(for grant: Controls.Grant) -> Controls.Grant.ID? {
        guard case .phone(let id, .collectingOnWatch) = grant else { return nil }
        return id
    }

    static func blocksConfiguredRadio(_ grant: Controls.Grant?) -> Bool {
        switch grant {
        case nil: return false
        case .watch(_, let phase)?: return !phase.isRetired
        case .phone?: return true
        }
    }

    static func watchGrantID(for grant: Controls.Grant?) -> Controls.Grant.ID? {
        guard case .watch(let id, _)? = grant else { return nil }
        return id
    }

    static func collectingGrantID(onWatch grant: Controls.Grant?) -> Controls.Grant.ID? {
        guard case .watch(let id, .collecting)? = grant else { return nil }
        return id
    }

    /// Only a Return with no saved release data still needs native teardown evidence.
    static func pendingWatchReturnID(for grant: Controls.Grant?) -> Controls.Grant.ID? {
        guard case .watch(let id, .returning(nil))? = grant else { return nil }
        return id
    }

    static func hasReadyStandby(_ standby: Controls.Standby?, for id: Controls.Grant.ID) -> Bool {
        standby?.id == id.standby && standby?.state == .ready
    }

    static func watchRun(for grant: Controls.Grant) -> (generation: UUID, collecting: Bool)? {
        guard let id = watchGrantID(for: grant) else { return nil }
        return (generation: id.generation, collecting: collectingGrantID(onWatch: grant) != nil)
    }

    static func standbyRetiredByRevocation(_ standby: Controls.Standby?, for id: Controls.Grant.ID) -> Controls.Standby? {
        guard standby?.id == id.standby, standby?.state != .removed else { return nil }
        return .init(id: id.standby, state: .removed)
    }

    @MainActor static func requestHandoffFromWatch(
        standby: Controls.Standby?, watchGrant: Controls.Grant?, canExchange: Bool, needsRecovery: Bool,
        readPending: () -> Controls.HandoffRequest?, setPending: (Controls.HandoffRequest?) -> Void,
        exchange: (Controls.HandoffRequest) async throws -> (echoed: Controls.HandoffRequest?, block: Controls.HandoffBlock?)
    ) async throws {
        guard canExchange, !needsRecovery,
              let request = Controls.handoffRequest(for: standby, watchGrant: watchGrant, pending: readPending()) else {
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
        _ id: Controls.Grant.ID, standby: Controls.Standby?, current: Controls.Grant?, canReceiveReady: Bool,
        prepareAdapter: () -> Bool
    ) -> Controls.Receipt? {
        guard let receipt = Controls.readyReceipt(for: id, savedStandby: standby, current: current, canPrepare: canReceiveReady),
              prepareAdapter() else { return nil }
        return receipt
    }

    /// Preparing the adapter has no radio effects. Commit the proposed grant before attaching and starting it.
    @MainActor static func receiveStart(
        _ id: Controls.Grant.ID, release: Controls.Receipt?, standby: Controls.Standby?, current: Controls.Grant?,
        canReceiveStart: Bool, radioIsLive: Bool, prepareAdapter: (Data) -> (attach: () -> Void, start: () -> Void)?,
        save: (Controls.Grant) -> Bool, refreshSettings: () -> Void
    ) -> Controls.Receipt? {
        guard let proposal = Controls.adoptGrant(id, release: release, savedStandby: standby, current: current,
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

    static func stalledReconnectDeadline(isReconnecting: Bool, lastFreshReading: DirectWatchBgReading?,
                                         attemptedForReadingID: String?) -> Date? {
        guard isReconnecting, let lastFreshReading, !lastFreshReading.isWatchBackfill,
              lastFreshReading.id != attemptedForReadingID,
              let collectedAt = lastFreshReading.watchCollectedAt else { return nil }
        return collectedAt.addingTimeInterval(5 * 60)
    }

    static func pendingSyncBatch(
        _ newestFirst: [DirectWatchBgReading], pendingIDs: Set<String>, deferredIDs: Set<String>,
        preferredSensorID: String?, now: Date
    ) -> ArraySlice<DirectWatchBgReading> {
        let eligible = newestFirst.filter { pendingIDs.contains($0.id) && !deferredIDs.contains($0.id) }
        let latestMeasurement = now.addingTimeInterval(60)
        let preferred = preferredSensorID.map { sensorID in
            eligible.filter { $0.physicalSensorSessionId == sensorID && $0.timeStamp <= latestMeasurement }
        } ?? []
        let candidates = preferred.isEmpty ? eligible : preferred
        let oldest = candidates.suffix(ConstantsDirectWatch.maximumSyncBatchReadings)
        // In an automatic handoff the newest live one always goes along. Otherwise a recovered one that arrives before it could
        // take its place, and the iPhone would miss a low.
        guard let live = candidates.first(where: { !$0.isWatchBackfill && $0.timeStamp <= latestMeasurement }), live.isAutomatic == true,
              !oldest.contains(where: { $0.id == live.id }) else { return oldest }
        return [live] + oldest.dropFirst()
    }

    @MainActor static func resetWatchConnection(
        _ id: Controls.Grant.ID, current: () -> Controls.Grant?, hasCurrentRadio: () -> Bool,
        prepare: () async -> Bool, startDiscovery: () -> Bool
    ) async -> Bool {
        guard collectingGrantID(onWatch: current()) == id, hasCurrentRadio(),
              await prepare(), collectingGrantID(onWatch: current()) == id, hasCurrentRadio() else { return false }
        return startDiscovery()
    }

    /// `isCurrent` matches the saved grant and the captured live radio's identity across suspension.
    @MainActor static func releaseWatch(
        _ id: Controls.Grant.ID, current: Controls.Grant?, storageFailed: Bool, isCurrent: (Controls.Grant) -> Bool,
        save: (Controls.Grant) -> Bool, release: () async -> Data?, detach: () -> Void
    ) async -> Controls.Receipt? {
        guard !storageFailed, let current, let fence = Controls.fenceSource(id, onWatch: current) else { return nil }
        switch fence {
        case .watch(_, .returning(let saved?)), .watch(_, .returned(let saved)):
            return .released(id, by: .watch, resumeData: saved)
        default: break
        }
        guard isCurrent(current), save(fence), isCurrent(fence),
              let data = await release(), isCurrent(fence) else { return nil }
        let receipt = Controls.Receipt.released(id, by: .watch, resumeData: data)
        guard let released = Controls.acceptRelease(receipt, onWatch: fence), save(released) else { return nil }
        detach()
        return receipt
    }

    static func receiveReturnConfirmation(
        _ receipt: Controls.Receipt, current: Controls.Grant, save: (Controls.Grant) -> Bool
    ) -> Controls.Receipt? {
        guard let confirmed = Controls.confirmReceipt(receipt, onWatch: current) else { return nil }
        if case .watch(_, .returned) = current { return receipt }
        return save(confirmed) ? receipt : nil
    }

    /// The owner serializes revocation and saves the exact revoked grant and matching live Standby retirement together.
    /// It stops only the captured matching radio, including on save failure.
    @MainActor static func receiveRevocation(
        _ id: Controls.Grant.ID, standby: Controls.Standby?, current: Controls.Grant?,
        save: (Controls.Grant) -> Bool, stopMatchingRadio: () async -> Void
    ) async -> Controls.Receipt? {
        guard let revoked = Controls.revokeGrant(id, savedStandby: standby, current: current) else { return nil }
        let saved = save(revoked)
        if watchGrantID(for: current) == id { await stopMatchingRadio() }
        return saved ? .revoked(id) : nil
    }

    /// Called after successful ordinary NFC recovery. The in-memory fence survives a failed first write.
    static func recordRecovery(
        _ current: Controls.Grant, fenceRecovery: (Controls.Grant.ID) -> Void, saveGrant: (Controls.Grant) throws -> Void
    ) throws {
        guard case .phone(_, let phase) = current, phase != .revoking,
              let retired = Controls.revokeGrant(current, recoverySucceeded: true), case .phone(let id, _) = retired else { return }
        fenceRecovery(id)
        try saveGrant(retired)
    }

    static func pendingRevocationID(
        for grant: Controls.Grant, requiredID: Controls.Grant.ID?, recoveredID: Controls.Grant.ID?
    ) -> Controls.Grant.ID? {
        guard case .phone(let id, let phase) = grant, requiredID == nil || requiredID == id,
              phase == .revoking || recoveredID == id else { return nil }
        return id
    }

    /// The owner serializes each retry, checks reachability, and compares selection and the persisted grant.
    /// Returns the grant ID only after saving the confirmed revocation.
    @MainActor static func retryRevocation(
        _ current: Controls.Grant, recoveredID: Controls.Grant.ID?, canExchange: Bool, isCurrent: (Controls.Grant) -> Bool,
        readStandby: () -> Controls.Standby?, saveStandby: (Controls.Standby) throws -> Void,
        saveGrant: (Controls.Grant) throws -> Void, exchange: (Controls.Grant.ID) async throws -> Controls.Receipt?
    ) async throws -> Controls.Grant.ID? {
        guard case .phone(let id, let phase) = current else { return nil }
        var pending = current
        if recoveredID == id, phase != .revoking, let retired = Controls.revokeGrant(current, recoverySucceeded: true) {
            try saveGrant(retired)
            pending = retired
        }
        guard case .phone(_, .revoking) = pending, canExchange, isCurrent(pending) else { return nil }
        guard let receipt = try await exchange(id), isCurrent(pending),
              let revoked = Controls.confirmReceipt(receipt, for: pending) else { throw HandoffError.unconfirmed }
        if let standby = standbyRetiredByRevocation(readStandby(), for: id) {
            try saveStandby(standby)
        }
        guard isCurrent(pending) else { throw HandoffError.unconfirmed }
        try saveGrant(revoked)
        return id
    }

    @MainActor private static func handoffToWatch(
        _ id: Controls.Grant.ID, fenced: Controls.Grant, effects: PhoneHandoffEffects
    ) async throws {
        var offered = fenced
        if case .phone(_, .releasingPhone) = fenced {
            guard effects.isCurrent(fenced), let ready = try await effects.requestReady(id), ready == .ready(id),
                  effects.isCurrent(fenced) else { throw HandoffError.unconfirmed }
            let data = try await effects.releasePhone(id) { effects.isCurrent(fenced) }
            guard effects.isCurrent(fenced),
                  let released = Controls.acceptRelease(.released(id, by: .phone, resumeData: data), for: fenced, ready: ready),
                  let issued = Controls.issueGrant(released) else { throw HandoffError.unconfirmed }
            try effects.saveGrant(issued)
            offered = issued
        }
        guard case .phone(_, .offeringGrant(let data)) = offered, effects.isCurrent(offered),
              let receipt = try await effects.sendStart(id, data), effects.isCurrent(offered),
              let started = Controls.confirmReceipt(receipt, for: offered) else { throw HandoffError.unconfirmed }
        try effects.saveGrant(started)
    }

    @MainActor private static func returnToPhone(
        _ id: Controls.Grant.ID, fenced: Controls.Grant, effects: PhoneHandoffEffects
    ) async throws -> Controls.Grant {
        var adopting = fenced
        if case .phone(_, .releasingWatch) = fenced {
            guard effects.isCurrent(fenced), let receipt = try await effects.requestRelease(id), effects.isCurrent(fenced),
                  let released = Controls.acceptRelease(receipt, for: fenced) else { throw HandoffError.unconfirmed }
            try effects.saveGrant(released)
            adopting = released
        }
        guard case .phone(_, .adoptingOnPhone(let data)) = adopting, effects.isCurrent(adopting),
              effects.resumePhone(id, data), effects.isCurrent(adopting),
              let returned = Controls.adoptGrant(adopting, restoredPhoneLinkFor: id) else { throw HandoffError.unconfirmed }
        try effects.saveGrant(returned)
        return returned
    }

    @MainActor private static func confirmPhoneReturn(
        _ current: Controls.Grant, effects: PhoneHandoffEffects
    ) async throws -> Controls.Grant {
        guard case .phone(let id, .returned(let confirmed)) = current, effects.isCurrent(current) else { throw HandoffError.unconfirmed }
        guard let reply = try await effects.confirmReturn(id), effects.isCurrent(current),
              let acknowledged = Controls.confirmReceipt(reply, for: current) else { throw HandoffError.unconfirmed }
        if !confirmed { try effects.saveGrant(acknowledged) }
        return acknowledged
    }
}

extension DirectWatchSingleLinkPolicy {
    /// Only the selected Watch and the active sensor can publish a ready standby connection.
    static func confirmedStandby(
        _ standby: Controls.Standby?, phoneGrant: Controls.Grant?, activeSensorID: String?, selectedWatchID: String?
    ) -> Controls.Standby? {
        guard let standby, standby.state == .ready,
              standby.id.binding.sensorSessionID == activeSensorID,
              standby.id.binding.watchID == selectedWatchID else { return nil }
        if case .phone(let id, let phase)? = phoneGrant, id.standby == standby.id,
           phase == .revoking || phase == .revoked { return nil }
        return standby
    }

    enum PhonePhaseStatus: String {
        case noConnection, preparingStandby, standby, suspended, handoffPending, collecting
        case returning, returnConfirmationPending, returned, revoking
    }

    struct PhoneStatus {
        let phase: PhonePhaseStatus
        let isPrepared: Bool
        let canPrepare: Bool
        let canRemove: Bool
        let handoff: Controls.HandoffAvailability
    }

    static func phoneStatus(
        selectedBinding: Controls.Binding?, standby: Controls.Standby?, phoneGrant: Controls.Grant?,
        canPrepareBinding: Bool, isBusy: Bool, matchesSavedDevice: Bool = false
    ) -> PhoneStatus {
        let selected = standby?.id.binding == selectedBinding ? standby : nil
        let ready = selected?.state == .ready ? selected : nil
        let suspended = selected == nil && matchesSavedDevice && standby?.state == .ready
        let saved: (id: Controls.Grant.ID, phase: Controls.Grant.PhonePhase)?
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
            if suspended { phase = .suspended }
            else if ready != nil { phase = .standby }
            else if selected?.state == .pending { phase = .preparingStandby }
            else { phase = .noConnection }
        }
        let canPrepare = !suspended && selectedBinding != nil && ready == nil && canPrepareBinding && !isBusy
            && (phoneGrant == nil || saved?.phase.isRetired == true)
        let removal = suspended ? standby : ready
        let removalBinding = suspended ? standby?.id.binding : selectedBinding
        let canRemove = !isBusy
            && Controls.standbyToRemove(removal, selectedBinding: removalBinding, phoneGrant: phoneGrant) != nil
        let handoff = Controls.handoffAvailability(
            for: selectedBinding, preparation: ready, phoneGrant: phoneGrant, isBusy: isBusy
        )
        return PhoneStatus(
            phase: phase, isPrepared: ready != nil || suspended, canPrepare: canPrepare, canRemove: canRemove, handoff: handoff
        )
    }

    struct WatchStatus {
        let showsSingleLinkControls: Bool
        let isInStandby: Bool
        let needsRecovery: Bool
        let canCollect: Bool
        let canReset: Bool
        let handoff: Controls.HandoffAvailability
        let handoffRequest: Controls.HandoffRequest?
    }

    /// A saved Watch-side record alone does not make the tab available. The phone must
    /// confirm the matching setup, or the Watch must still own that connection.
    static func showsWatchConnection(
        standby: Controls.Standby?, watchGrant: Controls.Grant?, confirmedStandbyGeneration: UUID?
    ) -> Bool {
        guard let standby, standby.state == .ready else { return false }
        if case .watch(let id, let phase)? = watchGrant, id.standby == standby.id, !phase.isRetired { return true }
        return standby.id.generation == confirmedStandbyGeneration
    }

    /// The owner supplies radio presence and the device ID of the adapter-resolved configuration.
    /// A disconnected matching radio still counts as present.
    static func watchStatus(
        standby: Controls.Standby?, watchGrant: Controls.Grant?, pending: Controls.HandoffRequest?,
        hasCompetingConfiguredBinding: Bool, hasConfiguration: Bool, configuredDeviceID: String?,
        hasMatchingRadio: Bool, canRetryColdReturn: Bool, storageFailed: Bool, confirmedStandbyGeneration: UUID? = nil
    ) -> WatchStatus {
        let showsSingleLinkControls = !hasCompetingConfiguredBinding && showsWatchConnection(
            standby: standby, watchGrant: watchGrant, confirmedStandbyGeneration: confirmedStandbyGeneration
        )
        let hasNoActiveGrant = !blocksConfiguredRadio(watchGrant)
        let collectionAllowed = hasConfiguration && hasMatchingRadio
            && Controls.canCollect(grant: watchGrant, forDeviceID: configuredDeviceID)
        let isInStandby = showsSingleLinkControls && !hasConfiguration && hasNoActiveGrant
        let request = showsSingleLinkControls
            ? Controls.handoffRequest(for: standby, watchGrant: watchGrant, pending: pending) : nil
        let canRetryReturn = pendingWatchReturnID(for: watchGrant) != nil
            && canRetryColdReturn && !storageFailed && request?.direction == .toPhone
        let needsRecovery = Controls.needsRecovery(watchGrant: watchGrant, hasMatchingRadio: hasMatchingRadio) && !canRetryReturn
        let handoff = Controls.handoffAvailability(
            watchGrant: watchGrant, hasPendingRequest: pending != nil && request == pending, needsRecovery: needsRecovery
        )
        let handoffEnabled = handoff.enabled && request != nil
        return WatchStatus(
            showsSingleLinkControls: showsSingleLinkControls,
            isInStandby: isInStandby,
            needsRecovery: needsRecovery, canCollect: collectionAllowed && !storageFailed,
            canReset: Controls.canReset(collectionAllowed: collectionAllowed, storageFailed: storageFailed),
            handoff: Controls.HandoffAvailability(isRetry: handoff.isRetry, enabled: handoffEnabled),
            handoffRequest: handoffEnabled ? request : nil
        )
    }
}
