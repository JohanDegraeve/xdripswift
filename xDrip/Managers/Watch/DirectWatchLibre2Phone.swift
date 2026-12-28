//
//  DirectWatchLibre2Phone.swift
//  xdripswift
//
//  Created by Reinier Nederstigt on 5/12/26.
//  Copyright © 2026 Johan Degraeve. All rights reserved.
//

// Releases or resumes the existing iPhone Libre 2 EU transmitter and validates readings for its saved sensor session.

import Combine
import CoreBluetooth
import CoreData
import Foundation

struct DirectWatchSingleLinkSource: Codable, Equatable {
    let peripheralID: URL
    let address: UUID
    let service: String
    let profileData: Data
}

struct DirectWatchSingleLinkSelection {
    typealias Peripheral = NSManagedObject & BluetoothPeripheral

    let binding: DirectWatchPolicyControls.Binding?
    let peripheral: Peripheral?
}

/// Supplies saved-source evidence and the native phone operations for one single-link handoff.
@MainActor protocol DirectWatchSingleLinkPhone: AnyObject {
    static func readSelection(
        for peripheralID: NSManagedObjectID, in context: NSManagedObjectContext,
        watchID: String, readActiveSensor: () -> Sensor?
    ) -> (source: DirectWatchSingleLinkSelection, sensor: Sensor?)
    static func activePeripheralID(manager: BluetoothPeripheralManaging) -> NSManagedObjectID?
    static func savedPeripheralID(for peripheralURI: @autoclosure () -> URL?, coreDataManager: CoreDataManager) -> NSManagedObjectID?
    static func verifiedSessionID(
        _ source: DirectWatchSingleLinkSource, for binding: DirectWatchPolicyControls.Binding, coreDataManager: CoreDataManager,
        readSelection: (NSManagedObjectID) -> DirectWatchSingleLinkSelection?
    ) -> String?
    static func importableReadings(
        _ readings: [DirectWatchBgReading], source: DirectWatchSingleLinkSource, binding: DirectWatchPolicyControls.Binding,
        sensorStartDate: () -> Date, watchReleaseReceivedAt: Date?, coreDataManager: CoreDataManager,
        readSelection: (NSManagedObjectID) -> DirectWatchSingleLinkSelection?
    ) -> DirectWatchImportBatch?

    init(
        for selection: DirectWatchSingleLinkSelection.Peripheral, manager: BluetoothPeripheralManaging,
        binding: DirectWatchPolicyControls.Binding, sensorStartDate: Date,
        savedSource: DirectWatchSingleLinkSource?, direction: DirectWatchPolicyControls.Direction
    ) throws
    var source: DirectWatchSingleLinkSource { get }
    func isCurrent(sensorStartDate: Date?) -> Bool
    func matchesSource(sensorStartDate: Date?) -> Bool
    var canRestoreDisabledPhoneLink: Bool { get }
    var isPhoneLinkAvailableForAdoption: Bool { get }
    func release(isCurrent: () -> Bool, saveDisabledChoice: () -> Bool) async throws -> Data
    func verifyRelease(isCurrent: () -> Bool, saveDisabledChoice: () -> Bool) async throws
    func canSendStart(_ data: Data) throws -> Bool
    func acceptsReturnData(_ data: Data) -> Bool
    func resumeAfterHandoff(_ data: Data, saveChoice: () -> Bool) -> Bool
}

/// Binds one handoff to the saved iPhone peripheral and its native Libre 2 inputs.
@MainActor final class DirectWatchLibre2Phone: DirectWatchSingleLinkPhone {
    typealias HandoffError = DirectWatchSingleLinkPolicy.HandoffError
    private typealias Selection = DirectWatchSingleLinkSelection

    nonisolated static func recoveryEvents() -> AnyPublisher<Void, Never> {
        UserDefaults.standard.publisher(for: \.nfcScanSuccessful, options: [.initial, .new])
            .removeDuplicates()
            .dropFirst()
            .filter { $0 }
            .map { _ in () }
            .eraseToAnyPublisher()
    }

    static func readSelection(
        for peripheralID: NSManagedObjectID, in context: NSManagedObjectContext,
        watchID: String, readActiveSensor: () -> Sensor?
    ) -> (source: DirectWatchSingleLinkSelection, sensor: Sensor?) {
        let libre2 = try? context.existingObject(with: peripheralID) as? Libre2
        let sensor = readActiveSensor()
        let binding = Self.binding(for: libre2, sensor: sensor, watchID: watchID)
        return (Selection(binding: binding, peripheral: libre2), sensor)
    }

