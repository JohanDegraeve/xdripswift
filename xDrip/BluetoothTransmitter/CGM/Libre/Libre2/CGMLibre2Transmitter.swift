import CoreBluetooth
import Foundation
import os

#if canImport(CoreNFC)
import CoreNFC
import UIKit
#endif

@objcMembers
class CGMLibre2Transmitter: BluetoothTransmitter, CGMTransmitter {
    // MARK: - properties
    
    /// service to be discovered
    private let CBUUID_Service_Libre2: String = "FDE3"
    
    /// receive characteristic
    private let CBUUID_ReceiveCharacteristic_Libre2: String = "F002"
    
    /// write characteristic
    private let CBUUID_WriteCharacteristic_Libre2: String = "F001"
    
    /// will be used to pass back bluetooth and cgm related events
    private(set) weak var cgmTransmitterDelegate: CGMTransmitterDelegate?
    
    /// CGMLibre2TransmitterDelegate
    public weak var cGMLibre2TransmitterDelegate: CGMLibre2TransmitterDelegate?
    
    /// is nonFixed enabled for the transmitter or not
    private var nonFixedSlopeEnabled: Bool
    
    /// for trace
    private let log = OSLog(subsystem: ConstantsLog.subSystem, category: ConstantsLog.categoryCGMLibre2)
    
    /// Reassembles complete Libre frames and clears each completed frame immediately.
    private var frameAssembler = Libre2FrameAssembler()

    /// A monotonic clock is used only to detect an incomplete frame assembly timeout.
    private let frameAssemblyClock = ContinuousClock()

    /// is the transmitter oop web enabled or not
    private var webOOPEnabled: Bool
    
    /// current sensor serial number, if nil then it's not known yet
    private var sensorSerialNumber: String?
    
    /// temp storage of libreSensorSerialNumber, value will be stored after NFC scanning, but possible there's no transmitter created yet (if this is a first scan for a new transmitter), so we can't store the serial number yet in coredata. As soon as transmitter is connected,  and if tempSensorSerialNumber is not nil, it will be sent to the delegate
    private var tempSensorSerialNumber: LibreSensorSerialNumber?
    
    #if os(iOS)
    // Core NFC delivers its scan results on main, where this scan is created and cleared.
    private var libreNFC: LibreNFC?
    
    #endif
    /// sensor type
    private var libreSensorType: LibreSensorType?

    /// Bluetooth name selected from the NFC result. Newer 7F sensors advertise the returned
    /// MAC-derived name instead of the legacy "ABBOTT" + sensor serial number.
    private var expectedBluetoothNameFromNFC: String?

    // A new device resolves its protocol at NFC pairing. A saved device starts
    // with its known protocol even if its old record lacks patch metadata.
    private let savedUsesGen2: Bool?
    private var identification: Libre2SensorIdentification?
    private var legacyStreamingEnabled = false
    private var pendingLegacySensorStart: (serial: String, date: Date?)?

    var detectedSensor: Libre2SensorIdentification? { runOnCentralQueueSync { identification } }
    var usesGen2: Bool { runOnCentralQueueSync { identification?.usesGen2 ?? savedUsesGen2 ?? false } }

    #if os(iOS)
    // The Bluetooth queue owns the pairing and all state for the current connection.
    private var gen2Pairing: Libre2Gen2Pairing?
    private var gen2Connection: Libre2Gen2Connection?
    private var gen2AuthenticationCharacteristic: CBCharacteristic?
    private var gen2GlucoseCharacteristic: CBCharacteristic?
    private var gen2LastMinute: Int?
    private var gen2NeedsSensorRecord = false
    private var gen2ReportedExpiry = false
    private var gen2ReportedConnection = false
    private var gen2ConnectionAttempt: UUID?
    private var gen2CredentialTask: Task<Void, Never>?
    private var gen2WaitingForCredentials = false
    #endif
    private var isReleased = false

    // Main can discard callbacks already queued when the transmitter is removed.
    private var acceptsCallbacks = true
    
    // MARK: - Initialization

    /// - parameters:
    ///     - address: if already connected before, then give here the address that was received during previous connect, if not give nil
    ///     - name : if already connected before, then give here the name that was received during previous connect, if not give nil
    ///     - bluetoothTransmitterDelegate : a bluetoothTransmitterDelegate
    ///     - cGMLibre2TransmitterDelegate : a CGMLibre2TransmitterDelegate
    ///     - sensorSerialNumber : optional, sensor serial number, should be set if already known from previous session
    ///     - cGMTransmitterDelegate : a CGMTransmitterDelegate
    ///     - webOOPEnabled : enabled or not, if nil then default false
    init(address: String?, name: String?, bluetoothTransmitterDelegate: BluetoothTransmitterDelegate, cGMLibre2TransmitterDelegate: CGMLibre2TransmitterDelegate, sensorSerialNumber: String?, cGMTransmitterDelegate: CGMTransmitterDelegate, nonFixedSlopeEnabled: Bool?, webOOPEnabled: Bool?, usesGen2: Bool? = nil, patchInfo: Data? = nil, restorationIdentifier: String? = nil) {
        savedUsesGen2 = usesGen2
        #if os(iOS)
        if usesGen2 == true, let sensorSerialNumber {
            gen2Pairing = try? Libre2Gen2PairingStore.load(serial: sensorSerialNumber)
            gen2LastMinute = UserDefaults.standard.object(forKey: Self.gen2MinuteKey(sensorSerialNumber)) as? Int
            gen2NeedsSensorRecord = true
        }
        let savedPatch = gen2Pairing?.patchInfo ?? patchInfo
        #else
        let savedPatch = patchInfo
        #endif
        if let patch = savedPatch,
           let detected = Libre2SensorIdentification(patchInfo: patch), detected.usesGen2 == usesGen2 {
            identification = detected
            if !detected.usesGen2 {
                libreSensorType = detected.legacyRadioType
            }
        }
        // assign addressname and name or expected devicename
        // (actually this now isn't really necessary as for new devices, sensorSerialNumber will be nil and we'll update the superclass expectedName anyway after the NFC scan via the delegate)
        var newAddressAndName = BluetoothTransmitter.DeviceAddressAndName.notYetConnected(expectedName: "ABBOTT" + (sensorSerialNumber ?? ""))
        
        #if os(iOS)
        if let address, usesGen2 != true || gen2Pairing != nil {
            let deviceName = usesGen2 == true ? (name ?? gen2Pairing?.addressName ?? "") : "ABBOTT" + (sensorSerialNumber ?? "")
            newAddressAndName = BluetoothTransmitter.DeviceAddressAndName.alreadyConnectedBefore(address: address, name: deviceName)
        }
        
        #else
        if let address {
            newAddressAndName = .alreadyConnectedBefore(address: address, name: "ABBOTT" + (sensorSerialNumber ?? ""))
        }
        #endif

        // initialize sensorSerialNumber
        self.sensorSerialNumber = sensorSerialNumber

        // assign CGMTransmitterDelegate
        cgmTransmitterDelegate = cGMTransmitterDelegate
        
        // assign cGMLibre2TransmitterDelegate
        self.cGMLibre2TransmitterDelegate = cGMLibre2TransmitterDelegate
        
        // initialize nonFixedSlopeEnabled
        self.nonFixedSlopeEnabled = nonFixedSlopeEnabled ?? false
        
        // initialize webOOPEnabled
        self.webOOPEnabled = webOOPEnabled ?? false

        super.init(addressAndName: newAddressAndName, CBUUID_Advertisement: nil, servicesCBUUIDs: [CBUUID(string: CBUUID_Service_Libre2)], CBUUID_ReceiveCharacteristic: CBUUID_ReceiveCharacteristic_Libre2, CBUUID_WriteCharacteristic: CBUUID_WriteCharacteristic_Libre2, bluetoothTransmitterDelegate: bluetoothTransmitterDelegate, restorationIdentifier: restorationIdentifier)
    }

