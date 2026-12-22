//
//  DirectWatchLibre3Phone.swift
//  xdripswift
//
//  Created by Paul Plant on 7/12/26.
//  Copyright © 2026 Johan Degraeve. All rights reserved.
//

// Hands off the iPhone Libre 3 link while retaining its paired sensor identity for Return.

import CoreBluetooth
import CoreData
import Foundation

/// The phone retains its own pairing. A transfer carries only a non-secret profile in the journal.
@MainActor final class DirectWatchLibre3Phone: DirectWatchSingleLinkPhone {
    typealias HandoffError = DirectWatchSingleLinkPolicy.HandoffError

    static func readSelection(
        for peripheralID: NSManagedObjectID, in context: NSManagedObjectContext,
        watchID: String, readActiveSensor: () -> Sensor?
    ) -> (source: DirectWatchSingleLinkSelection, sensor: Sensor?) {
        let peripheral = try? context.existingObject(with: peripheralID) as? Libre3
        let sensor = readActiveSensor()
        guard UserDefaults.standard.isMaster, let peripheral, !peripheral.isDeleted, !peripheral.isInserted,
              !peripheral.blePeripheral.isDeleted,
              let serial = peripheral.blePeripheral.sensorSerialNumber, !serial.isEmpty,
              let sensor, !sensor.isDeleted, sensor.endDate == nil, !sensor.id.isEmpty else {
            return (.init(binding: nil, peripheral: peripheral), sensor)
        }
        let binding = DirectWatchPolicyControls.Binding(watchID: watchID, deviceID: serial, sensorSessionID: sensor.id)
        return (.init(binding: binding, peripheral: peripheral), sensor)
    }

    static func activePeripheralID(manager: BluetoothPeripheralManaging) -> NSManagedObjectID? {
        guard let transmitter = manager.getCGMTransmitter() as? CGMLibre3Transmitter,
              transmitter.isAuthenticated, transmitter.getConnectionStatus() == .connected,
              let peripheral = manager.getBluetoothPeripheral(for: transmitter) as? Libre3, peripheral.blePeripheral.shouldconnect,
              let record = try? Libre3CredentialStore().load(serial: transmitter.sensorSerial),
              DirectWatchLibre3Profile(binding: .init(watchID: "", deviceID: transmitter.sensorSerial, sensorSessionID: ""),
                                      record: record) != nil else { return nil }
        return peripheral.objectID
    }

    static func savedPeripheralID(for peripheralURI: @autoclosure () -> URL?, coreDataManager: CoreDataManager) -> NSManagedObjectID? {
        DirectWatchLibre2Phone.savedPeripheralID(for: peripheralURI(), coreDataManager: coreDataManager)
    }

    static func verifiedSessionID(
        _ source: DirectWatchSingleLinkSource, for binding: DirectWatchPolicyControls.Binding, coreDataManager: CoreDataManager,
        readSelection: (NSManagedObjectID) -> DirectWatchSingleLinkSelection?
    ) -> String? {
        guard let peripheralID = savedPeripheralID(for: source.peripheralID, coreDataManager: coreDataManager),
              let selection = readSelection(peripheralID), selection.binding == binding,
              let peripheral = selection.peripheral as? Libre3, UUID(uuidString: peripheral.blePeripheral.address) == source.address,
              let profile = DirectWatchLibre3Profile.decode(source.profileData, binding: binding),
              let record = try? Libre3CredentialStore().load(serial: binding.deviceID), profile.matches(record) else { return nil }
        return profile.physicalSensorSessionID
    }

