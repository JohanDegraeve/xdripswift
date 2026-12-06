import CoreBluetooth
import CoreFoundation
import Foundation

/// The legacy restart record stores the native evidence using its existing encoded keys.
struct DirectWatchStoppedPeripheralEvidence: Codable, Equatable {
    fileprivate let service: Data
    fileprivate let unlockCounter: UInt16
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
    var onReconnectDeadline: ((UUID) -> Void)?

    private var observedConnection = DirectWatchSingleLinkConnection(state: .disconnected) {
        didSet { if observedConnection != oldValue { onConnectionChange?(observedConnection.state) } }
    }
    private var isObservingConnection = false
    private var connectionRevision = 0
    private let profile: DirectWatchLibre2Profile
    private let log: @MainActor @Sendable (String) -> Void
    private let onSample: (any DirectWatchSingleLinkRadio, DirectWatchBgReading) -> Void
    private var hasLoggedDecodedCallback = false
    private var transmitter: DirectWatchLibre2DiagnosticTransmitter?
    private var retiringTransmitter: CGMLibre2Transmitter?
    private var releasedPeripheral: (id: UUID, service: CBUUID, evidence: DirectWatchStoppedPeripheralEvidence?)?
    private var bluetoothIsPoweredOn = false
    private var restoresKnownPeripheral = false
    private var isHandlingBluetoothWake = false
    private var lastSavedReadingAt: ContinuousClock.Instant?
    private var discoveryConnectTimeout: DirectWatchTestRequest.DiscoveryConnectTimeout = .standard

