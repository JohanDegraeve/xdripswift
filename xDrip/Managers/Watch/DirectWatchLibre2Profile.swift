//
//  DirectWatchLibre2Profile.swift
//  xdripswift
//
//  Created by Reinier Nederstigt on 5/12/26.
//  Copyright © 2026 Johan Degraeve. All rights reserved.
//

// Defines the native Libre 2 EU settings that follow one sensor through a confirmed handoff.

import CoreBluetooth
import Foundation

/// The native Libre 2 inputs for one saved Watch, device, and sensor session.
struct DirectWatchLibre2Profile: Codable {
    static let uploadServices = Set(DirectWatchDexcomProfile.uploadServices)

    let binding: DirectWatchPolicyControls.Binding
    let sensorStartDate: Date
    let sensorUID: Data
    let patchInfo: Data
    let advertisementName: String
    let unlockCode: UInt32
    var unlockCounter: UInt16
    let nonFixedSlopeEnabled: Bool
    let webOOPEnabled: Bool
    let parameters: Libre1DerivedAlgorithmParameters

    var readingIDPrefix: String { "libre2:\(sensorUID.hexEncodedString()):" }

    /// Includes the saved sensor entry as well as the physical UID.
    var physicalSensorSessionId: String { readingIDPrefix + binding.sensorSessionID }

    func acceptsUnlockCounter(_ counter: UInt16) -> Bool {
        counter >= unlockCounter && counter < UInt16.max
    }

    /// A collection starts above what the iPhone used and above what this Watch reserved before, manually or automatically.
    func startingCounter(reserved: UInt16?) -> UInt16 { max(unlockCounter, reserved ?? 0) }

    static func decode(_ data: Data, for binding: DirectWatchPolicyControls.Binding) -> Self? {
        guard let profile = try? JSONDecoder().decode(Self.self, from: data),
              profile.matches(binding) else { return nil }
        return profile
    }

    func matches(_ binding: DirectWatchPolicyControls.Binding) -> Bool {
        // Stock derives the serial from the eight-byte NFC UID and reads six patch bytes for F001.
        // Its defaults accessor substitutes the stock code for zero, so only accept an effective code.
        guard self.binding == binding, !binding.watchID.isEmpty, !binding.sensorSessionID.isEmpty,
              sensorStartDate.timeIntervalSince1970.isFinite,
              sensorUID.count == 8, patchInfo.count >= 6,
              unlockCode != 0, unlockCounter < UInt16.max,
              webOOPEnabled, parameters.serialNumber == binding.deviceID,
              let type = LibreSensorType.type(patchInfo: patchInfo.hexEncodedString()),
              type.requiresLibre2Decryption,
              LibreSensorSerialNumber(withUID: sensorUID, with: type)?.serialNumber == binding.deviceID else {
            return false
        }

        if type.usesMacAddressAsBluetoothName {
            return Data(hexadecimalString: advertisementName)?.count == 6
        }
        return advertisementName == "ABBOTT" + binding.deviceID
    }
}

@MainActor
func pollDirectWatchBluetoothLink(
    until deadline: ContinuousClock.Instant, canContinue: () -> Bool,
    state: () -> CBManagerState, matches: () -> Bool
) async -> Bool {
    let clock = ContinuousClock()
    while clock.now < deadline, canContinue() {
        switch state() {
        case .poweredOn:
            if matches() { return true }
        case .unknown, .resetting:
            break
        default:
            return false
        }
        do { try await clock.sleep(until: min(deadline, clock.now + .milliseconds(150))) }
        catch { return false }
    }
    return false
}
