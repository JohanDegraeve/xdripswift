/// Phone and Watch actions for Dexcom dual-link collection.
enum DirectWatchDualLinkPolicy {
    typealias PhoneControlState = (binding: DirectWatchConnectionIdentity?, control: DirectWatchCollectionControl?, clock: Double)

    enum PhoneSetupPublication {
        case refresh(DirectWatchPolicyControls.SetupChange)
        case publish(configuration: DirectWatchConfiguration?, isConfigured: Bool, advanceAvailabilityRevision: Bool)
    }

    struct WatchSetupState {
        let configuration: DirectWatchConfiguration?
        let revision: Double
        let isConfigured: Bool
        let binding: DirectWatchConnectionIdentity?
        let control: DirectWatchCollectionControl?
        let storageFailed: Bool
    }

    struct WatchSetupChange {
        let configuration: DirectWatchConfiguration?
        let revision: Double
        let isConfigured: Bool
        let connectionChanged: Bool
        let sensorChanged: Bool
        let restartBluetooth: Bool
        let updatePairingCode: Bool
        let acceptedControl: DirectWatchCollectionControl?
    }

    // MARK: - Phone setup and collection control

    /// The caller validates setup inputs and runs this action synchronously on the serialized settings owner.
    /// `saveSetup` writes the setup, revision, and requested cleanup. This action handles the initial Resume.
    /// The owner publishes the setup change afterward.
    /// Returns true when the slot is accepted and the setup writer has run. Resume may be skipped or rejected.
    static func addConnection(
        _ configuration: DirectWatchConfiguration,
        replacing previous: DirectWatchConfiguration?,
        phoneSlot: UInt8,
        saveSetup: (DirectWatchPolicyControls.SetupChange) -> Void,
        readControlState: () -> PhoneControlState,
        saveAcceptedControl: (DirectWatchCollectionControl) -> Bool
    ) -> Bool {
        guard let change = DirectWatchPolicyControls.bind(
            to: configuration, replacing: previous, allowedBy: { $0.slot != phoneSlot }
        ) else { return false }
        saveSetup(change)
        if change.initializeResumed {
            setWatchPausedFromPhone(false, state: readControlState(), saveAcceptedControl: saveAcceptedControl)
        }
        return true
    }

    static func removeConnection(
        _ previous: DirectWatchConfiguration?, saveSetup: (DirectWatchPolicyControls.SetupChange) -> Void
    ) {
        saveSetup(DirectWatchPolicyControls.unbind(from: previous))
    }

    /// The owner resolves availability and the refreshed setup. A refresh is saved and published on the next send.
    /// A sensor or metadata refresh keeps the saved binding, so it leaves the existing Pause/Resume choice in place.
    static func phoneSetupPublication(
        saved: DirectWatchConfiguration?, refreshed: DirectWatchConfiguration?,
        previousUnavailableReason: String?, unavailableReason: String?
    ) -> PhoneSetupPublication {
        let result = DirectWatchPolicyControls.setupToPublish(
            saved: saved, refreshed: refreshed, previousUnavailableReason: previousUnavailableReason,
            unavailableReason: unavailableReason
        )
        if result.saveRefresh, let saved, let configuration = result.configuration {
            return .refresh(DirectWatchPolicyControls.update(from: saved, to: configuration))
        }
        return .publish(configuration: result.configuration, isConfigured: saved != nil,
                        advanceAvailabilityRevision: result.advanceAvailabilityRevision)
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
    static func setWatchPaused(
        _ paused: Bool, state: WatchSetupState, currentlyPaused: Bool,
        applyControl: (DirectWatchCollectionControl) -> Bool
    ) -> Bool {
        guard state.isConfigured, !state.storageFailed,
              let control = makeControl(paused, binding: state.binding, currentlyPaused: currentlyPaused,
                                        previousRevision: state.control?.revision ?? 0) else { return false }
        return applyControl(control)
    }

    /// The returned ID can be recorded as published only after the standalone control has been applied.
    static func receiveWatchControl(
        _ candidate: DirectWatchCollectionControl?, state: WatchSetupState,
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
    static func receiveWatchSetup(
        enabled: Bool?, configuration: () -> DirectWatchConfiguration?, configured: Bool?, revision: Double?,
        control: DirectWatchCollectionControl?, state: WatchSetupState,
        beginValidatedSetup: () -> Void, finishValidatedSetup: () -> Void,
        applyControl: (DirectWatchCollectionControl) -> Bool, finishUnchangedSetup: (String?) -> Void,
        applyChangedSetup: (WatchSetupChange) -> Bool
    ) -> Bool {
        guard let revision, DirectWatchPolicyControls.canApplyRevision(revision, current: state.revision) else { return false }
        let next = enabled == false ? nil : configuration()
        guard enabled == false || next?.isValid() == true, !state.storageFailed else { return false }
        defer { finishValidatedSetup() }
        beginValidatedSetup()

        let isConfigured = configured ?? (next != nil)
        guard state.configuration != next || state.revision != revision || state.isConfigured != isConfigured else {
            let appliedID = receiveWatchControl(control, state: state, applyControl: applyControl)
            finishUnchangedSetup(appliedID)
            return true
        }
        let comparison = DirectWatchPolicyControls.compareSetup(
            cachedBinding: state.binding, currentSensorStart: state.configuration?.sensorStartDate, incoming: next
        )
        let pairingCodeChanged = state.configuration?.transmitterFamily == .g7
            && state.configuration?.transmitterID == next?.transmitterID
            && state.configuration?.slot == next?.slot
            && state.configuration?.pairingCode != next?.pairingCode
        return applyChangedSetup(WatchSetupChange(
            configuration: next, revision: revision, isConfigured: isConfigured,
            connectionChanged: comparison.connectionChanged, sensorChanged: comparison.sensorChanged,
            restartBluetooth: DirectWatchCollectionPolicy.requiresBluetoothRestart(previous: state.configuration, next: next),
            updatePairingCode: pairingCodeChanged,
            acceptedControl: DirectWatchPolicyControls.acceptSetupControl(
                control, previous: state.control, incoming: next, cachedBinding: state.binding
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
