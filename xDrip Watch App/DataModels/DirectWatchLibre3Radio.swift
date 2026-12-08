//
//  DirectWatchLibre3Radio.swift
//  xDrip4iOS Watch app
//
//  Created by Paul Plant on 7/12/26.
//  Copyright © 2026 Johan Degraeve. All rights reserved.
//

// Adapts the shared Libre 3 transmitter to the Watch collector and restores the current grant after relaunch.

import CoreBluetooth
import Foundation

/// Runs the existing Libre 3 transmitter with a Watch-local copy of the cached reconnect credentials.
@MainActor final class DirectWatchLibre3Radio: DirectWatchSingleLinkRadio,
    @preconcurrency BluetoothTransmitterDelegate, @preconcurrency CGMLibre3TransmitterDelegate,
    @preconcurrency CGMTransmitterDelegate {

    private let profile: DirectWatchLibre3Profile
    private let log: @MainActor @Sendable (String) -> Void
    private let onSample: (any DirectWatchSingleLinkRadio, DirectWatchBgReading) -> Void
    private var transmitter: CGMLibre3Transmitter?
    private var retiring: CGMLibre3Transmitter?
    private var stoppedHandle: UUID?
    private var stopped = false
    private var stopping = false
    private var handlingWake = false
    private var poweredOn = false

    var deviceID: String { profile.binding.deviceID }
    var sensorStartDate: Date { profile.sensorStartDate }
    var physicalSensorSessionId: String { profile.physicalSensorSessionID }
    let uploadServices = Set(DirectWatchDexcomProfile.uploadServices)
    private(set) var connection = DirectWatchSingleLinkConnection()
    var onConnectionChange: ((DirectWatchSingleLinkConnection.State) -> Void)?
    var canReset: Bool { poweredOn && !stopping && (transmitter != nil || stopped) }

    init(profile: DirectWatchLibre3Profile, log: @escaping @MainActor @Sendable (String) -> Void,
         onSample: @escaping (any DirectWatchSingleLinkRadio, DirectWatchBgReading) -> Void) {
        self.profile = profile
        self.log = log
        self.onSample = onSample
    }

    static func canResume(_ profile: DirectWatchLibre3Profile) -> Bool {
        guard let record = try? profile.store.load(serial: profile.binding.deviceID) else { return false }
        return profile.matches(record)
    }

    func start() { _ = resume(peripheralID: nil) }

    func resume(peripheralID: UUID?) -> Bool {
        guard transmitter == nil, !stopping else {
            log("Libre 3 Watch start blocked by an existing radio or teardown")
            return false
        }
        guard let record = try? profile.store.load(serial: deviceID), profile.matches(record) else {
            log("Libre 3 Watch start blocked: local pairing missing or does not match the grant")
            return false
        }
        stopped = false
        stoppedHandle = nil
        retiring = nil
        let knownID = peripheralID ?? record.peripheralID.flatMap(UUID.init(uuidString:))
        let name = record.bleAddress?.replacingOccurrences(of: ":", with: "")
        transmitter = CGMLibre3Transmitter(address: knownID?.uuidString, name: name, record: record,
                                          bluetoothTransmitterDelegate: self, libreDelegate: self, cgmDelegate: self,
                                          store: profile.store, restorationIdentifier: "xdrip.watch.libre3.\(deviceID)",
                                          watchDiagnostic: { [log] stage in log("Libre 3 Watch: \(stage)") })
        log("Libre 3 Watch radio started, usingSavedPeripheral=\(knownID != nil)")
        setConnection(knownID == nil ? .scanning : .reconnecting)
        return true
    }

    func handleBluetoothWake(isCurrent: () -> Bool, log: (String) -> Void) async {
        guard isCurrent(), !handlingWake, let transmitter, !stopping else { return }
        handlingWake = true
        log("Libre 3 Watch Bluetooth wake started, authenticated=\(transmitter.isAuthenticated)")
        defer {
            handlingWake = false
            log("Libre 3 Watch Bluetooth wake finished, authenticated=\(transmitter.isAuthenticated)")
        }
        if !transmitter.isAuthenticated { reconnect(transmitter) }
        // Give a system-granted wake a bounded window to finish subscription and authentication.
        for _ in 0..<12 where !Task.isCancelled {
            guard isCurrent(), transmitter === self.transmitter, !transmitter.isAuthenticated else { break }
            do { try await Task.sleep(for: .seconds(1)) } catch { break }
        }
    }

    private func reconnect(_ transmitter: CGMLibre3Transmitter) {
        switch transmitter.getConnectionStatus() {
        case .connected, .connecting:
            break
        case .disconnected where transmitter.deviceAddress != nil:
            transmitter.connect()
        default:
            _ = transmitter.startScanning()
        }
    }

    func readCurrentPeripheralID(_ receive: @escaping @MainActor (UUID) -> Void) {
        guard let address = transmitter?.deviceAddress, let id = UUID(uuidString: address) else { return }
        receive(id)
    }

    /// Manual reset clears the peripheral cache. Automatic recovery retries the same peripheral and pairing.
    func prepareForReset(reconnectingPeripheralID: UUID?) async -> Bool {
        guard canReset, await stopAndConfirm(reconnectingPeripheralID: reconnectingPeripheralID) else { return false }
        if reconnectingPeripheralID != nil { return true }
        do {
            guard var record = try profile.store.load(serial: deviceID), profile.matches(record) else { return false }
            record.peripheralID = nil
            try profile.store.save(record)
        } catch {
            log("Libre 3 Watch reset could not clear the cached peripheral: \((error as NSError).code)")
            return false
        }
        return true
    }

    func startAfterReset(reconnectingPeripheralID: UUID?) -> Bool { resume(peripheralID: reconnectingPeripheralID) }

    func releaseForHandoff(recordStoppedPeripheral: (UUID, DirectWatchStoppedPeripheralEvidence) -> Void) async -> Data? {
        guard await stopAndConfirm(recordHandle: { id in
            recordStoppedPeripheral(id, .init(service: Libre3LibreSensorGATT.serviceUUID.data, unlockCounter: 0))
        }) else { return nil }
        return try? JSONEncoder().encode(profile)
    }

    func stopForRevocation() async {
        _ = await stopAndConfirm()
        // The iPhone retains its original credentials. A revoked Watch copy cannot start a new grant.
        try? profile.store.removeAll()
    }

    private func stopAndConfirm(reconnectingPeripheralID: UUID? = nil, recordHandle: (UUID) -> Void = { _ in }) async -> Bool {
        guard !stopping else { return false }
        stopping = true
        defer { stopping = false }
        if let transmitter {
            let result: (stopped: Bool, id: UUID?) = await withCheckedContinuation { continuation in
                transmitter.runOnCentralQueue {
                    let id = transmitter.deviceAddress.flatMap(UUID.init(uuidString:))
                    if let reconnectingPeripheralID {
                        let state = transmitter.getConnectionStatus()
                        // Keep a recovered or authenticating link if it progressed before teardown.
                        guard id == reconnectingPeripheralID, !transmitter.isScanning(),
                              state == .connecting || state == .disconnected else {
                            continuation.resume(returning: (false, nil))
                            return
                        }
                    }
                    transmitter.prepareForRelease()
                    transmitter.disconnectAndForget()
                    continuation.resume(returning: (true, id))
                }
            }
            guard result.stopped else {
                log("Libre 3 Watch recovery did not stop the radio, reconnect changed")
                return false
            }
            self.transmitter = nil
            retiring = transmitter
            stoppedHandle = result.id
            stopped = true
        }
        guard stopped else { return false }
        if let stoppedHandle {
            // Save the handle before waiting for Core Bluetooth so a relaunch can finish Return.
            recordHandle(stoppedHandle)
            guard await Self.confirmDisconnected(stoppedHandle) else {
                log("Libre 3 Watch disconnect could not be confirmed")
                return false
            }
        }
        log("Libre 3 Watch radio stopped, checkedPeripheral=\(stoppedHandle != nil)")
        retiring = nil
        setConnection(.disconnected)
        return true
    }

    static func confirmDisconnected(_ id: UUID) async -> Bool {
        let observer = CBCentralManager(delegate: nil, queue: .main, options: [CBCentralManagerOptionShowPowerAlertKey: false])
        return await pollDirectWatchBluetoothLink(until: .now + .seconds(5), canContinue: { !Task.isCancelled },
                                               state: { observer.state }) {
            !observer.retrieveConnectedPeripherals(withServices: [Libre3LibreSensorGATT.serviceUUID]).contains { $0.identifier == id }
        }
    }

    private func setConnection(_ state: DirectWatchSingleLinkConnection.State) {
        guard state != connection.state else { return }
        connection.state = state
        connection.connectionTimerStartedAt = state.showsConnectionTimer ? .now : nil
        connection.scanningObservedAt = state == .scanning ? .now : nil
        if state == .connected { connection.lastConnectedAt = .now }
        onConnectionChange?(state)
    }

    func deviceDidUpdateBluetoothState(state: CBManagerState, bluetoothTransmitter: BluetoothTransmitter) {
        guard let transmitter, transmitter === bluetoothTransmitter else { return }
        poweredOn = state == .poweredOn
        log("Libre 3 Watch Core Bluetooth state=\(state.rawValue)")
        if poweredOn {
            if !transmitter.isAuthenticated {
                setConnection(transmitter.deviceAddress == nil ? .scanning : .reconnecting)
                reconnect(transmitter)
            }
        } else {
            setConnection(.unavailable)
        }
    }

    func didConnectTo(bluetoothTransmitter: BluetoothTransmitter) {
        guard let transmitter, transmitter === bluetoothTransmitter, transmitter.isAuthenticated else { return }
        setConnection(.connected)
        log("Libre 3 Watch authentication completed")
    }

    func didDisconnectFrom(bluetoothTransmitter: BluetoothTransmitter) {
        guard bluetoothTransmitter === transmitter else { return }
        setConnection(poweredOn ? .reconnecting : .unavailable)
    }

    func libre3Transmitter(_ transmitter: CGMLibre3Transmitter, updated record: Libre3PairingRecord) {
        guard transmitter === self.transmitter, record.sensorEnded else { return }
        setConnection(.unavailable)
    }

    func cgmTransmitterInfoReceived(glucoseData: inout [GlucoseData], transmitterBatteryInfo: TransmitterBatteryInfo?, sensorAge: TimeInterval?) {
        guard transmitter?.isAuthenticated == true else { return }
        var accepted = 0
        for sample in glucoseData {
            let age = sample.timeStamp.timeIntervalSince(sensorStartDate) / 60
            guard let minute = UInt16(exactly: age), sample.glucoseLevelRaw.isFinite, sample.glucoseLevelRaw > 0 else { continue }
            accepted += 1
            onSample(self, .init(id: "\(physicalSensorSessionId):\(minute)", physicalSensorSessionId: physicalSensorSessionId,
                                 timeStamp: sample.timeStamp,
                                 mgDl: min(sample.glucoseLevelRaw, ConstantsCalibrationAlgorithms.maximumBgReadingCalculatedValueLimit),
                                 overlapWindow: 30, watchCollectedAt: sample.backfilledAt ?? .now,
                                 watchBackfilled: sample.isHistoricalCollection))
        }
        if accepted != glucoseData.count {
            log("Libre 3 Watch rejected \(glucoseData.count - accepted) samples: invalid timestamp or glucose")
        }
    }

    func transmitterNeedsPairing(bluetoothTransmitter: BluetoothTransmitter) {}
    func successfullyPaired() {}
    func pairingFailed() {}
    func error(message: String) {}
    func heartBeat() {}
    func newSensorDetected(sensorStartDate: Date?) {}
    func sensorStopDetected() { setConnection(.unavailable) }
    func sensorNotDetected() {}
    func errorOccurred(xDripError: XdripError) {}
}

