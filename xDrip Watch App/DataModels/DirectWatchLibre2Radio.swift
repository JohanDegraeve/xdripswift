//
//  DirectWatchLibre2Radio.swift
//  xDrip4iOS Watch app
//
//  Created by Reinier Nederstigt on 5/12/26.
//  Copyright © 2026 Johan Degraeve. All rights reserved.
//

// Owns the Watch transmitter, unlock-counter evidence and reconnect operations for a Libre 2 EU collection grant.

import CoreBluetooth
import CoreFoundation
import Foundation

/// The legacy restart record stores the native evidence using its existing encoded keys.
struct DirectWatchStoppedPeripheralEvidence: Codable, Equatable {
    let service: Data
    let unlockCounter: UInt16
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
    /// Only set for the automatic handoff, where a controller decides on every connect request.
    private var automaticAnchor: DirectWatchAutoHandoff.Anchor?
    private var automaticPeripheralID: UUID?
    private var automaticPhoneNumber: UInt16 = 0
    private var automaticMayUnlock = false
    var onEvent: ((DirectWatchAutoHandoff.RadioEvent) -> Void)?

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
    func start() -> Bool {
        guard transmitter == nil else { return true }
        guard retiringTransmitter == nil else { return false }
        // Also when a file can't be read now, because the iPhone has let go already. The transmitter checks both files before it unlocks.
        let known = Self.highestNumber(for: profile) ?? max(
            Self.numberStore(for: profile).highestReadable(), DirectWatchAutoHandoff.liveWatchNumber(sensorUID: profile.sensorUID))
        let defaults = UserDefaults.standard
        defaults.libreSensorUID = profile.sensorUID
        defaults.librePatchInfo = profile.patchInfo
        defaults.libreActiveSensorUnlockCode = profile.unlockCode
        // Keep the reservation if watchOS interrupted the same sensor's previous grant.
        defaults.libreActiveSensorUnlockCount = profile.startingCounter(reserved: known)
        defaults.libre1DerivedAlgorithmParameters = profile.parameters
        startTransmitter(peripheralID: nil)
        return true
    }

    /// Validate the local provisions before opening the stock central, which owns future counter advances.
    func resume(peripheralID: UUID?) -> Bool {
        guard transmitter == nil, retiringTransmitter == nil, let counter = Self.provisionedCounter(for: profile) else { return false }
        UserDefaults.standard.libreActiveSensorUnlockCount = counter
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
        let reserved = max(counter, numberStore(for: profile).highestReadable())
        guard profile.acceptsUnlockCounter(reserved) else { return nil }
        return reserved
    }

    nonisolated private static func numberStore(for profile: DirectWatchLibre2Profile) -> DirectWatchAutoHandoff.NumberStore {
        .init(directory: counterURL(for: profile).deletingLastPathComponent(), sensorUID: profile.sensorUID, unlockCode: profile.unlockCode)
    }

