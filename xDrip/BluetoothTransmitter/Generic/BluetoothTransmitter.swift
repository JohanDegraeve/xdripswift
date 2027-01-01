import Foundation
import CoreBluetooth
import os

/// Generic bluetoothtransmitter class that handles scanning, connect, discover services, discover characteristics, subscribe to receive characteristic, reconnect. This class is a base class for specific type of transmitters.
///
/// The class assumes that the transmitter has a receive and transmit characterisitc (which is mostly the case) - incase there's more characteristics to be processed, then the derived class will need to override didUpdateValueFor function
class BluetoothTransmitter: NSObject, CBCentralManagerDelegate, CBPeripheralDelegate {
    
    // MARK: - persistence (UserDefaults keys)
    /// we use this to store the required info needed to restore a random ID if it was created that way during the init
    private enum DefaultsKey {
        static let lastKnownDeviceAddress = "bt.lastKnownDeviceAddress"
        static let lastKnownDeviceName    = "bt.lastKnownDeviceName"
    }
    
    // MARK: - public properties
    
    /// variable : it can get a new value during app run, will be used by rootviewcontroller's that want to receive info
    public weak var bluetoothTransmitterDelegate: BluetoothTransmitterDelegate?
    
    // Core Bluetooth owns writes on centralQueue. UI readers take only a short value-copy lock.
    private let signalStrengthLock = NSLock()
    private var latestSignalStrength: BluetoothSignalStrength?
    private var signalStrengthRequestStartedAt: Date?
    private var signalStrengthConnected = false
    // Queue-owned and in memory only. Keep the budgets across reconnects to avoid trace bursts.
    // UI sampling also satisfies the activity-driven request cadence.
    private var signalStrengthTraceCadence = BluetoothSignalStrengthTraceCadence()

    /// In-memory reception sample, retained through normal intermittent disconnections.
    var signalStrength: BluetoothSignalStrength? {
        signalStrengthLock.lock()
        defer { signalStrengthLock.unlock() }
        return latestSignalStrength
    }

    /// Copied connection state for the signal screen without reading Core Bluetooth on main.
    var isSignalStrengthConnected: Bool {
        signalStrengthLock.lock()
        defer { signalStrengthLock.unlock() }
        return signalStrengthConnected
    }

    private func updateSignalStrengthConnection() {
        let connected = centralManager?.state == .poweredOn && peripheral?.state == .connected
        signalStrengthLock.lock()
        signalStrengthConnected = connected
        signalStrengthLock.unlock()
    }

    func readSignalStrength() {
        runOnCentralQueue { [weak self] in
            guard let self else { return }
            self.updateSignalStrengthConnection()
            guard let peripheral = self.peripheral,
                  peripheral.state == .connected, self.centralManager?.state == .poweredOn else { return }
            // Allow a retry if Core Bluetooth never completes an earlier request.
            if let startedAt = self.signalStrengthRequestStartedAt,
               Date().timeIntervalSince(startedAt) < 10 { return }
            self.signalStrengthRequestStartedAt = Date()
            // Consume the request budget only when readRSSI is actually issued.
            self.signalStrengthTraceCadence.didRequest(at: ProcessInfo.processInfo.systemUptime)
            peripheral.readRSSI()
        }
    }

    /// Called only from normal Bluetooth value callbacks on centralQueue. No timer or delayed retry.
    /// The identity check excludes obsolete peripherals without interrupting their caller's protocol handling.
    final func requestSignalStrengthForTraceIfNeeded(from peripheral: CBPeripheral) {
        guard peripheral === self.peripheral,
              peripheral.state == .connected, centralManager?.state == .poweredOn,
              signalStrengthTraceCadence.requestIsDue(at: ProcessInfo.processInfo.systemUptime) else { return }
        readSignalStrength()
    }

    @discardableResult
    private func recordSignalStrength(_ rssi: Int) -> BluetoothSignalStrength? {
        guard let sample = BluetoothSignalStrength(rssi: rssi, previous: signalStrength) else { return nil }
        signalStrengthLock.lock()
        latestSignalStrength = sample
        signalStrengthLock.unlock()
        dispatchToMain { [weak self] in
            guard let self else { return }
            self.bluetoothTransmitterDelegate?.didUpdateSignalStrength(bluetoothTransmitter: self)
            NotificationCenter.default.post(name: .bluetoothSignalStrengthDidChange, object: self)
        }
        return sample
    }

    func peripheral(_ peripheral: CBPeripheral, didReadRSSI RSSI: NSNumber, error: Error?) {
        guard peripheral === self.peripheral else { return }
        signalStrengthRequestStartedAt = nil
        guard peripheral.state == .connected, centralManager?.state == .poweredOn else { return }
        let sample = error == nil ? recordSignalStrength(RSSI.intValue) : nil
        // Publish every valid measurement before throttling diagnostic output.
        // Only completed reads are traced, never discovery values or cached UI samples.
        // Success and failure share one result budget so repeated errors stay quiet too.
        guard signalStrengthTraceCadence.shouldLogResult(at: ProcessInfo.processInfo.systemUptime) else { return }
        if let sample {
            // Use the same hysteresis-adjusted reception band as the UI, not the connection status.
            let status: String
            switch sample.band {
            case .strong: status = "green"
            case .moderate: status = "yellow"
            case .weak: status = "red"
            }
            trace("BLE signal strength: device=%{public}@, rssi=%{public}@dBm, status=%{public}@", log: log,
                  category: ConstantsLog.categoryBlueToothTransmitter, type: .info,
                  deviceName ?? "unknown", sample.rssi.description, status)
        } else {
            trace("BLE signal strength: device=%{public}@, unavailable=%{public}@", log: log,
                  category: ConstantsLog.categoryBlueToothTransmitter, type: .debug,
                  deviceName ?? "unknown", error?.localizedDescription ?? "invalid RSSI")
        }
    }

    // MARK: - private properties
    /// whether we should auto‑reconnect after the *next* disconnect callback (explicitly controlled)
    private var shouldReconnectOnNextDisconnect = true
    
    /// the address of the transmitter. If nil then transmitter never connected, so we don't know the address.
    private(set) var deviceAddress:String?
    
    /// the name of the transmitter. If nil then transmitter never connected, so we don't know the name
    private(set) var deviceName:String?
    
    /// uuid used for scanning, can be empty string, if empty string then scan all devices - only possible if app is in foreground
    private let CBUUID_Advertisement:String?
    
    /// services to be discovered
    private let servicesCBUUIDs:[CBUUID]?
    
    /// receive characteristic
    private let CBUUID_ReceiveCharacteristic:String
    
    /// write characteristic
    private let CBUUID_WriteCharacteristic:String
    
    // for trace,
    private let log = OSLog(subsystem: ConstantsLog.subSystem, category: ConstantsLog.categoryBlueToothTransmitter)
    
    /// central queue for all CoreBluetooth work (dedicated serial queue)
    private let centralQueue = DispatchQueue(label: "bt.central", qos: .userInitiated)

    /// queue-specific flag so we can detect whether we're already running on centralQueue
    private let centralQueueSpecificKey = DispatchSpecificKey<Void>()
    
    /// assert helper to ensure code is running on centralQueue (debug-only)
    final func assertOnCentral(function: String = #function) {
        // Using dispatchPrecondition is safe and low-overhead. This is for development safety only.
        dispatchPrecondition(condition: .onQueue(centralQueue))
    }
    
    /// helper to hand off work to main thread (UI / Core Data)
    private func dispatchToMain(_ block: @escaping () -> Void) {
        if Thread.isMainThread {
            block()
        } else {
            DispatchQueue.main.async(execute: block)
        }
    }

    /// Synchronously enters the Core Bluetooth queue for the established APIs that must return an
    /// immediate scan result. Callbacks in the synchronous block must stay on the Bluetooth queue.
    final func runOnCentralQueueSync<T>(_ block: () -> T) -> T {
        if DispatchQueue.getSpecific(key: centralQueueSpecificKey) != nil {
            return block()
        } else {
            return centralQueue.sync(execute: block)
        }
    }

    /// Executes subclass protocol state on the same serial queue as Core Bluetooth callbacks.
    final func runOnCentralQueue(_ block: @escaping () -> Void) {
        if DispatchQueue.getSpecific(key: centralQueueSpecificKey) != nil {
            block()
        } else {
            centralQueue.async(execute: DispatchWorkItem(block: block))
        }
    }

    /// Keeps delayed protocol work on the Core Bluetooth queue instead of crossing through main.
    final func runOnCentralQueue(after delay: TimeInterval, _ block: @escaping () -> Void) {
        centralQueue.asyncAfter(
            deadline: .now() + delay,
            execute: DispatchWorkItem(block: block)
        )
    }
    
