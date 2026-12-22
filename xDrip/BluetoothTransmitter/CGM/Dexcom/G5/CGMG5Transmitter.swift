import Foundation
import CoreBluetooth
import CoreData
import os

class CGMG5Transmitter:BluetoothTransmitter, CGMTransmitter {

    // MARK: - public properties
    
    /// G5 or G6 transmitter firmware version - only used internally, if nil then it was  never received
    ///
    /// created public because inheriting classes need it
    var firmware:String?
    
    /// G5 or G6 age - only used internally, if nil then it was  never received
    ///
    /// created public because inheriting classes need it
    var transmitterStartDate: Date?
    
    /// In Coexistence Mode the other app controls the connection and writes are normally suppressed.
    public var useOtherApp = false

    /// Authentication role requested on the next active G6 connection.
    /// Co-existence mode does not send an authentication request, so this value has no effect there.
    public var bluetoothSlot: DexcomG6BluetoothSlot

    private var watchCollectionObserver: NSObjectProtocol?
    private var phoneWasPaused = false
    private var phoneCollectionIsPaused: Bool { DirectWatchSettings.phoneIsPaused(transmitterId) }
    
    /// is the G6 transmitter Anubis-modified?
    /// use this flag (once set by the TransmitterVersionRxMessage) to enable extra features as needed
    public var isAnubis = false
    
    /// CGMG5TransmitterDelegate
    public weak var cGMG5TransmitterDelegate: CGMG5TransmitterDelegate?

    // MARK: UUID's
    
    /// advertisement
    let CBUUID_Advertisement_G5 = "0000FEBC-0000-1000-8000-00805F9B34FB"
    
    /// service
    let CBUUID_Service_G5 = "F8083532-849E-531C-C594-30F1F86A4EA5"
    
    /// characteristic uuids (created them in an enum as there's a lot of them, it's easy to switch through the list)
    private enum CBUUID_Characteristic_UUID:String, CustomStringConvertible  {
        /// Read/Notify characteristic
        case CBUUID_Communication = "F8083533-849E-531C-C594-30F1F86A4EA5"
        
        /// Write/Indicate - write characteristic
        case CBUUID_Write_Control = "F8083534-849E-531C-C594-30F1F86A4EA5"
        
        /// Read/Write/Indicate - Read Characteristic
        case CBUUID_Receive_Authentication = "F8083535-849E-531C-C594-30F1F86A4EA5"
        
        /// Read/Write/Notify
        case CBUUID_Backfill = "F8083536-849E-531C-C594-30F1F86A4EA5"

        //// for logging, returns a readable name for the characteristic
        var description: String {
            switch self {
            case .CBUUID_Communication:
                return "Communication"
            case .CBUUID_Write_Control:
                return "Write_Control"
            case .CBUUID_Receive_Authentication:
                return "Receive_Authentication"
            case .CBUUID_Backfill:
                return "Backfill"
            }
        }
    }
    
    // MARK: - private properties
    
    /// the write and control Characteristic
    private var writeControlCharacteristic:CBCharacteristic?

    /// Keep this across reconnects so a version request with no reply is only sent once.
    private var didRequestCoexistenceVersion = false
    
    /// the receive and authentication Characteristic
    private var receiveAuthenticationCharacteristic:CBCharacteristic?
    
    /// the communication Characteristic (not used)
    private var communicationCharacteristic:CBCharacteristic?
    
    /// the backfill Characteristic
    private var backfillCharacteristic:CBCharacteristic?

    /// - timestamp of last reading received during previous session
    private var timeStampOfLastG5Reading = Date(timeIntervalSince1970: 0)
    
    /// last GlucoseData read in sensorDataRx message
    private var lastGlucoseInSensorDataRxReading: GlucoseData?
    
    /// track the algorithm state so we can use it in different parts of the class
    private var lastAlgorithmStatus: DexcomAlgorithmState?
    
    // main-thread snapshot for presentation; never reuse a warm-up report for another session
    private var warmupReport: (startDate: Date?, receivedAt: Date)?

    func sensorWarmupConfirmationUntil(for startDate: Date, now: Date = Date()) -> Date? {
        guard let report = warmupReport, let reportedStartDate = report.startDate,
              !Self.shouldReportDetectedSensor(activeSensorStartDate: startDate, receivedSensorStartDate: reportedStartDate),
              report.receivedAt <= now else { return nil }
        // Two reading cycles without a fresh report must not leave Home waiting indefinitely.
        let validUntil = report.receivedAt.addingTimeInterval(10 * 60)
        return validUntil > now ? validUntil : nil
    }

    /// transmitterId
    private let transmitterId:String

    /// will be used to pass back bluetooth and cgm related events
    private(set) weak var cgmTransmitterDelegate:CGMTransmitterDelegate?
    
    /// for trace
    private let log = OSLog(subsystem: ConstantsLog.subSystem, category: ConstantsLog.categoryCGMG5)

    // CoreBluetooth callbacks run on bt.central, so keep pending transmitter
    // calibration data detached from the Calibration managed object.
    private struct PendingTransmitterCalibration {
        let id: String
        let bg: Double
        let timeStamp: Date
        let managedObjectContext: NSManagedObjectContext?
        var sentToTransmitter: Bool

        init(calibration: Calibration) {
            id = calibration.id
            bg = calibration.bg
            timeStamp = calibration.timeStamp
            managedObjectContext = calibration.managedObjectContext
            sentToTransmitter = calibration.sentToTransmitter
        }
    }
    
    /// is G5 reset necessary or not
    private var G5ResetRequested = false
    
    /// used as parameter in call to cgmTransmitterDelegate.cgmTransmitterInfoReceived, when there's no glucosedata to send
    var emptyArray: [GlucoseData] = []
    
    /// for creating testreadings
    private var testAmount:Double = 150000.0
    
    //// true if pairing request was done, and waiting to see if pairing was done
    private var waitingPairingConfirmation = false
    
    /// to swap between request firmware or battery
    private var requestFirmware = true
    
    /// - backFillStream, used while receiving backfill data from transmitter
    /// - will be processed when transmitter disconnects
    private var backFillStream = DexcomBackfillStream()
    
    /// when was sensor start time read the last time. Initialize to 0, means at app start it will be read
    private var timeStampLastSensorStartTimeRead = Date(timeIntervalSince1970: 0)
    
    /// to be used in firefly flow - glucoseTx must be sent before glucoseBackfillTx
    private var glucoseTxSent = false
    
    /// to be used in firefly flow - backfillTxSent should be sent only once per connection setting
    private var backfillTxSent = false
    
    /// - used to send calibration done by user via xDrip4iOS to Dexcom transmitter. For example, user may have given a calibration in the app, but it's not yet send to the transmitter.
    /// - calibrationToSendToTransmitter.sentToTransmitter says if it's been sent to transmitter or not
    private var calibrationToSendToTransmitter: PendingTransmitterCalibration?
    
    /// if the user starts the sensor via xDrip4iOS, then only after having receivec a confirmation from the transmitter, then sensorStartDate will be assigned to the actual sensor start date
    /// - if set then call cGMG5TransmitterDelegate.received(sensorStartDate
    private var sensorStartDate: Date? {
        didSet {
            // delegate may touch UI / Core Data → ensure main thread
            DispatchQueue.main.async { [weak self] in
                guard let self = self else { return }
                self.cGMG5TransmitterDelegate?.received(sensorStartDate: self.sensorStartDate, cGMG5Transmitter: self)
            }
            
            timeStampLastSensorStartTimeRead = Date(timeIntervalSince1970: 0)
        }
    }
    
    /// to temporary store the received SensorStartDate. Will be compared to sensorStartDate only after having received a glucoseRx message with a valid algorithm status
    private var receivedSensorStartDate: Date?

    /// Paired with the date resolved from that clock, before a running status confirms it.
    private var receivedSessionClock: (clock: DexcomTransmitterTimeRxMessage, resolvedStartDate: Date)?

    /// the start date last reported after a glucose packet confirmed the matching internal session
    private var reportedConfirmedSensorStartDate: Date?

    /// Core Data snapshot used for the first validated packet because app startup temporarily clears the UserDefaults mirror.
    private var activeSensorStartDateAtInitialization: Date?

    static let sensorStartDateTolerance: TimeInterval = 15.0
    
    /// - used to send sensor start done by user via xDrip4iOS to Dexcom transmitter. For example, user may have started a sensor in the app, but it's not yet send to the transmitter.
    /// - tuple consisitng of startDate and dexcomCalibrationParameters. If startDate is nil, then there's no start sensor waiting to be sent to the transmitter.
    private var sensorStartToSendToTransmitter: (startDate: Date, dexcomCalibrationParameters: DexcomCalibrationParameters)?
    
    /// used to send stop session to transmitter
    private var dexcomSessionStopTxMessageToSendToTransmitter: DexcomSessionStopTxMessage?
    
    private var timeStampLastConnection = Date(timeIntervalSince1970: 0)

    // Last genuine battery packet for this exact saved Dexcom peripheral.
    // This keeps request cadence device-local instead of consulting the active-CGM cache.
    private var batteryLastReadDate: Date?
    
    /// to use in firefly flow, if true, then sensor status is ok, backfill request can be sent
    private var okToRequestBackfill = false
    
    /// is the transmitter oop web enabled or not
    private var webOOPEnabled: Bool
    
    // Primary-mode guards (reset each connection)
    private var writeControlNotifyConfigured = false
    private var backfillNotifyConfigured = false
    private var authRequestTxSent = false
    private var authChallengeTxSent = false

    // MARK: - public functions
    
    /// - parameters:
    ///     - address: if already connected before, then give here the address that was received during previous connect, if not give nil
    ///     - name : if already connected before, then give here the name that was received during previous connect, if not give nil
    ///     - transmitterID: expected transmitterID, 6 characters
    ///     - bluetoothTransmitterDelegate : a NluetoothTransmitterDelegate
    ///     - cGMTransmitterDelegate : a CGMTransmitterDelegate
    ///     - cGMG5TransmitterDelegate : a CGMG5TransmitterDelegate
    ///     - transmitterStartDate : transmitter start date, optional - actual transmitterStartDate is received from transmitter itself, and stored in coredata. The stored value iss given here as parameter in the initializer. Means  at app start up, it's read from core data and added here as parameter
    ///     - sensorStartDate : should be sensorStartDate of active sensor. If a different sensor start date is received from the transmitter, then we know a new senosr was started
    ///     - activeSensorStartDate : start date of xDrip's active internal sensor at the time the transmitter is created
    ///     - calibrationToSendToTransmitter : used to send calibration done by user via xDrip4iOS to Dexcom transmitter. For example, user may have give a calibration in the app, but it's not yet send to the transmitter. This needs to be verified in CGMG5Transmitter, which is why it's given here as parameter - when initializing, assign last known calibration for the active sensor, even if it's already sent.
    ///     - webOOPEnabled : enabled or not, if nil then default false
    ///     - userOtherApp
    ///     - isAnubis: true or false. If true then we can take advantage of extra features
    ///     - bluetoothSlot: the role byte to use for G6 authentication
    init(address:String?, name: String?, transmitterID:String, bluetoothTransmitterDelegate: BluetoothTransmitterDelegate, cGMG5TransmitterDelegate: CGMG5TransmitterDelegate, cGMTransmitterDelegate:CGMTransmitterDelegate, transmitterStartDate: Date?, sensorStartDate: Date?, activeSensorStartDate: Date?, calibrationToSendToTransmitter: Calibration?, firmware: String?, batteryLastReadDate: Date?, webOOPEnabled: Bool?, useOtherApp: Bool, isAnubis: Bool, bluetoothSlot: DexcomG6BluetoothSlot) {
        // assign addressname and name or expected devicename
        var newAddressAndName:BluetoothTransmitter.DeviceAddressAndName = BluetoothTransmitter.DeviceAddressAndName.notYetConnected(expectedName: "DEXCOM" + transmitterID[transmitterID.index(transmitterID.startIndex, offsetBy: 4)..<transmitterID.endIndex])
        if let address = address {
            newAddressAndName = BluetoothTransmitter.DeviceAddressAndName.alreadyConnectedBefore(address: address, name: name)
        }
        
        // assign useOtherApp
        self.useOtherApp = useOtherApp

        // assign the requested G6 authentication role
        self.bluetoothSlot = bluetoothSlot
        
        // initialize webOOPEnabled
        self.webOOPEnabled = webOOPEnabled ?? false

        //assign transmitterId
        self.transmitterId = transmitterID
        
        // whilst we're at it, let's assign to userdefaults for the UI to use
        UserDefaults.standard.activeSensorTransmitterId = transmitterID
        
        // initalize transmitterStartDate
        self.transmitterStartDate = transmitterStartDate
        
        // initialize firmware
        self.firmware = firmware

        // Restore the per-device battery cadence from Core Data.
        self.batteryLastReadDate = batteryLastReadDate
        
        // initialize isAnubis
        self.isAnubis = isAnubis
        
        // assign calibrationToSendToTransmitter
        self.calibrationToSendToTransmitter = calibrationToSendToTransmitter.map(PendingTransmitterCalibration.init)
        
        // assign sensorStartDate
        self.sensorStartDate = sensorStartDate

        // Preserve the Core Data state until the first validated Dexcom packet is reconciled.
        self.activeSensorStartDateAtInitialization = activeSensorStartDate
        
        // initialize - CBUUID_Receive_Authentication.rawValue and CBUUID_Write_Control.rawValue will probably not be used in the superclass
        super.init(addressAndName: newAddressAndName, CBUUID_Advertisement: CBUUID_Advertisement_G5, servicesCBUUIDs: [CBUUID(string: CBUUID_Service_G5)], CBUUID_ReceiveCharacteristic: CBUUID_Characteristic_UUID.CBUUID_Receive_Authentication.rawValue, CBUUID_WriteCharacteristic: CBUUID_Characteristic_UUID.CBUUID_Write_Control.rawValue, bluetoothTransmitterDelegate: bluetoothTransmitterDelegate)

        //assign CGMTransmitterDelegate
        self.cgmTransmitterDelegate = cGMTransmitterDelegate
        
        // assign cGMG5TransmitterDelegate
        self.cGMG5TransmitterDelegate = cGMG5TransmitterDelegate
        phoneWasPaused = phoneCollectionIsPaused
        watchCollectionObserver = NotificationCenter.default.addObserver(forName: DirectWatchSettings.changed, object: nil, queue: .main) { [weak self] _ in
            guard let self else { return }
            let paused = self.phoneCollectionIsPaused
            guard paused != self.phoneWasPaused else { return }
            self.phoneWasPaused = paused
            if paused {
                self.stopScanning()
                self.disconnect()
            } else { self.connect() }
        }
    }
    
