//
//  DirectWatchDexcomProfile.swift
//  xdripswift
//
//  Created by Reinier Nederstigt on 5/12/26.
//  Copyright © 2026 Johan Degraeve. All rights reserved.
//

// Defines Dexcom setup identity, Bluetooth slot checks and the shared Watch configuration payload.

import Foundation

enum DirectWatchTransmitterFamily: String, Codable {
    case g6
    case g7

    func availableSlots(isAnubis: Bool) -> [UInt8] {
        self == .g7 || isAnubis ? [1, 2, 3] : [1, 2]
    }
}

/// Configuration shared by the phone and Watch, without Core Data or Bluetooth objects.
struct DirectWatchDexcomProfile: Codable, DirectWatchSetup {
    static let uploadServices: [DirectWatchUploadService] = [.nightscout, .dexcomShare, .openGluck]

    var transmitterID: String
    let slot: UInt8
    let isAnubis: Bool
    var sensorStartDate: Date
    var isMgDl: Bool
    var low: Double
    var high: Double
    // Older stored configurations may not contain the family or pairing code.
    var family: DirectWatchTransmitterFamily? = nil
    var pairingCode: String? = nil
    var deviceName: String? = nil
    // Optional so older phone and Watch builds can still exchange collection configuration.
    // Missing or invalid schedules silence their alerts without stopping Bluetooth collection.
    var urgentLowSchedule: [DirectWatchAlertEntry]? = nil
    var lowSchedule: [DirectWatchAlertEntry]? = nil

    var transmitterFamily: DirectWatchTransmitterFamily { family ?? .g6 }
    var needsG7NameMigration: Bool {
        transmitterFamily == .g7 && transmitterID.uppercased() == ConstantsBluetoothPairing.dummyDexcomG7TypeTransmitterId
    }
    var connectionIdentity: DirectWatchConnectionIdentity {
        DirectWatchConnectionIdentity(transmitterID: transmitterID, family: transmitterFamily, slot: slot)
    }

    func matches(transmitterID: String?, family: DirectWatchTransmitterFamily) -> Bool {
        self.transmitterID == transmitterID && transmitterFamily == family
    }

    func usesDistinctSlot(from phoneSlot: UInt8?) -> Bool {
        slot != phoneSlot
    }

    func isValid(phoneSlot: UInt8? = nil) -> Bool {
        guard transmitterFamily.availableSlots(isAnubis: isAnubis).contains(slot), usesDistinctSlot(from: phoneSlot),
              sensorStartDate.timeIntervalSince1970.isFinite,
              low.isFinite, high.isFinite, low > 0, high > low else { return false }
        switch transmitterFamily {
        case .g6:
            return transmitterID.count == 6 && transmitterID.allSatisfy { $0.isASCII && ($0.isLetter || $0.isNumber) }
        case .g7:
            return transmitterID.uppercased().hasPrefix("DX") && transmitterID.count >= 4
                && Self.isValidG7PairingCode(pairingCode)
        }
    }

    static func isValidG7PairingCode(_ code: String?) -> Bool {
        code?.count == 4 && code?.allSatisfy(\.isNumber) == true
    }
}

// The stock Watch decoder and existing setup routes use this spelling.
typealias DirectWatchConfiguration = DirectWatchDexcomProfile

/// The configured Watch host compares bindings and timestamps. Teal supplies the native setup.
struct DirectWatchConfiguredSetup: DirectWatchSetup, Codable {
    fileprivate let dexcomProfile: DirectWatchDexcomProfile

    var connectionIdentity: DirectWatchConnectionIdentity { dexcomProfile.connectionIdentity }
    var sensorStartDate: Date { dexcomProfile.sensorStartDate }

    fileprivate init(dexcomProfile: DirectWatchDexcomProfile) {
        self.dexcomProfile = dexcomProfile
    }

    // The existing Watch record encodes the profile directly under its configuration key.
    init(from decoder: Decoder) throws {
        dexcomProfile = try DirectWatchDexcomProfile(from: decoder)
    }

    func encode(to encoder: Encoder) throws {
        try dexcomProfile.encode(to: encoder)
    }
}

extension DirectWatchDexcomProfile {
    init(configuredSetup: DirectWatchConfiguredSetup) { self = configuredSetup.dexcomProfile }

    var configuredSetup: DirectWatchConfiguredSetup { .init(dexcomProfile: self) }
}

struct DirectWatchReading: Codable, Equatable, Identifiable {
    static let allowedMgDlRange: ClosedRange<Double> = 12...400
    let transmitterID: String
    let sensorStartCounter: UInt32
    let sensorStartDate: Date
    let transmitterSeconds: UInt32
    let measuredAt: Date
    let mgDl: Double
    let state: UInt8
    var family: DirectWatchTransmitterFamily? = nil
    var collectedAt: Date? = nil
    var collectionSessionID: UUID? = nil
    var watchNightscoutOwned: Bool? = nil
    var watchDexcomShareOwned: Bool? = nil

    var id: String { "\(family == .g7 ? "g7:" : "")\(transmitterID):\(sensorStartCounter):\(transmitterSeconds)" }
    var isUsable: Bool { (state == 6 || state == 7) && mgDl.isFinite && Self.allowedMgDlRange.contains(mgDl) }

    /// Accept only this transmitter's active sensor, plausible native values and nonfuture samples.
    func belongs(to configuration: DirectWatchDexcomProfile, now: Date = Date()) -> Bool {
        transmitterID == configuration.transmitterID && (family ?? .g6) == configuration.transmitterFamily && isUsable
            && abs(sensorStartDate.timeIntervalSince(configuration.sensorStartDate)) <= 120
            && measuredAt >= sensorStartDate && measuredAt <= now.addingTimeInterval(60)
            && transmitterSeconds >= sensorStartCounter && sensorStartCounter > 0
    }
}