    /// centralManager
    private var centralManager: CBCentralManager?

    /// Nil while it isn't known yet.
    var isBluetoothOn: Bool? {
        switch centralManager?.state {
        case .poweredOn: return true
        case .poweredOff, .unauthorized, .unsupported: return false
        default: return nil
        }
    }
    
    /// peripheral, gets value during connect
    private var peripheral: CBPeripheral?
    private var pendingKnownPeripheralRetry: (peripheralID: UUID, requestID: UUID, finish: (Bool) -> Void)?
    
    /// will be used to monitor progress
    private var timeStampLastStatusUpdate:Date
    
    /// if never connected before to the device, then possibily we expect a specific device name. For example for G5, if transmitter id is ABCDEF, we expect as devicename DexcomEF. For an xDrip bridge, we don't expect a specific devicename, in which case the value stays nil
    /// the value is only used during first time connection to a new device. Once we've connected at least once, we know the final name (eg xBridge) and will store this name in the name attribute, the expectedName value can then be ignored
    private var expectedName:String?
    // Nearby setup captures the chosen UUID and the advertised name for the saved device record.
    private let selectedPeripheral: (id: UUID, name: String)?
    
    /// the write Characteristic
    private var writeCharacteristic:CBCharacteristic?
    
    /// the receive Characteristic
    private var receiveCharacteristic:CBCharacteristic?
    
    /// used in BluetoothTransmitter class, eg if after calling discoverServices new method is called and time is exceed, then cancel connection
    private let maxTimeToWaitForPeripheralResponse = 5.0
    
    /// Token for the currently active connection timeout.
    /// Keep this on `centralQueue`: the previous run-loop Timer could be installed after a successful
    /// `didConnect`, leaving a stale timeout that later disconnected an active Dexcom exchange.
    private var connectTimeoutAttemptID: Int?
    private var nextConnectTimeoutAttemptID = 0

    /// Token for the currently active post-connect setup timeout.
    /// This mirrors LoopKit's timed service-discovery setup: a session that
    /// reaches `didConnect` must reach service discovery promptly.
    private var connectionSetupTimeoutAttemptID: Int?
    private var nextConnectionSetupTimeoutAttemptID = 0

    /// de-dup state for connection log spam
    private var lastConnectLogAt: Date = .distantPast
    private var lastConnectLogName: String? = nil
    
    private var hasLoggedPersistThisRun = false
    /// set the connection options
    private var connectOptions: [String: Any] {
        [CBConnectPeripheralOptionNotifyOnConnectionKey: true, CBConnectPeripheralOptionNotifyOnDisconnectionKey: true]
    }
    
    private let restorationIdentifier: String?

    // MARK: - Initialization
    
    /// - parameters:
    ///     -  addressAndName : if we never connected to a device, then we don't know it's address as the Device itself is going to send. We can only have an expectedName which is what needs to be added then in the argument
    ///         * example for G5, if transmitter id is ABCDEF, we expect as devicename DexcomEF.
    ///         * For an xDrip or xBridge, we don't expect a specific devicename, in which case the value stays nil
    ///         * If we already connected to a device before, then we know it's address
    ///     - CBUUID_Advertisement : UUID to use for scanning, if nil  then app will scan for all devices. (Example MiaoMiao, should be nil value. For G5 it should have a value. For xDrip it will probably work with or without. Main difference is that if no advertisement UUID is specified, then app is not allowed to scan will in background. For G5 this can create problem for first time connect, because G5 only transmits every 5 minutes, which means the app would need to stay in the foreground for at least 5 minutes.
    ///     - servicesCBUUIDs: service uuid's
    ///     - CBUUID_ReceiveCharacteristic: receive characteristic uuid
    ///     - CBUUID_WriteCharacteristic: write characteristic uuid
    ///     - bluetoothTransmitterDelegate : a BluetoothTransmitterDelegate
    init(addressAndName:BluetoothTransmitter.DeviceAddressAndName, CBUUID_Advertisement:String?, servicesCBUUIDs:[CBUUID]?, CBUUID_ReceiveCharacteristic:String, CBUUID_WriteCharacteristic:String, bluetoothTransmitterDelegate: BluetoothTransmitterDelegate, restorationIdentifier: String? = nil) {
        self.restorationIdentifier = restorationIdentifier

        switch addressAndName {
            
        case .alreadyConnectedBefore(let address, let name):
            deviceAddress = address
            deviceName = name
            selectedPeripheral = nil
            
        case .notYetConnected(let newexpectedName):
            expectedName = newexpectedName
            selectedPeripheral = nil

        case .selectedPeripheral(let id, let name):
            selectedPeripheral = (id, name)
        }
        
        //assign uuid's
        self.servicesCBUUIDs = servicesCBUUIDs
        self.CBUUID_Advertisement = CBUUID_Advertisement
        self.CBUUID_WriteCharacteristic = CBUUID_WriteCharacteristic
        self.CBUUID_ReceiveCharacteristic = CBUUID_ReceiveCharacteristic
        
        //initialize timeStampLastStatusUpdate
        timeStampLastStatusUpdate = Date()
        
        // assign bluetoothTransmitterDelegate
        self.bluetoothTransmitterDelegate = bluetoothTransmitterDelegate
        
        super.init()

        centralQueue.setSpecific(key: centralQueueSpecificKey, value: ())

        initialize()
        
    }
    
    // MARK: - De-initialization
    
    deinit {
        // Core Bluetooth delegates are weak. Clear them directly as a final safeguard. Dispatching
        // synchronously from deinit could deadlock if main and Bluetooth are already waiting on one another.
        centralManager?.delegate = nil
        peripheral?.delegate = nil
    }
    
    // MARK: - public functions
    
    /// Hook for subclasses to clear Core Bluetooth delegates and connection-owned state before ARC
    /// release. Cleanup is queued with the callbacks it protects. Callers must never wait for the
    /// Bluetooth queue from main because a callback may itself be completing main-thread work.
    @objc func prepareForRelease() {
        runOnCentralQueue {
            self.cancelKnownPeripheralRetry()
            self.centralManager?.delegate = nil
            self.peripheral?.delegate = nil
        }
    }
    
    /// will try to connect to the device, first by calling retrievePeripherals, if peripheral not known, then by calling startScanning
    func connect() {
        centralQueue.async { [weak self] in
            guard let self = self else { return }
            if let centralManager = self.centralManager, !self.retrievePeripherals(centralManager) {
                _ = self.startScanning()
            }
        }
    }

    /// Retry a Watch collector's stalled connect without replacing its restoration manager.
    final func retryKnownPeripheralConnection(
        _ id: UUID, after delay: TimeInterval = 0, if stillNeeded: @escaping () -> Bool = { true }
    ) async -> Bool {
        await withCheckedContinuation { continuation in
            let retry = {
                guard stillNeeded(), self.pendingKnownPeripheralRetry == nil, let central = self.centralManager,
                      central.state == .poweredOn, !central.isScanning, self.deviceAddress.flatMap(UUID.init(uuidString:)) == id,
                      let peripheral = self.peripheral ?? central.retrievePeripherals(withIdentifiers: [id]).first,
                      peripheral.identifier == id else {
                    continuation.resume(returning: false)
                    return
                }
                switch peripheral.state {
                case .disconnected:
                    self.connectKnownPeripheral(peripheral, using: central)
                    continuation.resume(returning: true)
                case .connecting:
                    let requestID = UUID()
                    self.pendingKnownPeripheralRetry = (id, requestID, { continuation.resume(returning: $0) })
                    self.cancelConnectionTimer()
                    central.cancelPeripheralConnection(peripheral)
                    // A suspended app may miss the cancellation callback. Recheck the link before retrying.
                    self.runOnCentralQueue(after: 3) {
                        guard self.pendingKnownPeripheralRetry?.requestID == requestID else { return }
                        _ = self.finishKnownPeripheralRetry(peripheral, using: central)
                    }
                default:
                    continuation.resume(returning: false)
                }
            }
            if delay > 0 {
                // Let already queued connection callbacks run before inspecting the peripheral.
                runOnCentralQueue(after: delay, retry)
            } else {
                runOnCentralQueue(retry)
            }
        }
    }

    private func connectKnownPeripheral(_ peripheral: CBPeripheral, using central: CBCentralManager) {
        self.peripheral = peripheral
        peripheral.delegate = self
        if shouldTimeoutStalledConnectionSetup() { scheduleConnectTimeout(forgetDeviceOnTimeout: false) }
        requestConnection(to: peripheral, using: central)
    }