    #if DEBUG
    /// for testing , make the function public and call it after having activate a sensor in rootviewcontroller
    ///
    /// amount is rawvalue for testreading, should be number like 150000
    private func temptesting(amount:Double) {
        testAmount = amount
        // schedule test timer on main thread to guarantee a run loop
        DispatchQueue.main.async { [weak self] in
            guard let self = self else { return }
            Timer.scheduledTimer(timeInterval: 60 * 5, target: self, selector: #selector(self.createTestReading), userInfo: nil, repeats: true)
        }
    }
    
    /// for testing, used by temptesting
    @objc private func createTestReading() {
        let testData = GlucoseData(timeStamp: Date(), glucoseLevelRaw: testAmount)
        debuglogging("timestamp testdata = " + testData.timeStamp.description + ", with amount = " + testAmount.description)
        let testDataAsArray = [testData]
        DispatchQueue.main.async { [weak self] in
            guard let self = self else { return }
            var copy = testDataAsArray
            self.cgmTransmitterDelegate?.cgmTransmitterInfoReceived(glucoseData: &copy, transmitterBatteryInfo: nil, sensorAge: nil)
        }
        testAmount = testAmount + 1
    }
#endif // DEBUG – test helpers only  DEBUG
    
    /// scale the rawValue, dependent on transmitter version G5 , G6 --
    /// for G6, there's two possible scaling factors, depending on the firmware version. For G5 there's only one, firmware version independent
    /// - parameters:
    ///     - firmwareVersion : for G6, the scaling factor is firmware dependent. Parameter created optional although it is known at the moment the function is used
    ///     - the value to be scaled
    /// this function can be override in CGMG6Transmitter, which can then return the scalingFactor , firmware dependent
    func scaleRawValue(firmwareVersion: String?, rawValue: Double) -> Double {
        // for G5, the scaling is independent of the firmwareVersion
        // and there's no scaling to do
        if transmitterId.startsWith("4") {
            return rawValue
        }
        
        // so it's G6 (non firefly)
        guard let firmwareVersion = firmwareVersion else { return rawValue }
        
        if firmwareVersion.starts(with: "1.") {
            return rawValue * 34.0
        } else if firmwareVersion.starts(with: "2.") {
            return (rawValue - 1151500000.0) / 110.0
        }
        
        return rawValue
    }
    
    /// to ask transmitter reset
    func reset(requested:Bool) {
        G5ResetRequested = requested
    }
    
    // MARK: - Resource teardown for ARC safety

    override func prepareForRelease() {
        // First clear CoreBluetooth delegates synchronously on main via base class
        super.prepareForRelease()
        // Then synchronously clear characteristic references on main to avoid races
        let tearDown = {
            self.writeControlCharacteristic = nil
            self.receiveAuthenticationCharacteristic = nil
            self.communicationCharacteristic = nil
            self.backfillCharacteristic = nil
        }
        if Thread.isMainThread {
            tearDown()
        } else {
            DispatchQueue.main.sync(execute: tearDown)
        }
    }

    deinit {
        if let watchCollectionObserver { NotificationCenter.default.removeObserver(watchCollectionObserver) }
        // if deinit is called, it means user deletes the transmitter or clicks 'stop scanning' or 'disconnect'.
        UserDefaults.standard.timeStampOfLastBatteryReading = nil
        // Delegate cleanup is performed in prepareForRelease() on the main queue
    }

    // MARK: - BluetoothTransmitter overriden functions

    override func connect() {
        guard !phoneCollectionIsPaused else { return }
        super.connect()
    }

    override func initiatePairing() {
        // assuming that the transmitter is effectively awaiting the pairing, otherwise this obviously won't work
        sendPairingRequest()
    }

    override func centralManager(_ central: CBCentralManager, didDisconnectPeripheral peripheral: CBPeripheral, error: Error?) {
        // Let the base BLE path arm the next connection first. In co-existence
        // background wakes, current glucose is already published as soon as the
        // frame is received, and delaying reconnect bookkeeping here can let iOS
        // suspend before the next BLE connection is requested.
        super.centralManager(central, didDisconnectPeripheral: peripheral, error: error)
        
        if waitingPairingConfirmation {
            // device has requested a pairing request and is now in a status of verifying if pairing was successfull or not, this by doing setNotify to writeCharacteristic. If a disconnect occurs now, it means pairing has failed (probably because user didn't approve it
            waitingPairingConfirmation = false
            
            // inform delegate
            DispatchQueue.main.async { [weak self] in
                self?.bluetoothTransmitterDelegate?.pairingFailed()
            }
        }

        sendGlucoseDataToDelegate()

        // setting characteristics to nil, they will be reinitialized at next connect
        writeControlCharacteristic = nil
        receiveAuthenticationCharacteristic = nil
        communicationCharacteristic = nil
        backfillCharacteristic = nil
        
    }

    /// Co-existence reconnects after the LoopKit-style 2 second delay.
    override func reconnectAfterDisconnect(_ central: CBCentralManager) {
        guard !phoneCollectionIsPaused else { return }
        if useOtherApp {
            // Stay inside the CoreBluetooth wake while delaying, then issue
            // the reconnect directly on bt.central. Calling connect() here
            // only enqueues the real CoreBluetooth command, which can be lost
            // if iOS suspends us as soon as the disconnect callback returns.
            Thread.sleep(forTimeInterval: 2.0)
            super.reconnectAfterDisconnect(central)
            return
        }

        super.reconnectAfterDisconnect(central)
    }

    /// Passive sessions must reach service discovery quickly. This matches the
    /// timed setup step LoopKit applies around service discovery.
    override func shouldTimeoutStalledConnectionSetup() -> Bool {
        useOtherApp
    }

    /// A brand-new co-existence connection does not yet have the exact Core Bluetooth identifier
    /// that normal G6 reconnects use. Duplicate advertisements keep the initial scan informed while
    /// the primary app establishes the shared system connection. Primary mode and every already
    /// bound G6 continue using the normal de-duplicated scan.
    override func scanOptions() -> [String: Any]? {
        useOtherApp && deviceAddress == nil
            ? [CBCentralManagerScanOptionAllowDuplicatesKey: true]
            : nil
    }

    /// Co-existence must subscribe during the current Bluetooth callback so it does not miss
    /// the short authentication and control notification windows opened by the primary app.
    override func shouldSetNotifyValueInline() -> Bool {
        useOtherApp
    }

    /// Failed passive connects restart scanning with the same delayed policy as
    /// passive disconnects. Active mode keeps the generic failure handling.
    override func centralManager(_ central: CBCentralManager, didFailToConnect peripheral: CBPeripheral, error: Error?) {
        guard !phoneCollectionIsPaused else { return }
        if useOtherApp {
            cancelConnectionTimer()

            if let error = error {
                trace("in didFailToConnect, coexistence failed to connect with error: %{public}@, will restart scan after passive-mode delay", log: log, category: ConstantsLog.categoryCGMG5, type: .error, error.localizedDescription)
            } else {
                trace("in didFailToConnect, coexistence failed to connect, will restart scan after passive-mode delay", log: log, category: ConstantsLog.categoryCGMG5, type: .error)
            }

            Thread.sleep(forTimeInterval: 2.0)
            stopConnectAndRestartScanning(forgetDeviceOnTimeout: false)
            return
        }

        super.centralManager(central, didFailToConnect: peripheral, error: error)
    }

    override func peripheral(_ peripheral: CBPeripheral, didUpdateNotificationStateFor characteristic: CBCharacteristic, error: Error?) {
        guard !phoneCollectionIsPaused else { return }
        super.peripheral(peripheral, didUpdateNotificationStateFor: characteristic, error: error)
        
        // get characteristic description and trace
        var characteristicDescription = characteristic.uuid.uuidString
        if let characteristic = CBUUID_Characteristic_UUID(rawValue: characteristic.uuid.uuidString) { characteristicDescription = characteristic.description}
        trace("in peripheralDidUpdateNotificationStateFor. characteristic = %{public}@", log: log, category: ConstantsLog.categoryCGMG5, type: .debug, characteristicDescription)
        
        if let error = error {
            trace("in didUpdateNotificationStateFor characteristic, error: %{public}@", log: log, category: ConstantsLog.categoryCGMG5, type: .error , error.localizedDescription)
        }

        if let characteristicValue = CBUUID_Characteristic_UUID(rawValue: characteristic.uuid.uuidString) {
            trace("in didUpdateNotificationStateFor characteristic, characteristic : %{public}@", log: log, category: ConstantsLog.categoryCGMG5, type: .debug, characteristicValue.description)
            
            switch characteristicValue {
            case .CBUUID_Receive_Authentication:
                // Passive co-existence observes authentication but does not
                // drive the active Dexcom command flow.
                if useOtherApp {
                    // Service discovery is not enough to consider passive setup
                    // complete. Keep the setup timeout alive until CoreBluetooth
                    // confirms the authentication notification subscription.
                    if characteristic.isNotifying {
                        cancelConnectionSetupTimeout()
                    }
                    return
                }
                sendAuthRequestTxMessage()
                break
                
            case .CBUUID_Backfill:
                // Store the real notify state from CoreBluetooth. Do not assume
                // success immediately after calling setNotifyValue().
                if useOtherApp {
                    backfillNotifyConfigured = characteristic.isNotifying
                    return
                }
                // ensure we stay subscribed to Backfill. Retry once if needed
                if !characteristic.isNotifying { setNotifyValue(true, for: characteristic) } // keep notify on
                break

            case .CBUUID_Write_Control:
                // Store the real notify state from CoreBluetooth. Do not assume
                // success immediately after calling setNotifyValue().
                if useOtherApp {
                    writeControlNotifyConfigured = characteristic.isNotifying
                    return
                }
                // ensure we stay subscribed to Write_Control. Retry once if needed
                if !characteristic.isNotifying { setNotifyValue(true, for: characteristic) } // keep notify on
                
                if (G5ResetRequested) {
                    // send ResetTxMessage
                    sendG5Reset()
                    
                    //reset G5ResetRequested to false
                    G5ResetRequested = false
                } else {
                    // is webOOPEnabled ?
                    // if no treat it as a G5, with own calibration
                    if !useFireFlyFlow() {
                        // send SensorTxMessage to transmitter
                        getSensorData()
                        return
                    }
                    
                    // webOOPEnabled, continue with the firefly message flow
                    fireflyMessageFlow()
                }
                break
                
            case .CBUUID_Communication:
                break
            }
        } else {
            trace("in didUpdateNotificationStateFor characteristic, characteristicValue is nil", log: log, category: ConstantsLog.categoryCGMG5, type: .error)
        }
    }
    
    override func peripheral(_ peripheral: CBPeripheral, didUpdateValueFor characteristic: CBCharacteristic, error: Error?) {
        guard !phoneCollectionIsPaused else { return }
        super.peripheral(peripheral, didUpdateValueFor: characteristic, error: error)
        
        guard let characteristic_UUID = CBUUID_Characteristic_UUID(rawValue: characteristic.uuid.uuidString) else {
            trace("in didUpdateValueFor characteristic, unknown characteristic received with uuid = %{public}@", log: log, category: ConstantsLog.categoryCGMG5, type: .error, characteristic.uuid.uuidString)
            return
        }
        
        trace("in didUpdateValueFor characteristic, uuid = %{public}@", log: log, category: ConstantsLog.categoryCGMG5, type: .debug, characteristic_UUID.description)
        
        if let error = error {
            trace("in didUpdateValueFor characteristic, error: %{public}@", log: log, category: ConstantsLog.categoryCGMG5, type: .error , error.localizedDescription)
        }
        
        switch characteristic_UUID {
        case .CBUUID_Backfill:
            trace("in didUpdateValueFor characteristic, storing received value on backFillStream", log: log, category: ConstantsLog.categoryCGMG5, type: .info, characteristic_UUID.description)
            
            // unwrap characteristic value
            guard let value = characteristic.value else {return}
            
            // push value to backFillStream
            backFillStream.push(value)
            
        default:
            if let value = characteristic.value {
                //check type of message and process according to type
                if let firstByte = value.first {
                    if let opCode = DexcomTransmitterOpCode(rawValue: firstByte) {
                        trace("in didUpdateValueFor characteristic, opcode = %{public}@", log: log, category: ConstantsLog.categoryCGMG5, type: .info, opCode.description)
                        
                        switch opCode {
                        case .authChallengeRx:
                            if let authChallengeRxMessage = AuthChallengeRxMessage(data: value) {
                                if useOtherApp {
                                    // Match LoopKit passive mode: only observe sessions that the Dexcom app has
                                    // already authenticated, then subscribe to control notifications. Do not bond,
                                    // answer auth, or subscribe to backfill from the authentication callback.
                                    guard authChallengeRxMessage.paired, authChallengeRxMessage.authenticated else {
                                        trace("in didUpdateValueFor characteristic, authChallengeRx, coexistence mode ignoring non-authenticated auth response", log: log, category: ConstantsLog.categoryCGMG5, type: .debug)
                                        return
                                    }

                                    if let writeControlCharacteristic = writeControlCharacteristic, !writeControlNotifyConfigured {
                                        trace("in didUpdateValueFor characteristic, authChallengeRx, coexistence mode authenticated session observed, will set notifyValue for writeControlCharacteristic to true", log: log, category: ConstantsLog.categoryCGMG5, type: .debug)
                                        setNotifyValue(true, for: writeControlCharacteristic)
                                    } else if writeControlCharacteristic == nil {
                                        trace("in didUpdateValueFor characteristic, authChallengeRx, coexistence mode writeControlCharacteristic is nil, can not set notifyValue", log: log, category: ConstantsLog.categoryCGMG5, type: .debug)
                                    }
                                    return
                                }

                                // if not paired, then send message to delegate
                                if !authChallengeRxMessage.paired {
                                    trace("in didUpdateValueFor characteristic, authChallengeRx, transmitter needs pairing, calling sendKeepAliveMessage", log: log, category: ConstantsLog.categoryCGMG5, type: .info)
                                    // will send keep alive message
                                    sendKeepAliveMessage()
                                    // delegate needs to be informed that pairing is needed
                                    DispatchQueue.main.async { [weak self] in
                                        guard let self = self else { return }
                                        self.bluetoothTransmitterDelegate?.transmitterNeedsPairing(bluetoothTransmitter: self)
                                    }
                                } else {
                                    // Configure required notifies once per connection (no abbreviations)
                                    if let writeControlCharacteristic = writeControlCharacteristic, !writeControlNotifyConfigured {
                                        trace("in didUpdateValueFor characteristic, authChallengeRx, will set notifyValue for writeControlCharacteristic to true", log: log, category: ConstantsLog.categoryCGMG5, type: .debug)
                                        setNotifyValue(true, for: writeControlCharacteristic)
                                        writeControlNotifyConfigured = true
                                    } else if writeControlCharacteristic == nil {
                                        trace("in didUpdateValueFor characteristic, authChallengeRx, writeControlCharacteristic is nil, can not set notifyValue", log: log, category: ConstantsLog.categoryCGMG5, type: .debug)
                                    }

                                    if useFireFlyFlow() {
                                        if let backfillCharacteristic = backfillCharacteristic, !backfillNotifyConfigured {
                                            trace("in didUpdateValueFor characteristic, authChallengeRx, will set notifyValue for backfillCharacteristic to true", log: log, category: ConstantsLog.categoryCGMG5, type: .debug)
                                            setNotifyValue(true, for: backfillCharacteristic)
                                            backfillNotifyConfigured = true
                                        } else if backfillCharacteristic == nil {
                                            // expected in non-Firefly or when discovery has not yet delivered it
                                            trace("in didUpdateValueFor characteristic, authChallengeRx, backfillCharacteristic is nil, can not set notifyValue", log: log, category: ConstantsLog.categoryCGMG5, type: .debug)
                                        }
                                    }
                                }
                            } else {
                                trace("in didUpdateValueFor characteristic, authChallengeRx, failed to create authChallengeRxMessage", log: log, category: ConstantsLog.categoryCGMG5, type: .info)
                            }
                            
                        case .authRequestRx:
                            // In coexistence, do not participate in the authentication handshake. Remain passive so the transmitter drops us quickly.
                            if useOtherApp {
                                trace("in didUpdateValueFor characteristic, authRequestRx, coexistence mode, remaining passive (no AuthChallengeTx).", log: log, category: ConstantsLog.categoryCGMG5, type: .debug)
                                return
                            }
                            
                            if authChallengeTxSent {
                                trace("in didUpdateValueFor characteristic, authRequestRx, primary mode authChallengeTx already sent, ignoring duplicate", log: log, category: ConstantsLog.categoryCGMG5, type: .debug)
                                return
                            }
                            
                            if let authRequestRxMessage = AuthRequestRxMessage(data: value), let receiveAuthenticationCharacteristic = receiveAuthenticationCharacteristic {
                                guard let challengeHash = CGMG5Transmitter.computeHash(transmitterId, of: authRequestRxMessage.challenge) else {
                                    trace("in didUpdateValueFor characteristic, authRequestRx, failed to calculate challengeHash, no further processing", log: log, category: ConstantsLog.categoryCGMG5, type: .error)
                                    return
                                }
                                
                                let authChallengeTxMessage = AuthChallengeTxMessage(challengeHash: challengeHash)
                                
                                trace("in didUpdateValueFor characteristic, authRequestRx, sending authChallengeTxMessage with data %{public}@", log: log, category: ConstantsLog.categoryCGMG5, type: .info, authChallengeTxMessage.data.hexEncodedString())
                                
                                _ = writeDataToPeripheral(data: authChallengeTxMessage.data, characteristicToWriteTo: receiveAuthenticationCharacteristic, type: .withResponse)
                                
                                // Mark that the AuthChallengeTx was sent to avoid duplicate sends within the same connection session.
                                authChallengeTxSent = true
                            } else {
                                trace("in didUpdateValueFor characteristic, authRequestRx, writeControlCharacteristic is nil or authRequestRxMessage is nil", log: log, category: ConstantsLog.categoryCGMG5, type: .error)
                            }
                            
                        case .sensorDataRx:
                            // Passive co-existence should not process active-mode
                            // sensor responses or complete pairing flows.
                            if useOtherApp {
                                trace("in didUpdateValueFor characteristic, sensorDataRx, coexistence mode ignoring active-mode sensor data response", log: log, category: ConstantsLog.categoryCGMG5, type: .debug)
                                return
                            }

                            // if this is the first sensorDataRx after a successful pairing, then inform delegate that pairing is finished
                            if waitingPairingConfirmation {
                                waitingPairingConfirmation = false
                                DispatchQueue.main.async { [weak self] in
                                    self?.bluetoothTransmitterDelegate?.successfullyPaired()
                                }
                            }
                            
                            if let sensorDataRxMessage = SensorDataRxMessage(data: value) {
                                // should we request firmware or battery level
                                if !requestFirmware {
                                    // request battery level now, next time request firmware
                                    requestFirmware = true
                                    
                                    // transmitterversion was already received, let's see if we need to get the batterystatus
                                    // and if not, then disconnect
                                    if !batteryStatusRequested() {
                                        disconnect()
                                    }
                                } else {
                                    // request firmware now, next time request battery level
                                    requestFirmware = false
                                    
                                    if firmware == nil {
                                        sendTransmitterVersionTxMessage()
                                    }
                                }
                                
                                if Date() < Date(timeInterval: ConstantsDexcomG5.minimumTimeBetweenTwoReadings, since: timeStampOfLastG5Reading) {
                                    // should probably never come here because this check is already done at connection time
                                    trace("in didUpdateValueFor characteristic, sensorDataRx, last reading was less than %{public}@ minutes ago, ignoring", log: log, category: ConstantsLog.categoryCGMG5, type: .info, ConstantsDexcomG5.minimumTimeBetweenTwoReadings.minutes.description)
                                } else {
                                    // check if rawValue equals 2096896, this indicates low battery, error message needs to be shown in that case
                                    if sensorDataRxMessage.unfiltered == 2096896.0 {
                                        trace("in didUpdateValueFor characteristic, sensorDataRx, received unfiltered value 2096896.0, which is caused by low battery. Creating error message", log: log, category: ConstantsLog.categoryCGMG5, type: .info)
                                        
                                        DispatchQueue.main.async { [weak self] in
                                            self?.cgmTransmitterDelegate?.sensorHealthEventOccurred(
                                                .terminal(source: .dexcom, reason: .dexcomTransmitterBatteryFailure)
                                            )
                                        }
                                    } else {
                                        timeStampOfLastG5Reading = Date()
                                        
                                        let glucoseData = GlucoseData(timeStamp: sensorDataRxMessage.timestamp, glucoseLevelRaw: scaleRawValue(firmwareVersion: firmware, rawValue: sensorDataRxMessage.unfiltered))
                                        
                                        let glucoseDataArray = [glucoseData]
                                        
                                        DispatchQueue.main.async { [weak self] in
                                            guard let self = self else { return }
                                            var copy = glucoseDataArray
                                            self.cgmTransmitterDelegate?.cgmTransmitterInfoReceived(glucoseData: &copy, transmitterBatteryInfo: nil, sensorAge: nil)
                                        }
                                    }
                                }
                            } else {
                                trace("in didUpdateValueFor characteristic, sensorDataRx, sensorDataRxMessage is nil", log: log, category: ConstantsLog.categoryCGMG5, type: .error)
                            }
                            
                        case .resetRx:
                            processResetRxMessage(value: value)
                            
                        case .batteryStatusRx:
                            processBatteryStatusRxMessage(value: value)
                            // if firefly continue with the firefly message flow
                            if !useOtherApp && useFireFlyFlow() { fireflyMessageFlow() }
                            
                        case .transmitterVersionRx:
                            processTransmitterVersionRxMessage(value: value)
                            // if firefly continue with the firefly message flow
                            if !useOtherApp && useFireFlyFlow() { fireflyMessageFlow() }

                        case .keepAliveRx:
                            // seems no processing is necessary, now the user should get a pairing requeset
                            break
                            
                        case .pairRequestRx:
                            // The primary app owns pairing in co-existence mode.
                            // xDrip should not respond to this active-mode path.
                            if useOtherApp {
                                trace("in didUpdateValueFor characteristic, pairRequestRx, coexistence mode ignoring active pairing response", log: log, category: ConstantsLog.categoryCGMG5, type: .debug)
                                return
                            }

                            // don't know if the user accepted the pairing request or not, we can only know by trying to subscribe to writeControlCharacteristic - if the device is paired, we'll receive a sensorDataRx message, if not paired, then a disconnect will happen
                            
                            // set status to waitingForPairingConfirmation
                            waitingPairingConfirmation = true
                            
                            // setNotifyValue
                            if let writeControlCharacteristic = writeControlCharacteristic {
                                setNotifyValue(true, for: writeControlCharacteristic)
                            } else {
                                trace("in didUpdateValueFor characteristic, pairRequestRx, writeControlCharacteristic is nil, can not set notifyValue", log: log, category: ConstantsLog.categoryCGMG5, type: .error)
                            }
                            
                        case .transmitterTimeRx:
                            processTransmitterTimeRxMessage(value: value)
                            // if firefly continue with the firefly message flow
                            if !useOtherApp && useFireFlyFlow() { fireflyMessageFlow() }
                            
                        case .glucoseBackfillRx:
                            processGlucoseBackfillRxMessage(value: value)
                            // if firefly continue with the firefly message flow
                            if useOtherApp {
                                trace("in didUpdateValueFor characteristic, glucoseBackfillRx, coexistence mode will flush observed backfill on disconnect", log: log, category: ConstantsLog.categoryCGMG5, type: .debug)
                            } else if useFireFlyFlow() {
                                fireflyMessageFlow()
                            }

                        case .glucoseRx:
                            processGlucoseDataRxMessage(value: value)
                            if useOtherApp,
                               let backfillCharacteristic = backfillCharacteristic,
                               !backfillNotifyConfigured {
                                // LoopKit passive mode subscribes to backfill only after an
                                // observed glucose control response.
                                trace("in didUpdateValueFor characteristic, glucoseRx, coexistence mode will set notifyValue for backfillCharacteristic to true", log: log, category: ConstantsLog.categoryCGMG5, type: .debug)
                                setNotifyValue(true, for: backfillCharacteristic)
                            }
                            requestCoexistenceVersionIfNeeded(after: value)
                            // if firefly continue with the firefly message flow
                            if !useOtherApp && useFireFlyFlow() { fireflyMessageFlow() }
                            
                        case .glucoseG6Rx:
                            // received when relying on official Dexcom app, ie in mode useOtherApp = true
                            processGlucoseG6DataRxMessage(value: value)
                            if useOtherApp,
                               let backfillCharacteristic = backfillCharacteristic,
                               !backfillNotifyConfigured {
                                // LoopKit passive mode subscribes to backfill only after an
                                // observed glucose control response.
                                trace("in didUpdateValueFor characteristic, glucoseG6Rx, coexistence mode will set notifyValue for backfillCharacteristic to true", log: log, category: ConstantsLog.categoryCGMG5, type: .debug)
                                setNotifyValue(true, for: backfillCharacteristic)
                            }
                            requestCoexistenceVersionIfNeeded(after: value)
                            // if firefly continue with the firefly message flow
                            if !useOtherApp && useFireFlyFlow() { fireflyMessageFlow() }
                            
                        case .calibrateGlucoseRx:
                            processCalibrateGlucoseRxMessage(value: value)
                            // if firefly continue with the firefly message flow
                            if !useOtherApp && useFireFlyFlow() { fireflyMessageFlow() }
                            
                        case .sessionStopRx:
                            processSessionStopRxMessage(value: value)
                            // if firefly continue with the firefly message flow
                            if !useOtherApp && useFireFlyFlow() { fireflyMessageFlow() }

                        case .sessionStartRx:
                            processSessionStartRxMessage(value: value)
                            // if firefly continue with the firefly message flow
                            if !useOtherApp && useFireFlyFlow() { fireflyMessageFlow() }
                            
                        default:
                            trace("in didUpdateValueFor characteristic, unknown opcode received ", log: log, category: ConstantsLog.categoryCGMG5, type: .debug)
                            break
                        }
                    } else {
                        trace("in didUpdateValueFor characteristic, value doesn't start with a known opcode = %{public}d", log: log, category: ConstantsLog.categoryCGMG5, type: .error, Int(firstByte))
                    }
                } else {
                    trace("in didUpdateValueFor characteristic, value is empty (no first byte)", log: log, category: ConstantsLog.categoryCGMG5, type: .error)
                }
            }
            break
        }
    }
    
    override func centralManager(_ central: CBCentralManager, didDiscover peripheral: CBPeripheral, advertisementData: [String : Any], rssi RSSI: NSNumber) {
        guard !phoneCollectionIsPaused else { return }
        if useOtherApp {
            // A normal co-existence reconnect uses the exact Core Bluetooth address that was saved
            // after the first successful connection. The superclass enforces that address match and
            // ignores every other peripheral advertising the same Dexcom service.
            //
            // Initial co-existence onboarding is different because an address cannot exist until a
            // peripheral has been found for the first time. In this case the superclass uses the
            // expected Dexcom name derived from the entered transmitter ID. This gives us the same
            // precise first-device selection used by primary mode without starting primary
            // authentication. stopScanAndconnect stores the selected address before didConnect, so
            // the strict address check in didConnect remains effective from that point onwards.
            if deviceAddress == nil {
                trace("in didDiscover peripheral, initial co-existence connection has no bound device address, will evaluate the result against the entered transmitter ID", log: log, category: ConstantsLog.categoryCGMG5, type: .info)

                // The advertisement can arrive just before the primary app completes its connection.
                // Ask Core Bluetooth whether that shared connection is now available before opening
                // another connection ourselves. The strict lookup only accepts the Bluetooth name
                // derived from the entered transmitter ID.
                if retrieveConnectedPeripheral(withServiceUUIDs: [CBUUID(string: CBUUID_Service_G5)], allowFallback: false) {
                    trace("in didDiscover peripheral, initial co-existence attached to the expected system connection", log: log, category: ConstantsLog.categoryCGMG5, type: .info)
                    return
                }
            }

            super.centralManager(central, didDiscover: peripheral, advertisementData: advertisementData, rssi: RSSI)
            return
        }

        if Date() < Date(timeInterval: ConstantsDexcomG5.minimumTimeBetweenTwoReadings, since: timeStampOfLastG5Reading) {
            // will probably never come here because reconnect doesn't happen with scanning, hence diddiscover will never be called except the very first time that an app tries to connect to a G5
            trace("in didDiscover peripheral, but last reading was less than %{public}@ minutes ago, will ignore", log: log, category: ConstantsLog.categoryCGMG5, type: .info, ConstantsDexcomG5.minimumTimeBetweenTwoReadings.minutes.description)
        } else {
            super.centralManager(central, didDiscover: peripheral, advertisementData: advertisementData, rssi: RSSI)
        }
    }

    override func centralManagerDidUpdateState(_ central: CBCentralManager) {
        guard !phoneCollectionIsPaused else { return }
        // Let the common Bluetooth state handler update the UI and reconnect a previously bound
        // peripheral before we handle the special case where initial co-existence onboarding does
        // not yet have a saved Core Bluetooth identifier.
        super.centralManagerDidUpdateState(central)

        // Direct initial co-existence is different from the historic G6 flow. Previously the app
        // first connected in primary mode, which saved the exact Core Bluetooth identifier before
        // the user could change to co-existence. A new co-existence connection only has the entered
        // transmitter ID and its derived Dexcom name.
        //
        // The primary app may already have established the shared system connection before our
        // central manager becomes ready. Check for that connection once before normal scanning
        // continues. Duplicate scan results provide the later checks while onboarding remains open.
        if useOtherApp, deviceAddress == nil, central.state == .poweredOn {
            let serviceUUID = CBUUID(string: CBUUID_Service_G5)

            // The fallback is deliberately disabled because another nearby G5 or G6 may expose the
            // same service. Only the Bluetooth name derived from the entered transmitter ID is safe.
            if retrieveConnectedPeripheral(withServiceUUIDs: [serviceUUID], allowFallback: false) {
                trace("in centralManagerDidUpdateState, initial co-existence attached to the existing system connection", log: log, category: ConstantsLog.categoryCGMG5, type: .info)
            }
        }
    }

    override func centralManager(_ central: CBCentralManager, didConnect peripheral: CBPeripheral) {
        guard !phoneCollectionIsPaused else {
            central.cancelPeripheralConnection(peripheral)
            return
        }
        if useOtherApp {
            // Protect CoreBluetooth restoration/retrieve paths too: a restored
            // peripheral must still be the exact bound UUID for this CGM.
            guard let deviceAddress = deviceAddress, peripheral.identifier.uuidString == deviceAddress else {
                trace("in didConnect, co-existence rejecting peripheral %{public}@ because it does not match the bound device address", log: log, category: ConstantsLog.categoryCGMG5, type: .error, peripheral.name ?? "'unknown'")
                cancelConnectionTimer()
                disconnect()
                _ = startScanning()
                return
            }
        }

        // calling super.didConnect here to keep base setup (service discovery, timers, etc.)
        
        // No predictive/quiet-window gating: keep it simple and reliable.
        super.centralManager(central, didConnect: peripheral)
        
        timeStampLastConnection = Date()

        // to be sure waitingPairingConfirmation is reset to false
        waitingPairingConfirmation = false
        
        // reset per-connection guards
        writeControlNotifyConfigured = false
        backfillNotifyConfigured = false
        authRequestTxSent = false
        authChallengeTxSent = false
    }

    /// Passive co-existence discovers only the characteristics needed to observe
    /// authentication and backfill. Active mode uses the normal full discovery.
    override func peripheral(_ peripheral: CBPeripheral, didDiscoverServices error: Error?) {
        guard useOtherApp else {
            super.peripheral(peripheral, didDiscoverServices: error)
            return
        }

        if let error = error {
            trace("in didDiscoverServices, co-existence error: %{public}@", log: log, category: ConstantsLog.categoryCGMG5, type: .error, error.localizedDescription)
        }

        guard let services = peripheral.services else {
            disconnect()
            return
        }

        let dexcomCharacteristics = [
            CBUUID(string: CBUUID_Characteristic_UUID.CBUUID_Communication.rawValue),
            CBUUID(string: CBUUID_Characteristic_UUID.CBUUID_Receive_Authentication.rawValue),
            CBUUID(string: CBUUID_Characteristic_UUID.CBUUID_Write_Control.rawValue),
            CBUUID(string: CBUUID_Characteristic_UUID.CBUUID_Backfill.rawValue)
        ]

        for service in services where service.uuid == CBUUID(string: CBUUID_Service_G5) {
            trace("in didDiscoverServices, co-existence will discover exact Dexcom characteristics for service %{public}@", log: log, category: ConstantsLog.categoryCGMG5, type: .debug, service.uuid.uuidString)
            peripheral.discoverCharacteristics(dexcomCharacteristics, for: service)
        }
    }
    
    override func peripheral(_ peripheral: CBPeripheral, didDiscoverCharacteristicsFor service: CBService, error: Error?) {
        // log error if any
        if let error = error {
            trace("in didDiscoverCharacteristicsFor, error: %{public}@", log: log, category: ConstantsLog.categoryCGMG5, type: .error , error.localizedDescription)
        }

        if let characteristics = service.characteristics {
            
            for characteristic in characteristics {
                
                if let characteristicValue = CBUUID_Characteristic_UUID(rawValue: characteristic.uuid.uuidString) {

                    trace("in didDiscoverCharacteristicsFor, characteristic : %{public}@", log: log, category: ConstantsLog.categoryCGMG5, type: .debug, characteristicValue.description)
                    
                    switch characteristicValue {
                    case .CBUUID_Backfill:
                        backfillCharacteristic = characteristic
                        
                    case .CBUUID_Write_Control:
                        writeControlCharacteristic = characteristic
                        
                    case .CBUUID_Communication:
                        communicationCharacteristic = characteristic
                        
                    case .CBUUID_Receive_Authentication:
                        
                        receiveAuthenticationCharacteristic = characteristic
                        
                        trace("in didDiscoverCharacteristicsFor, calling setNotifyValue true for characteristic %{public}@", log: log, category: ConstantsLog.categoryCGMG5, type: .debug, CBUUID_Characteristic_UUID.CBUUID_Receive_Authentication.description)
                        
                        setNotifyValue(true, for: characteristic)
                        
                    }
                } else {
                    trace("in didDiscoverCharacteristicsFor, characteristic UUID unknown : %{public}@", log: log, category: ConstantsLog.categoryCGMG5, type: .debug, characteristic.uuid.uuidString)
                }
            }
        } else {
            trace("in didDiscoverCharacteristicsFor, characteristics is nil. There must be some error.", log: log, category: ConstantsLog.categoryCGMG5, type: .error)
        }
    }
    
    func peripheral(_ peripheral: CBPeripheral, didModifyServices invalidatedServices: [CBService]) {
        // if our Dexcom service was invalidated, clear cached characteristics and rediscover
        let serviceUUID = CBUUID(string: CBUUID_Service_G5)
        if invalidatedServices.contains(where: { $0.uuid == serviceUUID }) {
            trace("in didModifyServices, Dexcom service invalidated, clearing characteristic handles and rediscovering", log: log, category: ConstantsLog.categoryCGMG5, type: .info)
            writeControlCharacteristic = nil
            receiveAuthenticationCharacteristic = nil
            communicationCharacteristic = nil
            backfillCharacteristic = nil
            peripheral.discoverServices([serviceUUID]) // re-discover our service
        }
    }
    
    /// overrides writeDataToPeripheral and checks if useOtherApp is true and if so, data is not written to characteristic
    override func writeDataToPeripheral(data: Data, characteristicToWriteTo: CBCharacteristic, type: CBCharacteristicWriteType) -> Bool {
        if !useOtherApp {
            return super.writeDataToPeripheral(data: data, characteristicToWriteTo: characteristicToWriteTo, type: type)
        } else {
            trace("in writeDataToPeripheral, useOtherApp - data not written to characteristic", log: log, category: ConstantsLog.categoryCGMG5, type: .info)
            return true
        }
    }

    // MARK: - CGMTransmitter protocol functions
    
    func setWebOOPEnabled(enabled: Bool) {
        if webOOPEnabled != enabled {
            webOOPEnabled = enabled
            
            trace("in setWebOOPEnabled, new value for webOOPEnabled = %{public}@", log: log, category: ConstantsLog.categoryCGMG5, type: .info, webOOPEnabled.description)
            
            // reset sensor start date, because changing webOOPEnabled value stops the sensor
            sensorStartDate = nil
            
            // as sensor is stopped, also set sensorStatus to nil
            DispatchQueue.main.async { [weak self] in
                guard let self = self else { return }
                self.cGMG5TransmitterDelegate?.received(sensorStatus: nil, cGMG5Transmitter: self)
            }
        }
    }
    
    func isWebOOPEnabled() -> Bool {
        return webOOPEnabled
    }
    
    func cgmTransmitterType() -> CGMTransmitterType {
        return .dexcom
    }
    
    // if using an Anubis transmitter and the user has chosen to override the max days, we can return this value
    // if not, return the standard maxSensorAgeInDays
    func maxSensorAgeInDays() -> Double? {
        if isAnubis, let activeSensorMaxSensorAgeInDaysOverridenAnubis = UserDefaults.standard.activeSensorMaxSensorAgeInDaysOverridenAnubis, activeSensorMaxSensorAgeInDaysOverridenAnubis > 0 {
            return activeSensorMaxSensorAgeInDaysOverridenAnubis
        } else {
            return ConstantsDexcomG5.maxSensorAgeInDays
        }
    }
    
    func overruleIsWebOOPEnabled() -> Bool {
        // dexcom transmitters can be calibrated, even if dexcom algorithm is used
        // that only applies if webOOPEnabled
        // if not webOOPEnabled, then this transmitter is working in raw mode, no overrule required
        if webOOPEnabled {
            return true
        } else {
            return false
        }
    }
    
    func nonWebOOPAllowed() -> Bool {
        return !transmitterId.isFireFly()
    }
    
    func startSensor(sensorCode: String?, startDate: Date) {
        // assign sensorStartToSendToTransmitter to nil, because a new sensor start command must be sent
        sensorStartToSendToTransmitter = nil
        
        guard startDate != sensorStartDate else {
            trace("in startSensor, but startDate is equal to already known sensorStartDate, so it looks as if a startSensor is done for a sensor that is already started. No further processing", log: log, category: ConstantsLog.categoryCGMG5, type: .info)
            return
        }
        
        guard let dexcomCalibrationParameters = DexcomCalibrationParameters(sensorCode: sensorCode) else {
            trace("in startSensor, failed to create dexcomCalibrationParameters for sensorcode %{public}@", log: log, category: ConstantsLog.categoryCGMG5, type: .info, (sensorCode == nil ? "nil" : sensorCode!))
            return
        }
        
        trace("in startSensor, storing sensor start  info, will be sent to transmitter at next connect", log: log, category: ConstantsLog.categoryCGMG5, type: .info)
        
        // assign sensorStartToSendToTransmitter
        sensorStartToSendToTransmitter = (startDate, dexcomCalibrationParameters)
    }

    func stopSensor(stopDate: Date) {
        // if there's no sensorStartDate known, then don't send any stopSensor command to the transmitter
        if sensorStartDate == nil {
            trace("in stopSensor, sensorStartDate is nil, no further processing", log: log, category: ConstantsLog.categoryCGMG5, type: .info)
            return
        }
        
        guard let transmitterStartDate = transmitterStartDate else {
            trace("in stopsensor, but transmitterStartDate is  nil, no further processing", log: log, category: ConstantsLog.categoryCGMG5, type: .info)
            return
        }

        trace("in stopsensor, storing sensor stop  info, will be sent to transmitter at next connect", log: log, category: ConstantsLog.categoryCGMG5, type: .info)
        
        dexcomSessionStopTxMessageToSendToTransmitter = DexcomSessionStopTxMessage(stopDate: stopDate, transmitterStartDate: transmitterStartDate)
        
        // set it to nil
        calibrationToSendToTransmitter = nil
            
        trace("in stopsensor, setting calibrationToSendToTransmitter to nil", log: log, category: ConstantsLog.categoryCGMG5, type: .info)
    }

    func calibrate(calibration: Calibration) {
        // - if calibration is valid, then it assigns calibrationToSendToTransmitter to calibration, will be picked up when transmitter connects , and if it's within an hour
        // - the function does not immediately send the calibration to the transmitter, this will happen only if connected, after successful authentication
        
        // set calibrationToSendToTransmitter to nil, because a new calibration needs to be sent
        calibrationToSendToTransmitter = nil
        
        let pendingCalibration = PendingTransmitterCalibration(calibration: calibration)

        if calibrationIsValid(calibration: pendingCalibration) {
            calibrationToSendToTransmitter = pendingCalibration
            
            trace("in calibrate., new calibration stored, value = %{public}@, timestamp = %{public}@ ", log: log, category: ConstantsLog.categoryCGMG5, type: .info, calibration.bg.description, calibration.timeStamp.toStringForTrace(timeStyle: .long, dateStyle: .none))
        }
    }
    
    func needsSensorStartCode() -> Bool {
        return transmitterId.isFireFly()
    }
    
    func needsSensorStartTime() -> Bool {
        return !transmitterId.isFireFly()
    }
    
    func shouldWarnOnLargeCalibrationStep() -> Bool {
        // G5 and G6 share this transmitter class. The large-step warning is only
        // meant for the G6/ONE path for now, which we already identify as firefly.
        return transmitterId.isFireFly()
    }

    func getCBUUID_Service() -> String {
        return CBUUID_Service_G5
    }
    
    func getCBUUID_Receive() -> String {
        return CBUUID_Characteristic_UUID.CBUUID_Receive_Authentication.rawValue
    }
    
    func isAnubisG6() -> Bool {
        return isAnubis
    }
    
    // MARK: - private helper functions
    
    /// sends SensorTxMessage to transmitter
    private func getSensorData() {
        if let writeControlCharacteristic = writeControlCharacteristic {
            trace("in getSensorData, sending SensorDataTxMessage", log: log, category: ConstantsLog.categoryCGMG5, type: .debug)
            
            _ = super.writeDataToPeripheral(data: SensorDataTxMessage().data, characteristicToWriteTo: writeControlCharacteristic, type: .withResponse)
        } else {
            trace("in getSensorData, writeControlCharacteristic is nil, not sending SensorDataTxMessage", log: log, category: ConstantsLog.categoryCGMG5, type: .error)
        }
    }
    
    /// sends G5 reset to transmitter
    private func sendG5Reset() {
        let resetTxMessage = ResetTxMessage()
        
        if let writeControlCharacteristic = writeControlCharacteristic {
            trace("in sendG5Reset, sending resetTxMessage with data %{public}@", log: log, category: ConstantsLog.categoryCGMG5, type: .info, resetTxMessage.data.hexEncodedString())

            _ = writeDataToPeripheral(data: resetTxMessage.data, characteristicToWriteTo: writeControlCharacteristic, type: .withResponse)
            
            G5ResetRequested = false
        } else {
            trace("in sendG5Reset, writeControlCharacteristic is nil, not sending G5 reset", log: log, category: ConstantsLog.categoryCGMG5, type: .error)
        }
    }
    
    /// sends transmitterTimeTxMessage to transmitter (also used to request sensor start time, because the response includes both transmitter and sensor start date)
    private func sendTransmitterTimeTxMessage() {
        
        let transmitterTimeTxMessage = DexcomTransmitterTimeTxMessage()
        
        if let writeControlCharacteristic = writeControlCharacteristic {
    
            trace("in sendTransmitterTimeTxMessage, sending transmitterTimeTxMessage with data %{public}@", log: log, category: ConstantsLog.categoryCGMG5, type: .debug, transmitterTimeTxMessage.data.hexEncodedString())

            _ = writeDataToPeripheral(data: transmitterTimeTxMessage.data, characteristicToWriteTo: writeControlCharacteristic, type: .withResponse)
            
        } else {
            
            trace("in sendTransmitterTimeTxMessage, writeControlCharacteristic is nil", log: log, category: ConstantsLog.categoryCGMG5, type: .error)
            
        }
        
    }

    /// sends glucoseTxMessage to transmitter
    private func sendGlucoseTxMessage() {
        
        let glucoseDataTxMessage = DexcomGlucoseDataTxMessage()
        
        if let writeControlCharacteristic = writeControlCharacteristic {
            
            trace("in sendGlucoseTxMessage, sending glucoseDataTxMessage with data %{public}@", log: log, category: ConstantsLog.categoryCGMG5, type: .debug, glucoseDataTxMessage.data.hexEncodedString())
            
            _ = writeDataToPeripheral(data: glucoseDataTxMessage.data, characteristicToWriteTo: writeControlCharacteristic, type: .withResponse)
            
        } else {
            
            trace("in sendGlucoseTxMessage, writeControlCharacteristic is nil", log: log, category: ConstantsLog.categoryCGMG5, type: .error)
            
        }
        
    }
    
    /// sends calibrationTxMessage. Will use super.writeDataToPeripheral, meaning, even if useOtherApp = true, then still it will send the data to the transmitter
    private func sendCalibrationTxMessage(calibration: PendingTransmitterCalibration, transmitterStartDate: Date) {
        
        let calibrationTxMessage = DexcomCalibrationTxMessage(glucose: Int(calibration.bg), timeStamp: calibration.timeStamp, transmitterStartDate: transmitterStartDate)
        
        if let writeControlCharacteristic = writeControlCharacteristic {
            
            trace("in sendCalibrationTxMessage, sending calibrationTxMessage with timestamp %{public}@, value %{public}@", log: log, category: ConstantsLog.categoryCGMG5, type: .info, calibration.timeStamp.toStringForTrace(timeStyle: .long, dateStyle: .long), calibration.bg.description)
            
            _ = super.writeDataToPeripheral(data: calibrationTxMessage.data, characteristicToWriteTo: writeControlCharacteristic, type: .withResponse)
            
            // set sentToTransmitter to true
            calibrationToSendToTransmitter?.sentToTransmitter = true
            updateCalibrationTransmitterStatus(calibration: calibration, sentToTransmitter: true)
            
        } else {
            
            trace("in sendCalibrationTxMessage, writeControlCharacteristic is nil", log: log, category: ConstantsLog.categoryCGMG5, type: .error)
            
        }

    }
    
    private func sendSessionStopTxMessage(dexcomSessionStopTxMessage: DexcomSessionStopTxMessage) {
        
        if let writeControlCharacteristic = writeControlCharacteristic {
            
            trace("in sendSessionStopTxMessage, sending sendSessionStopTxMessage with stopDate %{public}@", log: log, category: ConstantsLog.categoryCGMG5, type: .info, dexcomSessionStopTxMessage.stopDate.toStringForTrace(timeStyle: .long, dateStyle: .long))
            
            _ = super.writeDataToPeripheral(data: dexcomSessionStopTxMessage.data, characteristicToWriteTo: writeControlCharacteristic, type: .withResponse)
            
        } else {
            
            trace("in sendSessionStopTxMessage, writeControlCharacteristic is nil", log: log, category: ConstantsLog.categoryCGMG5, type: .error)
            
        }
        
    }
    
    /// sends startDate and dexcomCalibrationParameters to transmitter. Will use super.writeDataToPeripheral, meaning, even if useOtherApp = true, then still it will send the data to the transmitter
    private func sendSessionStartTxMessage(sensorStartToSendToTransmitter: (startDate: Date, dexcomCalibrationParameters: DexcomCalibrationParameters), transmitterStartDate: Date) {
        
        let sessionStartTxMessage = DexcomSessionStartTxMessage(startDate: sensorStartToSendToTransmitter.startDate, transmitterStartDate: transmitterStartDate, dexcomCalibrationParameters: sensorStartToSendToTransmitter.dexcomCalibrationParameters)
        
        if let writeControlCharacteristic = writeControlCharacteristic {
            
            trace("in sendSessionStartTxMessage, sending sessionStartTxMessage with startDate %{public}@", log: log, category: ConstantsLog.categoryCGMG5, type: .info, sensorStartToSendToTransmitter.startDate.toStringForTrace(timeStyle: .long, dateStyle: .long))
            
            _ = super.writeDataToPeripheral(data: sessionStartTxMessage.data, characteristicToWriteTo: writeControlCharacteristic, type: .withResponse)
            
        } else {
            
            trace("in sendSessionStartTxMessage, writeControlCharacteristic is nil", log: log, category: ConstantsLog.categoryCGMG5, type: .error)
            
        }
        
    }
    
    /// sends backfillTxMessage to transmitter
    private func sendBackfillTxMessage(startTime: Date, endTime: Date, transmitterStartDate: Date) {
        
        if useOtherApp {
            trace("in sendBackfillTxMessage, use other app/coexistence: suppress backfillTx", log:log, category:ConstantsLog.categoryCGMG5, type:.debug)
            return
        }
        
        let backfillTxMessage = DexcomBackfillTxMessage(startTime: startTime, endTime: endTime, transmitterStartDate: transmitterStartDate)
        
        if let writeControlCharacteristic = writeControlCharacteristic {
            
            trace("in sendBackfillTxMessage, sending backfillTxMessage with startTime %{public}@, endTime %{public}@, data %{public}@", log: log, category: ConstantsLog.categoryCGMG5, type: .info, startTime.toStringForTrace(timeStyle: .long, dateStyle: .none), endTime.toStringForTrace(timeStyle: .long, dateStyle: .none), backfillTxMessage.data.hexEncodedString())
            
            _ = super.writeDataToPeripheral(data: backfillTxMessage.data, characteristicToWriteTo: writeControlCharacteristic, type: .withResponse)
            
        } else {
            
            trace("in sendBackfillTxMessage, writeControlCharacteristic is nil", log: log, category: ConstantsLog.categoryCGMG5, type: .error)
            
        }
        
    }
    
    /// sends AuthRequestTxMessage to transmitter
    private func sendAuthRequestTxMessage() {
        if useOtherApp {
            trace("in sendAuthRequestTxMessage, use other app/coexistence: suppress authRequestTx", log: log, category: ConstantsLog.categoryCGMG5, type: .debug)
            return
        }

        // CoreBluetooth can report the authentication notification state more than once for the
        // same connection. A second AuthRequestTx creates a new transmitter challenge and
        // invalidates the first one before its AuthChallengeTx response arrives, producing
        // 050201 and losing that glucose cycle. Send exactly one request per connection.
        guard !authRequestTxSent else {
            trace("in sendAuthRequestTxMessage, auth request already sent for this connection, ignoring duplicate notification callback", log: log, category: ConstantsLog.categoryCGMG5, type: .debug)
            return
        }
        
        let authMessage = AuthRequestTxMessage(slot: bluetoothSlot)
        
        if let receiveAuthenticationCharacteristic = receiveAuthenticationCharacteristic {

            trace("in sendAuthRequestTxMessage, sending authMessage with data %{public}@", log: log, category: ConstantsLog.categoryCGMG5, type: .debug, authMessage.data.hexEncodedString())

            if writeDataToPeripheral(data: authMessage.data, characteristicToWriteTo: receiveAuthenticationCharacteristic, type: .withResponse) {
                authRequestTxSent = true
            }
            
        } else {
            
            trace("in sendAuthRequestTxMessage, receiveAuthenticationCharacteristic is nil", log: log, category: ConstantsLog.categoryCGMG5, type: .error)
            
        }
    }
    
    private func requestCoexistenceVersionIfNeeded(after glucoseFrame: Data) {
        guard useOtherApp, transmitterId.isFireFly(), firmware == nil, !isAnubis,
              !didRequestCoexistenceVersion, let writeControlCharacteristic,
              glucoseFrame.count >= 16, glucoseFrame.isCRCValid else { return }

        // Wait for the primary app's live glucose response before requesting the version on its connection.
        // Bypass the Coexistence write guard for this command only.
        didRequestCoexistenceVersion = super.writeDataToPeripheral(
            data: TransmitterVersionTxMessage().data,
            characteristicToWriteTo: writeControlCharacteristic,
            type: .withResponse
        )
        if didRequestCoexistenceVersion {
            trace("in requestCoexistenceVersionIfNeeded, queued one transmitter version request after live glucose response", log: log, category: ConstantsLog.categoryCGMG5, type: .info)
        }
    }

    private func sendTransmitterVersionTxMessage() {
        
        let transmitterVersionTxMessage = TransmitterVersionTxMessage()
        
        if let writeControlCharacteristic = writeControlCharacteristic {
            
            trace("in sendTransmitterVersionTxMessage, sending message with data %{public}@", log: log, category: ConstantsLog.categoryCGMG5, type: .debug, transmitterVersionTxMessage.data.hexEncodedString())

            _ = writeDataToPeripheral(data: transmitterVersionTxMessage.data, characteristicToWriteTo: writeControlCharacteristic, type: .withResponse)
            
        } else {
            
            trace("in sendTransmitterVersionTxMessage, writeControlCharacteristic is nil, cannot send TransmitterVersionTxMessage", log: log, category: ConstantsLog.categoryCGMG5, type: .error)
            
        }

    }
    
    private func processResetRxMessage(value:Data) {
        
        if let resetRxMessage = ResetRxMessage(data: value) {

            trace("in processResetRxMessage, considering reset successful = %{public}@", log: log, category: ConstantsLog.categoryCGMG5, type: .info, (resetRxMessage.status == 0).description)

            DispatchQueue.main.async { [weak self] in
                guard let self = self else { return }
                self.cGMG5TransmitterDelegate?.reset(for: self, successful: resetRxMessage.status == 0 )
            }
            
        } else {
            
            trace("in processResetRxMessage, resetRxMessage is nil", log: log, category: ConstantsLog.categoryCGMG5, type: .error)
            
        }
        
    }
    
    /// process batteryStatusRxMessage
    private func processBatteryStatusRxMessage(value:Data) {
        
        if let batteryStatusRxMessage = BatteryStatusRxMessage(data: value) {

            trace("in processBatteryStatusRxMessage, voltageA = %{public}@, voltageB = %{public}@, resist = %{public}@, runtime = %{public}@, temperature = %{public}@, status = %{public}@", log: log, category: ConstantsLog.categoryCGMG5, type: .info, batteryStatusRxMessage.voltageA.description, batteryStatusRxMessage.voltageB.description, batteryStatusRxMessage.resist.description, batteryStatusRxMessage.runtime.description, batteryStatusRxMessage.temperature.description, batteryStatusRxMessage.status.description)

            // possibly other app is running in parallel and also requested battery info, in that case don't store it again
            let timeStampOfLastBatteryReading = batteryLastReadDate ?? Date(timeIntervalSince1970: 0)
            if Date() > Date(timeInterval: ConstantsDexcomG5.batteryReadPeriod, since: timeStampOfLastBatteryReading) {

                batteryLastReadDate = Date()

                DispatchQueue.main.async { [weak self] in
                    guard let self = self else { return }
                    // G5, G6 and ONE share the established long-life transmitter battery limits.
                    // Carry that family with the saved measurement so downstream alerts cannot
                    // accidentally interpret these voltages as disposable G7-family values.
                    let batteryInfo = TransmitterBatteryInfo.dexcom(
                        family: .g5,
                        voltageA: batteryStatusRxMessage.voltageA,
                        voltageB: batteryStatusRxMessage.voltageB,
                        resist: batteryStatusRxMessage.resist,
                        runtime: batteryStatusRxMessage.runtime,
                        temperature: batteryStatusRxMessage.temperature
                    )
                    self.cGMG5TransmitterDelegate?.received(transmitterBatteryInfo: batteryInfo, cGMG5Transmitter: self)
                    var empty: [GlucoseData] = []
                    self.cgmTransmitterDelegate?.cgmTransmitterInfoReceived(glucoseData: &empty, transmitterBatteryInfo: batteryInfo, sensorAge: nil)
                }

            }
            
        } else {
            
            trace("in processBatteryStatusRxMessage, batteryStatusRxMessage is nil", log: log, category: ConstantsLog.categoryCGMG5, type: .error)
            
        }
        
    }

    /// process glucoseBackfillRxMessage
    private func processGlucoseBackfillRxMessage(value:Data) {

        if let transmitterStartDate = transmitterStartDate, let glucoseBackFillRxMessage = GlucoseBackfillRxMessage(data: value, transmitterStartDate: transmitterStartDate) {
            
            trace("in processGlucoseBackfillRxMessage, backFillStartTimeStamp = %{public}@, backFillEndTimeStamp = %{public}@, backFillIdentifier = %{public}@, backFillStatus = %{public}@, transmitterStatus = %{public}@", log: log, category: ConstantsLog.categoryCGMG5, type: .info, glucoseBackFillRxMessage.backFillStartTimeStamp.toStringForTrace(timeStyle: .short, dateStyle: .short), glucoseBackFillRxMessage.backFillEndTimeStamp.toStringForTrace(timeStyle: .short, dateStyle: .short), glucoseBackFillRxMessage.backFillIdentifier.description, glucoseBackFillRxMessage.backFillStatus.description, glucoseBackFillRxMessage.transmitterStatus.description)
                        
        } else {
            
            trace("in processGlucoseBackfillRxMessage, backFillRxMessage is nil", log: log, category: ConstantsLog.categoryCGMG5, type: .error)
            
        }
        
    }
    
    /// process sessionStopRxMessage
    private func processSessionStopRxMessage(value: Data) {
        
        if let dexcomSessionStopRxMessage = DexcomSessionStopRxMessage(data: value) {
            
            trace("in processSessionStopRxMessage, received dexcomSessionStopRxMessage, isOkay = %{public}@, sessionStopResponse = %{public}@, sessionStopDate = %{public}@, status = %{public}@, transmitterStartDate = %{public}@,", log: log, category: ConstantsLog.categoryCGMG5, type: .info, dexcomSessionStopRxMessage.isOkay.description, dexcomSessionStopRxMessage.sessionStopResponse.description, dexcomSessionStopRxMessage.sessionStopDate.toStringForTrace(timeStyle: .long, dateStyle: .long), dexcomSessionStopRxMessage.status.description, dexcomSessionStopRxMessage.transmitterStartDate.toStringForTrace(timeStyle: .long, dateStyle: .long))
            
        } else {
            
            trace("dexcomSessionStopRxMessage is nil", log: log, category: ConstantsLog.categoryCGMG5, type: .error)
        
        }
        
    }
    
    /// process sessionStartRxMessage
    private func processSessionStartRxMessage(value: Data) {
        
        if let dexcomSessionStartRxMessage = DexcomSessionStartRxMessage(data: value) {
            
            trace("in processSessionStartRxMessage, received dexcomSessionStartRxMessage, sessionStartResponse = %{public}@, requestedStartDate = %{public}@, sessionStartDate = %{public}@, status = %{public}@, transmitterStartDate = %{public}@", log: log, category: ConstantsLog.categoryCGMG5, type: .info,
                  dexcomSessionStartRxMessage.sessionStartResponse.description,
                  dexcomSessionStartRxMessage.requestedStartDate.toString(timeStyle: .long, dateStyle: .long),
                  dexcomSessionStartRxMessage.sessionStartDate.toString(timeStyle: .long, dateStyle: .long),
                  dexcomSessionStartRxMessage.status.description,
                  dexcomSessionStartRxMessage.transmitterStartDate.toString(timeStyle: .long, dateStyle: .long))
            
            // send sensor status to delegate
            DispatchQueue.main.async { [weak self] in
                guard let self = self else { return }
                self.cGMG5TransmitterDelegate?.received(sensorStatus: dexcomSessionStartRxMessage.sessionStartResponse.description, cGMG5Transmitter: self)
                self.cgmTransmitterDelegate?.sensorSessionStartResultReceived(
                    CGMSensorSessionStartResult(
                        response: dexcomSessionStartRxMessage.sessionStartResponse,
                        requestedStartDate: dexcomSessionStartRxMessage.requestedStartDate,
                        sessionStartDate: dexcomSessionStartRxMessage.sessionStartDate
                    )
                )
            }
            
        } else {
            trace("in processSessionStartRxMessage, dexcomSessionStartRxMessage is nil", log: log, category: ConstantsLog.categoryCGMG5, type: .error)
        }
        
    }
    
    /// process CalibrateGlucoseRxMessage
    private func processCalibrateGlucoseRxMessage(value: Data) {
        
        if let dexcomCalibrationRxMessage = DexcomCalibrationRxMessage(data: value) {
            
            guard let dexcomCalibrationResponseType = dexcomCalibrationRxMessage.type  else {

                trace("in processCalibrateGlucoseRxMessage, received unknown type", log: log, category: ConstantsLog.categoryCGMG5, type: .info, dexcomCalibrationRxMessage.accepted.description)

                return
                
            }
            
            trace("in processCalibrateGlucoseRxMessage, received dexcomCalibrationRxMessage, accepted = %{public}@, type = %{public}@", log: log, category: ConstantsLog.categoryCGMG5, type: .info, dexcomCalibrationRxMessage.accepted.description, dexcomCalibrationResponseType.description)
            
            // if calibrationToSendToTransmitter not nil, then set calibrationToSendToTransmitter.acceptedByTransmitter to value received from transmitter
            if let calibrationToSendToTransmitter = calibrationToSendToTransmitter {
                
                // assumption is that the stored calibration is the one for which we receive this dexcomCalibrationRxMessage
                updateCalibrationTransmitterStatus(calibration: calibrationToSendToTransmitter, acceptedByTransmitter: dexcomCalibrationRxMessage.accepted)
                
                // set calibrationToSendToTransmitter to nil so it's not processed next run
                self.calibrationToSendToTransmitter = nil

            }
            
            switch dexcomCalibrationRxMessage.type {
                
            case .secondCalibrationNeeded:
                
                trace("in processCalibrateGlucoseRxMessage, transmitter is asking for second calibration, that still needs to be implemented", log: log, category: ConstantsLog.categoryCGMG5, type: .info)
                
            default:
                break
                
            }
            
            
        } else {
            trace("in processCalibrateGlucoseRxMessage, dexcomCalibrationRxMessage is nil", log: log, category: ConstantsLog.categoryCGMG5, type: .error)
        }
        
    }

    /// - used by processGlucoseDataRxMessage and processGlucoseG6DataRxMessage
    /// - verifies the algorithmStatus and if ok, creates lastGlucoseInSensorDataRxReading
    /// - parameters:
    ///     - calculatedValue : the value in the reading
    ///     - algorithmStatus : algorithm status
    ///     - timeStamp : timestamp in the reading
    private func processGlucoseG6DataRxMessageOrGlucoseDataRxMessage(calculatedValue: Double, algorithmStatus: DexcomAlgorithmState, timeStamp: Date) {
        // track the last algorithm status for disconnect filtering
        lastAlgorithmStatus = algorithmStatus
        
        let reportedStartDate = receivedSensorStartDate
        let statusReceivedAt = Date()

        // send algorithm status to delegate
        DispatchQueue.main.async { [weak self] in
            guard let self = self else { return }
            self.warmupReport = algorithmStatus == .SensorWarmup
                ? (startDate: reportedStartDate, receivedAt: statusReceivedAt)
                : nil
            self.cGMG5TransmitterDelegate?.received(sensorStatus: algorithmStatus.description, cGMG5Transmitter: self)
            self.cgmTransmitterDelegate?.sensorHealthEventOccurred(algorithmStatus.sensorHealthEvent)
        }

        switch algorithmStatus {
        case .okay, .needsCalibration:
            lastGlucoseInSensorDataRxReading = GlucoseData(timeStamp: timeStamp, glucoseLevelRaw: calculatedValue)
            okToRequestBackfill = true
            glucoseTxSent = true
        case .SensorWarmup, .SessionStopped:
            lastGlucoseInSensorDataRxReading = nil
            if algorithmStatus == .SessionStopped {
                reportedConfirmedSensorStartDate = nil
                DispatchQueue.main.async { [weak self] in
                    self?.cgmTransmitterDelegate?.sensorStopDetected()
                }
                sensorStartDate = nil
            }
        default:
            trace("in processGlucoseG6DataRxMessageOrGlucoseDataRxMessage, algorithm state is %{public}@ so will not create lastGlucoseInSensorDataRxReading", log: log, category: ConstantsLog.categoryCGMG5, type: .info, algorithmStatus.description)
            lastGlucoseInSensorDataRxReading = nil
        }

        // Primary mode normally receives the transmitter time before the glucose packet, so the
        // sensor start date is already available here. An initial co-existence connection can join
        // the official app's existing exchange after that point and receive glucose first. Always
        // check whether both parts are now available instead of relying on either packet arriving
        // in a particular order.
        reconcileInternalSensorSessionIfConfirmed()
        
        // don't send reading to delegate, will be done when transmitter disconnects, then we're sure we also received al necessary backfill data

    }

    /// Reconciles the internal Sensor only after Dexcom has supplied both the session date and a status which confirms that session is running.
    private func reconcileInternalSensorSessionIfConfirmed() {
        guard let receivedSensorStartDate, let lastAlgorithmStatus else { return }

        // Coexistence can deliver warm-up before the session date; keep the original report time.
        if lastAlgorithmStatus == .SensorWarmup {
            DispatchQueue.main.async { [weak self] in
                guard let self, self.warmupReport != nil,
                      self.warmupReport?.startDate != receivedSensorStartDate else { return }
                self.warmupReport?.startDate = receivedSensorStartDate
                self.cgmTransmitterDelegate?.sensorHealthEventOccurred(lastAlgorithmStatus.sensorHealthEvent)
            }
        }

        // Glucose, warm-up and initial-calibration states confirm a real running session.
        // A no-code session needs an internal Sensor before it can accept its first calibration.
        // Other states must not start an internal xDrip4iOS Sensor. In particular,
        // SessionStopped can still be followed by a transmitter time response containing an old
        // start date which must not be adopted again.
        switch lastAlgorithmStatus {
        case .okay, .needsCalibration, .SensorWarmup, .FirstofTwoBGsNeeded, .SecondofTwoBGsNeeded:
            reconcileInternalSensorSession(with: receivedSensorStartDate)
        default:
            break
        }

        // Queue after session reconciliation so calibration entry belongs to the actual session,
        // including when `0000` was only used to adopt a sensor already running on the transmitter.
        guard transmitterId.isFireFly() else { return }
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.cgmTransmitterDelegate?.dexcomG6CalibrationStateReceived(
                lastAlgorithmStatus, sensorStartDate: receivedSensorStartDate, from: self
            )
        }
    }

