//
//  DexcomWatchProtocol.swift
//  xDrip
//
//  Created by Paul Plant on 13/10/26.
//  Copyright © 2026 Johan Degraeve. All rights reserved.
//

import Foundation
import CommonCrypto

enum DexcomWatchProtocol {
    /// Dexcom counters are little-endian. Check bounds before indexing notification bytes.
    static func uint32(_ data: Data, at index: Int) -> UInt32? {
        guard index >= 0, data.count >= index + 4 else { return nil }
        return (0..<4).reduce(0) { $0 | UInt32(data[index + $1]) << (8 * $1) }
    }

}

/// G6 authentication and packet checks shared by the phone and Watch.
enum DexcomG6WatchProtocol {
    /// G6 challenges use the existing transmitter-ID key and duplicated eight-byte challenge.
    /// This implements authentication only. Watch collection never starts/stops the sensor.
    static func challengeHash(transmitterID: String, challenge: Data) -> Data? {
        guard transmitterID.utf8.count == 6, challenge.count == 8,
              let key = "00\(transmitterID)00\(transmitterID)".data(using: .utf8) else { return nil }
        let input = challenge + challenge
        var output = [UInt8](repeating: 0, count: 16)
        var moved = 0
        let result = key.withUnsafeBytes { keyBytes in
            input.withUnsafeBytes { inputBytes in
                CCCrypt(CCOperation(kCCEncrypt), CCAlgorithm(kCCAlgorithmAES), CCOptions(kCCOptionECBMode),
                        keyBytes.baseAddress, key.count, nil, inputBytes.baseAddress, input.count,
                        &output, output.count, &moved)
            }
        }
        return result == kCCSuccess ? Data(output.prefix(8)) : nil
    }

    static func command(_ opcode: UInt8) -> Data {
        let data = Data([opcode])
        let crc = checksum(data)
        return data + Data([UInt8(truncatingIfNeeded: crc), UInt8(truncatingIfNeeded: crc >> 8)])
    }

    static func checksum(_ data: Data) -> UInt16 {
        var crc: UInt16 = 0
        for byte in data {
            crc ^= UInt16(byte) << 8
            for _ in 0..<8 { crc = (crc & 0x8000) != 0 ? (crc << 1) ^ 0x1021 : crc << 1 }
        }
        return crc
    }

    /// The final two bytes are the CRC in little-endian order, separate from the payload.
    static func hasValidCRC(_ data: Data) -> Bool {
        guard data.count >= 3 else { return false }
        return checksum(Data(data.dropLast(2))) == UInt16(data[data.count - 2]) | UInt16(data[data.count - 1]) << 8
    }


    static func glucose(_ data: Data) -> (seconds: UInt32, value: Double, state: UInt8)? {
        guard data.count >= 16, data.first == 0x31 || data.first == 0x4f, hasValidCRC(data),
              let seconds = DexcomWatchProtocol.uint32(data, at: 6) else { return nil }
        return (seconds, Double(UInt16(data[10]) | UInt16(data[11] & 0x0f) << 8), data[12])
    }
}

/// The Watch's primary G7 collector uses the same 0x4E packet layout as the iPhone parser.
/// Returning a complete reading here keeps family and session checks common to both devices.
enum DexcomG7WatchProtocol {
    /// G7 includes the reading's age, allowing measurement time to remain distinct from BLE
    /// receipt. Family/session validation below prevents cached or unusable values being shown.
    static func reading(_ data: Data, configuration: DirectWatchConfiguration, receivedAt: Date = .now) -> DirectWatchReading? {
        guard configuration.transmitterFamily == .g7, data.count >= 19,
              data[0] == 0x4E, data[1] == 0 else { return nil }
        let transmitterTime = DexcomWatchProtocol.uint32(data, at: 2) ?? 0
        let age = UInt32(data[10]) | UInt32(data[11]) << 8
        let raw = UInt16(data[12]) | UInt16(data[13]) << 8
        guard transmitterTime >= age, raw != 0xFFFF else { return nil }
        let sensorAge = transmitterTime - age
        let measuredAt = receivedAt.addingTimeInterval(-Double(age))
        let reading = DirectWatchReading(transmitterID: configuration.transmitterID,
                                     sensorStartCounter: 1,
                                     sensorStartDate: measuredAt.addingTimeInterval(-Double(sensorAge)),
                                     transmitterSeconds: sensorAge, measuredAt: measuredAt,
                                     mgDl: Double(raw & 0x0FFF), state: data[14], family: .g7)
        return reading.belongs(to: configuration, now: receivedAt) ? reading : nil
    }
}

