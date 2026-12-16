import XCTest
@testable import xdrip

final class SyaiSharingTests: XCTestCase {
    func testListFilters() {
        for kind in [SyaiSharing.Kind.link, .doctor] {
            let call = SyaiSharing.Request.list(kind).call
            XCTAssertEqual(call.method, "GET")
            XCTAssertEqual(call.path, "link/query/tagInvite/v2")
            XCTAssertEqual(call.fields as? [String: Int], ["inviteType": kind == .link ? 0 : 1])
        }
    }

    func testDoctor() throws {
        let contact = SyaiSharing.Contact.email("a@example.org")
        let verify = SyaiSharing.Request.verify(contact).call
        XCTAssertEqual(verify.method, "GET")
        XCTAssertEqual(verify.path, "link/verifyBeforeInviteDoctor")
        XCTAssertEqual(verify.fields as? [String: String], ["toMail": "a@example.org"])
        let doctor = try SyaiSharing.Doctor(["fullName": "Test", "practiceId": 42] as [String: Any])
        let call = SyaiSharing.Request.invite(contact, "", .doctor, [], doctor).call
        XCTAssertEqual(call.fields["practiceId"] as? Int, 42)
        XCTAssertEqual(call.fields["inviteType"] as? Int, 1)
        XCTAssertEqual(call.fields["dataSharingDTO"] as? [String: Bool], [:])
        XCTAssertNil(call.fields["toRemark"])
        XCTAssertThrowsError(try SyaiSharing.Doctor([:]))
    }

    func testLink() {
        let call = SyaiSharing.Request.invite(.phone("+421", "000000000"), "Test", .link, [.graph], nil).call
        XCTAssertEqual(call.method, "POST")
        XCTAssertEqual(call.path, "link/invite")
        XCTAssertEqual(call.fields["inviteType"] as? Int, 0)
        XCTAssertEqual(call.fields["toPhonePrefix"] as? String, "+421")
        XCTAssertEqual(call.fields["toPhone"] as? String, "000000000")
        XCTAssertNil(call.fields["toMail"])
        XCTAssertEqual(call.fields["toRemark"] as? String, "Test")
        XCTAssertEqual(call.fields["verifyingExistence"] as? Bool, true)
        XCTAssertEqual(call.fields["dataSharingDTO"] as? [String: Bool],
                       ["glucoseData": false, "graph": true, "tir": false, "summary": false,
                        "logbook": false, "glucoseReport": false])
    }

    func testInvitationStatuses() {
        let codes = ["CONFIRM", "NOT_CONFIRM", "REJECT", "EXPIRED"]
        let labels = codes.map(SyaiSharing.Entry.status)
        XCTAssertEqual(Set(labels).count, codes.count)
        for label in labels {
            XCTAssertFalse(label.isEmpty || codes.contains(label))
        }
        XCTAssertEqual(SyaiSharing.Entry.status("NEW_STATE"), "NEW_STATE")
        XCTAssertEqual(SyaiSharing.Entry.status(""), "")
    }

    func testEntries() throws {
        let entries = try SyaiSharing.Entry.list([["userName": "Test", "state": "CONFIRM"],
                                                  ["doctorName": "Doctor", "email": "d@example.org"]])
        XCTAssertEqual(entries.map(\.name), ["Test", "Doctor"])
        XCTAssertEqual(entries.map(\.details), [SyaiSharing.Entry.status("CONFIRM"), "d@example.org"])
        XCTAssertTrue(try SyaiSharing.Entry.list([]).isEmpty)
        XCTAssertThrowsError(try SyaiSharing.Entry.list(NSNull()))
    }

    func testManageInvitations() throws {
        for state in ["CONFIRM", "NOT_CONFIRM", "REJECT", "EXPIRED", "UNKNOWN"] {
            let item = SyaiSharing.Entry(name: "Test", details: "", inviteId: 7, state: state)
            XCTAssertEqual(item.manageableId, ["CONFIRM", "NOT_CONFIRM"].contains(state) ? 7 : nil)
        }
        let delete = SyaiSharing.Request.disconnect(7).call
        XCTAssertEqual(delete.method, "POST")
        XCTAssertEqual(delete.path, "link/delete/linkConnect")
        XCTAssertEqual(delete.fields as? [String: Int], ["inviteId": 7])
    }

    func testPermissionUpdate() throws {
        let detail = SyaiSharing.Request.detail(7).call
        XCTAssertEqual(detail.method, "GET")
        XCTAssertEqual(detail.path, "link/query/tagInviteInfo")
        XCTAssertEqual(detail.fields as? [String: Int], ["inviteId": 7])
        let update = SyaiSharing.Request.update(7, [.tir, .summary]).call
        XCTAssertEqual(update.method, "PUT")
        XCTAssertEqual(update.path, "link/update/home/dataAuth")
        XCTAssertEqual(update.fields["inviteId"] as? Int, 7)
        XCTAssertEqual(try SyaiSharing.Entry.permissions(update.fields), [.tir, .summary])
        XCTAssertThrowsError(try SyaiSharing.Entry.permissions(["dataSharingDTO": ["tir": true]]))
    }
}