    #if os(iOS)
    @nonobjc func prepareForBLEConnection(pairing: Libre2NFCSetupPairing) {
        switch pairing {
        case .gen2(let gen2Pairing):
            received(gen2Pairing: gen2Pairing)
        case .legacy(let uid, let patchInfo, let decryptedFRAM, let serial, let macAddress, let sensorStartDate):
            receiveLegacyPairing(sensorUID: uid, patchInfo: patchInfo, fram: decryptedFRAM,
                                 fromSetup: true, sensorStartDate: sensorStartDate)
            nfcScanExpectedDevice(serialNumber: serial, macAddress: macAddress)
            runOnCentralQueue {
                guard !self.isReleased else { return }
                self.legacyStreamingEnabled = true
            }
        }
    }

    override func advertisementServiceUUID() -> String? {
        usesGen2 ? CBUUID_Service_Libre2 : nil
    }
    
    #endif
    // MARK: - overriden  BluetoothTransmitter functions
    
    override func startScanning() -> BluetoothTransmitter.startScanningResult {
        return runOnCentralQueueSync {
            guard !isReleased else { return .unknown }
            #if os(iOS)
            return gen2Pairing != nil || legacyStreamingEnabled ? super.startScanning() : startNFCScan()
            #else
            return .nfcScanNeeded
            #endif
        }
    }

    #if os(iOS)
    /// A Bluetooth state change can resume discovery after NFC has finished.
    func resumeBluetoothScanning() -> BluetoothTransmitter.startScanningResult? {
        runOnCentralQueueSync {
            guard !isReleased, gen2Pairing != nil || legacyStreamingEnabled else { return nil }
            return super.startScanning()
        }
    }

    private func startNFCScan() -> BluetoothTransmitter.startScanningResult {
        if NFCTagReaderSession.readingAvailable {
            DispatchQueue.main.async { [weak self] in
                // Rapid requests share the active Core NFC session on main.
                guard let self, self.libreNFC == nil, self.acceptsCallbacks else { return }
                let expectedSensor = self.runOnCentralQueueSync {
                    (self.identification?.usesGen2 ?? self.savedUsesGen2, self.sensorSerialNumber)
                }
                trace(
                    "starting Libre NFC sensor scan",
                    log: self.log,
                    category: ConstantsLog.categoryCGMLibre2,
                    type: .info,
                    troubleshooting: .standard(.cgm(source: self.usesGen2 ? .libre2Gen2 : .libre2, activity: .nfcScanStarted))
                )
                let scan = LibreNFC(libreNFCDelegate: self, expectedUsesGen2: expectedSensor.0,
                                    expectedSerial: expectedSensor.1)
                self.libreNFC = scan
                scan.startSession()
            }
            
        } else {
            trace(
                "Libre NFC sensor scanning is unavailable on this device",
                log: log,
                category: ConstantsLog.categoryCGMLibre2,
                type: .error,
                troubleshooting: .standard(.cgm(source: usesGen2 ? .libre2Gen2 : .libre2, activity: .nfcUnavailable))
            )

            // delegate may touch UI/Core Data → ensure main thread
            DispatchQueue.main.async { [weak self] in
                self?.bluetoothTransmitterDelegate?.error(message: TextsLibreNFC.deviceMustSupportNFC)
            }
        }
        
        // start the NFC scan (not BLE scanning)
        return .nfcScanNeeded
    }

    #endif
    override func centralManagerDidUpdateState(_ central: CBCentralManager) {
        #if os(iOS)
        // Without Bluetooth the connection is gone, and no callback says so.
        if central.state != .poweredOn { isUnlocked = false }
        DirectWatchAutoHandoff.PhoneEvent.post(.bluetooth(isOn: central.state == .poweredOn))
        #endif
        super.centralManagerDidUpdateState(central)
    }

