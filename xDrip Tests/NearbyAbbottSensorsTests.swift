//
//  NearbyAbbottSensorsTests.swift
//  xdrip
//

import CoreBluetooth
import XCTest
@testable import xdrip

final class NearbyAbbottSensorsTests: XCTestCase {
    private let now = Date(timeIntervalSince1970: 1_000_000)

    private func isAbbott(_ advertisementData: [String: Any]) -> Bool {
        NearbyAbbottSensors.isAbbott(advertisementData: advertisementData)
    }

    func testAbbottManufacturerDataIsRecognised() {
        // Company identifier 0x03BB arrives low byte first, followed by the sensor's own payload.
        let manufacturerData = Data([0xBB, 0x03, 0x12, 0x34, 0x0B, 0x0F, 0x77, 0x00])
        XCTAssertTrue(isAbbott([CBAdvertisementDataManufacturerDataKey: manufacturerData]))
    }

    func testLibre2ServiceIsRecognised() {
        XCTAssertTrue(isAbbott([CBAdvertisementDataServiceUUIDsKey: [CBUUID(string: "FDE3")]]))
    }

    func testLibre3ServiceIsRecognised() {
        let services = [CBUUID(string: "089810CC-EF89-11E9-81B4-2A2AE2DBCCE4")]
        XCTAssertTrue(isAbbott([CBAdvertisementDataServiceUUIDsKey: services]))
    }

    func testOtherDevicesAreNotRecognised() {
        XCTAssertFalse(isAbbott([:]))
        XCTAssertFalse(isAbbott([CBAdvertisementDataServiceUUIDsKey: [CBUUID(string: "180D")]]))
        XCTAssertFalse(isAbbott([CBAdvertisementDataManufacturerDataKey: Data([0x4C, 0x00, 0x10, 0x05])]))
        // The identifier only counts in the first two bytes, not later in another maker's payload.
        XCTAssertFalse(isAbbott([CBAdvertisementDataManufacturerDataKey: Data([0x4C, 0x00, 0xBB, 0x03])]))
    }

    func testStrongestSensorIsListedFirst() {
        var nearby = NearbyAbbottSensors()
        nearby.record(name: "A1B2C3D4E5F6", rssi: -81, at: now)
        nearby.record(name: "A1B2C3D4E5F7", rssi: -69, at: now)

        XCTAssertEqual(nearby.listed(at: now).map(\.name), ["A1B2C3D4E5F7", "A1B2C3D4E5F6"])
    }

    func testEqualSignalsAreListedByName() {
        var nearby = NearbyAbbottSensors()
        nearby.record(name: "B", rssi: -70, at: now)
        nearby.record(name: "A", rssi: -70, at: now)

        XCTAssertEqual(nearby.listed(at: now).map(\.name), ["A", "B"])
    }

    func testSensorStaysListedBetweenWakeUps() {
        // An unconnected Libre 2 only advertises for a moment about once a minute.
        var nearby = NearbyAbbottSensors()
        nearby.record(name: "A", rssi: -60, at: now)

        XCTAssertEqual(nearby.listed(at: now.addingTimeInterval(65)).map(\.name), ["A"])
    }

    func testSilentSensorIsDropped() {
        var nearby = NearbyAbbottSensors()
        nearby.record(name: "A", rssi: -60, at: now)
        nearby.record(name: "B", rssi: -70, at: now.addingTimeInterval(60))

        XCTAssertEqual(nearby.listed(at: now.addingTimeInterval(89.9)).map(\.name), ["A", "B"])
        XCTAssertEqual(nearby.listed(at: now.addingTimeInterval(90)).map(\.name), ["B"])
    }

    func testReadingsAreSmoothed() {
        var nearby = NearbyAbbottSensors()
        nearby.record(name: "A", rssi: -60, at: now)
        nearby.record(name: "A", rssi: -90, at: now)

        // One weak advertisement moves the value a third of the way, not all of it.
        XCTAssertEqual(nearby.listed(at: now).first?.rssi, -70)
    }

    func testUnavailableSignalIsIgnored() {
        var nearby = NearbyAbbottSensors()
        nearby.record(name: "A", rssi: 127, at: now)

        XCTAssertTrue(nearby.listed(at: now).isEmpty)
    }
}