    /// Reconciles the Dexcom session with xDrip's internal Sensor after a glucose packet confirms an active or warming-up session.
    private func reconcileInternalSensorSession(with receivedSensorStartDate: Date) {
        // The persisted transmitter date can survive a deliberate disconnect, while xDrip's internal
        // Sensor is stopped. The active internal date is therefore the source of truth for deciding
        // whether the existing newSensorDetected workflow must recreate the local session.
        let activeSensorStartDate = UserDefaults.standard.activeSensorStartDate ?? activeSensorStartDateAtInitialization
        activeSensorStartDateAtInitialization = nil

        if Self.shouldReportDetectedSensor(
            activeSensorStartDate: activeSensorStartDate,
            receivedSensorStartDate: receivedSensorStartDate
        ) {
            DispatchQueue.main.async { [weak self] in
                guard let self = self else { return }

                // Several Bluetooth packets can be processed before the first queued delegate call
                // creates the internal Sensor. Re-read the main-thread-owned mirror here so only the
                // first queued callback reports the session. Unlike a transmitter-lifetime suppression
                // flag, this still allows recovery if the user later stops the internal Sensor while
                // the same transmitter session remains active.
                guard Self.shouldReportDetectedSensor(
                    activeSensorStartDate: UserDefaults.standard.activeSensorStartDate,
                    receivedSensorStartDate: receivedSensorStartDate
                ) else { return }

                trace("in reconcileInternalSensorSession, received Dexcom sensor session is missing or different in xDrip, reporting it as detected", log: self.log, category: ConstantsLog.categoryCGMG5, type: .info)
                self.cgmTransmitterDelegate?.newSensorDetected(sensorStartDate: receivedSensorStartDate)
            }
        } else if Self.shouldReportConfirmedSensorSession(
            reportedSensorStartDate: reportedConfirmedSensorStartDate,
            receivedSensorStartDate: receivedSensorStartDate
        ) {
            reportedConfirmedSensorStartDate = receivedSensorStartDate

            DispatchQueue.main.async { [weak self] in
                guard let self = self else { return }

                trace("in reconcileInternalSensorSession, validated Dexcom glucose data confirms the matching internal sensor session", log: self.log, category: ConstantsLog.categoryCGMG5, type: .info)
                self.cgmTransmitterDelegate?.sensorSessionConfirmed(startDate: receivedSensorStartDate)
            }
        }

        // Queue after any newSensorDetected callback so the identity binds to the resulting
        // active session. Do not learn identity from a time packet alone or a stopped/error state.
        if let observation = receivedSessionClock,
           abs(observation.resolvedStartDate.timeIntervalSince(receivedSensorStartDate)) <= Self.sensorStartDateTolerance,
           let startCounter = observation.clock.sensorStartCounter {
            DispatchQueue.main.async { [weak self] in
                guard let self,
                      let activeStartDate = UserDefaults.standard.activeSensorStartDate,
                      !Self.shouldReportDetectedSensor(activeSensorStartDate: activeStartDate, receivedSensorStartDate: receivedSensorStartDate) else { return }
                let identity = DexcomSensorSessionIdentity(
                    transmitterID: self.transmitterId,
                    startCounter: startCounter,
                    lastTransmitterTime: observation.clock.transmitterTime,
                    activeSensorStartDate: activeStartDate
                )
                UserDefaults.standard.dexcomSensorSessionIdentityData = try? JSONEncoder().encode(identity)
            }
        }

        sensorStartDate = receivedSensorStartDate
    }

