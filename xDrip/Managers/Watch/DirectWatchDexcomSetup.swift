//
//  DirectWatchDexcomSetup.swift
//  xdripswift
//
//  Created by Reinier Nederstigt on 5/12/26.
//  Copyright © 2026 Johan Degraeve. All rights reserved.
//

// Builds Dexcom setup options from the selected iPhone peripheral and its saved pairing state.

import Foundation

/// Resolves Dexcom setup inputs from the selected peripheral and its existing transmitter.
struct DirectWatchDexcomSetup {
    private let transmitterID: String
    private var family: DirectWatchTransmitterFamily = .g6
    private let isAnubis: Bool
    private let phoneSlot: UInt8
    private let nativeGlucose: Bool
    private var pairingCode: String? = nil
    private var deviceName: String? = nil

    static func detail(
        for peripheral: BluetoothPeripheral, manager: BluetoothPeripheralManaging?, deviceName: @autoclosure () -> String
    ) -> DirectWatchDetailSetup? {
        guard let family = family(for: peripheral) else { return nil }
        let sectionID = family == .g7 ? "dexcom-g7-bluetooth-slot" : "dexcom-g6-bluetooth-slot"

        let status: (Date) -> DirectWatchReadingStatus = { date in
            Self.readingStatus(for: peripheral, at: date) ?? .off
        }
        let readingStatus = DirectWatchDetailSetup.ReadingStatus(isEnabled: { status(.now) != .off }, at: status)

        let setup = resolve(for: peripheral, deviceName: deviceName()) { g6 in
            manager?.getBluetoothTransmitter(for: g6, createANewOneIfNecesssary: false) as? CGMG5Transmitter
        }
        let link = setup?.link { now in
            sensorReadiness(for: peripheral, at: now)
        }
        return DirectWatchDetailSetup(sectionID: sectionID, link: link, readingStatus: readingStatus)
    }

    /// Devices and sensor detail show a badge only for an available Watch connection.
    static func readingStatus(for peripheral: BluetoothPeripheral, at date: Date) -> DirectWatchReadingStatus? {
        guard peripheral.blePeripheral.shouldconnect, let family = family(for: peripheral),
              let configuration = DirectWatchSettings.configuration,
              configuration.matches(transmitterID: peripheral.blePeripheral.transmitterId, family: family) else { return nil }
        let status = DirectWatchSettings.readingStatus(at: date)
        return status == .off ? nil : status
    }

    private static func family(for peripheral: BluetoothPeripheral) -> DirectWatchTransmitterFamily? {
        if peripheral is DexcomG7 { return .g7 }
        if peripheral is DexcomG5 { return .g6 }
        return nil
    }

    private func link(
        sensorReadiness: @escaping @MainActor (Date) -> DirectWatchSensorReadiness?
    ) -> DirectWatchDetailSetup.Link {
        return .dualLink(context: context(sensorReadiness: sensorReadiness), diagnostics: .init(
            isWatchCollectionActive: { DirectWatchSettings.watchCollectionIsActive(for: transmitterID, family: family) },
            isPhonePaused: { DirectWatchSettings.phoneIsPaused(transmitterID) },
            setPhonePaused: { DirectWatchSettings.pausePhone($0, transmitterID: transmitterID) }
        ))
    }

    private static func resolve(
        for peripheral: BluetoothPeripheral?, deviceName: @autoclosure () -> String,
        transmitterForG6: (DexcomG5) -> CGMG5Transmitter?
    ) -> Self? {
        if let g7 = peripheral as? DexcomG7, let id = g7.blePeripheral.transmitterId,
           g7.blePeripheral.shouldconnect, !g7.useOtherApp {
            let code = g7.sensorCode
            return Self(transmitterID: id, family: .g7, isAnubis: false, phoneSlot: g7.effectiveDexcomG7BluetoothSlot().rawValue,
                        nativeGlucose: DirectWatchDexcomProfile.isValidG7PairingCode(code),
                        pairingCode: code, deviceName: deviceName())
        }
        guard let g6 = peripheral as? DexcomG5, let id = g6.blePeripheral.transmitterId,
              g6.blePeripheral.shouldconnect, g6.isAnubis || id.hasPrefix("8") else { return nil }
        let transmitter = transmitterForG6(g6)
        return Self(transmitterID: id, isAnubis: g6.isAnubis, phoneSlot: g6.effectiveDexcomG6BluetoothSlot().rawValue,
                    nativeGlucose: transmitter.map { $0.isWebOOPEnabled() || $0.overruleIsWebOOPEnabled() } ?? false)
    }

