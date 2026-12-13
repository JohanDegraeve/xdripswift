//
//  CareSensDual.swift
//  xdrip
//

import Combine
import CoreBluetooth
import CoreData
import Foundation
import OSLog

extension Notification.Name {
    static let careSensReadingsImported = Notification.Name("careSensReadingsImported")
}

@objc(CareSensDualRegistration)
final class CareSensDualRegistration: NSManagedObject {
    @NSManaged var peripheralIdentifier: UUID
    @NSManaged var meterIdentifier: String
    @NSManaged var historyReviewed: Bool
    @NSManaged var lastSequence: Int32
    @NSManaged var lastRecordIdentifier: String?
    @NSManaged var deferredReadingIdentifiers: String?
    @NSManaged var lastSync: Date?

    static let entityName = "CareSensDualRegistration"
}

/// Owns the meter connection independently of the app's selected CGM.
@MainActor final class CareSensDual: NSObject, ObservableObject, @preconcurrency CBCentralManagerDelegate, @preconcurrency CBPeripheralDelegate {
    static let name = "CareSens Dual"

    enum Status: Equatable {
        case idle
        case scanning
        case connecting
        case syncing
        case waiting
        case reviewRequired
        case synced
        case failed(String)
    }

    struct NearbyMeter: Identifiable {
        let peripheral: CBPeripheral
        let name: String
        let rssi: Int
        var id: UUID { peripheral.identifier }
    }

    struct Review: Identifiable {
        let id = UUID()
        let readings: [CareSensReading]
        let sequence: UInt16?
        let recordIdentifier: String?
    }

    struct ImportSummary {
        var glucose = 0
        var ketones = 0
        var deferred = 0

        var importedCount: Int { glucose + ketones }
    }

    @Published private(set) var status = Status.idle
    @Published private(set) var nearbyMeters: [NearbyMeter] = []
    var isRegistered: Bool { registration != nil }
    var lastSync: Date? { registration?.lastSync }
    @Published private(set) var lastImport: ImportSummary?
    @Published private(set) var review: Review?
    @Published private(set) var clockNeedsChecking = false

    private struct Registration {
        let peripheralIdentifier: UUID
        let meterIdentifier: String
        let historyReviewed: Bool
        let sequence: UInt16?
        let recordIdentifier: String?
        let deferredReadingIdentifiers: Set<String>
        let lastSync: Date?

        init(_ record: CareSensDualRegistration) {
            peripheralIdentifier = record.peripheralIdentifier
            meterIdentifier = record.meterIdentifier
            historyReviewed = record.historyReviewed
            sequence = UInt16(exactly: record.lastSequence)
            recordIdentifier = record.lastRecordIdentifier
            deferredReadingIdentifiers = Set(record.deferredReadingIdentifiers?.components(separatedBy: "\n") ?? [])
            lastSync = record.lastSync
        }
    }

    private enum Request {
        case count
        case records
        case clock
    }

    private struct Transfer {
        var records = CareSensRecords()
        var expectedCount: Int?
        var notifications: Set<CBUUID> = []
        var recordAccessPoint: CBCharacteristic?
        var meterClock: CBCharacteristic?
        var serial: String?
        var request: Request?
    }

    private let glucoseService = CBUUID(string: "1808")
    private let informationService = CBUUID(string: "180A")
    private let measurement = CBUUID(string: "2A18")
    private let context = CBUUID(string: "2A34")
    private let controlPoint = CBUUID(string: "2A52")
    private let serialNumber = CBUUID(string: "2A25")
    private let clockService = CBUUID(string: "FFF0")
    private let clockCharacteristic = CBUUID(string: "FFF1")
    private let alternateClockService = CBUUID(string: "C4DEA010-5A9D-11E9-8647-D663BD873D93")
    private let alternateClockCharacteristic = CBUUID(string: "C4DEA3BC-5A9D-11E9-8647-D663BD873D93")