    static func shouldReportDetectedSensor(activeSensorStartDate: Date?, receivedSensorStartDate: Date) -> Bool {
        guard let activeSensorStartDate else { return true }

        return abs(activeSensorStartDate.timeIntervalSince(receivedSensorStartDate)) > sensorStartDateTolerance
    }

    static func shouldReportConfirmedSensorSession(reportedSensorStartDate: Date?, receivedSensorStartDate: Date) -> Bool {
        guard let reportedSensorStartDate else { return true }

        return abs(reportedSensorStartDate.timeIntervalSince(receivedSensorStartDate)) > sensorStartDateTolerance
    }
    

    /// process glucoseRxMessage
    private func processGlucoseDataRxMessage(value: Data) {

        if let glucoseDataRxMessage = GlucoseDataRxMessage(data: value) {
            
            trace("in processGlucoseDataRxMessage, received glucoseDataRxMessage, value = %{public}@, algorithm status = %{public}@, transmitter status = %{public}@", log: log, category: ConstantsLog.categoryCGMG5, type: .info, glucoseDataRxMessage.calculatedValue.description, glucoseDataRxMessage.algorithmStatus.description, glucoseDataRxMessage.transmitterStatus.description)
            
            processGlucoseG6DataRxMessageOrGlucoseDataRxMessage(calculatedValue: glucoseDataRxMessage.calculatedValue, algorithmStatus: glucoseDataRxMessage.algorithmStatus, timeStamp: Date())

            if useOtherApp {
                publishCoexistenceGlucoseIfSessionKnown()
            }
            
        } else {
            
            trace("in processGlucoseDataRxMessage, glucoseDataRxMessage is nil", log: log, category: ConstantsLog.categoryCGMG5, type: .error)
            
        }
        
    }
    
