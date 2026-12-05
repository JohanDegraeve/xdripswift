import Foundation

struct DirectWatchBgReading: Codable, Equatable, Identifiable {
    /// Opaque reading ID supplied by the caller.
    let id: String
    let physicalSensorSessionId: String
    let timeStamp: Date
    let mgDl: Double
    /// Optional window in seconds for matching overlapping timestamps.
    let overlapWindow: TimeInterval?
    /// When the Watch obtained this value from the transmitter, independent of phone sync.
    var watchCollectedAt: Date? = nil
    // Older readings stay ungrouped. Backfilled values belong to the session that collected them.
    var collectionSessionId: UUID? = nil
    /// Ownership is recorded per upload service so the phone can continue other destinations.
    var watchNightscoutOwned: Bool? = nil
    var watchDexcomShareOwned: Bool? = nil

    /// Inclusive timestamp bounds. An absent window matches the exact timestamp.
    var overlapBounds: ClosedRange<Date>? {
        let window = overlapWindow ?? 0
        guard window.isFinite, window >= 0 else { return nil }
        let lowerBound = timeStamp.addingTimeInterval(-window)
        let upperBound = timeStamp.addingTimeInterval(window)
        guard lowerBound.timeIntervalSinceReferenceDate.isFinite,
              upperBound.timeIntervalSinceReferenceDate.isFinite else { return nil }
        return lowerBound...upperBound
    }

    var isWatchBackfill: Bool {
        guard let watchCollectedAt else { return false }
        return watchCollectedAt.timeIntervalSince(timeStamp) >= ConstantsDirectWatch.minimumWatchBackfillAge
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
            watchDexcomShareOwned: watchDexcomShareOwned
        )
    }
}

#if os(iOS)
extension DirectWatchDexcomPhysicalSensorSession {
    /// Resolve the active Dexcom session and its accepted values for a Watch import.
    @MainActor static func verifiedImportSession(
        calibrator: Calibrator?, configuration: DirectWatchConfiguration?, activeSensor: Sensor?,
        peripheralManager: BluetoothPeripheralManaging?, sensorSessionIdentityData: Data?
    ) -> (physicalSensorSessionId: String, allowedMgDlRange: ClosedRange<Double>)? {
        guard calibrator is NoCalibrator, let configuration,
              let sensor = activeSensor,
              let transmitter = peripheralManager?.getCGMTransmitter() as? BluetoothTransmitter,
              let peripheral = peripheralManager?.getBluetoothPeripheral(for: transmitter),
              peripheral.blePeripheral.transmitterId == configuration.transmitterID,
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
            physicalSensorSessionId = g5g6(transmitterID: identity.transmitterID, sensorStartCounter: identity.startCounter)
        case .g7:
            let name = peripheral.blePeripheral.name
            guard transmitter is CGMG7Transmitter, peripheral is DexcomG7,
                  name.uppercased() == configuration.transmitterID.uppercased() else { return nil }
            physicalSensorSessionId = g7(deviceName: name)
        }
        guard let physicalSensorSessionId else { return nil }
        return (physicalSensorSessionId, DirectWatchReading.allowedMgDlRange)
    }
}
#endif
