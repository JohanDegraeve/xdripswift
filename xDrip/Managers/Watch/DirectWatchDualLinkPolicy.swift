//
//  DirectWatchDualLinkPolicy.swift
//  xdripswift
//
//  Created by Reinier Nederstigt on 5/12/26.
//  Copyright © 2026 Johan Degraeve. All rights reserved.
//

// Applies shared setup and pause controls to independent Dexcom iPhone and Watch collectors.

/// Phone and Watch actions for dual-link collection.
enum DirectWatchDualLinkPolicy {
    typealias PhoneControlState = (binding: DirectWatchConnectionIdentity?, control: DirectWatchCollectionControl?, clock: Double)

    enum PhoneSetupPublication<Setup: DirectWatchSetup> {
        case refresh(DirectWatchPolicyControls.SetupChange<Setup>)
        case publish(configuration: Setup?, isConfigured: Bool, advanceAvailabilityRevision: Bool)
    }

    struct WatchSetupState<Setup: DirectWatchSetup> {
        let configuration: Setup?
        let revision: Double
        let isConfigured: Bool
        let binding: DirectWatchConnectionIdentity?
        let control: DirectWatchCollectionControl?
        let storageFailed: Bool
    }

    struct WatchSetupChange<Setup: DirectWatchSetup> {
        let configuration: Setup?
        let revision: Double
        let isConfigured: Bool
        let connectionChanged: Bool
        let sensorChanged: Bool
        let restartBluetooth: Bool
        let credentialsChanged: Bool
        let acceptedControl: DirectWatchCollectionControl?
    }

    // MARK: - Phone setup and collection control

    /// The caller validates setup inputs and runs this action synchronously on the serialized settings owner.
    /// `saveSetup` writes the setup, revision, and requested cleanup. This action handles the initial Resume.
    /// The owner publishes the setup change afterward.
    /// Returns true when setup is accepted and the setup writer has run. Resume may be skipped or rejected.
    static func addConnection<Setup: DirectWatchSetup>(
        _ configuration: Setup,
        replacing previous: Setup?,
        canBind: Bool,
        saveSetup: (DirectWatchPolicyControls.SetupChange<Setup>) -> Void,
        readControlState: () -> PhoneControlState,
        saveAcceptedControl: (DirectWatchCollectionControl) -> Bool
    ) -> Bool {
        guard let change = DirectWatchPolicyControls.bind(
            to: configuration, replacing: previous, allowedBy: { _ in canBind }
        ) else { return false }
        saveSetup(change)
        if change.initializeResumed {
            setWatchPausedFromPhone(false, state: readControlState(), saveAcceptedControl: saveAcceptedControl)
        }
        return true
    }

    static func removeConnection<Setup: DirectWatchSetup>(
        _ previous: Setup?, saveSetup: (DirectWatchPolicyControls.SetupChange<Setup>) -> Void
    ) {
        saveSetup(DirectWatchPolicyControls.unbind(from: previous))
    }

    /// The owner resolves availability and the refreshed setup. A refresh is saved and published on the next send.
    /// A sensor or metadata refresh keeps the saved binding, so it leaves the existing Pause/Resume choice in place.
    static func phoneSetupPublication<Setup: DirectWatchSetup>(
        saved: Setup?, refreshed: Setup?,
        previousUnavailableReason: String?, unavailableReason: String?
    ) -> PhoneSetupPublication<Setup> {
        let configuration = saved != nil && unavailableReason == nil ? refreshed : nil
        if let configuration, configuration != saved, let saved {
            return .refresh(DirectWatchPolicyControls.update(from: saved, to: configuration))
        }
        return .publish(configuration: configuration, isConfigured: saved != nil,
                        advanceAvailabilityRevision: previousUnavailableReason != unavailableReason)
    }

    static func setWatchPausedFromPhone(
        _ paused: Bool, state: PhoneControlState, saveAcceptedControl: (DirectWatchCollectionControl) -> Bool
    ) {
        let control = makeControl(paused, binding: state.binding, currentlyPaused: nil, previousRevision: state.clock)
        _ = receivePhoneControl(control, state: state, saveAcceptedControl: saveAcceptedControl)
    }

