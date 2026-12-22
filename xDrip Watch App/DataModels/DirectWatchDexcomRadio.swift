//
//  DirectWatchDexcomRadio.swift
//  xDrip4iOS Watch app
//

// Runs Dexcom Bluetooth collection through a distinct transmitter slot and reports readings to the shared Watch collector.

import Foundation
@preconcurrency import CoreBluetooth

/// The integrated G6/G7 Watch radio owns its central, restoration and authentication.
@MainActor final class DirectWatchDexcomRadio: NSObject, DirectWatchConfiguredRadio, @preconcurrency CBCentralManagerDelegate, @preconcurrency CBPeripheralDelegate, @preconcurrency DexcomG7AuthSessionTransport {
    var recovery = DirectWatchConfiguredRadioRecovery()
    let uploadServices = DirectWatchDexcomProfile.uploadServices
    private weak var delegate: (any DirectWatchConfiguredRadioDelegate)?
    private var configuration: DirectWatchDexcomProfile? {
        delegate?.radioConfiguration.map(DirectWatchDexcomProfile.init(configuredSetup:))
    }
    private var collectionIsEnabled: Bool { delegate?.collectionIsEnabled == true }
    private var isPaused: Bool { delegate?.isPaused == true }
    private var storageFailed: Bool { delegate?.storageFailed != false }
    private var status: String {
        get { delegate?.status ?? TextsDirectWatch.collectionOff }
        set { delegate?.setConfiguredRadioStatus(newValue) }
    }

    private var central: CBCentralManager?
    private var peripheral: CBPeripheral?
    private var auth: CBCharacteristic?
    private var control: CBCharacteristic?
    private var authStream: CBCharacteristic?
    private var backfillCharacteristic: CBCharacteristic?
    private var backfill: DexcomWatchBackfill?
    private var backfillTimer: Timer?
    private var backfillRequestSent = false
    private var g6BackfillStream: DexcomBackfillStream?
    private var g7BackfillReadings: [String: DirectWatchBgReading] = [:]
    private var lastBackfillReadingID: String?
    private var deferredBackfillWindows: [ClosedRange<Date>: Date] = [:]
    private var g7AuthSession: DexcomG7AuthSession?
    private var g7Authenticated = false
    private var g7GlucoseRequested = false
    private var g7AuthenticationBlocked = false
    private var authSent = false
    private var challengeSent = false
    private var clock: (seconds: UInt32, start: UInt32, epoch: Date)?
    private var timeout: Timer?
    private var connectionTimeout: Timer?
    private var failedConnectionAttempts = 0
    private var connectionIsActive = false
    private var cycleCompletedThisConnection = false
    private var lastRequestUsedDelayOption = false
    private var connectionRequestBlocked = false
    private var recoveryCallbackTimeout: Timer?
    private var pendingRecovery: DirectWatchDexcomCollectionPolicy.PendingRecovery?
    private var savedPeripheralRetryCount = 0
    private var discoveryFallbackStartedAt: Date?
    private var discoveryFallbackTimeout: Timer?
    private var isForeground = false
    private var loggedDiscoveryCandidates: Set<String> = []

    private let service = CBUUID(string: "F8083532-849E-531C-C594-30F1F86A4EA5")
    private let advertisement = CBUUID(string: "FEBC")
    private let authUUID = CBUUID(string: "F8083535-849E-531C-C594-30F1F86A4EA5")
    private let controlUUID = CBUUID(string: "F8083534-849E-531C-C594-30F1F86A4EA5")
    private let authStreamUUID = CBUUID(string: "F8083538-849E-531C-C594-30F1F86A4EA5")
    private let backfillUUID = CBUUID(string: "F8083536-849E-531C-C594-30F1F86A4EA5")

    // G7 does not use the G6 time-response tuple. Both families mark cycle completion.
    var backgroundReadFinished: Bool { cycleCompletedThisConnection && peripheral?.state != .connected }

    var connectionDetails: [DirectWatchConnectionDetail] {
        guard let configuration else { return [] }
        let name = configuration.deviceName ?? (configuration.transmitterFamily == .g7
            ? TextsDirectWatch.g7Family : configuration.isAnubis ? "Anubis G6" : "G6")
        return [
            .init(title: TextsDirectWatch.cgmType, value: name),
            .init(title: TextsDirectWatch.bluetoothSlot, value: "\(configuration.slot)")
        ]
    }

    var displaySettings: DirectWatchDisplaySettings? {
        configuration.map {
            .init(sensorStartDate: $0.sensorStartDate, isMgDl: $0.isMgDl, low: $0.low, high: $0.high)
        }
    }

    func attach(to delegate: any DirectWatchConfiguredRadioDelegate) {
        self.delegate = delegate
    }

    func decodeConfiguration(_ data: Data) -> DirectWatchConfiguredSetup? {
        (try? JSONDecoder().decode(DirectWatchDexcomProfile.self, from: data))?.configuredSetup
    }

    func isValidConfiguration(_ setup: DirectWatchConfiguredSetup) -> Bool {
        DirectWatchDexcomProfile(configuredSetup: setup).isValid()
    }

    func setupEffects(_ previous: DirectWatchConfiguredSetup?, _ next: DirectWatchConfiguredSetup?)
        -> (restartBluetooth: Bool, credentialsChanged: Bool) {
        DirectWatchDexcomCollectionPolicy.setupEffects(previous.map(DirectWatchDexcomProfile.init(configuredSetup:)),
                                                      next.map(DirectWatchDexcomProfile.init(configuredSetup:)))
    }