    private let log = Logger(subsystem: ConstantsLog.subSystem, category: "CareSens")
    private var coreDataManager: CoreDataManager?
    private var central: CBCentralManager?
    private var peripheral: CBPeripheral?
    @Published private var registration: Registration?
    private var foreground = false
    private var pairing = false
    private var manualSync = false
    private var transfer: Transfer?
    private var timeout: Task<Void, Never>?
    private var reconnect: Task<Void, Never>?

    var isBusy: Bool {
        status == .connecting || status == .syncing
    }

    func configure(coreDataManager: CoreDataManager, foreground: Bool) {
        if self.coreDataManager !== coreDataManager {
            self.coreDataManager = coreDataManager
            let fetch = NSFetchRequest<CareSensDualRegistration>(entityName: CareSensDualRegistration.entityName)
            fetch.fetchLimit = 1
            do {
                registration = try coreDataManager.mainManagedObjectContext.fetch(fetch).first.map(Registration.init)
            } catch {
                fail(Texts_CareSens.saveFailed)
            }
        }
        if foreground && self.foreground, isRegistered { startBluetooth() }
        setForeground(foreground)
    }

    func setForeground(_ foreground: Bool) {
        guard self.foreground != foreground else { return }
        self.foreground = foreground
        if foreground {
            if isRegistered { startBluetooth() }
        } else if pairing {
            stopPairing()
        } else {
            stopConnection()
            if isRegistered { status = review == nil ? .idle : .reviewRequired }
        }
    }

    func scanForMeters() {
        guard !isRegistered else { return }
        stopConnection()
        pairing = true
        nearbyMeters = []
        status = .scanning
        startBluetooth()
    }

    func stopPairing() {
        guard pairing else { return }
        stopConnection()
        pairing = false
        nearbyMeters = []
        status = .idle
    }

    func pair(_ meter: NearbyMeter) {
        guard foreground, pairing, peripheral == nil, let central, central.state == .poweredOn else { return }
        central.stopScan()
        connect(to: meter.peripheral, manual: true)
    }

    func syncNow() {
        guard isRegistered, review == nil, !isBusy else { return }
        manualSync = true
        status = .waiting
        if peripheral == nil {
            startBluetooth()
        } else {
            scheduleTimeout(seconds: 30) { $0.fail(Texts_CareSens.meterAsleep) }
        }
    }

    func saveReview(selection: Set<String>) {
        guard let review else { return }
        commit(readings: review.readings.filter { selection.contains($0.id) },
               sequence: review.sequence, recordIdentifier: review.recordIdentifier)
    }

    func removeMeter() {
        guard let coreDataManager else { return }
        stopConnection()
        do {
            try coreDataManager.saveTreatmentImport { context in
                let request = NSFetchRequest<CareSensDualRegistration>(entityName: CareSensDualRegistration.entityName)
                for record in try context.fetch(request) { context.delete(record) }
            }
            registration = nil
            review = nil
            clockNeedsChecking = false
            lastImport = nil
            status = .idle
        } catch {
            fail(Texts_CareSens.saveFailed)
        }
    }

    private func startBluetooth() {
        if let central {
            centralManagerDidUpdateState(central)
        } else {
            central = CBCentralManager(delegate: self, queue: .main, options: [CBCentralManagerOptionShowPowerAlertKey: false])
        }
    }

    func centralManagerDidUpdateState(_ central: CBCentralManager) {
        guard foreground, isRegistered || pairing else { return }
        switch central.state {
        case .poweredOn:
            if pairing {
                status = .scanning
                // The pairing advertisement can omit the Glucose Service.
                central.scanForPeripherals(withServices: nil)
                scheduleTimeout(seconds: 45) { $0.fail(Texts_CareSens.meterNotFound) }
            } else {
                waitForMeter()
            }
        case .poweredOff:
            fail(Texts_CareSens.bluetoothOff)
        case .unauthorized:
            fail(Texts_CareSens.bluetoothDenied)
        case .unsupported:
            fail(Texts_CareSens.bluetoothUnavailable)
        default:
            break
        }
    }

