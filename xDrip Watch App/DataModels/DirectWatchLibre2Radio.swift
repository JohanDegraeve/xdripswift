import CoreBluetooth
import CoreFoundation
import Foundation

/// The legacy restart record stores the native evidence using its existing encoded keys.
struct DirectWatchStoppedPeripheralEvidence: Codable, Equatable {
    fileprivate let service: Data
    fileprivate let unlockCounter: UInt16

    fileprivate var hasValidService: Bool { [2, 4, 16].contains(service.count) }
}

/// Runs the stock transmitter for one saved Watch grant.
@MainActor
final class DirectWatchLibre2Radio: DirectWatchSingleLinkRadio, DirectWatchSingleLinkRadioFactory,
                                  @preconcurrency BluetoothTransmitterDelegate,
                                  @preconcurrency CGMLibre2TransmitterDelegate,
                                  @preconcurrency CGMTransmitterDelegate {
    // Keep the existing filename so saved Watch grants can still resume.
    static let restartRecordFileName = "direct-watch-libre2-restart.json"

    var deviceID: String { profile.binding.deviceID }
    var sensorStartDate: Date { profile.sensorStartDate }
    var physicalSensorSessionId: String { profile.physicalSensorSessionId }
    let uploadServices = DirectWatchLibre2Profile.uploadServices
    var connection: DirectWatchSingleLinkConnection {
        observeConnection()
        return observedConnection
    }
    var onConnectionChange: ((DirectWatchSingleLinkConnection.State) -> Void)?
    var canAdvanceRecovery: (() -> Bool)?
    var onRecoveryReset: ((DirectWatchSingleLinkReset) -> Void)?

    private var observedConnection = DirectWatchSingleLinkConnection(state: .disconnected) {
        didSet { if observedConnection != oldValue { onConnectionChange?(observedConnection.state) } }
    }
    private var isObservingConnection = false
    private var connectionRevision = 0
    private let profile: DirectWatchLibre2Profile
    private let log: @MainActor @Sendable (String) -> Void
    private let onSample: (any DirectWatchSingleLinkRadio, DirectWatchBgReading) -> Void
    private var hasLoggedDecodedCallback = false
    private var transmitter: Libre2WatchTransmitter?
    private var retiringTransmitter: CGMLibre2Transmitter?
    private var releasedPeripheral: (id: UUID, service: CBUUID, evidence: DirectWatchStoppedPeripheralEvidence?)?
    private var bluetoothIsPoweredOn = false
    private var restoresKnownPeripheral = false
    private var isHandlingBluetoothWake = false
    private var freshness: Libre2WatchTransmitter.ReadingFreshness?
    private var discoveryConnectTimeout: DirectWatchTestRequest.DiscoveryConnectTimeout = .standard

    private init(
        profile: DirectWatchLibre2Profile, log: @escaping @MainActor @Sendable (String) -> Void,
        onSample: @escaping (any DirectWatchSingleLinkRadio, DirectWatchBgReading) -> Void
    ) {
        self.profile = profile
        self.log = log
        self.onSample = onSample
    }

    // MARK: - Grant startup

    private static func decodeProfile(_ data: Data, for binding: DirectWatchPolicyControls.Binding) -> DirectWatchLibre2Profile? {
        guard !UserDefaults.standard.suppressUnLockPayLoad else { return nil }
        return DirectWatchLibre2Profile.decode(data, for: binding)
    }

    static func isValidAdoption(_ adoption: Data, for binding: DirectWatchPolicyControls.Binding) -> Bool {
        decodeProfile(adoption, for: binding) != nil
    }

    /// Validates the released profile against the saved Standby binding without provisioning or using Bluetooth.
    static func prepare(
        for binding: DirectWatchPolicyControls.Binding,
        adoption: Data,
        log: @escaping @MainActor @Sendable (String) -> Void,
        onSample: @escaping (any DirectWatchSingleLinkRadio, DirectWatchBgReading) -> Void
    ) -> (any DirectWatchSingleLinkRadio)? {
        guard let profile = decodeProfile(adoption, for: binding) else { return nil }
        return DirectWatchLibre2Radio(profile: profile, log: log, onSample: onSample)
    }

    /// The caller saves the grant before invoking this method. The stock initializer starts its Bluetooth central.
    func start() {
        guard transmitter == nil, retiringTransmitter == nil else { return }
        let defaults = UserDefaults.standard
        defaults.libreSensorUID = profile.sensorUID
        defaults.librePatchInfo = profile.patchInfo
        defaults.libreActiveSensorUnlockCode = profile.unlockCode
        defaults.libreActiveSensorUnlockCount = profile.unlockCounter
        defaults.libre1DerivedAlgorithmParameters = profile.parameters
        recordedFreshReading(at: .now)
        startTransmitter(peripheralID: nil)
    }

    /// Validate the local provisions before opening the stock central, which owns future counter advances.
    func resume(peripheralID: UUID?) -> Bool {
        guard transmitter == nil, retiringTransmitter == nil, Self.provisionedCounter(for: profile) != nil else { return false }
        recordedFreshReading(at: .now)
        startTransmitter(peripheralID: peripheralID)
        return true
    }

    nonisolated private static func provisionedCounter(for profile: DirectWatchLibre2Profile) -> UInt16? {
        let defaults = UserDefaults.standard
        let encoder = JSONEncoder()
        encoder.outputFormatting = .sortedKeys
        guard defaults.libreSensorUID == profile.sensorUID, defaults.librePatchInfo == profile.patchInfo,
              let code = provisionedNumber(.libreActiveSensorUnlockCode, in: defaults),
              UInt32(exactly: code) == profile.unlockCode,
              let value = provisionedNumber(.libreActiveSensorUnlockCount, in: defaults),
              let counter = UInt16(exactly: value), profile.acceptsUnlockCounter(counter),
              let stored = defaults.libre1DerivedAlgorithmParameters,
              let expected = try? encoder.encode(profile.parameters),
              (try? encoder.encode(stored)) == expected else { return nil }
        return counter
    }

    nonisolated private static func provisionedNumber(_ key: UserDefaults.Key, in defaults: UserDefaults) -> Double? {
        guard let number = defaults.object(forKey: key.rawValue) as? NSNumber,
              CFGetTypeID(number) != CFBooleanGetTypeID() else { return nil }
        return number.doubleValue
    }

    private func startTransmitter(peripheralID: UUID?, reset: DirectWatchSingleLinkReset = .manual) {
        restoresKnownPeripheral = peripheralID != nil
        hasLoggedDecodedCallback = false
        transmitter = Libre2WatchTransmitter(
            peripheralID: peripheralID, profile: profile, radio: self, log: log,
            freshness: freshness, reset: reset,
            discoveryConnectTimeout: discoveryConnectTimeout
        )
    }

    func setDiscoveryConnectTimeout(_ timeout: DirectWatchTestRequest.DiscoveryConnectTimeout) {
        discoveryConnectTimeout = timeout
        guard let transmitter else { return }
        transmitter.runOnCentralQueue { transmitter.setDiscoveryConnectTimeout(timeout) }
    }

    func recordedFreshReading(at instant: ContinuousClock.Instant) {
        let freshness = Libre2WatchTransmitter.ReadingFreshness(
            deadline: instant + DirectWatchSingleLinkPolicy.knownReconnectWithoutSavedReadingLimit
        )
        self.freshness = freshness
        guard let transmitter else { return }
        transmitter.runOnCentralQueue { transmitter.recordFreshness(freshness) }
    }

    /// Capture the sample's transmitter now and deliver its address only while that same source is live.
    func readCurrentPeripheralID(_ receive: @escaping @MainActor (UUID) -> Void) {
        guard let transmitter else { return }
        transmitter.runOnCentralQueue { [weak self, weak transmitter] in
            guard let transmitter, transmitter.getConnectionStatus() == .connected,
                  let id = transmitter.peripheralID else { return }
            DispatchQueue.main.async { [weak self, weak transmitter] in
                guard let transmitter, self?.transmitter === transmitter else { return }
                receive(id)
            }
        }
    }

    // MARK: - Wake and recovery

    func recheckRecovery(afterRejectedReset reset: DirectWatchSingleLinkReset) {
        guard let transmitter else { return }
        checkRecovery(from: transmitter, excluding: reset)
    }

    fileprivate func checkRecovery(
        from source: Libre2WatchTransmitter, requesting reset: DirectWatchSingleLinkReset? = nil,
        excluding rejected: DirectWatchSingleLinkReset? = nil
    ) {
        guard transmitter === source, canAdvanceRecovery?() == true else { return }
        if let reset {
            onRecoveryReset?(reset)
        } else {
            source.runOnCentralQueue { [weak source] in source?.advanceRecovery(excluding: rejected) }
            observeConnection()
        }
    }

    func handleBluetoothWake(isCurrent: () -> Bool, log: (String) -> Void) async {
        guard isCurrent() else { return }
        weak var wakeTransmitter = transmitter
        guard bluetoothIsPoweredOn, wakeTransmitter != nil else {
            log("Libre 2 Bluetooth wake: radio unavailable")
            return
        }
        guard !isHandlingBluetoothWake else {
            log("Libre 2 Bluetooth wake: recovery already in progress")
            return
        }
        isHandlingBluetoothWake = true
        defer { isHandlingBluetoothWake = false }

        func currentTransmitter() -> Libre2WatchTransmitter? {
            guard isCurrent(), bluetoothIsPoweredOn, let wakeTransmitter, transmitter === wakeTransmitter else { return nil }
            return wakeTransmitter
        }
        // Authorize each central-queue turn on main and recheck the grant and radio after suspension.
        func inspect<Result: Sendable>(_ action: @escaping @Sendable (Libre2WatchTransmitter) -> Result) async -> Result? {
            let result: Result? = await withCheckedContinuation { continuation in
                guard let source = currentTransmitter() else { return continuation.resume(returning: nil) }
                source.runOnCentralQueue { [weak source] in
                    guard let source else { return continuation.resume(returning: nil) }
                    source.advanceRecovery()
                    continuation.resume(returning: action(source))
                }
            }
            return currentTransmitter() == nil ? nil : result
        }
        guard var state = await inspect({ source in
            let state = source.wakeState
            if state == .knownIdle { source.connect() }
            return state
        }) else { return }
        if state == .knownIdle {
            log("Libre 2 Bluetooth wake: known peripheral connect requested")
            guard let observed = await inspect({ $0.wakeState }) else { return }
            state = observed
        }
        if state.isIdle {
            // The stock virtual fallback enters the NFC path. Inspect link activity before requesting BLE discovery.
            let advertisementName = profile.advertisementName
            guard let (observed, requested) = await inspect({ source in
                let state = source.wakeState
                guard state.isIdle else { return (state, false) }
                if state == .unknownIdle { source.updateExpectedDeviceName(name: advertisementName) }
                let requested = source.startFilteredDiscovery()
                return (source.wakeState, requested)
            }) else { return }
            let action = requested ? "requested" : "skipped"
            log("Libre 2 Bluetooth wake: BLE discovery \(action), observed \(observed.rawValue)")
        } else {
            log("Libre 2 Bluetooth wake: observed \(state.rawValue)")
        }
        observeConnection()
    }

    // MARK: - Reset, Return and revocation

    var canReset: Bool { bluetoothIsPoweredOn && transmitter != nil && retiringTransmitter == nil }

    func prepareForReset(_ reset: DirectWatchSingleLinkReset) async -> Bool {
        guard canReset else { return false }
        return await stopTransmitter(reset: reset)
    }

    func startAfterReset(_ reset: DirectWatchSingleLinkReset) -> Bool {
        if let transmitter {
            guard reset == .manual, bluetoothIsPoweredOn else { return false }
            let revision = connectionRevision
            transmitter.runOnCentralQueue { [weak self, weak transmitter, profile] in
                guard let transmitter, transmitter.wakeState == .unknownIdle else { return }
                transmitter.updateExpectedDeviceName(name: profile.advertisementName)
                let requestedAt = Date()
                guard transmitter.startFilteredDiscovery() else { return }
                DispatchQueue.main.async { [weak self, weak transmitter] in
                    guard let self, let transmitter, self.transmitter === transmitter,
                          self.connectionRevision == revision, self.observedConnection.state.isWaiting else { return }
                    self.updateConnectionState(self.observedConnection.state, observedAt: requestedAt, restartsTimer: true)
                }
            }
            return true
        }
        guard retiringTransmitter != nil else { return false }
        let peripheralID: UUID?
        if case .reconnectKnownPeripheral = reset {
            guard let id = releasedPeripheral?.id else { return false }
            peripheralID = id
        } else {
            peripheralID = nil
        }
        retiringTransmitter = nil
        bluetoothIsPoweredOn = false
        startTransmitter(peripheralID: peripheralID, reset: reset)
        if peripheralID != nil { log("Libre 2 retired old transmitter and created same-UUID replacement") }
        return true
    }

    /// Stop even a replacement with no address before relying on the previous peripheral's proof.
    func releaseForHandoff(recordStoppedPeripheral: (UUID, DirectWatchStoppedPeripheralEvidence) -> Void) async -> Data? {
        if transmitter != nil, !(await stopTransmitter()) { return nil }
        guard let releasedPeripheral else { return nil }
        if let evidence = releasedPeripheral.evidence { recordStoppedPeripheral(releasedPeripheral.id, evidence) }
        guard await Self.verifyDisconnected((releasedPeripheral.id, releasedPeripheral.service)) else { return nil }
        guard let counter = Self.liveUnlockCounter(for: profile, in: .standard) else { return nil }
        return try? JSONEncoder().encode(counter)
    }

    nonisolated private static func liveUnlockCounter(for profile: DirectWatchLibre2Profile, in defaults: UserDefaults) -> UInt16? {
        let counter = defaults.libreActiveSensorUnlockCount
        guard defaults.libreSensorUID == profile.sensorUID, defaults.librePatchInfo == profile.patchInfo,
              defaults.libreActiveSensorUnlockCode == profile.unlockCode, !defaults.suppressUnLockPayLoad,
              profile.acceptsUnlockCounter(counter) else { return nil }
        return counter
    }

    static func matchesStoppedPeripheral(
        _ evidence: DirectWatchStoppedPeripheralEvidence, adoption: Data, for binding: DirectWatchPolicyControls.Binding
    ) -> Bool {
        guard evidence.hasValidService, evidence.unlockCounter < UInt16.max,
              let profile = decodeProfile(adoption, for: binding) else { return false }
        return evidence.unlockCounter >= profile.unlockCounter
    }

    /// Retry an interrupted Return with the saved stock teardown evidence and a detached observer.
    static func releaseAfterRestart(
        adoption: Data, for binding: DirectWatchPolicyControls.Binding, peripheralID: UUID, evidence: DirectWatchStoppedPeripheralEvidence
    ) async -> Data? {
        guard let profile = decodeProfile(adoption, for: binding) else { return nil }
        let defaults = UserDefaults.standard
        guard evidence.hasValidService, !defaults.suppressUnLockPayLoad,
              let counter = provisionedCounter(for: profile), counter <= evidence.unlockCounter,
              evidence.unlockCounter < UInt16.max else { return nil }
        let peripheral = (id: peripheralID, service: CBUUID(data: evidence.service))
        guard await verifyDisconnected(peripheral, requiresKnownPeripheral: true), !Task.isCancelled,
              !defaults.suppressUnLockPayLoad, provisionedCounter(for: profile) == counter else { return nil }
        // The atomic restart record can retain a higher counter than asynchronously saved defaults.
        return try? JSONEncoder().encode(evidence.unlockCounter)
    }

    /// Recovery stops collection even if the transmitter never acquired a peripheral address.
    func stopForRevocation() async {
        _ = await stopTransmitter(recordPeripheral: false)
    }

    private enum TransmitterStop {
        case retainedForDiscovery
        case stopped(id: UUID?, hadPeripheral: Bool, freshness: Libre2WatchTransmitter.ReadingFreshness?)
    }

    private func stopTransmitter(reset: DirectWatchSingleLinkReset? = nil, recordPeripheral: Bool = true) async -> Bool {
        guard let transmitter else { return false }
        let requiresAddress = recordPeripheral && releasedPeripheral == nil
        let stopped: TransmitterStop? = await withCheckedContinuation { continuation in
            transmitter.runOnCentralQueue { [profile] in
                let id = transmitter.peripheralID
                // Stock F001 advances the counter on this queue.
                if let reset, UserDefaults.standard.suppressUnLockPayLoad || Self.provisionedCounter(for: profile) == nil
                    || !transmitter.canPrepareReset(reset) {
                    continuation.resume(returning: nil)
                    return
                }
                guard !requiresAddress || id != nil else {
                    // With no earlier proof, an overlapping Return needs this radio to remain discoverable for retry.
                    continuation.resume(returning: reset == .manual ? .retainedForDiscovery : nil)
                    return
                }
                let hadPeripheral = transmitter.getConnectionStatus() != nil
                // Stock timeouts can restart scanning unless cancelled before forgetting the link.
                transmitter.cancelConnectionTimer()
                transmitter.cancelConnectionSetupTimeout()
                transmitter.clearWatchRecoveryForRelease()
                transmitter.prepareForRelease()
                transmitter.disconnectAndForget()
                continuation.resume(returning: .stopped(
                    id: id, hadPeripheral: hadPeripheral, freshness: transmitter.freshness
                ))
            }
        }
        guard self.transmitter === transmitter, let stopped else { return false }
        guard case let .stopped(id, hadPeripheral, freshness) = stopped else { return true }
        self.freshness = freshness
        self.transmitter = nil
        retiringTransmitter = transmitter
        updateConnectionState(.disconnected)
        // Stop after any scan work already queued by the main-thread Bluetooth state callback.
        transmitter.stopScanning()
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            transmitter.runOnCentralQueue {
                if reset != nil {
                    // Finish any main-queue parsers posted by callbacks ahead of this central-queue drain.
                    DispatchQueue.main.async { continuation.resume() }
                } else {
                    continuation.resume()
                }
            }
        }
        if recordPeripheral, let id {
            let service = CBUUID(string: transmitter.getCBUUID_Service())
            var evidence: DirectWatchStoppedPeripheralEvidence?
            // A saved address can exist before CoreBluetooth provides a handle that stock can cancel.
            if hadPeripheral, !UserDefaults.standard.suppressUnLockPayLoad, let counter = Self.provisionedCounter(for: profile) {
                evidence = DirectWatchStoppedPeripheralEvidence(service: service.data, unlockCounter: counter)
            }
            releasedPeripheral = (id, service, evidence)
        }
        return true
    }

    private static func verifyDisconnected(
        _ peripheral: (id: UUID, service: CBUUID), requiresKnownPeripheral: Bool = false
    ) async -> Bool {
        let observer = CBCentralManager(delegate: nil, queue: .main, options: [CBCentralManagerOptionShowPowerAlertKey: false])
        let deadline = ContinuousClock.now + .seconds(5)
        return await pollDirectWatchLibre2Link(until: deadline, canContinue: { !Task.isCancelled }, state: { observer.state }) {
            let connected = observer.retrieveConnectedPeripherals(withServices: [peripheral.service])
            guard !connected.contains(where: { $0.identifier == peripheral.id }) else { return false }
            return !requiresKnownPeripheral || observer.retrievePeripherals(withIdentifiers: [peripheral.id]).contains {
                $0.identifier == peripheral.id && $0.state == .disconnected
            }
        }
    }

    // MARK: - Connection status and sensor readings

    func deviceDidUpdateBluetoothState(state: CBManagerState, bluetoothTransmitter: BluetoothTransmitter) {
        guard let transmitter, bluetoothTransmitter === transmitter else { return }
        connectionRevision += 1
        bluetoothIsPoweredOn = state == .poweredOn
        guard bluetoothIsPoweredOn else {
            updateConnectionState(.unavailable)
            return
        }
        let advertisementName = profile.advertisementName
        let restoresKnownPeripheral = self.restoresKnownPeripheral
        transmitter.runOnCentralQueue { [weak transmitter] in
            // The stock central retrieves a previously connected peripheral when Bluetooth powers on.
            guard let transmitter else { return }
            if transmitter.deviceAddress == nil {
                transmitter.updateExpectedDeviceName(name: advertisementName)
                transmitter.startFilteredDiscovery()
            } else if restoresKnownPeripheral, !transmitter.isKnownPeripheralRebuild, transmitter.getConnectionStatus() == nil {
                // The stock scan retains exact UUID filtering when retrieval has no handle.
                transmitter.startFilteredDiscovery()
            }
        }
        observeConnection()
    }

    func didConnectTo(bluetoothTransmitter: BluetoothTransmitter) {
        guard bluetoothTransmitter === transmitter, bluetoothIsPoweredOn else { return }
        hasLoggedDecodedCallback = false
        connectionRevision += 1
        updateConnectionState(.connected, recordsConnection: true)
    }

    func didDisconnectFrom(bluetoothTransmitter: BluetoothTransmitter) {
        guard bluetoothTransmitter === transmitter, bluetoothIsPoweredOn else { return }
        connectionRevision += 1
        observeConnection()
    }

    /// Stock has no scan or connect-attempt delegate event. Sample on its queue when status is read.
    private func observeConnection() {
        guard bluetoothIsPoweredOn, !isObservingConnection, let transmitter else { return }
        isObservingConnection = true
        let revision = connectionRevision
        transmitter.runOnCentralQueue { [weak self, weak transmitter] in
            let wakeState = transmitter?.wakeState ?? .unavailable
            let observedAt = Date()
            DispatchQueue.main.async { [weak self, weak transmitter] in
                guard let self else { return }
                guard self.connectionRevision == revision, let transmitter,
                      self.transmitter === transmitter, self.bluetoothIsPoweredOn else {
                    self.isObservingConnection = false
                    self.observeConnection()
                    return
                }
                // Publishing a change can immediately read connection again to send status.
                defer { self.isObservingConnection = false }
                let hasKnownLink = self.restoresKnownPeripheral || self.observedConnection.lastConnectedAt != nil
                let state: DirectWatchSingleLinkConnection.State = switch wakeState {
                case .connected: .connected
                case .connecting: hasKnownLink ? .reconnecting : .waiting
                case .scanning: .scanning
                case .disconnecting, .knownIdle, .unknownIdle: .disconnected
                case .unavailable: .unavailable
                }
                self.updateConnectionState(state, observedAt: observedAt)
            }
        }
    }

    private func updateConnectionState(
        _ state: DirectWatchSingleLinkConnection.State, observedAt: Date = .now,
        recordsConnection: Bool = false, restartsTimer: Bool = false
    ) {
        var connection = observedConnection
        if !state.showsConnectionTimer {
            connection.connectionTimerStartedAt = nil
        } else if restartsTimer || connection.connectionTimerStartedAt == nil || state.isWaiting != connection.state.isWaiting {
            connection.connectionTimerStartedAt = observedAt
        }
        connection.state = state
        connection.scanningObservedAt = state == .scanning ? (connection.scanningObservedAt ?? observedAt) : nil
        if recordsConnection { connection.lastConnectedAt = observedAt }
        observedConnection = connection
    }

    /// Stock delivers the youngest sample first and reports the decoded frame age in seconds.
    func cgmTransmitterInfoReceived(
        glucoseData: inout [GlucoseData], transmitterBatteryInfo: TransmitterBatteryInfo?, sensorAge: TimeInterval?
    ) {
        let collectedAt = Date()
        let isFirstDecodedCallback = !hasLoggedDecodedCallback
        hasLoggedDecodedCallback = true
        guard let sample = glucoseData.first, let sensorAge,
              sample.glucoseLevelRaw.isFinite, sample.glucoseLevelRaw > 0,
              sample.timeStamp.timeIntervalSince1970.isFinite,
              let minute = UInt16(exactly: sensorAge / 60),
              Double(minute) >= ConstantsMaster.minimumSensorWarmUpRequiredInMinutes else {
            if isFirstDecodedCallback { log("Libre 2 first decoded callback: sample rejected by Watch validation") }
            return
        }
        if isFirstDecodedCallback { log("Libre 2 first decoded callback: sample passed Watch validation") }
        onSample(self, DirectWatchBgReading(
            id: profile.readingIDPrefix + String(minute),
            physicalSensorSessionId: profile.physicalSensorSessionId,
            timeStamp: sample.timeStamp,
            mgDl: min(sample.glucoseLevelRaw, ConstantsCalibrationAlgorithms.maximumBgReadingCalculatedValueLimit),
            overlapWindow: 30, // Half the one-minute native cadence, in seconds.
            watchCollectedAt: collectedAt
        ))
    }

    func transmitterNeedsPairing(bluetoothTransmitter: BluetoothTransmitter) {}
    func successfullyPaired() {}
    func pairingFailed() {}
    func error(message: String) {}
    func heartBeat() {}
    func received(serialNumber: String, from cGMLibre2Transmitter: CGMLibre2Transmitter) {}
    func received(sensorTimeInMinutes: Int, from cGMLibre2Transmitter: CGMLibre2Transmitter) {}
    func newSensorDetected(sensorStartDate: Date?) {}
    func sensorStopDetected() {}
    func sensorNotDetected() {}
    func errorOccurred(xDripError: XdripError) {}
}

