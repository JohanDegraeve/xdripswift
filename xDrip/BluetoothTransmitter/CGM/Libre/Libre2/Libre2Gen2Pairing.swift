// SPDX-License-Identifier: GPL-3.0-or-later
//
// The Gen 2 NFC exchange follows Bjørn Inge Berg's LibreTransmitter PR #1,
// based on Juggluco's Gen2.java and protocol.c by Jaap Korthals Altes.

import Foundation
import Security

enum Libre2Gen2PairingError: LocalizedError {
    case unsupportedSensor, unsupportedCredentials, invalidMemory, invalidCalibration
    case wrongSensor, storage
    case sensorState(LibreSensorState)

    var errorDescription: String? {
        switch self {
        case .unsupportedSensor:
            return String(localized: "This sensor is not a supported Libre 2 or Libre 2 Plus.")
        case .unsupportedCredentials:
            return String(localized: "This Libre 2 sensor uses an unsupported security variant.")
        case .invalidMemory, .invalidCalibration:
            return String(localized: "The Libre 2 sensor data could not be verified. Scan again.")
        case .wrongSensor:
            return String(localized: "This is a different sensor. Use Add CGM to pair a replacement.")
        case .storage:
            return String(localized: "Libre 2 pairing could not be saved or read. Unlock the iPhone and scan again.")
        case .sensorState(let state):
            return state.translatedDescription
        }
    }
}

struct Libre2Gen2Pairing: Codable {
    let uid: Data
    let patchInfo: Data
    let serial: String
    let wearMinutes: Int
    let calibration: LibreCalibrationInfo
    let addressName: String
    let rootSlot: Int
    let provisioning: Data

    static func supports(_ patchInfo: Data) -> Bool {
        guard patchInfo.count == 6 || patchInfo.count == 8 else { return false }
        let bytes = Array(patchInfo)
        // Product type 7 shares the security protocol but is a different sensor family.
        return bytes[2] >> 4 == Libre2Gen2.productType && (try? Libre2Gen2.securityGeneration(patchInfo: bytes)) == 2
    }

    func matchesAdvertisement(_ name: String) -> Bool {
        let normalized = name.uppercased()
        if normalized == addressName { return true }
        guard normalized.hasPrefix("ABBOTT"), normalized.count == 6 + serial.count else { return false }
        return normalized.suffix(10) == serial.suffix(10)
    }

