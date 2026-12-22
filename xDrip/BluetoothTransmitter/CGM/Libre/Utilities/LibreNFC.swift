import AVFoundation
import Foundation
import OSLog

#if canImport(CoreNFC)
@preconcurrency import CoreNFC

// source : https://github.com/gui-dos/DiaBLE/tree/master/DiaBLE

fileprivate struct NFCCommand {
    let code: UInt8
    let parameters: Data
}

// source : https://github.com/gui-dos/DiaBLE/tree/master/DiaBLE class Sensor
fileprivate enum Subcommand: UInt8, CustomStringConvertible {
    case activate = 0x1B
    case enableStreaming = 0x1E
    case unknown0x1a = 0x1A
    case unknown0x1c = 0x1C
    case unknown0x1d = 0x1D
    case unknown0x1f = 0x1F
    
    var description: String {
        switch self {
        case .activate: return "activate"
        case .enableStreaming: return "enable BLE streaming"
        default: return "[unknown: 0x\(String(format: "%x", rawValue))]"
        }
    }
}

// MARK: - Async CoreNFC helpers (avoid capturing self inside SDK callbacks)

fileprivate func customCommandAsync(tag: NFCISO15693Tag, requestFlags: NFCISO15693RequestFlag = .highDataRate, code: Int, params: Data) async throws -> Data {
    try await withCheckedThrowingContinuation { cont in
        tag.customCommand(requestFlags: requestFlags, customCommandCode: code, customRequestParameters: params) { response, error in
            if let error = error {
                cont.resume(throwing: error)
            } else {
                cont.resume(returning: response)
            }
        }
    }
}

fileprivate func readMultipleBlocksAsync(tag: NFCISO15693Tag, requestFlags: NFCISO15693RequestFlag = [.highDataRate, .address], blockRange: NSRange) async throws -> [Data] {
    try await withCheckedThrowingContinuation { cont in
        tag.readMultipleBlocks(requestFlags: requestFlags, blockRange: blockRange) { blockArray, error in
            if let error = error {
                cont.resume(throwing: error)
            } else {
                cont.resume(returning: blockArray)
            }
        }
    }
}

fileprivate func extendedWriteSingleBlockAsync(tag: NFCISO15693Tag, blockNumber: Int, dataBlock: Data) async throws {
    try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
        tag.extendedWriteSingleBlock(requestFlags: .highDataRate, blockNumber: blockNumber, dataBlock: dataBlock) { error in
            if let error = error {
                cont.resume(throwing: error)
            } else {
                cont.resume(returning: ())
            }
        }
    }
}

fileprivate func writeMultipleBlocksAsync(tag: NFCISO15693Tag, blockRange: NSRange, dataBlocks: [Data]) async throws {
    try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
        tag.writeMultipleBlocks(requestFlags: [.highDataRate, .address], blockRange: blockRange, dataBlocks: dataBlocks) { error in
            if let error = error {
                cont.resume(throwing: error)
            } else {
                cont.resume(returning: ())
            }
        }
    }
}

// Wrapper to allow capturing the ISO15693 tag inside @Sendable closures
private final class NFCISO15693TagWrapper: @unchecked Sendable {
    let tag: NFCISO15693Tag
    init(_ tag: NFCISO15693Tag) { self.tag = tag }
}

class LibreNFC: NSObject, NFCTagReaderSessionDelegate {
    // MARK: - properties
    
    /// for trace
    private let log = OSLog(subsystem: ConstantsLog.subSystem, category: ConstantsLog.categoryLibreNFC)
    
    /// will be used to pass back info like sensorUid , patchInfo to delegate
    private(set) weak var libreNFCDelegate: LibreNFCDelegate?

    private var expectedUsesGen2: Bool?
    private var expectedSerial: String?
    private var setupCompletion: ((Result<Libre2NFCSetupPairing, Error>) -> Void)?
    private var setupResult: Result<Libre2NFCSetupPairing, Error>?
    private var setupSource: TroubleshootingLogSource = .libre2
    private var startNewSensor = false
    private var activationAttempt: (uid: Data, date: Date)?
    private var activationConfirmed = false

    // Core NFC callbacks and the pairing task use main. Keep the session identity
    // so an invalidation from a dismissed scan cannot finish a later scan.
    private var activeSession: NFCTagReaderSession?
    private var activeScanTask: Task<Void, Never>?
    private var scanFailed = false
    
    /// fixed unlock code to use
    private let unlockCode: UInt32 = 42
    
    /// use to keep track of if a successful NFC scan has happened
    private var nfcScanSuccessful: Bool = false
    
    /// use to keep track of the sensor serial number so that we can pass it back to the delegate
    private var serialNumber: String = ""
    
    /// use to keep track of the sensor mac address so that we can pass it back to the delegate (for new Libre 2 Plus)
    private var macAddress: String = ""
    
    // MARK: - initalizer
    
    init(libreNFCDelegate: LibreNFCDelegate? = nil, expectedUsesGen2: Bool? = nil, expectedSerial: String? = nil) {
        self.libreNFCDelegate = libreNFCDelegate
        self.expectedUsesGen2 = expectedUsesGen2
        self.expectedSerial = expectedSerial
    }
    
    // MARK: - public functions
    