    override func centralManager(_ central: CBCentralManager, didConnect peripheral: CBPeripheral) {
        guard !isReleased else { return }
        #if os(iOS)
        if usesGen2 {
            cancelConnectionTimer()
            let attempt = UUID()
            gen2ConnectionAttempt = attempt
            runOnCentralQueue(after: 12) { [weak self] in
                guard let self, self.gen2ConnectionAttempt == attempt, !self.gen2ReportedConnection else { return }
                trace("Libre 2 Gen 2 Bluetooth setup timed out", log: self.log, category: ConstantsLog.categoryCGMLibre2, type: .error)
                self.disconnect()
            }
            peripheral.discoverServices([CBUUID(string: CBUUID_Service_Libre2)])
            return
        }
        #endif
        super.centralManager(central, didConnect: peripheral)
        
        if let sensorSerialNumber = tempSensorSerialNumber {
            // we need to send the sensorSerialNumber here. Possibly this is a new transmitter being scanned for, in which case the call to cGMLibre2TransmitterDelegate?.received(sensorSerialNumber: ..) in NFCTagReaderSessionDelegate functions wouldn't have stored the status in coredata, because it' doesn't find the transmitter, so let's store it again, at each connect, if not nil
            DispatchQueue.main.async { [weak self] in
                guard let self, self.acceptsCallbacks else { return }
                self.cGMLibre2TransmitterDelegate?.received(serialNumber: sensorSerialNumber.serialNumber, from: self)
            }
            
            // set to nil so we don't send it again to the delegate when there's a new connect
            tempSensorSerialNumber = nil
            let pendingStart = pendingLegacySensorStart
            pendingLegacySensorStart = nil
            
            // Validate using the identity advertised by this sensor generation. Older Libre 2
            // sensors include their serial number in the Bluetooth name, while 7F sensors use
            // the MAC-derived name returned by the NFC enable-streaming command.
            if connectedDeviceMatchesScannedSensor(serialNumber: sensorSerialNumber) == false {
                DispatchQueue.main.async { [weak self] in
                    self?.bluetoothTransmitterDelegate?.error(message: TextsLibreNFC.connectedLibre2DoesNotMatchScannedLibre2)
                }
            } else if let pendingStart, pendingStart.serial == sensorSerialNumber.serialNumber {
                // The device manager adopts the transmitter before publishing the session on Home.
                DispatchQueue.main.async { [weak self] in
                    guard let self, self.acceptsCallbacks else { return }
                    self.cgmTransmitterDelegate?.newSensorDetected(sensorStartDate: pendingStart.date)
                }
            }
        }
    }

    override func peripheral(_ peripheral: CBPeripheral, didUpdateValueFor characteristic: CBCharacteristic, error: Error?) {
        guard !isReleased else { return }
        #if os(iOS)
        if usesGen2 {
            if error == nil, let value = characteristic.value {
                receiveGen2(value, peripheral: peripheral, characteristic: characteristic)
            }
            return
        }
        #endif
        super.peripheral(peripheral, didUpdateValueFor: characteristic, error: error)
        
        // there should be already stored a value for libreSensorUID in the userdefaults at this moment, otherwise processing is not possible
        guard let libreSensorUID = UserDefaults.standard.libreSensorUID else {
            trace("in peripheral didUpdateValueFor but libreSensorUID is not known, no further processing", log: log, category: ConstantsLog.categoryCGMLibre2, type: .info)
            
            return
        }
        
        if let value = characteristic.value {
            processValue(value: value, sensorUID: libreSensorUID)
            
        } else {
            trace("in peripheral didUpdateValueFor, value is nil, no further processing", log: log, category: ConstantsLog.categoryCGMLibre2, type: .error)
        }
    }
    
    override func peripheral(_ peripheral: CBPeripheral, didDiscoverCharacteristicsFor service: CBService, error: Error?) {
        guard !isReleased else { return }
        #if os(iOS)
        if usesGen2 {
            guard service.uuid == CBUUID(string: CBUUID_Service_Libre2), let attempt = gen2ConnectionAttempt,
                  gen2Connection == nil, gen2CredentialTask == nil else { return }
            guard error == nil, let pairing = gen2Pairing,
                  let authentication = service.characteristics?.first(where: { $0.uuid == CBUUID(string: CBUUID_WriteCharacteristic_Libre2) }),
                  let glucose = service.characteristics?.first(where: { $0.uuid == CBUUID(string: CBUUID_ReceiveCharacteristic_Libre2) }) else {
                trace("Libre 2 Gen 2 pairing data or Bluetooth characteristics unavailable", log: log, category: ConstantsLog.categoryCGMLibre2, type: .error)
                disconnect()
                return
            }
            // An existing pairing from an older build can fetch the roots without scanning the sensor again.
            gen2WaitingForCredentials = true
            gen2CredentialTask = Task { [weak self] in
                let result: Result<Libre2Gen2RootKeys, Error>
                do {
                    result = .success(try await Libre2Gen2CredentialStore.shared.ensureAvailable(for: .bluetooth))
                } catch {
                    result = .failure(error)
                }
                guard let self, !Task.isCancelled else { return }
                self.runOnCentralQueue {
                    guard !self.isReleased, self.gen2ConnectionAttempt == attempt, peripheral.state == .connected else { return }
                    self.gen2CredentialTask = nil
                    do {
                        guard let credential = try result.get().credential(rootSlot: pairing.rootSlot) else {
                            throw Libre2Gen2PairingError.unsupportedCredentials
                        }
                        self.gen2Connection = try Libre2Gen2Connection(pairing: pairing, credential: credential)
                        self.gen2WaitingForCredentials = false
                        self.gen2AuthenticationCharacteristic = authentication
                        self.gen2GlucoseCharacteristic = glucose
                        peripheral.setNotifyValue(true, for: authentication)
                    } catch {
                        trace("Libre 2 Gen 2 credentials unavailable or invalid", log: self.log, category: ConstantsLog.categoryCGMLibre2, type: .error)
                        self.disconnect()
                    }
                }
            }
            return
        }
        #endif
        super.peripheral(peripheral, didDiscoverCharacteristicsFor: service, error: error)

        guard
            error == nil,
            service.characteristics?.contains(where: { $0.uuid == CBUUID(string: CBUUID_WriteCharacteristic_Libre2) }) == true,
            service.characteristics?.contains(where: { $0.uuid == CBUUID(string: CBUUID_ReceiveCharacteristic_Libre2) }) == true
        else { return }
        
        // there should be already stored a value for libreSensorUID in the userdefaults at this moment, otherwise processing is not possible
        guard let libreSensorUID = UserDefaults.standard.libreSensorUID else {
            trace("in peripheral didDiscoverCharacteristicsFor but libreSensorUID is not known, no further processing", log: log, category: ConstantsLog.categoryCGMLibre2, type: .info)
            
            return
        }
        
        // there should be already stored a value for librePatchInfo in the userdefaults at this moment, otherwise processing is not possible
        guard let librePatchInfo = UserDefaults.standard.librePatchInfo else {
            trace("in peripheral didDiscoverCharacteristicsFor but librePatchInfo is not known, no further processing", log: log, category: ConstantsLog.categoryCGMLibre2, type: .info)
            
            return
        }

        // the unlock algorithm reads 6 bytes directly, so invalid restored sensor metadata must be rejected before creating the payload
        guard libreSensorUID.count >= 6, librePatchInfo.count >= 6 else {
            trace("in peripheral didDiscoverCharacteristicsFor but the stored sensor metadata is incomplete, no further processing", log: log, category: ConstantsLog.categoryCGMLibre2, type: .error)

            return
        }

        #if os(iOS)
        if DirectWatchAutoHandoff.isUnlockedAlready(isUnlocked, sensorUID: libreSensorUID,
                                                     modeSensorUID: DirectWatchAutoHandoff.PhoneNumbers.shared.current?.sensorUID) {
            trace("automatic handoff: this connection is unlocked already", log: log, category: ConstantsLog.categoryCGMLibre2, type: .info)
            return
        }
        #endif

        let defaults = UserDefaults.standard
        let current = defaults.libreActiveSensorUnlockCount
        guard current < UInt16.max else {
            disconnect()
            return
        }
        guard let next = nextUnlockCounter(after: current, sensorUID: libreSensorUID),
              UInt32(next) <= UInt32.max - defaults.libreActiveSensorUnlockCode, reserveNextUnlockCounter(next) else {
            disconnect()
            return
        }

        #if os(iOS)
        isUnlocked = true
        refusalPacing.reset()
        DirectWatchAutoHandoff.PhoneEvent.post(.unlock(next, previous: current))
        trace("sensorid as data =  %{public}@, patchinfo = %{public}@, unlockcode = %{public}@, unlockcount = %{public}@", log: log, category: ConstantsLog.categoryCGMLibre2, type: .info, libreSensorUID.hexEncodedString(), librePatchInfo.hexEncodedString(), UserDefaults.standard.libreActiveSensorUnlockCode.description, UserDefaults.standard.libreActiveSensorUnlockCount.description)
        
        #endif
        let unLockPayLoad = Data(Libre2BLEUtilities.streamingUnlockPayload(sensorUID: libreSensorUID, info: librePatchInfo, enableTime: UserDefaults.standard.libreActiveSensorUnlockCode, unlockCount: next))

        // Queue the unlock directly after the notification subscription. Waiting for CoreBluetooth's
        // notification-state callback can delay it long enough for Libre 2 to disconnect.
        trace("in peripheral didDiscoverCharacteristicsFor, writing streaming unlock", log: log, category: ConstantsLog.categoryCGMLibre2, type: .info)
            
        // user may have chosen to run xDrip4iOS in parallel with other apps, in this case suppress sending unlockpayload
        if !UserDefaults.standard.suppressUnLockPayLoad {
            _ = writeDataToPeripheral(data: unLockPayLoad, type: .withResponse)
        }
    }
    
