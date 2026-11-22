//
//  NearbyAbbottSensors.swift
//  xdrip
//

import CoreBluetooth
import SwiftUI

/// Abbott sensors heard while the heartbeat name screen is open, strongest signal first.
/// It holds no Core Bluetooth objects, so its rules can be unit tested.
struct NearbyAbbottSensors {
    struct Sensor: Identifiable, Equatable {
        let name: String
        var rssi: Int
        var lastHeard: Date

        var id: String { name }
    }

    /// A sensor that has not advertised for this long is no longer listed. An unconnected Libre 2
    /// only advertises for a moment about once a minute, so this spans one missed wake-up.
    static let secondsUntilDropped: TimeInterval = 90

    private var sensors = [String: Sensor]()

    /// Abbott's Bluetooth company identifier is 0x03BB, sent low byte first. Libre 2 sensors also
    /// advertise service FDE3, and Libre 3 sensors advertise their primary service.
    static func isAbbott(advertisementData: [String: Any]) -> Bool {
        if let manufacturerData = advertisementData[CBAdvertisementDataManufacturerDataKey] as? Data,
           manufacturerData.starts(with: [0xBB, 0x03]) {
            return true
        }

        let services = advertisementData[CBAdvertisementDataServiceUUIDsKey] as? [CBUUID] ?? []
        return services.contains(CBUUID(string: "FDE3")) || services.contains(Libre3LibreSensorGATT.serviceUUID)
    }

    mutating func record(name: String, rssi: Int, at date: Date = Date()) {
        // 127 means unavailable, the same rule the signal strength row uses.
        guard BluetoothSignalStrength(rssi: rssi) != nil else { return }

        // Average with the previous value so one noisy advertisement cannot reorder the list.
        let smoothed = sensors[name].map { ($0.rssi * 2 + rssi) / 3 } ?? rssi
        sensors[name] = Sensor(name: name, rssi: smoothed, lastHeard: date)
    }

    func listed(at date: Date = Date()) -> [Sensor] {
        sensors.values
            .filter { date.timeIntervalSince($0.lastHeard) < Self.secondsUntilDropped }
            .sorted { $0.rssi == $1.rssi ? $0.name < $1.name : $0.rssi > $1.rssi }
    }
}

/// Scans for as long as the heartbeat name screen exists. It owns a separate central manager
/// without a restore identifier, so it never takes part in background state restoration and never
/// connects to anything.
final class NearbyAbbottSensorScanner: NSObject, ObservableObject, CBCentralManagerDelegate {
    @Published private(set) var sensors = [NearbyAbbottSensors.Sensor]()

    private var nearby = NearbyAbbottSensors()
    private var centralManager: CBCentralManager?
    private var publishTimer: Timer?

    override init() {
        super.init()

        centralManager = CBCentralManager(delegate: self, queue: nil)
        // Publish once a second so rows do not jump with every advertisement.
        publishTimer = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] _ in
            guard let self else { return }
            self.sensors = self.nearby.listed()
        }
    }

    deinit {
        publishTimer?.invalidate()
        if centralManager?.state == .poweredOn {
            centralManager?.stopScan()
        }
    }

    func centralManagerDidUpdateState(_ central: CBCentralManager) {
        guard central.state == .poweredOn else { return }

        // Duplicates are needed for the signal strength to keep updating.
        central.scanForPeripherals(withServices: nil, options: [CBCentralManagerScanOptionAllowDuplicatesKey: true])
    }

    func centralManager(_ central: CBCentralManager, didDiscover peripheral: CBPeripheral, advertisementData: [String: Any], rssi RSSI: NSNumber) {
        // The connect step matches on peripheral.name, so that is the name to offer.
        guard let name = peripheral.name, NearbyAbbottSensors.isAbbott(advertisementData: advertisementData) else { return }

        nearby.record(name: name, rssi: RSSI.intValue)
    }
}

/// Lists nearby Abbott sensors on the heartbeat name screen. Tapping one picks it.
struct NearbyAbbottSensorsSection: View {
    let onPick: (String) -> Void

    @StateObject private var scanner = NearbyAbbottSensorScanner()

    private static let title = NSLocalizedString("nearbyAbbottSensors.title", tableName: "BluetoothPeripheralView", bundle: Bundle.main, value: "Nearby Sensors", comment: "heartbeat device name screen, header of the list of nearby Abbott sensors")
    private static let searching = NSLocalizedString("nearbyAbbottSensors.searching", tableName: "BluetoothPeripheralView", bundle: Bundle.main, value: "Searching…", comment: "heartbeat device name screen, shown while no nearby Abbott sensor has been found")
    private static let footer = NSLocalizedString("nearbyAbbottSensors.footer", tableName: "BluetoothPeripheralView", bundle: Bundle.main, value: "Tap a sensor to connect to it. A sensor wakes about once a minute, so it can take a minute to appear and to connect. Hold the phone against the sensor to tell two apart: the strongest signal is listed first. If yours never appears, force-close the Libre app.", comment: "heartbeat device name screen, explains the list of nearby Abbott sensors")

    var body: some View {
        Section {
            if scanner.sensors.isEmpty {
                HStack {
                    Text(Self.searching)
                        .foregroundStyle(Color(.colorSecondary))

                    Spacer()

                    ProgressView()
                }
            }

            ForEach(scanner.sensors) { sensor in
                Button {
                    onPick(sensor.name)
                } label: {
                    HStack {
                        Text(sensor.name)
                            .foregroundStyle(Color(.colorPrimary))

                        Spacer()

                        if let band = BluetoothSignalStrength(rssi: sensor.rssi)?.band {
                            SettingsIndicatorView(indicator: SettingsIndicator(color: band.color))
                        }

                        Text("\(sensor.rssi) dBm")
                            .monospacedDigit()
                            .foregroundStyle(Color(.colorSecondary))
                    }
                }
                .buttonStyle(.plain)
            }
        } header: {
            Text(Self.title)
        } footer: {
            Text(Self.footer)
        }
    }
}