    private static func binding(
        for libre2: Libre2?, sensor: Sensor?, watchID: String
    ) -> DirectWatchPolicyControls.Binding? {
        guard UserDefaults.standard.isMaster, let libre2, !libre2.usesGen2, !libre2.isDeleted, !libre2.isInserted,
              !libre2.blePeripheral.isDeleted,
              let serial = libre2.blePeripheral.sensorSerialNumber, !serial.isEmpty,
              let sensor, !sensor.isDeleted, sensor.endDate == nil, !sensor.id.isEmpty else { return nil }
        return .init(watchID: watchID, deviceID: serial, sensorSessionID: sensor.id)
    }

    static func activePeripheralID(manager: BluetoothPeripheralManaging) -> NSManagedObjectID? {
        activePeripheral(manager: manager)?.objectID
    }

    /// The sensor the automatic handoff may use. The iPhone keeps its transmitter, so nothing is captured or stopped here.
    /// `savedSerial` is the one of the saved mode.
    static func automaticSensor(manager: BluetoothPeripheralManaging?, readActiveSensor: () throws -> Sensor?,
                                watchID: String?, savedSerial: @autoclosure () -> String?) -> DirectWatchAutoHandoffPhone.Sensor {
        let defaults = UserDefaults.standard
        guard defaults.isMaster, !defaults.suppressUnLockPayLoad else { return .unavailable }
        let activeSensor: Sensor?
        // Without this, a failed read would turn the mode off on a Watch that collects.
        do { activeSensor = try readActiveSensor() } catch { return .unknown }
        guard let sensor = activeSensor else { return .unavailable }
        guard let manager, let watchID else { return .unknown }
        guard let transmitter = manager.getCGMTransmitter() else {
            // Without a transmitter it is turned off, being replaced or removed. Only a removed one is gone from the store.
            guard let savedSerial = savedSerial(), let entries = try? sensor.managedObjectContext?.fetch(Libre2.fetchRequest()) else { return .unknown }
            return entries.contains { $0.blePeripheral.sensorSerialNumber == savedSerial } ? .unknown : .unavailable
        }
        guard let libre2 = transmitter as? CGMLibre2Transmitter, !libre2.usesGen2, libre2.isWebOOPEnabled() else { return .unavailable }
        guard let binding = binding(for: manager.getBluetoothPeripheral(for: libre2) as? Libre2, sensor: sensor, watchID: watchID),
              let name = libre2.deviceName, let uid = defaults.libreSensorUID, let patchInfo = defaults.librePatchInfo,
              let parameters = defaults.libre1DerivedAlgorithmParameters else { return .unknown }
        // The unlock number changes with every connection and travels separately.
        let profile = DirectWatchLibre2Profile(
            binding: binding, sensorStartDate: sensor.startDate, sensorUID: uid, patchInfo: patchInfo, advertisementName: name,
            unlockCode: defaults.libreActiveSensorUnlockCode, unlockCounter: 0, nonFixedSlopeEnabled: libre2.isNonFixedSlopeEnabled(),
            webOOPEnabled: true, parameters: parameters
        )
        // During a scan, parts of the old and the new sensor can be mixed.
        return profile.matches(binding) ? .ready(profile) : .unknown
    }

    /// Nil before the saved sensors are loaded. A removed sensor counts as off.
    static func isLinkEnabled(_ peripherals: [BluetoothPeripheral]?) -> Bool? {
        peripherals?.contains { ($0 as? Libre2).map { !$0.usesGen2 && $0.blePeripheral.shouldconnect } == true }
    }

    // The name is not compared, so this also answers before the iPhone has seen the sensor.
    static func isInUse(_ profile: DirectWatchLibre2Profile, sensorSessionID: String, watchID: String?, defaults: UserDefaults = .standard) -> Bool {
        defaults.isMaster && profile.binding.sensorSessionID == sensorSessionID && profile.binding.watchID == watchID
            && profile.sensorUID == defaults.libreSensorUID && profile.patchInfo == defaults.librePatchInfo
            && profile.unlockCode == defaults.libreActiveSensorUnlockCode
    }

    static func canPrepare(for peripheralID: NSManagedObjectID, manager: BluetoothPeripheralManaging?) -> Bool {
        guard let manager, let associated = activePeripheral(manager: manager) else { return false }
        return associated.blePeripheral.shouldconnect && associated.objectID == peripheralID
    }

