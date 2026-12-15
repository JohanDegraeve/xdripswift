import XCTest
@testable import xdrip

final class SyaiReportsTests: XCTestCase {
    func testListAndTokenRequests() {
        let list = SyaiReports.Request.list(2).call(account: "123")
        XCTAssertEqual(list.path, "glucose/token/report/queryReportList")
        XCTAssertEqual(list.body["userId"] as? String, "123")
        XCTAssertEqual(list.body["pageNumber"] as? Int, 2)
        XCTAssertEqual(list.body["pageSize"] as? Int, 10)
        let token = SyaiReports.Request.token(42).call(account: "123")
        XCTAssertEqual(token.path, "glucose/report/getUrlTokenObj")
        XCTAssertEqual(token.body as? [String: Int], ["deviceId": 42])
    }

    func testReportPage() throws {
        let row: [String: Any] = ["deviceId": 42, "serialNo": "TEST", "bindTime": 1700000000000,
                                  "realUnbindTime": 0, "unBindTime": 1700100000000, "url": NSNull()]
        let page = try SyaiReports.Page.parse(["totalPage": 2, "items": [row]] as [String: Any])
        XCTAssertEqual(page.totalPage, 2)
        XCTAssertEqual(page.items.first?.serialNo, "TEST")
        XCTAssertNotNil(page.items.first?.period)
        XCTAssertEqual(SyaiReports.Item.date(1700000000), SyaiReports.Item.date(1700000000000))
        XCTAssertNil(SyaiReports.Item.date(0))
    }

    func testEmptyAndMalformedResponses() throws {
        XCTAssertTrue(try SyaiReports.Page.parse(["totalPage": 0, "items": []] as [String: Any]).items.isEmpty)
        XCTAssertThrowsError(try SyaiReports.Page.parse(NSNull()))
        XCTAssertThrowsError(try SyaiReports.Page.parse(["items": [["url": "invalid"]]]))
    }

    func testOnlySecureFileLinks() {
        XCTAssertNotNil(SyaiReports.pdfURL("https://example.org/report.pdf?token=a%2Bb"))
        for value in ["", "file:///tmp/test.pdf", "http://example.org", "https://user@example.org", "/relative"] {
            XCTAssertNil(SyaiReports.pdfURL(value))
        }
    }
}
