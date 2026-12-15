import Foundation

/// One Bluetooth connection owns this state on the central queue. A reconnect
/// starts from a fresh challenge and discards any fragments from the old session.
final class Libre2Gen2Connection {
    enum Action {
        case write(Data)
        case subscribeToGlucose
        case glucose(Data)
    }

    private enum Phase {
        case subscribing, challenge, sessionInfo, streaming
    }

    private let session: Libre2Gen2Session
    private var phase = Phase.subscribing
    private var partial = Data()
    private var lastFragmentAt: ContinuousClock.Instant?

    init(pairing: Libre2Gen2Pairing, credential: Libre2Gen2Credential) throws {
        session = try Libre2Gen2Session(uid: Array(pairing.uid), credential: credential,
                                        streamingAuthData: Array(pairing.provisioning))
    }

    func didSubscribeToAuthentication() -> Data? {
        guard phase == .subscribing else { return nil }
        phase = .challenge
        return Data([Libre2Gen2.cmdReadChallenge])
    }

    func receiveAuthentication(_ value: Data) throws -> Action? {
        switch phase {
        case .challenge:
            guard value.count == Libre2Gen2.challengeLength else { return nil }
            let response = try session.sessionInfoCommand(challenge: Array(value))
            phase = .sessionInfo
            return .write(Data(response))
        case .sessionInfo:
            // The session reply spans two notifications on the authentication characteristic.
            if value.count == 7 {
                partial = value
            } else if value.count == 18 && partial.count == 7 {
                partial.append(value)
                let info = partial
                partial.removeAll()
                try session.open(sessionInfo: Array(info))
                phase = .streaming
                return .subscribeToGlucose
            }
        case .subscribing, .streaming:
            break
        }
        return nil
    }

    func receiveGlucose(_ value: Data, at now: ContinuousClock.Instant) throws -> Action? {
        guard phase == .streaming else { return nil }
        if let lastFragmentAt, lastFragmentAt.duration(to: now) > .seconds(2) {
            partial.removeAll()
        }
        lastFragmentAt = now
        // A new 20-byte fragment begins a packet even if an earlier packet was incomplete.
        switch (partial.count, value.count) {
        case (_, 20):
            partial = value
        case (20, 18):
            partial.append(value)
        case (38, 8):
            partial.append(value)
            let packet = partial
            partial.removeAll()
            return .glucose(Data(try session.decrypt(packet: Array(packet))))
        default:
            partial.removeAll()
        }
        return nil
    }
}

struct Libre2Gen2GlucoseFrame {
    let age: Int
    let data: Data

    init?(data: Data) {
        guard data.count == Libre2Gen2.payloadLength else { return nil }
        // The calibration bit reader uses offsets relative to the start of the payload.
        self.data = Data(data)
        age = Int(self.data[40]) | (Int(self.data[41]) << 8)
    }

    func readings(calibration: LibreCalibrationInfo, wearMinutes: Int, receivedAt: Date,
                  lastMinute: Int?) -> [GlucoseData] {
        // The persisted marker comes from a 16-bit sensor counter.
        let lastMinute = lastMinute.flatMap { (0...Int(UInt16.max)).contains($0) ? $0 : nil }
        let warmupMinutes = ConstantsLibre.libre2WarmupMinutes
        guard age >= warmupMinutes, age <= wearMinutes, lastMinute.map({ age > $0 }) ?? true,
              let latest = reading(index: 0, minute: age, calibration: calibration, receivedAt: receivedAt) else {
            return []
        }
        guard let lastMinute, age - lastMinute > 7 else { return [latest] }

        // The payload provides fixed trend offsets and three 15-minute history slots.
        // Recover sparse readings only across a gap, leaving the live reading first.
        let trendOffsets = [2, 4, 6, 7, 12, 15]
        var candidates = trendOffsets.enumerated().map { (index: $0.offset + 1, minute: age - $0.element) }
        // At this boundary the history index can refer to either of two 15-minute slots.
        if age % 15 != 2 {
            let newestHistory = (age - 2) / 15 * 15
            candidates += (0..<3).map { (index: 7 + $0, minute: newestHistory - 15 * $0) }
        }

        var readings = [latest]
        var nextMinute = age
        for candidate in candidates.sorted(by: { $0.minute > $1.minute }) {
            guard candidate.minute >= warmupMinutes, candidate.minute - lastMinute >= 5, nextMinute - candidate.minute >= 5,
                  let value = reading(index: candidate.index, minute: candidate.minute, calibration: calibration, receivedAt: receivedAt) else { continue }
            readings.append(value)
            nextMinute = candidate.minute
        }
        return readings
    }

    private func reading(index: Int, minute: Int, calibration: LibreCalibrationInfo, receivedAt: Date) -> GlucoseData? {
        let offset = index * 4
        let raw = LibreCalibrationInfo.readBits(data, offset, 0, 14)
        let temperature = LibreCalibrationInfo.readBits(data, offset, 14, 12) << 2
        let adjustment = LibreCalibrationInfo.readBits(data, offset, 26, 5) << 2
        let negative = LibreCalibrationInfo.readBits(data, offset, 31, 1) != 0
        let date = receivedAt.addingTimeInterval(TimeInterval((minute - age) * 60))
        let measurement = LibreMeasurement(rawGlucose: raw, rawTemperature: temperature, minuteCounter: minute,
                                           date: date, temperatureAdjustment: negative ? -adjustment : adjustment,
                                           libre1DerivedAlgorithmParameters: nil)
        guard let glucose = measurement.validatedFactoryGlucose(calibration: calibration) else { return nil }
        return GlucoseData(timeStamp: date, glucoseLevelRaw: glucose, backfilledAt: index == 0 ? nil : receivedAt)
    }
}