    private func waitForMeter() {
        guard foreground, let central, central.state == .poweredOn,
              let registration, peripheral == nil, review == nil else { return }
        let isManual = manualSync
        if let known = central.retrievePeripherals(withIdentifiers: [registration.peripheralIdentifier]).first {
            connect(to: known, manual: isManual)
        } else {
            central.scanForPeripherals(withServices: nil)
            if isManual { scheduleTimeout(seconds: 30) { $0.fail(Texts_CareSens.meterAsleep) } }
        }
    }

    func centralManager(_ central: CBCentralManager, didDiscover peripheral: CBPeripheral,
                        advertisementData: [String: Any], rssi RSSI: NSNumber) {
        guard foreground, central.isScanning, self.peripheral == nil, review == nil else { return }
        if pairing {
            let name = (advertisementData[CBAdvertisementDataLocalNameKey] as? String ?? peripheral.name ?? "")
                .trimmingCharacters(in: .whitespacesAndNewlines)
            let isConnectable = (advertisementData[CBAdvertisementDataIsConnectable] as? NSNumber)?.boolValue
            guard name.lowercased().hasPrefix("caresens"), isConnectable != false,
                  BluetoothSignalStrength(rssi: RSSI.intValue) != nil,
                  !nearbyMeters.contains(where: { $0.id == peripheral.identifier }) else { return }
            nearbyMeters.append(NearbyMeter(peripheral: peripheral, name: name, rssi: RSSI.intValue))
        } else if peripheral.identifier == registration?.peripheralIdentifier {
            central.stopScan()
            connect(to: peripheral, manual: manualSync)
        }
    }

    private func connect(to peripheral: CBPeripheral, manual: Bool) {
        guard let central else { return }
        self.peripheral = peripheral
        peripheral.delegate = self
        central.connect(peripheral)
        if manual {
            status = pairing ? .connecting : .waiting
            scheduleTimeout(seconds: 30) { meter in
                meter.fail(meter.pairing ? Texts_CareSens.pairingFailed : Texts_CareSens.meterAsleep)
            }
        }
    }

    func centralManager(_ central: CBCentralManager, didConnect peripheral: CBPeripheral) {
        guard foreground, peripheral === self.peripheral else {
            central.cancelPeripheralConnection(peripheral)
            return
        }
        transfer = Transfer()
        status = pairing ? .connecting : .syncing
        peripheral.discoverServices([glucoseService, informationService, clockService, alternateClockService])
        scheduleTimeout(seconds: 30) { $0.fail(Texts_CareSens.transferFailed) }
    }

    func centralManager(_ central: CBCentralManager, didFailToConnect peripheral: CBPeripheral, error: Error?) {
        guard peripheral === self.peripheral else { return }
        fail(pairing ? Texts_CareSens.pairingFailed : Texts_CareSens.transferFailed, error: error)
    }

    func centralManager(_ central: CBCentralManager, didDisconnectPeripheral peripheral: CBPeripheral, error: Error?) {
        guard peripheral === self.peripheral else { return }
        if transfer?.request == .clock {
            finishTransfer()
        } else {
            fail(pairing ? Texts_CareSens.pairingFailed : Texts_CareSens.transferFailed, error: error)
        }
    }

    func peripheral(_ peripheral: CBPeripheral, didDiscoverServices error: Error?) {
        guard transfer != nil, peripheral === self.peripheral else { return }
        guard error == nil, let services = peripheral.services,
              services.contains(where: { $0.uuid == glucoseService }) else {
            fail(pairing ? Texts_CareSens.pairingFailed : Texts_CareSens.transferFailed, error: error)
            return
        }
        for service in services {
            switch service.uuid {
            case glucoseService:
                peripheral.discoverCharacteristics([measurement, context, controlPoint], for: service)
            case informationService where pairing:
                peripheral.discoverCharacteristics([serialNumber], for: service)
            case clockService:
                peripheral.discoverCharacteristics([clockCharacteristic], for: service)
            case alternateClockService:
                peripheral.discoverCharacteristics([alternateClockCharacteristic], for: service)
            default:
                break
            }
        }
    }