    func scan(startNewSensor: Bool, expectedUsesGen2: Bool?, expectedSerial: String?,
              completion: @escaping (Result<Libre2NFCSetupPairing, Error>) -> Void) {
        guard activeSession == nil else { return }
        guard NFCTagReaderSession.readingAvailable else {
            completion(.failure(SetupError(message: TextsLibreNFC.deviceMustSupportNFC)))
            return
        }
        self.startNewSensor = startNewSensor
        self.expectedUsesGen2 = expectedUsesGen2
        self.expectedSerial = expectedSerial
        setupCompletion = completion
        startSession()
        if activeSession == nil {
            setupCompletion = nil
            completion(.failure(SetupError(message: TextsLibreNFC.nfcErrorMessageScanFailed)))
        }
    }

    private struct SetupError: LocalizedError {
        let message: String
        var errorDescription: String? { message }
    }

    public func startSession() {
        guard NFCTagReaderSession.readingAvailable,
              let session = NFCTagReaderSession(pollingOption: [.iso15693], delegate: self, queue: .main) else {
            libreNFCDelegate?.nfcScanResult(.failed)
            return
        }

        activeSession = session
        nfcScanSuccessful = false
        scanFailed = false
        setupResult = nil
        activationConfirmed = false
        setupSource = .libre2
        if setupCompletion != nil { logSetupScan(.nfcScanStarted) }
        session.alertMessage = TextsLibreNFC.holdTopOfIphoneNearSensor
        session.begin()
    }

    func cancelSession() {
        let session = activeSession
        activeSession = nil
        activeScanTask?.cancel()
        activeScanTask = nil
        if session != nil, setupCompletion != nil { logSetupScan(.nfcScanCancelled) }
        setupCompletion = nil
        setupResult = nil
        session?.invalidate()
    }

    private func failScan(_ session: NFCTagReaderSession, message: String, error: Error? = nil) {
        scanFailed = true
        if setupCompletion != nil { setupResult = .failure(error ?? SetupError(message: message)) }
        session.invalidate(errorMessage: message)
    }
    
    // MARK: - NFCTagReaderSessionDelegate functions
    
    func tagReaderSessionDidBecomeActive(_ session: NFCTagReaderSession) {
        xdrip.trace("NFC: tag reader session did become active. Waiting to detect tag/sensor.", log: self.log, category: ConstantsLog.categoryLibreNFC, type: .info)
    }
    
    func tagReaderSession(_ session: NFCTagReaderSession, didInvalidateWithError error: Error) {
        guard session === activeSession else { return }
        activeSession = nil
        activeScanTask?.cancel()
        activeScanTask = nil

        if let completion = setupCompletion {
            let code = (error as? NFCReaderError)?.code
            let result: Result<Libre2NFCSetupPairing, Error>
            if let setupResult {
                result = setupResult
            } else if activationConfirmed {
                result = .failure(SetupError(message: String(localized: "Sensor started. Scan again to finish connecting.")))
            } else if code == .readerSessionInvalidationErrorUserCanceled {
                result = .failure(CancellationError())
            } else {
                result = .failure(error)
            }
            setupCompletion = nil
            setupResult = nil

            switch result {
            case .success: logSetupScan(.nfcScanSucceeded)
            case .failure(is CancellationError): logSetupScan(.nfcScanCancelled)
            case .failure:
                logSetupScan(code == .readerSessionInvalidationErrorSessionTimeout ? .nfcScanTimedOut : .nfcScanFailed)
            }
            completion(result)
            return
        }

        // Core NFC reports invalidation even when the app ends a successful scan.
        if nfcScanSuccessful {
            xdrip.trace("NFC: passing NFC scan successful to the delegate and starting BLE scanning", log: log, category: ConstantsLog.categoryLibreNFC, type: .info)
            libreNFCDelegate?.nfcScanExpectedDevice(serialNumber: serialNumber, macAddress: macAddress)
            libreNFCDelegate?.nfcScanResult(.succeeded)
            libreNFCDelegate?.startBLEScanning()
            return
        }

        if scanFailed {
            AudioServicesPlaySystemSound(1107)
            libreNFCDelegate?.nfcScanResult(.failed)
            return
        }

        if let readerError = error as? NFCReaderError {
            let unsuccessfulResult: LibreNFCScanResult
            switch readerError.code {
            case .readerSessionInvalidationErrorSessionTimeout:
                unsuccessfulResult = .timedOut
                
                xdrip.trace("NFC: scan time-out error", log: self.log, category: ConstantsLog.categoryLibreNFC, type: .info)
                
            case .readerSessionInvalidationErrorUserCanceled:
                unsuccessfulResult = .cancelled

                xdrip.trace("NFC: user cancelled the NFC scan", log: self.log, category: ConstantsLog.categoryLibreNFC, type: .info)
                
            default:
                unsuccessfulResult = .failed
                
                var debugInfo = "NFC: scan error code: " + readerError.errorCode.description
                xdrip.trace("%{public}@", log: self.log, category: ConstantsLog.categoryLibreNFC, type: .info, debugInfo)
                
                debugInfo = "NFC: scan error message: " + readerError.localizedDescription
                xdrip.trace("%{public}@", log: self.log, category: ConstantsLog.categoryLibreNFC, type: .info, debugInfo)
            }
            
            xdrip.trace("NFC: passing NFC scan error to the delegate", log: log, category: ConstantsLog.categoryLibreNFC, type: .info)
            AudioServicesPlaySystemSound(1107)
            libreNFCDelegate?.nfcScanResult(unsuccessfulResult)
        } else {
            // Core NFC normally supplies `NFCReaderError`, but do not leave an unusual system error
            // without a user-level outcome. The raw error remains developer-only. The delegate gets
            // the same closed failure result used by the shareable Activity Log.
            xdrip.trace("NFC: scan ended with an unexpected error: %{public}@", log: self.log, category: ConstantsLog.categoryLibreNFC, type: .error, error.localizedDescription)
            self.libreNFCDelegate?.nfcScanResult(.failed)
        }
    }
    