    func setupDiagnostics(for setup: DirectWatchConfiguredSetup?) -> String {
        let configuration = setup.map(DirectWatchDexcomProfile.init(configuredSetup:))
        return "enabled=\(configuration != nil), slot=\(configuration?.slot ?? 0)"
    }

    var recoveryDiagnostics: String {
        "savedPeripheral=\(recovery.peripheralID != nil), delayOptionUnavailable=\(recovery.delayOptionUnavailable), recovery=backgroundWakeSavedRetry, background BLE remains subject to watchOS limits"
    }

    func alertSettings(for setup: DirectWatchConfiguredSetup) -> DirectWatchMessages.GrantRequest.Settings.Alerts {
        let configuration = DirectWatchDexcomProfile(configuredSetup: setup)
        return .init(isMgDl: configuration.isMgDl, urgentLowSchedule: configuration.urgentLowSchedule, lowSchedule: configuration.lowSchedule)
    }

    func forgetSavedPeripheral() { recovery.peripheralID = nil }

    func clearLastCompletedCycle() { recovery.lastCycleCompletedAt = nil }

    // MARK: - App lifecycle

    func restoreInactiveConnection() {
        // Restore only to cancel any OS-held connection left across a process restart.
        openCentral()
    }

    private func openCentral() {
        central = CBCentralManager(delegate: self, queue: .main, options: [CBCentralManagerOptionRestoreIdentifierKey: DirectWatchCompatibility.centralRestorationIdentifier])
    }

    func start() {
        if central == nil {
            status = TextsDirectWatch.waitingTransmitter
            openCentral()
        } else if central?.state == .poweredOn { connect() }
    }

    func stop() {
        loggedDiscoveryCandidates.removeAll()
        clearBackfill()
        backfillCharacteristic = nil
        cancelTimer(&timeout)
        cancelTimer(&connectionTimeout)
        cancelTimer(&recoveryCallbackTimeout)
        cancelTimer(&discoveryFallbackTimeout)
        discoveryFallbackStartedAt = nil
        pendingRecovery = nil
        savedPeripheralRetryCount = 0
        failedConnectionAttempts = 0
        connectionIsActive = false
        connectionRequestBlocked = false
        lastRequestUsedDelayOption = false
        recovery.connectionRequestedAt = nil
        central?.stopScan()
        if let peripheral { central?.cancelPeripheralConnection(peripheral) }
        peripheral = nil
        auth = nil
        control = nil
        authStream = nil
        g7AuthSession?.resetForConnection()
        status = TextsDirectWatch.collectionOff
    }

    func foreground() { isForeground = true }

    func background() {
        isForeground = false
        cancelTimer(&connectionTimeout)
        if discoveryFallbackStartedAt != nil { finishDiscoveryFallback(reason: "Watch app backgrounded") }
    }

    func stopScanning() { central?.stopScan() }

    private func save() -> Bool { delegate?.save() == true }

    private func log(_ message: String) { delegate?.log(message) }

    // MARK: - Connection and recovery

    func connect() {
        guard let central, central.state == .poweredOn, collectionIsEnabled, !storageFailed, !g7AuthenticationBlocked, !connectionRequestBlocked else { return }
        if pendingRecovery != nil {
            if let peripheral {
                if peripheral.state == .disconnected { completePendingRecovery(for: peripheral) }
                else if isForeground && recoveryCallbackTimeout == nil { awaitPendingCancellation(of: peripheral, checksRemaining: 3) }
            }
            return
        }
        if let discoveryFallbackStartedAt {
            if !isForeground || Date().timeIntervalSince(discoveryFallbackStartedAt) >= DirectWatchDexcomCollectionPolicy.discoveryFallbackLimit {
                finishDiscoveryFallback(reason: isForeground ? "discovery window elapsed" : "Watch app backgrounded")
            } else if !central.isScanning {
                central.scanForPeripherals(withServices: [advertisement])
                log("Resumed foreground discovery fallback, saved peripheral retained")
            }
            return
        }
        if let peripheral, peripheral.state == .connected {
            if !connectionIsActive { centralManager(central, didConnect: peripheral) }
            return
        }
        if let peripheral, peripheral.state == .connecting {
            if recovery.connectionRequestedAt == nil {
                recovery.connectionRequestedAt = .now
                _ = save()
            }
            let action = DirectWatchDexcomCollectionPolicy.pendingRecovery(startedAt: recovery.connectionRequestedAt, now: .now,
                                                                     isForeground: isForeground, savedRetryCount: savedPeripheralRetryCount)
            if action == .wait { scheduleConnectionTimeout(for: peripheral) }
            else { beginPendingRecovery(action, for: peripheral) }
            return
        }
        if let peripheralID = recovery.peripheralID, let known = central.retrievePeripherals(withIdentifiers: [peripheralID]).first {
            peripheral = known
            known.delegate = self
            if known.state == .connected { centralManager(central, didConnect: known) }
            else { requestConnection(to: known) }
            log("Pending reconnect to saved Watch peripheral")
        } else if !central.isScanning {
            central.scanForPeripherals(withServices: [advertisement])
            log("Scanning for transmitter, saved peripheral available=\(recovery.peripheralID != nil), isScanning=\(central.isScanning)")
        }
    }

    private func cancelTimer(_ timer: inout Timer?) {
        timer?.invalidate()
        timer = nil
    }