    private static func activePeripheral(manager: BluetoothPeripheralManaging) -> Libre2? {
        guard let transmitter = manager.getCGMTransmitter() as? CGMLibre2Transmitter, !transmitter.usesGen2 else { return nil }
        return manager.getBluetoothPeripheral(for: transmitter) as? Libre2
    }

    static func savedPeripheralID(for peripheralURI: @autoclosure () -> URL?, coreDataManager: CoreDataManager) -> NSManagedObjectID? {
        // The main context is a child. Resolve the saved URI at the parent store coordinator.
        let coordinator = coreDataManager.privateManagedObjectContext.persistentStoreCoordinator
        guard let peripheralURI = peripheralURI() else { return nil }
        return coordinator?.managedObjectID(forURIRepresentation: peripheralURI)
    }

    private static func verifiedProfile(
        _ source: DirectWatchSingleLinkSource, for binding: DirectWatchPolicyControls.Binding, coreDataManager: CoreDataManager,
        readSelection: (NSManagedObjectID) -> Selection?
    ) -> DirectWatchLibre2Profile? {
        guard let peripheralID = savedPeripheralID(for: source.peripheralID, coreDataManager: coreDataManager),
              let selection = readSelection(peripheralID), selection.binding == binding,
              let peripheral = selection.peripheral,
              UUID(uuidString: peripheral.blePeripheral.address) == source.address else { return nil }
        return DirectWatchLibre2Profile.decode(source.profileData, for: binding)
    }

    static func verifiedSessionID(
        _ source: DirectWatchSingleLinkSource, for binding: DirectWatchPolicyControls.Binding, coreDataManager: CoreDataManager,
        readSelection: (NSManagedObjectID) -> DirectWatchSingleLinkSelection?
    ) -> String? {
        verifiedProfile(source, for: binding, coreDataManager: coreDataManager, readSelection: readSelection)?.physicalSensorSessionId
    }

    static func importableReadings(
        _ readings: [DirectWatchBgReading], source: DirectWatchSingleLinkSource, binding: DirectWatchPolicyControls.Binding,
        sensorStartDate: () -> Date, watchReleaseReceivedAt: Date?, coreDataManager: CoreDataManager,
        readSelection: (NSManagedObjectID) -> DirectWatchSingleLinkSelection?
    ) -> DirectWatchImportBatch? {
        guard let profile = verifiedProfile(source, for: binding, coreDataManager: coreDataManager,
                                            readSelection: readSelection) else { return nil }
        let clockTolerance: TimeInterval = 60
        let latestAllowedMeasurement = Date().addingTimeInterval(clockTolerance)
        let releaseCeiling = watchReleaseReceivedAt?.addingTimeInterval(clockTolerance)
        let sessionID = profile.physicalSensorSessionId
        let accepted = readings.filter { reading in
            guard reading.matchesImportSession(sessionID, latestAllowedMeasurement: latestAllowedMeasurement,
                                               earliestAllowedMeasurement: sensorStartDate()),
                  reading.mgDl > 0, reading.mgDl <= ConstantsCalibrationAlgorithms.maximumBgReadingCalculatedValueLimit else { return false }
            guard let releaseCeiling else { return true }
            guard let collectedAt = reading.watchCollectedAt, collectedAt.timeIntervalSinceReferenceDate.isFinite else { return false }
            return collectedAt <= releaseCeiling && reading.timeStamp <= releaseCeiling
        }
        return DirectWatchImportBatch(readings: accepted,
                                      source: .init(transmitterType: .Libre2, deviceName: profile.advertisementName),
                                      historyOnly: releaseCeiling != nil)
    }

    let source: DirectWatchSingleLinkSource
    private let profile: DirectWatchLibre2Profile
    private let peripheral: Libre2
    private let manager: BluetoothPeripheralManaging
    private let capturedTransmitter: CGMLibre2Transmitter?
    private let wasEnabled: Bool
    private var releasing = false
    private lazy var sourceParameters = try? Self.encode(profile.parameters)
    private lazy var observer = CBCentralManager(delegate: nil, queue: .main, options: [CBCentralManagerOptionShowPowerAlertKey: false])
    private lazy var service = CBUUID(string: source.service)