    /// Returns nil when no safe number is known. The connection is then closed without an unlock.
    func nextUnlockCounter(after current: UInt16, sensorUID: Data) -> UInt16? {
        #if os(iOS)
        switch DirectWatchAutoHandoff.PhoneNumbers.shared.next(
            after: current, sensorUID: sensorUID, unlockCode: UserDefaults.standard.libreActiveSensorUnlockCode,
            sensorStartDate: UserDefaults.standard.activeSensorStartDate
        ) {
        case .stock: break
        case .number(let number): return number
        case .refused(let refusal):
            trace("automatic handoff: no unlock, %{public}@", log: log, category: ConstantsLog.categoryCGMLibre2, type: .info, refusal.rawValue)
            DirectWatchAutoHandoff.PhoneEvent.post(.refused(refusal))
            waitsBeforeReconnect = true
            refusalPacing.refused(refusal)
            return nil
        }
        #endif
        return current + 1
    }

    func reserveNextUnlockCounter(_ counter: UInt16) -> Bool {
        UserDefaults.standard.libreActiveSensorUnlockCount = counter
        return true
    }


    #if os(iOS)
    override func matchesExpectedAdvertisement(_ peripheral: CBPeripheral, advertisementData: [String: Any], expectedName: String) -> Bool {
        if usesGen2 {
            guard let pairing = gen2Pairing else { return false }
            return [peripheral.name, advertisementData[CBAdvertisementDataLocalNameKey] as? String]
                .compactMap { $0 }.contains(where: pairing.matchesAdvertisement)
        }
        if identification?.needsFullLegacyCRC == true, let serial = tempSensorSerialNumber?.serialNumber ?? sensorSerialNumber {
            let names = [peripheral.name, advertisementData[CBAdvertisementDataLocalNameKey] as? String].compactMap { $0 }
            return names.contains { $0.caseInsensitiveCompare(expectedName) == .orderedSame
                || $0.caseInsensitiveCompare("ABBOTT" + serial) == .orderedSame }
        }
        return super.matchesExpectedAdvertisement(peripheral, advertisementData: advertisementData, expectedName: expectedName)
    }

    #if os(iOS)
    /// Set while the iPhone lets go of the sensor for the Watch, or waits after a refused number without background time. Only used on the Bluetooth queue.
    private var letsGoUntil: Date?
    /// Set when no unlock number was available. Without a pause, the next connections would fail within the same minute.
    private var waitsBeforeReconnect = false
    private var refusalPacing = DirectWatchAutoHandoff.RefusalPacing()
    /// An unlock number was sent on the current connection.
    private var isUnlocked = false
    #endif

    // A Core Bluetooth restoration can leave notifications enabled, but the
    // decryption session belongs to the old process. Reconnect for a fresh challenge.
    override func shouldReconnectRestoredPeripheral() -> Bool { usesGen2 }

    override func connectionDisplayName(for peripheral: CBPeripheral) -> String? {
        super.connectionDisplayName(for: peripheral) ?? gen2Pairing?.addressName
    }

    override func centralManager(_ central: CBCentralManager, didDisconnectPeripheral peripheral: CBPeripheral, error: Error?) {
        guard !isReleased else { return }
        #if os(iOS)
        isUnlocked = false
        #endif
        if usesGen2 {
            resetGen2Connection()
        }
        DirectWatchAutoHandoff.PhoneEvent.post(.disconnected(DirectWatchAutoHandoff.describe(error)))
        super.centralManager(central, didDisconnectPeripheral: peripheral, error: error)
    }

    #if os(iOS)
    /// Lets the Watch see the sensor. The next request is submitted at once with a start delay, so iOS carries it out even
    /// when the app is suspended. The caller ends the pause with `takeBack`. Nothing is saved: after a relaunch the iPhone
    /// connects without a delay. Returns false when it isn't connected.
    func letGo(for duration: TimeInterval) -> Bool {
        runOnCentralQueueSync {
            guard getConnectionStatus() == .connected else { return false }
            letsGoUntil = Date().addingTimeInterval(duration)
            disconnect()
            return true
        }
    }