    /// process glucoseG6RxMessage
    ///
    /// In coexistence (useOtherApp == true), behave like a "dumb" CGM client similar to LoopKit's passive mode:
    /// - Parse the Dexcom G6 glucose frame.
    /// - Immediately publish a single GlucoseData to the delegate.
    /// - Do not wait for disconnect or backfill.
    ///
    /// In primary mode (useOtherApp == false), keep the existing G5/G6 Firefly flow behaviour and let
    /// processGlucoseG6DataRxMessageOrGlucoseDataRxMessage + sendGlucoseDataToDelegate() handle batching/backfill.
    private func processGlucoseG6DataRxMessage(value: Data) {
        guard let transmitterStartDate = transmitterStartDate,
              let glucoseDataRxMessage = DexcomG6GlucoseDataRxMessage(data: value, transmitterStartDate: transmitterStartDate) else {
            trace("processGlucoseG6DataRxMessage is nil", log: log, category: ConstantsLog.categoryCGMG5, type: .error)
            return
        }

        trace("in processGlucoseG6DataRxMessage, received glucoseDataRxMessage, value = %{public}@, timeStamp = %{public}@, algorithmState = %{public}@, transmitterStatus = %{public}@",
              log: log,
              category: ConstantsLog.categoryCGMG5,
              type: .debug,
              glucoseDataRxMessage.calculatedValue.description,
              glucoseDataRxMessage.timeStamp.toStringForTrace(timeStyle: .long, dateStyle: .none),
              glucoseDataRxMessage.algorithmStatus.description,
              glucoseDataRxMessage.transmitterStatus.description)

        // Always update internal state via the shared helper so sensor status / sensor start
        // bookkeeping stays consistent across modes.
        processGlucoseG6DataRxMessageOrGlucoseDataRxMessage(
            calculatedValue: glucoseDataRxMessage.calculatedValue,
            algorithmStatus: glucoseDataRxMessage.algorithmStatus,
            timeStamp: glucoseDataRxMessage.timeStamp
        )

        // Co-existence normally publishes the observed glucose frame immediately. During the first
        // connection it may arrive before the transmitter time response, so the shared publishing
        // helper retains it until the running session has also been identified.
        if useOtherApp {
            if let latestReading = lastGlucoseInSensorDataRxReading {
                latestReading.backfilledAt = delayedBackfilledAt(for: latestReading.timeStamp)
                // The passive-mode backfill dot uses a much shorter display threshold.
                // A normal live cycle can already be over 30 seconds old. Do not confuse
                // that display marker with a historical collection for source attribution.
                latestReading.isHistoricalCollection = Date().timeIntervalSince(latestReading.timeStamp) >= ConstantsDirectWatch.minimumWatchBackfillAge
            }
            publishCoexistenceGlucoseIfSessionKnown()
            return
        }

        // Primary / non-coexistence mode: keep the existing behaviour.
        // The reading will be delivered later as part of sendGlucoseDataToDelegate().
    }