    /// The settings owner persists the choice and clock, clears overrides on Pause, and posts notifications.
    static func receivePhoneControl(
        _ candidate: DirectWatchCollectionControl?, state: PhoneControlState,
        saveAcceptedControl: (DirectWatchCollectionControl) -> Bool
    ) -> Bool {
        guard let accepted = DirectWatchPolicyControls.acceptControl(candidate, previous: state.control, binding: state.binding) else { return false }
        return saveAcceptedControl(accepted)
    }

    // MARK: - Watch setup and collection control

    /// The collector atomically applies the control and run. A true result lets it publish the local choice.
    static func setWatchPaused<Setup: DirectWatchSetup>(
        _ paused: Bool, state: WatchSetupState<Setup>, currentlyPaused: Bool,
        applyControl: (DirectWatchCollectionControl) -> Bool
    ) -> Bool {
        guard state.isConfigured, !state.storageFailed,
              let control = makeControl(paused, binding: state.binding, currentlyPaused: currentlyPaused,
                                        previousRevision: state.control?.revision ?? 0) else { return false }
        return applyControl(control)
    }

    /// The returned ID can be recorded as published only after the standalone control has been applied.
    static func receiveWatchControl<Setup: DirectWatchSetup>(
        _ candidate: DirectWatchCollectionControl?, state: WatchSetupState<Setup>,
        applyControl: (DirectWatchCollectionControl) -> Bool
    ) -> String? {
        guard state.isConfigured,
              let accepted = DirectWatchPolicyControls.acceptControl(candidate, previous: state.control, binding: state.binding),
              applyControl(accepted) else { return nil }
        return accepted.id
    }

    /// Decode the owner's setup only for an accepted revision. An explicit disable carries no active setup.
    /// The owner applies message flags on validation and runs deferred wake and notification maintenance
    /// even when the changed setup fails to save. Its changed-setup operation owns the pre-save radio stop,
    /// atomic setup/control/run write, rollback, and post-save effects.
    static func receiveWatchSetup<Setup: DirectWatchSetup>(
        enabled: Bool?, configuration: () -> Setup?, configured: Bool?, revision: Double?,
        control: DirectWatchCollectionControl?, state: WatchSetupState<Setup>,
        isValid: (Setup) -> Bool,
        setupEffects: (Setup?, Setup?) -> (restartBluetooth: Bool, credentialsChanged: Bool),
        beginValidatedSetup: () -> Void, finishValidatedSetup: () -> Void,
        applyControl: (DirectWatchCollectionControl) -> Bool, finishUnchangedSetup: (String?) -> Void,
        applyChangedSetup: (WatchSetupChange<Setup>) -> Bool
    ) -> Bool {
        guard let revision, revision.isFinite, revision >= state.revision else { return false }
        let next = enabled == false ? nil : configuration()
        guard enabled == false || next.map(isValid) == true, !state.storageFailed else { return false }
        defer { finishValidatedSetup() }
        beginValidatedSetup()

        let isConfigured = configured ?? (next != nil)
        guard state.configuration != next || state.revision != revision || state.isConfigured != isConfigured else {
            let appliedID = receiveWatchControl(control, state: state, applyControl: applyControl)
            finishUnchangedSetup(appliedID)
            return true
        }
        // The effective setup can be absent during suspension.
        let currentSensorStart = state.configuration?.sensorStartDate
        let connectionChanged = next.map { $0.connectionIdentity != state.binding } ?? false
        let sensorChanged = next.map { $0.sensorStartDate != currentSensorStart } ?? false
        let effects = setupEffects(state.configuration, next)
        return applyChangedSetup(WatchSetupChange(
            configuration: next, revision: revision, isConfigured: isConfigured,
            connectionChanged: connectionChanged, sensorChanged: sensorChanged,
            restartBluetooth: effects.restartBluetooth,
            credentialsChanged: effects.credentialsChanged,
            // A changed setup can accept a matching control even when unconfigured.
            acceptedControl: DirectWatchPolicyControls.acceptControl(
                control, previous: state.control, binding: next?.connectionIdentity ?? state.binding
            )
        ))
    }

    private static func makeControl(
        _ paused: Bool, binding: DirectWatchConnectionIdentity?, currentlyPaused: Bool?, previousRevision: Double
    ) -> DirectWatchCollectionControl? {
        if paused {
            return DirectWatchPolicyControls.pause(binding: binding, currentlyPaused: currentlyPaused, previousRevision: previousRevision)
        }
        return DirectWatchPolicyControls.resume(binding: binding, currentlyPaused: currentlyPaused, previousRevision: previousRevision)
    }
}