/// Adds Watch discovery and diagnostics on the stock transmitter's central queue.
private final class Libre2WatchTransmitter: CGMLibre2Transmitter {
    enum WakeState: String, Sendable {
        case connected, connecting, disconnecting, scanning, knownIdle, unknownIdle, unavailable

        var isIdle: Bool { self == .knownIdle || self == .unknownIdle }
    }

    struct ReadingFreshness {
        let deadline: ContinuousClock.Instant
        var graceEndsAt: ContinuousClock.Instant?

        var checkAt: ContinuousClock.Instant { graceEndsAt ?? deadline }
    }

    private enum ConnectionOrigin: String {
        case filteredDiscovery = "FDE3 discovery"
        case knownPeripheralReconnect = "known-peripheral reconnect"
        case unattributed
    }

    private struct FilteredConnectionAttempt {
        let peripheral: CBPeripheral
        let deadline: ContinuousClock.Instant
        let forgetDeviceOnTimeout: Bool
    }

    private struct CancellationChecks {
        private var remaining = 3
        private(set) var nextAt: ContinuousClock.Instant? = .now + .seconds(3)

        mutating func recordCheck(at now: ContinuousClock.Instant) {
            guard let nextAt, now >= nextAt else { return }
            remaining -= 1
            self.nextAt = remaining > 0 ? now + .seconds(3) : nil
        }
    }