    /// Replaces the delayed request with a normal one.
    func takeBack() {
        runOnCentralQueue { [weak self] in
            guard let self, self.letsGoUntil != nil else { return }
            self.letsGoUntil = nil
            self.replaceDelayedRequest()
        }
    }

    /// Without a request yet, the disconnect callback asks without a delay.
    private func replaceDelayedRequest() {
        guard getConnectionStatus() == .connecting, let id = deviceAddress.flatMap(UUID.init(uuidString:)) else { return }
        Task { _ = await self.retryKnownPeripheralConnection(id) }
    }

    override var connectionStartDelay: Int {
        let remaining = max(min(letsGoUntil?.timeIntervalSinceNow ?? 0, DirectWatchAutoHandoff.Limits.meetingPause), refusalPacing.startDelay)
        return max(0, Int(remaining.rounded(.up)))
    }

    override func centralManager(_ central: CBCentralManager, didFailToConnect peripheral: CBPeripheral, error: Error?) {
        // The delay may be the reason. The stock class asks again after this.
        letsGoUntil = nil
        refusalPacing.reset()
        isUnlocked = false
        super.centralManager(central, didFailToConnect: peripheral, error: error)
    }
    #endif

    /// The pause runs in the app and not as a start delay, because the system can carry out a delayed request minutes late.
    private func reconnectAfterRefusal(_ central: CBCentralManager) {
        let reconnect = { [weak self, weak central] (end: @escaping @MainActor () -> Void) in
            // The request has to reach the system before the app is suspended.
            defer { DispatchQueue.main.asyncAfter(deadline: .now() + 1) { end() } }
            guard let self, let central, !self.isReleased, self.getConnectionStatus() == .disconnected else { return }
            self.reconnectAfterDisconnect(central)
        }
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            // Without a request, nothing would wake the app again.
            let time = DirectWatchAutoHandoff.BackgroundTime("Libre 2 reconnect") { [weak self] end in
                guard let self else { return end() }
                self.runOnCentralQueue { reconnect(end) }
            }
            let delay = DirectWatchAutoHandoff.Limits.refusedReconnectDelay
            guard time.isRunning else {
                // iOS can suspend the app at once, so it gets the request now, with a start delay.
                return self.runOnCentralQueue {
                    self.letsGoUntil = max(self.letsGoUntil ?? .distantPast, Date().addingTimeInterval(delay))
                    reconnect {}
                }
            }
            self.runOnCentralQueue(after: delay) { reconnect { time.end() } }
        }
    }

    override func reconnectAfterDisconnect(_ central: CBCentralManager) {
        if waitsBeforeReconnect {
            waitsBeforeReconnect = false
            // A start delay needs no waiting app.
            if refusalPacing.startDelay == 0 { return reconnectAfterRefusal(central) }
        }
        guard gen2WaitingForCredentials else {
            super.reconnectAfterDisconnect(central)
            return
        }

        // An offline phone can reject the download immediately. Give it time before reconnecting.
        runOnCentralQueue(after: 30) { [weak self, weak central] in
            guard let self, let central, !self.isReleased, self.gen2WaitingForCredentials,
                  self.gen2ConnectionAttempt == nil, self.getConnectionStatus() == .disconnected else { return }
            self.resumeConnectionAfterCredentialRetry(central)
        }
    }

    private func resumeConnectionAfterCredentialRetry(_ central: CBCentralManager) {
        super.reconnectAfterDisconnect(central)
    }

    override func peripheral(_ peripheral: CBPeripheral, didUpdateNotificationStateFor characteristic: CBCharacteristic, error: Error?) {
        guard !isReleased else { return }
        super.peripheral(peripheral, didUpdateNotificationStateFor: characteristic, error: error)
        guard usesGen2, characteristic === gen2AuthenticationCharacteristic || characteristic === gen2GlucoseCharacteristic else { return }
        guard error == nil, characteristic.isNotifying else {
            disconnect()
            return
        }
        if characteristic === gen2AuthenticationCharacteristic, let request = gen2Connection?.didSubscribeToAuthentication() {
            peripheral.writeValue(request, for: characteristic, type: .withResponse)
        } else if characteristic === gen2GlucoseCharacteristic, let pairing = gen2Pairing, !gen2ReportedConnection {
            // Report the connection only when the authenticated stream is subscribed.
            // The manager then owns the transmitter before the first reading arrives.
            gen2ReportedConnection = true
            handleDidConnectCommon(peripheral)
            DispatchQueue.main.async { [weak self] in
                guard let self, self.acceptsCallbacks else { return }
                self.cGMLibre2TransmitterDelegate?.received(serialNumber: pairing.serial, from: self)
            }
        }
    }

    private func resetGen2Connection() {
        gen2CredentialTask?.cancel()
        gen2CredentialTask = nil
        gen2Connection = nil
        gen2AuthenticationCharacteristic = nil
        gen2GlucoseCharacteristic = nil
        gen2ReportedConnection = false
        gen2ConnectionAttempt = nil
    }

    private func receiveGen2(_ data: Data, peripheral: CBPeripheral, characteristic: CBCharacteristic) {
        guard let connection = gen2Connection, let pairing = gen2Pairing else { return }
        let isAuthentication = characteristic === gen2AuthenticationCharacteristic
        do {
            let action: Libre2Gen2Connection.Action?
            if isAuthentication {
                action = try connection.receiveAuthentication(data)
            } else if characteristic === gen2GlucoseCharacteristic {
                action = try connection.receiveGlucose(data, at: frameAssemblyClock.now)
            } else {
                return
            }
            switch action {
            case .write(let request):
                peripheral.writeValue(request, for: characteristic, type: .withResponse)
            case .subscribeToGlucose:
                guard let gen2GlucoseCharacteristic else {
                    disconnect()
                    return
                }
                peripheral.setNotifyValue(true, for: gen2GlucoseCharacteristic)
                trace("Libre 2 Gen 2 Bluetooth session authenticated: %{public}@", log: log,
                      category: ConstantsLog.categoryCGMLibre2, type: .info,
                      identification?.logDescription ?? "patch identification unavailable")
            case .glucose(let payload):
                guard gen2ReportedConnection else { return }
                handleGen2Frame(payload, pairing: pairing, receivedAt: Date())
            case nil:
                break
            }
        } catch {
            trace("Libre 2 Gen 2 %{public}@ rejected: %{public}@", log: log, category: ConstantsLog.categoryCGMLibre2, type: .error,
                  isAuthentication ? "authentication" : "glucose frame", error.localizedDescription)
            if isAuthentication { disconnect() }
        }
    }

    private func handleGen2Frame(_ payload: Data, pairing: Libre2Gen2Pairing, receivedAt: Date) {
        guard let frame = Libre2Gen2GlucoseFrame(data: payload) else { return }
        if frame.age > pairing.wearMinutes {
            if !gen2ReportedExpiry {
                gen2ReportedExpiry = true
                DispatchQueue.main.async { [weak self] in
                    guard let self, self.acceptsCallbacks else { return }
                    self.cgmTransmitterDelegate?.sensorStopDetected()
                }
            }
            return
        }
        let previousMinute = gen2LastMinute
        let readings = frame.readings(calibration: pairing.calibration, wearMinutes: pairing.wearMinutes,
                                      receivedAt: receivedAt, lastMinute: previousMinute)
        // An invalid reading must leave the previous minute available for backfill.
        if !readings.isEmpty { gen2LastMinute = frame.age }
        let sensorAge = TimeInterval(minutes: Double(frame.age))
        let firstFrame = gen2NeedsSensorRecord
        gen2NeedsSensorRecord = false
        let restoringReadings = firstFrame && savedUsesGen2 == true
            && (previousMinute.map { $0 >= ConstantsLibre.libre2WarmupMinutes && $0 <= frame.age } ?? false)
        if !readings.isEmpty {
            trace("Libre 2 Gen 2 frame accepted at sensor minute %{public}d, %{public}d readings",
                  log: log, category: ConstantsLog.categoryCGMLibre2, type: .info, frame.age, readings.count)
            if let previousMinute, previousMinute >= 0, previousMinute < frame.age - 1 {
                trace("Libre 2 Gen 2 reading gap: previous sensor minute %{public}d, resumed at %{public}d, %{public}d backfill readings decoded",
                      log: log, category: ConstantsLog.categoryCGMLibre2, type: .info,
                      previousMinute, frame.age, readings.count - 1)
            }
        }
        DispatchQueue.main.async { [weak self] in
            guard let self, self.acceptsCallbacks else { return }
            if firstFrame {
                self.cgmTransmitterDelegate?.libre2Gen2SensorDetected(
                    serialNumber: pairing.serial, sensorStartDate: receivedAt.addingTimeInterval(-sensorAge),
                    restoringReadings: restoringReadings, from: self
                )
            }
            self.cGMLibre2TransmitterDelegate?.received(sensorTimeInMinutes: frame.age, from: self)
            var glucose = readings
            self.cgmTransmitterDelegate?.cgmTransmitterInfoReceived(glucoseData: &glucose, transmitterBatteryInfo: nil, sensorAge: sensorAge)
            if !readings.isEmpty {
                UserDefaults.standard.set(frame.age, forKey: Self.gen2MinuteKey(pairing.serial))
            }
        }
    }

    static let gen2MinuteKeyPrefix = "libre2gen2.lastMinute."

    private static func gen2MinuteKey(_ serial: String) -> String { gen2MinuteKeyPrefix + serial }

    #endif
    override func prepareForRelease() {
        runOnCentralQueue {
            // End protocol work on the queue that owns it. A disconnect queued during
            // teardown must not start another Libre session.
            self.isReleased = true
            #if os(iOS)
            // No disconnect callback comes after this.
            if self.isUnlocked { DirectWatchAutoHandoff.PhoneEvent.post(.disconnected(", released by the app")) }
            self.resetGen2Connection()
            #endif
            self.frameAssembler.reset()
            self.tempSensorSerialNumber = nil
            self.pendingLegacySensorStart = nil
            self.libreSensorType = nil
            self.expectedBluetoothNameFromNFC = nil
        }
        stopScanning()
        super.prepareForRelease()
        let tearDown = {
            self.acceptsCallbacks = false
            #if os(iOS)
            self.libreNFC?.cancelSession()
            self.libreNFC = nil
            #endif
        }
        if Thread.isMainThread {
            tearDown()
        } else {
            // Main can be waiting for a synchronous Bluetooth status query.
            DispatchQueue.main.async(execute: tearDown)
        }
    }

    // MARK: - helpers

    /// Returns nil when the connected peripheral cannot be validated. A missing identifier must
    /// not be reported as a wrong sensor because connection and payload authentication still
    /// provide their own checks.
    private var usesLegacyMACAdvertisement: Bool {
        libreSensorType?.usesMacAddressAsBluetoothName == true || identification?.needsFullLegacyCRC == true
    }

    private func connectedDeviceMatchesScannedSensor(serialNumber: LibreSensorSerialNumber) -> Bool? {
        guard let deviceName = deviceName else { return nil }

        if usesLegacyMACAdvertisement {
            guard let expectedBluetoothNameFromNFC = expectedBluetoothNameFromNFC else { return nil }

            return deviceName.caseInsensitiveCompare(expectedBluetoothNameFromNFC) == .orderedSame
        }

        // Preserve the legacy comparison: historically the first decoded serial character was
        // unreliable, so only the final nine characters were used to identify ABBOTT-named sensors.
        return serialNumber.serialNumber.suffix(9).uppercased() == deviceName.suffix(9).uppercased()
    }
    
    /// process value received from transmitter
    public func processValue(value: Data, sensorUID: Data) {
        let arrival = frameAssemblyClock.now
        let frameArrivalDate = Date()
        let appendResult = frameAssembler.append(value, arrival: arrival)

        if let timedOutPartialFrame = appendResult.timedOutPartialFrame {
            trace(
                "Libre 2 partial frame timed out: discardedBytes=%{public}@, assemblyElapsedSeconds=%{public}@, newFragmentBytes=%{public}@",
                log: log,
                category: ConstantsLog.categoryCGMLibre2,
                type: .error,
                timedOutPartialFrame.discardedByteCount.description,
                formatted(timedOutPartialFrame.assemblyDuration),
                value.count.description
            )
        }

        switch appendResult.frameResult {
        case .incomplete:
            return

        case let .oversized(receivedByteCount):
            trace("in peripheral didUpdateValueFor, assembled Libre 2 frame contains %{public}@ bytes instead of 46, discarding it", log: log, category: ConstantsLog.categoryCGMLibre2, type: .error, receivedByteCount.description)

        case let .complete(encryptedFrame, assemblyDuration):
            processCompleteFrame(
                encryptedFrame,
                sensorUID: sensorUID,
                frameArrivalDate: frameArrivalDate,
                assemblyDuration: assemblyDuration
            )
        }
    }

    /// Decrypts a complete frame before parsing it with the time at which CoreBluetooth delivered
    /// the final fragment. The Libre sensor-minute counter is an age counter, not a wall clock, and
    /// its real cadence is not exactly 60 seconds. It must therefore never be compared with elapsed
    /// wall-clock time to decide whether an otherwise valid frame should be accepted.
    private func processCompleteFrame(
        _ encryptedFrame: Data,
        sensorUID: Data,
        frameArrivalDate: Date,
        assemblyDuration: TimeInterval
    ) {
        do {
            let decryptedFrame = Data(try Libre2BLEUtilities.decryptBLE(sensorUID: sensorUID, data: encryptedFrame))
            if decryptedFrame.count > 41 {
                #if os(watchOS)
                if let id = deviceAddress.flatMap(UUID.init(uuidString:)) {
                    let sensor = DirectWatchAutoHandoff.KnownSensor(uid: sensorUID, peripheralID: id)
                    if DirectWatchAutoHandoff.KnownSensor.load() != sensor { sensor.save() }
                }
                #else
                DirectWatchAutoHandoff.PhoneNumbers.shared.frameReceived(
                    sensorMinute: UInt16(decryptedFrame[40...41]), sensorUID: sensorUID, at: frameArrivalDate)
                #endif
            }

            // Keep parser history and its downstream delegates on the main queue. Capturing the
            // arrival date above prevents a scheduling delay here from giving the frame a later
            // timestamp, without guessing its age from the sensor-minute counter.
            DispatchQueue.main.async { [weak self] in
                guard let self, self.acceptsCallbacks else { return }

                self.processFrameOnMain(
                    decryptedFrame,
                    sensorUID: sensorUID,
                    frameArrivalDate: frameArrivalDate,
                    assemblyDuration: assemblyDuration
                )
            }

            // TODO: add sensor start date -> userdefaults
        } catch {
            trace("in peripheral didUpdateValueFor, error while parsing/decrypting data = %{public}@", log: log, category: ConstantsLog.categoryCGMLibre2, type: .error, error.localizedDescription)
        }
    }

    private func processFrameOnMain(
        _ decryptedFrame: Data,
        sensorUID: Data,
        frameArrivalDate: Date,
        assemblyDuration: TimeInterval
    ) {
        dispatchPrecondition(condition: .onQueue(.main))

        let libre1DerivedAlgorithmParameters: Libre1DerivedAlgorithmParameters?
        if isWebOOPEnabled() {
            guard let storedParameters = UserDefaults.standard.libre1DerivedAlgorithmParameters,
                  storedParameters.serialNumber == runOnCentralQueueSync({ sensorSerialNumber }) else {
                trace("web oop enabled but libre1DerivedAlgorithmParameters is nil or libre1DerivedAlgorithmParameters.serialNumber != sensorSerialNumber, no further processing", log: log, category: ConstantsLog.categoryCGMLibre2, type: .info)
                return
            }
            libre1DerivedAlgorithmParameters = storedParameters
        } else {
            libre1DerivedAlgorithmParameters = nil
        }

        let parsedBLEData = Libre2BLEUtilities.parseBLEData(
            decryptedFrame,
            libre1DerivedAlgorithmParameters: libre1DerivedAlgorithmParameters,
            newestReadingDate: frameArrivalDate
        )

        Libre2BLEUtilities.commitRawValueHistory(from: parsedBLEData)

        trace(
            "accepted Libre 2 frame: sensorTime=%{public}@, generatedReadingCount=%{public}@, newestGeneratedTimestampSecondsSince1970=%{public}@, assemblySeconds=%{public}@, appInForeground=%{public}@",
            log: log,
            category: ConstantsLog.categoryCGMLibre2,
            type: .info,
            parsedBLEData.sensorTimeInMinutes.description,
            parsedBLEData.bleGlucose.count.description,
            formatted(parsedBLEData.bleGlucose.first?.timeStamp.timeIntervalSince1970),
            formatted(assemblyDuration),
            UserDefaults.standard.appInForeGround.description
        )

        var copy = parsedBLEData.bleGlucose
        cgmTransmitterDelegate?.cgmTransmitterInfoReceived(glucoseData: &copy, transmitterBatteryInfo: nil, sensorAge: TimeInterval(minutes: Double(parsedBLEData.sensorTimeInMinutes)))
        cGMLibre2TransmitterDelegate?.received(sensorTimeInMinutes: Int(parsedBLEData.sensorTimeInMinutes), from: self)
        #if os(iOS)
        // A frame without a usable value doesn't show that the iPhone can collect.
        if let newest = parsedBLEData.bleGlucose.first, newest.glucoseLevelRaw > 0 {
            DirectWatchAutoHandoff.PhoneNumbers.shared.readingAccepted(sensorUID: sensorUID, at: frameArrivalDate)
        }
        DirectWatchAutoHandoff.PhoneEvent.post(.frame(sensorMinute: parsedBLEData.sensorTimeInMinutes))
        #endif
    }

    private func formatted(_ value: TimeInterval?) -> String {
        guard let value else { return "n/a" }
        return String(format: "%.3f", value)
    }

    // MARK: - CGMTransmitter protocol functions
    
    func setNonFixedSlopeEnabled(enabled: Bool) {
        runOnCentralQueue { self.nonFixedSlopeEnabled = enabled }
    }
    
    /// set webOOPEnabled value
    func setWebOOPEnabled(enabled: Bool) {
        runOnCentralQueue { self.webOOPEnabled = enabled }
    }
    
    func cgmTransmitterType() -> CGMTransmitterType {
        return usesGen2 ? .Libre2Gen2 : .Libre2
    }
    
    func isWebOOPEnabled() -> Bool {
        // Existing calibration checks use this flag for already-calibrated values.
        // Gen 2 calculates glucose locally from the sensor's factory calibration.
        return runOnCentralQueueSync { usesGen2 || webOOPEnabled }
    }
    
    func isNonFixedSlopeEnabled() -> Bool {
        return runOnCentralQueueSync { nonFixedSlopeEnabled }
    }

    func sensorWarmupDurationInMinutes() -> Double? {
        Double(ConstantsLibre.libre2WarmupMinutes)
    }
    
    func maxSensorAgeInDays() -> Double? {
        return runOnCentralQueueSync {
            #if os(iOS)
            if usesGen2 { return gen2Pairing.map { Double($0.wearMinutes) / 1440 } }
            #endif
            return libreSensorType?.maxSensorAgeInDays()
        }
    }
    
    func getCBUUID_Service() -> String {
        return CBUUID_Service_Libre2
    }
    
    func getCBUUID_Receive() -> String {
        return CBUUID_ReceiveCharacteristic_Libre2
    }
}