enum DirectWatchDexcomPhysicalSensorSession {
    static func g5g6(transmitterID: String, sensorStartCounter: UInt32) -> String? {
        guard !transmitterID.isEmpty, sensorStartCounter > 0 else { return nil }
        return "physical-session:g5g6:\(transmitterID.uppercased()):\(sensorStartCounter)"
    }

    static func g7(deviceName: String) -> String? {
        let name = deviceName.uppercased()
        guard name.hasPrefix("DX"), name.count >= 4, name != "DX0000" else { return nil }
        return "physical-session:g7:\(name)"
    }
}

extension DirectWatchReading {
    /// Converts an already-validated Dexcom reading. Returns nil when its physical sensor session is unavailable.
    func asDirectWatchBgReading() -> DirectWatchBgReading? {
        let sessionIdentity: String?
        switch family ?? .g6 {
        case .g6:
            sessionIdentity = DirectWatchDexcomPhysicalSensorSession.g5g6(
                transmitterID: transmitterID, sensorStartCounter: sensorStartCounter)
        case .g7:
            sessionIdentity = DirectWatchDexcomPhysicalSensorSession.g7(deviceName: transmitterID)
        }
        guard let sessionIdentity else { return nil }

        return DirectWatchBgReading(
            id: id,
            physicalSensorSessionId: sessionIdentity,
            timeStamp: measuredAt,
            mgDl: mgDl,
            overlapWindow: ConstantsDirectWatch.nativeReadingDuplicateWindow,
            watchCollectedAt: collectedAt,
            collectionSessionId: collectionSessionID,
            watchNightscoutOwned: watchNightscoutOwned,
            watchDexcomShareOwned: watchDexcomShareOwned,
            dexcom: self
        )
    }
}

/// Opaque connection equality for setup, collection control, and telemetry.
struct DirectWatchConnectionIdentity: Codable, Equatable {
    // These keys are persisted in existing controls, telemetry, and Watch snapshots.
    private let transmitterID: String
    private let family: DirectWatchTransmitterFamily
    private let slot: UInt8

    init(transmitterID: String, family: DirectWatchTransmitterFamily, slot: UInt8) {
        self.transmitterID = transmitterID
        self.family = family
        self.slot = slot
    }
}

enum DirectWatchDexcomCollectionPolicy {
    enum InvalidConnectionRecovery: Equatable {
        case retryWithoutOptions
        case stopInvalidRequest
    }

    static func invalidConnectionRecovery(usedDelayOption: Bool) -> InvalidConnectionRecovery {
        usedDelayOption ? .retryWithoutOptions : .stopInvalidRequest
    }
    enum PendingRecovery: Equatable {
        case wait
        case retrySavedPeripheral
        case discoverInForeground
    }

    // Retry a stalled connection before it blocks another reading cycle.
    static let pendingConnectionLimit: TimeInterval = 2 * 60
    static let discoveryFallbackLimit: TimeInterval = 6 * 60
    static let savedPeripheralRetriesBeforeDiscovery = 2

    /// Let G6 finish its current advertising window without repeatedly authenticating
    /// the same sample. CoreBluetooth owns this delay even while watchOS suspends us.
    static func reconnectDelay(family: DirectWatchTransmitterFamily, completedAt: Date?, failedAttempts: Int, now: Date) -> TimeInterval {
        let cycleDelay: TimeInterval
        if family == .g6, let completedAt {
            // Clamp backward clock changes as well as the completed advertising window.
            let elapsed = max(0, now.timeIntervalSince(completedAt))
            cycleDelay = max(0, 60 - elapsed)
        } else { cycleDelay = 0 }
        let failureDelay: TimeInterval = failedAttempts > 0 ? min(30, pow(2, Double(min(failedAttempts, 5)))) : 0
        return max(cycleDelay, failureDelay)
    }

    static func pendingRecovery(startedAt: Date?, now: Date, isForeground: Bool, savedRetryCount: Int) -> PendingRecovery {
        guard let startedAt else { return .wait }
        let age = now.timeIntervalSince(startedAt)
        if !isForeground {
            // A restored request can remain connecting for hours without a failure callback.
            // Use an execution opportunity already granted by watchOS to retry the same bond,
            // once it has exceeded the normal connection wait. Issuing the retry resets
            // startedAt, so repeated phone messages cannot create a cancellation loop.
            // Discovery and central-manager recreation remain foreground-only recovery.
            return age >= pendingConnectionLimit ? .retrySavedPeripheral : .wait
        }
        guard age >= pendingConnectionLimit else { return .wait }
        return savedRetryCount < savedPeripheralRetriesBeforeDiscovery ? .retrySavedPeripheral : .discoverInForeground
    }

    static func setupEffects(
        _ previous: DirectWatchDexcomProfile?, _ next: DirectWatchDexcomProfile?
    ) -> (restartBluetooth: Bool, credentialsChanged: Bool) {
        let credentialsChanged = previous?.transmitterFamily == .g7
            && previous?.transmitterID == next?.transmitterID
            && previous?.slot == next?.slot
            && previous?.pairingCode != next?.pairingCode
        return (requiresBluetoothRestart(previous: previous, next: next), credentialsChanged)
    }

    static func requiresBluetoothRestart(previous: DirectWatchDexcomProfile?, next: DirectWatchDexcomProfile?) -> Bool {
        previous?.transmitterID != next?.transmitterID
            || previous?.transmitterFamily != next?.transmitterFamily
            || previous?.slot != next?.slot
            || previous?.sensorStartDate != next?.sensorStartDate
            || previous?.pairingCode != next?.pairingCode
    }
}