    private init(
        profile: DirectWatchLibre2Profile, log: @escaping @MainActor @Sendable (String) -> Void,
        onSample: @escaping (any DirectWatchSingleLinkRadio, DirectWatchBgReading) -> Void
    ) {
        self.profile = profile
        self.log = log
        self.onSample = onSample
    }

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
        startTransmitter(peripheralID: nil)
    }

    /// Validate the local provisions before opening the stock central, which owns future counter advances.
    func resume(peripheralID: UUID?) -> Bool {
        guard transmitter == nil, retiringTransmitter == nil, Self.provisionedCounter(for: profile) != nil else { return false }
        restoresKnownPeripheral = peripheralID != nil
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

    private func startTransmitter(peripheralID: UUID?, isKnownPeripheralRebuild: Bool = false) {
        hasLoggedDecodedCallback = false
        transmitter = DirectWatchLibre2DiagnosticTransmitter(
            peripheralID: peripheralID, profile: profile, radio: self, log: log,
            lastSavedReadingAt: lastSavedReadingAt, isKnownPeripheralRebuild: isKnownPeripheralRebuild,
            discoveryConnectTimeout: discoveryConnectTimeout
        )
    }

    func setDiscoveryConnectTimeout(_ timeout: DirectWatchTestRequest.DiscoveryConnectTimeout) {
        discoveryConnectTimeout = timeout
        guard let transmitter else { return }
        transmitter.runOnCentralQueue { transmitter.setDiscoveryConnectTimeout(timeout) }
    }

    func recordedSavedReading(at instant: ContinuousClock.Instant, measuredAt: Date) {
        lastSavedReadingAt = instant
        guard let transmitter else { return }
        transmitter.runOnCentralQueue { transmitter.recordSavedReading(at: instant, frameArrivedAt: measuredAt) }
    }

    func hasSavedReading(since instant: ContinuousClock.Instant) -> Bool {
        lastSavedReadingAt.map { $0 > instant } ?? false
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

        func currentTransmitter() -> DirectWatchLibre2DiagnosticTransmitter? {
            guard isCurrent(), bluetoothIsPoweredOn, let wakeTransmitter, transmitter === wakeTransmitter else { return nil }
            return wakeTransmitter
        }
        func canRecover() -> Bool { currentTransmitter() != nil }
        guard let (initialState, requestedConnect) = await bluetoothWakeState(
            of: currentTransmitter, action: .connectIfKnownIdle
        ), canRecover() else { return }
        var state = initialState
        if requestedConnect {
            log("Libre 2 Bluetooth wake: known peripheral connect requested")
            guard let observed = await bluetoothWakeState(of: currentTransmitter)?.state, canRecover() else { return }
            state = observed
        }
        if state.isIdle {
            // The stock virtual fallback enters the NFC path. Inspect link activity before requesting BLE discovery.
            guard let (observed, requestedScan) = await bluetoothWakeState(of: currentTransmitter, action: .scanIfIdle),
                  canRecover() else { return }
            let action = requestedScan ? "requested" : "skipped"
            log("Libre 2 Bluetooth wake: BLE discovery \(action), observed \(observed.rawValue)")
        } else {
            log("Libre 2 Bluetooth wake: observed \(state.rawValue)")
        }
        observeConnection()
    }

    private enum BluetoothWakeState: String {
        case connected, connecting, disconnecting, scanning, knownIdle, unknownIdle, unavailable

        var isIdle: Bool { self == .knownIdle || self == .unknownIdle }

        init(transmitter: DirectWatchLibre2DiagnosticTransmitter) {
            guard transmitter.isBluetoothAvailable else {
                self = .unavailable
                return
            }
            if transmitter.isCancellingFilteredConnection {
                self = .disconnecting
                return
            }
            switch transmitter.getConnectionStatus() {
            case .connected: self = .connected
            case .connecting: self = .connecting
            case .disconnecting: self = .disconnecting
            case .disconnected, nil:
                if transmitter.isScanning() { self = .scanning }
                else if transmitter.hasPendingFilteredConnection || transmitter.hasPendingKnownReconnect { self = .connecting }
                else { self = transmitter.deviceAddress == nil ? .unknownIdle : .knownIdle }
            @unknown default: self = .unavailable
            }
        }
    }

    private enum BluetoothWakeAction {
        case connectIfKnownIdle, scanIfIdle
    }

    private func bluetoothWakeState(
        of currentTransmitter: () -> DirectWatchLibre2DiagnosticTransmitter?, action: BluetoothWakeAction? = nil
    ) async -> (state: BluetoothWakeState, requestedAction: Bool)? {
        let advertisementName = profile.advertisementName
        return await withCheckedContinuation { continuation in
            // Authorize and enqueue on main so teardown cannot be queued between them.
            guard let transmitter = currentTransmitter() else { return continuation.resume(returning: nil) }
            transmitter.runOnCentralQueue { [weak transmitter] in
                guard let transmitter else { return continuation.resume(returning: nil) }
                transmitter.observeKnownConnectionRequest()
                let state = BluetoothWakeState(transmitter: transmitter)
                switch action {
                case .connectIfKnownIdle where state == .knownIdle:
                    // Recheck before connect clears attribution. Stock enqueues retrieval before we resume.
                    transmitter.connect()
                    continuation.resume(returning: (state, true))
                case .scanIfIdle where state.isIdle:
                    if state == .unknownIdle { transmitter.updateExpectedDeviceName(name: advertisementName) }
                    let requestedScan = transmitter.startFilteredDiscovery()
                    continuation.resume(returning: (BluetoothWakeState(transmitter: transmitter), requestedScan))
                default:
                    continuation.resume(returning: (state, false))
                }
            }
        }
    }

    /// Capture the sample's transmitter now and deliver its address only while that same source is live.
    func readCurrentPeripheralID(_ receive: @escaping @MainActor (UUID) -> Void) {
        guard let transmitter else { return }
        transmitter.runOnCentralQueue { [weak self, weak transmitter] in
            guard let transmitter, transmitter.getConnectionStatus() == .connected,
                  let id = transmitter.deviceAddress.flatMap(UUID.init(uuidString:)) else { return }
            DispatchQueue.main.async { [weak self, weak transmitter] in
                guard let transmitter, self?.transmitter === transmitter else { return }
                receive(id)
            }
        }
    }

    var canReset: Bool { bluetoothIsPoweredOn && transmitter != nil && retiringTransmitter == nil }

    func prepareForReset(reconnectAttempt: UUID?) async -> Bool {
        guard canReset else { return false }
        return await captureStoppedPeripheral(
            requiresAddress: releasedPeripheral == nil, forReset: true, reconnectAttempt: reconnectAttempt
        )
    }

    fileprivate func reconnectDeadlineReached(_ attempt: UUID, from source: DirectWatchLibre2DiagnosticTransmitter) {
        guard transmitter === source, canReset else { return }
        onReconnectDeadline?(attempt)
    }

    func startAfterReset(reconnectingKnownPeripheral: Bool) -> Bool {
        if let transmitter {
            guard !reconnectingKnownPeripheral, bluetoothIsPoweredOn else { return false }
            let revision = connectionRevision
            transmitter.runOnCentralQueue { [weak self, weak transmitter, profile] in
                guard let transmitter, BluetoothWakeState(transmitter: transmitter) == .unknownIdle else { return }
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
        let peripheralID = reconnectingKnownPeripheral ? releasedPeripheral?.id : nil
        guard !reconnectingKnownPeripheral || peripheralID != nil else { return false }
        retiringTransmitter = nil
        bluetoothIsPoweredOn = false
        restoresKnownPeripheral = peripheralID != nil
        startTransmitter(peripheralID: peripheralID, isKnownPeripheralRebuild: reconnectingKnownPeripheral)
        if reconnectingKnownPeripheral { log("Libre 2 retired old transmitter and created same-UUID replacement") }
        return true
    }

    private func captureStoppedPeripheral(
        requiresAddress: Bool, forReset: Bool = false, reconnectAttempt: UUID? = nil
    ) async -> Bool {
        guard let transmitter, let stopped = await stopTransmitter(
            requiresAddress: requiresAddress, forReset: forReset, reconnectAttempt: reconnectAttempt
        ) else { return false }
        if case let .stopped(id, hadPeripheral) = stopped, let address = id {
            let service = CBUUID(string: transmitter.getCBUUID_Service())
            var evidence: DirectWatchStoppedPeripheralEvidence? = nil
            // A saved address can exist before CoreBluetooth provides a handle that stock can cancel.
            if hadPeripheral, !UserDefaults.standard.suppressUnLockPayLoad, let counter = Self.provisionedCounter(for: profile) {
                evidence = DirectWatchStoppedPeripheralEvidence(service: service.data, unlockCounter: counter)
            }
            releasedPeripheral = (address, service, evidence)
        }
        return true
    }

    /// Stop even a replacement with no address before relying on the previous peripheral's proof.
    func releaseForHandoff(recordStoppedPeripheral: (UUID, DirectWatchStoppedPeripheralEvidence) -> Void) async -> Data? {
        if transmitter != nil, !(await captureStoppedPeripheral(requiresAddress: releasedPeripheral == nil)) { return nil }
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
        guard [2, 4, 16].contains(evidence.service.count), evidence.unlockCounter < UInt16.max,
              let profile = decodeProfile(adoption, for: binding) else { return false }
        return evidence.unlockCounter >= profile.unlockCounter
    }

    /// Retry an interrupted Return with the saved stock teardown evidence and a detached observer.
    static func releaseAfterRestart(
        adoption: Data, for binding: DirectWatchPolicyControls.Binding, peripheralID: UUID, evidence: DirectWatchStoppedPeripheralEvidence
    ) async -> Data? {
        guard let profile = decodeProfile(adoption, for: binding) else { return nil }
        let defaults = UserDefaults.standard
        guard [2, 4, 16].contains(evidence.service.count), !defaults.suppressUnLockPayLoad,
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
        _ = await stopTransmitter(requiresAddress: false)
    }

    private enum TransmitterStop {
        case retainedForDiscovery
        case stopped(id: UUID?, hadPeripheral: Bool)
    }

    private func stopTransmitter(
        requiresAddress: Bool, forReset: Bool = false, reconnectAttempt: UUID? = nil
    ) async -> TransmitterStop? {
        guard let transmitter else { return nil }
        let stopped: TransmitterStop? = await withCheckedContinuation { continuation in
            transmitter.runOnCentralQueue { [profile] in
                let id = transmitter.deviceAddress.flatMap(UUID.init(uuidString:))
                // Stock F001 advances the counter on this queue.
                if forReset, UserDefaults.standard.suppressUnLockPayLoad || Self.provisionedCounter(for: profile) == nil {
                    continuation.resume(returning: nil)
                    return
                }
                if let reconnectAttempt, !transmitter.isStalledReconnect(reconnectAttempt) {
                    continuation.resume(returning: nil)
                    return
                }
                guard !requiresAddress || id != nil else {
                    // With no earlier proof, an overlapping Return needs this radio to remain discoverable for retry.
                    continuation.resume(returning: forReset ? .retainedForDiscovery : nil)
                    return
                }
                let hadPeripheral = transmitter.getConnectionStatus() != nil
                // Stock timeouts can restart scanning unless cancelled before forgetting the link.
                transmitter.cancelConnectionTimer()
                transmitter.cancelConnectionSetupTimeout()
                transmitter.clearWatchRecoveryForRelease()
                transmitter.prepareForRelease()
                transmitter.disconnectAndForget()
                continuation.resume(returning: .stopped(id: id, hadPeripheral: hadPeripheral))
            }
        }
        guard self.transmitter === transmitter, let stopped else { return nil }
        if case .retainedForDiscovery = stopped { return stopped }

        self.transmitter = nil
        retiringTransmitter = transmitter
        updateConnectionState(.disconnected)
        // Stop after any scan work already queued by the main-thread Bluetooth state callback.
        transmitter.stopScanning()
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            transmitter.runOnCentralQueue {
                if forReset {
                    // Finish any main-queue parsers posted by callbacks ahead of this central-queue drain.
                    DispatchQueue.main.async { continuation.resume() }
                } else {
                    continuation.resume()
                }
            }
        }
        return stopped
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

    /// Stock has no scan or connect-attempt delegate event. Sample on its queue when status is read.
    private func observeConnection() {
        guard bluetoothIsPoweredOn, !isObservingConnection, let transmitter else { return }
        isObservingConnection = true
        let revision = connectionRevision
        transmitter.runOnCentralQueue { [weak self, weak transmitter] in
            let wakeState = transmitter.map { BluetoothWakeState(transmitter: $0) } ?? .unavailable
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
private final class DirectWatchLibre2DiagnosticTransmitter: CGMLibre2Transmitter {
    private enum ConnectionOrigin: String {
        case filteredDiscovery = "FDE3 discovery"
        case knownPeripheralReconnect = "known-peripheral reconnect"
        case unattributed
    }

    private struct FilteredConnectionAttempt {
        let id = UUID()
        let peripheral: CBPeripheral
        let extendedDeadline: ContinuousClock.Instant?
    }

    private let journalLog: @MainActor @Sendable (String) -> Void
    let isKnownPeripheralRebuild: Bool
    private let writeUUID = CBUUID(string: "F001")
    private weak var radio: DirectWatchLibre2Radio?
    private weak var discoveryManager: CBCentralManager?
    private var filteredDiscoveryActive = false
    private var pendingConnection: (id: UUID, origin: ConnectionOrigin)?
    private var filteredConnectionAttempt: FilteredConnectionAttempt?
    private var discoveryConnectTimeout: DirectWatchTestRequest.DiscoveryConnectTimeout
    private var cancelledFilteredConnection: (central: CBCentralManager, peripheral: CBPeripheral, awaitsDisconnect: Bool)?
    private var reconnectDeadline: (attempt: UUID, peripheralID: UUID, task: Task<Void, Never>)?
    private var knownPeripheralID: UUID?
    private var lastKnownReconnectAt: Date?
    private var lastSavedReadingAt: ContinuousClock.Instant?
    private var hasLoggedFragment = false
    private var hasLoggedFragmentFailure = false

    init(
        peripheralID: UUID?, profile: DirectWatchLibre2Profile, radio: DirectWatchLibre2Radio,
        log: @escaping @MainActor @Sendable (String) -> Void,
        lastSavedReadingAt: ContinuousClock.Instant?, isKnownPeripheralRebuild: Bool,
        discoveryConnectTimeout: DirectWatchTestRequest.DiscoveryConnectTimeout
    ) {
        journalLog = log
        knownPeripheralID = peripheralID
        self.lastSavedReadingAt = lastSavedReadingAt
        self.isKnownPeripheralRebuild = isKnownPeripheralRebuild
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

    /// Returns true when the stock central receives a service-filtered scan request.
    @discardableResult
    func startFilteredDiscovery() -> Bool {
        assertOnCentral()
        guard !hasPendingFilteredConnection, let discoveryManager, discoveryManager.delegate === self,
              discoveryManager.state == .poweredOn, !discoveryManager.isScanning else { return false }
        let connectionStatus = getConnectionStatus()
        guard connectionStatus == nil || connectionStatus == .disconnected else { return false }
        let service = getCBUUID_Service()
        clearReconnectDeadline()
        // A retained handle can still get a callback from an earlier request.
        filteredDiscoveryActive = pendingConnection == nil || connectionStatus == nil
        pendingConnection = nil
        discoveryManager.scanForPeripherals(withServices: [CBUUID(string: service)], options: scanOptions())
        enqueueLog("BLE discovery submitted for \(service)")
        return true
    }

    override func centralManagerDidUpdateState(_ central: CBCentralManager) {
        guard central.delegate === self, discoveryManager == nil || central === discoveryManager else { return }
        let hadFilteredActivity = hasFilteredActivity
        if cancelledFilteredConnection?.central !== central { cancelledFilteredConnection = nil }
        if central.state != .poweredOn {
            cancelledFilteredConnection?.awaitsDisconnect = false
            clearReconnectDeadline()
        }
        let canReadmitSavedPeripheral = central.state == .poweredOn && cancelledFilteredConnection.map {
            !$0.awaitsDisconnect && deviceAddress == $0.peripheral.identifier.uuidString
        } == true
        discoveryManager = central
        clearConnectionOrigin()
        super.centralManagerDidUpdateState(central)
        if isKnownPeripheralRebuild, central.state == .poweredOn {
            enqueueLog(getConnectionStatus() == nil ? "BLE same-UUID rebuild has no peripheral after stock retrieval"
                       : "BLE same-UUID rebuild has known peripheral after stock retrieval")
        }
        // Stock may retrieve the saved UUID and submit a fresh connect on power-on.
        if canReadmitSavedPeripheral, getConnectionStatus() != nil { cancelledFilteredConnection = nil }
        if !hadFilteredActivity { observeKnownConnectionRequest() }
    }

    override func connect() {
        // The stock UUID lookup and its connection request are private to the base class.
        runOnCentralQueue { [weak self] in
            guard let self else { return }
            self.clearConnectionOrigin()
            if let id = self.deviceAddress.flatMap(UUID.init(uuidString:)) {
                self.pendingConnection = (id, .unattributed)
            }
        }
        super.connect()
    }

    override func centralManager(_ central: CBCentralManager, willRestoreState dict: [String: Any]) {
        guard central.delegate === self, discoveryManager == nil || central === discoveryManager else { return }
        discoveryManager = central
        let hadFilteredActivity = hasFilteredActivity
        if central.state != .poweredOn { clearReconnectDeadline() }
        clearConnectionOrigin()
        super.centralManager(central, willRestoreState: dict)
        if !hadFilteredActivity { observeKnownConnectionRequest() }
    }

    private func clearConnectionOrigin() {
        filteredDiscoveryActive = false
        pendingConnection = nil
        filteredConnectionAttempt = nil
    }

    var hasPendingFilteredConnection: Bool {
        filteredConnectionAttempt != nil || isCancellingFilteredConnection
    }

    private var hasFilteredActivity: Bool {
        filteredDiscoveryActive || pendingConnection?.origin == .filteredDiscovery || hasPendingFilteredConnection
    }

    var isCancellingFilteredConnection: Bool {
        cancelledFilteredConnection?.awaitsDisconnect == true
    }

    var isBluetoothAvailable: Bool {
        discoveryManager?.delegate === self && discoveryManager?.state == .poweredOn
    }

    var hasPendingKnownReconnect: Bool {
        guard let pendingConnection, pendingConnection.origin == .knownPeripheralReconnect else { return false }
        return pendingConnection.id.uuidString == deviceAddress
    }

    private func ownsPeripheral(_ peripheral: CBPeripheral) -> Bool {
        peripheral.delegate === self && deviceAddress == peripheral.identifier.uuidString
    }

    override func centralManager(
        _ central: CBCentralManager, didDiscover peripheral: CBPeripheral, advertisementData: [String: Any], rssi RSSI: NSNumber
    ) {
        guard central.delegate === self else { return }
        if cancelledFilteredConnection?.central === central, !central.isScanning { return }
        let wasScanning = central === discoveryManager && central.isScanning
        let canAttributeDiscovery = filteredDiscoveryActive && wasScanning
        let connectionStatus = getConnectionStatus()
        let needsConnect = peripheral.state == .disconnected
        let canReadmit = wasScanning
            && (connectionStatus == nil || connectionStatus == .disconnected)
            && (needsConnect || peripheral.state == .connected)
        let mayAttribute = canAttributeDiscovery && canReadmit && pendingConnection == nil
        let previousCancellation = isCancelledFilteredConnection(on: central, peripheral: peripheral)
            ? cancelledFilteredConnection : nil
        if let previousCancellation {
            guard !previousCancellation.awaitsDisconnect, canReadmit, central.state == .poweredOn else { return }
            // Stock synchronously validates the name or saved UUID before any inline didConnect.
            cancelledFilteredConnection = nil
        }
        // Stock can call didConnect inline. Arm provisionally and let that callback validate and consume the marker.
        if mayAttribute { pendingConnection = (peripheral.identifier, .filteredDiscovery) }
        let extendedDeadline: ContinuousClock.Instant? = discoveryConnectTimeout == .thirtySeconds
            ? ContinuousClock.now + .seconds(discoveryConnectTimeout.rawValue) : nil
        super.centralManager(central, didDiscover: peripheral, advertisementData: advertisementData, rssi: RSSI)
        if canAttributeDiscovery, !central.isScanning { filteredDiscoveryActive = false }
        let selected = wasScanning && !central.isScanning && ownsPeripheral(peripheral)
        // A stock connect started by the filtered scan owns the timer even when its origin is ambiguous.
        if selected, needsConnect {
            filteredConnectionAttempt = FilteredConnectionAttempt(peripheral: peripheral, extendedDeadline: extendedDeadline)
        }
        if !selected, mayAttribute { pendingConnection = nil }
        if !selected, let previousCancellation { cancelledFilteredConnection = previousCancellation }
    }

    private func recordKnownReconnect(on central: CBCentralManager, id: UUID) {
        guard central === discoveryManager, central.delegate === self, central.state == .poweredOn,
              !central.isScanning, getConnectionStatus() == .disconnected, deviceAddress == id.uuidString else { return }
        pendingConnection = (id, .knownPeripheralReconnect)
        lastKnownReconnectAt = .now
    }

    override func reconnectAfterDisconnect(_ central: CBCentralManager) {
        // Stock reconnects its retained peripheral, which can differ from the disconnect callback's peripheral.
        if let id = deviceAddress.flatMap(UUID.init(uuidString:)) { recordKnownReconnect(on: central, id: id) }
        super.reconnectAfterDisconnect(central)
        guard reconnectDeadline == nil, central === discoveryManager,
              let id = deviceAddress.flatMap(UUID.init(uuidString:)), mayResetReconnect(for: id) else { return }
        armReconnectDeadline(for: id, since: lastSavedReadingAt ?? .now)
    }

    func observeKnownConnectionRequest() {
        assertOnCentral()
        guard reconnectDeadline == nil, !hasFilteredActivity,
              let id = knownPeripheralID, mayResetReconnect(for: id),
              getConnectionStatus() == .connecting else { return }
        // CoreBluetooth can restore a request without reporting when it began.
        lastKnownReconnectAt = .now
        armReconnectDeadline(for: id, since: .now)
    }

    func recordSavedReading(at instant: ContinuousClock.Instant, frameArrivedAt: Date) {
        assertOnCentral()
        lastSavedReadingAt = instant
        let interruptedLink = reconnectDeadline?.peripheralID
        clearReconnectDeadline()
        // The newest Libre 2 sample is timestamped at frame arrival. A retry since then still needs monitoring.
        let retriedSinceFrame = lastKnownReconnectAt.map { $0 > frameArrivedAt } == true
        if let interruptedLink, mayResetReconnect(for: interruptedLink), retriedSinceFrame || getConnectionStatus() != .connected {
            armReconnectDeadline(for: interruptedLink, since: instant)
        }
    }

    private func armReconnectDeadline(for id: UUID, since start: ContinuousClock.Instant) {
        let attempt = UUID()
        let deadline = start + DirectWatchSingleLinkPolicy.knownReconnectWithoutSavedReadingLimit
        let task = Task { [weak self] in
            do { try await ContinuousClock().sleep(until: deadline) } catch { return }
            self?.runOnCentralQueue { [weak self] in
                guard let self, self.isStalledReconnect(attempt) else { return }
                DispatchQueue.main.async { [weak self] in
                    guard let self else { return }
                    self.radio?.reconnectDeadlineReached(attempt, from: self)
                }
            }
        }
        reconnectDeadline = (attempt, id, task)
    }

    func isStalledReconnect(_ attempt: UUID) -> Bool {
        assertOnCentral()
        guard let reconnectDeadline, reconnectDeadline.attempt == attempt else { return false }
        guard mayResetReconnect(for: reconnectDeadline.peripheralID) else {
            clearReconnectDeadline()
            return false
        }
        return true
    }

    private func mayResetReconnect(for id: UUID) -> Bool {
        guard let central = discoveryManager, central.delegate === self, central.state == .poweredOn,
              !central.isScanning, !hasPendingFilteredConnection, deviceAddress == id.uuidString else { return false }
        let status = getConnectionStatus()
        return status == .connected || status == .connecting
            || (status == .disconnected && hasPendingKnownReconnect)
    }

    private func clearReconnectDeadline() {
        reconnectDeadline?.task.cancel()
        reconnectDeadline = nil
    }

    func clearWatchRecoveryForRelease() {
        assertOnCentral()
        clearReconnectDeadline()
        clearConnectionOrigin()
        cancelledFilteredConnection = nil
    }

    override func stopConnectAndRestartScanning(forgetDeviceOnTimeout: Bool) {
        guard let attempt = filteredConnectionAttempt, let deadline = attempt.extendedDeadline else {
            finishConnectionTimeout(forgetDeviceOnTimeout: forgetDeviceOnTimeout)
            return
        }
        guard let central = discoveryManager else { return }
        // Stock fires at five seconds. The selected candidate keeps its original deadline across retries.
        let centralID = ObjectIdentifier(central)
        Task { [weak self, id = attempt.id] in
            do { try await ContinuousClock().sleep(until: deadline) } catch { return }
            self?.runOnCentralQueue { [weak self] in
                guard let self, let central = self.discoveryManager, ObjectIdentifier(central) == centralID,
                      central.delegate === self, central.state == .poweredOn, !central.isScanning,
                      let attempt = self.filteredConnectionAttempt, attempt.id == id,
                      !self.isCancellingFilteredConnection, self.ownsPeripheral(attempt.peripheral) else { return }
                let state = attempt.peripheral.state
                guard state != .connected, self.getConnectionStatus() == state else { return }
                self.finishConnectionTimeout(forgetDeviceOnTimeout: forgetDeviceOnTimeout)
            }
        }
    }

    private func finishConnectionTimeout(forgetDeviceOnTimeout: Bool) {
        let isFilteredTimeout: Bool
        if let peripheral = filteredConnectionAttempt?.peripheral, ownsPeripheral(peripheral),
           let central = discoveryManager, central.delegate === self, central.state == .poweredOn {
            cancelledFilteredConnection = (central, peripheral, peripheral.state != .disconnected)
            isFilteredTimeout = true
            enqueueLog("BLE FDE3 connection timed out; cancelling before discovery")
        } else {
            isFilteredTimeout = false
        }
        clearConnectionOrigin()
        super.stopConnectAndRestartScanning(forgetDeviceOnTimeout: forgetDeviceOnTimeout)
        if isFilteredTimeout, !isCancellingFilteredConnection { resumeFilteredDiscovery() }
    }

    private func isCancelledFilteredConnection(on central: CBCentralManager, peripheral: CBPeripheral) -> Bool {
        cancelledFilteredConnection?.central === central && cancelledFilteredConnection?.peripheral === peripheral
    }

    private func finishFilteredCancellation(on central: CBCentralManager, peripheral: CBPeripheral) {
        guard isCancellingFilteredConnection, peripheral.state == .disconnected else { return }
        cancelledFilteredConnection?.awaitsDisconnect = false
        if central === discoveryManager { resumeFilteredDiscovery() }
    }

    private func resumeFilteredDiscovery() {
        if startFilteredDiscovery() { enqueueLog("BLE FDE3 discovery resumed after cancellation") }
    }

    private func enqueueLog(_ message: String, error: Error? = nil) {
        let result = (error as NSError?).map { " error=\($0.domain)/\($0.code)" } ?? ""
        DispatchQueue.main.async { [journalLog] in journalLog("Libre 2 \(message)\(result)") }
    }

    override func centralManager(_ central: CBCentralManager, didConnect peripheral: CBPeripheral) {
        guard central.delegate === self else { return }
        if isCancelledFilteredConnection(on: central, peripheral: peripheral) {
            if central.state == .poweredOn, peripheral.state == .connected {
                cancelledFilteredConnection?.awaitsDisconnect = true
                central.cancelPeripheralConnection(peripheral)
                enqueueLog("BLE ignored late connection for cancelled FDE3 attempt")
            }
            return
        }
        hasLoggedFragment = false
        hasLoggedFragmentFailure = false
        let state = peripheral.state
        // Stock may adopt an address during restoration or discovery before a connection succeeds.
        if central === discoveryManager, central.state == .poweredOn, state == .connected, ownsPeripheral(peripheral) {
            knownPeripheralID = peripheral.identifier
        }
        let origin: ConnectionOrigin
        if let pendingConnection, pendingConnection.id == peripheral.identifier, central === discoveryManager,
           !central.isScanning, state == .connected, ownsPeripheral(peripheral) {
            origin = pendingConnection.origin
        } else {
            origin = .unattributed
        }
        clearConnectionOrigin()
        let event = state == .connected ? "BLE connected" : "BLE connect callback state=\(state.description())"
        enqueueLog("\(event) origin=\(origin.rawValue)")
        super.centralManager(central, didConnect: peripheral)
    }

    override func centralManager(_ central: CBCentralManager, didFailToConnect peripheral: CBPeripheral, error: Error?) {
        guard central.delegate === self else { return }
        if isCancelledFilteredConnection(on: central, peripheral: peripheral) {
            finishFilteredCancellation(on: central, peripheral: peripheral)
            return
        }
        guard filteredConnectionAttempt?.peripheral !== peripheral || peripheral.state == .disconnected else { return }
        // The original FDE3 deadline still owns this attempt across didFail retries.
        if filteredConnectionAttempt == nil {
            clearConnectionOrigin()
            if peripheral.state == .disconnected, ownsPeripheral(peripheral) {
                recordKnownReconnect(on: central, id: peripheral.identifier)
            }
        }
        enqueueLog("BLE connection failed", error: error)
        super.centralManager(central, didFailToConnect: peripheral, error: error)
    }

    override func centralManager(_ central: CBCentralManager, didDisconnectPeripheral peripheral: CBPeripheral, error: Error?) {
        guard central.delegate === self else { return }
        if isCancelledFilteredConnection(on: central, peripheral: peripheral) {
            finishFilteredCancellation(on: central, peripheral: peripheral)
            return
        }
        guard filteredConnectionAttempt?.peripheral !== peripheral || peripheral.state == .disconnected else { return }
        clearConnectionOrigin()
        enqueueLog("BLE disconnected", error: error)
        super.centralManager(central, didDisconnectPeripheral: peripheral, error: error)
    }

    override func peripheral(_ peripheral: CBPeripheral, didDiscoverServices error: Error?) {
        let found = peripheral.services?.contains { $0.uuid == CBUUID(string: getCBUUID_Service()) } == true
        enqueueLog("BLE services discovered: FDE3=\(found)", error: error)
        super.peripheral(peripheral, didDiscoverServices: error)
    }

    override func peripheral(_ peripheral: CBPeripheral, didDiscoverCharacteristicsFor service: CBService, error: Error?) {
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