    private func scheduleConnectionTimeout(for target: CBPeripheral) {
        cancelTimer(&connectionTimeout)
        // Pending connects survive suspension. Timers are only useful in the foreground.
        // Background recovery is checked on an actual wake, never by a suspended Timer.
        guard isForeground, let startedAt = recovery.connectionRequestedAt else { return }
        let remaining = max(0.1, DirectWatchDexcomCollectionPolicy.pendingConnectionLimit - Date().timeIntervalSince(startedAt))
        connectionTimeout = scheduleDirectWatchTimer(after: remaining) { [weak self, weak target] in
            guard let self, let target, self.peripheral === target, target.state == .connecting else { return }
            self.connect()
        }
    }

    private func requestConnection(to target: CBPeripheral) {
        guard collectionIsEnabled, let central, central.state == .poweredOn, let configuration, !storageFailed, !g7AuthenticationBlocked, !connectionRequestBlocked else { return }
        // Background callbacks and foreground refreshes may both reach this path.
        // Never replace a queued delayed connection or reset its recovery deadline.
        guard target.state == .disconnected else {
            if target.state == .connecting {
                if recovery.connectionRequestedAt == nil {
                    recovery.connectionRequestedAt = .now
                    _ = save()
                }
                scheduleConnectionTimeout(for: target)
            }
            return
        }
        let delay = recovery.delayOptionUnavailable ? 0 : DirectWatchDexcomCollectionPolicy.reconnectDelay(family: configuration.transmitterFamily,
                                                              completedAt: recovery.lastCycleCompletedAt,
                                                              failedAttempts: failedConnectionAttempts, now: .now)
        recovery.connectionRequestedAt = Date().addingTimeInterval(delay)
        guard save() else { return }
        status = delay > 0 ? TextsDirectWatch.waitingCycle : TextsDirectWatch.connectingSaved
        log("BLE reconnect queued, delay=\(Int(ceil(delay)))s, failedAttempts=\(failedConnectionAttempts), foreground=\(isForeground), authentication retained")
        lastRequestUsedDelayOption = delay > 0
        // Use integral seconds. If this Watch rejects the option, didFailToConnect
        // disables it and retries once with no options rather than repeating the request.
        central.connect(target, options: delay > 0 ? [CBConnectPeripheralOptionStartDelayKey: NSNumber(value: Int(ceil(delay)))] : nil)
        scheduleConnectionTimeout(for: target)
    }

    private func beginPendingRecovery(_ action: DirectWatchDexcomCollectionPolicy.PendingRecovery, for target: CBPeripheral) {
        guard action != .wait, pendingRecovery == nil else { return }
        cancelTimer(&connectionTimeout)
        pendingRecovery = action
        let pendingAge = recovery.connectionRequestedAt.map { Int(Date().timeIntervalSince($0)) } ?? -1
        recovery.connectionRequestedAt = nil
        _ = save()
        status = action == .retrySavedPeripheral ? TextsDirectWatch.retryingSaved : TextsDirectWatch.checkingDiscovery
        log("Pending connection stale, age=\(pendingAge)s, action=\(action), savedRetries=\(savedPeripheralRetryCount), foreground=\(isForeground), saved peripheral retained")
        central?.cancelPeripheralConnection(target)
        awaitPendingCancellation(of: target, checksRemaining: 3)
    }

    private func awaitPendingCancellation(of target: CBPeripheral, checksRemaining: Int) {
        recoveryCallbackTimeout?.invalidate()
        recoveryCallbackTimeout = scheduleDirectWatchTimer(after: 3) { [weak self, weak target] in
            guard let self, let target, self.peripheral === target, self.pendingRecovery != nil else { return }
            self.recoveryCallbackTimeout = nil
            if target.state == .disconnected {
                self.completePendingRecovery(for: target)
            } else if !self.isForeground {
                self.log("Pending cancellation recovery deferred until foreground, saved peripheral retained")
            } else if checksRemaining > 1 {
                self.log("Waiting for saved peripheral cancellation, state=\(target.state.rawValue)")
                self.central?.cancelPeripheralConnection(target)
                self.awaitPendingCancellation(of: target, checksRemaining: checksRemaining - 1)
            } else {
                // A missing CoreBluetooth cancellation callback must not require a Watch reboot.
                self.log("Saved peripheral cancellation did not finish, recreating central manager and retaining identifier")
                self.recoveryCallbackTimeout = nil
                self.pendingRecovery = nil
                self.peripheral = nil
                self.connectionIsActive = false
                self.recovery.connectionRequestedAt = nil
                self.central = nil
                self.delegate?.start()
            }
        }
    }

    private func completePendingRecovery(for target: CBPeripheral) {
        guard let action = pendingRecovery, peripheral === target else { return }
        cancelTimer(&recoveryCallbackTimeout)
        pendingRecovery = nil
        if action == .discoverInForeground && isForeground,
           let central, central.state == .poweredOn, recovery.peripheralID != nil {
            startDiscoveryFallback(using: central)
        } else {
            savedPeripheralRetryCount += 1
            status = TextsDirectWatch.retryingSaved
            log("Retrying saved peripheral, attempt=\(savedPeripheralRetryCount), foreground=\(isForeground)")
            requestConnection(to: target)
        }
    }

    private func startDiscoveryFallback(using central: CBCentralManager) {
        peripheral = nil
        discoveryFallbackStartedAt = .now
        status = TextsDirectWatch.scanningRetained
        central.scanForPeripherals(withServices: [advertisement])
        log("Foreground discovery fallback started, saved peripheral retained, isScanning=\(central.isScanning)")
        discoveryFallbackTimeout?.invalidate()
        discoveryFallbackTimeout = scheduleDirectWatchTimer(after: DirectWatchDexcomCollectionPolicy.discoveryFallbackLimit) { [weak self] in
            self?.finishDiscoveryFallback(reason: "discovery window elapsed")
        }
    }