// MARK: - LibreNFCDelegate functions

extension CGMLibre2Transmitter: LibreNFCDelegate {
    #if os(iOS)
    func received(gen2Pairing: Libre2Gen2Pairing) {
        guard acceptsCallbacks else { return }
        // Publish the pairing before the NFC delegate queues Bluetooth discovery.
        runOnCentralQueue {
            guard !self.isReleased else { return }
            self.sensorSerialNumber = gen2Pairing.serial
            self.identification = Libre2SensorIdentification(patchInfo: gen2Pairing.patchInfo)
            self.gen2Pairing = gen2Pairing
            self.gen2LastMinute = UserDefaults.standard.object(forKey: Self.gen2MinuteKey(gen2Pairing.serial)) as? Int
            self.gen2NeedsSensorRecord = true
            self.gen2ReportedExpiry = false
        }
    }

    #endif
    func received(sensorUID: Data, patchInfo: Data, fram: Data) {
        receiveLegacyPairing(sensorUID: sensorUID, patchInfo: patchInfo, fram: fram, fromSetup: false, sensorStartDate: nil)
    }

    private func receiveLegacyPairing(sensorUID: Data, patchInfo: Data, fram: Data, fromSetup: Bool, sensorStartDate: Date?) {
        guard acceptsCallbacks else { return }
        runOnCentralQueue { [weak self] in
            guard let self, !self.isReleased,
                  let identification = Libre2SensorIdentification(patchInfo: patchInfo), !identification.usesGen2,
                  let serial = LibreSensorSerialNumber(withUID: sensorUID, with: identification.legacyRadioType) else { return }

            let sensorType = identification.legacyRadioType
            self.identification = identification
            self.libreSensorType = sensorType
            self.tempSensorSerialNumber = serial
            UserDefaults.standard.libreSensorUID = sensorUID
            UserDefaults.standard.librePatchInfo = patchInfo
            UserDefaults.standard.libreActiveSensorUnlockCount = 0
            #if os(iOS)
            // The scan can have repaired what the pause was for.
            let isPaused = self.letsGoUntil != nil || self.refusalPacing.startDelay > 0
            self.letsGoUntil = nil
            self.refusalPacing.reset()
            if isPaused { self.replaceDelayedRequest() }
            #endif

            var calibrationFRAM = fram
            if fromSetup || sensorType.decryptIfPossibleAndNeeded(rxBuffer: &calibrationFRAM, headerLength: 0, log: self.log,
                                                     patchInfo: patchInfo.hexEncodedString(), uid: Array(sensorUID)) {
                UserDefaults.standard.libre1DerivedAlgorithmParameters = Libre1DerivedAlgorithmParameters(
                    bytes: calibrationFRAM, serialNumber: serial.serialNumber, libreSensorType: sensorType
                )
            }

            guard self.sensorSerialNumber != serial.serialNumber else { return }
            self.sensorSerialNumber = serial.serialNumber
            if fromSetup {
                self.pendingLegacySensorStart = (serial.serialNumber, sensorStartDate)
                return
            }
            self.pendingLegacySensorStart = nil
            DispatchQueue.main.async { [weak self] in
                guard let self, self.acceptsCallbacks else { return }
                self.cgmTransmitterDelegate?.newSensorDetected(sensorStartDate: nil)
                self.cGMLibre2TransmitterDelegate?.received(serialNumber: serial.serialNumber, from: self)
            }
        }
    }

