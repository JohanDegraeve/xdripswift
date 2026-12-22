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
        guard (fram.count == 24 || fram.count == 344), uid.count == 8, patchInfo.count >= 6 else {
            throw Libre2Gen2PairingError.invalidMemory
        }

        var bytes = Array(fram)
        if !Crc.hasValidCrc16InFirstTwoBytes(Array(bytes.prefix(24))) {
            bytes = bytes.count == 24
                ? PreLibre2.decryptFRAMHeader(Array(uid), Array(patchInfo), bytes)
                : PreLibre2.decryptFRAM(Array(uid), Array(patchInfo), bytes)
            guard Crc.hasValidCrc16InFirstTwoBytes(Array(bytes.prefix(24))) else {
                throw Libre2Gen2PairingError.invalidMemory
            }
        }

        self.fram = Data(bytes)
        state = LibreSensorState(stateByte: bytes[4])
    }

    func sensorStartDate(readAt: Date, activationAttemptDate: Date? = nil) -> Date? {
        // The header can be valid before the sensor has initialized its age.
        guard canConnect, fram.count == 344 else { return nil }
        if Crc.hasValidCrc16InFirstTwoBytes(Array(fram[24..<320])) {
            let ageInMinutes = Int(fram[316]) | (Int(fram[317]) << 8)
            return readAt.addingTimeInterval(-TimeInterval(minutes: Double(ageInMinutes)))
        }
        guard state == .starting, let activationAttemptDate,
              (0..<TimeInterval(minutes: Double(ConstantsLibre.libre2WarmupMinutes))).contains(readAt.timeIntervalSince(activationAttemptDate)) else {
            return nil
        }
        return activationAttemptDate
    }
}

enum Libre2NFCActivationError: LocalizedError {
    case alreadyStarted
    case unconfirmed

    var errorDescription: String? {
        switch self {
        case .alreadyStarted: return String(localized: "This sensor is already started.")
        case .unconfirmed: return String(localized: "Could not confirm the sensor started. Scan it again to check its state.")
        }
    }
}

struct Libre2NFCActivation {
    let resuming: Bool
    let willSend: () -> Void
    let didConfirm: () -> Void

    func perform(readState: () async throws -> LibreSensorState, sendStart: () async throws -> Void) async throws {
        let state = try await readState()
        try Task.checkCancellation()
        if state == .starting || state == .ready {
            guard resuming else { throw Libre2NFCActivationError.alreadyStarted }
            didConfirm()
            return
        }
        guard state == .notYetStarted else { throw Libre2Gen2PairingError.sensorState(state) }

        do {
            try await sendStart()
        } catch {
            // A lost response can follow a successful write. Check the sensor before offering a retry.
            try Task.checkCancellation()
        }

        let updatedState: LibreSensorState
        do {
            updatedState = try await readState()
        } catch {
            try Task.checkCancellation()
            throw Libre2NFCActivationError.unconfirmed
        }

        try Task.checkCancellation()
        switch updatedState {
        case .starting, .ready: didConfirm()
        case .notYetStarted: throw Libre2NFCActivationError.unconfirmed
        default: throw Libre2Gen2PairingError.sensorState(updatedState)
        }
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