    static func pair(uid: Data, patchInfo: Data, expectedSerial: String?, roots: Libre2Gen2RootKeys,
                     activation: Libre2NFCActivation? = nil, send: (Data) async throws -> Data) async throws -> Libre2Gen2Pairing {
        guard supports(patchInfo),
              let sensor = LibreSensorSerialNumber(withUID: uid, with: .libre2) else {
            throw Libre2Gen2PairingError.unsupportedSensor
        }
        let serial = sensor.serialNumber
        guard expectedSerial == nil || expectedSerial == serial else {
            throw Libre2Gen2PairingError.wrongSensor
        }

        // Retry each exchange individually while the phone remains near the tag.
        func command(_ bytes: [UInt8]) async throws -> [UInt8] {
            for attempt in 1...5 {
                try Task.checkCancellation()
                do {
                    return Array(try await send(Data(bytes)))
                } catch {
                    if attempt == 5 || Task.isCancelled { throw error }
                }
            }
            throw Libre2Gen2PairingError.invalidMemory
        }

        let slot = try Libre2Gen2.parseKeyIndex(response: try await command([Libre2Gen2.cmdReadRootSlot]))
        guard let credential = roots.credential(rootSlot: slot) else {
            throw Libre2Gen2PairingError.unsupportedCredentials
        }

        func readFRAM(blocks: Int) async throws -> [UInt8] {
            let exchange = try Libre2Gen2NFCExchange(uid: Array(uid), credential: credential)
            let challenge = try await command([Libre2Gen2.cmdReadChallenge])
            let read = try exchange.request(challenge: challenge, command: Libre2Gen2.cmdAuthenticateFRAMRead)
            let key = try exchange.dataKey(reply: try await command(read))
            var fram = [UInt8]()
            fram.reserveCapacity(blocks * 8)
            for first in stride(from: 0, to: blocks, by: 3) {
                let count = min(3, blocks - first)
                let reply = try await command([Libre2Gen2.cmdReadBlocks, UInt8(first), UInt8(count - 1)])
                let headerLength = Libre2Gen2.nfcReplyHeaderLength
                guard reply.count == headerLength + count * 8 else { throw Libre2Gen2PairingError.invalidMemory }
                fram += try exchange.decryptBlocks(dataKey: key, firstBlock: first, encrypted: Array(reply[headerLength...]))
            }
            return fram
        }

        func verifyCRC(_ fram: [UInt8], in region: Range<Int>) throws {
            let storedCRC = UInt16(fram[region.lowerBound]) | (UInt16(fram[region.lowerBound + 1]) << 8)
            guard Libre2Gen2.crc16(fram[region].dropFirst(2)) == storedCRC else { throw Libre2Gen2PairingError.invalidMemory }
        }

        if let activation {
            // The header can establish that a sensor is fresh before the rest of FRAM is initialized.
            try await activation.perform {
                let header = try await readFRAM(blocks: 3)
                try verifyCRC(header, in: 0..<24)
                return LibreSensorState(stateByte: header[4])
            } sendStart: {
                let exchange = try Libre2Gen2NFCExchange(uid: Array(uid), credential: credential)
                let challenge = try await command([Libre2Gen2.cmdReadChallenge])
                let request = try exchange.request(challenge: challenge, command: Libre2Gen2.cmdActivate)
                try Task.checkCancellation()
                // The activation write bypasses the retry helper. The next exchange reads state.
                activation.willSend()
                let reply = try await send(Data(request))
                _ = try exchange.commandReply(Array(reply), payloadCount: 5)
            }
        }

        // Read all 43 blocks before trusting the calibration and wear time in memory.
        let fram = try await readFRAM(blocks: 43)
        try verifyCRC(fram, in: 0..<24)
        let state = LibreSensorState(stateByte: fram[4])
        guard state == .starting || state == .ready || state == .expired else {
            throw Libre2Gen2PairingError.sensorState(state)
        }
        try verifyCRC(fram, in: 24..<320)
        try verifyCRC(fram, in: 320..<344)
        let age = Int(fram[316]) | (Int(fram[317]) << 8)
        let wearMinutes = Int(fram[326]) | (Int(fram[327]) << 8)
        guard wearMinutes >= ConstantsLibre.libre2WarmupMinutes else { throw Libre2Gen2PairingError.invalidMemory }
        guard age <= wearMinutes else { throw Libre2Gen2PairingError.sensorState(.expired) }
        let calibration = LibreCalibrationInfo(bytes: Data(fram), libreSensorType: .libre2)
        guard LibreMeasurement.hasValidFactoryCalibration(calibration) else {
            throw Libre2Gen2PairingError.invalidCalibration
        }

        // Enable streaming only after the sensor and its calibration have been verified.
        let streamExchange = try Libre2Gen2NFCExchange(uid: Array(uid), credential: credential)
        let streamChallenge = try await command([Libre2Gen2.cmdReadChallenge])
        let enable = try streamExchange.request(challenge: streamChallenge, command: Libre2Gen2.cmdEnableStreaming)
        let payload = try streamExchange.commandReply(try await command(enable), payloadCount: 9)
        return Libre2Gen2Pairing(uid: uid, patchInfo: patchInfo, serial: serial, wearMinutes: wearMinutes,
                                calibration: calibration, addressName: Data(payload.prefix(6).reversed()).hexEncodedString().uppercased(),
                                rootSlot: slot, provisioning: Data(streamExchange.streamingAuthData(enableStreamingPayload: payload)))
    }
}

/// Pairing data and calibration are written as one sensor-scoped Keychain item.
enum Libre2Gen2PairingStore {
    private static func query(serial: String) -> [String: Any] {
        [kSecClass as String: kSecClassGenericPassword,
         kSecAttrService as String: (Bundle.main.bundleIdentifier ?? "xdrip") + ".libre2gen2",
         kSecAttrAccount as String: serial,
         kSecAttrSynchronizable as String: false]
    }

    static func load(serial: String) throws -> Libre2Gen2Pairing? {
        var request = query(serial: serial)
        request[kSecReturnData as String] = true
        request[kSecMatchLimit as String] = kSecMatchLimitOne
        var item: CFTypeRef?
        let status = SecItemCopyMatching(request as CFDictionary, &item)
        if status == errSecItemNotFound { return nil }
        guard status == errSecSuccess, let data = item as? Data else { throw Libre2Gen2PairingError.storage }
        let pairing = try JSONDecoder().decode(Libre2Gen2Pairing.self, from: data)
        guard pairing.serial == serial, Libre2Gen2Pairing.supports(pairing.patchInfo),
              LibreSensorSerialNumber(withUID: pairing.uid, with: .libre2)?.serialNumber == serial,
              Libre2Gen2RootKeys.rootSlots.contains(pairing.rootSlot),
              pairing.provisioning.count == Libre2Gen2.streamingAuthLength,
              (ConstantsLibre.libre2WarmupMinutes...Int(UInt16.max)).contains(pairing.wearMinutes),
              LibreMeasurement.hasValidFactoryCalibration(pairing.calibration) else {
            throw Libre2Gen2PairingError.storage
        }
        return pairing
    }

    static func save(_ pairing: Libre2Gen2Pairing) throws {
        let key = query(serial: pairing.serial)
        let attributes: [String: Any] = [
            kSecValueData as String: try JSONEncoder().encode(pairing),
            kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        ]
        let status = SecItemUpdate(key as CFDictionary, attributes as CFDictionary)
        if status == errSecItemNotFound {
            guard SecItemAdd(key.merging(attributes) { _, new in new } as CFDictionary, nil) == errSecSuccess else {
                throw Libre2Gen2PairingError.storage
            }
        } else if status != errSecSuccess {
            throw Libre2Gen2PairingError.storage
        }
    }
}
