import Foundation

/// The shared facts needed to compare and apply a setup.
protocol DirectWatchSetup: Equatable {
    var connectionIdentity: DirectWatchConnectionIdentity { get }
    var sensorStartDate: Date { get }
}

/// Direct to Watch link policy actions.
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
        _ candidate: Standby.ID, reusing current: Standby?, allowedBy canBind: (Binding) -> Bool
    ) -> Standby? {
        guard canBind(candidate.binding) else { return nil }
        if let current, current.state != .removed, current.id.binding == candidate.binding {
            return current
        }
        guard canReplaceStandby(with: candidate, previous: current?.id) else { return nil }
        return Standby(id: candidate, state: .pending)
    }

    /// Save the accepted Standby before acknowledging it. The Watch owner supplies setup and storage facts.
    /// `current` is the Watch's persisted live or removed Standby.
    static func acceptStandby(
        _ id: Standby.ID, current: Standby?, hasCompetingSetup: Bool, storageFailed: Bool
    ) -> Standby? {
        guard !hasCompetingSetup, !storageFailed else { return nil }
        if let current, current.id == id { return current.state == .ready ? current : nil }
        guard canReplaceStandby(with: id, previous: current?.id) else { return nil }
        return Standby(id: id, state: .ready)
    }

    /// The phone keeps its saved preparation until the matching removal reply can be saved.
    static func standbyToRemove(_ current: Standby?, selectedBinding: Binding?) -> Standby.ID? {
        guard let current, current.state == .ready, current.id.binding == selectedBinding else { return nil }
        return current.id
    }

    /// Save the tombstone before replying. An exact retry can acknowledge the same saved removal.
    /// `current` is the Watch's persisted live or removed Standby.
    static func removeStandby(_ id: Standby.ID, current: Standby?, storageFailed: Bool) -> Standby? {
        guard !storageFailed,
              isValidStandbyRevision(id.revision), current == nil || current?.id == id else { return nil }
        if let current, current.state == .removed { return current }
        return Standby(id: id, state: .removed)
    }

    /// The saved Standby acknowledgement prepares the binding.
    static func recordReadiness(_ receipt: Receipt, for current: Standby, selectedBinding: Binding?) -> Standby? {
        guard current.state != .removed, receipt == .standbySaved(current.id),
              current.id.binding == selectedBinding else { return nil }
        return Standby(id: current.id, state: .ready)
    }

    enum Receipt: Equatable {
        case standbySaved(Standby.ID)
        case standbyRemoved(Standby.ID)
    }

    static func confirmReceipt(
        _ receipt: Receipt, for current: Standby, selectedBinding: Binding?
    ) -> Standby? {
        guard current.id.binding == selectedBinding, receipt == .standbyRemoved(current.id) else { return nil }
        switch current.state {
        case .ready: return Standby(id: current.id, state: .removed)
        case .removed: return current
        case .pending: return nil
        }
    }

    // MARK: - Collection permission

    static func canCollect(configured: Bool, available: Bool, paused: Bool) -> Bool {
        configured && available && !paused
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
}