    @discardableResult private func finishKnownPeripheralRetry(_ peripheral: CBPeripheral, using central: CBCentralManager) -> Bool {
        guard let retry = pendingKnownPeripheralRetry, retry.peripheralID == peripheral.identifier else { return false }
        pendingKnownPeripheralRetry = nil
        let canConnect = central === centralManager && central.state == .poweredOn && !central.isScanning
            && deviceAddress.flatMap(UUID.init(uuidString:)) == retry.peripheralID && peripheral.state == .disconnected
        if canConnect { connectKnownPeripheral(peripheral, using: central) }
        retry.finish(canConnect)
        return canConnect
    }

    private func cancelKnownPeripheralRetry() {
        let retry = pendingKnownPeripheralRetry
        pendingKnownPeripheralRetry = nil
        retry?.finish(false)
    }

    /// Every connect request of this class goes through here. Subclasses can delay or postpone it.
    func requestConnection(to peripheral: CBPeripheral, using central: CBCentralManager) {
        submitConnection(to: peripheral, using: central, startDelay: connectionStartDelay)
    }

    /// In seconds, for the next connect request.
    var connectionStartDelay: Int { 0 }

    /// With a start delay in seconds, the system waits that long before it looks for the peripheral.
    final func submitConnection(to peripheral: CBPeripheral, using central: CBCentralManager, startDelay: Int = 0) {
        var options = connectOptions
        if startDelay > 0 { options[CBConnectPeripheralOptionStartDelayKey] = NSNumber(value: startDelay) }
        central.connect(peripheral, options: options)
    }

    /// Reconnect after an unexpected disconnect. Subclasses can override the
    /// policy without duplicating the disconnect bookkeeping in this base class.
    func reconnectAfterDisconnect(_ central: CBCentralManager) {
        if let ownPeripheral = self.peripheral {
            requestConnection(to: ownPeripheral, using: central)
        }
    }

    /// Subclasses can opt in when a restored/already-connected session must quickly make
    /// service-discovery progress or be abandoned. Generic transmitters keep legacy behavior.
    func shouldTimeoutStalledConnectionSetup() -> Bool {
        false
    }

    /// Subclasses can request duplicate advertisements when connection decisions depend on live
    /// system state. Normal transmitters retain CoreBluetooth's default de-duplicated scanning.
    func scanOptions() -> [String: Any]? {
        nil
    }

    /// Libre 2 can resolve its advertisement filter after the NFC scan.
    func advertisementServiceUUID() -> String? { CBUUID_Advertisement }

    func matchesExpectedAdvertisement(_ peripheral: CBPeripheral, advertisementData: [String: Any], expectedName: String) -> Bool {
        peripheral.name?.range(of: expectedName, options: .caseInsensitive) != nil
    }

    func connectionDisplayName(for peripheral: CBPeripheral) -> String? { peripheral.name ?? selectedPeripheral?.name }

    func shouldReconnectRestoredPeripheral() -> Bool { false }

    /// Override for transmitters whose notification window cannot tolerate another centralQueue turn.
    func shouldSetNotifyValueInline() -> Bool {
        false
    }

    /// gets peripheral connection status, nil if peripheral not existing yet
    func getConnectionStatus() -> CBPeripheralState? {
        return peripheral?.state
    }
    
    /// disconnect the device (reconnect policy unchanged, see `disconnectAndForget()` to disable)
    func disconnect() {
        if DispatchQueue.getSpecific(key: centralQueueSpecificKey) != nil {
            disconnectOnCentralQueue()
        } else {
            centralQueue.async { [weak self] in
                self?.disconnectOnCentralQueue()
            }
        }
    }

    /// Runs the actual CoreBluetooth disconnect work on centralQueue.
    /// This keeps disconnect, timeout and forget paths serialized with callbacks.
    private func disconnectOnCentralQueue() {
        assertOnCentral()

        if let peripheral = peripheral {
            if let receiveCharacteristic = receiveCharacteristic {
                peripheral.setNotifyValue(false, for: receiveCharacteristic)
            }
            if let centralManager = centralManager {
                trace("in disconnect, disconnecting, for peripheral with name %{public}@", log: log, category: ConstantsLog.categoryBlueToothTransmitter, type: .info, deviceName ?? "'unknown'")
                centralManager.cancelPeripheralConnection(peripheral)
            }
        }
    }
    
    /// in case a new device is being scanned for, and we connected (because name matched) but later we want to forget that device, then call this function
    func disconnectAndForget() {
        let forget = { [weak self] in
            guard let self = self else { return }
            // do not auto-reconnect after a user-initiated forget or connection timeout
            shouldReconnectOnNextDisconnect = false
            // Request disconnect before clearing the peripheral reference.
            // Otherwise the timeout path can forget the handle and fail to cancel the actual connection.
            disconnectOnCentralQueue()
            // clear local references (we are intentionally *not* clearing central/peripheral delegates here
            // final teardown should call prepareForRelease() when the instance is actually being released)
            peripheral = nil
            deviceName = nil
            deviceAddress = nil
        }

        if DispatchQueue.getSpecific(key: centralQueueSpecificKey) != nil {
            forget()
        } else {
            centralQueue.async {
                forget()
            }
        }
    }

    /// stops scanning
    func stopScanning() {
        centralQueue.async { [weak self] in
            self?.centralManager?.stopScan()
        }
    }
    
    /// is the transmitter currently scanning or not
    func isScanning() -> Bool {
        if let centralManager = centralManager {
            return centralManager.isScanning
        }
        return false
    }
    
    /// start bluetooth scanning for device
    func startScanning() -> BluetoothTransmitter.startScanningResult {
        return runOnCentralQueueSync {
            //assign default returnvalue
            var returnValue = BluetoothTransmitter.startScanningResult.unknown
            
            // first check if already connected or connecting and if so stop processing
            if let peripheral = peripheral {
                switch peripheral.state {
                case .connected:
                    trace("in startScanning, peripheral is already connected, will not start scanning", log: log, category: ConstantsLog.categoryBlueToothTransmitter, type: .info)
                    return .alreadyConnected
                case .connecting:
                    if Date() > Date(timeInterval: maxTimeToWaitForPeripheralResponse, since: timeStampLastStatusUpdate) {
                        trace("in startScanning, status connecting, but waiting more than %{public}d seconds, will disconnect", log: log, category: ConstantsLog.categoryBlueToothTransmitter, type: .info, maxTimeToWaitForPeripheralResponse)
                        disconnect()
                    } else {
                        trace("in startScanning, peripheral is currently connecting, will not start scanning", log: log, category: ConstantsLog.categoryBlueToothTransmitter, type: .info)
                    }
                    return .connecting
                default:()
                }
            }
            
            /// list of uuid's to scan for, possibly nil, in which case scanning only if app is in foreground and scan for all devices
            var services:[CBUUID]?
            if let CBUUID_Advertisement = advertisementServiceUUID() {
                services = [CBUUID(string: CBUUID_Advertisement)]
            }
            
            // try to start the scanning
            if let centralManager = centralManager {
                if centralManager.isScanning {
                    trace("in startScanning, already scanning", log: log, category: ConstantsLog.categoryBlueToothTransmitter, type: .info)
                    return .alreadyScanning
                }
                switch centralManager.state {
                case .poweredOn:
                    
                    trace("in startScanning, state is poweredOn", log: log, category: ConstantsLog.categoryBlueToothTransmitter, type: .info, troubleshooting: .detailed(.bluetooth(.scanning)))
                    centralManager.scanForPeripherals(withServices: services, options: scanOptions())
                    returnValue = .success
                    
                case .poweredOff:
                    
                    trace("in startScanning, state is poweredOff", log: log, category: ConstantsLog.categoryBlueToothTransmitter, type: .error, troubleshooting: .standard(.bluetooth(.poweredOff)))
                    return .poweredOff
                
                case .unknown:
                    
                    trace("in startScanning, state is unknown", log: log, category: ConstantsLog.categoryBlueToothTransmitter, type: .error)
                    return .unknown
                    
                case .unauthorized:
                    
                    trace("in startScanning, state is unauthorized", log: log, category: ConstantsLog.categoryBlueToothTransmitter, type: .error, troubleshooting: .standard(.bluetooth(.unauthorized)))
                    return .unauthorized
                    
                default:
                    
                    trace("in startScanning, state is %{public}@", log: log, category: ConstantsLog.categoryBlueToothTransmitter, type: .info, centralManager.state.toString())
                    return returnValue
               
                }
            } else {
                trace("in startScanning, centralManager is nil, can not starting scanning", log: log, category: ConstantsLog.categoryBlueToothTransmitter, type: .error)
                returnValue = .other(reason:"centralManager is nil, can not start scanning")
            }
            
            return returnValue
        }
    }
    
