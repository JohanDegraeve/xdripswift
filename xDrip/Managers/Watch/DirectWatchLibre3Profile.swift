//
//  DirectWatchLibre3Profile.swift
//  xdripswift
//
//  Created by Paul Plant on 7/12/26.
//  Copyright © 2026 Johan Degraeve. All rights reserved.
//

// Validates the Libre 3 grant and keeps reconnect credentials separate from the persisted transfer profile.

import CryptoKit
import Foundation

/// Safe to persist in a handoff receipt. The PIN and reconnect key travel only in a live message.
struct DirectWatchLibre3Profile: Codable, Equatable {
    static let credentialMessageKey = "directWatchLibre3Provisioning"
    static let maximumProvisioningBytes = 16_384

    let binding: DirectWatchPolicyControls.Binding
    let sensorStartDate: Date
    let credentialID: String

    var physicalSensorSessionID: String { "libre3:\(binding.deviceID):\(binding.sensorSessionID)" }
    var store: Libre3CredentialStore {
        Libre3CredentialStore(service: (Bundle.main.bundleIdentifier ?? "xdrip") + ".directWatch.libre3." + credentialID)
    }

    init?(binding: DirectWatchPolicyControls.Binding, record: Libre3PairingRecord) {
        guard record.serial == binding.deviceID, let start = record.startedAt,
              start.timeIntervalSince1970.isFinite, let credentialID = Self.credentialID(record) else { return nil }
        self.binding = binding
        self.sensorStartDate = start
        self.credentialID = credentialID
    }

    static func decode(_ data: Data, binding: DirectWatchPolicyControls.Binding) -> Self? {
        guard let profile = try? JSONDecoder().decode(Self.self, from: data), profile.binding == binding,
              profile.sensorStartDate.timeIntervalSince1970.isFinite,
              profile.credentialID.count == 64, profile.credentialID.utf8.allSatisfy({
                  (48...57).contains($0) || (97...102).contains($0)
              }) else { return nil }
        return profile
    }

    func matches(_ record: Libre3PairingRecord) -> Bool {
        record.serial == binding.deviceID && record.startedAt == sensorStartDate
            && Self.credentialID(record) == credentialID
    }

    private static func credentialID(_ record: Libre3PairingRecord) -> String? {
        guard record.nfcCompleted, record.authenticated, !record.sensorEnded, record.cryptoVersion == 1,
              record.warmupMinutes > 0, record.wearMinutes > record.warmupMinutes,
              let pin = record.blePIN, pin.count == 4,
              let key = record.phase5Key, key.count == 16,
              let address = record.bleAddress?.replacingOccurrences(of: ":", with: ""),
              address.count == 12, address.allSatisfy(\.isHexDigit) else { return nil }
        // The fingerprint fences stale provisioning without putting credentials in a grant or its restart record.
        let credentials = key + pin + Data(address.uppercased().utf8) + Data(record.serial.utf8)
        return SHA256.hash(data: credentials).map { String(format: "%02x", $0) }.joined()
    }

    struct Provisioning: Codable {
        let grant: DirectWatchPolicyControls.Grant.ID
        let record: Libre3PairingRecord
    }
}