/// One history transfer is anchored to the accepted current response on this BLE connection.
struct DexcomWatchBackfill {
    private static let minimumGap: TimeInterval = 5 * 60 + 30
    private static let maximumHistory: TimeInterval = 6 * 60 * 60
    let liveReading: DirectWatchReading
    let window: ClosedRange<Date>

    init?(liveReading: DirectWatchReading, collectionStartedAt: Date, storedReadingTimes: [Date],
          deferredWindows: Set<ClosedRange<Date>> = []) {
        let earliest = max(collectionStartedAt, liveReading.sensorStartDate,
                           liveReading.measuredAt.addingTimeInterval(-Self.maximumHistory))
        guard liveReading.measuredAt > earliest else { return nil }
        let previousTimes = storedReadingTimes.filter { $0 >= earliest && $0 < liveReading.measuredAt }.sorted(by: >)
        var next = liveReading.measuredAt
        // Check prior gaps as well, so a partially delivered batch can be completed on a later connection.
        for previous in previousTimes + [earliest] where previous < next {
            let minimumGap = previous == earliest ? 5 * 60 : Self.minimumGap
            let candidate = previous...next
            if next.timeIntervalSince(previous) > minimumGap, !deferredWindows.contains(candidate) {
                self.liveReading = liveReading
                window = candidate
                return
            }
            next = previous
        }
        return nil
    }

    func reading(seconds: UInt32, glucose: Double, state: UInt8) -> DirectWatchBgReading? {
        guard seconds >= liveReading.sensorStartCounter, seconds < liveReading.transmitterSeconds else { return nil }
        let date = liveReading.measuredAt.addingTimeInterval(-Double(liveReading.transmitterSeconds - seconds))
        guard window.contains(date), date < window.upperBound else { return nil }
        let history = DirectWatchReading(transmitterID: liveReading.transmitterID, sensorStartCounter: liveReading.sensorStartCounter,
            sensorStartDate: liveReading.sensorStartDate, transmitterSeconds: seconds, measuredAt: date,
            mgDl: glucose, state: state, family: liveReading.family)
        guard history.isUsable, var reading = history.asDirectWatchBgReading() else { return nil }
        reading.watchBackfilled = true
        return reading
    }

    func reading(fromG7 data: Data) -> DirectWatchBgReading? {
        guard let message = DexcomG7BackfillMessage(data: data, sensorStartDate: liveReading.sensorStartDate) else { return nil }
        return reading(seconds: message.timeStampSincePairing, glucose: message.calculatedValue, state: message.state)
    }

    /// G7 requests history using two little-endian sensor ages on the control characteristic.
    /// https://github.com/gui-dos/DiaBLE/blob/cfc3a94/DiaBLE/DexcomG7.swift#L274-L281
    func g7Request() -> Data? {
        guard liveReading.family == .g7,
              let start = UInt32(exactly: window.lowerBound.timeIntervalSince(liveReading.sensorStartDate).rounded(.down)),
              let end = UInt32(exactly: window.upperBound.timeIntervalSince(liveReading.sensorStartDate).rounded(.up)),
              start < end else { return nil }
        var request = Data([DexcomTransmitterOpCode.backfillFinished.rawValue])
        request.append(start)
        request.append(end)
        return request
    }

    func readings(fromG6 stream: DexcomBackfillStream) -> [DirectWatchBgReading] {
        stream.decode().compactMap { sample in
            guard let seconds = UInt32(exactly: sample.dexTime) else { return nil }
            return reading(seconds: seconds, glucose: Double(sample.glucose), state: sample.state)
        }
    }
}
