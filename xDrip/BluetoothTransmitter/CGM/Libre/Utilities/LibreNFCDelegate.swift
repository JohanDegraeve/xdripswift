import Foundation

/// The user-understandable outcome of one NFC sensor scan.
///
/// A Boolean previously made a cancelled or timed-out session look like a sensor failure. Keeping
/// the result typed lets both the normal trace and Activity Log describe what actually happened,
/// while raw Core NFC errors remain restricted to developer tracing.
enum LibreNFCScanResult: Equatable {
    case succeeded
    case failed
    case cancelled
    case timedOut
}

#if os(iOS)
enum Libre2NFCSetupPairing {
    case legacy(uid: Data, patchInfo: Data, decryptedFRAM: Data, serial: String, macAddress: String, sensorStartDate: Date?)
    case gen2(Libre2Gen2Pairing)

    var serial: String {
        switch self {
        case .legacy(_, _, _, let serial, _, _): return serial
        case .gen2(let pairing): return pairing.serial
        }
    }

    var usesGen2: Bool {
        if case .gen2 = self { return true }
        return false
    }

    var legacySensorStartDate: Date? {
        guard case .legacy(_, _, _, _, _, let startDate) = self else { return nil }
        return startDate
    }
}

struct Libre2LegacyNFCSnapshot {
    let fram: Data
    let state: LibreSensorState

    var hasValidFullFRAM: Bool {
        guard fram.count == 344 else { return false }
        return Crc.hasValidCrc16InFirstTwoBytes(Array(fram[24..<320]))
            && Crc.hasValidCrc16InFirstTwoBytes(Array(fram[320..<344]))
    }

    var canConnect: Bool { state == .starting || state == .ready || state == .expired }

    init(fram: Data, uid: Data, patchInfo: Data) throws {
        guard fram.count == 344, uid.count == 8, patchInfo.count >= 6 else {
            throw Libre2Gen2PairingError.invalidMemory
        }

        var bytes = Array(fram)
        if !Crc.hasValidCrc16InFirstTwoBytes(Array(bytes.prefix(24))) {
            bytes = PreLibre2.decryptFRAM(Array(uid), Array(patchInfo), bytes)
            guard Crc.hasValidCrc16InFirstTwoBytes(Array(bytes.prefix(24))) else {
                throw Libre2Gen2PairingError.invalidMemory
            }
        }

        self.fram = Data(bytes)
        state = LibreSensorState(stateByte: bytes[4])
    }

    func sensorStartDate(readAt: Date) -> Date? {
        // The header can be valid before the sensor has initialized its age.
        guard canConnect, fram.count == 344 else { return nil }
        if Crc.hasValidCrc16InFirstTwoBytes(Array(fram[24..<320])) {
            let ageInMinutes = Int(fram[316]) | (Int(fram[317]) << 8)
            return readAt.addingTimeInterval(-TimeInterval(minutes: Double(ageInMinutes)))
        }
        return nil
    }
}

#endif

/// some functions to send FRAM, sensorUID and patchInfo, unlockcode etc. to delegate
protocol LibreNFCDelegate: AnyObject {
    
    func received(sensorUID: Data, patchInfo: Data, fram: Data)

    #if os(iOS)
    func received(gen2Pairing: Libre2Gen2Pairing)
    #endif
    
    
    /// Used to pass back the high-level result of the NFC scan.
    func nfcScanResult(_ result: LibreNFCScanResult)
    
    /// tell the superclass to initiate BLE scanning
    func startBLEScanning()
    
    /// used to pass the recently scanned serial number back
    func nfcScanExpectedDevice(serialNumber: String, macAddress: String)
    
}
