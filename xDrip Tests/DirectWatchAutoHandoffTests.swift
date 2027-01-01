import CoreBluetooth
import XCTest
@testable import xdrip

final class DirectWatchAutoHandoffTests: XCTestCase {
    private typealias Auto = DirectWatchAutoHandoff
    private let start = Date(timeIntervalSince1970: 1_700_000_000)
    private let uid = Data([1, 2, 3, 4, 5, 6, 7, 8])
    private let generation = UUID()
    private var anchor: Auto.Anchor { .init(sensorMinute: 5_000, receivedAt: start) }

    private func at(_ minutes: Double) -> Date { start.addingTimeInterval(minutes * 60) }

    private func mode(generation: UUID? = nil, revision: Double = 1, isEnabled: Bool = true, uid: Data? = nil) -> Auto.Mode {
        .init(generation: generation ?? self.generation, revision: revision, isEnabled: isEnabled, sensorUID: uid ?? self.uid, profile: Data([9]))
    }

    private func record() -> Auto.WatchRecord { .init(mode: mode(), peripheralID: UUID(), anchor: anchor) }

    private func news(at minutes: Double, bluetooth: Bool = true, link: Bool = true, reading: Double? = nil,
                      generation: UUID? = nil, uid: Data? = nil) -> Auto.PhoneEvidence {
        .init(generation: generation ?? self.generation, sensorUID: uid ?? self.uid, measuredAt: at(minutes),
              isBluetoothOn: bluetooth, isLinkEnabled: link, lastOwnReadingAt: reading.map(at))
    }

    private func read(_ record: inout Auto.WatchRecord, _ minutes: Double) {
        record.readingReceived(sensorMinute: UInt16(5_000 + Int(minutes)), at: at(minutes))
    }

    private func releases(_ record: Auto.WatchRecord, _ minutes: Double) -> Bool { record.releaseDecision(at: at(minutes)).releases }

    // MARK: - Numbers

    func testAnOldDexcomSetupDoesNotEndANewerMode() {
        func mode(_ isEnabled: Bool) -> DirectWatchAutoHandoff.Mode {
            .init(generation: UUID(), revision: 10, isEnabled: isEnabled, sensorUID: Data([1]), profile: Data())
        }
        func isOutdated(_ isEnabled: Bool?, _ isConfigured: Bool?, _ revision: Double, _ mode: DirectWatchAutoHandoff.Mode?) -> Bool {
            DirectWatchAutoHandoff.isOutdatedSetup(isEnabled: isEnabled, isConfigured: isConfigured, revision: revision, activeMode: mode)
        }
        XCTAssertTrue(isOutdated(true, true, 9, mode(true)))
        XCTAssertTrue(isOutdated(false, true, 9, mode(true)), "a paused one, too")
        XCTAssertFalse(isOutdated(true, true, 11, mode(true)), "the user set it up later")
        XCTAssertFalse(isOutdated(false, false, 9, mode(true)), "it only says that there is none")
        XCTAssertFalse(isOutdated(true, true, 9, mode(false)))
        XCTAssertFalse(isOutdated(true, true, 9, nil))
    }