    /// will write to writeCharacteristic with UUID CBUUID_WriteCharacteristic
    /// - returns: true if writeValue was successfully called, doesn't necessarily mean data is successvully written to peripheral
    func writeDataToPeripheral(data:Data, type:CBCharacteristicWriteType)  -> Bool {
        if let peripheral = peripheral, let writeCharacteristic = writeCharacteristic, getConnectionStatus() == CBPeripheralState.connected {
            trace("in writeDataToPeripheral, for peripheral with name %{public}@, characteristic = %{public}@, data = %{public}@", log: log, category: ConstantsLog.categoryBlueToothTransmitter, type: .info, deviceName ?? "'unknown'", writeCharacteristic.uuid.uuidString, data.hexEncodedString())
            
            centralQueue.async {
                peripheral.writeValue(data, for: writeCharacteristic, type: type)
            }
            return true
        } else {
            trace("in writeDataToPeripheral, for peripheral with name %{public}@, failed because either peripheral or writeCharacteristic is nil or not connected", log: log, category: ConstantsLog.categoryBlueToothTransmitter, type: .error, deviceName ?? "'unknown'")
            return false
        }
    }
    
    /// calls peripheral?.readValue(for: characteristic)
    func readValueForCharacteristic(for characteristic: CBCharacteristic) {
        centralQueue.async { [weak self] in
            self?.peripheral?.readValue(for: characteristic)
        }
    }
    
    /// will write to characteristicToWriteTo
    /// - returns: true if writeValue was successfully called, doesn't necessarily mean data is successvully written to peripheral
    func writeDataToPeripheral(data:Data, characteristicToWriteTo:CBCharacteristic, type:CBCharacteristicWriteType) -> Bool {
        writeDataToPeripheral(data: data, characteristicToWriteTo: characteristicToWriteTo, type: type, logPayload: true)
    }

    /// Authentication protocols can suppress sensitive payload bytes in diagnostics.
    func writeDataToPeripheral(data:Data, characteristicToWriteTo:CBCharacteristic, type:CBCharacteristicWriteType, logPayload: Bool) -> Bool {
        
        if let peripheral = peripheral, getConnectionStatus() == CBPeripheralState.connected {
            
            trace("in writeDataToPeripheral, for peripheral with name %{public}@, for characteristic %{public}@, data = %{public}@", log: log, category: ConstantsLog.categoryBlueToothTransmitter, type: .info, deviceName ?? "'unknown'", characteristicToWriteTo.uuid.description, logPayload ? data.hexEncodedString() : "<redacted>")
            
            centralQueue.async {
                peripheral.writeValue(data, for: characteristicToWriteTo, type: type)
            }
            
            return true
            
        } else {
            
            trace("in writeDataToPeripheral, for peripheral with name %{public}@, failed because either peripheral or characteristicToWriteTo is nil or not connected", log: log, category: ConstantsLog.categoryBlueToothTransmitter, type: .error, deviceName ?? "'unknown'")
            
            return false
            
        }
    }
    
    /// calls setNotifyValue for characteristic with value enabled
    func setNotifyValue(_ enabled: Bool, for characteristic: CBCharacteristic) {
        if let peripheral = peripheral {
            trace("in setNotifyValue, for peripheral with name %{public}@, setting notify for characteristic %{public}@, to %{public}@", log: log, category: ConstantsLog.categoryBlueToothTransmitter, type: .debug, deviceName ?? "'unknown'", characteristic.uuid.uuidString, enabled.description)

            // Keep the pre-version 7 queued sequencing unless a transmitter has a short-lived
            // notification window and is already executing inside its CoreBluetooth callback.
            if shouldSetNotifyValueInline(), DispatchQueue.getSpecific(key: centralQueueSpecificKey) != nil {
                peripheral.setNotifyValue(enabled, for: characteristic)
            } else {
                centralQueue.async {
                    peripheral.setNotifyValue(enabled, for: characteristic)
                }
            }
        } else {
            trace("in setNotifyValue, for peripheral with name %{public}@, failed to set notify for characteristic %{public}@, to %{public}@", log: log, category: ConstantsLog.categoryBlueToothTransmitter, type: .error, deviceName ?? "'unknown'", characteristic.uuid.uuidString, enabled.description)
        }
    }
    
    /// called by the delegate in the case of a transmitter that needs an NFC scan and used to update the expected name to include the recently scanned sensor serial number. This ensures that we only allow this sensor to connect.
    func updateExpectedDeviceName(name: String) {
        self.expectedName = name
    }

    /// Find a peripheral already connected to the iOS Bluetooth stack (possibly by another app),
    /// matching at least one of the given service UUIDs, and connect to it without scanning.
    ///
    /// Used to piggy-back on a third-party app's authenticated BLE session (e.g. Medtrum EasyPatch).
    /// iOS multiplexes a single ACL link between apps, so notifications fan out to us once subscribed.
    ///
    /// - parameters:
    ///     - serviceUUIDs: the services that must be exposed by the connected peripheral
    ///     - allowFallback: when false, only the stored address or expected device name may be used
    /// - returns: true if a matching peripheral was found and connection was initiated.
    func retrieveConnectedPeripheral(withServiceUUIDs serviceUUIDs: [CBUUID], allowFallback: Bool = true) -> Bool {
        return runOnCentralQueueSync {
            guard let central = centralManager else { return false }
            let peripherals = central.retrieveConnectedPeripherals(withServices: serviceUUIDs)
            guard !peripherals.isEmpty else {
                trace("in retrieveConnectedPeripheral, no system-connected peripherals match given services", log: log, category: ConstantsLog.categoryBlueToothTransmitter, type: .info)
                return false
            }
            // Prefer the previously selected peripheral, then the expected name. New-device flows
            // can disable the final fallback when several nearby devices expose the same service.
            // This is important for Dexcom because the final characters in the entered transmitter
            // ID identify the one Bluetooth name that is safe to adopt.
            let knownCandidate: CBPeripheral? = peripherals.first(where: { $0.identifier.uuidString == deviceAddress })
                ?? peripherals.first(where: { p in
                guard let expected = expectedName, let n = p.name else { return false }
                return n.range(of: expected, options: .caseInsensitive) != nil
                })

            guard let candidate = knownCandidate ?? (allowFallback ? peripherals[0] : nil) else {
                trace("in retrieveConnectedPeripheral, system-connected peripherals were found but none matched the stored address or expected name", log: log, category: ConstantsLog.categoryBlueToothTransmitter, type: .info)
                return false
            }
            trace("in retrieveConnectedPeripheral, connecting to system-connected peripheral name=%{public}@ id=%{public}@", log: log, category: ConstantsLog.categoryBlueToothTransmitter, type: .info, candidate.name ?? "<unnamed>", candidate.identifier.uuidString)
            stopScanAndconnect(to: candidate)
            return true
        }
    }
    
    // MARK: - fileprivate functions
    
    /// stops scanning and connect. To be called after diddiscover
    fileprivate func stopScanAndconnect(to peripheral: CBPeripheral) {
        
        self.centralManager?.stopScan()
        let forgetDeviceOnTimeout = deviceAddress != peripheral.identifier.uuidString
        self.deviceAddress = peripheral.identifier.uuidString
        self.deviceName = connectionDisplayName(for: peripheral)
        peripheral.delegate = self
        self.peripheral = peripheral
        
        //in Spike a check is done to see if state is disconnected, this is code from the MiaoMiao developers, not sure if this is needed or not because normally the device should be disconnected
        if peripheral.state == .disconnected {
            trace("in stopScanAndconnect, trying to connect", log: log, category: ConstantsLog.categoryBlueToothTransmitter, type: .info, troubleshooting: .detailed(.bluetooth(.connecting)))
            
            // The system carries out a delayed request in its own time. The timeout would cancel it and start again without an end.
            if connectionStartDelay == 0 { scheduleConnectTimeout(forgetDeviceOnTimeout: forgetDeviceOnTimeout) }
            else { cancelConnectionTimer() }
            
            if let centralManager { requestConnection(to: peripheral, using: centralManager) }
            
        } else {
            if let newCentralManager = centralManager {
                trace("in stopScanAndconnect, calling centralManager(newCentralManager, didConnect: peripheral", log: log, category: ConstantsLog.categoryBlueToothTransmitter, type: .info)
                centralManager(newCentralManager, didConnect: peripheral)
            }
        }
    }
    
    /// Abandons a connect attempt that has not completed quickly enough and
    /// returns to scanning for a fresh peripheral session.
    func stopConnectAndRestartScanning(forgetDeviceOnTimeout: Bool) {
        
        trace("in stopConnectAndRestartScanning, disconnecting due to timeout, will restart scanning", log: log, category: ConstantsLog.categoryBlueToothTransmitter, type: .info, troubleshooting: .standard(.bluetooth(.connectionTimedOut)))
        
        if forgetDeviceOnTimeout {
            disconnectAndForget()
        } else {
            shouldReconnectOnNextDisconnect = false
            disconnectOnCentralQueue()
            peripheral = nil
        }
        
        _ =  startScanning()
        
    }
    