    /// Publishes a passive glucose reading once the current transmitter instance has identified the running sensor session.
    private func publishCoexistenceGlucoseIfSessionKnown() {
        guard useOtherApp, let latestReading = lastGlucoseInSensorDataRxReading else { return }

        // A newly added co-existence transmitter can observe glucose before transmitter time. Sending
        // that glucose immediately would reach the application before its internal Sensor exists and
        // the reading would be discarded. Keep the single reading buffered until the session date
        // arrives. Existing sessions already have this date, so their normal immediate delivery is
        // unchanged.
        guard receivedSensorStartDate != nil else {
            trace("in publishCoexistenceGlucoseIfSessionKnown, holding glucose until the running sensor session has been identified", log: log, category: ConstantsLog.categoryCGMG5, type: .info)
            return
        }

        timeStampOfLastG5Reading = latestReading.timeStamp

        // reconcileInternalSensorSessionIfConfirmed queues newSensorDetected on the same main queue
        // before this method is called from the transmitter time handler. This glucose callback is
        // therefore processed only after xDrip4iOS has created its internal Sensor.
        DispatchQueue.main.async { [weak self] in
            guard let self = self else { return }
            var copy = [latestReading]
            self.cgmTransmitterDelegate?.cgmTransmitterInfoReceived(glucoseData: &copy, transmitterBatteryInfo: nil, sensorAge: nil)
        }

        // Clear the buffer only after delivery has been queued. If the session date was not yet
        // available, the guard above deliberately left this reading in place for transmitter time.
        lastGlucoseInSensorDataRxReading = nil
    }