    func peripheral(_ peripheral: CBPeripheral, didDiscoverCharacteristicsFor service: CBService, error: Error?) {
        guard transfer != nil, peripheral === self.peripheral else { return }
        let characteristics = service.characteristics ?? []
        switch service.uuid {
        case glucoseService:
            guard error == nil, let recordAccessPoint = characteristics.first(where: { $0.uuid == controlPoint }),
                  characteristics.contains(where: { $0.uuid == measurement }) else {
                fail(Texts_CareSens.transferFailed, error: error)
                return
            }
            transfer?.recordAccessPoint = recordAccessPoint
            transfer?.notifications = Set(characteristics.map(\.uuid))
            for characteristic in characteristics {
                peripheral.setNotifyValue(true, for: characteristic)
            }
        case informationService:
            if let characteristic = characteristics.first, characteristic.properties.contains(.read) {
                peripheral.readValue(for: characteristic)
            }
        case clockService, alternateClockService:
            if transfer?.meterClock == nil { transfer?.meterClock = characteristics.first }
        default:
            break
        }
    }

    func peripheral(_ peripheral: CBPeripheral, didUpdateNotificationStateFor characteristic: CBCharacteristic, error: Error?) {
        guard let transfer, peripheral === self.peripheral else { return }
        if let meterClock = transfer.meterClock, characteristic === meterClock, transfer.request == .clock {
            if error == nil, characteristic.isNotifying {
                peripheral.writeValue(Data([0xC0, 0x03, 0x01, 0, 0, 0, 0, 0, 0, 0, 0]), for: characteristic, type: .withResponse)
            } else {
                finishTransfer()
            }
            return
        }
        guard transfer.notifications.contains(characteristic.uuid) else { return }
        guard error == nil, characteristic.isNotifying else {
            fail(pairing ? Texts_CareSens.pairingFailed : Texts_CareSens.transferFailed, error: error)
            return
        }
        self.transfer?.notifications.remove(characteristic.uuid)
        if self.transfer?.notifications.isEmpty == true, let recordAccessPoint = transfer.recordAccessPoint {
            self.transfer?.request = .count
            status = .syncing
            peripheral.writeValue(Data([0x04, 0x01]), for: recordAccessPoint, type: .withResponse)
        }
    }

    func peripheral(_ peripheral: CBPeripheral, didWriteValueFor characteristic: CBCharacteristic, error: Error?) {
        guard let transfer, peripheral === self.peripheral, let error else { return }
        if transfer.request == .clock {
            finishTransfer()
        } else {
            fail(pairing ? Texts_CareSens.pairingFailed : Texts_CareSens.transferFailed, error: error)
        }
    }

    func peripheral(_ peripheral: CBPeripheral, didUpdateValueFor characteristic: CBCharacteristic, error: Error?) {
        guard transfer != nil, peripheral === self.peripheral else { return }
        if characteristic.uuid == serialNumber {
            if let value = characteristic.value, let serial = String(data: value, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines),
               serial.count >= 4, serial.rangeOfCharacter(from: .decimalDigits) != nil {
                transfer?.serial = serial
            }
            return
        }
        if let meterClock = transfer?.meterClock, characteristic === meterClock, transfer?.request == .clock {
            if let value = characteristic.value, value.count >= 11,
               let date = CareSensRecords.date(Array(value.dropFirst(4).prefix(7))) {
                clockNeedsChecking = abs(date.timeIntervalSinceNow) > 5 * 60
            }
            finishTransfer()
            return
        }
        guard error == nil, let value = characteristic.value else {
            fail(Texts_CareSens.transferFailed, error: error)
            return
        }
        do {
            switch characteristic.uuid {
            case measurement where transfer?.request == .records:
                try transfer?.records.addMeasurement(value)
                scheduleTimeout(seconds: 12) { $0.fail(Texts_CareSens.transferFailed) }
            case context where transfer?.request == .records:
                try transfer?.records.addContext(value)
            case controlPoint:
                try handleRecordResponse(Array(value), peripheral: peripheral)
            default:
                break
            }
        } catch {
            fail(Texts_CareSens.transferFailed, error: error)
        }
    }