    /// connectionTimer monitors the connection setup for a new device. This function checks if the timer is running and if so cancels the timer
    public func cancelConnectionTimer() {
        connectTimeoutAttemptID = nil
    }

    /// Sets a queue-serialized timeout for this specific CoreBluetooth connect attempt.
    /// This is used for both scan-driven and retrieve-driven connects so stale OS-level
    /// restored peripherals cannot wait indefinitely without falling back to scanning.
    private func scheduleConnectTimeout(forgetDeviceOnTimeout: Bool) {
        nextConnectTimeoutAttemptID += 1
        let attemptID = nextConnectTimeoutAttemptID
        connectTimeoutAttemptID = attemptID
        centralQueue.asyncAfter(deadline: .now() + maxTimeToWaitForPeripheralResponse) { [weak self] in
            guard let self = self, self.connectTimeoutAttemptID == attemptID else { return }
            self.connectTimeoutAttemptID = nil
            self.stopConnectAndRestartScanning(forgetDeviceOnTimeout: forgetDeviceOnTimeout)
        }
    }

    /// Starts a one-shot setup timeout for sessions that reach `didConnect`
    /// but do not complete the subclass-defined setup checkpoint.
    private func scheduleConnectionSetupTimeout() {
        guard shouldTimeoutStalledConnectionSetup() else { return }

        nextConnectionSetupTimeoutAttemptID += 1
        let attemptID = nextConnectionSetupTimeoutAttemptID
        connectionSetupTimeoutAttemptID = attemptID
        centralQueue.asyncAfter(deadline: .now() + maxTimeToWaitForPeripheralResponse) { [weak self] in
            guard let self = self, self.connectionSetupTimeoutAttemptID == attemptID else { return }
            self.connectionSetupTimeoutAttemptID = nil
            trace("in connection setup timeout, connection setup did not complete after didConnect, will restart scanning", log: self.log, category: ConstantsLog.categoryBlueToothTransmitter, type: .info, troubleshooting: .standard(.bluetooth(.connectionTimedOut)))
            self.stopConnectAndRestartScanning(forgetDeviceOnTimeout: false)
        }
    }

    /// Cancels the post-connect setup timeout once service discovery starts or the
    /// connection is closed.
    func cancelConnectionSetupTimeout() {
        connectionSetupTimeoutAttemptID = nil
    }
    
    /// try to connect to peripheral to which connection was successfully done previously, and that has a uuid that matches the stored deviceAddress. If such peripheral exists, then try to connect, it's not necessary to start scanning. iOS will connect as soon as the peripheral comes in range, or bluetooth status is switched on, whatever is necessary
    ///
    /// the result of the attempt to try to find such device, is returned
    fileprivate func retrievePeripherals(_ central:CBCentralManager) -> Bool {
        if let deviceAddress = deviceAddress {
            trace("in retrievePeripherals, deviceaddress is %{public}@", log: log, category: ConstantsLog.categoryBlueToothTransmitter, type: .info, deviceAddress)
            if let uuid = UUID(uuidString: deviceAddress) {
                trace("in retrievePeripherals, uuid is not nil", log: log, category: ConstantsLog.categoryBlueToothTransmitter, type: .debug)
                let peripheralArr = central.retrievePeripherals(withIdentifiers: [uuid])
                if peripheralArr.count > 0 {
                    peripheral = peripheralArr[0]
                    if let peripheral = peripheral {
                        trace("in retrievePeripherals, trying to connect", log: log, category: ConstantsLog.categoryBlueToothTransmitter, type: .info)
                        connectKnownPeripheral(peripheral, using: central)
                        return true
                    } else {
                        trace("in retrievePeripherals, peripheral is nil", log: log, category: ConstantsLog.categoryBlueToothTransmitter, type: .info)
                    }
                } else {
                    trace("in retrievePeripherals, uuid is not nil, but central.retrievePeripherals returns 0 peripherals", log: log, category: ConstantsLog.categoryBlueToothTransmitter, type: .error)
                }
            } else {
                trace("in retrievePeripherals, uuid is nil", log: log, category: ConstantsLog.categoryBlueToothTransmitter, type: .info)
            }
        }

        return false
    }
    
    // MARK: - methods from protocols CBCentralManagerDelegate, CBPeripheralDelegate
    
    func centralManager(_ central: CBCentralManager, didDiscover peripheral: CBPeripheral, advertisementData: [String : Any], rssi RSSI: NSNumber) {
        
        timeStampLastStatusUpdate = Date()
        
        // A device picked by UUID must stay selected even if another peripheral shares its name.
        if let selectedPeripheral {
            guard peripheral.identifier == selectedPeripheral.id,
                  (advertisementData[CBAdvertisementDataIsConnectable] as? NSNumber)?.boolValue != false else { return }
        }

        // devicename needed unwrapped for logging
        var deviceName = "unknown"
        if let temp = peripheral.name {
            deviceName = temp
        }
        trace("in didDiscover, found peripheral with name: %{public}@", log: log, category: ConstantsLog.categoryBlueToothTransmitter, type: .info, String(describing: deviceName))
        
        // check if stored address not nil, in which case we already connected before and we expect a full match with the already known device name
        if let deviceAddress = deviceAddress {
            if peripheral.identifier.uuidString == deviceAddress {
                trace("in didDiscover, stored address matches peripheral address, will try to connect", log: log, category: ConstantsLog.categoryBlueToothTransmitter, type: .info)
                recordSignalStrength(RSSI.intValue)
                stopScanAndconnect(to: peripheral)
            } else {
                trace("in didDiscover, stored address does not match peripheral address, ignoring this device", log: log, category: ConstantsLog.categoryBlueToothTransmitter, type: .info)
            }
        } else {
            //the app never connected before to our device
            // do we expect a specific device name ?
            if let expectedName = expectedName {
                // so it's a new device, we need to see if it matches the specifically expected device name
                if matchesExpectedAdvertisement(peripheral, advertisementData: advertisementData, expectedName: expectedName) {
                    // peripheral.name is not nil and contains expectedName
                    trace("in didDiscover, new peripheral has expected device name, will try to connect", log: log, category: ConstantsLog.categoryBlueToothTransmitter, type: .info)
                    recordSignalStrength(RSSI.intValue)
                    stopScanAndconnect(to: peripheral)
                } else {
                    // peripheral.name is nil or does not contain expectedName
                    trace("in didDiscover, new peripheral doesn't have device name as expected (%{public}@), ignoring this device", log: log, category: ConstantsLog.categoryBlueToothTransmitter, type: .info, expectedName)
                }
            } else {
                // we don't expect any specific device name, so let's connect
                trace("in didDiscover, new peripheral, will try to connect", log: log, category: ConstantsLog.categoryBlueToothTransmitter, type: .info)
                recordSignalStrength(RSSI.intValue)
                stopScanAndconnect(to: peripheral)
            }
        }
    }
    