    func tagReaderSession(_ session: NFCTagReaderSession, didDetect tags: [NFCTag]) {
        xdrip.trace("NFC: did detect tags", log: self.log, category: ConstantsLog.categoryLibreNFC, type: .info)

        guard let firstTag = tags.first else { return }
        guard case .iso15693(let tag) = firstTag else { return }
        guard session === activeSession, activeScanTask == nil else { return }

        let scanTask = Task { @MainActor in

            let sensorUID = Data(tag.identifier.reversed())
            guard sensorUID.count == 8 else {
                self.failScan(session, message: Libre2Gen2PairingError.unsupportedSensor.localizedDescription)
                return
            }
            var identification: Libre2SensorIdentification?
            var systemInfo: NFCISO15693SystemInfo?

            let retries = ConstantsLibre.retryAttemptsForLibre2NFCScans
            var requestedRetry = 0

            // Connect with retries
            while true {
                do {
                    if requestedRetry > 0 {
                        let debugInfo = "NFC: connecting to tag, retry attempt # \(requestedRetry)/\(retries)"
                        xdrip.trace("%{public}@", log: self.log, category: ConstantsLog.categoryLibreNFC, type: .info, debugInfo)

                        let alertMessage = TextsLibreNFC.nfcErrorMessageScanErrorRetrying + requestedRetry.description + "/" + retries.description
                        session.alertMessage = alertMessage

                        self.scanRepeatHapticFeedback()
                        try await Task.sleep(nanoseconds: 200000000)
                    } else {
                        xdrip.trace("NFC: connecting to tag", log: self.log, category: ConstantsLog.categoryLibreNFC, type: .info)
                    }

                    try await session.connect(to: firstTag)
                    break
                } catch {
                    guard !Task.isCancelled else { return }
                    xdrip.trace("NFC:       error: %{public}@", log: self.log, category: ConstantsLog.categoryLibreNFC, type: .info, error.localizedDescription)

                    if requestedRetry >= retries {
                        let debugInfo = "NFC:       fatal error: stopped trying to connect after \(requestedRetry) attempts: \(error.localizedDescription)"
                        xdrip.trace("%{public}@", log: self.log, category: ConstantsLog.categoryLibreNFC, type: .info, debugInfo)

                        self.failScan(session, message: TextsLibreNFC.nfcErrorMessageScanFailed)
                        return
                    }

                    requestedRetry += 1
                }
            }

            guard !Task.isCancelled else { return }
            xdrip.trace("NFC:     - tag response OK, now let's get systemInfo and patchInfo", log: self.log, category: ConstantsLog.categoryLibreNFC, type: .info)
            requestedRetry = 0

            // Get systemInfo + patchInfo with retries
            while true {
                do {
                    // Resolve the protocol before using commands specific to either generation.
                    let patchInfo = try await customCommandAsync(tag: tag, code: 0xA1, params: Data())
                    guard !Task.isCancelled else { return }
                    guard let detected = Libre2SensorIdentification(patchInfo: patchInfo) else {
                        xdrip.trace("NFC: unsupported Libre 2 patch prefix %{public}@", log: self.log,
                                    category: ConstantsLog.categoryLibreNFC, type: .error,
                                    Data(patchInfo.prefix(4)).hexEncodedString())
                        self.failScan(session, message: String(localized: "This sensor is not a supported Libre 2 or Libre 2 Plus."))
                        return
                    }
                    guard self.expectedUsesGen2 == nil || self.expectedUsesGen2 == detected.usesGen2,
                          self.expectedSerial == nil || self.expectedSerial == detected.serialNumber(uid: sensorUID) else {
                        self.failScan(session, message: Libre2Gen2PairingError.wrongSensor.localizedDescription)
                        return
                    }
                    identification = detected
                    if detected.usesGen2 { break }

                    systemInfo = try await tag.systemInfo(requestFlags: .highDataRate)
                    if requestedRetry == 0 {
                        xdrip.trace("NFC:     getting tag sytemInfo", log: self.log, category: ConstantsLog.categoryLibreNFC, type: .info)
                    } else {
                        let debugInfo = "NFC:     getting tag sytemInfo, retry attempt # \(requestedRetry)/\(retries)"
                        xdrip.trace("%{public}@", log: self.log, category: ConstantsLog.categoryLibreNFC, type: .info, debugInfo)
                    }

                    self.scanRepeatHapticFeedback()
                    break
                } catch {
                    guard !Task.isCancelled else { return }
                    let debugInfo = "NFC:     - error while getting tag info: \(error.localizedDescription)"
                    xdrip.trace("%{public}@", log: self.log, category: ConstantsLog.categoryLibreNFC, type: .info, debugInfo)

                    if requestedRetry >= retries {
                        let debugInfo = "NFC:     fatal error: stopped retrying to get tag systemInfo after \(requestedRetry) attempts"
                        xdrip.trace("%{public}@", log: self.log, category: ConstantsLog.categoryLibreNFC, type: .info, debugInfo)

                        self.failScan(session, message: TextsLibreNFC.nfcErrorMessageScanFailed)
                        return
                    }

                    requestedRetry += 1
                }
            }

            guard !Task.isCancelled, let identification else { return }
            self.setupSource = identification.troubleshootingSource
            xdrip.trace("NFC: detected %{public}@", log: self.log, category: ConstantsLog.categoryLibreNFC,
                        type: .info, identification.logDescription)

            let activation: Libre2NFCActivation?
            do {
                if self.startNewSensor && !identification.usesGen2 && !identification.supportsGen1Activation {
                    throw Libre2Gen2PairingError.unsupportedSensor
                }
                activation = try self.activation(for: sensorUID)
            } catch {
                self.failScan(session, message: error.localizedDescription, error: error)
                return
            }

            if identification.usesGen2 {
                do {
                    // Only Gen 2 needs the downloaded roots. Do this before sending any pairing or activation command.
                    let roots = try await Libre2Gen2CredentialStore.shared.ensureAvailable(for: .nfc)
                    try Task.checkCancellation()
                    let pairing = try await Libre2Gen2Pairing.pair(uid: sensorUID, patchInfo: identification.patchInfo,
                                                                  expectedSerial: self.expectedSerial, roots: roots,
                                                                  activation: activation) { parameters in
                        if parameters.first == Libre2Gen2.cmdActivate {
                            return try await self.sendActivation(tag: tag, code: 0xA1, parameters: parameters)
                        }
                        return try await customCommandAsync(tag: tag, code: 0xA1, params: parameters)
                    }
                    try Task.checkCancellation()
                    try Libre2Gen2PairingStore.save(pairing)
                    if self.setupCompletion != nil {
                        self.setupResult = .success(.gen2(pairing))
                        self.activationAttempt = nil
                    } else {
                        self.libreNFCDelegate?.received(gen2Pairing: pairing)
                    }
                    self.serialNumber = pairing.serial
                    self.macAddress = pairing.addressName
                    self.nfcScanSuccessful = true
                    session.alertMessage = TextsLibreNFC.scanComplete
                    session.invalidate()
                } catch {
                    guard !Task.isCancelled else { return }
                    xdrip.trace("Libre 2 Gen 2 NFC pairing failed: %{public}@", log: self.log, category: ConstantsLog.categoryLibreNFC, type: .error, error.localizedDescription)
                    self.failSetupOrPairing(session, error: error)
                }
                return
            }

            guard let systemInfo else {
                self.failScan(session, message: TextsLibreNFC.nfcErrorMessageScanFailed)
                return
            }

            // Legacy streaming uses the current patch bytes. Keep the first read
            // if a refresh fails or doesn't match the identified sensor variant.
            var patchInfo = identification.patchInfo
            if let refreshed = try? await customCommandAsync(tag: tag, code: 0xA1, params: Data()),
               refreshed.prefix(4) == patchInfo.prefix(4), refreshed.count == patchInfo.count {
                patchInfo = refreshed
            }
            guard !Task.isCancelled else { return }

            xdrip.trace("NFC:     systemInfo and patchInfo retrieved. Let's try and process them.", log: self.log, category: ConstantsLog.categoryLibreNFC, type: .info)

            let fram: Data
            var sensorStartDate: Date?
            do {
                if let activation {
                    try await activation.perform {
                        let refreshed = try await customCommandAsync(tag: tag, code: 0xA1, params: Data())
                        guard refreshed.prefix(4) == patchInfo.prefix(4), refreshed.count == patchInfo.count else {
                            throw Libre2Gen2PairingError.invalidMemory
                        }
                        patchInfo = refreshed
                        let header = try await self.readLegacyFRAM(tag: tag, blocks: 3)
                        return try Libre2LegacyNFCSnapshot(fram: header, uid: sensorUID, patchInfo: patchInfo).state
                    } sendStart: {
                        let command = self.nfcCommand(.activate, unlockCode: self.unlockCode, patchInfo: patchInfo, sensorUID: sensorUID)
                        try Task.checkCancellation()
                        activation.willSend()
                        _ = try await self.sendActivation(tag: tag, code: Int(command.code), parameters: command.parameters)
                    }
                }
                let rawFRAM = try await self.readLegacyFRAM(tag: tag, blocks: 43)
                if self.setupCompletion != nil || identification.needsFullLegacyCRC {
                    let snapshot = try Libre2LegacyNFCSnapshot(fram: rawFRAM, uid: sensorUID, patchInfo: patchInfo)
                    // An unfamiliar batch byte is accepted only after the entire legacy FRAM checks out.
                    if identification.needsFullLegacyCRC, !snapshot.hasValidFullFRAM {
                        throw Libre2Gen2PairingError.invalidMemory
                    }
                    guard snapshot.canConnect else {
                        throw Libre2Gen2PairingError.sensorState(snapshot.state)
                    }
                    fram = snapshot.fram
                    let activationAttemptDate = self.activationAttempt?.uid == sensorUID ? self.activationAttempt?.date : nil
                    sensorStartDate = snapshot.sensorStartDate(readAt: Date(), activationAttemptDate: activationAttemptDate)
                } else {
                    fram = rawFRAM
                }
            } catch {
                guard !Task.isCancelled else { return }
                self.failSetupOrPairing(session, error: error)
                return
            }

            self.traceICIdentifier(tag: tag)
            self.traceICManufacturer(tag: tag)
            self.traceICSerialNumber(tag: tag)
            self.traceROM(tag: tag)
            self.traceICReference(systemInfo: systemInfo)
            self.traceApplicationFamilyIdentifier(systemInfo: systemInfo)
            self.traceDataStorageFormatIdentifier(systemInfo: systemInfo)
            self.traceMemorySize(systemInfo: systemInfo)
            self.traceBlockSize(systemInfo: systemInfo)

            guard !Task.isCancelled else { return }
            guard let serial = identification.serialNumber(uid: sensorUID) else {
                self.failScan(session, message: TextsLibreNFC.nfcErrorMessageScanFailed)
                return
            }

            // Enable streaming
            let subCmd: Subcommand = .enableStreaming
            let cmd = self.nfcCommand(subCmd, unlockCode: self.unlockCode, patchInfo: patchInfo, sensorUID: sensorUID)
            let info = "NFC: sending Libre 2 command to " + subCmd.description + " : code: 0x" + String(format: "%0X", cmd.code) + ", parameters: 0x" + cmd.parameters.hexEncodedString() + "unlock code: " + self.unlockCode.description
            xdrip.trace("%{public}@", log: self.log, category: ConstantsLog.categoryLibreNFC, type: .info, info)

            do {
                let response = try await customCommandAsync(tag: tag, code: Int(cmd.code), params: cmd.parameters)
                let respLog = "NFC: '" + subCmd.description + " command response " + response.count.description + " bytes : 0x" + response.hexEncodedString() + ", error: nil"
                xdrip.trace("%{public}@", log: self.log, category: ConstantsLog.categoryLibreNFC, type: .info, respLog)

                guard !Task.isCancelled else { return }
                if response.count == 6 {
                    // Publish the legacy inputs only after the sensor enables streaming.
                    self.serialNumber = serial
                    self.macAddress = Data(response.reversed()).hexEncodedString().uppercased()
                    if self.setupCompletion != nil {
                        self.setupResult = .success(.legacy(uid: sensorUID, patchInfo: patchInfo, decryptedFRAM: fram,
                                                           serial: serial, macAddress: self.macAddress,
                                                           sensorStartDate: sensorStartDate))
                        self.activationAttempt = nil
                    } else {
                        self.libreNFCDelegate?.received(sensorUID: sensorUID, patchInfo: patchInfo, fram: fram)
                    }

                    let ok = "NFC: successfully enabled BLE streaming on Libre 2 " + self.serialNumber + " unlock code: " + self.unlockCode.description + " MAC address: " + self.macAddress
                    xdrip.trace("%{public}@", log: self.log, category: ConstantsLog.categoryLibreNFC, type: .info, ok)

                    session.alertMessage = TextsLibreNFC.scanComplete
                    self.nfcScanSuccessful = true
                } else {
                    self.failSetupOrPairing(session, error: nil)
                    return
                }
            } catch {
                guard !Task.isCancelled else { return }
                let respLog = "NFC: '" + subCmd.description + " command error: " + error.localizedDescription
                xdrip.trace("%{public}@", log: self.log, category: ConstantsLog.categoryLibreNFC, type: .info, respLog)
                self.failSetupOrPairing(session, error: error)
                return
            }

            session.invalidate()
        }
        activeScanTask = scanTask
    }
    
