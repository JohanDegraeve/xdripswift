//
//  DirectWatchDexcomPhone.swift
//  xdripswift
//
//  Created by Reinier Nederstigt on 5/12/26.
//  Copyright © 2026 Johan Degraeve. All rights reserved.
//

// Validates Dexcom source bindings and converts Watch readings into the existing iPhone import batch.

import Foundation

enum DirectWatchDexcomPhone {
    /// Automatic G7 discovery stores a placeholder as the scan input. Bind the Watch to
    /// the selected peripheral's actual name only once it agrees with the active sensor.
    static func transmitterID(for peripheral: BLEPeripheral, activeSensorStart: Date? = UserDefaults.standard.activeSensorStartDate) -> String? {
        guard let g7 = peripheral.dexcomG7 else { return peripheral.transmitterId }
        guard peripheral.shouldconnect, !g7.useOtherApp,
              let activeSensorStart, let deviceStart = g7.sensorStartDate,
              abs(deviceStart.timeIntervalSince(activeSensorStart)) <= 120 else { return nil }
        return verifiedG7Name(peripheral.name, activeName: UserDefaults.standard.activeSensorTransmitterId)
    }

    static func verifiedG7Name(_ name: String, activeName: String?) -> String? {
        let normalized = name.uppercased()
        guard normalized.hasPrefix("DX"), name.count >= 4,
              normalized != ConstantsBluetoothPairing.dummyDexcomG7TypeTransmitterId,
              activeName?.uppercased() == normalized else { return nil }
        return name
    }

    /// Nil means the iPhone could not verify a Dexcom source. A batch can verify the source and still admit no rows.
    @MainActor static func importableReadings(
        _ readings: [DirectWatchBgReading], calibrator: Calibrator?, configuration: DirectWatchDexcomProfile?,
        activeSensor: Sensor?, peripheralManager: BluetoothPeripheralManaging?, sensorSessionIdentityData: Data?
    ) -> DirectWatchImportBatch? {
        guard let physicalSensorSessionId = verifiedImportSession(
            calibrator: calibrator, configuration: configuration, activeSensor: activeSensor,
            peripheralManager: peripheralManager, sensorSessionIdentityData: sensorSessionIdentityData
        ) else { return nil }

        let latestAllowedMeasurement = Date().addingTimeInterval(60)
        let accepted = readings.filter { reading in
            reading.matchesImportSession(physicalSensorSessionId, latestAllowedMeasurement: latestAllowedMeasurement)
                && DirectWatchReading.allowedMgDlRange.contains(reading.mgDl)
        }
        return DirectWatchImportBatch(readings: accepted, source: nil, historyOnly: false)
    }

    @MainActor private static func verifiedImportSession(
        calibrator: Calibrator?, configuration: DirectWatchDexcomProfile?, activeSensor: Sensor?,
        peripheralManager: BluetoothPeripheralManaging?, sensorSessionIdentityData: Data?
    ) -> String? {
        guard calibrator is NoCalibrator, let configuration,
              let sensor = activeSensor,
              let transmitter = peripheralManager?.getCGMTransmitter() as? BluetoothTransmitter,
              let peripheral = peripheralManager?.getBluetoothPeripheral(for: transmitter),
              transmitterID(for: peripheral.blePeripheral, activeSensorStart: sensor.startDate) == configuration.transmitterID,
              abs(sensor.startDate.timeIntervalSince(configuration.sensorStartDate)) <= 120 else { return nil }

        let physicalSensorSessionId: String?
        switch configuration.transmitterFamily {
        case .g6:
            let identity = sensorSessionIdentityData.flatMap {
                try? JSONDecoder().decode(DexcomSensorSessionIdentity.self, from: $0)
            }
            guard transmitter is CGMG5Transmitter, peripheral is DexcomG5, let identity,
                  identity.transmitterID == configuration.transmitterID,
                  identity.activeSensorStartDate == sensor.startDate else { return nil }
            physicalSensorSessionId = DirectWatchDexcomPhysicalSensorSession.g5g6(
                transmitterID: identity.transmitterID, sensorStartCounter: identity.startCounter)
        case .g7:
            let name = peripheral.blePeripheral.name
            guard transmitter is CGMG7Transmitter, peripheral is DexcomG7,
                  name.uppercased() == configuration.transmitterID.uppercased() else { return nil }
            physicalSensorSessionId = DirectWatchDexcomPhysicalSensorSession.g7(deviceName: name)
        }
        return physicalSensorSessionId
    }