    /// Shared connection bookkeeping for subclasses with custom discovery flows.
    func handleDidConnectCommon(_ peripheral: CBPeripheral) {
        if pendingKnownPeripheralRetry?.peripheralID == peripheral.identifier { cancelKnownPeripheralRetry() }
        
        signalStrengthRequestStartedAt = nil
        readSignalStrength()
        cancelConnectionTimer()
        scheduleConnectionSetupTimeout()
        // A previous timed-out connect attempt can temporarily disable reconnect.
        // Once CoreBluetooth reports a real connection, the next disconnect must
        // use the normal reconnect policy again.
        shouldReconnectOnNextDisconnect = true
        
        timeStampLastStatusUpdate = Date()
        
        let now = Date()
        let name = deviceName ?? "'unknown'"
        let cgmTransmitter = self as? CGMTransmitter
        if cgmTransmitter != nil || now.timeIntervalSince(lastConnectLogAt) > 2.0 || lastConnectLogName != name {
            // The developer trace keeps the peripheral name. The consumer candidate is typed as a
            // CGM connection only when this transmitter really is a CGM. This prevents an unrelated
            // display or heartbeat connection from falsely completing a pending Add CGM action. The
            // store still discards routine CGM radio cycles unless this completes a user request or
            // proves recovery from a retained connection problem. CGM callbacks deliberately bypass
            // the two-second developer-log throttle: a very fast user-requested reconnect must not
            // lose its completion row. Routine CGM connections still disappear at the consumer-store
            // boundary, so this does not create Activity Log churn.
            let troubleshooting: TroubleshootingLogEntry
            if let cgmTransmitter {
                let source = TroubleshootingLogSource(
                    directTransmitterType: cgmTransmitter.cgmTransmitterType(),
                    detailedDescription: cgmTransmitter.cgmTransmitterType().detailedDescription()
                )
                troubleshooting = .standard(.cgm(source: source, activity: .connected))
            } else if let namedDevice = TroubleshootingBluetoothDeviceName(deviceName) {
                // Offer the Bluetooth name on every generic connection so the centralized store can
                // attach it to a real recovery. Healthy heartbeat cycles are discarded there.
                troubleshooting = .standard(.bluetoothDevice(name: namedDevice, activity: .connected))
            } else {
                troubleshooting = .standard(.bluetooth(.connected))
            }

            trace("in didConnect, connected to peripheral with name %{public}@", log: log, category: ConstantsLog.categoryBlueToothTransmitter, type: .info, troubleshooting: troubleshooting, name)
            lastConnectLogAt = now
            lastConnectLogName = name
        }
        
        // delegate can update UI / Core Data. Ensure main thread
        dispatchToMain { [weak self] in
            guard let self = self else { return }
            self.bluetoothTransmitterDelegate?.didConnectTo(bluetoothTransmitter: self)
        }
        
        // Persist address/name only when they change log once (debug) per launch.
        if let uuidString = peripheral.identifier.uuidString as String? {
            var didChange = false
            if deviceAddress != uuidString {
                deviceAddress = uuidString
                didChange = true
            }
            let newName = connectionDisplayName(for: peripheral)
            if deviceName != newName {
                deviceName = newName
                didChange = true
            }
            if didChange {
                UserDefaults.standard.setValue(deviceAddress, forKey: DefaultsKey.lastKnownDeviceAddress)
                UserDefaults.standard.setValue(deviceName,    forKey: DefaultsKey.lastKnownDeviceName)
                trace("in didConnect, persisted device to defaults: address=%{public}@, name=%{public}@", log: log, category: ConstantsLog.categoryBlueToothTransmitter, type: .debug, deviceAddress ?? "'nil'", deviceName ?? "'unknown'")
                hasLoggedPersistThisRun = true
            } else if !hasLoggedPersistThisRun {
                // Only once per launch so we can see that persistence was already up-to-date.
                trace("in didConnect, persisted device unchanged (already up-to-date)", log: log, category: ConstantsLog.categoryBlueToothTransmitter, type: .debug)
                hasLoggedPersistThisRun = true
            }
        }
        
    }

    func centralManager(_ central: CBCentralManager, didConnect peripheral: CBPeripheral) {
        handleDidConnectCommon(peripheral)
        peripheral.discoverServices(servicesCBUUIDs)
    }
    
    func centralManager(_ central: CBCentralManager, didFailToConnect peripheral: CBPeripheral, error: Error?) {
        
        timeStampLastStatusUpdate = Date()
        if let error = error {
            trace("in didFailToConnect, failed to connect for peripheral with name %{public}@, with error: %{public}@, will try again", log: log, category: ConstantsLog.categoryBlueToothTransmitter, type: .error, troubleshooting: .standard(.bluetooth(.connectionFailed)), deviceName ?? "'unknown'", error.localizedDescription)
        } else {
            trace("in didFailToConnect, failed to connect for peripheral with name %{public}@, will try again", log: log, category: ConstantsLog.categoryBlueToothTransmitter, type: .error, troubleshooting: .standard(.bluetooth(.connectionFailed)), deviceName ?? "'unknown'")
        }
        
        if !finishKnownPeripheralRetry(peripheral, using: central) {
            if let centralManager { requestConnection(to: peripheral, using: centralManager) }
        }
        
    }
    
    func centralManagerDidUpdateState(_ central: CBCentralManager) {
        if central.state != .poweredOn { cancelKnownPeripheralRetry() }
        updateSignalStrengthConnection()
        
        timeStampLastStatusUpdate = Date()
        trace("in centralManagerDidUpdateState, for peripheral with name %{public}@, new state is %{public}@", log: log, category: ConstantsLog.categoryBlueToothTransmitter, type: .info, deviceName ?? "'unknown'", "\(central.state.toString())")
        
        // delegate can update UI / Core Dat. Ensure main thread
        dispatchToMain { [weak self] in
            guard let self = self else { return }
            self.bluetoothTransmitterDelegate?.deviceDidUpdateBluetoothState(state: central.state, bluetoothTransmitter: self)
        }
        
        /// in case status changed to powered on and if device address known then try  to retrieveperipherals
        if central.state == .poweredOn {
            if (deviceAddress != nil) {
                
                /// try to connect to device to which connection was successfully done previously, this attempt is done by callling retrievePeripherals(central)
                _ = retrievePeripherals(central)
                
            }
        }
        
    }
    
    func centralManager(_ central: CBCentralManager, didDisconnectPeripheral peripheral: CBPeripheral, error: Error?) {
        updateSignalStrengthConnection()
        signalStrengthRequestStartedAt = nil
        
        timeStampLastStatusUpdate = Date()
        cancelConnectionTimer()
        cancelConnectionSetupTimeout()
        // delegate can update UI / Core Data. Ensure main thread
        dispatchToMain { [weak self] in
            guard let self = self else { return }
            self.bluetoothTransmitterDelegate?.didDisconnectFrom(bluetoothTransmitter: self)
        }
        
        // Replace your current disconnect logging block with this:
        if let err = error {
            if let cbErr = err as? CBError, cbErr.code == .peripheralDisconnected {
                // Expected short-lived disconnect (normal Dexcom behavior)
                trace("in didDisconnectPeripheral, didDisconnect peripheral with name %{public}@", log: log, category: ConstantsLog.categoryBlueToothTransmitter, type: .info, troubleshooting: .detailed(.bluetooth(.disconnected)), deviceName ?? "'unknown'")
            } else {
                // Unexpected error
                // Unlike the normal short CGM disconnect above, an unexpected Core Bluetooth error
                // is a real loss of connectivity. Expose the state only. The error and device name
                // remain confined to the developer trace.
                trace("in didDisconnectPeripheral, didDisconnect peripheral %{public}@ with error: %{public}@", log: log, category: ConstantsLog.categoryBlueToothTransmitter, type: .error, troubleshooting: .standard(.bluetooth(.connectionFailed)), deviceName ?? "'unknown'", err.localizedDescription)
            }
        } else {
            // Clean disconnect (rare, but handle)
            trace("in didDisconnectPeripheral, didDisconnect peripheral with name %{public}@", log: log, category: ConstantsLog.categoryBlueToothTransmitter, type: .info, troubleshooting: .detailed(.bluetooth(.disconnected)), deviceName ?? "'unknown'")
        }

        // Keep noisy reconnect intent at debug
        // if self.peripheral == nil, then a manual disconnect or something like that has occurred, no need to reconnect
        // otherwise disconnect occurred because of other (like out of range), so let's try to reconnect
        if finishKnownPeripheralRetry(peripheral, using: central) {
            shouldReconnectOnNextDisconnect = true
            return
        }
        if shouldReconnectOnNextDisconnect, self.peripheral != nil {
            trace("in didDisconnectPeripheral, will try to reconnect", log: log, category: ConstantsLog.categoryBlueToothTransmitter, type: .debug)
            reconnectAfterDisconnect(central)
        } else {
            trace("in didDisconnectPeripheral, reconnect disabled for this disconnect or peripheral is nil, will not try to reconnect", log: log, category: ConstantsLog.categoryBlueToothTransmitter, type: .info)
            _ = startScanning()
        }
        // Reset policy back to default (reconnect) after handling one disconnect
        shouldReconnectOnNextDisconnect = true
    }
    
    func peripheral(_ peripheral: CBPeripheral, didDiscoverServices error: Error?) {
        
        timeStampLastStatusUpdate = Date()
        cancelConnectionSetupTimeout()
        trace("in didDiscoverServices, for peripheral with name %{public}@", log: log, category: ConstantsLog.categoryBlueToothTransmitter, type: .debug, deviceName ?? "'unknown'")
        
        if let error = error {
            trace("in didDiscoverServices, didDiscoverServices error: %{public}@", log: log, category: ConstantsLog.categoryBlueToothTransmitter, type: .error ,  "\(error.localizedDescription)")
        }
        
        if let services = peripheral.services {
            for service in services {
                trace("in didDiscoverServices, call discovercharacteristics for service with uuid %{public}@", log: log, category: ConstantsLog.categoryBlueToothTransmitter, type: .debug, String(describing: service.uuid))
                peripheral.discoverCharacteristics(nil, for: service)
            }
        } else {
            disconnect()
        }
    }
    