    private func activation(for uid: Data) throws -> Libre2NFCActivation? {
        guard startNewSensor else { return nil }
        if let activationAttempt, activationAttempt.uid != uid {
            throw Libre2Gen2PairingError.wrongSensor
        }
        return Libre2NFCActivation(resuming: activationAttempt?.uid == uid, willSend: {
            self.activationAttempt = (uid, Date())
        }, didConfirm: {
            self.activationConfirmed = true
        })
    }

    private func sendActivation(tag: NFCISO15693Tag, code: Int, parameters: Data) async throws -> Data {
        xdrip.trace("NFC: sending sensor activation", log: log, category: ConstantsLog.categoryLibreNFC, type: .info)
        do {
            return try await customCommandAsync(tag: tag, code: code, params: parameters)
        } catch {
            let nfcError = error as NSError
            let tagCode = nfcError.userInfo[NFCISO15693TagResponseErrorKey].map { String(describing: $0) } ?? "unavailable"
            xdrip.trace("NFC: activation response error %{public}@/%{public}d, tag code %{public}@",
                        log: log, category: ConstantsLog.categoryLibreNFC, type: .error, nfcError.domain, nfcError.code, tagCode)
            throw error
        }
    }

    private func logSetupScan(_ activity: TroubleshootingCGMActivity) {
        xdrip.trace("Libre 2 setup NFC scan: %{public}@", log: log, category: ConstantsLog.categoryLibreNFC, type: .info,
                    troubleshooting: .standard(.cgm(source: setupSource, activity: activity)), activity.rawValue)
    }

