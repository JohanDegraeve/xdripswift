//
//  NearbyBluetoothDevices.swift
//  xdrip
//
//  Created by Rory Gonzalez-Brown on 22/11/26.
//  Copyright © 2026 Johan Degraeve. All rights reserved.
//

import CoreBluetooth
import SwiftUI

/// Devices heard while the nearby heartbeat picker is open.
/// This keeps advertisement and ordering rules independent of the Bluetooth session.
struct NearbyBluetoothDevices {
    struct Device: Identifiable, Equatable {
        let id: UUID
        let name: String
        let rssi: Int
        let isAbbott: Bool
    }

    /// Allow another advertisement before dropping a device. An unconnected Libre 2 may
    /// only advertise about once a minute.
    static let secondsUntilDropped: TimeInterval = 90

    // Keep the timestamp outside the displayed row. A duplicate with the same signal should
    // refresh expiry without publishing a change to the list.
    private var devices: [UUID: (device: Device, lastHeard: Date)] = [:]

    static func isAbbott(_ advertisementData: [String: Any]) -> Bool {
        // An Abbott company ID or a Libre service puts the device in the Libre section.
        // The company ID is 0x03BB, sent low byte first.
        if let manufacturerData = advertisementData[CBAdvertisementDataManufacturerDataKey] as? Data,
           manufacturerData.starts(with: [0xBB, 0x03]) {
            return true
        }

        let services = advertisementData[CBAdvertisementDataServiceUUIDsKey] as? [CBUUID] ?? []
        return services.contains(CBUUID(string: "FDE3")) || services.contains(Libre3LibreSensorGATT.serviceUUID)
    }

    mutating func record(id: UUID, name: String?, isConnectable: Bool?, rssi: Int, isAbbott: Bool = false, at date: Date = Date()) {
        // Missing connectability data is allowed, but a known non-connectable advertisement
        // does not give the user anything they can connect to.
        guard isConnectable != false,
              BluetoothSignalStrength(rssi: rssi) != nil else { return }

        // The publish timer may be delayed while the user is scrolling. Expire the old
        // observation before borrowing its name, signal or classification.
        let previous = devices[id].flatMap { observation in
            date.timeIntervalSince(observation.lastHeard) < Self.secondsUntilDropped ? observation.device : nil
        }
        let advertisedName = name?.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let name = advertisedName?.toNilIfLength0() ?? previous?.name else { return }

        let smoothed = previous.map { ($0.rssi * 2 + rssi) / 3 } ?? rssi
        // Some packets carry less metadata than others. Keep the classification once observed.
        let device = Device(id: id, name: name, rssi: smoothed, isAbbott: isAbbott || previous?.isAbbott == true)
        devices[id] = (device, date)
    }

    mutating func listed(at date: Date = Date(), keeping order: [UUID] = []) -> [Device] {
        // Drop stale observations and their smoothing state so a returning device starts fresh.
        devices = devices.filter { date.timeIntervalSince($0.value.lastHeard) < Self.secondsUntilDropped }
        let existing = order.compactMap { devices[$0]?.device }
        let existingIDs = Set(order)
        let newDevices = devices.values.map(\.device).filter { !existingIDs.contains($0.id) }.sorted {
            if $0.rssi != $1.rssi { return $0.rssi > $1.rssi }
            if $0.name != $1.name { return $0.name < $1.name }
            return $0.id.uuidString < $1.id.uuidString
        }
        // Keep visible rows in place while their signal changes. Rank only newly found devices.
        return existing + newDevices
    }
}

/// The picker central only discovers devices and has no restoration identifier. It is separate
/// from the transmitter central that connects after the user picks a device.
final class NearbyBluetoothDeviceScanner: NSObject, ObservableObject, CBCentralManagerDelegate {
    @Published private(set) var devices = [NearbyBluetoothDevices.Device]()
    @Published private(set) var bluetoothState: CBManagerState = .unknown

    private var nearby = NearbyBluetoothDevices()
    private var centralManager: CBCentralManager?
    private var publishTimer: Timer?