    func peripheral(_ peripheral: CBPeripheral, didDiscoverCharacteristicsFor service: CBService, error: Error?) {
        
        timeStampLastStatusUpdate = Date()
        trace("in didDiscoverCharacteristicsFor, for peripheral with name %{public}@, for service with uuid %{public}@", log: log, category: ConstantsLog.categoryBlueToothTransmitter, type: .debug, deviceName ?? "'unknown'", String(describing:service.uuid))
        
        if let error = error {
            trace("in didDiscoverCharacteristicsFor, error: %{public}@", log: log, category: ConstantsLog.categoryBlueToothTransmitter, type: .error , error.localizedDescription)
        }
        
        if let characteristics = service.characteristics {
            for characteristic in characteristics {
                trace("in didDiscoverCharacteristicsFor, characteristic: %{public}@", log: log, category: ConstantsLog.categoryBlueToothTransmitter, type: .debug, String(describing: characteristic.uuid))
                if (characteristic.uuid == CBUUID(string: CBUUID_WriteCharacteristic)) {
                    trace("in didDiscoverCharacteristicsFor, found writeCharacteristic", log: log, category: ConstantsLog.categoryBlueToothTransmitter, type: .debug)
                    writeCharacteristic = characteristic
                } //don't use else because some devices have only one characteristic uuid for both transmit and receive
                if characteristic.uuid == CBUUID(string: CBUUID_ReceiveCharacteristic) {
                    trace("in didDiscoverCharacteristicsFor, found receiveCharacteristic", log: log, category: ConstantsLog.categoryBlueToothTransmitter, type: .debug)
                    receiveCharacteristic = characteristic
                    setNotifyValue(true, for: characteristic)
                }
            }
        } else {
            trace("in didDiscoverCharacteristicsFor, did discover characteristics, but no characteristics listed. There must be some error.", log: log, category: ConstantsLog.categoryBlueToothTransmitter, type: .error)
        }
    }
    
    func peripheral(_ peripheral: CBPeripheral, didWriteValueFor characteristic: CBCharacteristic, error: Error?) {
        
        timeStampLastStatusUpdate = Date()
        
        if let error = error {
            trace("in didWriteValueFor, characteristic %{public}@, error =  %{public}@", log: log, category: ConstantsLog.categoryBlueToothTransmitter, type: .error, String(describing: characteristic.uuid), error.localizedDescription)
        } else {
            trace("in didWriteValueFor, characteristic %{public}@", log: log, category: ConstantsLog.categoryBlueToothTransmitter, type: .info, String(describing: characteristic.uuid))
        }
    }
    
    func peripheral(_ peripheral: CBPeripheral, didUpdateNotificationStateFor characteristic: CBCharacteristic, error: Error?) {
        
        timeStampLastStatusUpdate = Date()
        if let error = error {
            trace("in didUpdateNotificationStateFor, for peripheral with name %{public}@, characteristic %{public}@, error =  %{public}@", log: log, category: ConstantsLog.categoryBlueToothTransmitter, type: .error, deviceName ?? "'unkonwn'", String(describing: characteristic.uuid), error.localizedDescription)
        }
        
    }
    
    func peripheral(_ peripheral: CBPeripheral, didUpdateValueFor characteristic: CBCharacteristic, error: Error?) {
        if error == nil, characteristic.value != nil {
            requestSignalStrengthForTraceIfNeeded(from: peripheral)
        }
        
        // trace the received value
        if let value = characteristic.value {
            trace("in didUpdateValueFor, data = %{public}@", log: log, category: ConstantsLog.categoryBlueToothTransmitter, type: .debug, value.hexEncodedString())
        }
        
        timeStampLastStatusUpdate = Date()
        
        if let error = error {
            trace("in didUpdateValueFor, for peripheral with name %{public}@, characteristic %{public}@, characteristic description %{public}@, error =  %{public}@, no further processing", log: log, category: ConstantsLog.categoryBlueToothTransmitter, type: .error, deviceName ?? "'unknown'", String(describing: characteristic.uuid), String(characteristic.debugDescription), error.localizedDescription)
        }
        
    }
    
    func centralManager(_ central: CBCentralManager, willRestoreState dict: [String : Any]) {
        trace("in willRestoreState", log: log, category: ConstantsLog.categoryBlueToothTransmitter, type: .info)
        
        // Attempt to reuse the restored peripheral (if any) without forcing a rescan.
        if let restoredPeripherals = dict[CBCentralManagerRestoredStatePeripheralsKey] as? [CBPeripheral], let restoredPeripheral = restoredPeripherals.first {
            // Re-attach references and delegates
            if let deviceAddress = deviceAddress, restoredPeripheral.identifier.uuidString != deviceAddress {
                trace("in willRestoreState, ignoring restored peripheral %{public}@ because it does not match stored address", log: log, category: ConstantsLog.categoryBlueToothTransmitter, type: .info, restoredPeripheral.name ?? "'unknown'")
                central.cancelPeripheralConnection(restoredPeripheral)
                return
            }

            self.peripheral = restoredPeripheral
            if self.deviceAddress == nil {
                self.deviceAddress = restoredPeripheral.identifier.uuidString
            }
            self.deviceName = restoredPeripheral.name
            restoredPeripheral.delegate = self
            
            trace("didUpdateValueFor, restored peripheral %{public}@ (state = %{public}@)", log: log, category: ConstantsLog.categoryBlueToothTransmitter, type: .info, restoredPeripheral.name ?? "'unknown'", restoredPeripheral.state.description())
            
            switch restoredPeripheral.state {
            case .connected:
                if shouldReconnectRestoredPeripheral() {
                    central.cancelPeripheralConnection(restoredPeripheral)
                    return
                }
                readSignalStrength()
                // On restore while connected, always rediscover services so subclasses can resubscribe ALL required characteristics (not just the cached receive one).
                trace("didUpdateValueFor, connected, rediscovering services for full resubscribe", log: log, category: ConstantsLog.categoryBlueToothTransmitter, type: .info)
                restoredPeripheral.discoverServices(self.servicesCBUUIDs)
            case .connecting:
                // Nothing to do. CoreBluetooth will finish the connection
                break
            default:
                // Reconnect restored peripheral to resume subscriptions after OS restore
                requestConnection(to: restoredPeripheral, using: central)
            }
        }
    }
    
    // MARK: - helpers
    
    /// to ask transmitter that it initiates pairing
    ///
    /// to be overriden. For transmitter types that don't need pairing, or that don't need pairing initiated by user/view controller, this function does not need to be overriden
    func initiatePairing() { return }
    
    private func initialize() {
        // Prevent re-initialization when a central manager already exists for this instance.
        if centralManager != nil {
            trace("in initialize, centralManager already initialized for this instance, skipping re-init", log: log, category: ConstantsLog.categoryBlueToothTransmitter, type: .debug)
            // Refresh handles to known peripherals if we already know the address
            if let centralManager = centralManager, let deviceAddress = deviceAddress, let uuid = UUID(uuidString: deviceAddress) {
                let peripherals = centralManager.retrievePeripherals(withIdentifiers: [uuid])
                if let reusedPeripheral = peripherals.first {
                    self.peripheral = reusedPeripheral
                    self.deviceName = reusedPeripheral.name
                }
            }
            return
        }
        
        // create centralManager with a CBCentralManagerOptionRestoreIdentifierKey. This to ensure that iOS relaunches the app whenever it's killed either due to a crash or due to lack of memory
        // iOS will restart the app as soon as a bluetooth transmitter tries to connect (which is under normal circumtances immediately)
        // the function willRestoreState (see below) is an empty function and that seems to be enough to make it work
        // see https://developer.apple.com/library/archive/qa/qa1962/_index.html
        //
        // the value used for CBCentralManagerOptionRestoreIdentifierKey depends :
        // - when scanning for a new device (or peripheral), use a random string. Disadvantage of using a random string is that willRestoreState doesn't get called when the app relaunches, because not the same value will be used (as it's a random string) - for this reason, we'll store this string in userdefaults (not shared, just local to this scope) and use when relaunching.
        // - when scanning for (better : trying to connect to) a known device, the device's mac address is used. In that case, after restart, it will be the same value. In this case the function willRestoreState gets called
        //
        // additional notes :
        // - the only reason why it's good to see willRestoreState starting, is because there's a trace statement in it. This allows to see in trace files if there was a restart after crash or being thrown out of memory
        
        /// restore identifier key to use
        var cBCentralManagerOptionRestoreIdentifierKeyToUse: String?
        
        if let restorationIdentifier {
            cBCentralManagerOptionRestoreIdentifierKeyToUse = restorationIdentifier
        } else if let deviceAddress = deviceAddress {
            
            trace("in initialize, creating centralManager for peripheral with address %{public}@", log: log, category: ConstantsLog.categoryBlueToothTransmitter, type: .info, deviceAddress)
            
            // if it's an existing device, then restore identifier key will contain the device address, which is unique worldwide
            // the application name is also in the identifier key
            cBCentralManagerOptionRestoreIdentifierKeyToUse = ConstantsHomeView.applicationName + "-" + deviceAddress
            trace("in initialize, restoreID created (stable from address): %{public}@", log: log, category: ConstantsLog.categoryBlueToothTransmitter, type: .info, cBCentralManagerOptionRestoreIdentifierKeyToUse!)
            
        } else {
            trace("in initialize, creating centralManager for new peripheral", log: log, category: ConstantsLog.categoryBlueToothTransmitter, type: .info)
            
            // if it's a new device, then restore identifier key will contain random string. The application name is also in the identifier key
            let randomPart = String((0..<24).map{ _ in "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789".randomElement()!})
            
            cBCentralManagerOptionRestoreIdentifierKeyToUse = ConstantsHomeView.applicationName + "-" + randomPart
            
            trace("in initialize, restoreID created (random, no known address yet): %{public}@", log: log, category: ConstantsLog.categoryBlueToothTransmitter, type: .info, cBCentralManagerOptionRestoreIdentifierKeyToUse!)
        }
        
        // Create central manager on dedicated bt.central queue so all delegate callbacks arrive off the main thread
        centralManager = CBCentralManager(delegate: self, queue: centralQueue, options: [CBCentralManagerOptionShowPowerAlertKey: true, CBCentralManagerOptionRestoreIdentifierKey: cBCentralManagerOptionRestoreIdentifierKeyToUse!])
    }
    