    private func finishDiscoveryFallback(reason: String) {
        guard discoveryFallbackStartedAt != nil else { return }
        cancelTimer(&discoveryFallbackTimeout)
        discoveryFallbackStartedAt = nil
        central?.stopScan()
        savedPeripheralRetryCount = 0
        guard let central, central.state == .poweredOn, let peripheralID = recovery.peripheralID,
              let known = central.retrievePeripherals(withIdentifiers: [peripheralID]).first else {
            status = TextsDirectWatch.waitingDiscovery
            log("Discovery fallback ended (\(reason)), saved peripheral unavailable to CoreBluetooth")
            if isForeground { connect() }
            return
        }
        peripheral = known
        known.delegate = self
        status = TextsDirectWatch.reconnectingSaved
        log("Discovery fallback ended (\(reason)), reconnecting saved peripheral")
        if known.state == .connected { centralManager(central, didConnect: known) }
        else { requestConnection(to: known) }
    }

    /// Forget only this app's cached peripheral target. The Watch's system bond is managed by watchOS.
    // Automatic recovery keeps the saved target and authentication. This user-requested path
    // intentionally rediscovers the peripheral and, for G7, clears this slot's saved key.
    @discardableResult func resetBluetoothConnection() -> Bool {
        loggedDiscoveryCandidates.removeAll()
        clearBackfill()
        backfillCharacteristic = nil
        lastBackfillReadingID = nil
        deferredBackfillWindows.removeAll()
        cancelTimer(&connectionTimeout)
        cancelTimer(&recoveryCallbackTimeout)
        cancelTimer(&discoveryFallbackTimeout)
        pendingRecovery = nil
        discoveryFallbackStartedAt = nil
        savedPeripheralRetryCount = 0
        failedConnectionAttempts = 0
        connectionIsActive = false
        recovery.lastCycleCompletedAt = nil
        let recreateCentral = connectionRequestBlocked
        connectionRequestBlocked = false
        recovery.connectionRequestedAt = nil
        cancelTimer(&timeout)
        central?.stopScan()
        let previous = peripheral
        peripheral = nil
        recovery.peripheralID = nil
        auth = nil
        control = nil
        authStream = nil
        if configuration?.transmitterFamily == .g7 {
            // This explicit action intentionally clears this Watch slot's confirmed key so an
            // unused or reset G7 slot can run ownership bootstrap again.
            g7AuthSession?.clearPersistedAuthentication()
            log("Cleared saved G7 Watch authentication for pair again")
        } else { g7AuthSession?.resetForConnection() }
        g7AuthenticationBlocked = false
        clock = nil
        if let previous { central?.cancelPeripheralConnection(previous) }
        if recreateCentral { central = nil }
        guard save() else { return false }
        status = TextsDirectWatch.scanningToPair
        log("User requested Reset connection, cleared saved Watch peripheral and starting discovery")
        if central == nil { delegate?.start() }
        else { connect() }
        return true
    }

    // MARK: - CoreBluetooth callbacks

    func centralManagerDidUpdateState(_ central: CBCentralManager) {
        guard central === self.central else { return }
        guard !isPaused else {
            status = TextsDirectWatch.paused
            return
        }
        log("Bluetooth state=\(central.state.rawValue)")
        if central.state == .poweredOn { connect() }
        else {
            connectionIsActive = false
            status = String(format: TextsDirectWatch.bluetoothUnavailableFormat, central.state.rawValue)
        }
    }

    func centralManager(_ central: CBCentralManager, willRestoreState dict: [String: Any]) {
        guard self.central == nil || central === self.central else { return }
        guard collectionIsEnabled else {
            for restored in (dict[CBCentralManagerRestoredStatePeripheralsKey] as? [CBPeripheral]) ?? [] {
                central.cancelPeripheralConnection(restored)
            }
            return
        }
        guard let restored = (dict[CBCentralManagerRestoredStatePeripheralsKey] as? [CBPeripheral])?.first,
              restored.identifier == recovery.peripheralID else { return }
        peripheral = restored
        restored.delegate = self
        log("CoreBluetooth restored saved peripheral, state=\(restored.state.rawValue), pendingAge=\(recovery.connectionRequestedAt.map { Int(Date().timeIntervalSince($0)) } ?? -1)s")
        if restored.state == .connecting {
            if recovery.connectionRequestedAt == nil { recovery.connectionRequestedAt = .now }
            scheduleConnectionTimeout(for: restored)
        }
        if restored.state == .connected && central.state == .poweredOn { self.centralManager(central, didConnect: restored) }
    }