    init(
        for selection: DirectWatchSingleLinkSelection.Peripheral, manager: BluetoothPeripheralManaging,
        binding: DirectWatchPolicyControls.Binding, sensorStartDate: Date,
        savedSource: DirectWatchSingleLinkSource?, direction: DirectWatchPolicyControls.Direction
    ) throws {
        guard let peripheral = selection as? Libre2, !peripheral.usesGen2 else { throw HandoffError.unavailable }
        let saved = peripheral.blePeripheral
        let defaults = UserDefaults.standard
        let transmitter = manager.getBluetoothTransmitter(for: peripheral, createANewOneIfNecesssary: false) as? CGMLibre2Transmitter
        guard let address = UUID(uuidString: saved.address), !defaults.suppressUnLockPayLoad else { throw HandoffError.unavailable }
        guard saved.webOOPEnabled, direction == .toPhone || transmitter?.isWebOOPEnabled() != false else {
            throw direction == .toWatch ? HandoffError.blocked(.nativeAlgorithmRequired) : HandoffError.unavailable
        }

        if let savedSource {
            guard savedSource.service.count == 4, UInt16(savedSource.service, radix: 16) != nil,
                  let profile = DirectWatchLibre2Profile.decode(savedSource.profileData, for: binding) else { throw HandoffError.unavailable }
            self.source = savedSource
            self.profile = profile
        } else {
            guard direction == .toWatch, saved.shouldconnect, let transmitter, let name = transmitter.deviceName,
                  let uid = defaults.libreSensorUID, let patchInfo = defaults.librePatchInfo,
                  let parameters = defaults.libre1DerivedAlgorithmParameters else { throw HandoffError.unavailable }
            let profile = DirectWatchLibre2Profile(
                binding: binding, sensorStartDate: sensorStartDate, sensorUID: uid, patchInfo: patchInfo,
                advertisementName: name, unlockCode: defaults.libreActiveSensorUnlockCode, unlockCounter: defaults.libreActiveSensorUnlockCount,
                nonFixedSlopeEnabled: transmitter.isNonFixedSlopeEnabled(), webOOPEnabled: true, parameters: parameters
            )
            guard profile.matches(binding) else { throw HandoffError.unavailable }
            self.source = DirectWatchSingleLinkSource(peripheralID: peripheral.objectID.uriRepresentation(), address: address,
                                                       service: transmitter.getCBUUID_Service(), profileData: try Self.encode(profile))
            self.profile = profile
        }
        self.peripheral = peripheral
        self.manager = manager
        self.capturedTransmitter = transmitter
        self.wasEnabled = saved.shouldconnect
    }

    private var transmitter: BluetoothTransmitter? {
        manager.getBluetoothTransmitter(for: peripheral, createANewOneIfNecesssary: false)
    }

    func isCurrent(sensorStartDate: Date?) -> Bool {
        let saved = peripheral.blePeripheral
        let counter = UserDefaults.standard.libreActiveSensorUnlockCount
        guard matchesSource(sensorStartDate: sensorStartDate),
              profile.acceptsUnlockCounter(counter) else { return false }

        let active = manager.getCGMTransmitter()
        if let capturedTransmitter, !releasing {
            return saved.shouldconnect == wasEnabled && transmitter === capturedTransmitter && active === capturedTransmitter
                && (manager.getBluetoothPeripheral(for: capturedTransmitter) as? Libre2)?.objectID == peripheral.objectID
                && capturedTransmitter.deviceAddress.flatMap(UUID.init(uuidString:)) == source.address
                && capturedTransmitter.getConnectionStatus() == .connected
                && capturedTransmitter.getCBUUID_Service() == source.service
                && capturedTransmitter.deviceName == profile.advertisementName
                && capturedTransmitter.isWebOOPEnabled() && capturedTransmitter.isNonFixedSlopeEnabled() == profile.nonFixedSlopeEnabled
        }
        return !saved.shouldconnect && (transmitter == nil || transmitter === capturedTransmitter)
            && (active == nil || active === capturedTransmitter)
    }

    var canRestoreDisabledPhoneLink: Bool {
        let counter = UserDefaults.standard.libreActiveSensorUnlockCount
        return !peripheral.blePeripheral.shouldconnect && isPhoneIdle
            && !hasCompetingPhoneChoice && profile.acceptsUnlockCounter(counter)
    }

    var isPhoneLinkAvailableForAdoption: Bool {
        !hasCompetingPhoneChoice && (isPhoneIdle || (peripheral.blePeripheral.shouldconnect && hasRestoredTransmitter))
    }