    private func failSetupOrPairing(_ session: NFCTagReaderSession, error: Error?) {
        if activationConfirmed {
            failScan(session, message: String(localized: "Sensor started. Scan again to finish connecting."))
        } else {
            let message = (error as? LocalizedError)?.errorDescription ?? TextsLibreNFC.nfcErrorMessageScanFailed
            failScan(session, message: message, error: error)
        }
    }

    private func readLegacyFRAM(tag: NFCISO15693Tag, blocks: Int) async throws -> Data {
        var fram = Data()
        for first in stride(from: 0, to: blocks, by: 3) {
            try Task.checkCancellation()
            let count = min(3, blocks - first)
            let reply = try await readMultipleBlocksAsync(tag: tag, blockRange: NSRange(location: first, length: count))
            guard reply.count == count, reply.allSatisfy({ $0.count == 8 }) else {
                throw Libre2Gen2PairingError.invalidMemory
            }
            reply.forEach { fram.append($0) }
        }
        return fram
    }

    // MARK: - helper functions

    func readRaw(_ address: UInt16, _ bytes: Int, buffer: Data = Data(), tag: NFCISO15693Tag, handler: @escaping (UInt16, Data, Error?) -> Void) {
        let tagWrapper = NFCISO15693TagWrapper(tag)
        var buffer = buffer
        let addressToRead = address + UInt16(buffer.count)
        
        var remainingBytes = bytes
        let bytesToRead = remainingBytes > 24 ? 24 : bytes
        
        var remainingWords = bytes / 2
        if bytes % 2 == 1 || (bytes % 2 == 0 && addressToRead % 2 == 1) { remainingWords += 1 }
        let wordsToRead = UInt8(remainingWords > 12 ? 12 : remainingWords) // real limit is 15
        
        // this is for libre 2 only, ignoring other libre types
        let readRawCommand = NFCCommand(code: 0xB3, parameters: Data([UInt8(addressToRead & 0x00FF), UInt8(addressToRead >> 8), wordsToRead]))
        
        if buffer.count == 0 {
            xdrip.trace("NFC: sending 0x%{public}@ 0x07 0x%{public}@ command (%{public}@ read raw)", log: self.log, category: ConstantsLog.categoryLibreNFC, type: .info, readRawCommand.code.description, readRawCommand.parameters.hexEncodedString(), "libre 2")
        }

        tagWrapper.tag.customCommand(requestFlags: .highDataRate, customCommandCode: Int(readRawCommand.code), customRequestParameters: readRawCommand.parameters) {
            response, error in
            
            var data = response
            
            if error != nil {
                xdrip.trace("NFC: error while reading %{public}@ words at raw memory 0x%{public}@", log: self.log, category: ConstantsLog.categoryLibreNFC, type: .info, wordsToRead.description, addressToRead.description)

                remainingBytes = 0
                
            } else {
                if addressToRead % 2 == 1 { data = data.subdata(in: 1 ..< data.count) }
                if data.count - Int(bytesToRead) == 1 { data = data.subdata(in: 0 ..< data.count - 1) }
            }
            
            buffer += data
            remainingBytes -= data.count
            
            if remainingBytes == 0 {
                handler(address, buffer, error)
            } else {
                self.readRaw(address, remainingBytes, buffer: buffer, tag: tagWrapper.tag) { address, data, error in handler(address, data, error) }
            }
        }
    }

