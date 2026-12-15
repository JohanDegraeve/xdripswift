import XCTest
@testable import xdrip

final class SyaiSensorHistoryTests: XCTestCase {
    func testPastSensor() throws {
        let row: [String: Any] = ["serialNo": "TEST", "deviceId": 10, "bindTime": 1700000000000,
                                  "unbindTime": 1700086400000, "nbatchNo": "A", "ncBatchNo": "A", "sdBatchNo": "B"]
        let result = try SyaiSensorHistory.Page.parse(["items": [row], "totalPage": 2] as [String: Any])
        let sensor = try XCTUnwrap(result.items.first)
        XCTAssertEqual(sensor.serialNo, "TEST")
        XCTAssertEqual(sensor.duration, 86400)
        XCTAssertEqual(sensor.batches, "A, B")
        XCTAssertTrue(result.hasMore(after: 1, loaded: 1))
        XCTAssertFalse(result.hasMore(after: 2, loaded: 2))
    }

    func testMissingEndAndInvalidInterval() throws {
        let rows = [["bindTime": 1700000000, "unbindTime": 0], ["bindTime": 1700000000, "unbindTime": 1699999999]]
        let result = try SyaiSensorHistory.Page.parse(["items": rows, "totalCount": 3] as [String: Any])
        XCTAssertNil(result.items[0].end)
        XCTAssertEqual(result.items[0].start, Date(timeIntervalSince1970: 1700000000))
        XCTAssertTrue(result.items.allSatisfy { $0.duration == nil })
        XCTAssertTrue(result.hasMore(after: 1, loaded: 2))
        XCTAssertFalse(result.hasMore(after: 2, loaded: 3))
    }

    func testEmptyAndInvalidHistory() throws {
        let result = try SyaiSensorHistory.Page.parse(["items": []])
        XCTAssertFalse(result.hasMore(after: 1, loaded: 0))
        XCTAssertThrowsError(try SyaiSensorHistory.Page.parse(NSNull()))
        XCTAssertThrowsError(try SyaiSensorHistory.Page.parse(["totalPage": 1]))
    }

    func testCoefficientPositionsAndPrecision() {
        XCTAssertEqual(SyaiSensorHistory.Sensor.coefficients(" 0.012300,,-2.1e-5,NaN,4 "),
                       ["0.012300", "—", "-2.1e-5", "—", "4"])
        XCTAssertTrue(SyaiSensorHistory.Sensor.coefficients("").isEmpty)
        XCTAssertTrue(SyaiSensorHistory.Sensor.coefficients("NaN,inf").isEmpty)
    }

    func testSensorIdentity() throws {
        let row: [String: Any] = ["deviceId": 123, "mac": "aa:bb:cc:dd:ee:ff", "serialNo": "TEST"]
        let page = try SyaiSensorHistory.Page.parse(["items": [row]])
        let sensor = try XCTUnwrap(page.items.first)
        XCTAssertEqual(sensor.cloudID, "AABBCCDDEEFF")
        XCTAssertTrue(sensor.matches(123))
        XCTAssertFalse(sensor.matches(456))
    }

    func testCurrentSensorIsIndependentOfCloudHistory() throws {
        let current = SyaiSensorHistory.Sensor.current(id: "AABBCCDDEEFF", deviceId: 123, start: 1700000000000)
        XCTAssertEqual(current.cloudID, "AABBCCDDEEFF")
        XCTAssertEqual(current.start, Date(timeIntervalSince1970: 1700000000))
        let rows: [[String: Any]] = [
            ["deviceId": 123], ["mac": "aa:bb:cc:dd:ee:ff"], ["serialNo": "AABBCCDDEEFF"],
            ["deviceId": 456, "serialNo": "AABBCCDDEEFF"], ["mac": "001122334455"]
        ]
        let page = try SyaiSensorHistory.Page.parse(["items": rows])
        XCTAssertEqual(page.items.map { $0.represents(current) }, [true, true, true, false, false])
    }
}