    func matchesSource(sensorStartDate: Date?) -> Bool {
        let saved = peripheral.blePeripheral
        let defaults = UserDefaults.standard
        guard !Task.isCancelled, peripheral.objectID.uriRepresentation() == source.peripheralID,
              saved.sensorSerialNumber == profile.binding.deviceID,
              UUID(uuidString: saved.address) == source.address, sensorStartDate == profile.sensorStartDate,
              saved.webOOPEnabled, saved.nonFixedSlopeEnabled == profile.nonFixedSlopeEnabled,
              !defaults.suppressUnLockPayLoad, defaults.libreSensorUID == profile.sensorUID,
              defaults.librePatchInfo == profile.patchInfo, defaults.libreActiveSensorUnlockCode == profile.unlockCode,
              let parameters = defaults.libre1DerivedAlgorithmParameters,
              let currentParameters = try? Self.encode(parameters), let sourceParameters else { return false }
        return currentParameters == sourceParameters
    }

    func release(isCurrent: () -> Bool, saveDisabledChoice: () -> Bool) async throws -> Data {
        let deadline = ContinuousClock.now + .seconds(5)
        if let capturedTransmitter {
            guard await observeLink(connected: true, until: deadline, isCurrent: isCurrent), isCurrent(),
                  transmitter === capturedTransmitter else { throw HandoffError.unconfirmed }
            releasing = true
            manager.setConnectionEnabled(false, for: peripheral)
            guard isCurrent(), transmitter === capturedTransmitter else { throw HandoffError.unconfirmed }
            manager.setBluetoothTransmitterToNil(forBluetoothPeripheral: peripheral)
        }

        guard await observeLink(connected: false, until: deadline, isCurrent: isCurrent), isCurrent() else { throw HandoffError.unconfirmed }
        if let capturedTransmitter {
            await withCheckedContinuation { (drained: CheckedContinuation<Void, Never>) in
                capturedTransmitter.runOnCentralQueue { drained.resume() }
            }
        }
        guard isCurrent(), saveDisabledChoice(), isCurrent() else { throw HandoffError.unconfirmed }
        return try releasedProfile()
    }

    func verifyRelease(isCurrent: () -> Bool, saveDisabledChoice: () -> Bool) async throws {
        guard !peripheral.blePeripheral.shouldconnect, transmitter == nil,
              await observeLink(connected: false, isCurrent: isCurrent), isCurrent(),
              saveDisabledChoice() else { throw HandoffError.unconfirmed }
    }

    func canSendStart(_ data: Data) throws -> Bool {
        guard !peripheral.blePeripheral.shouldconnect, transmitter == nil, manager.getCGMTransmitter() == nil,
              observer.state == .poweredOn, !linkIsConnected else { return false }
        return try releasedProfile() == data
    }

    func acceptsReturnData(_ data: Data) -> Bool {
        returnCounter(from: data) != nil
    }

    private func returnCounter(from data: Data) -> UInt16? {
        guard let counter = try? JSONDecoder().decode(UInt16.self, from: data),
              profile.acceptsUnlockCounter(counter) else { return nil }
        return counter
    }

    /// Flush the counter before a saved enable choice can cause the stock manager to start a transmitter.
    func resumeAfterHandoff(_ data: Data, saveChoice: () -> Bool) -> Bool {
        let defaults = UserDefaults.standard
        let currentCounter = defaults.libreActiveSensorUnlockCount
        let wasEnabled = peripheral.blePeripheral.shouldconnect
        guard let returnedCounter = returnCounter(from: data), currentCounter >= profile.unlockCounter else { return false }
        if wasEnabled {
            guard currentCounter >= returnedCounter else { return false }
            if hasRestoredTransmitter { return true }
        }
        guard isPhoneIdle, currentCounter < UInt16.max else { return false }
        defaults.libreActiveSensorUnlockCount = max(currentCounter, returnedCounter)
        guard defaults.synchronize() else { return false }

        if !wasEnabled { manager.setConnectionEnabled(true, for: peripheral) }
        if saveChoice() {
            // The stock saved-device factory retrieves the peripheral when the central powers on.
            _ = manager.getBluetoothTransmitter(for: peripheral, createANewOneIfNecesssary: true)
            if hasRestoredTransmitter { return true }
        }
        if !peripheral.isDeleted, !peripheral.blePeripheral.isDeleted,
           peripheral.objectID.uriRepresentation() == source.peripheralID,
           UUID(uuidString: peripheral.blePeripheral.address) == source.address,
           peripheral.blePeripheral.shouldconnect, isPhoneIdle {
            manager.setConnectionEnabled(false, for: peripheral)
            _ = saveChoice()
        }
        return false
    }

