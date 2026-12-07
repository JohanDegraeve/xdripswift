import CoreBluetooth
import Foundation

#if os(iOS)
import UIKit
#elseif os(watchOS)
import WatchKit
#endif

enum DirectWatchBLEProbe {
    private static let characteristicID = CBUUID(string: "57F160DA-949E-4CDA-ACB6-3875FBFA2030")

    private static func status(_ error: Error?) -> String {
        guard let error else { return "success" }
        let failure = error as NSError
        return "\(failure.domain) code \(failure.code)"
    }

    #if os(iOS)
    @MainActor
    final class Phone: NSObject, @preconcurrency CBPeripheralManagerDelegate {
        private let log: (String) -> Void
        private var manager: CBPeripheralManager?
        private var serviceID: CBUUID?
        private var service: CBMutableService?
        private var needsAdvertising = false
        private(set) var lastReceiptAt: Date?

        init(log: @escaping (String) -> Void) { self.log = log }

        func start(serviceID: UUID) {
            stop()
            self.serviceID = CBUUID(string: serviceID.uuidString)
            manager = CBPeripheralManager(delegate: self, queue: .main)
        }

        func stop() {
            let previousManager = manager
            manager = nil
            serviceID = nil
            lastReceiptAt = nil
            service = nil
            needsAdvertising = false
            guard let previousManager else { return }
            previousManager.delegate = nil
            if previousManager.state == .poweredOn {
                previousManager.stopAdvertising()
                previousManager.removeAllServices()
            }
            log("BLE probe advertising stopped")
        }

        func peripheralManagerDidUpdateState(_ peripheral: CBPeripheralManager) {
            guard peripheral === manager else { return }
            log("BLE probe peripheral manager state \(peripheral.state.rawValue)")
            if peripheral.state.rawValue < CBManagerState.poweredOff.rawValue {
                service = nil
                needsAdvertising = false
            }
            guard peripheral.state == .poweredOn, let serviceID else { return }
            // CoreBluetooth pauses advertising at poweredOff and retains the local GATT database.
            guard service == nil else {
                advertiseIfReady(using: peripheral)
                return
            }
            let service = CBMutableService(type: serviceID, primary: true)
            service.characteristics = [
                CBMutableCharacteristic(type: DirectWatchBLEProbe.characteristicID, properties: .write, value: nil, permissions: .writeable)
            ]
            self.service = service
            peripheral.add(service)
        }

        func peripheralManager(_ peripheral: CBPeripheralManager, didAdd service: CBService, error: Error?) {
            guard peripheral === manager, service.uuid == self.service?.uuid else { return }
            guard error == nil else {
                self.service = nil
                needsAdvertising = false
                log("BLE probe service publication failed with \(DirectWatchBLEProbe.status(error))")
                return
            }
            needsAdvertising = true
            advertiseIfReady(using: peripheral)
        }

        private func advertiseIfReady(using peripheral: CBPeripheralManager) {
            guard needsAdvertising, peripheral.state == .poweredOn, let service else { return }
            needsAdvertising = false
            guard !peripheral.isAdvertising else { return }
            peripheral.startAdvertising([CBAdvertisementDataServiceUUIDsKey: [service.uuid]])
        }

        func peripheralManagerDidStartAdvertising(_ peripheral: CBPeripheralManager, error: Error?) {
            guard peripheral === manager, service != nil else { return }
            if error != nil { needsAdvertising = true }
            log("BLE probe advertising result \(DirectWatchBLEProbe.status(error))")
        }