    /// Home status verifies the active iPhone source and its sensor clock.
    static func hasActiveWatchSource(peripheralManager: BluetoothPeripheralManaging?) -> Bool {
        guard UserDefaults.standard.isMaster,
              let configuration = DirectWatchSettings.configuration,
              let sensorStart = UserDefaults.standard.activeSensorStartDate,
              abs(sensorStart.timeIntervalSince(configuration.sensorStartDate)) <= 120,
              let transmitter = peripheralManager?.getCGMTransmitter() as? BluetoothTransmitter,
              let peripheral = peripheralManager?.getBluetoothPeripheral(for: transmitter)
        else { return false }
        return peripheral.blePeripheral.shouldconnect && transmitterID(for: peripheral.blePeripheral, activeSensorStart: sensorStart) == configuration.transmitterID
            && (configuration.transmitterFamily == .g7 ? peripheral is DexcomG7 : peripheral is DexcomG5)
    }

    static func hasPhoneSlotConflict(_ slot: UInt8, transmitterID: String?, family: DirectWatchTransmitterFamily) -> Bool {
        guard let configuration = DirectWatchSettings.configuration,
              configuration.matches(transmitterID: transmitterID, family: family) else { return false }
        return !configuration.usesDistinctSlot(from: slot)
    }

    static func selectedAnubisDescription(peripherals: [BLEPeripheral]) -> String? {
        // Use the selected transmitter, not an inactive Anubis saved in the device list.
        let peripheral = peripherals.first { $0.shouldconnect && $0.dexcomG5 != nil }
        return peripheral?.dexcomG5?.isAnubis == true ? DexcomProductNameResolver.anubisTitle : nil
    }

    static func selectedPhoneCollectionPaused(peripherals: [BLEPeripheral]) -> Bool? {
        let peripheral = peripherals.first { $0.shouldconnect && ($0.dexcomG5 != nil || $0.dexcomG7 != nil) }
        return peripheral.map { DirectWatchSettings.phoneIsPaused(transmitterID(for: $0) ?? "") }
    }

    static func configuredPhoneCollectionPaused() -> Bool {
        DirectWatchSettings.configuration.map { DirectWatchSettings.phoneIsPaused($0.transmitterID) } ?? false
    }

    /// Refresh native fields from the selected saved peripheral and report the first reason collection is unavailable.
    static func refreshConfiguration(
        _ configuration: inout DirectWatchDexcomProfile, peripherals: [BLEPeripheral],
        activeSensorStart: Date?, isMaster: @autoclosure () -> Bool
    ) -> String? {
        let selected = peripherals.first {
            guard $0.shouldconnect else { return false }
            if configuration.transmitterFamily == .g7 {
                guard $0.dexcomG7 != nil else { return false }
                return configuration.needsG7NameMigration
                    || $0.name.caseInsensitiveCompare(configuration.transmitterID) == .orderedSame
                    || $0.transmitterId == configuration.transmitterID
            }
            return $0.transmitterId == configuration.transmitterID
        }
        let g6 = selected?.dexcomG5
        let g7 = selected?.dexcomG7
        var unavailableReason: String?
        // Keep the saved setup so collection can resume when its source is available.
        if !isMaster() { unavailableReason = TextsDirectWatch.masterRequired }
        else if configuration.transmitterFamily == .g6 && g6 == nil { unavailableReason = TextsDirectWatch.g6Mismatch }
        else if configuration.transmitterFamily == .g7 && g7 == nil { unavailableReason = TextsDirectWatch.g7Mismatch }
        else if configuration.transmitterFamily == .g7 && g7?.useOtherApp == true { unavailableReason = TextsDirectWatch.primaryRequired }
        else if configuration.transmitterFamily == .g6 && selected?.webOOPEnabled != true { unavailableReason = TextsDirectWatch.nativeG6Required }
        else if configuration.transmitterFamily == .g7 && !DirectWatchDexcomProfile.isValidG7PairingCode(g7?.sensorCode) { unavailableReason = TextsDirectWatch.pairingCodeRequired }
        else if (g6?.effectiveDexcomG6BluetoothSlot().rawValue ?? g7?.effectiveDexcomG7BluetoothSlot().rawValue) == configuration.slot { unavailableReason = TextsDirectWatch.slotsConflict }
        else if configuration.slot == 3 && configuration.transmitterFamily == .g6 && g6?.isAnubis != true { unavailableReason = TextsDirectWatch.anubisRequired }
        else if activeSensorStart == nil { unavailableReason = TextsDirectWatch.noActiveSensor }
        if unavailableReason == nil, configuration.transmitterFamily == .g7 {
            guard let selected, let verifiedName = transmitterID(for: selected, activeSensorStart: activeSensorStart) else {
                return TextsDirectWatch.waitingForSensorReading
            }
            guard configuration.needsG7NameMigration
                || verifiedName.caseInsensitiveCompare(configuration.transmitterID) == .orderedSame else {
                return TextsDirectWatch.g7Mismatch
            }
            configuration.transmitterID = verifiedName
        }
        configuration.sensorStartDate = activeSensorStart ?? configuration.sensorStartDate
        if configuration.transmitterFamily == .g7 { configuration.pairingCode = g7?.sensorCode }
        return unavailableReason
    }
}