    static func importableReadings(
        _ readings: [DirectWatchBgReading], source: DirectWatchSingleLinkSource, binding: DirectWatchPolicyControls.Binding,
        sensorStartDate: () -> Date, watchReleaseReceivedAt: Date?, coreDataManager: CoreDataManager,
        readSelection: (NSManagedObjectID) -> DirectWatchSingleLinkSelection?
    ) -> DirectWatchImportBatch? {
        guard let sessionID = verifiedSessionID(source, for: binding, coreDataManager: coreDataManager, readSelection: readSelection),
              let profile = DirectWatchLibre3Profile.decode(source.profileData, binding: binding) else { return nil }
        let deadline = Date().addingTimeInterval(60)
        let releaseCeiling = watchReleaseReceivedAt?.addingTimeInterval(60)
        let accepted = readings.filter { reading in
            let minute = reading.timeStamp.timeIntervalSince(profile.sensorStartDate) / 60
            guard let lifeCount = UInt16(exactly: minute),
                  reading.id == "\(sessionID):\(lifeCount)",
                  reading.overlapWindow == 30,
                  reading.matchesImportSession(sessionID, latestAllowedMeasurement: deadline,
                                              earliestAllowedMeasurement: sensorStartDate().addingTimeInterval(-60)),
                  reading.mgDl > 0, reading.mgDl <= ConstantsCalibrationAlgorithms.maximumBgReadingCalculatedValueLimit else { return false }
            guard let releaseCeiling else { return true }
            guard let collectedAt = reading.watchCollectedAt else { return false }
            return collectedAt <= releaseCeiling && reading.timeStamp <= releaseCeiling
        }
        return .init(readings: accepted, source: .init(transmitterType: .Libre3, deviceName: binding.deviceID), historyOnly: releaseCeiling != nil)
    }

    let source: DirectWatchSingleLinkSource
    private let profile: DirectWatchLibre3Profile
    private let phoneSensorStartDate: Date
    private let peripheral: Libre3
    private let manager: BluetoothPeripheralManaging
    private let captured: CGMLibre3Transmitter?
    private var releasing = false
    private lazy var observer = CBCentralManager(delegate: nil, queue: .main, options: [CBCentralManagerOptionShowPowerAlertKey: false])

    init(
        for selection: DirectWatchSingleLinkSelection.Peripheral, manager: BluetoothPeripheralManaging,
        binding: DirectWatchPolicyControls.Binding, sensorStartDate: Date,
        savedSource: DirectWatchSingleLinkSource?, direction: DirectWatchPolicyControls.Direction
    ) throws {
        guard let peripheral = selection as? Libre3, let address = UUID(uuidString: peripheral.blePeripheral.address),
              let record = try Libre3CredentialStore().load(serial: binding.deviceID),
              let profile = DirectWatchLibre3Profile(binding: binding, record: record),
              abs(profile.sensorStartDate.timeIntervalSince(sensorStartDate)) <= 120 else { throw HandoffError.unavailable }
        let captured = manager.getBluetoothTransmitter(for: peripheral, createANewOneIfNecesssary: false) as? CGMLibre3Transmitter
        if let savedSource {
            guard savedSource.address == address, savedSource.service == Libre3LibreSensorGATT.serviceUUID.uuidString,
                  DirectWatchLibre3Profile.decode(savedSource.profileData, binding: binding) == profile else { throw HandoffError.unavailable }
            source = savedSource
        } else {
            guard direction == .toWatch, peripheral.blePeripheral.shouldconnect,
                  let captured, captured.isAuthenticated, captured.getConnectionStatus() == .connected else { throw HandoffError.unavailable }
            source = .init(peripheralID: peripheral.objectID.uriRepresentation(), address: address,
                           service: Libre3LibreSensorGATT.serviceUUID.uuidString, profileData: try JSONEncoder().encode(profile))
        }
        self.profile = profile
        self.peripheral = peripheral
        self.manager = manager
        self.captured = captured
        self.phoneSensorStartDate = sensorStartDate
    }

    func provisioning(for id: DirectWatchPolicyControls.Grant.ID) throws -> Data {
        guard id.standby.binding == profile.binding,
              var record = try Libre3CredentialStore().load(serial: profile.binding.deviceID),
              profile.matches(record) else { throw HandoffError.unavailable }
        record.peripheralID = nil
        record.identityVersion = nil
        record.identityLabel = nil
        return try JSONEncoder().encode(DirectWatchLibre3Profile.Provisioning(grant: id, record: record))
    }

    private var transmitter: BluetoothTransmitter? {
        manager.getBluetoothTransmitter(for: peripheral, createANewOneIfNecesssary: false)
    }

    private var isIdle: Bool { transmitter == nil && manager.getCGMTransmitter() == nil }
    private var hasRestoredTransmitter: Bool {
        guard let restored = transmitter as? CGMLibre3Transmitter,
              restored === manager.getCGMTransmitter() as? CGMLibre3Transmitter else { return false }
        return restored.sensorSerial == profile.binding.deviceID
    }
    private var competingCGM: Bool {
        manager.getBluetoothPeripherals().contains {
            $0.blePeripheral.objectID != peripheral.blePeripheral.objectID
                && $0.bluetoothPeripheralType().category() == .CGM && $0.blePeripheral.shouldconnect
        }
    }