    private struct Discovery {
        var endsAt: ContinuousClock.Instant?
        var candidate: FilteredConnectionAttempt?
        var attributesScan = false
    }

    private struct KnownRecovery {
        enum Phase {
            case pending(until: ContinuousClock.Instant)
            case cancelling(CancellationChecks)
            case unavailableHandle
        }

        let attempt = UUID()
        let peripheralID: UUID
        let retries: Int
        var phase: Phase
    }

    private struct FilteredCancellation {
        let attempt = UUID()
        let central: CBCentralManager
        let peripheral: CBPeripheral
        // Retain the identity after cancellation to fence late callbacks until readmission.
        var checks: CancellationChecks?
    }

    private struct Recovery {
        enum Phase {
            case idle
            case saved(KnownRecovery)
            case awaitingDiscovery(retryAt: ContinuousClock.Instant?)
            case discovery(Discovery)
        }

        var phase: Phase = .idle
        var resumingRetries: Int?
        // A cancelled candidate can report late while another candidate is pending.
        var cancelledCandidate: FilteredCancellation?
    }

    private let journalLog: @MainActor @Sendable (String) -> Void
    let isKnownPeripheralRebuild: Bool
    private let acceptsRestoration: Bool
    private let advertisementName: String
    private let writeUUID = CBUUID(string: "F001")
    private weak var radio: DirectWatchLibre2Radio?
    private weak var activeCentral: CBCentralManager?
    private var pendingOrigin: (id: UUID, origin: ConnectionOrigin)?
    private var discoveryConnectTimeout: DirectWatchTestRequest.DiscoveryConnectTimeout
    private var recovery: Recovery
    private var recoveryWake: (at: ContinuousClock.Instant, task: Task<Void, Never>)?
    private(set) var freshness: ReadingFreshness?
    private var hasLoggedFragment = false
    private var hasLoggedFragmentFailure = false

