import Foundation

/// Direct to Watch link policy actions.
enum DirectWatchPolicyControls {
    // MARK: - Binding and setup

    typealias SetupChange = (
        configuration: DirectWatchConfiguration?, clearTelemetry: Bool,
        clearTestingOverrides: Bool, initializeResumed: Bool
    )

    static func bind<Candidate>(to candidate: Candidate, allowedBy canBind: (Candidate) -> Bool) -> Candidate? {
        canBind(candidate) ? candidate : nil
    }

    static func bind(
        to configuration: DirectWatchConfiguration, replacing previous: DirectWatchConfiguration?,
        allowedBy canBind: (DirectWatchConfiguration) -> Bool
    ) -> SetupChange? {
        guard let accepted = bind(to: configuration, allowedBy: canBind) else { return nil }
        return phoneSetupChange(from: previous, to: accepted)
    }

    static func update(from previous: DirectWatchConfiguration, to configuration: DirectWatchConfiguration) -> SetupChange {
        phoneSetupChange(from: previous, to: configuration)
    }

    static func unbind(from previous: DirectWatchConfiguration?) -> SetupChange {
        phoneSetupChange(from: previous, to: nil)
    }

    /// WatchManager resolves availability and refreshes the saved setup. When saveRefresh is true,
    /// the publisher saves the returned configuration and returns before publishing availability.
    static func setupToPublish(
        saved: DirectWatchConfiguration?, refreshed: DirectWatchConfiguration?,
        previousUnavailableReason: String?, unavailableReason: String?
    ) -> (configuration: DirectWatchConfiguration?, saveRefresh: Bool, advanceAvailabilityRevision: Bool) {
        let configuration = saved != nil && unavailableReason == nil ? refreshed : nil
        if let configuration, configuration != saved {
            return (configuration, saveRefresh: true, advanceAvailabilityRevision: false)
        }
        return (configuration, saveRefresh: false,
                advanceAvailabilityRevision: previousUnavailableReason != unavailableReason)
    }

    /// The current sensor start comes from the effective setup, which can be absent during suspension.
    static func compareSetup(
        cachedBinding: DirectWatchConnectionIdentity?, currentSensorStart: Date?, incoming: DirectWatchConfiguration?
    ) -> (connectionChanged: Bool, sensorChanged: Bool) {
        guard let incoming else { return (connectionChanged: false, sensorChanged: false) }
        return (connectionChanged: incoming.connectionIdentity != cachedBinding,
                sensorChanged: incoming.sensorStartDate != currentSensorStart)
    }

    static func canApplyRevision(_ revision: Double, current: Double) -> Bool {
        revision.isFinite && revision >= current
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

    /// Only the changed-setup path uses this action. It can accept a matching control on an unconfigured result.
    static func acceptSetupControl(
        _ candidate: DirectWatchCollectionControl?, previous: DirectWatchCollectionControl?,
        incoming: DirectWatchConfiguration?, cachedBinding: DirectWatchConnectionIdentity?
    ) -> DirectWatchCollectionControl? {
        acceptControl(candidate, previous: previous, binding: incoming?.connectionIdentity ?? cachedBinding)
    }

    /// DirectWatchSettings owns persistence, revision updates, and notifications.
    private static func phoneSetupChange(from previous: DirectWatchConfiguration?, to next: DirectWatchConfiguration?) -> SetupChange {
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
}