    func centralManager(_ central: CBCentralManager, didDiscover peripheral: CBPeripheral, advertisementData: [String: Any], rssi RSSI: NSNumber) {
        guard central === self.central else { return }
        guard collectionIsEnabled, let configuration, self.peripheral == nil else { return }
        let expected = configuration.transmitterFamily == .g7
            ? configuration.transmitterID.uppercased()
            : "DEXCOM" + configuration.transmitterID.suffix(2).uppercased()
        let advertisedName = advertisementData[CBAdvertisementDataLocalNameKey] as? String
        let peripheralName = peripheral.name
        let advertisedMatches = advertisedName?.uppercased() == expected
        let peripheralMatches = peripheralName?.uppercased() == expected
        let nameMatches = advertisedMatches || peripheralMatches
        let connectable = (advertisementData[CBAdvertisementDataIsConnectable] as? NSNumber)?.boolValue
        if recovery.peripheralID == nil {
            let advertised = advertisedName.map { String(reflecting: $0) } ?? "nil"
            let reported = peripheralName.map { String(reflecting: $0) } ?? "nil"
            let names = "expected=\(String(reflecting: expected)), advertised=\(advertised), peripheral=\(reported)"
            // Repeated scans can return the same candidates. Keep the issue report useful.
            if nameMatches || (loggedDiscoveryCandidates.count < 16 && loggedDiscoveryCandidates.insert(names).inserted) {
                log("Dexcom discovery candidate: \(names), advertisedMatches=\(advertisedMatches), peripheralMatches=\(peripheralMatches), nameMatches=\(nameMatches), RSSI=\(RSSI), connectable=\(connectable.map { $0 ? "true" : "false" } ?? "unknown")")
            }
        }
        guard nameMatches else { return }
        let previousPeripheralID = recovery.peripheralID
        recovery.peripheralID = peripheral.identifier
        guard save() else {
            recovery.peripheralID = previousPeripheralID
            return
        }
        cancelTimer(&discoveryFallbackTimeout)
        discoveryFallbackStartedAt = nil
        savedPeripheralRetryCount = 0
        self.peripheral = peripheral
        peripheral.delegate = self
        central.stopScan()
        requestConnection(to: peripheral)
        status = TextsDirectWatch.connectingTransmitter
        log("Discovered transmitter, RSSI=\(RSSI), connectable=\(connectable.map { $0 ? "true" : "false" } ?? "unknown")")
    }

    func centralManager(_ central: CBCentralManager, didConnect peripheral: CBPeripheral) {
        guard central === self.central else { return }
        guard self.peripheral === peripheral, collectionIsEnabled else {
            central.cancelPeripheralConnection(peripheral)
            return
        }
        guard !connectionIsActive else {
            log("Duplicate connected callback ignored")
            return
        }
        connectionIsActive = true
        cycleCompletedThisConnection = false
        clearBackfill()
        backfillCharacteristic = nil
        cancelTimer(&connectionTimeout)
        cancelTimer(&recoveryCallbackTimeout)
        pendingRecovery = nil
        savedPeripheralRetryCount = 0
        recovery.connectionRequestedAt = nil
        delegate?.recordConfiguredConnection(at: Date())
        _ = save()
        auth = nil
        control = nil
        authStream = nil
        authSent = false
        challengeSent = false
        g7Authenticated = false
        g7GlucoseRequested = false
        g7AuthSession?.resetForConnection()
        clock = nil
        status = TextsDirectWatch.authenticating
        log("Connected, family=\(configuration?.transmitterFamily.rawValue ?? "none"), slot=\(configuration?.slot ?? 0)")
        peripheral.discoverServices([service])
        delegate?.sync()
        timeout?.invalidate()
        timeout = scheduleDirectWatchTimer(after: 75) { [weak self] in
            guard let self else { return }
            self.log("Connection setup/read timed out")
            self.status = TextsDirectWatch.transmitterTimeout
            self.central?.cancelPeripheralConnection(peripheral)
        }
    }

    func centralManager(_ central: CBCentralManager, didDisconnectPeripheral peripheral: CBPeripheral, error: Error?) {
        guard central === self.central else { return }
        guard self.peripheral === peripheral else { return }
        connectionIsActive = false
        if pendingRecovery != nil {
            log("Saved peripheral cancellation completed, callback=disconnect")
            completePendingRecovery(for: peripheral)
            return
        }
        cancelTimer(&connectionTimeout)
        recovery.connectionRequestedAt = nil
        cancelTimer(&timeout)
        finishBackfill(disconnect: false)
        backfillCharacteristic = nil
        if let error {
            let detail = error as NSError
            log("Disconnected: \(detail.localizedDescription), domain=\(detail.domain), code=\(detail.code)")
        } else { log("Disconnected: normal") }
        auth = nil
        control = nil
        authStream = nil
        g7AuthSession?.resetForConnection()
        if collectionIsEnabled && !storageFailed {
            if !cycleCompletedThisConnection { failedConnectionAttempts = min(failedConnectionAttempts + 1, 5) }
            status = TextsDirectWatch.waitingNextReading
            if !g7AuthenticationBlocked { requestConnection(to: peripheral) }
        }
        delegate?.sync()
    }