        func peripheralManager(_ peripheral: CBPeripheralManager, didReceiveWrite requests: [CBATTRequest]) {
            // CoreBluetooth expects one response to the first request, including for a rejected batch.
            guard let request = requests.first else { return }
            guard peripheral === manager, peripheral.state == .poweredOn else {
                peripheral.respond(to: request, withResult: .unlikelyError)
                return
            }
            guard requests.count == 1, request.characteristic.uuid == DirectWatchBLEProbe.characteristicID else {
                peripheral.respond(to: request, withResult: .writeNotPermitted)
                return
            }
            guard request.offset == 0 else {
                peripheral.respond(to: request, withResult: .invalidOffset)
                return
            }
            guard let bytes = request.value, bytes.count == MemoryLayout<UInt64>.size else {
                peripheral.respond(to: request, withResult: .invalidAttributeValueLength)
                return
            }

            let counter = bytes.reduce(UInt64(0)) { ($0 << 8) | UInt64($1) }
            lastReceiptAt = Date()
            peripheral.respond(to: request, withResult: .success)
            log("BLE probe \(counter) received with iPhone app \(applicationState)")
        }

        private var applicationState: String {
            switch UIApplication.shared.applicationState {
            case .active: return "active"
            case .inactive: return "inactive"
            case .background: return "background"
            @unknown default: return "unknown"
            }
        }
    }
    #elseif os(watchOS)
    @MainActor
    final class Watch: NSObject, @preconcurrency CBCentralManagerDelegate, @preconcurrency CBPeripheralDelegate {
        private let log: (String) -> Void
        private var manager: CBCentralManager?
        private var serviceID: CBUUID?
        private var peer: CBPeripheral?
        private var characteristic: CBCharacteristic?
        private var hasConnectedToPeer = false
        private var needsReconnect = false
        private var isForeground = false
        private var counter: UInt64 = 0
        private var inFlightCounter: UInt64?

        init(log: @escaping (String) -> Void) { self.log = log }

        func start(serviceID: UUID) -> Bool {
            guard WKApplication.shared().applicationState == .active else { return false }
            stop()
            isForeground = true
            self.serviceID = CBUUID(string: serviceID.uuidString)
            manager = CBCentralManager(delegate: self, queue: .main)
            return true
        }

        func stop() {
            background()
            let previousManager = manager
            let previousPeer = peer
            manager = nil
            serviceID = nil
            peer = nil
            clearLink()
            hasConnectedToPeer = false
            needsReconnect = false
            counter = 0
            previousManager?.delegate = nil
            previousPeer?.delegate = nil
            if let previousManager, previousManager.state == .poweredOn, let previousPeer {
                previousManager.cancelPeripheralConnection(previousPeer)
            }
        }

        func foreground() {
            isForeground = true
            scanIfActive()
        }

        private func scanIfActive() {
            guard let manager, manager.state == .poweredOn, canDiscover,
                  let serviceID, peer == nil, !manager.isScanning else { return }
            manager.scanForPeripherals(withServices: [serviceID], options: nil)
            log("BLE probe scanning for armed service")
        }

        func background() {
            isForeground = false
            if let manager, manager.isScanning {
                manager.stopScan()
            }
        }

        func sendProbe() {
            guard manager != nil else { return }
            counter &+= 1
            guard let peer, isCurrentLink(peer), let characteristic else {
                log("BLE probe \(counter) skipped because the link is unavailable")
                return
            }
            guard inFlightCounter == nil else {
                log("BLE probe \(counter) skipped because a write is in flight")
                return
            }

            var payload = counter.bigEndian
            inFlightCounter = counter
            peer.writeValue(Data(bytes: &payload, count: MemoryLayout<UInt64>.size), for: characteristic, type: .withResponse)
            log("BLE probe \(counter) sent with Watch app \(applicationState)")
        }

        private var applicationState: String {
            switch WKApplication.shared().applicationState {
            case .active: return "active"
            case .inactive: return "inactive"
            case .background: return "background"
            @unknown default: return "unknown"
            }
        }

        private var canDiscover: Bool {
            isForeground && WKApplication.shared().applicationState == .active
        }

        private func isCurrentLink(_ peripheral: CBPeripheral) -> Bool {
            manager?.state == .poweredOn && peer === peripheral && peripheral.state == .connected
        }

        private func connect(_ peripheral: CBPeripheral, using central: CBCentralManager) {
            central.connect(peripheral, options: [CBConnectPeripheralOptionEnableAutoReconnect: true])
        }

        private func clearLink() {
            characteristic = nil
            inFlightCounter = nil
        }