    private var isPhoneIdle: Bool {
        transmitter == nil && manager.getCGMTransmitter() == nil
    }

    private var hasCompetingPhoneChoice: Bool {
        manager.getBluetoothPeripherals().contains {
            $0.blePeripheral.objectID != peripheral.blePeripheral.objectID
                && $0.bluetoothPeripheralType().category() == .CGM && $0.blePeripheral.shouldconnect
        }
    }

    private var hasRestoredTransmitter: Bool {
        guard let restored = transmitter as? CGMLibre2Transmitter, manager.getCGMTransmitter() === restored,
              (manager.getBluetoothPeripheral(for: restored) as? Libre2)?.objectID == peripheral.objectID else { return false }
        return restored.deviceAddress.flatMap(UUID.init(uuidString:)) == source.address
            && restored.getCBUUID_Service() == source.service
            && restored.isWebOOPEnabled() && restored.isNonFixedSlopeEnabled() == profile.nonFixedSlopeEnabled
    }

    /// The stock transmitter can advance the counter until its central queue has drained.
    private func releasedProfile() throws -> Data {
        var released = profile
        let counter = UserDefaults.standard.libreActiveSensorUnlockCount
        guard profile.acceptsUnlockCounter(counter) else { throw HandoffError.unconfirmed }
        released.unlockCounter = counter
        return try Self.encode(released)
    }

    /// The observer only queries the system link. Stock owns the transmitter and its reconnect policy.
    private func observeLink(
        connected: Bool, until deadline: ContinuousClock.Instant = .now + .seconds(5), isCurrent: () -> Bool
    ) async -> Bool {
        await pollDirectWatchBluetoothLink(until: deadline, canContinue: isCurrent, state: { observer.state }) {
            // Stock drops the exact transmitter on a later main-queue turn.
            linkIsConnected == connected && (connected || transmitter == nil)
        }
    }

    private var linkIsConnected: Bool {
        observer.retrieveConnectedPeripherals(withServices: [service]).contains { $0.identifier == source.address }
    }

    private static func encode<T: Encodable>(_ value: T) throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = .sortedKeys
        return try encoder.encode(value)
    }
}

extension DirectWatchSettings {
    struct SingleLinkHandoff: Codable, Equatable {
        let grant: DirectWatchPolicyControls.Grant
        let source: DirectWatchSingleLinkSource
        let watchReleaseReceivedAt: Date?
        let watchCollectionAdjustment: WatchCollectionAdjustment?

        init(grant: DirectWatchPolicyControls.Grant, source: DirectWatchSingleLinkSource, watchReleaseReceivedAt: Date? = nil,
             watchCollectionAdjustment: WatchCollectionAdjustment? = nil) {
            self.grant = grant
            self.source = source
            self.watchReleaseReceivedAt = watchReleaseReceivedAt
            self.watchCollectionAdjustment = watchCollectionAdjustment
        }
    }

    private static let singleLinkHandoffURL = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        .appendingPathComponent("DirectWatchSingleLinkGrant.json")

    static var requiresLibreReturnBeforePhoneConnection: Bool {
        requiresLibreReturn()
    }

    static func requiresLibreReturnBeforeChangingAlgorithm(for peripheralID: NSManagedObjectID) -> Bool {
        requiresLibreReturn(for: peripheralID.uriRepresentation())
    }

    private static func requiresLibreReturn(for peripheralURI: URL? = nil) -> Bool {
        guard let handoff = try? loadSingleLinkHandoff(), case .phone(_, let phase) = handoff.grant else { return false }
        if let peripheralURI, handoff.source.peripheralID != peripheralURI { return false }
        switch phase {
        case .releasingPhone, .offeringGrant, .collectingOnWatch, .releasingWatch, .adoptingOnPhone, .revoking:
            return true
        case .returned(false):
            // Algorithm changes would invalidate the saved source needed to retry confirmation.
            return peripheralURI != nil
        case .returned, .cancelled, .revoked:
            return false
        }
    }

    static func loadSingleLinkHandoff() throws -> SingleLinkHandoff? {
        do { return try JSONDecoder().decode(SingleLinkHandoff.self, from: Data(contentsOf: singleLinkHandoffURL)) }
        catch let error as CocoaError where error.code == .fileReadNoSuchFile { return nil }
    }

    @MainActor static func saveSingleLinkHandoff(_ record: SingleLinkHandoff) throws {
        try writeJSONAtomically(record, to: singleLinkHandoffURL)
    }
}