    private func delayedBackfilledAt(for timeStamp: Date) -> Date? {
        let now = Date()

        return now.timeIntervalSince(timeStamp) > ConstantsBloodGlucose.minimumSecondsToConsiderAsBackfillDelay ? now : nil
    }

    /// process transmitterTimeRxMessage
    private func processTransmitterTimeRxMessage(value:Data) {
        if let transmitterTimeRxMessage = DexcomTransmitterTimeRxMessage(data: value) {
            let identity = UserDefaults.standard.dexcomSensorSessionIdentityData.flatMap {
                try? JSONDecoder().decode(DexcomSensorSessionIdentity.self, from: $0)
            }
            let establishedStartDate = identity?.resolvedStartDate(
                transmitterID: transmitterId,
                clock: transmitterTimeRxMessage,
                activeStartDate: UserDefaults.standard.activeSensorStartDate ?? activeSensorStartDateAtInitialization
            )
            if let identity, !identity.matches(transmitterID: transmitterId, clock: transmitterTimeRxMessage) {
                UserDefaults.standard.dexcomSensorSessionIdentityData = nil
            }
            if let receivedSensorStartDate = establishedStartDate ?? transmitterTimeRxMessage.sensorStartDate {
                receivedSessionClock = (transmitterTimeRxMessage, receivedSensorStartDate)
                if let establishedStartDate, let reconstructedStart = transmitterTimeRxMessage.sensorStartDate,
                   abs(establishedStartDate.timeIntervalSince(reconstructedStart)) > Self.sensorStartDateTolerance {
                    trace("in processTransmitterTimeRxMessage, preserving confirmed Dexcom session despite wall-clock start drift: %{public}@ -> %{public}@", log: log, category: ConstantsLog.categoryCGMG5, type: .info, reconstructedStart.description, establishedStartDate.description)
                }
                trace("in processTransmitterTimeRxMessage, receivedSensorStartDate = %{public}@", log: log, category: ConstantsLog.categoryCGMG5, type: .debug, receivedSensorStartDate.toStringForTrace(timeStyle: .long, dateStyle: .long))
                
                // send to delegate (UI/Core Data) on main thread
                DispatchQueue.main.async { [weak self] in
                    guard let self = self else { return }
                    self.cGMG5TransmitterDelegate?.received(sensorStartDate: receivedSensorStartDate, cGMG5Transmitter: self)
                }
                
                // set timeStampLastSensorStartTimeRead
                timeStampLastSensorStartTimeRead = Date()
                
                // if current sensorStartDate is < from receivedSensorStartDate then it seems a new sensor
                if self.receivedSensorStartDate == nil || sensorStartDate == nil || (sensorStartDate! < receivedSensorStartDate.addingTimeInterval(-15.0)) {
                    if let sensorStartDate = sensorStartDate {
                        trace("in processTransmitterTimeRxMessage, currently known sensorStartDate = %{public}@.", log: log, category: ConstantsLog.categoryCGMG5, type: .info, sensorStartDate.toStringForTrace(timeStyle: .long, dateStyle: .long))
                    } else {
                        trace("in processTransmitterTimeRxMessage, current sensorStartDate is nil", log: log, category: ConstantsLog.categoryCGMG5, type: .info)
                    }
                    trace("in processTransmitterTimeRxMessage, received sensorStartDate minus 15 seconds = %{public}@.", log: log, category: ConstantsLog.categoryCGMG5, type: .info, receivedSensorStartDate.addingTimeInterval(-15.0).toStringForTrace(timeStyle: .long, dateStyle: .long))

                    trace("in processTransmitterTimeRxMessage, temporarily storing the received SensorStartDate till a glucoseRx message is received with valid sensor status", log: log, category: ConstantsLog.categoryCGMG5, type: .info)
                    
                    self.receivedSensorStartDate = receivedSensorStartDate
                }

                if useOtherApp {
                    // Initial co-existence can receive glucose before transmitter time. Once the
                    // session date arrives, reconcile and release that retained reading. Primary
                    // mode must continue through its normal Firefly command flow below.
                    reconcileInternalSensorSessionIfConfirmed()
                    publishCoexistenceGlucoseIfSessionKnown()
                }
            } else {
                trace("in processTransmitterTimeRxMessage, sensorStartDate is nil", log: log, category: ConstantsLog.categoryCGMG5, type: .info)
            }
            
            // assign transmitterStartDate to local var
            transmitterStartDate = transmitterTimeRxMessage.transmitterStartDate
            
            if let transmitterStartDate = transmitterStartDate {
                // send to delegate (UI/Core Data) on main thread
                DispatchQueue.main.async { [weak self] in
                    guard let self = self else { return }
                    self.cGMG5TransmitterDelegate?.received(transmitterStartDate: transmitterStartDate, cGMG5Transmitter: self)
                }

                trace("in processTransmitterTimeRxMessage, transmitterStartDate = %{public}@", log: log, category: ConstantsLog.categoryCGMG5, type: .debug, transmitterStartDate.toStringForTrace(timeStyle: .long, dateStyle: .long))
            } else {
                trace("in processTransmitterTimeRxMessage, transmitterStartDate is nil", log: log, category: ConstantsLog.categoryCGMG5, type: .info)
            }
        } else {
            trace("in processTransmitterTimeRxMessage, transmitterTimeRxMessage is nil", log: log, category: ConstantsLog.categoryCGMG5, type: .info)
        }
    }

    private func processTransmitterVersionRxMessage(value:Data) {
        if let transmitterVersionRxMessage = TransmitterVersionRxMessage(data: value) {
            // assign transmitterVersion
            firmware = transmitterVersionRxMessage.firmwareVersionFormatted()
            
            // unwrap it cleanly instead of force-unwrapping it in the call
            if let firmware = firmware {
                // send the firmware string to delegate (UI/Core Data) on main thread
                DispatchQueue.main.async { [weak self] in
                    guard let self = self else { return }
                    self.cGMG5TransmitterDelegate?.received(firmware: firmware, cGMG5Transmitter: self)
                }
                trace("in processTransmitterVersionRxMessage, firmware = %{public}@", log: log, category: ConstantsLog.categoryCGMG5, type: .info, firmware)
            }
            
            // assign the isAnubis property
            isAnubis = transmitterVersionRxMessage.isAnubis()
            
            // send the isAnubis boolean to delegate (UI/Core Data) on main thread
            DispatchQueue.main.async { [weak self] in
                guard let self = self else { return }
                self.cGMG5TransmitterDelegate?.received(isAnubis: self.isAnubis, cGMG5Transmitter: self)
            }
            trace("in processTransmitterVersionRxMessage, isAnubis = %{public}@", log: log, category: ConstantsLog.categoryCGMG5, type: .info, isAnubis.description)
        } else {
            trace("in processTransmitterVersionRxMessage, transmitterVersionRxMessage is nil or firmware to hex is nil", log: log, category: ConstantsLog.categoryCGMG5, type: .error)
        }
    }

    /// compute hash
    private static func computeHash(_ id:String, of data: Data) -> Data? {
        DexcomG6WatchProtocol.challengeHash(transmitterID: id, challenge: data)
    }

    /// sends pairing request to transmitter, this will result in an iOS generated pairing request
    private func sendPairingRequest() {
        if let receiveAuthenticationCharacteristic = receiveAuthenticationCharacteristic {
            _ = writeDataToPeripheral(data: PairRequestTxMessage().data, characteristicToWriteTo: receiveAuthenticationCharacteristic, type: .withResponse)
        } else {
            trace("in sendPairingRequest, receiveAuthenticationCharacteristic is nil, can not send KeepAliveTxMessage", log: log, category: ConstantsLog.categoryCGMG5, type: .error)
        }
    }

    /// sends a keepalive message, this will keep the connection with the transmitter open for 60 seconds
    private func sendKeepAliveMessage() {
        if let receiveAuthenticationCharacteristic = receiveAuthenticationCharacteristic {
            // to make sure the Dexcom doesn't disconnect the next 60 seconds, this gives the user sufficient time to accept the pairing request, which will come next
            _ = writeDataToPeripheral(data: KeepAliveTxMessage(time: UInt8(ConstantsDexcomG5.maxTimeToAcceptPairing)).data, characteristicToWriteTo: receiveAuthenticationCharacteristic, type: .withResponse)
        } else {
            trace("in sendKeepAliveMessage, receiveAuthenticationCharacteristic is nil, can not send KeepAliveTxMessage", log: log, category: ConstantsLog.categoryCGMG5, type: .error)
        }
    }
    
    /// - checks if battery status needs to be requested to tranmsitter (depends on when it was last updated), and if yes requests it (ie sends message BatteryStatusTxMessage)
    /// - returns:
    ///     - true if batter status requested, otherwise false
    private func batteryStatusRequested() -> Bool {
        let timeStampOfLastBatteryReading = batteryLastReadDate ?? Date(timeIntervalSince1970: 0)
        if Date() > Date(timeInterval: ConstantsDexcomG5.batteryReadPeriod, since: timeStampOfLastBatteryReading) {
            trace("in batteryStatusRequested, last battery reading was long time ago, requesting now", log: log, category: ConstantsLog.categoryCGMG5, type: .info)
            
            if let writeControlCharacteristic = writeControlCharacteristic {
                _ = super.writeDataToPeripheral(data: BatteryStatusTxMessage().data, characteristicToWriteTo: writeControlCharacteristic, type: .withResponse)
                return true
            } else {
                trace("in batteryStatusRequested, writeControlCharacteristic is nil, can not send BatteryStatusTxMessage", log: log, category: ConstantsLog.categoryCGMG5, type: .error)
                return false
            }
        } else {
            return false
        }
    }
    
    /// - if firefly then calls setNotifyValue(true) for both writeControlCharacteristic and backfillCharacteristic
    /// - if not firefly then only calls setNotifyValue(true) for both writeControlCharacteristic
    private func subscribeToWriteControlAndBackFillCharacteristic() {
        // subscribe to writeControlCharacteristic once
        if let writeControlCharacteristic = writeControlCharacteristic {
            if !writeControlNotifyConfigured {
                trace("in subscribeToWriteControlAndBackFillCharacteristic, calling setNotifyValue true for characteristic %{public}@", log: log, category: ConstantsLog.categoryCGMG5, type: .debug, CBUUID_Characteristic_UUID.CBUUID_Write_Control.description)
                setNotifyValue(true, for: writeControlCharacteristic)
                writeControlNotifyConfigured = true
            }
        } else {
            trace("in subscribeToWriteControlAndBackFillCharacteristic, writeControlCharacteristic is nil, can not set notifyValue", log: log, category: ConstantsLog.categoryCGMG5, type: .error)
        }
        
        // backfill characteristic only applies to Firefly
        if useFireFlyFlow() {
            if let backfillCharacteristic = backfillCharacteristic {
                if !backfillNotifyConfigured {
                    trace("in subscribeToWriteControlAndBackFillCharacteristic, calling setNotifyValue true for characteristic %{public}@", log: log, category: ConstantsLog.categoryCGMG5, type: .debug, CBUUID_Characteristic_UUID.CBUUID_Backfill.description)
                    setNotifyValue(true, for: backfillCharacteristic)
                    backfillNotifyConfigured = true
                }
            } else {
                trace("in subscribeToWriteControlAndBackFillCharacteristic, backfillCharacteristic is nil, can not set notifyValue", log: log, category: ConstantsLog.categoryCGMG5, type: .error)
            }
        } else {
            // Not Firefly: this is expected. Avoid noisy error logs.
            trace("in subscribeToWriteControlAndBackFillCharacteristic, backfill subscription not applicable (non-Firefly)", log: log, category: ConstantsLog.categoryCGMG5, type: .debug)
        }
    }
    