    init(
        peripheralID: UUID?, profile: DirectWatchLibre2Profile, radio: DirectWatchLibre2Radio,
        log: @escaping @MainActor @Sendable (String) -> Void,
        freshness: ReadingFreshness?, reset: DirectWatchSingleLinkReset,
        discoveryConnectTimeout: DirectWatchTestRequest.DiscoveryConnectTimeout
    ) {
        journalLog = log
        advertisementName = profile.advertisementName
        self.freshness = freshness
        let startup: (phase: Recovery.Phase, retries: Int?, restores: Bool) = switch reset {
        case .manual: (.idle, nil, true)
        case .reconnectKnownPeripheral(_, let retries): (.idle, retries, true)
        case .discover(_, let until):
            (until.map { .discovery(Discovery(endsAt: $0)) } ?? .awaitingDiscovery(retryAt: nil), nil, false)
        }
        recovery = Recovery(phase: startup.phase, resumingRetries: startup.retries)
        isKnownPeripheralRebuild = startup.retries != nil
        acceptsRestoration = startup.restores
        self.discoveryConnectTimeout = discoveryConnectTimeout
        self.radio = radio
        super.init(
            address: peripheralID?.uuidString, name: nil, bluetoothTransmitterDelegate: radio, cGMLibre2TransmitterDelegate: radio,
            sensorSerialNumber: profile.binding.deviceID, cGMTransmitterDelegate: radio,
            nonFixedSlopeEnabled: profile.nonFixedSlopeEnabled, webOOPEnabled: profile.webOOPEnabled
        )
    }

    func setDiscoveryConnectTimeout(_ timeout: DirectWatchTestRequest.DiscoveryConnectTimeout) {
        assertOnCentral()
        discoveryConnectTimeout = timeout
    }

    private var knownRecovery: KnownRecovery? {
        guard case .saved(let saved) = recovery.phase else { return nil }
        return saved
    }

    private var discovery: Discovery? {
        guard case .discovery(let discovery) = recovery.phase else { return nil }
        return discovery
    }