    override init() {
        super.init()

        centralManager = CBCentralManager(delegate: self, queue: nil)
        // Coalesce duplicate advertisements so the signal labels update at most once a second.
        publishTimer = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] _ in
            guard let self else { return }
            let devices = self.nearby.listed(keeping: self.devices.map(\.id))
            if self.devices != devices {
                self.devices = devices
            }
        }
    }

    deinit {
        publishTimer?.invalidate()
        if centralManager?.state == .poweredOn {
            centralManager?.stopScan()
        }
    }

    func centralManagerDidUpdateState(_ central: CBCentralManager) {
        bluetoothState = central.state
        guard central.state == .poweredOn else {
            nearby = NearbyBluetoothDevices()
            devices = []
            return
        }

        // Duplicates are needed for the signal strength to keep updating.
        central.scanForPeripherals(withServices: nil, options: [CBCentralManagerScanOptionAllowDuplicatesKey: true])
    }

    func centralManager(_ central: CBCentralManager, didDiscover peripheral: CBPeripheral, advertisementData: [String: Any], rssi RSSI: NSNumber) {
        // Some peripherals supply their name only in the advertisement. The connection
        // still uses the peripheral UUID and can keep this name if the connected object has none.
        nearby.record(
            id: peripheral.identifier,
            name: advertisementData[CBAdvertisementDataLocalNameKey] as? String ?? peripheral.name,
            isConnectable: (advertisementData[CBAdvertisementDataIsConnectable] as? NSNumber)?.boolValue,
            rssi: RSSI.intValue,
            isAbbott: NearbyBluetoothDevices.isAbbott(advertisementData)
        )
    }
}

/// Lists nearby Bluetooth devices that are available to add as a heartbeat.
struct NearbyBluetoothDevicesSection: View {
    let excludedIDs: Set<UUID>
    let onPick: (NearbyBluetoothDevices.Device) -> Void

    @StateObject private var scanner = NearbyBluetoothDeviceScanner()
    @State private var search = ""
    @FocusState private var searchFocused: Bool

    var body: some View {
        let devices = scanner.devices.filter { !excludedIDs.contains($0.id) }
        let query = search.trimmingCharacters(in: .whitespacesAndNewlines)
        // Use the unfiltered devices to distinguish waiting for discovery from no name matches.
        let matches = query.isEmpty ? devices : devices.filter { $0.name.localizedStandardContains(query) }

        if scanner.bluetoothState == .poweredOn {
            TextField(Texts_BluetoothPeripheralView.filterNearbyDevices, text: $search)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
                .focused($searchFocused)
        }

        if scanner.bluetoothState == .poweredOff {
            Section {
                Text(Texts_HomeView.bluetoothIsNotOn)
            }
        } else if scanner.bluetoothState == .unauthorized {
            Section {
                Text(Texts_BluetoothPeripheralView.bluetoothAccessNotEnabled)
            }
        } else {
            deviceRows(
                matches.filter(\.isAbbott),
                title: Texts_BluetoothPeripheralView.nearbyLibreDevices,
                hasDiscoveredDevices: devices.contains(where: \.isAbbott)
            )
            deviceRows(
                matches.filter { !$0.isAbbott },
                title: Texts_BluetoothPeripheralView.nearbyOtherDevices,
                hasDiscoveredDevices: devices.contains { !$0.isAbbott }
            )
        }
    }

    private func deviceRows(_ devices: [NearbyBluetoothDevices.Device], title: String, hasDiscoveredDevices: Bool) -> some View {
        Section {
            if devices.isEmpty {
                HStack(spacing: 8) {
                    if !hasDiscoveredDevices, scanner.bluetoothState == .poweredOn {
                        ProgressView()
                            .controlSize(.small)
                            .tint(Color(.colorTertiary))
                            .accessibilityHidden(true)
                    }

                    Text(hasDiscoveredDevices ? Texts_BluetoothPeripheralView.noMatchingNearbyDevices : Texts_BluetoothPeripheralView.waiting)
                        .foregroundStyle(Color(.colorTertiary))
                }
            }

            ForEach(devices) { device in
                Button {
                    searchFocused = false
                    onPick(device)
                } label: {
                    NearbyBluetoothDeviceRow(name: device.name, rssi: device.rssi)
                }
                .buttonStyle(.plain)
            }
        } header: {
            Text(title)
                .textCase(nil)
        }
    }
}


struct NearbyBluetoothDeviceRow: View {
    let name: String
    let rssi: Int
    var matchDescription: String?

    var body: some View {
        HStack {
            Text(name)
                .foregroundStyle(Color(.colorPrimary))

            Spacer()

            if let band = BluetoothSignalStrength(rssi: rssi)?.band {
                SettingsIndicatorView(indicator: SettingsIndicator(color: band.color))

                Text(verbatim: "\(rssi.formatted()) dBm")
                    .monospacedDigit()
                    .foregroundStyle(Color(.colorSecondary))
            }

            if let matchDescription {
                Image(systemName: "checkmark")
                    .accessibilityLabel(matchDescription)
            }

            Image(systemName: "chevron.right")
                .font(.footnote.weight(.semibold))
                .foregroundStyle(Color(.colorSecondary))
                .accessibilityHidden(true)
        }
        .contentShape(Rectangle())
    }
}