    private func handleRecordResponse(_ bytes: [UInt8], peripheral: CBPeripheral) throws {
        guard bytes.count == 4, bytes[1] == 0 else { throw CareSensRecords.TransferError.invalidPacket }
        guard let transfer else { throw CareSensRecords.TransferError.incomplete }
        switch transfer.request {
        case .count where bytes[0] == 0x05:
            let expectedCount = Int(CareSensRecords.word(bytes, at: 2))
            if expectedCount == 0 {
                checkClock()
                return
            }
            guard let recordAccessPoint = transfer.recordAccessPoint else { throw CareSensRecords.TransferError.incomplete }
            self.transfer?.expectedCount = expectedCount
            self.transfer?.request = .records
            peripheral.writeValue(Data([0x01, 0x01]), for: recordAccessPoint, type: .withResponse)
            scheduleTimeout(seconds: 15) { $0.fail(Texts_CareSens.transferFailed) }
        case .records where bytes[0] == 0x06 && bytes[2] == 0x01 && bytes[3] == 0x01:
            guard transfer.records.recordCount == transfer.expectedCount else { throw CareSensRecords.TransferError.incomplete }
            checkClock()
        default:
            throw CareSensRecords.TransferError.incomplete
        }
    }

    private func checkClock() {
        guard let peripheral, let meterClock = transfer?.meterClock, meterClock.properties.contains(.write),
              meterClock.properties.contains(.notify) || meterClock.properties.contains(.indicate) else {
            finishTransfer()
            return
        }
        transfer?.request = .clock
        peripheral.setNotifyValue(true, for: meterClock)
        scheduleTimeout(seconds: 2) { $0.finishTransfer() }
    }

    private func finishTransfer() {
        guard let peripheral, let transfer, let coreDataManager else { return }
        let records = transfer.records
        let peripheralIdentifier = peripheral.identifier
        let meterIdentifier = transfer.serial.map { "i-SENS|\($0)" } ?? peripheralIdentifier.uuidString
        do {
            let readings = try records.readings()
            let sequence = records.lastSequence
            let recordIdentifier = sequence.flatMap { records.recordIdentifier(for: $0) }
            let previousIdentifier = registration?.sequence.flatMap { records.recordIdentifier(for: $0) }
            if registration == nil {
                let saved = try coreDataManager.saveTreatmentImport { context in
                    let record = CareSensDualRegistration(context: context)
                    record.peripheralIdentifier = peripheralIdentifier
                    record.meterIdentifier = meterIdentifier
                    return Registration(record)
                }
                registration = saved
            }

            stopConnection()
            pairing = false
            nearbyMeters = []
            guard let registration else { return }
            let reset = registration.sequence.map { previous in
                if let sequence, sequence < previous { return true }
                return previousIdentifier != nil && previousIdentifier != registration.recordIdentifier
            } ?? false
            if !registration.historyReviewed || reset {
                let known = try recordedIdentifiers(for: readings, meterIdentifier: registration.meterIdentifier,
                                                    in: coreDataManager.mainManagedObjectContext)
                review = Review(readings: readings.reversed().filter { !known.contains($0.id) },
                                sequence: sequence, recordIdentifier: recordIdentifier)
                status = .reviewRequired
            } else {
                let newReadings = readings.filter {
                    $0.isPending(after: registration.sequence, deferred: registration.deferredReadingIdentifiers)
                }
                commit(readings: newReadings, sequence: sequence, recordIdentifier: recordIdentifier)
            }
        } catch {
            fail(Texts_CareSens.transferFailed, error: error)
        }
    }

