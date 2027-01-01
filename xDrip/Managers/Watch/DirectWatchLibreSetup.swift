//
//  DirectWatchLibreSetup.swift
//  xdripswift
//
//  Created by Reinier Nederstigt on 5/12/26.
//  Copyright © 2026 Johan Degraeve. All rights reserved.
//

// Resolves one Direct to Watch setup screen for Libre 2 EU and Libre 3. The adapters supply readiness and Bluetooth state.

import CoreData
import Foundation

/// Resolves Direct to Watch controls for the selected saved Libre sensor.
enum DirectWatchLibreSetup {
    static func detail(
        for peripheral: BluetoothPeripheral, manager: BluetoothPeripheralManaging?, watchManager: WatchManager?
    ) -> DirectWatchDetailSetup? {
        guard let sensor = peripheral as? DirectWatchSingleLinkSelection.Peripheral,
              !sensor.isDeleted, !sensor.isInserted, let watchManager else { return nil }
        let isLibre3 = sensor is Libre3
        guard isLibre3 || (sensor as? Libre2)?.usesGen2 == false else { return nil }
        let peripheralID = sensor.objectID
        let canPrepare: @MainActor () -> Bool = { [weak manager] in
            if isLibre3 {
                return manager.map { DirectWatchLibre3Phone.activePeripheralID(manager: $0) == peripheralID } ?? false
            }
            return DirectWatchLibre2Phone.canPrepare(for: peripheralID, manager: manager)
        }
        let handoff: (@MainActor (DirectWatchPolicyControls.Direction) async throws -> Void)?
        if let manager {
            handoff = { [weak manager] direction in
                guard let manager else { throw DirectWatchSingleLinkPolicy.HandoffError.unavailable }
                try await watchManager.singleLink.handoffSingleLink(direction, for: peripheralID, manager: manager)
            }
        } else {
            handoff = nil
        }
        let readingStatus: @MainActor (Date) -> DirectWatchReadingStatus = {
            watchManager.singleLink.singleLinkReadingStatus(for: peripheralID, at: $0)
        }
        return DirectWatchDetailSetup(sectionID: isLibre3 ? "libre-3" : "libre-2", link: .singleLink(
            readStatus: { watchManager.singleLink.watchStandbyStatus(for: peripheralID, canPrepare: canPrepare()) },
            updateStandby: { _ = try await watchManager.singleLink.updateWatchStandby($0, for: peripheralID, canPrepare: canPrepare) },
            handoff: handoff,
            liveControls: .init(uploadServices: DirectWatchLibre2Profile.uploadServices,
                                connectionReport: { watchManager.singleLink.singleLinkConnectionReport(for: peripheralID) },
                                readingStatus: readingStatus,
                                sensorReadiness: { [weak manager] now in
                                    phoneSensorReadiness(for: sensor, manager: manager, watchManager: watchManager, at: now)
                                },
                                syncOverride: { watchManager.singleLink.singleLinkSyncOverride(for: peripheralID) },
                                setSyncBlocked: { watchManager.singleLink.setSingleLinkSyncBlocked($0, for: peripheralID) },
                                cancelQueuedHandoff: { watchManager.singleLink.cancelQueuedHandoff(for: peripheralID) },
                                autoHandoff: isLibre3 ? nil : watchManager.autoHandoff)
        ), readingStatus: .init(isEnabled: { readingStatus(.now) != .off }, at: readingStatus))
    }

    @MainActor private static func phoneSensorReadiness(
        for sensor: DirectWatchSingleLinkSelection.Peripheral, manager: BluetoothPeripheralManaging?,
        watchManager: WatchManager, at now: Date
    ) -> DirectWatchSensorReadiness? {
        if let libre3 = sensor as? Libre3 {
            let transmitter = manager?.getBluetoothTransmitter(for: libre3, createANewOneIfNecesssary: false) as? CGMLibre3Transmitter
            let status = transmitter?.sensorStatus ?? libre3.status.flatMap(Libre3SensorStatus.init(storedValue:))
            switch status {
            case .warmingUp: return .warmingUp
            case .okay, .expired, .replaceSensor: return nil
            default: break
            }
            if let startedAt = libre3.startedAt, libre3.warmupMinutes > 0,
               startedAt.addingTimeInterval(Double(libre3.warmupMinutes) * 60) > now {
                return .warmingUp
            }
            return status == .waitingForGlucose ? .waitingForReading : nil
        }

        guard let libre2 = sensor as? Libre2, !libre2.usesGen2, libre2.blePeripheral.shouldconnect else { return nil }
        let warmupMinutes = Double(ConstantsLibre.libre2WarmupMinutes)
        let isWarmingUp = UserDefaults.standard.activeSensorStartDate.map {
            $0.addingTimeInterval(warmupMinutes * 60) > now
        } ?? (libre2.sensorTimeInMinutes.map { Double($0) < warmupMinutes } ?? false)
        if isWarmingUp { return .warmingUp }
        return watchManager.hasReadingForActiveDirectWatchSensor() ? nil : .waitingForReading
    }

    @MainActor static func readingStatus(
        for peripheral: BluetoothPeripheral, at date: Date, watchManager: WatchManager?
    ) -> DirectWatchReadingStatus? {
        guard let sensor = peripheral as? DirectWatchSingleLinkSelection.Peripheral, (sensor as? Libre2)?.usesGen2 == false || sensor is Libre3 else { return nil }
        return watchManager?.singleLink.singleLinkReadingStatus(for: sensor.objectID, at: date)
    }
}