    private var hasDiscoveryWindow: Bool {
        if case .awaitingDiscovery = recovery.phase { return true }
        return discovery?.endsAt != nil
    }

    override func centralManagerDidUpdateState(_ central: CBCentralManager) {
        guard central.delegate === self, activeCentral == nil || central === activeCentral else { return }
        let hadFilteredActivity = hasFilteredActivity
        if recovery.cancelledCandidate?.central !== central { recovery.cancelledCandidate = nil }
        if central.state != .poweredOn {
            if !hasDiscoveryWindow { recovery.cancelledCandidate?.checks = nil }
            if let knownRecovery, case .pending = knownRecovery.phase {
                // A new power-on request gets its own deadline at the same place in the retry sequence.
                recovery.resumingRetries = knownRecovery.retries
                recovery.phase = .idle
            }
        }
        let canReadmitSavedPeripheral = central.state == .poweredOn && recovery.cancelledCandidate.map {
            $0.checks == nil && deviceAddress == $0.peripheral.identifier.uuidString
        } == true
        activeCentral = central
        if !hasDiscoveryWindow { clearPendingConnection() }
        if central.state == .poweredOn, isCancellingConnection || (hasDiscoveryWindow && deviceAddress != nil) {
            // Stock power-on retrieves and connects the active address immediately.
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                self.radio?.deviceDidUpdateBluetoothState(state: .poweredOn, bluetoothTransmitter: self)
            }
        } else {
            super.centralManagerDidUpdateState(central)
            if !hadFilteredActivity, central.state == .poweredOn {
                observeKnownConnectionRequest(includingDisconnectedHandle: true)
                if let retries = recovery.resumingRetries, getConnectionStatus() == nil, let id = peripheralID {
                    recovery.phase = .saved(KnownRecovery(peripheralID: id, retries: retries, phase: .unavailableHandle))
                }
            }
        }
        if isKnownPeripheralRebuild, central.state == .poweredOn {
            enqueueLog(getConnectionStatus() == nil ? "BLE same-UUID rebuild has no peripheral after stock retrieval"
                       : "BLE same-UUID rebuild has known peripheral after stock retrieval")
        }
        if canReadmitSavedPeripheral, getConnectionStatus() != nil { recovery.cancelledCandidate = nil }
        requestRecoveryCheck()
        scheduleRecoveryCheck()
    }

    override func centralManager(_ central: CBCentralManager, willRestoreState dict: [String: Any]) {
        guard central.delegate === self, activeCentral == nil || central === activeCentral else { return }
        activeCentral = central
        guard acceptsRestoration else {
            // Automatic discovery must admit the configured advertisement before using any UUID.
            central.stopScan()
            let restored = dict[CBCentralManagerRestoredStatePeripheralsKey] as? [CBPeripheral] ?? []
            for peripheral in restored { central.cancelPeripheralConnection(peripheral) }
            requestRecoveryCheck()
            return
        }
        clearPendingConnection()
        super.centralManager(central, willRestoreState: dict)
        observeKnownConnectionRequest(includingDisconnectedHandle: false)
        requestRecoveryCheck()
    }

    private func clearPendingConnection() {
        pendingOrigin = nil
        if let discovery {
            recovery.phase = discovery.endsAt.map { .discovery(Discovery(endsAt: $0)) } ?? .idle
        }
    }

    var wakeState: WakeState {
        guard isBluetoothAvailable else { return .unavailable }
        if isCancellingConnection { return .disconnecting }
        switch getConnectionStatus() {
        case .connected: return .connected
        case .connecting: return .connecting
        case .disconnecting: return .disconnecting
        case .disconnected, nil:
            if isScanning() { return .scanning }
            if discovery?.candidate != nil { return .connecting }
            if case .pending? = knownRecovery?.phase { return .connecting }
            return deviceAddress == nil ? .unknownIdle : .knownIdle
        @unknown default: return .unavailable
        }
    }

    private var hasFilteredActivity: Bool {
        discovery?.attributesScan == true || pendingOrigin?.origin == .filteredDiscovery
            || discovery?.candidate != nil || isCancellingFilteredConnection
    }

    private var isCancellingConnection: Bool {
        cancellingKnownPeripheralID != nil || isCancellingFilteredConnection
    }

    private var isCancellingFilteredConnection: Bool {
        recovery.cancelledCandidate?.checks != nil
    }

    private var isBluetoothAvailable: Bool {
        activeCentral?.delegate === self && activeCentral?.state == .poweredOn
    }

    var peripheralID: UUID? { deviceAddress.flatMap(UUID.init(uuidString:)) }

    private func ownsPeripheral(_ peripheral: CBPeripheral) -> Bool {
        peripheral.delegate === self && deviceAddress == peripheral.identifier.uuidString
    }

    // MARK: - Recovery deadlines

    func advanceRecovery(excluding rejected: DirectWatchSingleLinkReset? = nil) {
        assertOnCentral()
        guard let central = activeCentral, isBluetoothAvailable else { return }
        let now = ContinuousClock.now
        defer { scheduleRecoveryCheck() }
        func requestReadyReplacement() {
            if let reset = readyReplacement(at: now), reset != rejected { requestRecoveryCheck(reset) }
        }

        if let knownRecovery {
            advanceKnownConnection(knownRecovery, on: central, at: now)
            if case .pending = knownRecovery.phase { return }
            requestReadyReplacement()
        } else if let cancellation = recovery.cancelledCandidate, cancellation.checks != nil {
            guard hasDiscoveryWindow else { return }
            if cancellation.peripheral.state == .disconnected {
                finishFilteredCancellation(on: central, peripheral: cancellation.peripheral)
            } else {
                recovery.cancelledCandidate?.checks?.recordCheck(at: now)
                requestReadyReplacement()
            }
        } else if let candidate = discovery?.candidate, connectionDeadlineReached(at: now) {
            guard hasDiscoveryWindow || candidate.peripheral.state != .connected else { return }
            finishConnectionTimeout(forgetDeviceOnTimeout: candidate.forgetDeviceOnTimeout)
        } else if hasDiscoveryWindow {
            continueFilteredDiscovery(at: now)
        } else {
            recoverIfReadingOverdue(on: central, at: now)
        }
    }

    func recordFreshness(_ freshness: ReadingFreshness) {
        assertOnCentral()
        self.freshness = freshness
        scheduleRecoveryCheck()
    }

    private func scheduleRecoveryCheck() {
        let next = isBluetoothAvailable ? nextRecoveryCheck : nil
        guard recoveryWake?.at != next else { return }
        recoveryWake?.task.cancel()
        recoveryWake = nil
        guard let next else { return }
        recoveryWake = (next, Task { [weak self] in
            do { try await ContinuousClock().sleep(until: next) } catch { return }
            self?.requestRecoveryCheck()
        })
    }

    private var connectionDeadline: ContinuousClock.Instant? {
        if case .pending(let deadline)? = knownRecovery?.phase { return deadline }
        let windowEnd = discovery?.endsAt
        guard let candidateEnd = discovery?.candidate?.deadline else { return windowEnd }
        return windowEnd.map { min($0, candidateEnd) } ?? candidateEnd
    }

    private var nextRecoveryCheck: ContinuousClock.Instant? {
        if let knownRecovery {
            switch knownRecovery.phase {
            case .pending: return connectionDeadline
            case .cancelling(let checks): return checks.nextAt
            case .unavailableHandle: return nil
            }
        }
        if let checks = recovery.cancelledCandidate?.checks { return !hasDiscoveryWindow ? nil : checks.nextAt }
        if let connectionDeadline { return connectionDeadline }
        if case .awaitingDiscovery(let retry) = recovery.phase { return retry }
        return hasFilteredActivity && !isScanningForSavedUUID ? nil : freshness?.checkAt
    }

    private func requestRecoveryCheck(_ reset: DirectWatchSingleLinkReset? = nil) {
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.radio?.checkRecovery(from: self, requesting: reset)
        }
    }

    // MARK: - Saved-peripheral recovery

    override func connect() {
        // Stock queues the UUID lookup. Inspect its result only after that queue turn.
        runOnCentralQueue { [weak self] in self?.requestKnownConnection() }
    }

    private func requestKnownConnection(discoverIfMissing: Bool = false) {
        guard isBluetoothAvailable, knownRecovery == nil, !hasFilteredActivity,
              let id = peripheralID else { return }
        clearPendingConnection()
        super.connect()
        runOnCentralQueue(after: 0) { [weak self] in
            guard let self, self.isBluetoothAvailable, self.deviceAddress == id.uuidString else { return }
            self.observeKnownConnectionRequest(includingDisconnectedHandle: true)
            if discoverIfMissing, self.getConnectionStatus() == nil, self.knownRecovery == nil {
                self.recovery.phase = .saved(KnownRecovery(peripheralID: id, retries: 0, phase: .unavailableHandle))
                self.advanceRecovery()
            }
            self.scheduleRecoveryCheck()
        }
    }

    override func reconnectAfterDisconnect(_ central: CBCentralManager) {
        if central === activeCentral, let id = peripheralID, isBluetoothAvailable, !hasFilteredActivity,
           !central.isScanning, getConnectionStatus() == .disconnected, knownRecovery == nil {
            trackKnownConnection(id, retries: recovery.resumingRetries ?? 0)
        }
        super.reconnectAfterDisconnect(central)
    }

    private func observeKnownConnectionRequest(includingDisconnectedHandle: Bool) {
        guard knownRecovery == nil, isBluetoothAvailable, !hasFilteredActivity, !hasDiscoveryWindow, !isScanning(),
              let id = peripheralID else { return }
        let state = getConnectionStatus()
        // The restored request has no reported age. Stock retrieval can submit before the state becomes connecting.
        if state == .connecting || (includingDisconnectedHandle && state == .disconnected) {
            trackKnownConnection(id, retries: recovery.resumingRetries ?? 0)
        }
    }

    private func trackKnownConnection(_ peripheralID: UUID, retries: Int) {
        recovery.resumingRetries = nil
        let phase = KnownRecovery.Phase.pending(until: .now + .seconds(120))
        recovery.phase = .saved(KnownRecovery(peripheralID: peripheralID, retries: retries, phase: phase))
        pendingOrigin = (peripheralID, .knownPeripheralReconnect)
        scheduleRecoveryCheck()
    }

    private func advanceKnownConnection(_ current: KnownRecovery, on central: CBCentralManager, at now: ContinuousClock.Instant) {
        guard peripheralID == current.peripheralID else { return }
        let state = getConnectionStatus()
        switch current.phase {
        case .pending(let deadline):
            guard now >= deadline, state != .connected else { return }
            enqueueLog("BLE known-peripheral request reached 120 seconds; cancelling attempt \(current.retries + 1)")
            cancelKnownConnection(current)
        case .cancelling(var checks) where state != .disconnected:
            checks.recordCheck(at: now)
            var saved = current
            saved.phase = .cancelling(checks)
            recovery.phase = .saved(saved)
        case .cancelling where current.retries < 2:
            trackKnownConnection(current.peripheralID, retries: current.retries + 1)
            super.reconnectAfterDisconnect(central)
            enqueueLog("BLE known-peripheral request submitted on existing manager")
        case .unavailableHandle:
            switch state {
            case .connected: recovery.phase = .idle
            case .connecting, .disconnected:
                trackKnownConnection(current.peripheralID, retries: current.retries)
                if state == .disconnected { super.reconnectAfterDisconnect(central) }
            case .disconnecting: cancelKnownConnection(current)
            default: break
            }
        case .cancelling:
            break
        }
    }

    private func cancelKnownConnection(_ recovery: KnownRecovery) {
        var saved = recovery
        saved.phase = .cancelling(CancellationChecks())
        self.recovery.phase = .saved(saved)
        cancelConnectionTimer()
        cancelConnectionSetupTimeout()
        disconnect()
        requestRecoveryCheck()
    }

    private var cancellingKnownPeripheralID: UUID? {
        guard let knownRecovery, case .cancelling = knownRecovery.phase else { return nil }
        return knownRecovery.peripheralID
    }

    // MARK: - FDE3 discovery and candidate cancellation

    /// Returns true when the stock central receives a service-filtered scan request.
    @discardableResult
    func startFilteredDiscovery() -> Bool {
        assertOnCentral()
        guard knownRecovery == nil, discovery?.candidate == nil, !isCancellingFilteredConnection,
              let activeCentral, isBluetoothAvailable, !activeCentral.isScanning else { return false }
        let connectionStatus = getConnectionStatus()
        guard connectionStatus == nil || connectionStatus == .disconnected else { return false }
        if hasDiscoveryWindow {
            guard deviceAddress == nil else { return false }
            updateExpectedDeviceName(name: advertisementName)
        }
        let service = getCBUUID_Service()
        // A retained handle can still get a callback from an earlier request.
        var discovery = self.discovery ?? Discovery()
        discovery.attributesScan = pendingOrigin == nil || connectionStatus == nil
        pendingOrigin = nil
        activeCentral.scanForPeripherals(withServices: [CBUUID(string: service)], options: scanOptions())
        if case .awaitingDiscovery = recovery.phase {
            discovery.endsAt = .now + .seconds(6 * 60)
            enqueueLog("BLE FDE3 recovery window started")
        }
        recovery.phase = .discovery(discovery)
        scheduleRecoveryCheck()
        enqueueLog("BLE discovery submitted for \(service)")
        return true
    }

    override func centralManager(
        _ central: CBCentralManager, didDiscover peripheral: CBPeripheral, advertisementData: [String: Any], rssi RSSI: NSNumber
    ) {
        guard central.delegate === self else { return }
        if recovery.cancelledCandidate?.central === central, !central.isScanning { return }
        let wasScanning = central === activeCentral && central.isScanning
        if hasDiscoveryWindow {
            guard wasScanning, !isCancellingConnection else { return }
            if let end = discovery?.endsAt, ContinuousClock.now >= end {
                requestRecoveryCheck()
                return
            }
            let name = (advertisementData[CBAdvertisementDataLocalNameKey] as? String) ?? peripheral.name
            guard name?.caseInsensitiveCompare(advertisementName) == .orderedSame else { return }
        }
        let canAttributeDiscovery = discovery?.attributesScan == true && wasScanning
        let connectionStatus = getConnectionStatus()
        let needsConnect = peripheral.state == .disconnected
        let canReadmit = wasScanning
            && (connectionStatus == nil || connectionStatus == .disconnected)
            && (needsConnect || peripheral.state == .connected)
        if hasDiscoveryWindow, !canReadmit { return }
        let mayAttribute = canAttributeDiscovery && canReadmit && pendingOrigin == nil
        let previousCancellation = isCancelledFilteredConnection(on: central, peripheral: peripheral)
            ? recovery.cancelledCandidate : nil
        if let previousCancellation {
            guard previousCancellation.checks == nil, canReadmit, central.state == .poweredOn else { return }
            // Stock synchronously validates the name or saved UUID before any inline didConnect.
            recovery.cancelledCandidate = nil
        }
        // Stock can call didConnect inline. Arm provisionally and let that callback validate and consume the marker.
        if mayAttribute { pendingOrigin = (peripheral.identifier, .filteredDiscovery) }
        // Stock's timer also fires at five seconds. Keep the candidate deadline if stock cancels its timer on disconnect.
        let deadline = ContinuousClock.now + .seconds(discoveryConnectTimeout.rawValue)
        let forgetDeviceOnTimeout = deviceAddress != peripheral.identifier.uuidString
        super.centralManager(central, didDiscover: peripheral, advertisementData: advertisementData, rssi: RSSI)
        let selected = wasScanning && !central.isScanning && ownsPeripheral(peripheral)
        // A stock connect started by the filtered scan owns the timer even when its origin is ambiguous.
        if selected, needsConnect {
            var discovery = self.discovery ?? Discovery()
            discovery.attributesScan = false
            discovery.candidate = FilteredConnectionAttempt(
                peripheral: peripheral, deadline: deadline, forgetDeviceOnTimeout: forgetDeviceOnTimeout
            )
            recovery.phase = .discovery(discovery)
            scheduleRecoveryCheck()
        } else if canAttributeDiscovery, !central.isScanning, var discovery = self.discovery {
            discovery.attributesScan = false
            recovery.phase = .discovery(discovery)
        }
        if !selected, mayAttribute { pendingOrigin = nil }
        if !selected, recovery.cancelledCandidate == nil { recovery.cancelledCandidate = previousCancellation }
    }

    override func stopConnectAndRestartScanning(forgetDeviceOnTimeout: Bool) {
        if let deadline = discovery?.candidate?.deadline, ContinuousClock.now < deadline {
            scheduleRecoveryCheck()
            return
        }
        finishConnectionTimeout(forgetDeviceOnTimeout: forgetDeviceOnTimeout)
    }

    private func finishConnectionTimeout(forgetDeviceOnTimeout: Bool, lateCandidate: CBPeripheral? = nil) {
        cancelConnectionTimer()
        var isFilteredTimeout = false
        if let peripheral = discovery?.candidate?.peripheral ?? lateCandidate, ownsPeripheral(peripheral),
           let central = activeCentral, isBluetoothAvailable {
            recovery.cancelledCandidate = FilteredCancellation(
                central: central, peripheral: peripheral, checks: peripheral.state == .disconnected ? nil : CancellationChecks()
            )
            isFilteredTimeout = true
            enqueueLog("BLE FDE3 connection timed out; cancelling before discovery")
        }
        clearPendingConnection()
        super.stopConnectAndRestartScanning(forgetDeviceOnTimeout: hasDiscoveryWindow || forgetDeviceOnTimeout)
        if isFilteredTimeout, !isCancellingFilteredConnection { continueFilteredDiscovery(afterCancellation: true) }
        scheduleRecoveryCheck()
    }

    private func isCancelledFilteredConnection(on central: CBCentralManager, peripheral: CBPeripheral) -> Bool {
        recovery.cancelledCandidate?.central === central && recovery.cancelledCandidate?.peripheral === peripheral
    }

    private func finishFilteredCancellation(on central: CBCentralManager, peripheral: CBPeripheral) {
        guard isCancellingFilteredConnection, peripheral.state == .disconnected else { return }
        recovery.cancelledCandidate?.checks = nil
        if central === activeCentral, discovery?.candidate == nil { continueFilteredDiscovery(afterCancellation: true) }
        scheduleRecoveryCheck()
        requestRecoveryCheck()
    }

    private func continueFilteredDiscovery(at now: ContinuousClock.Instant = .now, afterCancellation: Bool = false) {
        if let deadline = discovery?.endsAt, now >= deadline, let activeCentral {
            activeCentral.stopScan()
            enqueueLog("BLE FDE3 recovery window expired; restarting discovery")
            recovery.phase = .awaitingDiscovery(retryAt: .now + .seconds(1))
            startFilteredDiscovery()
            return
        }
        if !afterCancellation, case .awaitingDiscovery = recovery.phase {
            recovery.phase = .awaitingDiscovery(retryAt: .now + .seconds(1))
        }
        if startFilteredDiscovery(), afterCancellation {
            enqueueLog("BLE FDE3 discovery resumed after cancellation")
        }
    }

    // MARK: - Radio replacement

    func canPrepareReset(_ reset: DirectWatchSingleLinkReset) -> Bool {
        assertOnCentral()
        guard isBluetoothAvailable else { return false }
        if reset == .manual { return true }
        let ready = readyReplacement(at: .now)
        if case let (.discover(attempt, _), .discover(current, _)?) = (reset, ready) { return attempt == current }
        return reset == ready
    }

    private func readyReplacement(at now: ContinuousClock.Instant) -> DirectWatchSingleLinkReset? {
        if let saved = knownRecovery {
            guard peripheralID == saved.peripheralID else { return nil }
            let state = getConnectionStatus()
            switch saved.phase {
            case .unavailableHandle where state == nil:
                break
            case .cancelling(let checks) where state == .disconnected || checks.nextAt == nil:
                if saved.retries < 2 {
                    guard state != .disconnected else { return nil }
                    return .reconnectKnownPeripheral(attempt: saved.attempt, retries: saved.retries + 1)
                }
            default:
                return nil
            }
            return .discover(attempt: saved.attempt, continuingUntil: nil)
        }
        if hasDiscoveryWindow, let cancellation = recovery.cancelledCandidate,
                  let checks = cancellation.checks, checks.nextAt == nil, cancellation.peripheral.state != .disconnected {
            return .discover(attempt: cancellation.attempt, continuingUntil: (discovery?.endsAt).flatMap { $0 > now ? $0 : nil })
        }
        return nil
    }

    func clearWatchRecoveryForRelease() {
        assertOnCentral()
        recoveryWake?.task.cancel()
        recoveryWake = nil
        clearCancelledCandidate()
        recovery = Recovery()
        pendingOrigin = nil
    }

    // MARK: - Saved-reading watchdog

    private func recoverIfReadingOverdue(on central: CBCentralManager, at now: ContinuousClock.Instant) {
        guard (!hasFilteredActivity && !central.isScanning) || isScanningForSavedUUID,
              let freshness, now >= freshness.checkAt else { return }
        observeKnownConnectionRequest(includingDisconnectedHandle: false)
        guard knownRecovery == nil, getConnectionStatus() != .disconnecting else { return }
        self.freshness = nil
        enqueueLog("BLE reached 15 minutes without a fresh saved Watch reading")
        if let id = peripheralID {
            if getConnectionStatus() == nil {
                central.stopScan()
                clearPendingConnection()
                requestKnownConnection(discoverIfMissing: true)
            } else {
                cancelKnownConnection(KnownRecovery(peripheralID: id, retries: -1, phase: .cancelling(CancellationChecks())))
            }
        } else {
            updateExpectedDeviceName(name: advertisementName)
            startFilteredDiscovery()
        }
    }

    private var isScanningForSavedUUID: Bool {
        isScanning() && deviceAddress != nil && getConnectionStatus() == nil && !hasDiscoveryWindow
    }

    // MARK: - Core Bluetooth connection callbacks

    private func connectionDeadlineReached(at instant: ContinuousClock.Instant) -> Bool {
        connectionDeadline.map { instant >= $0 } ?? false
    }

    private func clearCancelledCandidate() {
        if let peripheral = recovery.cancelledCandidate?.peripheral, peripheral.delegate === self {
            peripheral.delegate = nil
        }
        recovery.cancelledCandidate = nil
    }

    override func centralManager(_ central: CBCentralManager, didConnect peripheral: CBPeripheral) {
        guard central.delegate === self else { return }
        if cancellingKnownPeripheralID == peripheral.identifier {
            if peripheral.state == .connected, ownsPeripheral(peripheral) {
                disconnect()
                enqueueLog("BLE ignored late connection for cancelled known-peripheral attempt")
            }
            requestRecoveryCheck()
            return
        }
        if isCancelledFilteredConnection(on: central, peripheral: peripheral) {
            if central.state == .poweredOn, peripheral.state == .connected {
                central.stopScan()
                recovery.cancelledCandidate?.checks = CancellationChecks()
                central.cancelPeripheralConnection(peripheral)
                enqueueLog("BLE ignored late connection for cancelled FDE3 attempt")
                requestRecoveryCheck()
                scheduleRecoveryCheck()
            }
            return
        }
        let state = peripheral.state
        if !acceptsRestoration, !ownsPeripheral(peripheral) {
            if state == .connected { central.cancelPeripheralConnection(peripheral) }
            return
        }
        if knownRecovery != nil || !acceptsRestoration {
            guard central === activeCentral, state == .connected, ownsPeripheral(peripheral) else { return }
        }
        let now = ContinuousClock.now
        if hasDiscoveryWindow, connectionDeadlineReached(at: now) {
            finishConnectionTimeout(forgetDeviceOnTimeout: true, lateCandidate: peripheral)
            requestRecoveryCheck()
            return
        }
        if let freshness, now >= freshness.deadline, freshness.graceEndsAt == nil,
           knownRecovery != nil || hasDiscoveryWindow || pendingOrigin?.origin == .filteredDiscovery {
            // Let the first overdue recovery connection produce a live frame without restarting the 15-minute clock.
            self.freshness?.graceEndsAt = now + .seconds(90)
        }
        hasLoggedFragment = false
        hasLoggedFragmentFailure = false
        let origin: ConnectionOrigin
        if let pendingOrigin, pendingOrigin.id == peripheral.identifier, central === activeCentral,
           !central.isScanning, state == .connected, ownsPeripheral(peripheral) {
            origin = pendingOrigin.origin
        } else {
            origin = .unattributed
        }
        recovery.phase = .idle
        recovery.resumingRetries = nil
        pendingOrigin = nil
        if !acceptsRestoration { clearCancelledCandidate() }
        let event = state == .connected ? "BLE connected" : "BLE connect callback state=\(state.description())"
        enqueueLog("\(event) origin=\(origin.rawValue)")
        super.centralManager(central, didConnect: peripheral)
        requestRecoveryCheck()
        scheduleRecoveryCheck()
    }

    /// Only admitted callbacks may let stock submit its next connection request.
    private func permitsStockReconnect(on central: CBCentralManager, peripheral: CBPeripheral) -> Bool {
        guard central.delegate === self else { return false }
        if cancellingKnownPeripheralID == peripheral.identifier {
            requestRecoveryCheck()
            return false
        }
        if isCancelledFilteredConnection(on: central, peripheral: peripheral) {
            finishFilteredCancellation(on: central, peripheral: peripheral)
            return false
        }
        if knownRecovery != nil || discovery?.candidate != nil || !acceptsRestoration {
            guard ownsPeripheral(peripheral), peripheral.state == .disconnected else { return false }
        }
        if connectionDeadlineReached(at: .now) {
            requestRecoveryCheck()
            return false
        }
        return true
    }

    override func centralManager(_ central: CBCentralManager, didFailToConnect peripheral: CBPeripheral, error: Error?) {
        guard permitsStockReconnect(on: central, peripheral: peripheral) else { return }
        enqueueLog("BLE connection failed", error: error)
        // Each recovery attempt has one deadline across the stock failed-connect retries.
        super.centralManager(central, didFailToConnect: peripheral, error: error)
        requestRecoveryCheck()
    }

    override func centralManager(_ central: CBCentralManager, didDisconnectPeripheral peripheral: CBPeripheral, error: Error?) {
        guard permitsStockReconnect(on: central, peripheral: peripheral) else { return }
        if discovery?.candidate == nil, knownRecovery == nil { clearPendingConnection() }
        enqueueLog("BLE disconnected", error: error)
        super.centralManager(central, didDisconnectPeripheral: peripheral, error: error)
        requestRecoveryCheck()
    }

    // MARK: - Libre 2 diagnostics

    private func enqueueLog(_ message: String, error: Error? = nil) {
        let result = (error as NSError?).map { " error=\($0.domain)/\($0.code)" } ?? ""
        DispatchQueue.main.async { [journalLog] in journalLog("Libre 2 \(message)\(result)") }
    }

    override func peripheral(_ peripheral: CBPeripheral, didDiscoverServices error: Error?) {
        let found = peripheral.services?.contains { $0.uuid == CBUUID(string: getCBUUID_Service()) } == true
        enqueueLog("BLE services discovered: FDE3=\(found)", error: error)
        super.peripheral(peripheral, didDiscoverServices: error)
    }

    override func peripheral(_ peripheral: CBPeripheral, didDiscoverCharacteristicsFor service: CBService, error: Error?) {
        // A queued discovery callback can outlive cancellation. Keep it from submitting F001.
        guard cancellingKnownPeripheralID != peripheral.identifier, recovery.cancelledCandidate?.peripheral !== peripheral,
              acceptsRestoration || ownsPeripheral(peripheral) else { return }
        let foundWrite = service.characteristics?.contains { $0.uuid == writeUUID } == true
        let foundReceive = service.characteristics?.contains { $0.uuid == CBUUID(string: getCBUUID_Receive()) } == true
        enqueueLog("BLE characteristics discovered: F001=\(foundWrite) F002=\(foundReceive)", error: error)
        super.peripheral(peripheral, didDiscoverCharacteristicsFor: service, error: error)
    }

    override func peripheral(_ peripheral: CBPeripheral, didUpdateNotificationStateFor characteristic: CBCharacteristic, error: Error?) {
        if characteristic.uuid == CBUUID(string: getCBUUID_Receive()) {
            enqueueLog("F002 notification state: enabled=\(characteristic.isNotifying)", error: error)
        }
        super.peripheral(peripheral, didUpdateNotificationStateFor: characteristic, error: error)
    }

    override func writeDataToPeripheral(data: Data, type: CBCharacteristicWriteType) -> Bool {
        let submitted = super.writeDataToPeripheral(data: data, type: type)
        enqueueLog("F001 write submitted=\(submitted)")
        return submitted
    }

    override func peripheral(_ peripheral: CBPeripheral, didWriteValueFor characteristic: CBCharacteristic, error: Error?) {
        if characteristic.uuid == writeUUID { enqueueLog("F001 write response: succeeded=\(error == nil)", error: error) }
        super.peripheral(peripheral, didWriteValueFor: characteristic, error: error)
    }

    override func peripheral(_ peripheral: CBPeripheral, didUpdateValueFor characteristic: CBCharacteristic, error: Error?) {
        guard characteristic.uuid == CBUUID(string: getCBUUID_Receive()) else {
            super.peripheral(peripheral, didUpdateValueFor: characteristic, error: error)
            return
        }
        if !(hasLoggedFragment && hasLoggedFragmentFailure) {
            if error == nil, let value = characteristic.value {
                if !hasLoggedFragment {
                    hasLoggedFragment = true
                    enqueueLog("F002 first fragment: \(value.count) bytes")
                }
            } else if !hasLoggedFragmentFailure {
                hasLoggedFragmentFailure = true
                let message = error == nil ? "F002 fragment callback had no value" : "F002 fragment callback failed"
                enqueueLog(message, error: error)
            }
        }
        WatchTrace.withObserver({ category, template in
            guard category == ConstantsLog.categoryCGMLibre2 else { return }
            if template.hasPrefix("Libre 2 partial frame timed out:") {
                self.enqueueLog("F002 incomplete frame: assembly timed out")
            } else if template.hasPrefix("in peripheral didUpdateValueFor, error while parsing/decrypting data = ") {
                self.enqueueLog("F002 complete frame: decryption failed")
            }
        }) {
            super.peripheral(peripheral, didUpdateValueFor: characteristic, error: error)
        }
    }
}
