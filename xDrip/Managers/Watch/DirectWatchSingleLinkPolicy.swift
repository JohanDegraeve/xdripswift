import Foundation

/// Staged single-link operations for the existing phone and Watch owners.
enum DirectWatchSingleLinkPolicy {
    enum StandbyAction { case prepare, remove }
    enum StandbyError: Error { case unavailable, unconfirmed }

    /// The phone owner supplies reachability and serializes Standby updates across the exchange.
    /// A true result means the final state was saved and the owner can publish it.
    @MainActor static func updateWatchStandby(
        _ action: StandbyAction, candidate: DirectWatchPolicyControls.Standby.ID?,
        current: DirectWatchPolicyControls.Standby?, canExchange: Bool,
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
                candidate, reusing: current, allowedBy: { $0 == binding }
            ) else { throw StandbyError.unavailable }
            if accepted.state == .ready { return false }
            if current?.id != accepted.id || current?.state != accepted.state { try save(accepted) }
            preparation = accepted
        case .remove:
            guard let current, DirectWatchPolicyControls.standbyToRemove(
                current, selectedBinding: binding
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
                receipt, for: preparation, selectedBinding: afterReply.binding
            )
        }
        guard let confirmed else { throw StandbyError.unconfirmed }
        try save(confirmed)
        return true
    }

    /// The Watch owner supplies its persisted live or removed Standby and saves replacements atomically.
    static func receiveStandby(
        _ action: StandbyAction, id: DirectWatchPolicyControls.Standby.ID, current: DirectWatchPolicyControls.Standby?,
        hasCompetingSetup: Bool, storageFailed: Bool,
        save: (DirectWatchPolicyControls.Standby) -> Bool
    ) -> DirectWatchPolicyControls.Receipt? {
        let accepted: DirectWatchPolicyControls.Standby?
        switch action {
        case .prepare:
            accepted = DirectWatchPolicyControls.acceptStandby(
                id, current: current, hasCompetingSetup: hasCompetingSetup, storageFailed: storageFailed
            )
        case .remove:
            accepted = DirectWatchPolicyControls.removeStandby(id, current: current, storageFailed: storageFailed)
        }
        guard let accepted else { return nil }
        let alreadySaved = current?.id == accepted.id && current?.state == accepted.state
        guard alreadySaved || save(accepted) else { return nil }
        return action == .prepare ? .standbySaved(accepted.id) : .standbyRemoved(accepted.id)
    }

    typealias Purple = DirectWatchPolicyControls

    enum PhonePhaseStatus {
        case noConnection, preparingStandby, standby
    }

    struct PhoneStatus {
        let phase: PhonePhaseStatus
        let isPrepared: Bool
        let canPrepare: Bool
        let canRemove: Bool
    }

    static func phoneStatus(
        selectedBinding: Purple.Binding?, standby: Purple.Standby?,
        canPrepareBinding: Bool, isBusy: Bool
    ) -> PhoneStatus {
        let selected = standby?.id.binding == selectedBinding ? standby : nil
        let ready = selected?.state == .ready ? selected : nil
        let phase: PhonePhaseStatus
        if ready != nil { phase = .standby }
        else if selected?.state == .pending { phase = .preparingStandby }
        else { phase = .noConnection }
        return PhoneStatus(
            phase: phase, isPrepared: ready != nil,
            canPrepare: selectedBinding != nil && ready == nil && canPrepareBinding && !isBusy,
            canRemove: !isBusy && Purple.standbyToRemove(ready, selectedBinding: selectedBinding) != nil
        )
    }
}