    func centralManager(_ central: CBCentralManager, didFailToConnect peripheral: CBPeripheral, error: Error?) {
        guard central === self.central else { return }
        guard self.peripheral === peripheral else { return }
        if pendingRecovery != nil {
            log("Saved peripheral cancellation completed, callback=connect failure")
            completePendingRecovery(for: peripheral)
            return
        }
        cancelTimer(&connectionTimeout)
        if let error {
            let detail = error as NSError
            log("Connect failed: \(detail.localizedDescription), domain=\(detail.domain), code=\(detail.code)")
        } else { log("Connect failed without error") }
        recovery.connectionRequestedAt = nil
        guard collectionIsEnabled, !storageFailed, !g7AuthenticationBlocked else { return }
        let detail = error as NSError?
        if detail?.domain == CBErrorDomain && detail?.code == CBError.invalidParameters.rawValue {
            switch DirectWatchDexcomCollectionPolicy.invalidConnectionRecovery(usedDelayOption: lastRequestUsedDelayOption) {
            case .retryWithoutOptions:
                recovery.delayOptionUnavailable = true
                lastRequestUsedDelayOption = false
                log("Watch rejected delayed connection option, disabled persistently, retrying saved peripheral once without options")
                guard save() else { return }
                requestConnection(to: peripheral)
            case .stopInvalidRequest:
                connectionRequestBlocked = true
                _ = save()
                status = TextsDirectWatch.bluetoothRejected
                log("Plain connection request rejected, automatic retries stopped to prevent an invalid-request loop")
            }
            delegate?.sync()
            return
        }
        savedPeripheralRetryCount += 1
        failedConnectionAttempts = min(failedConnectionAttempts + 1, 5)
        status = TextsDirectWatch.retryingSaved
        log("Saved peripheral connection failed, retry=\(savedPeripheralRetryCount), identifier retained")
        requestConnection(to: peripheral)
    }

    func peripheral(_ peripheral: CBPeripheral, didDiscoverServices error: Error?) {
        guard self.peripheral === peripheral else { return }
        if let error {
            fail(error)
            return
        }
        for service in peripheral.services ?? [] where service.uuid == self.service {
            peripheral.discoverCharacteristics(configuration?.transmitterFamily == .g7
                ? [authUUID, controlUUID, authStreamUUID, backfillUUID] : [authUUID, controlUUID, backfillUUID], for: service)
        }
    }

    func peripheral(_ peripheral: CBPeripheral, didDiscoverCharacteristicsFor service: CBService, error: Error?) {
        guard self.peripheral === peripheral else { return }
        if let error {
            fail(error)
            return
        }
        for characteristic in service.characteristics ?? [] {
            if characteristic.uuid == authUUID { auth = characteristic }
            if characteristic.uuid == controlUUID { control = characteristic }
            if characteristic.uuid == authStreamUUID { authStream = characteristic }
            if characteristic.uuid == backfillUUID { backfillCharacteristic = characteristic }
        }
        if configuration?.transmitterFamily == .g7 {
            if let auth, let authStream, control != nil {
                g7AuthSession?.configure(receiveAuthentication: auth, authStream: authStream)
            }
        } else if let auth, control != nil { peripheral.setNotifyValue(true, for: auth) }
    }

    func peripheral(_ peripheral: CBPeripheral, didUpdateNotificationStateFor characteristic: CBCharacteristic, error: Error?) {
        guard collectionIsEnabled, self.peripheral === peripheral, let configuration else { return }
        if characteristic.uuid == backfillUUID {
            guard let backfill else { return }
            guard error == nil, characteristic.isNotifying else {
                log("Dexcom history subscription failed")
                finishBackfill()
                return
            }
            guard !backfillRequestSent else { return }
            let request: Data
            if configuration.transmitterFamily == .g6, let clock {
                g6BackfillStream = DexcomBackfillStream()
                request = DexcomBackfillTxMessage(startTime: backfill.window.lowerBound, endTime: backfill.window.upperBound,
                                                 transmitterStartDate: clock.epoch, padding: 0).data
            } else if let g7Request = backfill.g7Request() {
                request = g7Request
            } else {
                finishBackfill()
                return
            }
            backfillRequestSent = true
            write(request, to: control)
            return
        }
        if let error {
            fail(error)
            return
        }
        guard characteristic.isNotifying else { return }
        if configuration.transmitterFamily == .g7 {
            if characteristic.uuid == authUUID || characteristic.uuid == authStreamUUID {
                g7AuthSession?.notificationStateUpdated(for: characteristic)
            } else if characteristic.uuid == controlUUID, g7Authenticated {
                requestG7GlucoseIfReady()
            }
            return
        }
        if characteristic.uuid == authUUID && !authSent {
            authSent = true
            guard let slot = DexcomG6BluetoothSlot(rawValue: configuration.slot) else { return }
            write(AuthRequestTxMessage(slot: slot).data, to: auth)
        } else if characteristic.uuid == controlUUID {
            write(DexcomG6WatchProtocol.command(0x24), to: control)
        }
    }

    func peripheral(_ peripheral: CBPeripheral, didWriteValueFor characteristic: CBCharacteristic, error: Error?) {
        guard self.peripheral === peripheral else { return }
        if let error { fail(error) }
    }

