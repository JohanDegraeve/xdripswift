//
//  NearbyBluetoothDevicesTests.swift
//  xdrip
//
//  Created by Rory Gonzalez-Brown on 22/11/26.
//  Copyright © 2026 Johan Degraeve. All rights reserved.
//

import CoreBluetooth
import XCTest
@testable import xdrip

final class NearbyBluetoothDevicesTests: XCTestCase {
    private let now = Date(timeIntervalSince1970: 1_000_000)

    private let firstID = UUID()
    private let secondID = UUID()

    func testConnectableGenericDeviceIsListed() {
        var nearby = NearbyBluetoothDevices()
        nearby.record(id: firstID, name: "Generic Heartbeat", isConnectable: true, rssi: -70, at: now)

        XCTAssertEqual(nearby.listed(at: now).map(\.id), [firstID])
    }

    func testNonConnectableAndUnnamedDevicesAreIgnored() {
        var nearby = NearbyBluetoothDevices()
        nearby.record(id: firstID, name: "Beacon", isConnectable: false, rssi: -70, at: now)
        nearby.record(id: secondID, name: " ", isConnectable: true, rssi: -70, at: now)

        XCTAssertTrue(nearby.listed(at: now).isEmpty)
    }

    func testDevicesWithTheSameNameKeepDistinctIDs() {
        var nearby = NearbyBluetoothDevices()
        nearby.record(id: firstID, name: "Heartbeat", isConnectable: nil, rssi: -80, at: now)
        nearby.record(id: secondID, name: "Heartbeat", isConnectable: true, rssi: -60, at: now)

        XCTAssertEqual(nearby.listed(at: now).map(\.id), [secondID, firstID])
    }

    func testAbbottAndLibreAdvertisementsAreClassified() {
        let manufacturerKey = CBAdvertisementDataManufacturerDataKey
        let servicesKey = CBAdvertisementDataServiceUUIDsKey

        XCTAssertTrue(NearbyBluetoothDevices.isAbbott([manufacturerKey: Data([0xBB, 0x03, 0x12])]))
        XCTAssertTrue(NearbyBluetoothDevices.isAbbott([servicesKey: [CBUUID(string: "FDE3")]]))
        XCTAssertTrue(NearbyBluetoothDevices.isAbbott([servicesKey: [CBUUID(string: "089810CC-EF89-11E9-81B4-2A2AE2DBCCE4")]]))
        XCTAssertFalse(NearbyBluetoothDevices.isAbbott([manufacturerKey: Data([0x4C, 0x00, 0xBB, 0x03])]))
        XCTAssertFalse(NearbyBluetoothDevices.isAbbott([servicesKey: [CBUUID(string: "180D")]]))
        XCTAssertFalse(NearbyBluetoothDevices.isAbbott([:]))
    }

    func testAbbottClassificationPersistsWhenLaterPacketsOmitIt() {
        var nearby = NearbyBluetoothDevices()
        nearby.record(id: firstID, name: "Sensor", isConnectable: true, rssi: -65, isAbbott: true, at: now)
        nearby.record(id: firstID, name: "Sensor", isConnectable: true, rssi: -68, at: now)
        nearby.record(id: secondID, name: "EmaLink", isConnectable: true, rssi: -55, at: now)

        XCTAssertEqual(nearby.listed(at: now).filter(\.isAbbott).map(\.id), [firstID])
        XCTAssertEqual(nearby.listed(at: now).filter { !$0.isAbbott }.map(\.id), [secondID])
    }

    func testStrongestDeviceIsListedFirst() {
        var nearby = NearbyBluetoothDevices()
        nearby.record(id: firstID, name: "A1B2C3D4E5F6", isConnectable: true, rssi: -81, at: now)
        nearby.record(id: secondID, name: "A1B2C3D4E5F7", isConnectable: true, rssi: -69, at: now)

        XCTAssertEqual(nearby.listed(at: now).map(\.name), ["A1B2C3D4E5F7", "A1B2C3D4E5F6"])
    }