    private func commit(readings: [CareSensReading], sequence: UInt16?, recordIdentifier: String?) {
        guard let coreDataManager, let registration else { return }
        let syncDate = Date()
        do {
            let (saved, summary, nightscout) = try coreDataManager.saveTreatmentImport { context in
                let fetch = NSFetchRequest<CareSensDualRegistration>(entityName: CareSensDualRegistration.entityName)
                guard let record = try context.fetch(fetch).first else { throw CareSensRecords.TransferError.incomplete }
                let known = try recordedIdentifiers(for: readings, meterIdentifier: registration.meterIdentifier, in: context)
                var summary = ImportSummary()
                var nightscout = false
                var deferred: [String] = []
                for reading in readings where !known.contains(reading.id) {
                    guard let date = reading.importDate(at: syncDate) else {
                        deferred.append(reading.id)
                        continue
                    }
                    let treatment = TreatmentEntry(date: date, value: reading.value, treatmentType: reading.type,
                                                   nightscoutEventType: nil, enteredBy: Self.name, nsManagedObjectContext: context)
                    treatment.meterReadingIdentifier = registration.meterIdentifier + "|" + reading.id
                    treatment.meterReadingQualifier = reading.qualifier
                    if reading.type == .Ketones { summary.ketones += 1 } else { summary.glucose += 1 }
                    if treatment.canSyncWithNightscout { nightscout = true }
                }
                record.historyReviewed = true
                record.lastSync = syncDate
                // Keep deferred readings eligible even when newer sequence numbers are imported.
                record.deferredReadingIdentifiers = deferred.isEmpty ? nil : deferred.joined(separator: "\n")
                if let sequence {
                    record.lastSequence = Int32(sequence)
                    record.lastRecordIdentifier = recordIdentifier
                }
                summary.deferred = deferred.count
                return (Registration(record), summary, nightscout)
            }
            self.registration = saved
            self.review = nil
            lastImport = summary
            status = .synced
            if summary.importedCount > 0 {
                // Queue behind the import merge on the context the chart reads from.
                coreDataManager.privateManagedObjectContext.perform {
                    DispatchQueue.main.async {
                        UserDefaults.standard.nightscoutTreatmentsUpdateCounter += 1
                        NotificationCenter.default.post(name: .careSensReadingsImported, object: nil)
                        if nightscout { UserDefaults.standard.nightscoutSyncRequired = true }
                    }
                }
            }
            reconnectAfterTransfer()
        } catch {
            fail(Texts_CareSens.saveFailed, error: error)
        }
    }

    private nonisolated func recordedIdentifiers(for readings: [CareSensReading], meterIdentifier: String,
                                                 in context: NSManagedObjectContext) throws -> Set<String> {
        guard !readings.isEmpty else { return [] }
        let prefix = meterIdentifier + "|"
        let request: NSFetchRequest<TreatmentEntry> = TreatmentEntry.fetchRequest()
        let identifiers = readings.map { prefix + $0.id }
        var known = Set<String>()
        // A meter can report enough readings to exceed SQLite's bound parameter limit.
        for start in stride(from: 0, to: identifiers.count, by: 500) {
            let batch = Array(identifiers[start..<min(start + 500, identifiers.count)])
            request.predicate = NSPredicate(format: "meterReadingIdentifier IN %@", batch)
            known.formUnion(try context.fetch(request).compactMap {
                $0.meterReadingIdentifier.map { String($0.dropFirst(prefix.count)) }
            })
        }
        return known
    }

    private func fail(_ message: String, error: Error? = nil) {
        if let error { log.debug("CareSens transfer failed: \(String(describing: error), privacy: .private)") }
        stopConnection()
        status = .failed(message)
        if isRegistered, review == nil { reconnectAfterTransfer() }
    }

    private func reconnectAfterTransfer() {
        guard foreground, central?.state == .poweredOn else { return }
        reconnect?.cancel()
        reconnect = Task { [weak self] in
            try? await Task.sleep(for: .seconds(5))
            guard !Task.isCancelled else { return }
            self?.waitForMeter()
        }
    }

    private func stopConnection() {
        timeout?.cancel()
        reconnect?.cancel()
        central?.stopScan()
        if let peripheral { central?.cancelPeripheralConnection(peripheral) }
        peripheral = nil
        manualSync = false
        transfer = nil
    }

    private func scheduleTimeout(seconds: Int, action: @escaping (CareSensDual) -> Void) {
        timeout?.cancel()
        timeout = Task { [weak self] in
            try? await Task.sleep(for: .seconds(seconds))
            guard !Task.isCancelled, let self else { return }
            action(self)
        }
    }
}