    func writeRaw(_ address: UInt16, _ data: Data, tag: NFCISO15693Tag, handler: @escaping (UInt16, Data, Error?) -> Void) {
        let tagWrapper = NFCISO15693TagWrapper(tag)
        let backdoor = [UInt8]([0xDE, 0xAD, 0xBE, 0xEF]) // "deadbeef".bytes
        
        // Unlock
        xdrip.trace("NFC: sending 0xa4 0x07 0x%{public}@ command (%{public}@ unlock)", log: self.log, category: ConstantsLog.categoryLibreNFC, type: .info, Data(backdoor).hexEncodedString(), "libre 2")

        tagWrapper.tag.customCommand(requestFlags: .highDataRate, customCommandCode: 0xA4, customRequestParameters: Data(backdoor)) {
            response, error in
            
            xdrip.trace("NFC: unlock command response: 0x%{public}@, error: %{public}@", log: self.log, category: ConstantsLog.categoryLibreNFC, type: .info, response.hexEncodedString(), error?.localizedDescription ?? "none")
            
            let addressToRead = (address / 8) * 8
            let startOffset = Int(address % 8)
            let endAddressToRead = ((Int(address) + data.count - 1) / 8) * 8 + 7
            let blocksToRead = (endAddressToRead - Int(addressToRead)) / 8 + 1
            
            self.readRaw(addressToRead, blocksToRead * 8, tag: tagWrapper.tag) { readAddress, readData, error in

                var msg = error?.localizedDescription ?? readData.hexDump(address: Int(readAddress), header: "NFC: blocks to overwrite:")
                
                if error != nil {
                    handler(address, data, error)
                    return
                }
                
                var bytesToWrite = readData
                bytesToWrite.replaceSubrange(startOffset ..< startOffset + data.count, with: data)
                msg += "\(bytesToWrite.hexDump(address: Int(addressToRead), header: "\nwith blocks:"))"
                
                xdrip.trace("%{public}@", log: self.log, category: ConstantsLog.categoryLibreNFC, type: .info, msg)
                
                let startBlock = Int(addressToRead / 8)
                let blocks = bytesToWrite.count / 8
                
                if address < 0xF860 { // lower than FRAM blocks
                    for i in 0 ..< blocks {
                        let blockToWrite = bytesToWrite[i * 8 ... i * 8 + 7]
                        
                        // FIXME: doesn't work as the custom commands C1 or A5 for other chips
                        tagWrapper.tag.extendedWriteSingleBlock(requestFlags: .highDataRate, blockNumber: startBlock + i, dataBlock: blockToWrite) { error in

                            var debugInfo = String(format: "%X", startBlock + i) + " " + Int(i + 1).description + " of " + blocks.description + " " + blockToWrite.hexEncodedString() + " at 0x" + String(format: "%X", Int((startBlock + i) * 8))
                            
                            if let error = error {
                                debugInfo = "NFC: error while writing block 0x" + debugInfo + " : " + error.localizedDescription
                                
                                xdrip.trace("%{public}@", log: self.log, category: ConstantsLog.categoryLibreNFC, type: .info, debugInfo)

                                if i != blocks - 1 { return }
                                
                            } else {
                                debugInfo = "NFC: wrote block 0x" + debugInfo
                                
                                xdrip.trace("%{public}@", log: self.log, category: ConstantsLog.categoryLibreNFC, type: .info, debugInfo)
                            }
                            
                            if i == blocks - 1 {
                                // Lock
                                tagWrapper.tag.customCommand(requestFlags: .highDataRate, customCommandCode: 0xA2, customRequestParameters: Data(backdoor)) { response, error in
                                    
                                    xdrip.trace("NFC: lock command response: 0x%{public}@, error: %{public}@", log: self.log, category: ConstantsLog.categoryLibreNFC, type: .info, response.hexEncodedString(), error?.localizedDescription ?? "none")
                                    
                                    handler(address, data, error)
                                }
                            }
                        }
                    }
                    
                } else { // address >= 0xF860: write to FRAM blocks
                    let requestBlocks = 2 // 3 doesn't work
                    
                    let requests = Int(ceil(Double(blocks) / Double(requestBlocks)))
                    let remainder = blocks % requestBlocks
                    var blocksToWrite = [Data](repeating: Data(), count: blocks)
                    
                    for i in 0 ..< blocks {
                        blocksToWrite[i] = Data(bytesToWrite[i * 8 ... i * 8 + 7])
                    }
                    
                    for i in 0 ..< requests {
                        let startIndex = startBlock - 0xF860 / 8 + i * requestBlocks
                        let endIndex = startIndex + (i == requests - 1 ? (remainder == 0 ? requestBlocks : remainder) : requestBlocks) - (requestBlocks > 1 ? 1 : 0)
                        let blockRange = NSRange(UInt8(startIndex) ... UInt8(endIndex))
                        
                        var dataBlocks = [Data]()
                        for j in startIndex ... endIndex {
                            dataBlocks.append(blocksToWrite[j - startIndex])
                        }
                        
                        // snapshot to avoid mutation-after-capture compiler warning
                        let dataBlocksSnapshot = dataBlocks
                        
                        // TODO: write to 16-bit addresses as the custom cummand C4 for other chips
                        tagWrapper.tag.writeMultipleBlocks(requestFlags: [.highDataRate, .address], blockRange: blockRange, dataBlocks: dataBlocksSnapshot) {
                            error in // TEST

                            var debugInfo = String(format: "%X", startIndex) + " - 0x" + String(format: "%X", endIndex) + dataBlocksSnapshot.reduce("") { $0 + $1.hexEncodedString() } + " at 0x" + String(format: "%X", (startBlock + i * requestBlocks) * 8)

                            if error != nil {
                                debugInfo = "NFC: error while writing multiple blocks 0x" + debugInfo + " : " + error!.localizedDescription
                                
                                xdrip.trace("%{public}@", log: self.log, category: ConstantsLog.categoryLibreNFC, type: .info, debugInfo)
                                
                                if i != requests - 1 { return }
                                
                            } else {
                                debugInfo = "NFC: wrote blocks 0x" + debugInfo
                                
                                xdrip.trace("%{public}@", log: self.log, category: ConstantsLog.categoryLibreNFC, type: .info, debugInfo)
                            }
                            
                            if i == requests - 1 {
                                // Lock
                                tagWrapper.tag.customCommand(requestFlags: .highDataRate, customCommandCode: 0xA2, customRequestParameters: Data(backdoor)) {
                                    response, error in
                                    
                                    let debugInfo = "NFC: lock command response: 0x" + response.hexEncodedString() + "error: " + (error?.localizedDescription ?? "none")
                                    
                                    xdrip.trace("%{public}@", log: self.log, category: ConstantsLog.categoryLibreNFC, type: .info, debugInfo)
                                    
                                    handler(address, data, error)
                                }
                            }
                        } // TEST writeMultipleBlocks
                    }
                }
            }
        }
    }