    func peripheral(_ peripheral: CBPeripheral, didUpdateValueFor characteristic: CBCharacteristic, error: Error?) {
        guard collectionIsEnabled, self.peripheral === peripheral, let configuration else { return }
        if let error {
            fail(error)
            return
        }
        guard let data = characteristic.value, let opcode = data.first else { return }
        if characteristic.uuid == backfillUUID {
            guard let backfill else { return }
            if configuration.transmitterFamily == .g6 { g6BackfillStream?.push(data) }
            else if let reading = backfill.reading(fromG7: data) { g7BackfillReadings[reading.id] = reading }
            return
        }
        log("Received opcode=\(String(format: "%02X", opcode)), bytes=\(data.count)")
        if configuration.transmitterFamily == .g7 {
            if characteristic.uuid == authUUID { g7AuthSession?.receiveAuthentication(data) }
            else if characteristic.uuid == authStreamUUID { g7AuthSession?.receiveAuthStream(data) }
            else if characteristic.uuid == controlUUID { receiveG7Glucose(data, configuration: configuration) }
            return
        }
        if characteristic.uuid == authUUID {
            if opcode == 3, data.count >= 17, !challengeSent,
               let hash = DexcomG6WatchProtocol.challengeHash(transmitterID: configuration.transmitterID, challenge: data.subdata(in: 9..<17)) {
                challengeSent = true
                write(Data([4]) + hash, to: auth)
            } else if opcode == 5, data.count >= 3 {
                guard data[1] == 1 else {
                    status = TextsDirectWatch.g6AuthRejected
                    log(status)
                    return
                }
                if data[2] == 2 {
                    status = TextsDirectWatch.acceptPairing
                    write(Data([6, 60]), to: auth)
                    write(Data([7]), to: auth)
                } else if let control { peripheral.setNotifyValue(true, for: control) }
            } else if opcode == 8, let control { peripheral.setNotifyValue(true, for: control) }
            return
        }
        guard characteristic.uuid == controlUUID else { return }
        if opcode == DexcomTransmitterOpCode.glucoseBackfillRx.rawValue, data.count >= 20,
           DexcomG6WatchProtocol.hasValidCRC(data), let backfillTimer {
            // Let any already queued history notifications arrive before closing the link.
            backfillTimer.fireDate = min(backfillTimer.fireDate, Date.now.addingTimeInterval(1))
            return
        }
        if cycleCompletedThisConnection { return }
        if opcode == 0x25, data.count >= 12, DexcomG6WatchProtocol.hasValidCRC(data),
           let seconds = DexcomWatchProtocol.uint32(data, at: 2), let start = DexcomWatchProtocol.uint32(data, at: 6),
           start > 0, start <= seconds, seconds <= UInt32(Int32.max) {
            clock = (seconds, start, Date().addingTimeInterval(-Double(seconds)))
            write(DexcomG6WatchProtocol.command(0x30), to: control)
        } else if let glucose = DexcomG6WatchProtocol.glucose(data), let clock,
                  glucose.seconds <= clock.seconds + 60, glucose.seconds >= clock.start {
            let reading = DirectWatchReading(transmitterID: configuration.transmitterID, sensorStartCounter: clock.start,
                                         sensorStartDate: clock.epoch.addingTimeInterval(Double(clock.start)),
                                         transmitterSeconds: glucose.seconds,
                                         measuredAt: clock.epoch.addingTimeInterval(Double(glucose.seconds)), mgDl: glucose.value, state: glucose.state)
            let usable = reading.belongs(to: configuration)
            if !usable {
                status = String(format: TextsDirectWatch.g6StateFormat, Int(glucose.state))
                log("No usable reading: state=\(glucose.state), session match=\(abs(reading.sensorStartDate.timeIntervalSince(configuration.sensorStartDate)) <= 120)")
            }
            recovery.lastCycleCompletedAt = .now
            completeCurrentReading(usable ? reading : nil)
        }
    }

    private func write(_ data: Data, to characteristic: CBCharacteristic?) {
        guard collectionIsEnabled, let peripheral, let characteristic else { return }
        log("Sending opcode=\(String(format: "%02X", data.first ?? 0))")
        peripheral.writeValue(data, for: characteristic, type: .withResponse)
    }

    // MARK: - G7 authentication transport

    /// Reuse the phone's G7 authentication implementation. Only this Watch slot's keys are
    /// reset by the explicit Reset connection action. Ordinary reconnects retain ownership.
    func applyConfiguration() {
        guard let configuration, configuration.transmitterFamily == .g7,
              let slot = DexcomG7BluetoothSlot(rawValue: configuration.slot) else {
            g7AuthSession = nil
            return
        }
        let session = DexcomG7AuthSession(transmitterID: configuration.transmitterID,
                                         pairingCode: configuration.pairingCode, bluetoothSlot: slot)
        session.transport = self
        g7AuthSession = session
        g7AuthenticationBlocked = false
        log("G7 authentication prepared for slot \(configuration.slot)")
    }

    func updateCredentials(for setup: DirectWatchConfiguredSetup?) {
        g7AuthSession?.updatePairingCode(setup.map(DirectWatchDexcomProfile.init(configuredSetup:))?.pairingCode)
    }

    private func requestG7GlucoseIfReady() {
        guard g7Authenticated, !g7GlucoseRequested, let control, control.isNotifying else { return }
        g7GlucoseRequested = true
        // Primary G7 data requests are a bare 0x4E byte, without the G6 CRC.
        write(Data([0x4E]), to: control)
    }

    private func receiveG7Glucose(_ data: Data, configuration: DirectWatchConfiguration) {
        if data.first == DexcomTransmitterOpCode.backfillFinished.rawValue {
            if backfillRequestSent, data.count >= 3 { finishBackfill() }
            return
        }
        guard data.first == 0x4E, !cycleCompletedThisConnection else { return }
        let reading = DexcomG7WatchProtocol.reading(data, configuration: configuration)
        if reading == nil { log("G7 reading rejected: status=\(data.count > 1 ? data[1] : 0), state=\(data.count > 14 ? data[14] : 0), invalid or mismatched session") }
        completeCurrentReading(reading)
    }