    var canRestoreDisabledPhoneLink: Bool { !peripheral.blePeripheral.shouldconnect && isIdle && !competingCGM }
    var isPhoneLinkAvailableForAdoption: Bool {
        !competingCGM && (isIdle || (peripheral.blePeripheral.shouldconnect && hasRestoredTransmitter))
    }

    func matchesSource(sensorStartDate: Date?) -> Bool {
        guard !Task.isCancelled, !peripheral.isDeleted, !peripheral.blePeripheral.isDeleted,
              peripheral.objectID.uriRepresentation() == source.peripheralID,
              peripheral.blePeripheral.sensorSerialNumber == profile.binding.deviceID,
              UUID(uuidString: peripheral.blePeripheral.address) == source.address,
              sensorStartDate == phoneSensorStartDate,
              let record = try? Libre3CredentialStore().load(serial: profile.binding.deviceID) else { return false }
        return profile.matches(record)
    }

    func isCurrent(sensorStartDate: Date?) -> Bool {
        guard matchesSource(sensorStartDate: sensorStartDate) else { return false }
        if let captured, !releasing {
            return peripheral.blePeripheral.shouldconnect && transmitter === captured
                && hasRestoredTransmitter && captured.isAuthenticated && captured.getConnectionStatus() == .connected
        }
        return !peripheral.blePeripheral.shouldconnect && (isIdle || transmitter === captured)
    }

    func release(isCurrent: () -> Bool, saveDisabledChoice: () -> Bool) async throws -> Data {
        if let captured {
            guard await observe(connected: true, isCurrent: isCurrent), transmitter === captured, isCurrent() else {
                throw HandoffError.unconfirmed
            }
            releasing = true
            manager.setConnectionEnabled(false, for: peripheral)
            guard saveDisabledChoice() else {
                manager.setConnectionEnabled(true, for: peripheral)
                throw HandoffError.unconfirmed
            }
            manager.setBluetoothTransmitterToNil(forBluetoothPeripheral: peripheral)
            await withCheckedContinuation { (drained: CheckedContinuation<Void, Never>) in
                captured.runOnCentralQueue { drained.resume() }
            }
        }
        try await verifyRelease(isCurrent: isCurrent, saveDisabledChoice: saveDisabledChoice)
        return source.profileData
    }

    func verifyRelease(isCurrent: () -> Bool, saveDisabledChoice: () -> Bool) async throws {
        guard !peripheral.blePeripheral.shouldconnect, await observe(connected: false, isCurrent: isCurrent),
              isCurrent(), saveDisabledChoice() else { throw HandoffError.unconfirmed }
    }

    func canSendStart(_ data: Data) throws -> Bool {
        data == source.profileData && !peripheral.blePeripheral.shouldconnect && isIdle
            && observer.state == .poweredOn && !linkIsConnected
    }

    func acceptsReturnData(_ data: Data) -> Bool {
        DirectWatchLibre3Profile.decode(data, binding: profile.binding) == profile
    }

    func resumeAfterHandoff(_ data: Data, saveChoice: () -> Bool) -> Bool {
        guard acceptsReturnData(data), matchesSource(sensorStartDate: phoneSensorStartDate), !competingCGM else { return false }
        if peripheral.blePeripheral.shouldconnect && hasRestoredTransmitter { return true }
        guard isIdle else { return false }
        manager.setConnectionEnabled(true, for: peripheral)
        if saveChoice() {
            _ = manager.getBluetoothTransmitter(for: peripheral, createANewOneIfNecesssary: true)
            if hasRestoredTransmitter { return true }
        }
        manager.setConnectionEnabled(false, for: peripheral)
        _ = saveChoice()
        return false
    }

    private var linkIsConnected: Bool {
        observer.retrieveConnectedPeripherals(withServices: [Libre3LibreSensorGATT.serviceUUID]).contains { $0.identifier == source.address }
    }

    private func observe(connected: Bool, isCurrent: () -> Bool) async -> Bool {
        await pollDirectWatchBluetoothLink(until: .now + .seconds(5), canContinue: isCurrent, state: { observer.state }) {
            linkIsConnected == connected && (connected || transmitter == nil)
        }
    }
}