    func testVisibleRowsKeepTheirOrderAsSignalStrengthChanges() {
        var nearby = NearbyBluetoothDevices()
        nearby.record(id: firstID, name: "First", isConnectable: true, rssi: -60, at: now)
        nearby.record(id: secondID, name: "Second", isConnectable: true, rssi: -70, at: now)
        let order = nearby.listed(at: now).map(\.id)

        nearby.record(id: secondID, name: "Second", isConnectable: true, rssi: -30, at: now)
        let newestID = UUID()
        nearby.record(id: newestID, name: "Newest", isConnectable: true, rssi: -20, at: now)

        XCTAssertEqual(nearby.listed(at: now, keeping: order).map(\.id), [firstID, secondID, newestID])
    }

    func testEqualSignalsAreListedByName() {
        var nearby = NearbyBluetoothDevices()
        nearby.record(id: secondID, name: "B", isConnectable: true, rssi: -70, at: now)
        nearby.record(id: firstID, name: "A", isConnectable: true, rssi: -70, at: now)

        XCTAssertEqual(nearby.listed(at: now).map(\.name), ["A", "B"])
    }

    func testSensorStaysListedBetweenWakeUps() {
        // An unconnected Libre 2 only advertises for a moment about once a minute.
        var nearby = NearbyBluetoothDevices()
        nearby.record(id: firstID, name: "A", isConnectable: true, rssi: -60, at: now)

        XCTAssertEqual(nearby.listed(at: now.addingTimeInterval(65)).map(\.name), ["A"])
    }

    func testSilentSensorIsDropped() {
        var nearby = NearbyBluetoothDevices()
        nearby.record(id: firstID, name: "A", isConnectable: true, rssi: -60, at: now)
        nearby.record(id: secondID, name: "B", isConnectable: true, rssi: -70, at: now.addingTimeInterval(60))

        XCTAssertEqual(nearby.listed(at: now.addingTimeInterval(89.9)).map(\.name), ["A", "B"])
        XCTAssertEqual(nearby.listed(at: now.addingTimeInterval(90)).map(\.name), ["B"])
    }

    func testReturningDeviceStartsWithFreshSignalAndClassification() {
        var nearby = NearbyBluetoothDevices()
        nearby.record(id: firstID, name: "Sensor", isConnectable: true, rssi: -65, isAbbott: true, at: now)
        let later = now.addingTimeInterval(90)

        // Discovery can resume before the timer has published the expired list.
        nearby.record(id: firstID, name: "Sensor", isConnectable: true, rssi: -90, at: later)

        XCTAssertEqual(nearby.listed(at: later).first?.rssi, -90)
        XCTAssertEqual(nearby.listed(at: later).first?.isAbbott, false)
    }

    func testAdvertisementWithoutNameRefreshesOnlyAFreshNamedDevice() {
        var nearby = NearbyBluetoothDevices()
        nearby.record(id: firstID, name: "Sensor", isConnectable: true, rssi: -60, isAbbott: true, at: now)
        nearby.record(id: firstID, name: nil, isConnectable: true, rssi: -90, at: now.addingTimeInterval(65))
        nearby.record(id: secondID, name: " ", isConnectable: true, rssi: -55, at: now.addingTimeInterval(65))

        let devices = nearby.listed(at: now.addingTimeInterval(100))
        XCTAssertEqual(devices.map(\.name), ["Sensor"])
        XCTAssertEqual(devices.first?.rssi, -70)
        XCTAssertEqual(devices.first?.isAbbott, true)

        let expired = now.addingTimeInterval(155)
        nearby.record(id: firstID, name: nil, isConnectable: true, rssi: -80, at: expired)
        XCTAssertTrue(nearby.listed(at: expired).isEmpty)
    }

    func testReadingsAreSmoothed() {
        var nearby = NearbyBluetoothDevices()
        nearby.record(id: firstID, name: "A", isConnectable: true, rssi: -60, at: now)
        nearby.record(id: firstID, name: "A", isConnectable: true, rssi: -90, at: now)

        // One weak advertisement moves the value a third of the way, not all of it.
        XCTAssertEqual(nearby.listed(at: now).first?.rssi, -70)
    }

    func testUnavailableSignalIsIgnored() {
        var nearby = NearbyBluetoothDevices()
        nearby.record(id: firstID, name: "A", isConnectable: true, rssi: 127, at: now)

        XCTAssertTrue(nearby.listed(at: now).isEmpty)
    }
}