    /// - verifies what is the next message to send to the firefly (is it battery request, firmware request, etc...
    /// - and sends that message
    private func fireflyMessageFlow() {
        if useOtherApp {
            trace("in fireflyMessageFlow, firefly flow suppressed (use other app/coexistence)", log: log, category: ConstantsLog.categoryCGMG5, type: .debug)
            return
        }
        
        // first of all check that the transmitter is really a firefly, if not stop processing
        if !useFireFlyFlow() { return }
        
        trace("in fireflyMessageFlow, start of firefly flow", log: log, category: ConstantsLog.categoryCGMG5, type: .debug)
        
        // check if firmware is known, if not ask it
        guard firmware != nil else {
            sendTransmitterVersionTxMessage()
            return
        }
        
        // calibrationToSendToTransmitter is not nil but not valid anymore, then set already to nil here
        // to have a correct flow in the next steps
        if let calibrationToSendToTransmitter = calibrationToSendToTransmitter, !calibrationIsValid(calibration: calibrationToSendToTransmitter) {
            self.calibrationToSendToTransmitter =  nil
        }
        
        // if there's a sessionStopTxMessage to send, then send it
        if let dexcomSessionStopTxMessage = dexcomSessionStopTxMessageToSendToTransmitter {
            sendSessionStopTxMessage(dexcomSessionStopTxMessage: dexcomSessionStopTxMessage)
            self.dexcomSessionStopTxMessageToSendToTransmitter = nil
            self.sensorStartDate = nil
            return
        }
        
        // if there's a sensor start command to send, then send it
        if let sensorStartToSendToTransmitter = sensorStartToSendToTransmitter, let transmitterStartDate = transmitterStartDate {
            sendSessionStartTxMessage(sensorStartToSendToTransmitter: (startDate: sensorStartToSendToTransmitter.startDate, dexcomCalibrationParameters: sensorStartToSendToTransmitter.dexcomCalibrationParameters), transmitterStartDate: transmitterStartDate)
            
            self.sensorStartToSendToTransmitter = nil
            return
        }
        
        // check if battery status update needed, if not proceed with flow
        // if yes, request battery status (done in function batteryStatusRequested)
        if !batteryStatusRequested() {
            // check if transmitterStartDate is known
            // and if sensorStartTime is known:
            //     - check if we've recently requested the sensorStartTime, less than sensorStartTimeReadPeriod ago
            // and if sensorStartTime is not known:
            //     - check if we've recently requested the sensorStartTime, less than 2.1 minutes ago
            // otherwise get transmitterStartDate and sensorStartTime
            if let transmitterStartDate = transmitterStartDate, ((Date() < Date(timeInterval: ConstantsDexcomG5.sensorStartTimeReadPeriod, since: timeStampLastSensorStartTimeRead) && sensorStartDate != nil) || (Date() < Date(timeInterval: TimeInterval(minutes: 2.1), since: timeStampLastSensorStartTimeRead) && sensorStartDate == nil)) {
                // if there's a valid calibrationToSendToTransmitter (should be valid because it was just checked but let's do the check anyway
                if let calibrationToSendToTransmitter = calibrationToSendToTransmitter, calibrationIsValid(calibration: calibrationToSendToTransmitter) {
                        sendCalibrationTxMessage(calibration: calibrationToSendToTransmitter, transmitterStartDate: transmitterStartDate)
                } else if !glucoseTxSent && Date() > Date(timeInterval: ConstantsDexcomG5.minimumTimeBetweenTwoReadings, since: timeStampOfLastG5Reading) {
                    // if glucoseTx was not yet sent and minimumTimeBetweenTwoReadings larger than now - timeStampOfLastG5Reading (for safety)
                    // then send glucoseTx message
                    // and sensor must be active
                    
                    // ask latest glucose value
                    sendGlucoseTxMessage()
                    
                    trace("in fireflyMessageFlow, did send glucoseTxMessage, setting glucoseTxSent to true", log: log, category: ConstantsLog.categoryCGMG5, type: .info)
                    
                    // next time don't ask again for glucoseTx, but ask for backfill if needed
                    glucoseTxSent = true
                } else if Date().timeIntervalSince(timeStampOfLastG5Reading) > ConstantsDexcomG5.minPeriodOfLatestReadingsToStartBackFill && !backfillTxSent && sensorStartDate != nil && okToRequestBackfill {
                    // check if backfill needed, and request backfill if needed
                    // if not needed continue with flow
                    // sensor must be active
                    
                    // send backfillTxMessage
                    // start time = timeStampOfLastG5Reading - maximum maxBackfillPeriod
                    // end time = now
                    sendBackfillTxMessage(startTime: max(timeStampOfLastG5Reading, Date(timeIntervalSinceNow: -ConstantsDexcomG5.maxBackfillPeriod)), endTime: Date(), transmitterStartDate: transmitterStartDate)
                    
                    // set backfillTxSent to true, to avoid that again backfillTx is sent next time we come here
                    backfillTxSent = true
                } else {
                    trace("in fireflyMessageFlow, end of firefly flow", log: log, category: ConstantsLog.categoryCGMG5, type: .debug)
                    
                    if useOtherApp {
                        trace("in fireflyMessageFlow, useOtherApp = true, will not disconnect", log: log, category: ConstantsLog.categoryCGMG5, type: .debug)
                    } else {
                        trace("in fireflyMessageFlow, will disconnect", log: log, category: ConstantsLog.categoryCGMG5, type: .debug)

                        // deliver any accumulated readings before disconnecting
                        sendGlucoseDataToDelegate()

                        // disconnect
                        disconnect()
                    }
                }
                
                // reset okToRequestBackfill to false
                okToRequestBackfill = false
            } else {
                // request transmitterStartDate
                sendTransmitterTimeTxMessage()
            }
        }
    }
    
    /// - sends contents of backFillStream and lastGlucoseInSensorDataRxReading
    /// - also assigns timeStampOfLastG5Reading to timestamp of lastGlucoseInSensorDataRxReading
    /// - used for Firefly primary mode and passive co-existence backfill flushes
    /// - reset backFillStream, lastGlucoseInSensorDataRxReading, backfillTxSent, glucoseTxSent
    private func sendGlucoseDataToDelegate() {
        guard useFireFlyFlow() || useOtherApp else { return }
        
        // transmitterDate should be non nil
        guard let transmitterStartDate = transmitterStartDate else {
            trace("in sendGlucoseDataToDelegate, transmitterStartDate is nil, no further processing", log: log, category: ConstantsLog.categoryCGMG5, type: .info)
            return
        }
        
        // initialize glucoseDataArray, in this array we will store the glucose values in the backfillStream and also othe lastGlucoseInSensorDataRxReading
        var glucoseDataArray = [GlucoseData]()
        
        // decode backfill stream
        let backFills = backFillStream.decode()
        
        if backFills.count > 0 {
            trace("in sendGlucoseDataToDelegate, start processing backfillstream", log: log, category: ConstantsLog.categoryCGMG5, type: .debug)
            
            // iterate through backfill's
            for backFill in backFills {
                let backfillDate = transmitterStartDate + Double(backFill.dexTime)
                
                let diff = Date().timeIntervalSince1970 - backfillDate.timeIntervalSince1970
                
                // readings older dan maxBackfillPeriod are ignored
                guard diff > 0, diff < TimeInterval.hours(ConstantsDexcomG5.maxBackfillPeriod) else { continue }
                
                glucoseDataArray.insert(GlucoseData(timeStamp: backfillDate, glucoseLevelRaw: Double(backFill.glucose), backfilledAt: Date()), at: 0)
                
                trace("in sendGlucoseDataToDelegate, new backfill, value = %{public}@, date = %{public}@", log: log, category: ConstantsLog.categoryCGMG5, type: .debug, backFill.glucose.description, backfillDate.toStringForTrace(timeStyle: .long, dateStyle: .long))
            }
        }
        
        // only add lastGlucoseInSensorDataRxReading if the last algorithm status was .okay or .needsCalibration
        // this prevents us sending rogue values when under temporary sensor error or warm-up
        if let lastGlucoseInSensorDataRxReading = lastGlucoseInSensorDataRxReading, let status = lastAlgorithmStatus, status == .okay || status == .needsCalibration {
            trace("in sendGlucoseDataToDelegate, adding glucose value that was received in GlucoseDataRxMessage/DexcomG6GlucoseDataRxMessage, value = %{public}@, date = %{public}@, status = %{public}@", log: log, category: ConstantsLog.categoryCGMG5, type: .info, lastGlucoseInSensorDataRxReading.glucoseLevelRaw.description, lastGlucoseInSensorDataRxReading.timeStamp.toStringForTrace(timeStyle: .long, dateStyle: .none), String(describing: lastAlgorithmStatus))
            glucoseDataArray.insert(lastGlucoseInSensorDataRxReading, at: 0)
        } else if lastGlucoseInSensorDataRxReading != nil {
            trace("in sendGlucoseDataToDelegate, NOT adding glucose value = %{public}@, due to algorithm status = %{public}@", log: log, category: ConstantsLog.categoryCGMG5, type: .error, lastGlucoseInSensorDataRxReading?.glucoseLevelRaw.description ?? "nil", String(describing: lastAlgorithmStatus))
        }
        
        if glucoseDataArray.count > 0 {
            // assign timeStampOfLastG5Reading to the the timestamp of the most recent reading, which should be the first reading
            timeStampOfLastG5Reading = glucoseDataArray.first!.timeStamp
            
            trace("in sendGlucoseDataToDelegate, calling cgmTransmitterInfoReceived with %{public}@ values", log: log, category: ConstantsLog.categoryCGMG5, type: .info, glucoseDataArray.count.description)

            // Emit summary before dispatching to main so logs reflect BLE flow chronology
            if let latest = glucoseDataArray.first {
                let v = String(format: "%.1f", latest.glucoseLevelRaw)
                let t = DateFormatter.localizedString(from: latest.timeStamp, dateStyle: .none, timeStyle: .medium)
                trace("in sendGlucoseDataToDelegate, G5/G6 connection cycle summary: value = %{public}@ mg/dL at %{public}@", log: log, category: ConstantsLog.categoryCGMG5, type: .info, v, t)
            }

            DispatchQueue.main.async { [weak self] in
                guard let self = self else { return }
                var copy = glucoseDataArray
                self.cgmTransmitterDelegate?.cgmTransmitterInfoReceived(glucoseData: &copy, transmitterBatteryInfo: nil, sensorAge: nil)
            }
        } else {
            trace("in sendGlucoseDataToDelegate, glucoseDataArray has no values", log: log, category: ConstantsLog.categoryCGMG5, type: .debug)
        }
        
        // reset both backFillStream
        backFillStream = DexcomBackfillStream()

        // reset lastGlucoseInSensorDataRxReading at the end to prevent carry-over between sessions
        lastGlucoseInSensorDataRxReading = nil

        // reset backfillTxSent
        backfillTxSent = false
        
        // reset glucoseTxSent to false
        glucoseTxSent = false
    }
    
    /// - check if stored calibration is valid or not, valid in the sense of "is it ok to send it to the transmitter"
    ///
    /// - returns: false if calibration.sentToTransmitter is true, false if calibrationToSendToTransmitter has a timestamp in the future, false if calibrationToSendToTransmitter has an invalid value ( < 40 or > 400). true in all other cases
    private func calibrationIsValid(calibration: PendingTransmitterCalibration) -> Bool {
        // if already sent to transmitter then invalid
        if calibration.sentToTransmitter {
            trace("in calibrationIsValid, calibration.sentToTransmitter is true, means this calibration is already sent to the transmitter", log: log, category: ConstantsLog.categoryCGMG5, type: .info)
            return false
        }
        
        // if calibrationToSendToTransmitter timestamp in future, then invalid
        if Date().timeIntervalSince1970 - calibration.timeStamp.timeIntervalSince1970 < 0 {
            trace("in calibrationIsValid, calibration has timestamp in the future, not valid", log: log, category: ConstantsLog.categoryCGMG5, type: .info)
            return false
        }
        
        // if calibrationToSendToTransmitter timestamp older than 5 minutes
        if Date().timeIntervalSince1970 - calibration.timeStamp.timeIntervalSince1970 > ConstantsDexcomG5.maxUnSentCalibrationAge {
            trace("in calibrationIsValid, calibration has timestamp older than %{public}@ minutes, not valid", log: log, category: ConstantsLog.categoryCGMG5, type: .info, ConstantsDexcomG5.maxUnSentCalibrationAge.minutes.description)
            return false
        }
        
        // value out of range
        if calibration.bg < 40 || calibration.bg > 400 {
            trace("in calibrationIsValid, calibration invalid value, lower than 40 or higher than 400", log: log, category: ConstantsLog.categoryCGMG5, type: .info)
            return false
        }
        
        return true
    }

    private func updateCalibrationTransmitterStatus(calibration: PendingTransmitterCalibration, sentToTransmitter: Bool? = nil, acceptedByTransmitter: Bool? = nil) {
        guard let managedObjectContext = calibration.managedObjectContext else { return }

        managedObjectContext.perform {
            let fetchRequest: NSFetchRequest<Calibration> = Calibration.fetchRequest()
            fetchRequest.fetchLimit = 1
            fetchRequest.predicate = NSPredicate(format: "id == %@", calibration.id)

            do {
                guard let calibrationToUpdate = try managedObjectContext.fetch(fetchRequest).first else { return }

                if let sentToTransmitter = sentToTransmitter {
                    calibrationToUpdate.sentToTransmitter = sentToTransmitter
                }

                if let acceptedByTransmitter = acceptedByTransmitter {
                    calibrationToUpdate.acceptedByTransmitter = acceptedByTransmitter
                }

                if managedObjectContext.hasChanges {
                    try managedObjectContext.save()
                }
            } catch {
                trace("in updateCalibrationTransmitterStatus, unable to update calibration transmitter status, error = %{public}@", log: self.log, category: ConstantsLog.categoryCGMG5, type: .error, error.localizedDescription)
            }
        }
    }
    
    /// Possibly webOOPEnabled might be set to false, even though it's a transmitter that can only use with webOOPEnabled true. This can happen if transmitter is known but disconnected, app is launched, user goes to bluetooth settings. At that time, view will show the option to disable weboopenabled, then user disables oopweb, then clicks 'connect'. App will crash, and then user relaunches. At that time, webOOPEnabled will not be shown (transmitter is known, it returns false to nonWebOOPAllowed), but it's actually enabled. To avoid that transmitter starts using raw, this function here i sused
    private func useFireFlyFlow() -> Bool {
        if !nonWebOOPAllowed() { return true }
        return webOOPEnabled
    }
}