    nonisolated fileprivate static func counterURL(for profile: DirectWatchLibre2Profile) -> URL {
        DirectWatchAutoHandoff.manualNumberURL(directory: FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0],
                                                sensorUID: profile.sensorUID, unlockCode: profile.unlockCode)
    }

    /// Nil while it can't be read. The sensor refuses a number that is lower than an earlier one.
    nonisolated private static func highestNumber(for profile: DirectWatchLibre2Profile) -> UInt16? {
        try? DirectWatchAutoHandoff.highestWatchNumber(directory: counterURL(for: profile).deletingLastPathComponent(),
                                                        sensorUID: profile.sensorUID, unlockCode: profile.unlockCode).number
    }

    nonisolated private static func provisionedNumber(_ key: UserDefaults.Key, in defaults: UserDefaults) -> Double? {
        guard let number = defaults.object(forKey: key.rawValue) as? NSNumber,
              CFGetTypeID(number) != CFBooleanGetTypeID() else { return nil }
        return number.doubleValue
    }

    private func startTransmitter(peripheralID: UUID?) {
        hasLoggedDecodedCallback = false
        if let automaticAnchor {
            transmitter = DirectWatchAutoHandoffTransmitter(peripheralID: peripheralID, profile: profile, anchor: automaticAnchor,
                                                             phoneNumber: automaticPhoneNumber, mayUnlock: automaticMayUnlock, radio: self, log: log)
            return
        }
        transmitter = DirectWatchLibre2DiagnosticTransmitter(peripheralID: peripheralID, profile: profile, radio: self, log: log)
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
        guard var state = await bluetoothWakeState(of: currentTransmitter)?.state, canRecover() else { return }
        if state == .knownIdle {
            // Stock connect enqueues its own work. Submit it before yielding to a handoff.
            currentTransmitter()?.connect()
            log("Libre 2 Bluetooth wake: known peripheral connect requested")
            guard let observed = await bluetoothWakeState(of: currentTransmitter)?.state, canRecover() else { return }
            state = observed
        }
        if state.isIdle {
            // The stock virtual fallback enters the NFC path. Inspect link activity before requesting BLE discovery.
            guard let (observed, requestedScan) = await bluetoothWakeState(of: currentTransmitter, scanIfIdle: true),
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

        init(transmitter: CGMLibre2Transmitter) {
            switch transmitter.getConnectionStatus() {
            case .connected: self = .connected
            case .connecting: self = .connecting
            case .disconnecting: self = .disconnecting
            case .disconnected, nil:
                if transmitter.isScanning() { self = .scanning }
                else { self = transmitter.deviceAddress == nil ? .unknownIdle : .knownIdle }
            @unknown default: self = .unavailable
            }
        }
    }

    private func bluetoothWakeState(
        of currentTransmitter: () -> DirectWatchLibre2DiagnosticTransmitter?, scanIfIdle: Bool = false
    ) async -> (state: BluetoothWakeState, requestedScan: Bool)? {
        let advertisementName = profile.advertisementName
        return await withCheckedContinuation { continuation in
            // Authorize and enqueue on main so teardown cannot be queued between them.
            guard let transmitter = currentTransmitter() else { return continuation.resume(returning: nil) }
            transmitter.runOnCentralQueue { [weak transmitter] in
                guard let transmitter else { return continuation.resume(returning: nil) }
                let state = BluetoothWakeState(transmitter: transmitter)
                guard scanIfIdle, state.isIdle else {
                    continuation.resume(returning: (state, false))
                    return
                }
                if state == .unknownIdle { transmitter.updateExpectedDeviceName(name: advertisementName) }
                let requestedScan = transmitter.startFilteredDiscovery()
                continuation.resume(returning: (BluetoothWakeState(transmitter: transmitter), requestedScan))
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

    var canReset: Bool {
        bluetoothIsPoweredOn && (transmitter != nil || (retiringTransmitter != nil && releasedPeripheral != nil))
    }

    func retryStalledReconnect(peripheralID: UUID) async -> Bool {
        guard bluetoothIsPoweredOn, let transmitter, !UserDefaults.standard.suppressUnLockPayLoad,
              Self.provisionedCounter(for: profile) != nil else { return false }
        return await transmitter.retryKnownPeripheralConnection(peripheralID)
    }

    /// Keep the grant and unlock counter. Confirm the old link is down before replacing the radio.
    func prepareForReset() async -> Bool {
        guard canReset else { return false }
        if transmitter != nil {
            guard await captureStoppedPeripheral(requiresAddress: releasedPeripheral == nil, forReset: true) else { return false }
            if transmitter != nil { return true }
        }
        guard let releasedPeripheral else { return false }
        return await Self.verifyDisconnected((releasedPeripheral.id, releasedPeripheral.service))
    }

    func startAfterReset() -> Bool {
        if let transmitter {
            guard bluetoothIsPoweredOn else { return false }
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
        retiringTransmitter = nil
        bluetoothIsPoweredOn = false
        updateConnectionState(.reconnecting, restartsTimer: true)
        restoresKnownPeripheral = false
        startTransmitter(peripheralID: nil)
        return true
    }

    private func captureStoppedPeripheral(requiresAddress: Bool, forReset: Bool = false) async -> Bool {
        guard let transmitter, let stopped = await stopTransmitter(requiresAddress: requiresAddress, forReset: forReset) else { return false }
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

    private func stopTransmitter(requiresAddress: Bool, forReset: Bool = false) async -> TransmitterStop? {
        guard let transmitter else { return nil }
        let stopped: TransmitterStop? = await withCheckedContinuation { continuation in
            transmitter.runOnCentralQueue { [profile] in
                let id = transmitter.deviceAddress.flatMap(UUID.init(uuidString:))
                // Stock F001 advances the counter on this queue.
                if forReset, UserDefaults.standard.suppressUnLockPayLoad || Self.provisionedCounter(for: profile) == nil {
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
                transmitter.prepareForRelease()
                transmitter.disconnectAndForget()
                continuation.resume(returning: .stopped(id: id, hadPeripheral: hadPeripheral))
            }
        }
        guard self.transmitter === transmitter, let stopped else { return nil }
        if case .retainedForDiscovery = stopped { return stopped }

        self.transmitter = nil
        retiringTransmitter = transmitter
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
        return await pollDirectWatchBluetoothLink(until: deadline, canContinue: { !Task.isCancelled }, state: { observer.state }) {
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
            } else if restoresKnownPeripheral, transmitter.getConnectionStatus() == nil {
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
            let peripheralState = transmitter?.getConnectionStatus()
            let isScanning = transmitter?.isScanning() == true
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
                let state: DirectWatchSingleLinkConnection.State = switch (peripheralState, isScanning) {
                case (.connected, _): .connected
                case (_, true): .scanning
                default: hasKnownLink ? .reconnecting : .waiting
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
        guard let newest = glucoseData.first, let sensorAge,
              newest.glucoseLevelRaw.isFinite, newest.glucoseLevelRaw > 0,
              newest.timeStamp.timeIntervalSince1970.isFinite,
              let frameSensorMinute = UInt16(exactly: sensorAge / 60),
              Double(frameSensorMinute) >= ConstantsMaster.minimumSensorWarmUpRequiredInMinutes else {
            if isFirstDecodedCallback { log("Libre 2 first decoded callback: sample rejected by Watch validation") }
            return
        }
        if isFirstDecodedCallback { log("Libre 2 first decoded callback: sample passed Watch validation") }
        for sample in glucoseData {
            guard sample.glucoseLevelRaw.isFinite, sample.glucoseLevelRaw > 0,
                  let minute = Libre2BLEUtilities.sensorMinute(for: sample.timeStamp, newestReadingAt: newest.timeStamp,
                                                              frameSensorMinute: frameSensorMinute),
                  Double(minute) >= ConstantsMaster.minimumSensorWarmUpRequiredInMinutes else { continue }
            // An automatic handoff keeps the first value of each minute. One of the next frames has the real one.
            if automaticPeripheralID != nil, sample.isReconstructed { continue }
            onSample(self, DirectWatchBgReading(
                id: profile.readingIDPrefix + String(minute),
                physicalSensorSessionId: profile.physicalSensorSessionId,
                timeStamp: sample.timeStamp,
                mgDl: min(sample.glucoseLevelRaw, ConstantsCalibrationAlgorithms.maximumBgReadingCalculatedValueLimit),
                overlapWindow: 30, // Half the one-minute native cadence, in seconds.
                watchCollectedAt: sample.backfilledAt ?? collectedAt,
                watchBackfilled: sample.isHistoricalCollection
            ))
        }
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
        if observedConnection.state == .connected { updateConnectionState(.reconnecting) }
        observeConnection()
    }

    func transmitterNeedsPairing(bluetoothTransmitter: BluetoothTransmitter) {}
    func successfullyPaired() {}
    func pairingFailed() {}
    func error(message: String) {}
    func heartBeat() {}
    func received(serialNumber: String, from cGMLibre2Transmitter: CGMLibre2Transmitter) {}
    /// Called after all samples of a frame.
    func received(sensorTimeInMinutes: Int, from cGMLibre2Transmitter: CGMLibre2Transmitter) {
        if cGMLibre2Transmitter === transmitter { onEvent?(.frameFinished) }
    }
    func newSensorDetected(sensorStartDate: Date?) {}
    func sensorStopDetected() {}
    func sensorNotDetected() {}
    func errorOccurred(xDripError: XdripError) {}
}

// MARK: - Automatic handoff

extension DirectWatchLibre2Radio: DirectWatchAutoHandoffRadio {
    static func automatic(
        profile data: Data, peripheralID: UUID, log: @escaping @MainActor @Sendable (String) -> Void
    ) -> (any DirectWatchAutoHandoffRadio)? {
        guard !UserDefaults.standard.suppressUnLockPayLoad,
              let profile = try? JSONDecoder().decode(DirectWatchLibre2Profile.self, from: data),
              profile.matches(profile.binding) else { return nil }
        let radio = DirectWatchLibre2Radio(profile: profile, log: log) { radio, reading in
            (radio as? DirectWatchLibre2Radio)?.onEvent?(.sample(reading))
        }
        radio.automaticPeripheralID = peripheralID
        return radio
    }

    func begin(anchor: DirectWatchAutoHandoff.Anchor, phoneNumber: UInt16, mayUnlock: Bool) {
        guard transmitter == nil, retiringTransmitter == nil else { return }
        (automaticAnchor, automaticPhoneNumber, automaticMayUnlock) = (anchor, phoneNumber, mayUnlock)
        restoresKnownPeripheral = true
        if mayUnlock { provision() }
        startTransmitter(peripheralID: automaticPeripheralID)
    }

    private func provision() {
        let defaults = UserDefaults.standard
        // Without the files, the transmitter doesn't unlock.
        let known = Self.highestNumber(for: profile) ?? DirectWatchAutoHandoff.liveWatchNumber(sensorUID: profile.sensorUID)
        defaults.libreSensorUID = profile.sensorUID
        defaults.librePatchInfo = profile.patchInfo
        defaults.libreActiveSensorUnlockCode = profile.unlockCode
        defaults.libreActiveSensorUnlockCount = profile.startingCounter(reserved: known)
        defaults.libre1DerivedAlgorithmParameters = profile.parameters
    }

    private var automaticTransmitter: DirectWatchAutoHandoffTransmitter? { transmitter as? DirectWatchAutoHandoffTransmitter }

    func update(anchor: DirectWatchAutoHandoff.Anchor, phoneNumber: UInt16) { automaticTransmitter?.update(anchor: anchor, phoneNumber: phoneNumber) }
    func stopUnlocking() { automaticTransmitter?.stopUnlocking() }
    func checkConnection() { automaticTransmitter?.checkConnection() }
    func requestConnection(startDelay: Int) { automaticTransmitter?.submitRequest(startDelay: startDelay) }
    func disconnect() { transmitter?.disconnect() }

    func end() async {
        await stopForRevocation()
        // Keep the Bluetooth manager until watchOS has handled the cancelled request.
        try? await Task.sleep(for: .seconds(2))
    }
}

/// Reports what happens, and leaves each connect request to the controller. It never scans.
private final class DirectWatchAutoHandoffTransmitter: DirectWatchLibre2DiagnosticTransmitter {
    private let report: @Sendable (DirectWatchAutoHandoff.RadioEvent) -> Void
    // Only used on the Bluetooth queue.
    private var anchor: DirectWatchAutoHandoff.Anchor
    private var phoneNumber: UInt16
    /// False when it may only cancel a request. It never becomes true again.
    private var mayUnlock: Bool
    private var target: CBPeripheral?
    private var hasConnectedSinceLaunch = false
    private var hasFoundCharacteristics = false
    /// Hundreds of messages of the iPhone can arrive at once, and each one checks the link. watchOS ends an app that needs more than
    /// 2 seconds of processor time for them.
    private var isCheckWaiting = false

    init(peripheralID: UUID?, profile: DirectWatchLibre2Profile, anchor: DirectWatchAutoHandoff.Anchor, phoneNumber: UInt16, mayUnlock: Bool,
         radio: DirectWatchLibre2Radio, log: @escaping @MainActor @Sendable (String) -> Void) {
        self.anchor = anchor
        self.phoneNumber = phoneNumber
        self.mayUnlock = mayUnlock
        report = { [weak radio] event in DispatchQueue.main.async { radio?.onEvent?(event) } }
        // One identifier for every sensor, so that a request left by an earlier one is found and cancelled.
        super.init(peripheralID: peripheralID, profile: profile, radio: radio, restorationIdentifier: "xdrip.watch.auto-handoff", log: log)
    }

    func update(anchor: DirectWatchAutoHandoff.Anchor, phoneNumber: UInt16) {
        runOnCentralQueue { [weak self] in
            self?.anchor = anchor
            self?.phoneNumber = phoneNumber
        }
    }

    func stopUnlocking() {
        runOnCentralQueue { [weak self] in self?.mayUnlock = false }
    }

    func checkConnection() {
        runOnCentralQueue { [weak self] in
            guard let self, !self.isCheckWaiting, let target = self.target, self.discoveryManager?.state == .poweredOn else { return }
            self.isCheckWaiting = true
            self.report(.requestNeeded(.init(target.state)))
            // After the controller handled the report, and after the request it may have submitted.
            DispatchQueue.main.async { [weak self] in
                self?.runOnCentralQueue { [weak self] in self?.isCheckWaiting = false }
            }
        }
    }

    func submitRequest(startDelay: Int) {
        runOnCentralQueue { [weak self] in
            // A pending request must not be submitted twice.
            guard let self, self.mayUnlock, let target = self.target, target.state == .disconnected,
                  let central = self.discoveryManager, central.state == .poweredOn else { return }
            self.submitConnection(to: target, using: central, startDelay: startDelay)
        }
    }

    override func requestConnection(to peripheral: CBPeripheral, using central: CBCentralManager) {
        target = peripheral
        // A connection kept by watchOS during a relaunch has no connect callback.
        if mayUnlock, peripheral.state == .connected, !hasFoundCharacteristics {
            peripheral.discoverServices([CBUUID(string: getCBUUID_Service())])
        }
        report(.requestNeeded(.init(peripheral.state)))
    }

    override func startScanning() -> BluetoothTransmitter.startScanningResult {
        report(.sensorUnknown)
        return .other(reason: "the automatic handoff never scans")
    }

    override func startFilteredDiscovery() -> Bool {
        report(.sensorUnknown)
        return false
    }

    override func centralManagerDidUpdateState(_ central: CBCentralManager) {
        if central.state != .poweredOn { hasFoundCharacteristics = false }
        report(.bluetooth(isOn: central.state == .poweredOn))
        super.centralManagerDidUpdateState(central)
    }

    override func centralManager(_ central: CBCentralManager, didConnect peripheral: CBPeripheral) {
        hasConnectedSinceLaunch = true
        hasFoundCharacteristics = false
        report(.connected)
        guard mayUnlock else { return central.cancelPeripheralConnection(peripheral) }
        super.centralManager(central, didConnect: peripheral)
    }

    override func centralManager(_ central: CBCentralManager, didFailToConnect peripheral: CBPeripheral, error: Error?) {
        report(.failed(DirectWatchAutoHandoff.describe(error)))
        super.centralManager(central, didFailToConnect: peripheral, error: error)
    }

    override func centralManager(_ central: CBCentralManager, didDisconnectPeripheral peripheral: CBPeripheral, error: Error?) {
        hasFoundCharacteristics = false
        // Before the stock class asks for a new connection, which is reported after this.
        report(.disconnected(DirectWatchAutoHandoff.describe(error)))
        super.centralManager(central, didDisconnectPeripheral: peripheral, error: error)
    }

    override func peripheral(_ peripheral: CBPeripheral, didDiscoverCharacteristicsFor service: CBService, error: Error?) {
        // Services can be discovered twice after a relaunch. A second unlock would use up another number.
        guard mayUnlock, !hasFoundCharacteristics else { return }
        let receive = service.characteristics?.first { $0.uuid == CBUUID(string: getCBUUID_Receive()) }
        hasFoundCharacteristics = receive != nil
        // The sensor is still sending after a relaunch, and its frames can be read without a new unlock.
        if !hasConnectedSinceLaunch, receive?.isNotifying == true { return report(.stillStreaming) }
        super.peripheral(peripheral, didDiscoverCharacteristicsFor: service, error: error)
    }

    override func nextUnlockCounter(after current: UInt16, sensorUID: Data) -> UInt16? {
        guard mayUnlock else { return nil }
        switch numbers.reserve(otherKnownNumber: max(current, phoneNumber), anchor: anchor, at: Date(), device: .watch) {
        case .success(let reservation):
            report(.numberReserved(reservation.number, previous: current))
            return reservation.number
        case .failure(let refusal):
            report(.numberRefused(refusal, previous: current))
            return nil
        }
    }
}

private extension DirectWatchAutoHandoff.LinkState {
    init(_ state: CBPeripheralState) {
        switch state {
        case .connected: self = .connected
        case .connecting: self = .connecting
        case .disconnecting: self = .disconnecting
        default: self = .disconnected
        }
    }
}

/// Adds Watch discovery and diagnostics on the stock transmitter's central queue.
private class DirectWatchLibre2DiagnosticTransmitter: CGMLibre2Transmitter {
    private enum ConnectionOrigin: String {
        case filteredDiscovery = "FDE3 discovery"
        case knownPeripheralReconnect = "known-peripheral reconnect"
        case unattributed
    }

    private let journalLog: @MainActor @Sendable (String) -> Void
    private let counterURL: URL
    fileprivate let numbers: DirectWatchAutoHandoff.NumberStore
    private let writeUUID = CBUUID(string: "F001")
    fileprivate weak var discoveryManager: CBCentralManager?
    private var filteredDiscoveryActive = false
    private var pendingConnection: (id: UUID, origin: ConnectionOrigin)?
    private var hasLoggedFragment = false
    private var hasLoggedFragmentFailure = false
    /// No unlock number was available, for example because its file can't be read before the first unlock of the Watch.
    private var waitsBeforeConnection = false

    init(
        peripheralID: UUID?, profile: DirectWatchLibre2Profile, radio: DirectWatchLibre2Radio,
        restorationIdentifier: String? = nil, log: @escaping @MainActor @Sendable (String) -> Void
    ) {
        journalLog = log
        counterURL = DirectWatchLibre2Radio.counterURL(for: profile)
        numbers = .init(directory: counterURL.deletingLastPathComponent(), sensorUID: profile.sensorUID, unlockCode: profile.unlockCode)
        super.init(
            address: peripheralID?.uuidString, name: nil, bluetoothTransmitterDelegate: radio, cGMLibre2TransmitterDelegate: radio,
            sensorSerialNumber: profile.binding.deviceID, cGMTransmitterDelegate: radio,
            nonFixedSlopeEnabled: profile.nonFixedSlopeEnabled, webOOPEnabled: profile.webOOPEnabled,
            restorationIdentifier: restorationIdentifier ?? "xdrip.watch.libre2.\(profile.binding.deviceID)"
        )
    }

    /// After a relaunch, the current number can come from older settings.
    override func nextUnlockCounter(after current: UInt16, sensorUID: Data) -> UInt16? {
        let number = numbers.nextManualNumber(after: current)
        waitsBeforeConnection = number == nil
        return number
    }

    /// Without a pause, it would connect and disconnect all the time.
    override var connectionStartDelay: Int { waitsBeforeConnection ? 60 : 0 }

    override func reserveNextUnlockCounter(_ counter: UInt16) -> Bool {
        do {
            try FileManager.default.createDirectory(at: counterURL.deletingLastPathComponent(), withIntermediateDirectories: true)
            try JSONEncoder().encode(counter).write(to: counterURL, options: .atomic)
            return super.reserveNextUnlockCounter(counter)
        } catch {
            waitsBeforeConnection = true
            return false
        }
    }

    /// Returns true when the stock central receives a service-filtered scan request.
    @discardableResult
    func startFilteredDiscovery() -> Bool {
        assertOnCentral()
        guard let discoveryManager, discoveryManager.delegate === self,
              discoveryManager.state == .poweredOn, !discoveryManager.isScanning else { return false }
        let connectionStatus = getConnectionStatus()
        guard connectionStatus == nil || connectionStatus == .disconnected else { return false }
        let service = getCBUUID_Service()
        // A retained handle can still get a callback from an earlier request.
        filteredDiscoveryActive = pendingConnection == nil || connectionStatus == nil
        pendingConnection = nil
        discoveryManager.scanForPeripherals(withServices: [CBUUID(string: service)], options: scanOptions())
        enqueueLog("BLE discovery submitted for \(service)")
        return true
    }

    override func centralManagerDidUpdateState(_ central: CBCentralManager) {
        discoveryManager = central
        clearConnectionOrigin()
        super.centralManagerDidUpdateState(central)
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
        clearConnectionOrigin()
        super.centralManager(central, willRestoreState: dict)
    }

    private func clearConnectionOrigin() {
        filteredDiscoveryActive = false
        pendingConnection = nil
    }

    private func ownsPeripheral(_ peripheral: CBPeripheral) -> Bool {
        peripheral.delegate === self && deviceAddress == peripheral.identifier.uuidString
    }

    override func centralManager(
        _ central: CBCentralManager, didDiscover peripheral: CBPeripheral, advertisementData: [String: Any], rssi RSSI: NSNumber
    ) {
        let isFilteredDiscovery = filteredDiscoveryActive && central === discoveryManager && central.isScanning
        let connectionStatus = getConnectionStatus()
        let mayAccept = isFilteredDiscovery && pendingConnection == nil
            && (connectionStatus == nil || connectionStatus == .disconnected)
            && (peripheral.state == .disconnected || peripheral.state == .connected)
        // Stock can call didConnect inline. Arm provisionally and let that callback validate and consume the marker.
        if mayAccept { pendingConnection = (peripheral.identifier, .filteredDiscovery) }
        super.centralManager(central, didDiscover: peripheral, advertisementData: advertisementData, rssi: RSSI)
        if isFilteredDiscovery, !central.isScanning { filteredDiscoveryActive = false }
        if mayAccept, central.isScanning || !ownsPeripheral(peripheral) { pendingConnection = nil }
    }

    private func recordKnownReconnect(on central: CBCentralManager, id: UUID) {
        guard central === discoveryManager, central.delegate === self, central.state == .poweredOn,
              !central.isScanning, getConnectionStatus() == .disconnected, deviceAddress == id.uuidString else { return }
        pendingConnection = (id, .knownPeripheralReconnect)
    }

    override func reconnectAfterDisconnect(_ central: CBCentralManager) {
        // Stock reconnects its retained peripheral, which can differ from the disconnect callback's peripheral.
        if let id = deviceAddress.flatMap(UUID.init(uuidString:)) { recordKnownReconnect(on: central, id: id) }
        super.reconnectAfterDisconnect(central)
    }

    override func stopConnectAndRestartScanning(forgetDeviceOnTimeout: Bool) {
        clearConnectionOrigin()
        super.stopConnectAndRestartScanning(forgetDeviceOnTimeout: forgetDeviceOnTimeout)
    }

    private func enqueueLog(_ message: String, error: Error? = nil) {
        let result = (error as NSError?).map { " error=\($0.domain)/\($0.code)" } ?? ""
        DispatchQueue.main.async { [journalLog] in journalLog("Libre 2 \(message)\(result)") }
    }

    override func centralManager(_ central: CBCentralManager, didConnect peripheral: CBPeripheral) {
        hasLoggedFragment = false
        hasLoggedFragmentFailure = false
        let state = peripheral.state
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
        clearConnectionOrigin()
        if peripheral.state == .disconnected, ownsPeripheral(peripheral) {
            recordKnownReconnect(on: central, id: peripheral.identifier)
        }
        enqueueLog("BLE connection failed", error: error)
        // The delay may be the reason.
        waitsBeforeConnection = false
        super.centralManager(central, didFailToConnect: peripheral, error: error)
    }

    override func centralManager(_ central: CBCentralManager, didDisconnectPeripheral peripheral: CBPeripheral, error: Error?) {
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