    private func trace(systemError: Error?, ownErrorString: String, session: NFCTagReaderSession) {
        if let systemError = systemError {
            xdrip.trace("NFC: error : %{public}@", log: self.log, category: ConstantsLog.categoryLibreNFC, type: .info, systemError.localizedDescription)
        }
    }
    
    private func traceICIdentifier(tag: NFCISO15693Tag) {
        xdrip.trace("NFC: IC identifier: %{public}@", log: self.log, category: ConstantsLog.categoryLibreNFC, type: .info, tag.identifier.hexEncodedString())
    }
   
    private func traceICManufacturer(tag: NFCISO15693Tag) {
        var manufacturer = String(tag.icManufacturerCode)
        if manufacturer == "7" {
            manufacturer.append(" (Texas Instruments)")
        } else if manufacturer == "122" {
            manufacturer.append(" (Abbott Diabetes Care)")
        }

        xdrip.trace("NFC: IC manufacturer code: %{public}@", log: self.log, category: ConstantsLog.categoryLibreNFC, type: .info, manufacturer)
    }
    
    private func traceICSerialNumber(tag: NFCISO15693Tag) {
        xdrip.trace("NFC: IC serial number: %{public}@", log: self.log, category: ConstantsLog.categoryLibreNFC, type: .info, tag.icSerialNumber.hexEncodedString())
    }