/// Both Libre sensors use the collector's existing grant and restart journal.
@MainActor enum DirectWatchLibreRadioFactory: DirectWatchSingleLinkRadioFactory {
    static let restartRecordFileName = DirectWatchLibre2Radio.restartRecordFileName

    static func isValidAdoption(_ adoption: Data, for binding: DirectWatchPolicyControls.Binding) -> Bool {
        if let profile = DirectWatchLibre3Profile.decode(adoption, binding: binding) { return DirectWatchLibre3Radio.canResume(profile) }
        return DirectWatchLibre2Radio.isValidAdoption(adoption, for: binding)
    }

    static func prepare(for binding: DirectWatchPolicyControls.Binding, adoption: Data,
                        log: @escaping @MainActor @Sendable (String) -> Void,
                        onSample: @escaping (any DirectWatchSingleLinkRadio, DirectWatchBgReading) -> Void) -> (any DirectWatchSingleLinkRadio)? {
        if let profile = DirectWatchLibre3Profile.decode(adoption, binding: binding) {
            guard DirectWatchLibre3Radio.canResume(profile) else { return nil }
            return DirectWatchLibre3Radio(profile: profile, log: log, onSample: onSample)
        }
        return DirectWatchLibre2Radio.prepare(for: binding, adoption: adoption, log: log, onSample: onSample)
    }

    static func matchesStoppedPeripheral(_ evidence: DirectWatchStoppedPeripheralEvidence, adoption: Data,
                                         for binding: DirectWatchPolicyControls.Binding) -> Bool {
        if DirectWatchLibre3Profile.decode(adoption, binding: binding) != nil {
            return evidence.service == Libre3LibreSensorGATT.serviceUUID.data && evidence.unlockCounter == 0
        }
        return DirectWatchLibre2Radio.matchesStoppedPeripheral(evidence, adoption: adoption, for: binding)
    }

    static func releaseAfterRestart(adoption: Data, for binding: DirectWatchPolicyControls.Binding,
                                    peripheralID: UUID, evidence: DirectWatchStoppedPeripheralEvidence) async -> Data? {
        if DirectWatchLibre3Profile.decode(adoption, binding: binding) != nil {
            guard matchesStoppedPeripheral(evidence, adoption: adoption, for: binding),
                  await DirectWatchLibre3Radio.confirmDisconnected(peripheralID) else { return nil }
            return adoption
        }
        return await DirectWatchLibre2Radio.releaseAfterRestart(adoption: adoption, for: binding, peripheralID: peripheralID, evidence: evidence)
    }
}