    private func completeCurrentReading(_ reading: DirectWatchReading?) {
        cycleCompletedThisConnection = true
        failedConnectionAttempts = 0
        guard let peripheral else { return }
        if let reading, let live = reading.asDirectWatchBgReading() {
            let context = delegate?.configuredBackfillContext(for: live.physicalSensorSessionId)
            delegate?.acceptConfiguredReading(live)
            if configuration?.transmitterFamily == .g6 { _ = save() }
            deferredBackfillWindows = deferredBackfillWindows.filter { $0.value > .now }
            if let backfillCharacteristic, collectionIsEnabled, !storageFailed,
               lastBackfillReadingID != live.id, let context,
               let gap = DexcomWatchBackfill(liveReading: reading, collectionStartedAt: context.startedAt,
                                             storedReadingTimes: context.readingTimes,
                                             deferredWindows: Set(deferredBackfillWindows.keys)) {
                // Retry a gap on a later current sample if the previous response left it open.
                lastBackfillReadingID = live.id
                backfill = gap
                cancelTimer(&timeout)
                backfillTimer = scheduleDirectWatchTimer(after: 10) { [weak self] in self?.finishBackfill() }
                log("Dexcom Watch history requested, from=\(gap.window.lowerBound.ISO8601Format()), through=\(gap.window.upperBound.ISO8601Format())")
                peripheral.setNotifyValue(true, for: backfillCharacteristic)
                return
            }
        } else if configuration?.transmitterFamily == .g6 {
            _ = save()
        }
        central?.cancelPeripheralConnection(peripheral)
    }

    private func finishBackfill(disconnect: Bool = true) {
        guard let backfill else { return }
        let recovered = g6BackfillStream.map { backfill.readings(fromG6: $0) } ?? Array(g7BackfillReadings.values)
        clearBackfill()
        if collectionIsEnabled, let configuration, backfill.liveReading.belongs(to: configuration) {
            let sorted = recovered.sorted(by: { $0.timeStamp < $1.timeStamp })
            var storedCount = 0
            for reading in sorted {
                if delegate?.acceptConfiguredReading(reading) == true { storedCount += 1 }
            }
            // A duplicate-only reply can otherwise keep newer gaps ahead of every older one.
            if storedCount == 0 { deferredBackfillWindows[backfill.window] = Date.now.addingTimeInterval(15 * 60) }
            log("Dexcom Watch history finished, decoded=\(sorted.count), stored=\(storedCount), first=\(sorted.first?.timeStamp.ISO8601Format() ?? "none"), last=\(sorted.last?.timeStamp.ISO8601Format() ?? "none")")
        }
        if disconnect, let peripheral { central?.cancelPeripheralConnection(peripheral) }
    }

    private func clearBackfill() {
        cancelTimer(&backfillTimer)
        backfill = nil
        backfillRequestSent = false
        g6BackfillStream = nil
        g7BackfillReadings.removeAll(keepingCapacity: true)
    }

    func authSessionSetNotifyValue(_ enabled: Bool, for characteristic: CBCharacteristic) {
        guard collectionIsEnabled else { return }
        peripheral?.setNotifyValue(enabled, for: characteristic)
    }

    @discardableResult func authSessionWrite(_ data: Data, to characteristic: CBCharacteristic,
                                             type: CBCharacteristicWriteType) -> Bool {
        guard collectionIsEnabled, let peripheral, peripheral.state == .connected else { return false }
        peripheral.writeValue(data, for: characteristic, type: type)
        return true
    }

    func authSessionDidAuthenticate() {
        guard collectionIsEnabled else { return }
        g7Authenticated = true
        status = TextsDirectWatch.g7Requesting
        log(status)
        if let control {
            if control.isNotifying { requestG7GlucoseIfReady() }
            else { peripheral?.setNotifyValue(true, for: control) }
        }
    }

    func authSessionDidRejectPersistedKey() {
        guard collectionIsEnabled else { return }
        g7AuthenticationBlocked = true
        status = TextsDirectWatch.g7KeyRejected
        log(status)
        if let peripheral { central?.cancelPeripheralConnection(peripheral) }
    }

    func authSessionRequiresCleanReconnect() {
        guard collectionIsEnabled else { return }
        log("G7 ownership needs a clean reconnect")
        if let peripheral { central?.cancelPeripheralConnection(peripheral) }
    }

    func authSessionDidFail(_ message: String) {
        guard collectionIsEnabled else { return }
        status = TextsDirectWatch.g7AuthFailed
        log("G7 authentication: \(message)")
    }

    func authSessionDidProgress(_ message: String) {
        guard collectionIsEnabled else { return }
        // Detailed protocol progress stays in the log. The visible state uses the Watch language.
        status = TextsDirectWatch.authenticating
        log(message)
    }

    func authSessionSchedule(after delay: TimeInterval, _ action: @escaping () -> Void) {
        DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self] in
            guard self?.collectionIsEnabled == true else { return }
            action()
        }
    }

    private func fail(_ error: Error) {
        let detail = error as NSError
        status = String(format: TextsDirectWatch.bluetoothErrorFormat, detail.localizedDescription)
        log("\(status), domain=\(detail.domain), code=\(detail.code)")
        if detail.domain == CBErrorDomain && (detail.code == CBError.Code.leGattNearBackgroundNotificationLimit.rawValue || detail.code == CBError.Code.leGattExceededBackgroundNotificationLimit.rawValue) {
            status = TextsDirectWatch.backgroundLimit
            log(status)
        }
        // Includes watchOS near/exceeded background-budget errors in the persistent journal.
    }
}

// These timers are installed on the main run loop, so the
// callback can stay synchronous with the Bluetooth state it inspects.
@MainActor func scheduleDirectWatchTimer(after interval: TimeInterval, action: @escaping @MainActor @Sendable () -> Void) -> Timer {
    Timer.scheduledTimer(withTimeInterval: interval, repeats: false) { _ in
        MainActor.assumeIsolated { action() }
    }
}