    private static func sensorReadiness(for peripheral: BluetoothPeripheral, at now: Date) -> DirectWatchSensorReadiness? {
        let reportedStatus: String?
        let start: Date?
        let warmupMinutes: Double
        if let g7 = peripheral as? DexcomG7 {
            reportedStatus = g7.sensorStatus
            start = g7.sensorStartDate
            warmupMinutes = ConstantsMaster.minimumSensorWarmUpRequiredInMinutesDexcomG7
            if reportedStatus == DexcomAlgorithmState.okay.description,
               UserDefaults.standard.activeSensorStartDate == nil {
                return .waitingForReading
            }
        } else if let g6 = peripheral as? DexcomG5 {
            reportedStatus = g6.sensorStatus
            start = g6.sensorStartDate
            warmupMinutes = g6.isAnubis ? ConstantsMaster.minimumSensorWarmUpRequiredInMinutesDexcomG6Anubis
                : ConstantsMaster.minimumSensorWarmUpRequiredInMinutesDexcomG5G6
        } else {
            return nil
        }

        if reportedStatus == DexcomAlgorithmState.SensorWarmup.description { return .warmingUp }
        // A start time can arrive before the first algorithm report.
        guard reportedStatus == nil || reportedStatus == DexcomAlgorithmState.None.description,
              let start, now >= start, now < start.addingTimeInterval(warmupMinutes * 60) else { return nil }
        return .warmingUp
    }

    private func context(sensorReadiness: @escaping @MainActor (Date) -> DirectWatchSensorReadiness?) -> DirectWatchSetupContext {
        let availableSlots = family.availableSlots(isAnubis: isAnubis).filter { $0 != phoneSlot }
        return DirectWatchSetupContext(
            options: (1...3).map { option(for: $0, isAvailable: availableSlots.contains(UInt8($0)), isSaved: false) },
            defaultOption: [3, 1, 2].first { availableSlots.contains(UInt8($0)) } ?? 1,
            optionsTitle: TextsDirectWatch.bluetoothSlot, optionsAdvice: TextsDirectWatch.separateSlots,
            pairingGuidance: TextsDirectWatch.pairingGuidance, uploadServices: Set(DirectWatchDexcomProfile.uploadServices),
            unavailableReason: nativeGlucose ? nil : TextsDirectWatch.nativeRequired,
            missingSensorReason: TextsDirectWatch.startSensor, noOptionReason: TextsDirectWatch.noSlot,
            sensorReadiness: sensorReadiness,
            readSavedSetup: {
                guard let configuration = DirectWatchSettings.configuration else { return nil }
                return .init(optionID: Int(configuration.slot), binding: configuration.connectionIdentity,
                             sensorStartDate: configuration.sensorStartDate)
            },
            savedOption: { saved in
                guard let saved, let slot = UInt8(exactly: saved.optionID),
                      saved.binding == DirectWatchConnectionIdentity(transmitterID: transmitterID, family: family, slot: slot)
                else { return nil }
                return option(for: saved.optionID, isAvailable: availableSlots.contains(slot), isSaved: true)
            },
            addConnection: addConnection(for:sensorStart:isMgDl:low:high:)
        )
    }

    private func option(for slot: Int, isAvailable: Bool, isSaved: Bool) -> DirectWatchSetupContext.Option {
        let title: String
        let guidance: String
        let confirmation: DirectWatchSetupContext.Confirmation?
        switch slot {
        case 1:
            title = TextsDirectWatch.slotMedical
            guidance = TextsDirectWatch.slotMedicalDetail
            confirmation = .init(title: TextsDirectWatch.medicalSlot, message: TextsDirectWatch.medicalWarning,
                                 actionTitle: TextsDirectWatch.confirmUnusedSlot)
        case 2:
            title = TextsDirectWatch.slotMobile
            guidance = TextsDirectWatch.slotMobileDetail
            confirmation = nil
        default:
            title = family == .g7 ? TextsDirectWatch.slotWatch : TextsDirectWatch.slotAnubis
            guidance = family == .g7 ? TextsDirectWatch.recommendedWatch
                : isAnubis ? TextsDirectWatch.recommendedTransmitter : TextsDirectWatch.anubisOnly
            confirmation = family == .g7 && slot == 3
                ? .init(title: TextsDirectWatch.watchSlot, message: TextsDirectWatch.watchSlotWarning,
                        actionTitle: TextsDirectWatch.confirmUnusedSlot) : nil
        }
        return .init(id: slot, title: title,
                     detail: isSaved ? TextsDirectWatch.usedWatch : slot == Int(phoneSlot) ? TextsDirectWatch.usedPhone : guidance,
                     isAvailable: isAvailable, confirmation: isSaved ? nil : confirmation)
    }

    private func addConnection(for option: Int, sensorStart: Date, isMgDl: Bool, low: Double, high: Double) -> Bool {
        guard let slot = UInt8(exactly: option) else { return false }
        let configuration = DirectWatchDexcomProfile(transmitterID: transmitterID, slot: slot, isAnubis: isAnubis,
                                                     sensorStartDate: sensorStart, isMgDl: isMgDl, low: low, high: high,
                                                     family: family, pairingCode: pairingCode, deviceName: deviceName)
        guard configuration.isValid() else { return false }
        return DirectWatchSettings.addConnection(configuration, phoneSlot: phoneSlot)
    }
}