    // MARK: - enum's
    
    /// result of call to startscanning
    enum startScanningResult: Equatable {
        
        /// scanning started successfully
        case success
        
        /// was already scanning, can be considred as successful
        case alreadyScanning
        
        /// scanning ,ot started because bluetooth is not powered on,
        case poweredOff
        
        /// in case peripheral is currently connected then it makes no sense to start scanning
        case alreadyConnected
        
        /// peripheral is currently connecting, it makes no sense to start scanning
        case connecting
        
        /// unknown state
        case unknown
        
        /// unauthorized
        case unauthorized
        
        /// successful NFC scan needed before starting BLE scanning
        case nfcScanNeeded
        
        // any other, reason specified in text
        case other(reason:String)
        
        func description() -> String {
            switch self {
                
            case .success:
                return "success"
                
            case .alreadyScanning:
                return "alreadyScanning"
                
            case .poweredOff:
                return "poweredOff"
                
            case .alreadyConnected:
                return "alreadyConnected"
                
            case .connecting:
                return "connecting"
                
            case .other(let reason):
                return "other reason : " + reason
                
            case .unknown:
                return "unknown"
                
            case .unauthorized:
                return "unauthorized"
                
            case .nfcScanNeeded:
                return "nfcScanNeeded"
                
            }
        }
    }
    
    /// * if we never connected to a device, then we don't know it's address as the Device itself is going to send. We can only have an expected name,
    ///     * example for G5, if transmitter id is ABCDEF, we expect as devicename DexcomEF.
    ///     * For an xDrip bridge, we don't expect a specific devicename, in which case the value stays nil
    /// * If we already connected to a device before, then we know it's address
    enum DeviceAddressAndName {
        
        /// we already connected to the device so we should know the address and name
        ///
        /// name kept optional, for in case it was not stored
        case alreadyConnectedBefore (address:String, name:String?)
        
        /// * We never connected to the device, so we don't know it's name and address as the Device itself is going to send. We can only have an expected name,
        ///     * example for G5, if transmitter id is ABCDEF, we expect as devicename DexcomEF.
        ///     * For an xDrip bridge, we don't expect a specific devicename, in which case the value stays nil
        case notYetConnected (expectedName:String?)

        /// A nearby device selected before its first connection.
        case selectedPeripheral(id: UUID, name: String)
        
    }
}

/// Display bands are approximate reception levels, not a measure of successful glucose reads.
struct BluetoothSignalStrength {
    enum Band { case strong, moderate, weak }

    // Shared display cutoffs for the dot, gauge and history bands.
    static let strongFrom = -95
    static let moderateFrom = -110
    static let displayRange = -120 ... -50

    let rssi: Int
    let measuredAt: Date
    let band: Band

    init?(rssi: Int, measuredAt: Date = Date(), previous: BluetoothSignalStrength? = nil) {
        // 127 means unavailable. Positive values are not useful BLE reception measurements.
        guard (-127...0).contains(rssi) else { return nil }
        self.rssi = rssi
        self.measuredAt = measuredAt
        var band: Band = rssi >= Self.strongFrom ? .strong : (rssi >= Self.moderateFrom ? .moderate : .weak)
        // Keep a two-dBm margin around a recent band's boundary to avoid flickering colours.
        if let previous, (0..<15).contains(measuredAt.timeIntervalSince(previous.measuredAt)) {
            switch previous.band {
            case .strong where rssi >= Self.strongFrom - 2: band = .strong
            case .moderate where ((Self.moderateFrom - 2) ... (Self.strongFrom + 1)).contains(rssi): band = .moderate
            case .weak where rssi < Self.moderateFrom + 2: band = .weak
            default: break
            }
        }
        self.band = band
    }

    func isCurrent(now: Date = Date()) -> Bool {
        (0..<330).contains(now.timeIntervalSince(measuredAt))
    }
}

extension Notification.Name {
    static let bluetoothSignalStrengthDidChange = Notification.Name("bluetoothSignalStrengthDidChange")
}

/// Only observations received during this visit belong in the two-minute live chart.
struct BluetoothSignalStrengthHistory {
    struct Point: Identifiable {
        let sample: BluetoothSignalStrength
        var id: Date { sample.measuredAt }
    }

    let startedAt: Date
    private(set) var points = [Point]()
    private var lastMeasurementAt: Date?

    init(startedAt: Date = Date()) {
        self.startedAt = startedAt
    }

    mutating func update(sample: BluetoothSignalStrength?, now: Date) {
        points.removeAll { $0.sample.measuredAt < now.addingTimeInterval(-120) }
        guard let sample, sample.measuredAt >= startedAt, sample.measuredAt <= now,
              lastMeasurementAt.map({ sample.measuredAt > $0 }) ?? true else { return }
        guard sample.measuredAt >= now.addingTimeInterval(-120) else { return }
        points.append(Point(sample: sample))
        lastMeasurementAt = sample.measuredAt
    }
}

/// Expands to retain the weakest and strongest displayed signals for one visit.
struct BluetoothSignalStrengthGauge {
    // Minimum clearance in dBm from each observed extreme, independent of the display thresholds.
    private static let padding = 2
    private(set) var lowerBound = -120
    private(set) var upperBound = -80
    private(set) var minimumRSSI: Int?
    private(set) var maximumRSSI: Int?

    mutating func observe(_ sample: BluetoothSignalStrength?) {
        guard let sample else { return }
        // Retain actual observations for the translucent markers and unshaded working range.
        // Both extremes start at the first sample and reset when the view is reopened.
        minimumRSSI = min(minimumRSSI ?? sample.rssi, sample.rssi)
        maximumRSSI = max(maximumRSSI ?? sample.rssi, sample.rssi)
        // Preserve padding even when a new extreme falls inside the existing bounds. Never shrink during a visit.
        lowerBound = min(lowerBound, sample.rssi - Self.padding)
        upperBound = max(upperBound, sample.rssi + Self.padding)
    }

    func position(for rssi: Int) -> Double {
        min(1, max(0, Double(rssi - lowerBound) / Double(upperBound - lowerBound)))
    }
}

/// Independent request and result budgets prevent UI polling or notification bursts from flooding traces.
/// Monotonic time avoids clock changes affecting the cadence. The owning transmitter keeps this on centralQueue.
/// A missing callback consumes only the request budget. The next eligible activity can try again after five minutes.
struct BluetoothSignalStrengthTraceCadence {
    private static let interval: TimeInterval = 5 * 60
    private var lastRequest: TimeInterval?
    private var lastResult: TimeInterval?

    func requestIsDue(at uptime: TimeInterval) -> Bool {
        lastRequest.map { uptime - $0 >= Self.interval } ?? true
    }

    mutating func didRequest(at uptime: TimeInterval) {
        lastRequest = uptime
    }

    mutating func shouldLogResult(at uptime: TimeInterval) -> Bool {
        guard lastResult.map({ uptime - $0 >= Self.interval }) ?? true else { return false }
        lastResult = uptime
        return true
    }
}