        private func reconnectIfReady(using central: CBCentralManager) {
            guard needsReconnect, central.state == .poweredOn, let peer, peer.state == .disconnected else { return }
            needsReconnect = false
            connect(peer, using: central)
        }

        func centralManagerDidUpdateState(_ central: CBCentralManager) {
            guard central === manager else { return }
            log("BLE probe central manager state \(central.state.rawValue)")
            guard central.state == .poweredOn else {
                clearLink()
                peer?.delegate = nil
                // CoreBluetooth invalidates discovered peripherals below the powered-off state.
                if central.state.rawValue < CBManagerState.poweredOff.rawValue {
                    peer = nil
                    hasConnectedToPeer = false
                    needsReconnect = false
                }
                return
            }
            reconnectIfReady(using: central)
            scanIfActive()
        }

        func centralManager(
            _ central: CBCentralManager,
            didDiscover peripheral: CBPeripheral,
            advertisementData: [String: Any],
            rssi: NSNumber
        ) {
            guard central === manager, central.state == .poweredOn, central.isScanning,
                  peer == nil, canDiscover else { return }
            peer = peripheral
            central.stopScan()
            connect(peripheral, using: central)
            log("BLE probe discovered peer and requested a connection")
        }

        func centralManager(_ central: CBCentralManager, didConnect peripheral: CBPeripheral) {
            guard central === manager, isCurrentLink(peripheral), let serviceID else { return }
            clearLink()
            hasConnectedToPeer = true
            needsReconnect = false
            peripheral.delegate = self
            peripheral.discoverServices([serviceID])
            log("BLE probe connected with Watch app \(applicationState) and discovering the service")
        }

        func centralManager(_ central: CBCentralManager, didFailToConnect peripheral: CBPeripheral, error: Error?) {
            guard central === manager, peer === peripheral else { return }
            needsReconnect = false
            if !hasConnectedToPeer {
                // The next foreground can scan again without a background retry loop.
                peer = nil
            }
            log("BLE probe connection failed with \(DirectWatchBLEProbe.status(error))")
        }

        func centralManager(
            _ central: CBCentralManager,
            didDisconnectPeripheral peripheral: CBPeripheral,
            timestamp: CFAbsoluteTime,
            isReconnecting: Bool,
            error: Error?
        ) {
            guard central === manager, peer === peripheral else { return }
            clearLink()
            peripheral.delegate = nil
            needsReconnect = !isReconnecting
            log("BLE probe disconnected with isReconnecting=\(isReconnecting) and \(DirectWatchBLEProbe.status(error))")
            reconnectIfReady(using: central)
        }

        func peripheral(_ peripheral: CBPeripheral, didDiscoverServices error: Error?) {
            guard isCurrentLink(peripheral) else { return }
            guard error == nil, let service = peripheral.services?.first(where: { $0.uuid == serviceID }) else {
                log("BLE probe service unavailable with discovery result \(DirectWatchBLEProbe.status(error))")
                return
            }
            peripheral.discoverCharacteristics([DirectWatchBLEProbe.characteristicID], for: service)
        }

        func peripheral(_ peripheral: CBPeripheral, didDiscoverCharacteristicsFor service: CBService, error: Error?) {
            guard isCurrentLink(peripheral), service.uuid == serviceID else { return }
            guard error == nil, let writable = service.characteristics?.first(where: {
                $0.uuid == DirectWatchBLEProbe.characteristicID && $0.properties.contains(.write)
            }) else {
                log("BLE probe writable characteristic unavailable with discovery result \(DirectWatchBLEProbe.status(error))")
                return
            }
            characteristic = writable
            log("BLE probe write characteristic ready")
        }

        func peripheral(_ peripheral: CBPeripheral, didWriteValueFor characteristic: CBCharacteristic, error: Error?) {
            guard isCurrentLink(peripheral), characteristic === self.characteristic, let inFlightCounter else { return }
            self.inFlightCounter = nil
            log("BLE probe \(inFlightCounter) ATT result \(DirectWatchBLEProbe.status(error))")
        }
    }
    #endif
}