    func nfcScanResult(_ result: LibreNFCScanResult) {
        guard acceptsCallbacks else { return }
        // Keep the Core NFC error and sensor payload in the developer trace. Only this closed result
        // crosses into the shareable Activity Log, so cancellation and timeout remain distinct from
        // an actual scan failure without exposing a sensor serial number or raw NFC response.
        let activity: TroubleshootingCGMActivity
        let developerResult: String
        switch result {
        case .succeeded:
            activity = .nfcScanSucceeded
            developerResult = "successful"
        case .failed:
            activity = .nfcScanFailed
            developerResult = "failed"
        case .cancelled:
            activity = .nfcScanCancelled
            developerResult = "cancelled"
        case .timedOut:
            activity = .nfcScanTimedOut
            developerResult = "timed out"
        }

        trace(
            "received NFC scan result from NFC with result %{public}@",
            log: log,
            category: ConstantsLog.categoryCGMLibre2,
            type: result == .succeeded ? .info : .error,
            troubleshooting: .standard(.cgm(source: detectedSensor?.troubleshootingSource ?? (usesGen2 ? .libre2Gen2 : .libre2), activity: activity)),
            developerResult
        )

        #if os(iOS)
        libreNFC = nil
        #endif

        if result == .succeeded {
            // Avoid triggering the success observer more than once for the same scan.
            if !UserDefaults.standard.nfcScanSuccessful {
                UserDefaults.standard.nfcScanSuccessful = true
            }
        } else if !UserDefaults.standard.nfcScanFailed {
            // The current UI offers the same retry sheet for failure, cancellation and timeout. The
            // Activity Log has already retained the more accurate reason above.
            UserDefaults.standard.nfcScanFailed = true
        }
    }
    
    func startBLEScanning() {
        guard acceptsCallbacks else { return }
        runOnCentralQueue {
            guard !self.isReleased else { return }
            if !self.usesGen2 { self.legacyStreamingEnabled = true }
            _ = self.startScanning()
        }
    }
    
    func nfcScanExpectedDevice(serialNumber: String, macAddress: String) {
        guard acceptsCallbacks else { return }
        runOnCentralQueue {
            guard !self.isReleased, !self.usesGen2 else { return }
            let name = self.usesLegacyMACAdvertisement ? macAddress : "ABBOTT" + serialNumber
            self.expectedBluetoothNameFromNFC = name
            self.updateExpectedDeviceName(name: name)
        }
    }
}