    func testTheWatchKnowsItsHighestNumberFromEveryPlace() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let suite = UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let uid = Data([1, 2, 3, 4, 5, 6, 7, 8])
        func highest() throws -> UInt16 { try DirectWatchAutoHandoff.highestWatchNumber(directory: directory, sensorUID: uid, unlockCode: 42, defaults: defaults).number }
        XCTAssertEqual(try highest(), 0)
        let manual = DirectWatchAutoHandoff.manualNumberURL(directory: directory, sensorUID: uid, unlockCode: 42)
        try JSONEncoder().encode(UInt16(20)).write(to: manual)
        XCTAssertEqual(try highest(), 20)
        let store = DirectWatchAutoHandoff.NumberStore(directory: directory, sensorUID: uid, unlockCode: 42)
        try DirectWatchSettings.writeJSONAtomically(DirectWatchAutoHandoff.Reservation(number: 31, minute: 15), to: store.url)
        XCTAssertEqual(try highest(), 31)
        defaults.libreActiveSensorUnlockCount = 40
        XCTAssertEqual(try highest(), 31, "of another sensor")
        defaults.libreSensorUID = uid
        XCTAssertEqual(try highest(), 40)
        // A damaged file doesn't hide the others, and one that can't be read now is not the same as none.
        try Data("x".utf8).write(to: manual)
        XCTAssertEqual(try highest(), 40)
        try FileManager.default.removeItem(at: manual)
        try FileManager.default.createDirectory(at: manual, withIntermediateDirectories: false)
        XCTAssertThrowsError(try highest())
        // A collection that continues uses what can be read, whichever file that is.
        XCTAssertEqual(store.highestReadable(), 31)
        try FileManager.default.removeItem(at: manual)
        try JSONEncoder().encode(UInt16(44)).write(to: manual)
        try FileManager.default.removeItem(at: store.url)
        try FileManager.default.createDirectory(at: store.url, withIntermediateDirectories: false)
        XCTAssertThrowsError(try highest())
        XCTAssertEqual(store.highestReadable(), 44)
        // But it doesn't unlock before it knows both. A damaged file must not lock the sensor out for good.
        XCTAssertNil(store.nextManualNumber(after: 50))
        try FileManager.default.removeItem(at: store.url)
        XCTAssertEqual(store.nextManualNumber(after: 40), 45)
        XCTAssertEqual(store.nextManualNumber(after: 50), 51)
        XCTAssertNil(store.nextManualNumber(after: .max))
        try Data("x".utf8).write(to: store.url)
        XCTAssertEqual(store.nextManualNumber(after: 40), 45)
    }

    func testTheLatestReadingDoesNotDependOnTheClock() {
        func reading(_ minute: Int, at seconds: Double, isHistory: Bool = false, prefix: String = "libre2:01:") -> DirectWatchBgReading {
            .init(id: "\(prefix)\(minute)", physicalSensorSessionId: "session", timeStamp: Date(timeIntervalSince1970: seconds), mgDl: 100,
                  overlapWindow: 30, watchCollectedAt: nil, watchBackfilled: isHistory)
        }
        // The clock went back by 100 s after minute 11.
        let readings = [reading(11, at: 660), reading(12, at: 620), reading(13, at: 700, isHistory: true), reading(99, at: 900, prefix: "other:")]
        XCTAssertEqual(DirectWatchAutoHandoff.latestLiveReading(in: readings, prefix: "libre2:01:"), readings[1])
        XCTAssertNil(DirectWatchAutoHandoff.latestLiveReading(in: [], prefix: "libre2:01:"))
    }

    /// The Watch must not let go just above the low limit while glucose falls. The low would come while nobody collects.
    func testAFallCountsAsIfItGoesOnAfterARelease() {
        func reading(_ minute: Int, _ mgDl: Double, isHistory: Bool = false) -> DirectWatchBgReading {
            .init(id: "libre2:01:\(minute)", physicalSensorSessionId: "session", timeStamp: at(Double(minute)), mgDl: mgDl,
                  overlapWindow: 30, watchCollectedAt: nil, watchBackfilled: isHistory)
        }
        func expected(_ readings: DirectWatchBgReading...) -> Double? {
            DirectWatchAutoHandoff.glucoseAfterRelease(in: readings, prefix: "libre2:01:")
        }
        XCTAssertNil(expected())
        XCTAssertEqual(expected(reading(20, 100)), 100, "no trend known")
        XCTAssertEqual(expected(reading(16, 108, isHistory: true), reading(20, 100)), 80)
        XCTAssertEqual(expected(reading(12, 108), reading(16, 90, isHistory: true), reading(20, 100)), 90, "a rise since then does not hide the fall")
        XCTAssertEqual(expected(reading(10, 90), reading(17, 112), reading(20, 100)), 60, "glucose rose first, and falls now")
        XCTAssertEqual(expected(reading(16, 80), reading(20, 100)), 100, "a rise does not hide a low")
        XCTAssertEqual(expected(reading(9, 200), reading(18, 200), reading(20, 100)), 100, "too old, or too close to tell")
        XCTAssertEqual(expected(reading(20, 100), reading(21, 90, isHistory: true)), 100, "history can be newer than the live reading")
    }

    func testNumbersKeepTheirParityAndRiseAcrossDevices() throws {
        let phone = try Auto.nextNumber(after: nil, anchor: anchor, at: start, device: .phone).get()
        let watch = try Auto.nextNumber(after: nil, anchor: anchor, at: at(1), device: .watch).get()
        let phoneAgain = try Auto.nextNumber(after: phone, anchor: anchor, at: at(2), device: .phone).get()
        XCTAssertEqual([phone.number, watch.number, phoneAgain.number], [10_000, 10_003, 10_004])
    }

    /// The iPhone connects a minute after the Watch, before it hears which number the Watch used. A sensor refuses a lower one.
    func testTheIPhonesNumberIsHigherAMinuteAfterTheWatchWithoutAReport() throws {
        for (watchOffset, phoneOffset) in [(1.0, -1.0), (-1, 1), (-1, -1), (1, 1), (0, -1)] {
            let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
            defer { try? FileManager.default.removeItem(at: directory) }
            let phone = Auto.PhoneNumbers(directory: directory.appendingPathComponent("phone"))
            let watch = Auto.NumberStore(directory: directory.appendingPathComponent("watch"), sensorUID: uid, unlockCode: 1)
            XCTAssertTrue(phone.turnOn(sensorUID: uid, unlockCode: 1))
            phone.frameReceived(sensorMinute: 5_000, sensorUID: uid, at: start)
            var highest: UInt16 = 0
            for round in 0..<8 {
                let minute = Double(1 + round * 5)
                let watchNumber = try watch.reserve(anchor: anchor, at: at(minute).addingTimeInterval(watchOffset), device: .watch).get().number
                XCTAssertGreaterThan(watchNumber, highest)
                guard case .number(let phoneNumber) = phone.next(after: 0, sensorUID: uid, unlockCode: 1,
                                                                 at: at(minute + 1).addingTimeInterval(phoneOffset)) else { return XCTFail("no number") }
                XCTAssertGreaterThan(phoneNumber, watchNumber, "round \(round), offsets \(watchOffset) and \(phoneOffset)")
                highest = phoneNumber
            }
        }
    }

    func testOnlyAnImmediateHangUpPointsToALowNumber() {
        let sent = Auto.SentNumber(number: 10_002, sentAt: start)
        let hungUp = Auto.describe(CBError(.peripheralDisconnected))
        XCTAssertEqual(sent.note(disconnectedWith: hungUp, at: start.addingTimeInterval(0.4)),
                       ", number 10002 probably too low, the sensor hung up at once")
        XCTAssertEqual(sent.note(disconnectedWith: hungUp, at: start.addingTimeInterval(20)), "")
        XCTAssertEqual(sent.note(disconnectedWith: Auto.describe(CBError(.connectionTimeout)), at: start), "")
        XCTAssertEqual(sent.note(disconnectedWith: "", at: start), "", "the device itself closed it")
    }

    func testMinuteIsStableAroundTheConnectionSecond() {
        for seconds in [-20.0, -2, 0, 2, 20] {
            XCTAssertEqual(anchor.minute(at: at(1).addingTimeInterval(seconds)), 5_001)
        }
        XCTAssertNil(anchor.minute(at: at(-6_000)))
        XCTAssertNil(anchor.minute(at: at(70_000)))
        XCTAssertEqual(anchor.nextMinuteStart(after: start), at(0.5))
        XCTAssertEqual(anchor.nextMinuteStart(after: at(0.75)), at(1.5))
    }

    func testEachDeviceUsesOneNumberPerMinute() {
        let last = Auto.Reservation(number: 10_000, minute: 5_000)
        XCTAssertEqual(Auto.nextNumber(after: last, anchor: anchor, at: start.addingTimeInterval(20), device: .phone), .failure(.minuteAlreadyUsed))
        // The iPhone knows that the Watch used this minute's odd number.
        XCTAssertEqual(Auto.nextNumber(after: nil, otherKnownNumber: 10_001, anchor: anchor, at: start, device: .phone), .failure(.minuteAlreadyUsed))
        XCTAssertEqual(Auto.nextNumber(after: nil, otherKnownNumber: 10_001, anchor: anchor, at: at(1), device: .phone),
                       .success(.init(number: 10_002, minute: 5_001)))
    }

    func testNumbersStayAboveOlderOnesAheadOfTheSensorAge() {
        let ahead = Auto.Reservation(number: 12_000, minute: 6_000)
        XCTAssertEqual(Auto.nextNumber(after: ahead, anchor: anchor, at: start, device: .phone), .success(.init(number: 12_002, minute: 5_000)))
        XCTAssertEqual(Auto.nextNumber(after: nil, otherKnownNumber: 12_000, anchor: anchor, at: start, device: .watch),
                       .success(.init(number: 12_001, minute: 5_000)))
    }

    func testUnknownAgeAndOverflowAreRefused() {
        XCTAssertEqual(Auto.nextNumber(after: nil, anchor: nil, at: start, device: .watch), .failure(.ageUnknown))
        XCTAssertEqual(Auto.nextNumber(after: nil, anchor: anchor, at: at(-6_000), device: .phone), .failure(.ageUnknown))
        XCTAssertEqual(Auto.nextNumber(after: nil, otherKnownNumber: .max, anchor: anchor, at: start, device: .phone), .failure(.outOfRange))
        XCTAssertEqual(Auto.nextNumber(after: nil, otherKnownNumber: .max - 1, anchor: anchor, at: start, device: .watch), .failure(.outOfRange))
        XCTAssertEqual(try? Auto.nextNumber(after: nil, anchor: anchor, at: at(18_000), device: .watch).get().number, 46_001, "at the end of the longest life")
    }

    func testReservationsSurviveARelaunchAndSeparateSensors() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = Auto.NumberStore(directory: directory, sensorUID: uid, unlockCode: 42)
        XCTAssertEqual(store.reserve(anchor: anchor, at: start, device: .watch), .success(.init(number: 10_001, minute: 5_000)))
        let relaunched = Auto.NumberStore(directory: directory, sensorUID: uid, unlockCode: 42)
        XCTAssertEqual(relaunched.reserve(anchor: anchor, at: start, device: .watch), .failure(.minuteAlreadyUsed))
        XCTAssertEqual(relaunched.reserve(anchor: anchor, at: at(1), device: .watch), .success(.init(number: 10_003, minute: 5_001)))
        let other = Auto.NumberStore(directory: directory, sensorUID: Data([7]), unlockCode: 42)
        XCTAssertEqual(other.reserve(anchor: anchor, at: start, device: .watch), .success(.init(number: 10_001, minute: 5_000)))
    }

    func testNoNumberIsGivenWhenItCannotBeSavedOrRead() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = Auto.NumberStore(directory: directory, sensorUID: uid, unlockCode: 42)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try Data("broken".utf8).write(to: store.url)
        XCTAssertEqual(store.reserve(anchor: anchor, at: start, device: .watch), .failure(.storage))
        // The parent is a file, so the folder cannot be created.
        let blocked = Auto.NumberStore(directory: store.url, sensorUID: uid, unlockCode: 42)
        XCTAssertEqual(blocked.reserve(anchor: anchor, at: start, device: .watch), .failure(.storage))
    }

    // MARK: - Holding and releasing

    func testRecentNewsAllowsAReleaseAfterTenMinutes() {
        var record = record()
        read(&record, 0)
        XCTAssertTrue(record.apply(news(at: 1), at: at(1)))
        XCTAssertFalse(releases(record, 9.9))
        XCTAssertTrue(releases(record, 10))
    }

    func testSilenceDoesNotBlockARelease() {
        var record = record()
        read(&record, 0)
        XCTAssertFalse(releases(record, 19.9))
        XCTAssertTrue(releases(record, 20))
        // Old news counts as silence.
        XCTAssertTrue(record.apply(news(at: 1), at: at(1)))
        XCTAssertFalse(releases(record, 17))
        XCTAssertTrue(releases(record, 20))
    }

    func testAPhoneThatCannotCollectPostponesTheRelease() {
        for blocked in [news(at: 5, bluetooth: false), news(at: 5, link: false)] {
            var record = record()
            read(&record, 0)
            XCTAssertTrue(record.apply(blocked, at: at(5)))
            XCTAssertFalse(releases(record, 60))
            // The correction may never arrive.
            XCTAssertTrue(releases(record, 126))
        }
    }

    func testFailedTriesWaitLonger() {
        var record = record()
        var minute = 0.0
        read(&record, minute)
        for hold in [10.0, 20, 40, 60, 60] {
            XCTAssertTrue(record.apply(news(at: minute + hold - 1), at: at(minute + hold - 1)))
            XCTAssertFalse(releases(record, minute + hold - 0.1))
            XCTAssertTrue(releases(record, minute + hold))
            record.release(at: at(minute + hold))
            minute += hold + 3
            read(&record, minute)
        }
        XCTAssertEqual(record.failedTries, 5)
    }

    func testBlindTriesWaitTwentyThenFortyMinutes() {
        var record = record()
        read(&record, 0)
        record.release(at: at(20))
        read(&record, 23)
        XCTAssertFalse(releases(record, 62))
        XCTAssertTrue(releases(record, 63))
    }

    func testAfterTwoCostlyBlindTriesTheNextOnesAreTwoHoursApart() {
        var record = record()
        read(&record, 0)
        record.release(at: at(20))
        read(&record, 30)
        XCTAssertEqual(record.costlyReturns, 1)
        record.release(at: at(68))
        read(&record, 80)
        XCTAssertEqual(record.costlyReturns, 2)
        XCTAssertFalse(releases(record, 199))
        XCTAssertTrue(releases(record, 200))
        var informed = record
        XCTAssertTrue(informed.apply(news(at: 150), at: at(150)))
        XCTAssertEqual(informed.costlyReturns, 0)
        XCTAssertTrue(releases(informed, 150))
        // The iPhone gets the sensor back in the end, also without any news.
        record.release(at: at(200))
        read(&record, 208)
        XCTAssertEqual(record.costlyReturns, 3)
        XCTAssertFalse(releases(record, 327))
        XCTAssertTrue(releases(record, 328))
    }

    func testAReturnFiveMinutesAfterTheDelayIsCostly() {
        var record = record()
        read(&record, 0)
        record.release(at: at(20))
        read(&record, 28)
        XCTAssertEqual(record.costlyReturns, 1)
        XCTAssertEqual(record.failedTries, 1)
    }

    func testTheWatchKeepsTheSensorWhileGlucoseIsLow() {
        var record = record()
        read(&record, 0)
        XCTAssertTrue(record.releaseDecision(at: at(60)).releases)
        XCTAssertFalse(record.releaseDecision(at: at(60), isLow: true).releases)
        XCTAssertFalse(record.releaseDecision(at: at(60), gap: 360, isLow: true).releases, "a silent link is only closed")
        XCTAssertTrue(record.apply(news(at: 60), at: at(60)))
        XCTAssertFalse(record.releaseDecision(at: at(60), isLow: true).releases)
        XCTAssertTrue(record.releaseDecision(at: at(60)).releases)
    }

    func testAConnectedWatchWithoutReadingsReleasesEarly() {
        var record = record()
        XCTAssertEqual(record.gapWhileConnected(at: at(50)), 0)
        _ = record.connected(at: at(0))
        read(&record, 0)
        XCTAssertEqual(record.gapWhileConnected(at: at(4)), 240)
        XCTAssertFalse(record.releaseDecision(at: at(5), gap: 300).releases)
        XCTAssertTrue(record.releaseDecision(at: at(6), gap: 360).releases)
        XCTAssertTrue(record.apply(news(at: 6, bluetooth: false), at: at(6)))
        XCTAssertFalse(record.releaseDecision(at: at(6), gap: 360).releases)
        // A dropped link is not a silent one.
        record.linkLost()
        XCTAssertEqual(record.gapWhileConnected(at: at(30)), 0)
    }

    func testLongBlindAbsencesAreSuccessesAndAllowMoreTries() {
        var record = record()
        read(&record, 0)
        record.release(at: at(20))
        read(&record, 120)
        XCTAssertTrue(releases(record, 140))
        record.release(at: at(140))
        read(&record, 300)
        XCTAssertEqual(record.costlyReturns, 0)
        XCTAssertEqual(record.failedTries, 0)
        XCTAssertFalse(releases(record, 319))
        XCTAssertTrue(releases(record, 320))
    }

    func testALongAbsenceEndsARowOfCostlyReturns() {
        var record = record()
        read(&record, 0)
        record.release(at: at(20))
        read(&record, 30)
        XCTAssertEqual(record.costlyReturns, 1)
        record.release(at: at(68))
        read(&record, 200)
        XCTAssertEqual(record.costlyReturns, 0)
    }

    func testLateNewsCorrectsBothCountsAfterALongAbsence() {
        var record = record()
        read(&record, 0)
        record.release(at: at(20))
        read(&record, 30)
        record.release(at: at(68))
        read(&record, 200)
        XCTAssertTrue(record.apply(news(at: 201, bluetooth: false, reading: -5), at: at(201)))
        XCTAssertEqual(record.failedTries, 2)
        XCTAssertEqual(record.costlyReturns, 2)
        // Later news that the iPhone is ready allows tries again.
        XCTAssertTrue(record.apply(news(at: 210, reading: -5), at: at(210)))
        XCTAssertEqual(record.costlyReturns, 0)
    }

    func testAPromptReturnBreaksTheRowOfCostlyOnes() {
        var record = record()
        read(&record, 0)
        record.release(at: at(20))
        read(&record, 30)
        record.release(at: at(68))
        read(&record, 71)
        XCTAssertEqual(record.costlyReturns, 0)
    }

    // MARK: - What happened after a release

    func testALongAbsenceIsAssumedToBeThePhoneUntilNewsSaysOtherwise() {
        var record = record()
        read(&record, 0)
        record.release(at: at(20))
        read(&record, 23)
        XCTAssertEqual(record.failedTries, 1)
        record.release(at: at(63))
        read(&record, 90)
        XCTAssertEqual(record.failedTries, 0)
        XCTAssertTrue(record.apply(news(at: 91, reading: -5), at: at(91)))
        XCTAssertEqual(record.failedTries, 2)
    }

    func testLatePhoneReadingsCorrectAFailedTry() {
        var record = record()
        read(&record, 0)
        record.release(at: at(10))
        read(&record, 17)
        XCTAssertEqual(record.failedTries, 1)
        XCTAssertTrue(record.apply(news(at: 18, reading: 14), at: at(18)))
        XCTAssertEqual(record.failedTries, 0)
    }

    func testAShortPhoneCollectionKeepsEarlierFailures() {
        var record = record()
        read(&record, 0)
        record.release(at: at(10))
        read(&record, 13)
        record.release(at: at(33))
        XCTAssertTrue(record.apply(news(at: 38, reading: 37), at: at(38)))
        read(&record, 39)
        XCTAssertEqual(record.failedTries, 1)
        record.release(at: at(59))
        XCTAssertTrue(record.apply(news(at: 80, reading: 79), at: at(80)))
        read(&record, 81)
        XCTAssertEqual(record.failedTries, 0)
    }

    func testNewsWrittenBeforeTheReturnDoesNotSettleIt() {
        var record = record()
        read(&record, 0)
        record.release(at: at(20))
        read(&record, 40)
        XCTAssertTrue(record.apply(news(at: 21, reading: -5), at: at(41)))
        XCTAssertEqual(record.failedTries, 0)
        XCTAssertNotNil(record.lastReturn)
    }

    func testNewsIsCheckedAndOrderedByItsOwnTime() {
        var record = record()
        XCTAssertFalse(record.apply(news(at: 1, generation: UUID()), at: at(1)))
        XCTAssertFalse(record.apply(news(at: 1, uid: Data([3])), at: at(1)))
        XCTAssertFalse(record.apply(news(at: 10), at: at(1)))
        XCTAssertTrue(record.apply(news(at: 5, bluetooth: false), at: at(6)))
        XCTAssertFalse(record.apply(news(at: 4), at: at(7)))
        XCTAssertEqual(record.phoneNews(at: at(7)), .unable)
    }

    // MARK: - Drops

    func testAShortDropContinuesTheHoldAndALongOneStartsANewOne() {
        var record = record()
        read(&record, 0)
        let episode = record.episode
        read(&record, 5)
        record.linkLost()
        XCTAssertEqual(record.phase, .waiting)
        XCTAssertEqual(record.nextRequest(at: at(5)), .now)
        read(&record, 8)
        XCTAssertEqual(record.holdStartedAt, start)
        XCTAssertEqual(record.episode, episode)
        record.linkLost()
        read(&record, 30)
        XCTAssertEqual(record.holdStartedAt, at(30))
        XCTAssertNotEqual(record.episode, episode)
    }

    func testAPhoneReadingDuringADropStartsANewHold() {
        var record = record()
        read(&record, 0)
        record.linkLost()
        XCTAssertTrue(record.apply(news(at: 3, reading: 2), at: at(3)))
        read(&record, 4)
        XCTAssertEqual(record.holdStartedAt, at(4))
    }

    // MARK: - Delays and failures

    func testReleaseDelayIsRecomputedAfterARelaunch() throws {
        var record = record()
        read(&record, 0)
        record.release(at: at(20))
        XCTAssertEqual(record.nextRequest(at: at(20)), .delayed(135))
        let restored = try JSONDecoder().decode(Auto.WatchRecord.self, from: JSONEncoder().encode(record))
        XCTAssertEqual(restored, record)
        XCTAssertEqual(restored.nextRequest(at: at(21)), .delayed(75))
        XCTAssertEqual(restored.nextRequest(at: at(23)), .now)
        // A clock that was set back.
        XCTAssertEqual(restored.nextRequest(at: at(-600)), .delayed(600))
    }

    func testConnectionsWithoutAReadingLeadToAPause() {
        var record = record()
        record.connectionEndedWithoutReading(at: at(0))
        record.connectionEndedWithoutReading(at: at(1))
        XCTAssertEqual(record.nextRequest(at: at(1)), .now)
        record.connectionEndedWithoutReading(at: at(2))
        XCTAssertEqual(record.nextRequest(at: at(2)), .delayed(600))
        XCTAssertEqual(record.delayReason, .noReadings)
        // A refused number later must not shorten the pause.
        record.numberRefused(.minuteAlreadyUsed, at: at(3))
        XCTAssertEqual(record.nextRequest(at: at(3)), .delayed(540))
        read(&record, 12)
        XCTAssertEqual(record.nextRequest(at: at(12)), .now)
        XCTAssertEqual(record.connectionsWithoutReading, 0)
    }

    func testARefusedNumberWaitsForTheNextMinute() {
        var record = record()
        record.numberRefused(.minuteAlreadyUsed, at: start.addingTimeInterval(10))
        XCTAssertEqual(record.nextRequest(at: start.addingTimeInterval(10)), .notBefore(at(0.5)), "watchOS is minutes late with a delay")
        for _ in 0..<4 { XCTAssertEqual(record.connected(at: start.addingTimeInterval(12)), .expected, "the request had no delay") }
        XCTAssertFalse(record.delayIsUnavailable(at: at(1)))
        record.numberRefused(.outOfRange, at: at(1))
        XCTAssertEqual(record.nextRequest(at: at(1)), .delayed(600))
    }

    /// Three connections half a minute after a release, while the delay is 135 seconds. Returns the last minute.
    private func breakDelays(_ record: inout Auto.WatchRecord) -> Double {
        var minute = 0.0
        read(&record, minute)
        for number in 1...3 {
            record.release(at: at(minute + 40))
            minute += 40.5
            XCTAssertEqual(record.connected(at: at(minute)), number == 3 ? .delayStoppedWorking : .early)
            read(&record, minute)
        }
        return minute
    }

    func testAnIPhoneThatCanCollectGetsTheSensorAlsoWithoutDelays() {
        var record = record()
        let minute = breakDelays(&record)
        // The iPhone got the sensor after none of the three releases, so this is the longest hold.
        XCTAssertTrue(record.apply(news(at: minute + 59), at: at(minute + 59)))
        XCTAssertFalse(releases(record, minute + 59))
        XCTAssertTrue(releases(record, minute + 60))
        XCTAssertFalse(record.releaseDecision(at: at(minute + 60), isLow: true).releases)
        XCTAssertFalse(releases(record, minute + 119), "old news is none")
        XCTAssertTrue(releases(record, minute + 120), "but the iPhone gets a chance now and then")
        record.release(at: at(minute + 60))
        XCTAssertEqual(record.nextRequest(at: at(minute + 60)), .notBefore(at(minute + 62.25)))
        // After a success it is the shortest one again.
        XCTAssertTrue(record.apply(news(at: minute + 80, reading: minute + 80), at: at(minute + 80)))
        _ = record.connected(at: at(minute + 90))
        read(&record, minute + 90)
        XCTAssertTrue(record.apply(news(at: minute + 100, reading: minute + 80), at: at(minute + 100)))
        XCTAssertTrue(releases(record, minute + 100))
    }

    func testRepeatedEarlyConnectionsMakeReleasesRareForADay() {
        var record = record()
        let minute = breakDelays(&record)
        XCTAssertTrue(record.delayIsUnavailable(at: at(minute)))
        XCTAssertFalse(releases(record, minute + 119))
        XCTAssertTrue(releases(record, minute + 120))
        XCTAssertFalse(record.resumeDelaysIfDue(at: at(minute + 1_439)))
        XCTAssertTrue(releases(record, minute + 1_440))
        XCTAssertTrue(record.resumeDelaysIfDue(at: at(minute + 1_440)))
        XCTAssertFalse(record.resumeDelaysIfDue(at: at(minute + 1_441)))
        XCTAssertEqual(record.earlyConnections, 0)
    }

    func testPausesStillHoldWithoutDelayedRequests() {
        var record = record()
        let minute = breakDelays(&record)
        XCTAssertEqual(record.nextRequest(at: at(minute)), .now)
        for _ in 0..<3 { record.connectionEndedWithoutReading(at: at(minute)) }
        XCTAssertEqual(record.nextRequest(at: at(minute)), .notBefore(at(minute + 10)))
        XCTAssertEqual(record.nextRequest(at: at(minute + 10)), .now)
        record.numberRefused(.outOfRange, at: at(minute + 20))
        XCTAssertEqual(record.nextRequest(at: at(minute + 20)), .notBefore(at(minute + 30)))
    }

    func testARefusedDelayAsksAtOnceAfterAReleaseButKeepsAPause() {
        var released = record()
        read(&released, 0)
        released.release(at: at(20))
        XCTAssertFalse(released.delayedRequestFailed(at: at(20)))
        XCTAssertFalse(released.delayedRequestFailed(at: at(20)))
        XCTAssertEqual(released.nextRequest(at: at(20)), .delayed(135))
        XCTAssertTrue(released.delayedRequestFailed(at: at(20)))
        XCTAssertEqual(released.nextRequest(at: at(20)), .now)
        var paused = record()
        for _ in 0..<3 { paused.connectionEndedWithoutReading(at: start) }
        for _ in 0..<3 { _ = paused.delayedRequestFailed(at: start) }
        XCTAssertEqual(paused.nextRequest(at: start), .notBefore(at(10)))
    }

    func testAClockSetBackDoesNotExtendTheTimeWithoutDelays() {
        var record = record()
        for _ in 0..<3 { _ = record.delayedRequestFailed(at: at(5_000)) }
        XCTAssertTrue(record.delayIsUnavailable(at: at(5_001)))
        XCTAssertFalse(record.delayIsUnavailable(at: start))
    }

    func testAConnectionOnTimeClearsTheEarlyOnes() {
        var record = record()
        read(&record, 0)
        record.release(at: at(20))
        XCTAssertEqual(record.connected(at: at(20.5)), .early)
        XCTAssertEqual(record.connected(at: at(22.25)), .expected)
        XCTAssertEqual(record.earlyConnections, 0)
    }

    func testAClockSetBackDoesNotKeepTheHoldOpen() {
        var record = record()
        read(&record, 1_000)
        record.correctFutureTimes(at: at(0))
        record.readingReceived(sensorMinute: 6_001, at: at(0))
        XCTAssertEqual(record.holdStartedAt, at(0))
        XCTAssertTrue(releases(record, 20))
    }

    func testAnIPhoneReadingFromBeforeAClockChangeHidesNoMissingReading() {
        for isReportedAgain in [false, true] {
            var record = record()
            XCTAssertTrue(record.apply(news(at: 60, reading: 60), at: at(60)))
            // Both clocks are set back by an hour. The iPhone still names its last reading from before.
            if isReportedAgain { XCTAssertTrue(record.apply(news(at: 1, reading: 60), at: at(1))) }
            record.correctFutureTimes(at: at(2))
            read(&record, 2)
            XCTAssertEqual(record.lastReadingWithoutSuccessor, at(2))
            XCTAssertTrue(record.apply(news(at: 5, reading: 4), at: at(5)))
            XCTAssertNil(record.lastReadingWithoutSuccessor)
        }
    }

    func testAClockSetBackDoesNotHoldBackUploads() {
        let retry = DirectWatchUploadRetry.self
        XCTAssertTrue(retry.isDue(nil, at: start))
        XCTAssertTrue(retry.isDue(start, at: start))
        XCTAssertFalse(retry.isDue(start + retry.maximumDelay, at: start))
        XCTAssertTrue(retry.isDue(start + 2 * retry.maximumDelay, at: start))
    }

    // MARK: - Numbers on the iPhone

    private func withNumbers(_ body: (URL, Auto.PhoneNumbers) throws -> Void) throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        try body(directory, Auto.PhoneNumbers(directory: directory))
    }

    func testTheIPhoneKeepsItsStockNumbersWhenTheModeWasNeverOn() throws {
        try withNumbers { directory, numbers in
            numbers.frameReceived(sensorMinute: 5_000, sensorUID: uid, at: start)
            XCTAssertEqual(numbers.next(after: 7, sensorUID: uid, unlockCode: 42, at: start), .stock)
            XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: directory.path), [])
        }
    }

    func testTheIPhoneUsesEvenNumbersOnlyForTheSensorOfTheMode() throws {
        try withNumbers { directory, numbers in
            XCTAssertTrue(numbers.turnOn(sensorUID: uid, unlockCode: 42))
            // A new sensor's age is unknown until its first frame.
            XCTAssertEqual(numbers.next(after: 0, sensorUID: uid, unlockCode: 42, at: start), .number(2))
            numbers.frameReceived(sensorMinute: 5_000, sensorUID: uid, at: start)
            XCTAssertEqual(numbers.next(after: 1, sensorUID: uid, unlockCode: 42, at: at(1)), .number(10_002))
            XCTAssertEqual(numbers.next(after: 10_002, sensorUID: uid, unlockCode: 42, at: at(1)), .refused(.minuteAlreadyUsed))
            // A new scan resets the stock number to 0.
            let relaunched = Auto.PhoneNumbers(directory: directory)
            XCTAssertEqual(relaunched.next(after: 0, sensorUID: uid, unlockCode: 42, at: at(2)), .number(10_004))
            XCTAssertEqual(relaunched.next(after: 3, sensorUID: Data([9]), unlockCode: 42, at: at(3)), .stock)
            XCTAssertEqual(relaunched.next(after: 3, sensorUID: uid, unlockCode: 43, at: at(3)), .stock)
        }
    }

    func testStockNumbersReturnOnlyAfterTheWatchConfirmedThatItStopped() throws {
        try withNumbers { directory, numbers in
            XCTAssertTrue(numbers.turnOn(sensorUID: uid, unlockCode: 42))
            numbers.frameReceived(sensorMinute: 5_000, sensorUID: uid, at: start)
            // A report from before the mode was turned off proves nothing.
            XCTAssertNil(numbers.watchIsOff(sensorUID: uid, lastNumber: 9_001))
            XCTAssertTrue(numbers.turnOff())
            let relaunched = Auto.PhoneNumbers(directory: directory)
            XCTAssertEqual(relaunched.next(after: 1, sensorUID: uid, unlockCode: 42, at: at(180)), .number(10_360))
            relaunched.watchUsed(10_401, sensorUID: uid, unlockCode: 42)
            XCTAssertNil(relaunched.watchIsOff(sensorUID: Data([9]), lastNumber: 1))
            XCTAssertEqual(relaunched.watchIsOff(sensorUID: uid, lastNumber: 10_399), 10_401)
            XCTAssertEqual(relaunched.next(after: 10_401, sensorUID: uid, unlockCode: 42, at: at(181)), .stock)
            // The app ended before the stock number was raised.
            let again = Auto.PhoneNumbers(directory: directory)
            XCTAssertEqual(again.highestNumber(sensorUID: uid, unlockCode: 42), 10_402, "the last stock number")
            XCTAssertNil(again.current)
            XCTAssertTrue(again.turnOff())
            XCTAssertNil(again.current, "still confirmed")
            XCTAssertEqual(Auto.PhoneNumbers(directory: directory).next(after: 10_360, sensorUID: uid, unlockCode: 42, at: at(182)), .number(10_403))
            XCTAssertEqual(Auto.PhoneNumbers(directory: directory).next(after: 0, sensorUID: uid, unlockCode: 42, at: at(183)), .number(10_404), "scanned again")
        }
    }

    /// The Watch keeps the sensor's age while the mode is off, and can already be ahead when it starts again.
    func testTheSensorsAgeIsStillKnownWhenTheModeIsTurnedOnAgain() throws {
        try withNumbers { directory, numbers in
            XCTAssertTrue(numbers.turnOn(sensorUID: uid, unlockCode: 42))
            numbers.frameReceived(sensorMinute: 5_000, sensorUID: uid, at: start)
            XCTAssertTrue(numbers.turnOff())
            XCTAssertNotNil(numbers.watchIsOff(sensorUID: uid, lastNumber: 10_001))
            // Another sensor in between.
            XCTAssertTrue(Auto.PhoneNumbers(directory: directory).turnOn(sensorUID: Data([9]), unlockCode: 1))
            let relaunched = Auto.PhoneNumbers(directory: directory)
            XCTAssertTrue(relaunched.turnOn(sensorUID: uid, unlockCode: 42))
            XCTAssertEqual(relaunched.current?.anchor, .init(sensorMinute: 5_000, receivedAt: start))
            XCTAssertEqual(relaunched.next(after: 10_001, sensorUID: uid, unlockCode: 42, at: at(101)), .number(10_202))
        }
    }

    func testAStockNumberIsRememberedAlsoWhenItCannotBeSaved() throws {
        try withNumbers { directory, numbers in
            XCTAssertTrue(numbers.turnOn(sensorUID: uid, unlockCode: 42, stockNumber: 10_000))
            XCTAssertTrue(numbers.turnOff())
            XCTAssertEqual(numbers.watchIsOff(sensorUID: uid, lastNumber: 0), 10_000)
            try FileManager.default.setAttributes([.posixPermissions: 0o500], ofItemAtPath: directory.path)
            XCTAssertEqual(numbers.next(after: 10_000, sensorUID: uid, unlockCode: 42, at: start), .stock)
            XCTAssertEqual(numbers.next(after: 7, sensorUID: Data([9]), unlockCode: 42, at: start), .stock, "never used the mode")
            try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: directory.path)
            XCTAssertEqual(numbers.next(after: 0, sensorUID: uid, unlockCode: 42, at: start), .number(10_002), "scanned again")
        }
    }

    /// Another sensor was scanned by mistake, while the Watch used the first one. The iPhone never heard of the Watch's last number.
    func testReturningToAnEarlierSensorContinuesWithItsAge() throws {
        let other = Data([9])
        for isConfirmed in [false, true] {
            try withNumbers { directory, numbers in
                XCTAssertTrue(numbers.turnOn(sensorUID: uid, unlockCode: 42))
                numbers.frameReceived(sensorMinute: 1_000, sensorUID: uid, at: start)
                XCTAssertEqual(numbers.next(after: 0, sensorUID: uid, unlockCode: 42, at: start), .number(2_000))
                if isConfirmed {
                    XCTAssertTrue(numbers.turnOff())
                    XCTAssertEqual(numbers.watchIsOff(sensorUID: uid, lastNumber: 2_001), 2_001)
                }
                XCTAssertTrue(numbers.turnOn(sensorUID: other, unlockCode: 42))
                XCTAssertTrue(numbers.turnOff())
                let relaunched = Auto.PhoneNumbers(directory: directory)
                guard !isConfirmed else {
                    XCTAssertEqual(relaunched.next(after: 0, sensorUID: uid, unlockCode: 42, at: at(60)), .number(2_002))
                    return
                }
                XCTAssertEqual(relaunched.next(after: 0, sensorUID: uid, unlockCode: 42, at: at(60)), .number(2_120))
                // The Watch stopped, but nobody knows its last number for the first sensor.
                XCTAssertNotNil(relaunched.watchIsOff(sensorUID: other, lastNumber: 5))
                XCTAssertEqual(relaunched.next(after: 2_120, sensorUID: uid, unlockCode: 42, at: at(61)), .number(2_122))
                XCTAssertTrue(relaunched.turnOn(sensorUID: uid, unlockCode: 42))
                XCTAssertEqual(relaunched.next(after: 2_122, sensorUID: uid, unlockCode: 42, at: at(62)), .number(2_124))
            }
        }
    }

    /// The mode is off, the sensor is scanned again and the app is relaunched. One file of the numbers is damaged.
    func testADamagedNumberFileNeverLeadsToALowerNumber() throws {
        for (isReservation, knowsAge, startDate) in [(true, true, nil), (false, true, nil), (false, false, start), (true, false, start)] as [(Bool, Bool, Date?)] {
            try withNumbers { directory, numbers in
                let store = Auto.NumberStore(directory: directory, sensorUID: uid, unlockCode: 42)
                XCTAssertTrue(numbers.turnOn(sensorUID: uid, unlockCode: 42))
                numbers.frameReceived(sensorMinute: 5_000, sensorUID: uid, at: at(5_000))
                XCTAssertEqual(numbers.next(after: 0, sensorUID: uid, unlockCode: 42, at: at(5_000)), .number(10_000))
                XCTAssertTrue(numbers.turnOff())
                XCTAssertEqual(numbers.watchIsOff(sensorUID: uid, lastNumber: 10_201), 10_201)
                let highest = Auto.manualNumberURL(directory: directory, sensorUID: uid, unlockCode: 42)
                try Data("broken".utf8).write(to: isReservation ? store.url : highest)
                if !knowsAge {
                    for file in try FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)
                    where file.lastPathComponent.hasPrefix("direct-watch-auto-age") { try FileManager.default.removeItem(at: file) }
                }
                var last: UInt16 = 10_201
                for minute in [5_101, 5_101, 5_102, 5_150] {
                    // Each time after a relaunch and another scan.
                    let choice = Auto.PhoneNumbers(directory: directory).next(after: 0, sensorUID: uid, unlockCode: 42, sensorStartDate: startDate,
                                                                              at: at(Double(minute)))
                    guard case .number(let number) = choice else { return XCTFail("\(choice)") }
                    XCTAssertGreaterThan(number, last)
                    last = number
                }
            }
        }
    }

    func testADamagedNumberFileAfterTheClockWasSetBack() throws {
        try withNumbers { directory, numbers in
            XCTAssertTrue(numbers.turnOn(sensorUID: uid, unlockCode: 42))
            numbers.frameReceived(sensorMinute: 5_000, sensorUID: uid, at: at(5_000))
            XCTAssertEqual(numbers.next(after: 0, sensorUID: uid, unlockCode: 42, at: at(5_000)), .number(10_000))
            XCTAssertTrue(numbers.turnOff())
            XCTAssertEqual(numbers.watchIsOff(sensorUID: uid, lastNumber: 10_201), 10_201)
            try Data("broken".utf8).write(to: Auto.manualNumberURL(directory: directory, sensorUID: uid, unlockCode: 42))
            // Its age is now five minutes less than when the Watch used its last number.
            XCTAssertEqual(Auto.PhoneNumbers(directory: directory).next(after: 0, sensorUID: uid, unlockCode: 42, at: at(5_096)), .number(10_202))
        }
    }

    /// Nothing but the iPhone's own numbers is known, and the sensor is scanned again.
    func testADamagedNumberFileAfterANormalNumber() throws {
        for isReservation in [true, false] {
            try withNumbers { directory, numbers in
                XCTAssertTrue(numbers.turnOn(sensorUID: uid, unlockCode: 42, stockNumber: 3))
                numbers.frameReceived(sensorMinute: 5_000, sensorUID: uid, at: at(5_000))
                XCTAssertEqual(numbers.next(after: 3, sensorUID: uid, unlockCode: 42, at: at(5_000)), .number(10_000))
                let store = Auto.NumberStore(directory: directory, sensorUID: uid, unlockCode: 42)
                try Data("broken".utf8).write(to: isReservation ? store.url : Auto.manualNumberURL(directory: directory, sensorUID: uid, unlockCode: 42))
                XCTAssertEqual(Auto.PhoneNumbers(directory: directory).next(after: 0, sensorUID: uid, unlockCode: 42, at: at(4_990)), .number(10_002))
            }
        }
    }

    /// The Watch used a number before the iPhone needed its first one.
    func testADamagedNumberFileBeforeTheFirstNumber() throws {
        for isReservation in [true, false] {
            try withNumbers { directory, numbers in
                XCTAssertTrue(numbers.turnOn(sensorUID: uid, unlockCode: 42))
                numbers.frameReceived(sensorMinute: 5_000, sensorUID: uid, at: at(5_000))
                numbers.watchUsed(10_001, sensorUID: uid, unlockCode: 42)
                let store = Auto.NumberStore(directory: directory, sensorUID: uid, unlockCode: 42)
                try Data("broken".utf8).write(to: isReservation ? store.url : Auto.manualNumberURL(directory: directory, sensorUID: uid, unlockCode: 42))
                XCTAssertEqual(Auto.PhoneNumbers(directory: directory).next(after: 0, sensorUID: uid, unlockCode: 42, at: at(4_995)), .number(10_002))
            }
        }
    }

    func testADamagedNumberFileOnlyRefusesWhenNothingElseIsKnown() throws {
        try withNumbers { directory, _ in
            try Data("broken".utf8).write(to: Auto.manualNumberURL(directory: directory, sensorUID: uid, unlockCode: 42))
            let numbers = Auto.PhoneNumbers(directory: directory)
            XCTAssertEqual(numbers.next(after: 0, sensorUID: uid, unlockCode: 42, at: at(100)), .refused(.storage))
            XCTAssertEqual(numbers.next(after: 7, sensorUID: Data([9]), unlockCode: 42, at: at(100)), .stock, "another sensor")
            // The stock number was raised when the mode ended.
            XCTAssertEqual(numbers.next(after: 10_201, sensorUID: uid, unlockCode: 42, at: at(100)), .stock)
            XCTAssertEqual(Auto.PhoneNumbers(directory: directory).next(after: 0, sensorUID: uid, unlockCode: 42, at: at(100)), .number(10_203))
        }
    }

    func testTheIPhoneCountsOnWhenOnlyTheWatchKnowsTheSensorsAge() throws {
        try withNumbers { _, numbers in
            XCTAssertTrue(numbers.turnOn(sensorUID: uid, unlockCode: 42, stockNumber: 3))
            XCTAssertEqual(numbers.highestNumber(sensorUID: uid, unlockCode: 42), 3)
            numbers.watchUsed(10_001, sensorUID: uid, unlockCode: 42)
            XCTAssertEqual(numbers.next(after: 3, sensorUID: uid, unlockCode: 42, at: start), .number(10_002))
            XCTAssertEqual(numbers.highestNumber(sensorUID: uid, unlockCode: 42), 10_002)
        }
    }

    func testOnlyAnAcceptedReadingCountsAsTheIPhonesOwn() throws {
        try withNumbers { _, numbers in
            XCTAssertTrue(numbers.turnOn(sensorUID: uid, unlockCode: 42))
            numbers.frameReceived(sensorMinute: 5_000, sensorUID: uid, at: start)
            XCTAssertNil(numbers.current?.lastReadingAt)
            numbers.readingAccepted(sensorUID: uid, at: start)
            XCTAssertEqual(numbers.current?.lastReadingAt, start)
        }
    }

    func testAnUnreadableNumberStateLeavesTheIPhoneWithStockNumbers() throws {
        try withNumbers { directory, numbers in
            XCTAssertTrue(numbers.turnOn(sensorUID: uid, unlockCode: 42))
            try Data("broken".utf8).write(to: directory.appendingPathComponent("direct-watch-auto-phone-numbers.json"))
            let relaunched = Auto.PhoneNumbers(directory: directory)
            XCTAssertEqual(relaunched.next(after: 7, sensorUID: uid, unlockCode: 42, at: start), .stock)
            XCTAssertTrue(relaunched.turnOn(sensorUID: uid, unlockCode: 42))
            XCTAssertNotNil(Auto.PhoneNumbers(directory: directory).current)
        }
    }

    func testWithADamagedStateAndFullStorageTheIPhoneStillConnects() throws {
        try withNumbers { directory, numbers in
            XCTAssertTrue(numbers.turnOn(sensorUID: uid, unlockCode: 42))
            numbers.frameReceived(sensorMinute: 5_000, sensorUID: uid, at: start)
            XCTAssertEqual(numbers.next(after: 0, sensorUID: uid, unlockCode: 42, at: start), .number(10_000))
            try Data("broken".utf8).write(to: directory.appendingPathComponent("direct-watch-auto-phone-numbers.json"))
            let relaunched = Auto.PhoneNumbers(directory: directory)
            func next(_ minute: Double) -> Auto.PhoneNumbers.Choice {
                relaunched.next(after: 10_000, sensorUID: uid, unlockCode: 42, sensorStartDate: at(-5_000), at: at(minute))
            }
            try setWritable(false, directory)
            XCTAssertEqual(next(10), .number(10_020))
            XCTAssertEqual(next(11), .number(10_022))
            XCTAssertTrue(relaunched.needsRecovery)
            try setWritable(true, directory)
            XCTAssertEqual(next(12), .number(10_024))
            XCTAssertFalse(relaunched.needsRecovery)
            XCTAssertEqual(Auto.PhoneNumbers(directory: directory).current?.awaitsWatchOff, true)
        }
    }

    func testAfterAnUnreadableStateTheNumbersOfTheModeGoOn() throws {
        for breaksNumberFile in [false, true] {
            try withNumbers { directory, numbers in
                XCTAssertTrue(numbers.turnOn(sensorUID: uid, unlockCode: 42))
                numbers.frameReceived(sensorMinute: 5_000, sensorUID: uid, at: start)
                XCTAssertEqual(numbers.next(after: 0, sensorUID: uid, unlockCode: 42, at: start), .number(10_000))
                try Data("broken".utf8).write(to: directory.appendingPathComponent("direct-watch-auto-phone-numbers.json"))
                if breaksNumberFile {
                    try Data("broken".utf8).write(to: Auto.NumberStore(directory: directory, sensorUID: uid, unlockCode: 42).url)
                }
                let relaunched = Auto.PhoneNumbers(directory: directory)
                XCTAssertTrue(relaunched.needsRecovery)
                // The saved mode still knows when the sensor started.
                if breaksNumberFile {
                    XCTAssertTrue(relaunched.turnOn(sensorUID: uid, unlockCode: 42, stockNumber: 10_000, sensorStartDate: at(-5_000)))
                }
                XCTAssertEqual(relaunched.next(after: 10_000, sensorUID: uid, unlockCode: 42, at: at(5)), .number(breaksNumberFile ? 10_010 : 10_002))
            }
        }
    }

    /// Reading can fail for a moment. The numbers must not start again from nothing, and the good file must stay.
    func testNumbersThatCannotBeReadNowAreNeitherReplacedNorGuessed() throws {
        try withNumbers { directory, numbers in
            XCTAssertTrue(numbers.turnOn(sensorUID: uid, unlockCode: 42))
            numbers.frameReceived(sensorMinute: 5_000, sensorUID: uid, at: start)
            numbers.watchUsed(10_401, sensorUID: uid, unlockCode: 42)
            let state = numbers.current
            let url = directory.appendingPathComponent("direct-watch-auto-phone-numbers.json")
            try setReadable(false, url)
            let relaunched = Auto.PhoneNumbers(directory: directory)
            XCTAssertFalse(relaunched.needsRecovery)
            XCTAssertEqual(relaunched.next(after: 3, sensorUID: uid, unlockCode: 42, at: at(5)), .refused(.storage))
            XCTAssertFalse(relaunched.turnOn(sensorUID: uid, unlockCode: 42))
            XCTAssertFalse(relaunched.turnOff())
            try setReadable(true, url)
            XCTAssertEqual(relaunched.current, state)
            XCTAssertEqual(relaunched.next(after: 3, sensorUID: uid, unlockCode: 42, at: at(5)), .number(10_402))
        }
    }

    func testANumberFromBeforeTheFirstFrameIsNeverUsedTwice() throws {
        try withNumbers { directory, numbers in
            XCTAssertTrue(numbers.turnOn(sensorUID: uid, unlockCode: 42, stockNumber: 3))
            numbers.watchUsed(10_001, sensorUID: uid, unlockCode: 42)
            XCTAssertEqual(numbers.next(after: 3, sensorUID: uid, unlockCode: 42, at: start), .number(10_002))
            // The app ends before its settings are written.
            let relaunched = Auto.PhoneNumbers(directory: directory)
            XCTAssertEqual(relaunched.next(after: 3, sensorUID: uid, unlockCode: 42, at: start), .number(10_004))
            try setWritable(false, directory)
            XCTAssertEqual(relaunched.next(after: 3, sensorUID: uid, unlockCode: 42, at: start), .number(10_006))
            try setWritable(true, directory)
            XCTAssertEqual(relaunched.next(after: 3, sensorUID: uid, unlockCode: 42, at: start), .number(10_008))
        }
    }

    func testAStockNumberThatWasLostIsNotRepeated() throws {
        try withNumbers { directory, numbers in
            XCTAssertTrue(numbers.turnOn(sensorUID: uid, unlockCode: 42, stockNumber: 20))
            XCTAssertEqual(numbers.next(after: 20, sensorUID: uid, unlockCode: 42, at: start), .number(22))
            XCTAssertEqual(numbers.next(after: 22, sensorUID: uid, unlockCode: 42, at: start), .number(24))
            XCTAssertEqual(Auto.PhoneNumbers(directory: directory).next(after: 20, sensorUID: uid, unlockCode: 42, at: start), .number(26))
        }
    }

    func testASensorThatIsUsedAgainStaysAboveTheWatchsNumber() throws {
        for isOnAgain in [false, true] {
            try withNumbers { directory, numbers in
                XCTAssertTrue(numbers.turnOn(sensorUID: uid, unlockCode: 42))
                numbers.frameReceived(sensorMinute: 5_000, sensorUID: uid, at: start)
                XCTAssertEqual(numbers.next(after: 0, sensorUID: uid, unlockCode: 42, at: start), .number(10_000))
                numbers.watchUsed(10_201, sensorUID: uid, unlockCode: 42)
                XCTAssertTrue(numbers.turnOn(sensorUID: Data([9]), unlockCode: 42))
                // The first sensor is scanned again, which sets the stock number back to 0.
                let relaunched = Auto.PhoneNumbers(directory: directory)
                if isOnAgain { XCTAssertTrue(relaunched.turnOn(sensorUID: uid, unlockCode: 42)) }
                XCTAssertEqual(relaunched.next(after: 0, sensorUID: uid, unlockCode: 42, at: at(1)), .number(10_202))
                XCTAssertEqual(relaunched.next(after: 7, sensorUID: Data([8]), unlockCode: 42, at: at(1)), .stock, "never used the mode")
            }
        }
    }

    func testAWatchNumberCountsAlsoWhenItCouldNotBeSaved() throws {
        try withNumbers { directory, numbers in
            XCTAssertTrue(numbers.turnOn(sensorUID: uid, unlockCode: 42))
            numbers.frameReceived(sensorMinute: 1_000, sensorUID: uid, at: start)
            try setWritable(false, directory)
            numbers.watchUsed(2_401, sensorUID: uid, unlockCode: 42)
            XCTAssertEqual(numbers.highestNumber(sensorUID: uid, unlockCode: 42), 2_401, "for the Watch")
            XCTAssertEqual(numbers.next(after: 2_000, sensorUID: uid, unlockCode: 42, at: at(5)), .number(2_402))
            XCTAssertEqual(numbers.next(after: 2_402, sensorUID: uid, unlockCode: 42, at: at(5)), .refused(.minuteAlreadyUsed))
            XCTAssertEqual(numbers.highestNumber(sensorUID: uid, unlockCode: 42), 2_402, "for the Watch")
            // The app starts again and only has the number from its settings.
            XCTAssertEqual(Auto.PhoneNumbers(directory: directory).next(after: 2_402, sensorUID: uid, unlockCode: 42, at: at(6)), .number(2_404))
            try setWritable(true, directory)
            XCTAssertEqual(numbers.next(after: 2_402, sensorUID: uid, unlockCode: 42, at: at(6)), .number(2_404))
            XCTAssertEqual(Auto.PhoneNumbers(directory: directory).highestNumber(sensorUID: uid, unlockCode: 42), 2_404)
        }
    }

    func testTheModeStartsWithTheLastReading() throws {
        try withNumbers { _, numbers in
            numbers.frameReceived(sensorMinute: 5_000, sensorUID: uid, at: start)
            numbers.readingAccepted(sensorUID: uid, at: start)
            numbers.frameReceived(sensorMinute: 5_001, sensorUID: uid, at: at(1))
            XCTAssertTrue(numbers.turnOn(sensorUID: Data([9]), unlockCode: 42))
            XCTAssertNil(numbers.current?.lastReadingAt, "another sensor")
            XCTAssertTrue(numbers.turnOn(sensorUID: uid, unlockCode: 42))
            XCTAssertEqual(numbers.current?.lastReadingAt, start, "the last frame had no usable value")
        }
    }

    func testTheModeStartsWithTheAgeOfTheLatestFrame() throws {
        try withNumbers { _, numbers in
            numbers.frameReceived(sensorMinute: 5_000, sensorUID: uid, at: start)
            XCTAssertNil(numbers.current)
            XCTAssertTrue(numbers.turnOn(sensorUID: Data([9]), unlockCode: 42))
            XCTAssertNil(numbers.current?.anchor, "another sensor")
            XCTAssertTrue(numbers.turnOn(sensorUID: uid, unlockCode: 42))
            XCTAssertEqual(numbers.current?.anchor, .init(sensorMinute: 5_000, receivedAt: start))
        }
    }

    /// The clock was set back by more than the sensor's age.
    func testAnImpossibleAgeCountsOnFromTheHighestNumber() throws {
        let anchor = Auto.Anchor(sensorMinute: 90, receivedAt: start)
        func next(_ last: UInt16, _ device: Auto.Device) -> Result<Auto.Reservation, Auto.NumberRefusal> {
            Auto.nextNumber(after: nil, otherKnownNumber: last, anchor: anchor, at: at(-120), device: device)
        }
        XCTAssertEqual(try next(180, .phone).get().number, 182)
        XCTAssertEqual(try next(181, .phone).get().number, 182)
        XCTAssertEqual(try next(180, .watch).get().number, 181)
        XCTAssertEqual(try next(181, .watch).get().number, 183)
        XCTAssertEqual(next(0, .phone), .failure(.ageUnknown))
        XCTAssertEqual(next(.max - 1, .phone), .failure(.outOfRange))
    }

    /// Both clocks went forward by more than a sensor lasts, and are corrected later.
    func testAnAgeBeyondTheSensorsLifeDoesNotUseUpTheNumbers() throws {
        let anchor = Auto.Anchor(sensorMinute: 1_000, receivedAt: start)
        XCTAssertEqual(anchor.minute(at: at(22_040)), 23_040)
        XCTAssertNil(anchor.minute(at: at(22_041)))
        let day = 24.0 * 60
        var highest: UInt16 = 2_000
        for (days, device) in [(20, .phone), (23, .watch), (23.1, .phone), (40, .watch)] as [(Double, Auto.Device)] {
            let next = try Auto.nextNumber(after: nil, otherKnownNumber: highest, anchor: anchor, at: at(days * day), device: device).get().number
            XCTAssertGreaterThan(next, highest)
            XCTAssertLessThan(next, 2_020)
            highest = next
        }
        let corrected = try Auto.nextNumber(after: nil, otherKnownNumber: highest, anchor: anchor, at: at(60), device: .phone).get()
        XCTAssertEqual(corrected.number, 2_120)
    }

    /// The file of reservations was written, but the state was not, and then the app ended.
    func testAReservationCountsAlsoWhenTheStateIsOlder() throws {
        for isOff in [false, true] {
            try withNumbers { directory, numbers in
                let url = directory.appendingPathComponent("direct-watch-auto-phone-numbers.json")
                let store = Auto.NumberStore(directory: directory, sensorUID: uid, unlockCode: 42)
                XCTAssertTrue(numbers.turnOn(sensorUID: uid, unlockCode: 42))
                numbers.frameReceived(sensorMinute: 5_000, sensorUID: uid, at: start)
                XCTAssertEqual(numbers.next(after: 0, sensorUID: uid, unlockCode: 42, at: start), .number(10_000))
                if isOff { XCTAssertTrue(numbers.turnOff()) }
                let state = try Data(contentsOf: url)
                XCTAssertEqual(numbers.next(after: 10_000, sensorUID: uid, unlockCode: 42, at: at(1)), .number(10_002))
                try state.write(to: url)
                let relaunched = Auto.PhoneNumbers(directory: directory)
                XCTAssertEqual(relaunched.highestNumber(sensorUID: uid, unlockCode: 42), 10_002, "for the Watch")
                guard isOff else { return }
                try setReadable(false, store.url)
                XCTAssertNil(relaunched.watchIsOff(sensorUID: uid, lastNumber: 9_999), "it could be higher")
                try setReadable(true, store.url)
                XCTAssertEqual(relaunched.watchIsOff(sensorUID: uid, lastNumber: 9_999), 10_002)
                XCTAssertEqual(relaunched.next(after: 10_000, sensorUID: uid, unlockCode: 42, at: at(2)), .number(10_003))
            }
        }
    }

    func testANumberWithoutTheSensorsAgeIsRememberedAlsoWhenItCannotBeSaved() throws {
        try withNumbers { directory, numbers in
            XCTAssertTrue(numbers.turnOn(sensorUID: uid, unlockCode: 42, stockNumber: 20))
            try setWritable(false, directory)
            XCTAssertEqual(numbers.next(after: 20, sensorUID: uid, unlockCode: 42, at: start), .number(22))
            try setWritable(true, directory)
            XCTAssertEqual(numbers.next(after: 20, sensorUID: uid, unlockCode: 42, at: start), .number(24))
        }
    }

    func testThePauseForTheWatchEndsBeforeTheAppIsSuspended() {
        func ends(_ seconds: Double, _ backgroundTime: TimeInterval) -> Bool {
            Auto.endsMeeting(startedAt: start, now: start.addingTimeInterval(seconds), backgroundTime: backgroundTime)
        }
        XCTAssertFalse(ends(89, .greatestFiniteMagnitude))
        XCTAssertTrue(ends(90, .greatestFiniteMagnitude))
        XCTAssertFalse(ends(5, 25))
        XCTAssertTrue(ends(20, 10))
        XCTAssertTrue(ends(-100, 25), "the clock was set back")
    }

    func testLastingRefusalsAreRetriedLessOften() {
        var pacing = Auto.RefusalPacing()
        for _ in 0..<20 { pacing.refused(.minuteAlreadyUsed) }
        XCTAssertEqual(pacing.startDelay, 0, "the next minute solves these")
        for _ in 0..<5 { pacing.refused(.storage) }
        XCTAssertEqual(pacing.startDelay, 0)
        pacing.refused(.outOfRange)
        XCTAssertEqual(pacing.startDelay, 300)
        pacing.reset()
        XCTAssertEqual(pacing.startDelay, 0)
    }

    func testEveryFieldOfTheMessagesAndStatesSurvivesEncoding() throws {
        let anchor = Auto.Anchor(sensorMinute: 5_000, receivedAt: at(0.3))
        let mode = Auto.Mode(generation: UUID(), revision: 1_234.567, isEnabled: true, sensorUID: uid, profile: Data([1, 2]))
        let evidence = Auto.PhoneEvidence(generation: mode.generation, sensorUID: uid, measuredAt: at(1), isBluetoothOn: true,
                                          isLinkEnabled: false, lastOwnReadingAt: at(0.7))
        let message = Auto.PhoneMessage(mode: mode, anchor: anchor, evidence: evidence, phoneNumber: 402, order: 3.5)
        let request = Auto.MeetingRequest(generation: mode.generation, isFinished: true)
        let answer = Auto.MeetingAnswer(generation: mode.generation, refusal: .glucoseIsLow)
        let report = Auto.WatchReport(generation: mode.generation, revision: 2.5, isEnabled: true, sensorUID: uid, lastNumber: 403,
                                      state: .holding, version: 99, needsSettings: true, order: 4.5)
        XCTAssertEqual(Auto.PhoneMessage.decode(message.payload), message)
        XCTAssertEqual(Auto.MeetingRequest.decode(request.payload), request)
        XCTAssertEqual(Auto.MeetingAnswer.decode(answer.payload), answer)
        // Without a connection of the iPhone, the Watch can find the sensor right now.
        XCTAssertTrue(Auto.MeetingRefusal.tooSoon.endsSearch && Auto.MeetingRefusal.glucoseIsLow.endsSearch)
        XCTAssertFalse(Auto.MeetingRefusal.notConnected.endsSearch || Auto.MeetingRefusal.noRecentReading.endsSearch)
        XCTAssertEqual(Auto.WatchReport.decode(report.payload), report)
        let essentials = Auto.EssentialSettings(alerts: .init(isMgDl: true, urgentLowSchedule: nil, lowSchedule: nil), adjustment: .init(adjustments: []))
        XCTAssertEqual(Auto.EssentialSettings.decode(essentials.payload), essentials)
        try assertKeepsEveryField([essentials])
        try assertKeepsEveryField([mode])
        try assertKeepsEveryField([evidence])
        try assertKeepsEveryField([message])
        try assertKeepsEveryField([request])
        try assertKeepsEveryField([answer])
        try assertKeepsEveryField([report])
        try assertKeepsEveryField([anchor])
        try assertKeepsEveryField([Auto.Reservation(number: 3, minute: 4)])
        try assertKeepsEveryField([Auto.KnownSensor(uid: uid, peripheralID: UUID())])
        try assertKeepsEveryField([Auto.PhoneNumbers.State(sensorUID: uid, unlockCode: 42, anchor: anchor, awaitsWatchOff: true,
                                                           lastReadingAt: at(2))])

        // No single moment uses every field of the Watch's record.
        var record = record()
        var records = [record]
        record.apply(phoneNumber: 402)
        XCTAssertTrue(record.apply(news(at: 1), at: at(1)))
        for start in [2.0, 32] {
            _ = record.connected(at: at(start))
            records.append(record)
            read(&record, start)
            records.append(record)
            record.release(at: at(start + 20))
            records.append(record)
            record.linkLost()
        }
        for _ in 0..<3 { record.connectionEndedWithoutReading(at: at(60)) }
        records.append(record)
        for _ in 0..<3 { _ = record.delayedRequestFailed(at: at(61)) }
        records.append(record)
        try assertKeepsEveryField(records)
    }

    func testTheWatchDropsOnlyItsRefusedAutomaticReadings() {
        func reading(_ id: String, isAutomatic: Bool?) -> DirectWatchBgReading {
            .init(id: id, physicalSensorSessionId: "session", timeStamp: start, mgDl: 100, overlapWindow: 30, isAutomatic: isAutomatic)
        }
        let readings = [reading("1", isAutomatic: true), reading("2", isAutomatic: true), reading("3", isAutomatic: nil), reading("4", isAutomatic: true)]
        // The answer passes the same steps as on the devices.
        let answer = DirectWatchMessages.processInboundPayload(DirectWatchCompatibility.outgoing([Auto.refusedReadingsKey: ["1", "3", "4", "5"]]))
        XCTAssertEqual(Auto.refusedReadings(in: answer, readings: readings, pendingIDs: ["1", "2", "3", "5"]), ["1"])
        XCTAssertTrue(Auto.refusedReadings(in: [:], readings: readings, pendingIDs: ["1"]).isEmpty)
    }

    func testTheWatchReportsWhatTheIPhoneWaitsFor() {
        XCTAssertTrue(Auto.answersWithReport(isNewer: true, isEnabled: true, from: .waiting, to: .waiting))
        XCTAssertTrue(Auto.answersWithReport(isNewer: false, isEnabled: false, from: .off, to: .off), "a repeated off")
        XCTAssertTrue(Auto.answersWithReport(isNewer: false, isEnabled: true, from: .ageUnknown, to: .waiting))
        XCTAssertFalse(Auto.answersWithReport(isNewer: false, isEnabled: true, from: .ageUnknown, to: .ageUnknown))
        XCTAssertFalse(Auto.answersWithReport(isNewer: false, isEnabled: true, from: .waiting, to: .holding))
    }

    func testTheUsersChoiceAgainstUploadsWins() {
        func settings(_ isEnabled: Bool?, _ isAllowed: Bool?, returned: Bool = false, revision: Double = 5, automatic: Double? = 5) -> Auto.GeneralUploadSettings {
            .init(isEnabled: isEnabled, isAllowed: isAllowed, isForReturnedGrant: returned, revision: revision, automaticRevision: automatic)
        }
        XCTAssertEqual(settings(false, false), .forbid)
        XCTAssertEqual(settings(false, false, revision: 4), .ignore, "older than the settings of the mode")
        XCTAssertEqual(settings(false, true), .ignore, "only the Dexcom setup is missing")
        XCTAssertEqual(settings(nil, nil), .ignore, "an older iPhone app")
        XCTAssertEqual(settings(true, true), .apply)
        XCTAssertEqual(settings(false, true, returned: true), .apply, "a manual collection can finish its uploads")
        XCTAssertEqual(settings(false, false, returned: true), .forbid)
        XCTAssertEqual(settings(false, true, automatic: nil), .apply)
    }

    func testAConnectionIsUnlockedOnceWhileTheModeIsUsed() {
        XCTAssertTrue(Auto.isUnlockedAlready(true, sensorUID: uid, modeSensorUID: uid))
        XCTAssertFalse(Auto.isUnlockedAlready(false, sensorUID: uid, modeSensorUID: uid))
        XCTAssertFalse(Auto.isUnlockedAlready(true, sensorUID: uid, modeSensorUID: nil))
        XCTAssertFalse(Auto.isUnlockedAlready(true, sensorUID: uid, modeSensorUID: Data([9])))
    }

    func testTheTrendOfTheIPhoneStaysForItsOwnNewestPoints() throws {
        func change(_ fromWatch: [Bool], ignoresPhoneTrend: Bool = false, isAutomatic: Bool = true) -> (delta: Double, perMinute: Double)? {
            DirectWatchGlucoseTrend.newestChange(in: fromWatch.enumerated().map { (at(-5 * Double($0.offset)), 100 - 10 * Double($0.offset), $0.element) },
                                                 ignoresPhoneTrend: ignoresPhoneTrend, isAutomatic: isAutomatic)
        }
        XCTAssertNotNil(change([false, false, true], isAutomatic: false), "other sensors and the manual handoff as before")
        XCTAssertNil(change([false, false], isAutomatic: false))
        XCTAssertNil(change([false, false, true]))
        XCTAssertNil(change([true]))
        for points in [[true, false], [false, true]] {
            let result = try XCTUnwrap(change(points))
            XCTAssertEqual(result.delta, 10)
            XCTAssertEqual(result.perMinute, 2)
        }
        XCTAssertNotNil(change([false, false], ignoresPhoneTrend: true))
    }

    func testEveryFieldOfAReadingSurvivesEncoding() throws {
        let dexcom = DirectWatchReading(transmitterID: "DXCM1234", sensorStartCounter: 1, sensorStartDate: start,
                                        transmitterSeconds: 1800, measuredAt: at(30), mgDl: 105, state: 6, family: .g7)
        var reading = DirectWatchBgReading(id: "id", physicalSensorSessionId: "session", timeStamp: at(30), mgDl: 105, overlapWindow: 30,
            watchCollectedAt: at(31), watchBackfilled: false, collectionSessionId: UUID(), watchNightscoutOwned: true, watchDexcomShareOwned: false,
            dexcom: nil, watchAdjustment: .init(adjustedValue: 110, offsetInMgDl: 5), isAutomatic: true, uploadDestinations: ["place"])
        XCTAssertEqual(try JSONDecoder().decode(DirectWatchBgReading.self, from: JSONEncoder().encode(reading)), reading)
        reading.dexcom = dexcom
        let object = try JSONSerialization.jsonObject(with: JSONEncoder().encode(reading)) as? [String: Any]
        for label in Mirror(reflecting: reading).children.compactMap(\.label) { XCTAssertNotNil(object?[label], label) }
        reading.isAutomatic = nil
        XCTAssertNil(try JSONDecoder().decode(DirectWatchBgReading.self, from: JSONEncoder().encode(reading)).isAutomatic)
    }

    func testMessagesSurviveTheTrip() throws {
        let evidence = Auto.PhoneEvidence(generation: generation, sensorUID: uid, measuredAt: start, isBluetoothOn: true,
                                          isLinkEnabled: true, lastOwnReadingAt: start)
        let message = Auto.PhoneMessage(mode: mode(), anchor: anchor, evidence: evidence)
        XCTAssertEqual(Auto.PhoneMessage.decode(message.payload), message)
        let report = Auto.WatchReport(generation: generation, revision: 2, isEnabled: false, sensorUID: uid, lastNumber: 10_001, state: .off)
        XCTAssertEqual(Auto.WatchReport.decode(report.payload), report)
        XCTAssertNil(Auto.WatchReport.decode(message.payload))
    }

    func testTheKnownSensorIsSaved() throws {
        let name = UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: name))
        defer { defaults.removePersistentDomain(forName: name) }
        XCTAssertNil(Auto.KnownSensor.load(from: defaults))
        let sensor = Auto.KnownSensor(uid: uid, peripheralID: UUID())
        sensor.save(to: defaults)
        XCTAssertEqual(Auto.KnownSensor.load(from: defaults), sensor)
    }

    // MARK: - Mode and storage

    func testConnectingNeedsTheModeTheSensorAgeAndAKnownSensor() {
        XCTAssertTrue(record().canConnect)
        XCTAssertFalse(Auto.WatchRecord(mode: mode(), peripheralID: UUID()).canConnect)
        XCTAssertFalse(Auto.WatchRecord(mode: mode(), anchor: anchor).canConnect)
        XCTAssertFalse(Auto.WatchRecord(mode: mode(isEnabled: false), peripheralID: UUID(), anchor: anchor).canConnect)
    }

    func testModeChangesKeepOnlyWhatIsStillTrue() {
        var record = record()
        read(&record, 0)
        XCTAssertFalse(record.apply(mode(revision: 1, isEnabled: false)))
        XCTAssertTrue(record.apply(mode(revision: 2, isEnabled: false)))
        XCTAssertEqual(record.phase, .holding)
        // The same sensor after a new scan keeps its age and identifier.
        XCTAssertTrue(record.apply(mode(generation: UUID(), revision: 3)))
        XCTAssertEqual(record.phase, .waiting)
        XCTAssertTrue(record.canConnect)
        XCTAssertTrue(record.apply(mode(generation: UUID(), revision: 4, uid: Data([4]))))
        XCTAssertNil(record.peripheralID)
        XCTAssertNil(record.anchor)
    }

    func testOlderAnchorsAreIgnored() {
        var record = record()
        record.apply(.init(sensorMinute: 4_000, receivedAt: at(-10)), at: at(1))
        XCTAssertEqual(record.anchor, anchor)
        record.apply(.init(sensorMinute: 5_001, receivedAt: at(1)), at: at(1))
        XCTAssertEqual(record.anchor?.sensorMinute, 5_001)
        // The clock was set back by an hour. A late message is older, and the next one is newer.
        record.apply(.init(sensorMinute: 4_900, receivedAt: at(-61)), at: at(-59))
        XCTAssertEqual(record.anchor?.sensorMinute, 5_001)
        record.apply(.init(sensorMinute: 5_003, receivedAt: at(-57)), at: at(-57))
        XCTAssertEqual(record.anchor?.sensorMinute, 5_003)
    }

    func testAnUnreadableRecordIsAnErrorAndAMissingOneIsNot() throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID().uuidString).json")
        defer { try? FileManager.default.removeItem(at: url) }
        XCTAssertNil(try Auto.load(Auto.WatchRecord.self, from: url))
        let saved = record()
        try DirectWatchSettings.writeJSONAtomically(saved, to: url)
        XCTAssertEqual(try Auto.load(Auto.WatchRecord.self, from: url), saved)
        try Data("broken".utf8).write(to: url)
        XCTAssertThrowsError(try Auto.load(Auto.WatchRecord.self, from: url))
    }

    // MARK: - Readings

    func testReadingsAreMatchedBySensorMinute() {
        XCTAssertEqual(Auto.sensorMinute(ofReadingID: "libre2:ab:5001", prefix: "libre2:ab:"), 5_001)
        XCTAssertNil(Auto.sensorMinute(ofReadingID: "libre2:cd:5001", prefix: "libre2:ab:"))
        XCTAssertNil(Auto.sensorMinute(ofReadingID: "libre2:ab:x", prefix: "libre2:ab:"))
    }

    func testHistoryStartsAfterTheLastKnownReading() {
        var record = record()
        XCTAssertFalse(record.permitsBackfill(measuredAt: at(5)))
        read(&record, 10)
        XCTAssertTrue(record.permitsBackfill(measuredAt: at(9)), "nothing is known about the iPhone's readings")
        XCTAssertTrue(record.permitsBackfill(measuredAt: at(11)))
        // The iPhone was away during the release, and said nothing.
        for minute in 11...30 { read(&record, Double(minute)) }
        record.release(at: at(30))
        read(&record, 37)
        XCTAssertEqual(record.holdStartedAt, at(37))
        XCTAssertTrue(record.permitsBackfill(measuredAt: at(31)))
        XCTAssertFalse(record.permitsBackfill(measuredAt: at(30)))
        // Its news arrives later. The Watch only fills the gap after the reading of the iPhone.
        XCTAssertTrue(record.apply(news(at: 38, reading: 33), at: at(38)))
        XCTAssertFalse(record.permitsBackfill(measuredAt: at(33)))
        XCTAssertTrue(record.permitsBackfill(measuredAt: at(34)))
    }

    func testAnotherGenerationKeepsWhatBelongsToTheSensor() {
        var record = record()
        record.apply(phoneNumber: 12_000)
        XCTAssertTrue(record.apply(mode(generation: UUID(), revision: 2)))
        XCTAssertEqual(record.phoneNumber, 12_000)
        XCTAssertNotNil(record.anchor)
        XCTAssertTrue(record.apply(mode(generation: UUID(), revision: 3, uid: Data([9]))))
        XCTAssertNil(record.phoneNumber)
    }

    // MARK: - Saved files

    func testAnArchiveIsNotWrittenBeforeItWasRead() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let url = directory.appendingPathComponent("archive.json")
        var first = DirectWatchArchive<[String]>(url: url)
        XCTAssertThrowsError(try first.write([]))
        XCTAssertNil(try first.read(), "nothing was saved yet")
        try first.write(["reading"])

        try setReadable(false, url)
        var second = DirectWatchArchive<[String]>(url: url)
        XCTAssertThrowsError(try second.read())
        XCTAssertThrowsError(try second.write([]))
        try setReadable(true, url)
        XCTAssertEqual(try second.read(), ["reading"])
        XCTAssertNoThrow(try second.write(["reading", "next"]))

        // A damaged one would never be readable. The state starts from nothing, and a copy stays.
        try Data("broken".utf8).write(to: url)
        var third = DirectWatchArchive<[String]>(url: url)
        XCTAssertNil(try third.read())
        XCTAssertTrue(third.wasDamaged)
        try third.write([])
        XCTAssertEqual(try Data(contentsOf: third.damagedURL), Data("broken".utf8))
    }

    func testADamagedArchiveIsNotReplacedWithoutACopy() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        var archive = DirectWatchArchive<[Int]>(url: directory.appendingPathComponent("archive.json"))
        // A folder in its place, so that the copy fails.
        try FileManager.default.createDirectory(at: archive.damagedURL, withIntermediateDirectories: true)
        try Data("broken".utf8).write(to: archive.url)
        XCTAssertThrowsError(try archive.read())
        XCTAssertFalse(archive.isRead)
        XCTAssertThrowsError(try archive.write([1]))
        try FileManager.default.removeItem(at: archive.damagedURL)
        XCTAssertNil(try archive.read())
        XCTAssertEqual(try Data(contentsOf: archive.damagedURL), Data("broken".utf8))
        try archive.write([1])
    }
}