    private func traceROM(tag: NFCISO15693Tag) {
        var rom = "RF430"
        switch tag.identifier[2] {
        case 0xA0: rom += "TAL152H Libre 1 A0"
        case 0xA4: rom += "TAL160H Libre 2 A4"
        default: rom = String(tag.identifier[2])
        }

        xdrip.trace("NFC: %{public}@ ROM", log: self.log, category: ConstantsLog.categoryLibreNFC, type: .info, rom)
    }
    
    private func traceICReference(systemInfo: NFCISO15693SystemInfo) {
        xdrip.trace("NFC: IC reference: 0x%{public}@", log: self.log, category: ConstantsLog.categoryLibreNFC, type: .info, systemInfo.icReference.description)
    }
    
    private func traceApplicationFamilyIdentifier(systemInfo: NFCISO15693SystemInfo) {
        if systemInfo.applicationFamilyIdentifier != -1 {
            xdrip.trace("NFC: application family id (AFI): %{public}@", log: self.log, category: ConstantsLog.categoryLibreNFC, type: .info, systemInfo.applicationFamilyIdentifier.description)
        }
    }

    private func traceDataStorageFormatIdentifier(systemInfo: NFCISO15693SystemInfo) {
        if systemInfo.dataStorageFormatIdentifier != -1 {
            xdrip.trace("NFC: data storage format id: %{public}@", log: self.log, category: ConstantsLog.categoryLibreNFC, type: .info, systemInfo.dataStorageFormatIdentifier.description)
        }
    }
    
    private func traceMemorySize(systemInfo: NFCISO15693SystemInfo) {
        xdrip.trace("NFC: memory size: %{public}@", log: self.log, category: ConstantsLog.categoryLibreNFC, type: .info, systemInfo.totalBlocks.description)
    }
    
    private func traceBlockSize(systemInfo: NFCISO15693SystemInfo) {
        xdrip.trace("NFC: block size: %{public}@", log: self.log, category: ConstantsLog.categoryLibreNFC, type: .info, systemInfo.blockSize.description)
    }
    
    private func nfcCommand(_ code: Subcommand, unlockCode: UInt32, patchInfo: Data, sensorUID: Data) -> NFCCommand {
        var b: [UInt8] = []
        var y: UInt16
        
        if code == .enableStreaming {
            // Enables Bluetooth on Libre 2. Returns peripheral MAC address to connect to.
            // unlockCode could be any 32 bit value. The unlockCode and sensor Uid / patchInfo
            // will have also to be provided to the login function when connecting to peripheral.
            
            b = [
                UInt8(unlockCode & 0xFF),
                UInt8((unlockCode >> 8) & 0xFF),
                UInt8((unlockCode >> 16) & 0xFF),
                UInt8((unlockCode >> 24) & 0xFF)
            ]
            
            y = UInt16(patchInfo[4 ... 5]) ^ UInt16(b[1], b[0])
            
        } else {
            y = 0x1B6A
        }
        
        let d = PreLibre2.usefulFunction(sensorUID: sensorUID, x: UInt16(code.rawValue), y: y)
        
        var parameters = Data([code.rawValue])
        
        if code == .enableStreaming {
            parameters += b
        }
        
        parameters += d
        
        return NFCCommand(code: 0xA1, parameters: parameters)
    }
    
    /// this just centralises the system sound that we will fire every time we scan the sensor in each loop.
    private func scanRepeatHapticFeedback() {
        // play "peek" vibration
        AudioServicesPlaySystemSound(1519)
    }
}

#endif