/// Each value must be the same after encoding, and together they must have written every field.
func assertKeepsEveryField<T: Codable & Equatable>(_ values: [T], file: StaticString = #filePath, line: UInt = #line) throws {
    var missing = Set(values.flatMap { Mirror(reflecting: $0).children.compactMap(\.label) })
    XCTAssertFalse(missing.isEmpty, file: file, line: line)
    for value in values {
        let data = try JSONEncoder().encode(value)
        XCTAssertEqual(try JSONDecoder().decode(T.self, from: data), value, file: file, line: line)
        missing.subtract(((try JSONSerialization.jsonObject(with: data) as? [String: Any]) ?? [:]).keys)
    }
    XCTAssertTrue(missing.isEmpty, "\(T.self) never wrote \(missing.sorted())", file: file, line: line)
}

/// Like a file that is still protected. It can be replaced, but not read.
func setReadable(_ isReadable: Bool, _ url: URL) throws {
    try FileManager.default.setAttributes([.posixPermissions: isReadable ? 0o600 : 0], ofItemAtPath: url.path)
}

/// Files in this folder can be read, but not changed.
func setWritable(_ isWritable: Bool, _ directory: URL) throws {
    try FileManager.default.setAttributes([.posixPermissions: isWritable ? 0o700 : 0o500], ofItemAtPath: directory.path)
}
