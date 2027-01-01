import Combine
import CoreBluetooth
import CoreData
import SwiftUI
import XCTest
@testable import xdrip

@MainActor
final class DirectWatchAutoHandoffPhoneTests: XCTestCase {
    private typealias Auto = DirectWatchAutoHandoff

    private let start = Date(timeIntervalSince1970: 1_700_000_000)
    private let uid = Data([1, 2, 3, 4, 5, 6, 7, 8])
    private var now = Date()
    private var directory: URL!
    private var numbers: Auto.PhoneNumbers!
    private var sensor = DirectWatchAutoHandoffPhone.Sensor.unknown
    private var isManual = false
    private var hasOtherSetup = false
    private var settings = Data([1])
    private var sent: [[String: Any]] = []
    private var stockNumber: UInt16 = 0
    private var canSend = true

    override func setUp() async throws {
        now = start
        directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        numbers = Auto.PhoneNumbers(directory: directory)
        sensor = .ready(profile())
    }

    override func tearDown() async throws { try? FileManager.default.removeItem(at: directory) }

    private func at(_ minutes: Double) -> Date { start.addingTimeInterval(minutes * 60) }

    private func profile(uid: Data? = nil, session: String = "session", watch: String = "watch") -> DirectWatchLibre2Profile {
        .init(binding: .init(watchID: watch, deviceID: "TESTSERIAL", sensorSessionID: session), sensorStartDate: at(-5_000),
              sensorUID: uid ?? self.uid, patchInfo: Data(repeating: 1, count: 6), advertisementName: "ABBOTTTESTSERIAL", unlockCode: 42,
              unlockCounter: 0, nonFixedSlopeEnabled: false, webOOPEnabled: true,
              parameters: Libre1DerivedAlgorithmParameters(slope_slope: 0, slope_offset: 0, offset_slope: 0, offset_offset: 0,
                  isValidForFooterWithReverseCRCs: 0, extraSlope: 1, extraOffset: 0, sensorSerialNumber: "TESTSERIAL"))
    }

    private func phone() -> DirectWatchAutoHandoffPhone {
        let phone = DirectWatchAutoHandoffPhone(directory: directory, numbers: numbers, now: { [unowned self] in self.now })
        phone.readSensor = { [unowned self] in self.sensor }
        phone.isManualHandoffActive = { [unowned self] in self.isManual }
        phone.hasOtherSetup = { [unowned self] in self.hasOtherSetup }
        phone.readLink = { true }
        phone.readSettings = { [unowned self] in self.settings }
        phone.send = { [unowned self] in
            if self.canSend { self.sent.append($0) }
            return self.canSend
        }
        phone.raiseStockNumber = { [unowned self] number, uid in
            if case .ready(let profile) = self.sensor, profile.sensorUID != uid { return }
            self.stockNumber = max(self.stockNumber, number)
        }
        phone.readStockNumber = { [unowned self] _, _ in self.stockNumber }
        return phone
    }

    private func message(_ index: Int? = nil) throws -> Auto.PhoneMessage {
        try XCTUnwrap(Auto.PhoneMessage.decode(try XCTUnwrap(index.map { sent[$0] } ?? sent.last)))
    }

    private func report(_ mode: Auto.Mode, isEnabled: Bool, number: UInt16 = 10_001, revision: Double? = nil,
                        state: Auto.WatchState? = nil, version: Int = Auto.version) -> Auto.WatchReport {
        .init(generation: mode.generation, revision: revision ?? mode.revision, isEnabled: isEnabled, sensorUID: mode.sensorUID,
              lastNumber: number, state: state ?? (isEnabled ? .waiting : .off), version: version)
    }

    private func log() -> String { String(decoding: { phone().journal.appended(to: Data("watch\n".utf8)) }(), as: UTF8.self) }

    func testNothingHappensWhileTheModeIsOff() {
        let phone = phone()
        phone.refresh()
        phone.handle(.disconnected(""))
        phone.sensorWasScanned()
        XCTAssertTrue(sent.isEmpty)
        XCTAssertNil(numbers.current)
        XCTAssertTrue(phone.replyPayload(to: nil).isEmpty)
        XCTAssertNil(phone.sort([], activeSensorID: "session").active)
        XCTAssertEqual(phone.journal.appended(to: Data("watch".utf8)), Data("watch".utf8))
    }

    func testTurningOnSendsTheSensorAndSettingsOnceAndSettingsAgainWhenTheyChange() throws {
        let phone = phone()
        phone.setOn(true)
        phone.refresh()
        XCTAssertEqual(sent.count, 1)
        XCTAssertTrue(try message().mode.isEnabled)
        XCTAssertEqual(sent[0][Auto.PhoneMessage.settingsKey] as? Data, Data([1]))
        settings = Data([2])
        phone.refresh()
        XCTAssertEqual(sent.count, 2)
        XCTAssertEqual(try message(0).mode, try message(1).mode)
        // No credentials on disk.
        let saved = try Data(contentsOf: directory.appendingPathComponent("direct-watch-auto-phone.json"))
        XCTAssertNil(String(decoding: saved, as: UTF8.self).range(of: settings.base64EncodedString()))
    }

    /// Its number couldn't be saved, and the app starts again. The transmitter still has it in the settings.
    func testTheWatchHearsANumberThatIsOnlyInTheSettings() throws {
        let first = phone()
        first.setOn(true)
        XCTAssertNil(try message().phoneNumber)
        numbers.watchUsed(10_001, sensorUID: uid, unlockCode: 42)
        stockNumber = 10_402
        now = at(20)
        numbers = Auto.PhoneNumbers(directory: directory)
        phone().refresh()
        XCTAssertEqual(try message().phoneNumber, 10_402)
        stockNumber = 0
        now = at(40)
        phone().refresh()
        XCTAssertEqual(try message().phoneNumber, 10_001)
    }

    func testNewsIsSentForChangesAndOtherwiseEveryFifteenMinutes() throws {
        let phone = phone()
        phone.setOn(true)
        sent = []
        for minute in 0...31 {
            now = at(Double(minute))
            numbers.frameReceived(sensorMinute: UInt16(5_000 + minute), sensorUID: uid, at: now)
            numbers.readingAccepted(sensorUID: uid, at: now)
            phone.handle(.frame(sensorMinute: UInt16(5_000 + minute)))
        }
        XCTAssertEqual(sent.count, 3)
        phone.handle(.disconnected(": CBErrorDomain/6"))
        XCTAssertEqual(sent.count, 4)
        XCTAssertEqual(try message().evidence.lastOwnReadingAt, at(31))
        XCTAssertEqual(try message().anchor, .init(sensorMinute: 5_031, receivedAt: at(31)))
        phone.handle(.bluetooth(isOn: false))
        XCTAssertFalse(try message().evidence.canCollect)
        phone.handle(.bluetooth(isOn: false))
        XCTAssertEqual(sent.count, 5)
    }

    func testAModeThatTheWatchEndedItselfIsTurnedOnAgain() throws {
        let phone = phone()
        phone.setOn(true)
        let mode = try message().mode
        now = at(5)
        hasOtherSetup = true
        phone.receive(report(mode, isEnabled: false))
        XCTAssertEqual(try message().mode, mode, "not while another collection is in the way")
        hasOtherSetup = false
        phone.receive(report(mode, isEnabled: false))
        let next = try message().mode
        XCTAssertTrue(next.isEnabled)
        XCTAssertGreaterThan(next.revision, mode.revision)
        XCTAssertEqual(next.generation, mode.generation)
        // The Watch still answers with the old one: no further revision.
        let count = sent.count
        phone.receive(report(mode, isEnabled: false))
        XCTAssertEqual(sent.count, count)
    }

    func testTheModeStaysTheSameAcrossARelaunchWithAnUnknownSensor() throws {
        phone().setOn(true)
        let mode = try message().mode
        sensor = .unknown
        let relaunched = phone()
        relaunched.refresh()
        XCTAssertTrue(relaunched.isActive)
        XCTAssertEqual(try message().mode, mode)
    }

    func testANewSensorAndANewScanStartANewGeneration() throws {
        let phone = phone()
        phone.setOn(true)
        let first = try message().mode
        phone.sensorWasScanned()
        let second = try message().mode
        XCTAssertNotEqual(first.generation, second.generation)
        XCTAssertGreaterThan(second.revision, first.revision)
        sensor = .ready(profile(uid: Data(repeating: 9, count: 8), session: "next"))
        phone.refresh()
        let third = try message().mode
        XCTAssertNotEqual(second.generation, third.generation)
        XCTAssertEqual(numbers.current?.sensorUID, Data(repeating: 9, count: 8))
        XCTAssertNil(numbers.current?.anchor)
    }

    func testAManualHandoffPausesTheModeAndItReturnsWithANewerRevision() throws {
        let phone = phone()
        phone.setOn(true)
        let first = try message().mode
        isManual = true
        phone.refresh()
        XCTAssertFalse(try message().mode.isEnabled)
        isManual = false
        phone.refresh()
        XCTAssertTrue(try message().mode.isEnabled)
        XCTAssertGreaterThan(try message().mode.revision, first.revision + 1)
        XCTAssertEqual(numbers.current?.awaitsWatchOff, false)
    }

    func testAfterTurningOffTheIPhoneWaitsForTheWatchAlsoHoursLater() throws {
        let first = phone()
        first.setOn(true)
        numbers.frameReceived(sensorMinute: 5_000, sensorUID: uid, at: start)
        let on = try message().mode
        first.setOn(false)
        let off = try message().mode
        XCTAssertFalse(off.isEnabled)

        now = at(300)
        let relaunched = phone()
        // The Watch hasn't heard of it yet.
        relaunched.receive(report(on, isEnabled: true, number: 10_601))
        XCTAssertEqual(numbers.current?.awaitsWatchOff, true)
        XCTAssertFalse(relaunched.replyPayload(to: nil).isEmpty)
        XCTAssertEqual(try message().mode, off)
        // The Watch was here in this same minute, with a higher number.
        XCTAssertEqual(numbers.next(after: 0, sensorUID: uid, unlockCode: 42, at: at(300)), .refused(.minuteAlreadyUsed))
        XCTAssertEqual(numbers.next(after: 0, sensorUID: uid, unlockCode: 42, at: at(301)), .number(10_602))
        relaunched.receive(report(off, isEnabled: true, number: 10_603))
        XCTAssertEqual(numbers.current?.awaitsWatchOff, true)
        relaunched.receive(report(off, isEnabled: false, number: 10_603))
        XCTAssertNil(numbers.current)
        XCTAssertEqual(stockNumber, 10_603)
        XCTAssertTrue(relaunched.replyPayload(to: nil).isEmpty)
    }

    /// The app ends after the numbers of a sensor were saved and before its mode was. Then the user turns it off.
    func testTurningOffEndsAlsoWhenTheModeWasNeverSaved() async throws {
        for hasEarlierSensor in [false, true] {
            directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
            numbers = Auto.PhoneNumbers(directory: directory)
            sent = []
            let name = UUID().uuidString
            let watchDefaults = try XCTUnwrap(UserDefaults(suiteName: name))
            defer { watchDefaults.removePersistentDomain(forName: name) }
            let watch = DirectWatchAutoHandoffController(directory: directory.appendingPathComponent("watch"), now: { [unowned self] in self.now }) { _, _, _ in SimulatedRadio() }
            watch.launch(isAllowed: true)
            func deliver() async {
                for message in sent.compactMap(Auto.PhoneMessage.decode) {
                    watch.receive(message, settings: .init(alerts: .init(isMgDl: true, urgentLowSchedule: nil, lowSchedule: nil), isComplete: false),
                                  knownPeripheralID: UUID(), isAllowed: true)
                }
                sent = []
                for _ in 0..<20 { await Task.yield() }
            }
            sensor = hasEarlierSensor ? .ready(profile()) : .unknown
            phone().setOn(true)
            await deliver()
            XCTAssertEqual(watch.isEnabled, hasEarlierSensor)

            let next = profile(uid: Data(repeating: 9, count: 8), session: "next")
            XCTAssertTrue(numbers.turnOn(sensorUID: next.sensorUID, unlockCode: next.unlockCode))
            numbers = Auto.PhoneNumbers(directory: directory)
            let phone = phone()
            // While nothing is known about the sensor, its numbers stay protected.
            sensor = .unknown
            phone.setOn(false)
            XCTAssertEqual(numbers.current?.awaitsWatchOff, true)
            sensor = .ready(next)
            phone.refresh()
            XCTAssertEqual(try message().mode.sensorUID, next.sensorUID)
            XCTAssertFalse(try message().mode.isEnabled)
            XCTAssertEqual(numbers.next(after: 0, sensorUID: next.sensorUID, unlockCode: 42, at: start), .number(2))
            XCTAssertEqual(phone.status, .turningOff)
            await deliver()
            XCTAssertFalse(watch.isEnabled)
            phone.receive(try XCTUnwrap(watch.report(from: watchDefaults)))
            XCTAssertNil(numbers.current)
            XCTAssertNil(phone.status)
            try? FileManager.default.removeItem(at: directory)
        }
    }

    func testAWatchThatCannotFollowDoesNotCauseAnEndlessExchange() throws {
        let phone = phone()
        phone.setOn(true)
        let mode = try message().mode
        sent = []
        for second in 0..<120 {
            now = start.addingTimeInterval(Double(second))
            phone.receive(report(mode, isEnabled: false, revision: mode.revision - 1))
        }
        XCTAssertEqual(sent.count, 1)
    }

    func testOnlyReadingsOfTheSensorAreAcceptedAlsoAfterTurningOff() throws {
        let phone = phone()
        phone.setOn(true)
        phone.setOn(false)
        now = at(10)
        let profile = profile()
        func reading(_ id: String, session: String? = nil, minutes: Double = 5, mgDl: Double = 100) -> DirectWatchBgReading {
            .init(id: id, physicalSensorSessionId: session ?? profile.physicalSensorSessionId, timeStamp: at(minutes), mgDl: mgDl,
                  overlapWindow: 30, watchCollectedAt: at(minutes), isAutomatic: true)
        }
        var manual = reading(profile.readingIDPrefix + "5006", minutes: 6)
        manual.isAutomatic = nil
        XCTAssertNil(phone.sort([manual], activeSensorID: "session").active)
        let good = reading(profile.readingIDPrefix + "5005")
        let batch = phone.sort(
            [good, reading("other:5005"), reading(profile.readingIDPrefix + "5005", session: "other"),
             reading(profile.readingIDPrefix + "5020", minutes: 20), reading(profile.readingIDPrefix + "5005", mgDl: 0)],
            activeSensorID: "session").active
        XCTAssertEqual(batch?.readings, [good])
        // Before the start of the active sensor, because the clock was set back. A future one can still become right.
        phone.readSensorTime = { _ in (self.at(5.5), nil) }
        let future = reading(profile.readingIDPrefix + "5020", minutes: 20)
        let sorted = phone.sort([good, future], activeSensorID: "session")
        XCTAssertEqual(sorted.active?.readings, [good])
        XCTAssertTrue(sorted.refused.isEmpty)
        now = at(20)
        XCTAssertEqual(phone.sort([good, future], activeSensorID: "session").active?.readings, [good, future])
        phone.readSensorTime = { _ in (.distantPast, nil) }
        XCTAssertNil(phone.sort([good], activeSensorID: "next").active)
    }

    func testAManualHandoffStartsAboveEveryNumberAndTheIPhoneContinuesAboveIt() throws {
        for returnsToAutomatic in [true, false] {
            now = start
            try? FileManager.default.removeItem(at: directory)
            numbers = Auto.PhoneNumbers(directory: directory)
            sent = []
            stockNumber = 0
            isManual = false
            let phone = phone()
            phone.setOn(true)
            numbers.frameReceived(sensorMinute: 5_000, sensorUID: uid, at: start)
            let mode = try message().mode
            guard case .number(let first) = numbers.next(after: 300, sensorUID: uid, unlockCode: 42, at: at(1)) else { return XCTFail() }
            // The Watch takes over and uses a higher number than the iPhone, which hasn't heard of it.
            let watch = Auto.NumberStore(directory: directory.appendingPathComponent("watch"), sensorUID: uid, unlockCode: 42)
            let anchor = Auto.Anchor(sensorMinute: 5_000, receivedAt: start)
            let odd = try watch.reserve(anchor: anchor, at: at(20), device: .watch).get().number
            XCTAssertGreaterThan(odd, first)
            let known = try Auto.highestWatchNumber(directory: directory.appendingPathComponent("watch"), sensorUID: uid, unlockCode: 42)
            XCTAssertEqual(known.number, odd)

            // The manual handoff carries the iPhone's own count.
            isManual = true
            phone.refresh()
            var profile = profile()
            profile.unlockCounter = first
            XCTAssertEqual(profile.startingCounter(reserved: known.number), odd)

            // The report that automatic handoff stopped must not change the count while it is being handed over.
            let off = try message().mode
            phone.receive(report(off, isEnabled: false, number: odd))
            XCTAssertEqual(stockNumber, 0)
            XCTAssertEqual(numbers.current?.awaitsWatchOff, true)

            // The Watch counts on, and the return gives the iPhone that number.
            let returned = odd + 5
            isManual = false
            now = at(21)
            if returnsToAutomatic {
                phone.refresh()
                guard case .number(let next) = numbers.next(after: returned, sensorUID: uid, unlockCode: 42, at: now) else { return XCTFail() }
                XCTAssertGreaterThan(next, returned)
                XCTAssertEqual(next % 2, 0)
            } else {
                phone.setOn(false)
                phone.receive(report(mode, isEnabled: false, number: returned, revision: off.revision))
                XCTAssertNil(numbers.current)
                XCTAssertEqual(stockNumber, returned)
            }
        }
    }

    func testTheIPhoneLetsGoOnlyWhenItIsSafeAndNotTooOften() throws {
        let phone = phone()
        var pauses: [TimeInterval] = []
        var takenBack = 0
        var glucose: (mgDl: Double, date: Date)? = (120, start)
        var isConnected = false
        var answers: [Auto.MeetingRefusal] = []
        phone.letGo = { if isConnected { pauses.append($0) }; return isConnected }
        phone.sendLive = { answers += Auto.MeetingAnswer.decode($0).map { [$0.refusal] } ?? [] }
        phone.takeBack = { takenBack += 1 }
        phone.latestReading = { glucose }
        phone.lowLimit = { 70 }
        phone.setOn(true)
        numbers.frameReceived(sensorMinute: 5_000, sensorUID: uid, at: start)
        let generation = try message().mode.generation
        let ask = Auto.MeetingRequest(generation: generation, isFinished: false)
        XCTAssertEqual(Auto.MeetingRequest.decode(ask.payload), ask)

        phone.receive(ask)
        XCTAssertEqual(pauses, [], "not connected")
        isConnected = true
        phone.receive(.init(generation: UUID(), isFinished: false))
        XCTAssertEqual(pauses, [], "another sensor")
        glucose = (70, start)
        phone.receive(ask)
        glucose = nil
        phone.receive(ask)
        glucose = (120, at(-7))
        phone.receive(ask)
        XCTAssertEqual(pauses, [], "low, unknown and old glucose")
        glucose = (120, start)
        phone.receive(ask)
        phone.receive(ask)
        XCTAssertEqual(pauses, [90])
        // The Watch hears each reason. A try without a connection doesn't count.
        XCTAssertEqual(answers, [.notConnected, .glucoseIsLow, .noRecentReading, .noRecentReading, .tooSoon])
        phone.receive(.init(generation: generation, isFinished: true))
        XCTAssertEqual(takenBack, 1)
        now = at(11)
        glucose = (120, now)
        phone.receive(ask)
        XCTAssertEqual(pauses, [90, 90])
        phone.setOn(false)
        now = at(30)
        glucose = (120, now)
        phone.receive(ask)
        XCTAssertEqual(pauses, [90, 90])
    }

    func testTheSettingsForTheWatchContainTheCloudServices() throws {
        let name = UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: name))
        defer { defaults.removePersistentDomain(forName: name) }
        defaults.set(3.0, forKey: DirectWatchSettings.revisionKey)
        defaults.nightscoutEnabled = true
        defaults.nightscoutUrl = "https://nightscout.invalid"
        defaults.nightscoutToken = "secret"
        func received() throws -> DirectWatchMessages.GrantRequest.Settings {
            let sent = DirectWatchSingleLinkPhoneCoordinator.makeSettings(
                alerts: .init(isMgDl: true, urgentLowSchedule: nil, lowSchedule: nil), defaults: defaults,
                phoneSyncDisabled: false, watchCollectionAdjustment: nil)
            return try JSONDecoder().decode(DirectWatchMessages.GrantRequest.Settings.self,
                                            from: DirectWatchConfigurationSender.encoder().encode(sent))
        }
        XCTAssertFalse(try received().nightscout.enabled)
        XCTAssertNil(try received().credentials)
        defaults.set(true, forKey: DirectWatchUploadSettings.enabledKey)
        XCTAssertTrue(try received().isValid)
        XCTAssertTrue(try received().nightscout.enabled)
        XCTAssertEqual(try received().credentials?.token, "secret")
        XCTAssertNotNil(try received().dexcomShare)
    }

    func testTheStatusSaysWhoHasTheSensorAndWhatIsWrong() throws {
        let phone = phone()
        XCTAssertTrue(phone.isAvailable)
        XCTAssertNil(phone.status)
        phone.setOn(true)
        let mode = try message().mode
        XCTAssertEqual(phone.status, .noAnswer)
        phone.receive(report(mode, isEnabled: true, state: .notMet))
        XCTAssertEqual(phone.status, .notMet)
        phone.receive(report(mode, isEnabled: true))
        XCTAssertEqual(phone.status, .searching)
        phone.handle(.frame(sensorMinute: 5_000))
        XCTAssertEqual(phone.status, .phoneHasSensor)
        phone.handle(.disconnected(""))
        phone.receive(report(mode, isEnabled: true, state: .holding))
        XCTAssertEqual(phone.status, .watchHasSensor)
        phone.receive(report(mode, isEnabled: true, version: Auto.version - 1))
        XCTAssertEqual(phone.status, .otherVersion)
        phone.receive(report(mode, isEnabled: false))
        XCTAssertEqual(phone.status, .noAnswer, "it was asked to start again")
        isManual = true
        phone.refresh()
        XCTAssertEqual(phone.status, .manual)
        isManual = false
        sensor = .unavailable
        phone.refresh()
        XCTAssertEqual(phone.status, .noSensor)
        XCTAssertTrue(phone.isAvailable)
        phone.setOn(false)
        XCTAssertEqual(phone.status, .turningOff)
        XCTAssertFalse(phone.isAvailable)
        phone.receive(report(mode, isEnabled: false, revision: try message().mode.revision))
        XCTAssertNil(phone.status)
    }

    func testALateReportDoesNotReplaceANewerOne() throws {
        let phone = phone()
        phone.setOn(true)
        let mode = try message().mode
        func receive(_ state: Auto.WatchState, number: UInt16, order: Double?) {
            var report = report(mode, isEnabled: true, number: number, state: state)
            report.order = order
            phone.receive(report)
        }
        receive(.released, number: 10_001, order: 2)
        receive(.holding, number: 10_005, order: 1)
        XCTAssertEqual(phone.status, .searching)
        XCTAssertEqual(numbers.highestNumber(sensorUID: uid, unlockCode: 42), 10_005, "its number still counts")
        receive(.holding, number: 10_005, order: 3)
        XCTAssertEqual(phone.status, .watchHasSensor)
        receive(.released, number: 10_005, order: nil)
        XCTAssertEqual(phone.status, .searching, "an older version sends no order")
    }

    /// While the mode is off, nobody says that the iPhone lost the sensor.
    func testTurningOnAgainDoesNotAssumeThatTheIPhoneStillHasTheSensor() throws {
        let phone = phone()
        phone.setOn(true)
        phone.handle(.frame(sensorMinute: 5_000))
        phone.setOn(false)
        phone.receive(report(try message().mode, isEnabled: false))
        XCTAssertNil(numbers.current)

        now = at(10)
        phone.setOn(true)
        phone.receive(report(try message().mode, isEnabled: true, state: .holding))
        XCTAssertEqual(phone.status, .watchHasSensor)
        let count = sent.count
        for minute in 11...13 {
            now = at(Double(minute))
            phone.handle(.frame(sensorMinute: UInt16(5_000 + minute)))
            XCTAssertEqual(phone.status, .phoneHasSensor)
            XCTAssertEqual(sent.count, count + 1, "the Watch hears it at once, and only once")
        }
        settings = Data([2])
        phone.refresh()
        XCTAssertEqual(phone.status, .phoneHasSensor, "the same collection goes on")
    }

    func testTheExportedLogShowsBothSidesWithTheIPhonesNumbers() {
        let phone = phone()
        phone.setOn(true)
        phone.handle(.unlock(10_002, previous: 10_000))
        phone.handle(.frame(sensorMinute: 5_001))
        let text = log()
        XCTAssertTrue(text.hasPrefix("watch\n--- iPhone side of the automatic handoff, handoff version \(Auto.version), app "))
        XCTAssertTrue(text.contains("sending unlock number 10002 (previous 10000)"))
        XCTAssertTrue(text.contains("the iPhone has the sensor, sensor minute 5001"))
    }

    func testADexcomSetupOnTheWatchKeepsTheModeOffAndIsShown() {
        hasOtherSetup = true
        let phone = phone()
        phone.setOn(true)
        XCTAssertEqual(phone.status, .otherSetup)
        XCTAssertFalse(phone.isActive)
        XCTAssertTrue(sent.isEmpty)
        hasOtherSetup = false
        phone.refresh()
        XCTAssertTrue(phone.isActive)
        XCTAssertEqual(sent.count, 1)
    }

    func testImportedReadingsAreWrittenDownWithoutTheirValues() {
        let phone = phone()
        phone.readingsImported([])
        phone.readingsImported((0..<3).map {
            DirectWatchBgReading(id: "\($0)", physicalSensorSessionId: "session", timeStamp: at(Double($0)), mgDl: 123, overlapWindow: 30,
                                 watchCollectedAt: at(3), isAutomatic: true)
        })
        let lines = String(decoding: phone.journal.appended(to: Data()), as: UTF8.self).split(separator: "\n").filter { $0.contains("readings of the Watch") }
        XCTAssertEqual(lines.count, 1)
        XCTAssertTrue(lines.first?.contains("saved 3 readings of the Watch, measured \(at(0).ISO8601Format()) to \(at(2).ISO8601Format())") == true)
    }

    func testAnotherWatchGetsItsOwnGeneration() throws {
        let phone = phone()
        phone.setOn(true)
        let first = try message().mode
        sensor = .ready(profile(watch: "other"))
        phone.refresh()
        XCTAssertNotEqual(try message().mode.generation, first.generation)
        phone.receive(report(first, isEnabled: false, number: 12_345))
        XCTAssertNil(phone.watchReport)
        XCTAssertEqual(numbers.highestNumber(sensorUID: uid, unlockCode: 42), 12_345, "its number still counts")
    }

    func testAMessageThatCouldNotBeSentIsSentLater() throws {
        canSend = false
        let phone = phone()
        phone.setOn(true)
        XCTAssertTrue(sent.isEmpty)
        canSend = true
        phone.refresh()
        XCTAssertEqual(sent.count, 1)
        XCTAssertNotNil(sent[0][Auto.PhoneMessage.settingsKey])
    }

    func testOffIsRepeatedUntilTheWatchConfirmsAlsoAfterARelaunch() throws {
        phone().setOn(true)
        let on = try message().mode
        canSend = false
        phone().setOn(false)
        canSend = true
        sent = []
        let relaunched = phone()
        relaunched.refresh()
        let off = try message().mode
        XCTAssertFalse(off.isEnabled)
        relaunched.refresh()
        XCTAssertEqual(sent.count, 1)
        now = at(16)
        relaunched.refresh()
        XCTAssertEqual(sent.count, 2)
        relaunched.receive(report(off, isEnabled: false))
        now = at(40)
        relaunched.refresh()
        XCTAssertEqual(sent.count, 2)
        // A Watch that still follows an older generation is told, too.
        let old = Auto.Mode(generation: UUID(), revision: on.revision, isEnabled: true, sensorUID: uid, profile: Data())
        relaunched.receive(report(old, isEnabled: true, number: 10_777))
        XCTAssertEqual(sent.count, 3)
        XCTAssertFalse(try message().mode.isEnabled)
        XCTAssertEqual(stockNumber, 10_777)
    }

    func testOffIsNotClaimedWhenItCannotBeSaved() throws {
        let phone = phone()
        phone.setOn(true)
        let url = directory.appendingPathComponent("direct-watch-auto-phone.json")
        try FileManager.default.removeItem(at: url)
        try FileManager.default.createDirectory(at: url.appendingPathComponent("x"), withIntermediateDirectories: true)
        XCTAssertFalse(phone.setOn(false))
        XCTAssertTrue(phone.isOn && phone.isActive)
        XCTAssertEqual(sent.count, 1)
    }

    func testAnIPhoneThatLostItsStateTurnsTheWatchOff() throws {
        let phone = phone()
        let unknown = Auto.Mode(generation: UUID(), revision: at(100).timeIntervalSince1970, isEnabled: true, sensorUID: uid, profile: Data())
        phone.receive(report(unknown, isEnabled: true, number: 10_401))
        let off = try message().mode
        XCTAssertFalse(off.isEnabled)
        XCTAssertEqual(off.generation, unknown.generation)
        XCTAssertGreaterThan(off.revision, unknown.revision)
        XCTAssertEqual(stockNumber, 10_401)
    }

    func testRefusalsAreLoggedOnceAndAreNotNews() throws {
        let phone = phone()
        phone.setOn(true)
        sent = []
        for _ in 0..<5 { phone.handle(.refused(.minuteAlreadyUsed)); phone.handle(.disconnected("")) }
        XCTAssertTrue(sent.isEmpty)
        XCTAssertEqual(log().components(separatedBy: "NO UNLOCK").count, 2)
        phone.handle(.unlock(10_002, previous: 10_000))
        phone.handle(.disconnected(""))
        XCTAssertEqual(sent.count, 1)
    }

    func testANumberThatWasProbablyTooLowIsLogged() throws {
        let phone = phone()
        phone.setOn(true)
        let hungUp = Auto.describe(CBError(.peripheralDisconnected))
        phone.handle(.unlock(10_002, previous: 10_000))
        phone.handle(.frame(sensorMinute: 5_001))
        phone.handle(.disconnected(hungUp))
        phone.handle(.disconnected(hungUp))
        XCTAssertFalse(log().contains("probably too low"), "a reading arrived, or no number was sent")
        phone.handle(.unlock(10_004, previous: 10_002))
        phone.handle(.disconnected(hungUp))
        XCTAssertTrue(log().contains("number 10004 probably too low, the sensor hung up at once"))
    }

    func testAnUnreadableNumberFileContinuesWithTheSavedMode() throws {
        phone().setOn(true)
        try Data("broken".utf8).write(to: directory.appendingPathComponent("direct-watch-auto-phone-numbers.json"))
        numbers = Auto.PhoneNumbers(directory: directory)
        XCTAssertTrue(numbers.needsRecovery)
        _ = phone()
        XCTAssertFalse(numbers.needsRecovery)
        XCTAssertEqual(numbers.next(after: 3, sensorUID: uid, unlockCode: 42, at: at(5)), .number(10_010))
    }

    /// Bluetooth can ask before the mode is loaded. The Watch used higher numbers meanwhile.
    func testNumbersFollowTheAgeWhenBluetoothAsksBeforeTheModeIsLoaded() throws {
        phone().setOn(true)
        numbers.frameReceived(sensorMinute: 5_000, sensorUID: uid, at: start)
        XCTAssertEqual(numbers.next(after: 3, sensorUID: uid, unlockCode: 42, at: start), .number(10_000))
        try Data("broken".utf8).write(to: directory.appendingPathComponent("direct-watch-auto-phone-numbers.json"))
        numbers = Auto.PhoneNumbers(directory: directory)
        XCTAssertEqual(numbers.next(after: 3, sensorUID: uid, unlockCode: 42, sensorStartDate: at(-5_000), at: at(101)), .number(10_202))
        now = at(102)
        phone().refresh()
        XCTAssertEqual(numbers.current?.awaitsWatchOff, false)
        XCTAssertEqual(numbers.next(after: 3, sensorUID: uid, unlockCode: 42, sensorStartDate: at(-5_000), at: at(102)), .number(10_204))
    }

    /// Some sensors advertise a name that the iPhone only learns when it sees them. The Watch has the sensor meanwhile.
    func testChangedSettingsReachTheWatchAfterALaunchWithoutTheSensorsName() throws {
        phone().setOn(true)
        sent = []
        sensor = .unknown
        settings = Data([2])
        let relaunched = phone()
        var isInUse = true
        relaunched.isStillInUse = { [unowned self] in isInUse && $0.sensorUID == self.uid }
        relaunched.readSettings = { [unowned self, unowned relaunched] in relaunched.settingsProfile == nil ? nil : self.settings }
        relaunched.refresh()
        XCTAssertEqual(sent.last?[Auto.PhoneMessage.settingsKey] as? Data, Data([2]))
        relaunched.refresh()
        XCTAssertEqual(sent.count, 1)
        // For example during a scan.
        isInUse = false
        settings = Data([3])
        relaunched.refresh()
        XCTAssertEqual(sent.count, 1)
        sensor = .unavailable
        isInUse = true
        XCTAssertNil(relaunched.settingsProfile)
    }

    /// For example when the user adds the sensor again.
    func testASensorThatComesBackTurnsTheModeOnAgain() throws {
        let phone = phone()
        XCTAssertNil(phone.savedSerial)
        phone.setOn(true)
        XCTAssertEqual(phone.savedSerial, "TESTSERIAL")
        let first = try message().mode
        sensor = .unavailable
        phone.refresh()
        XCTAssertFalse(try message().mode.isEnabled)
        XCTAssertTrue(phone.isOn, "the choice of the user stays")
        sensor = .ready(profile())
        phone.refresh()
        let second = try message().mode
        XCTAssertTrue(second.isEnabled)
        XCTAssertNotEqual(second.generation, first.generation)
    }

    func testTheSavedSensorMustStillBeInUse() {
        let defaults = UserDefaults(suiteName: "test-\(UUID().uuidString)")!
        let profile = profile()
        defaults.isMaster = true
        defaults.libreSensorUID = profile.sensorUID
        defaults.librePatchInfo = profile.patchInfo
        defaults.libreActiveSensorUnlockCode = profile.unlockCode
        func isInUse(_ session: String = "session", _ watch: String? = "watch") -> Bool {
            DirectWatchLibre2Phone.isInUse(profile, sensorSessionID: session, watchID: watch, defaults: defaults)
        }
        XCTAssertTrue(isInUse())
        XCTAssertFalse(isInUse("next"))
        XCTAssertFalse(isInUse("session", nil))
        defaults.libreSensorUID = Data(repeating: 9, count: 8)
        XCTAssertFalse(isInUse())
    }

    /// For example a launch before the first unlock. The good file must not be replaced by an empty state.
    func testAStateThatCannotBeReadNowChangesNothing() throws {
        phone().setOn(true)
        let mode = try message().mode
        let url = directory.appendingPathComponent("direct-watch-auto-phone.json")
        let logURL = directory.appendingPathComponent("direct-watch-auto-phone.log")
        let data = try Data(contentsOf: url)
        try setReadable(false, url)
        try setReadable(false, logURL)
        sent = []
        let relaunched = phone()
        relaunched.refresh()
        relaunched.sensorWasScanned()
        relaunched.handle(.frame(sensorMinute: 5_000))
        relaunched.receive(report(mode, isEnabled: true))
        relaunched.receive(.init(generation: mode.generation, isFinished: false))
        XCTAssertFalse(relaunched.setOn(true))
        XCTAssertTrue(relaunched.replyPayload(to: nil).isEmpty)
        XCTAssertTrue(sent.isEmpty)
        XCTAssertNotNil(numbers.current)
        XCTAssertEqual(numbers.current?.awaitsWatchOff, false)

        try setReadable(true, url)
        try setReadable(true, logURL)
        XCTAssertEqual(try Data(contentsOf: url), data)
        relaunched.receive(report(mode, isEnabled: true))
        XCTAssertTrue(relaunched.isOn && relaunched.isActive)
        XCTAssertNotNil(relaunched.watchReport)
        XCTAssertTrue(log().contains("turned on by the user"), "the earlier lines are kept")
        XCTAssertTrue(log().contains("can't be read yet"))
    }

    /// The readings are the first ones to ask for the state after it can be read again.
    func testReadingsAreAcceptedAsSoonAsTheStateCanBeRead() throws {
        phone().setOn(true)
        now = at(10)
        let url = directory.appendingPathComponent("direct-watch-auto-phone.json")
        try setReadable(false, url)
        let relaunched = phone()
        relaunched.readSensorTime = { _ in (.distantPast, nil) }
        let reading = DirectWatchBgReading(id: profile().readingIDPrefix + "5005", physicalSensorSessionId: profile().physicalSensorSessionId, timeStamp: at(5), mgDl: 100,
                                           overlapWindow: 30, watchCollectedAt: at(5), isAutomatic: true)
        XCTAssertNil(relaunched.sort([reading], activeSensorID: "session").active)
        try setReadable(true, url)
        XCTAssertEqual(relaunched.sort([reading], activeSensorID: "session").active?.readings, [reading])
    }

    func testTheWholeStateOfTheIPhoneSurvivesARelaunch() throws {
        let first = phone()
        first.setOn(true)
        first.receive(report(try message().mode, isEnabled: true, state: .holding))
        let relaunched = phone()
        XCTAssertTrue(relaunched.isOn && relaunched.isActive)
        XCTAssertEqual(relaunched.watchReport, first.watchReport)
        XCTAssertNotNil(relaunched.watchReport)
        XCTAssertEqual(Auto.PhoneMessage.decode(relaunched.replyPayload(to: nil))?.mode, try message().mode)
    }

    // MARK: - The way of a reading

    /// From the sensor to the iPhone, over each step that writes or reads it: stored by the Watch, relaunched, sent, accepted, acknowledged.
    func testAReadingOfTheWatchReachesTheIPhone() throws {
        let phone = phone()
        phone.setOn(true)
        phone.handle(.frame(sensorMinute: 5_000))

        let radio = SimulatedRadio()
        let watch = DirectWatchAutoHandoffController(directory: directory.appendingPathComponent("watch"), now: { [unowned self] in self.now }) { _, _, _ in radio }
        var collected: [DirectWatchBgReading] = []
        watch.deliver = { reading, episode in
            var reading = reading
            reading.collectionSessionId = episode
            collected.append(reading)
            return true
        }
        numbers.frameReceived(sensorMinute: 5_000, sensorUID: uid, at: now)
        numbers.readingAccepted(sensorUID: uid, at: now)
        watch.receive(try XCTUnwrap(Auto.PhoneMessage.decode(phone.replyPayload(to: nil))), settings: .init(alerts: .init(isMgDl: true, urgentLowSchedule: nil, lowSchedule: nil), isComplete: false), knownPeripheralID: UUID(), isAllowed: true)
        let profile = try XCTUnwrap(watch.profile)
        now = at(3)
        radio.onEvent?(.connected)
        radio.onEvent?(.numberReserved(10_007, previous: 0))
        for (minute, isBackfill) in [(3.0, false), (2, true)] {
            radio.onEvent?(.sample(.init(id: profile.readingIDPrefix + "\(5_000 + Int(minute))", physicalSensorSessionId: profile.physicalSensorSessionId,
                timeStamp: at(minute), mgDl: 100, overlapWindow: 30, watchCollectedAt: now, watchBackfilled: isBackfill)))
        }
        radio.onEvent?(.frameFinished)
        XCTAssertEqual(collected.count, 2)

        // The Watch app ends and starts again.
        let url = directory.appendingPathComponent("readings.json")
        try DirectWatchSettings.writeJSONAtomically(collected, to: url)
        let stored = try JSONDecoder().decode([DirectWatchBgReading].self, from: Data(contentsOf: url))
        XCTAssertEqual(stored, collected)
        var pending = Set(DirectWatchCollectionSession.readingsWithinSessions(stored, sessions: []).map(\.id))
        func batch() -> [DirectWatchBgReading] {
            Array(DirectWatchSingleLinkPolicy.pendingSyncBatch(stored, pendingIDs: pending, deferredIDs: [],
                                                               preferredSensorID: profile.physicalSensorSessionId, now: now))
        }
        let data = try XCTUnwrap(DirectWatchBgReading.encodeSyncBatch(batch()))
        let received = try JSONDecoder().decode([DirectWatchBgReading].self, from: data)
        let accepted = try XCTUnwrap(phone.sort(received, activeSensorID: "session").active)
        XCTAssertEqual(accepted.readings, stored)
        XCTAssertTrue(accepted.readings.allSatisfy { $0.isAutomatic == true }, "that decides on the late upload")
        pending.subtract(accepted.readings.map(\.id))
        XCTAssertTrue(batch().isEmpty)
    }

    // MARK: - Earlier sensors

    func testTheLastReadingsOfAnEarlierSensorAreStillAccepted() throws {
        let first = phone()
        first.setOn(true)
        let old = profile()
        let otherUID = Data(repeating: 9, count: 8)
        sensor = .ready(profile(uid: otherUID, session: "next"))
        first.refresh()
        let phone = phone()
        func reading(_ prefix: String, _ session: String, minute: Int = 5_003, mgDl: Double = 100, isAutomatic: Bool? = true) -> DirectWatchBgReading {
            .init(id: prefix + "\(minute)", physicalSensorSessionId: session, timeStamp: at(-3), mgDl: mgDl, overlapWindow: 30,
                  watchCollectedAt: at(-3), isAutomatic: isAutomatic)
        }
        let good = reading(old.readingIDPrefix, old.physicalSensorSessionId)
        let bad = reading(old.readingIDPrefix, old.physicalSensorSessionId, minute: 5_004, mgDl: -1)
        let unknown = reading("libre2:00:", "libre2:00:other")
        let manual = reading("libre2:01:", "libre2:01:other", isAutomatic: nil)
        let all = [good, bad, unknown, manual]
        phone.readSensorTime = { ["session", "next"].contains($0) ? (.distantPast, nil) : nil }
        XCTAssertNil(phone.sort(all, activeSensorID: "next").active)
        let earlier = phone.sort(all, activeSensorID: "next").earlier
        XCTAssertEqual(earlier.map(\.sensorID), ["session"])
        XCTAssertEqual(earlier.first?.readings, [good])
        XCTAssertEqual(Set(phone.sort(all, activeSensorID: "next").refused), [bad.id, unknown.id])
        XCTAssertTrue(phone.sort(all, activeSensorID: "session").earlier.isEmpty)
        // A reading that is only too new can still be right.
        XCTAssertTrue(phone.sort([.init(id: old.readingIDPrefix + "5009", physicalSensorSessionId: old.physicalSensorSessionId,
                                                   timeStamp: at(600), mgDl: 100, overlapWindow: 30, isAutomatic: true)], activeSensorID: "next").refused.isEmpty)
        // The sensor ended just then or before this reading, was deleted, or can't be looked up now.
        phone.readSensorTime = { (self.at(-5_000), $0 == "session" ? self.at(-3) : nil) }
        XCTAssertEqual(phone.sort([good], activeSensorID: "next").earlier.count, 1)
        XCTAssertTrue(phone.sort([good], activeSensorID: "next").refused.isEmpty)
        let outside: [(start: Date, end: Date?)?] = [(at(-5_000), at(-5)), (at(-5_000), at(-3) - 1), nil]
        for sensor in outside {
            phone.readSensorTime = { _ in sensor }
            XCTAssertTrue(phone.sort([good], activeSensorID: "next").earlier.isEmpty)
            XCTAssertEqual(phone.sort([good], activeSensorID: "next").refused, [good.id])
        }
        phone.readSensorTime = { _ in (self.at(-2), nil) }
        XCTAssertEqual(phone.sort([good], activeSensorID: "session").active?.readings, [good], "the clock was set back")
        XCTAssertTrue(phone.sort([good], activeSensorID: "session").refused.isEmpty)
        XCTAssertEqual(phone.sort([good], activeSensorID: "next").earlier.first?.readings, [good], "also when it arrives after the next sensor started")
        phone.readSensorTime = { _ in throw CancellationError() }
        XCTAssertTrue(phone.sort([good], activeSensorID: "next").earlier.isEmpty)
        XCTAssertTrue(phone.sort([good], activeSensorID: "next").refused.isEmpty)
        // Without an active sensor, one that has ended is complete. Any other one may only not be loaded yet.
        phone.readSensorTime = { $0 == "session" ? (self.at(-5_000), self.at(-1)) : nil }
        XCTAssertEqual(phone.sort(all, activeSensorID: nil).earlier.map(\.readings), [[good]])
        XCTAssertEqual(Set(phone.sort(all, activeSensorID: nil).refused), [bad.id, unknown.id])
        phone.readSensorTime = { _ in (self.at(-5_000), nil) }
        XCTAssertTrue(phone.sort([good], activeSensorID: nil).earlier.isEmpty)
        XCTAssertTrue(phone.sort([good], activeSensorID: nil).refused.isEmpty)
        XCTAssertNil(phone.sort([good], activeSensorID: nil).active)

        for index in 0..<5 {
            sensor = .ready(profile(uid: otherUID, session: "session \(index)"))
            phone.refresh()
        }
        let last = profile(uid: otherUID, session: "session 1")
        XCTAssertEqual(phone.sort([reading(last.readingIDPrefix, last.physicalSensorSessionId)], activeSensorID: "session 4").earlier.count, 1)
    }

    /// The saved state was damaged, and the mode only knows the next sensor. The session of the readings still names the old one.
    func testReadingsOfASensorWithoutSavedStateAreAccepted() throws {
        let old = profile()
        sensor = .ready(profile(uid: Data(repeating: 9, count: 8), session: "next"))
        let phone = phone()
        phone.setOn(true)
        phone.readSensorTime = { $0 == "session" ? (self.at(-5_000), self.at(-1)) : nil }
        func reading(_ prefix: String, _ session: String) -> DirectWatchBgReading {
            .init(id: prefix + "5003", physicalSensorSessionId: session, timeStamp: at(-3), mgDl: 100, overlapWindow: 30, isAutomatic: true)
        }
        let good = reading(old.readingIDPrefix, old.physicalSensorSessionId)
        for active in ["next", nil] {
            let sorted = phone.sort([good], activeSensorID: active)
            XCTAssertEqual(sorted.earlier.map(\.sensorID), ["session"])
            XCTAssertEqual(sorted.earlier.first?.readings, [good])
        }
        for bad in [reading("libre2:00:", old.physicalSensorSessionId), reading(old.readingIDPrefix, old.readingIDPrefix + "gone")] {
            XCTAssertEqual(phone.sort([bad], activeSensorID: "next").refused, [bad.id])
        }
        phone.readSensorTime = { _ in (self.at(-2), self.at(-1)) }
        XCTAssertEqual(phone.sort([good], activeSensorID: "next").refused, [good.id], "before the sensor's start, and nothing proves it")
        let sorted = phone.sort([good], activeSensorID: "session")
        XCTAssertTrue(sorted.active == nil && sorted.earlier.isEmpty && sorted.refused.isEmpty, "the mode still has to learn the active sensor")
    }

    /// A report of the Watch makes the iPhone keep a mode without a sensor. It must not refuse the readings that follow.
    func testNothingIsRefusedAfterTheStateWasLost() throws {
        let first = phone()
        first.setOn(true)
        let report = report(try message().mode, isEnabled: true)
        let active = profile()
        func reading(_ session: String) -> DirectWatchBgReading {
            .init(id: active.readingIDPrefix + "5003", physicalSensorSessionId: session, timeStamp: at(-3), mgDl: 100, overlapWindow: 30, isAutomatic: true)
        }
        let readings = [reading(active.physicalSensorSessionId), reading("libre2:00:other")]
        try Data("broken".utf8).write(to: directory.appendingPathComponent("direct-watch-auto-phone.json"))
        let phone = phone()
        phone.receive(report)
        XCTAssertTrue(phone.sort(readings, activeSensorID: "session").refused.isEmpty)
        // The mode stays off, but the sensor is certain.
        XCTAssertFalse(phone.isActive)
        XCTAssertEqual(phone.sort(readings, activeSensorID: "session").active?.readings, [readings[0]])
        sensor = .unknown
        XCTAssertNil(phone.sort(readings, activeSensorID: "session").active)
        XCTAssertTrue(phone.sort(readings, activeSensorID: "session").refused.isEmpty)
        sensor = .ready(profile(uid: Data(repeating: 9, count: 8), session: "next"))
        phone.setOn(true)
        XCTAssertTrue(phone.sort([readings[0]], activeSensorID: "session").refused.isEmpty, "never the active sensor")
        XCTAssertTrue(phone.sort([readings[0]], activeSensorID: nil).refused.isEmpty)
        XCTAssertEqual(phone.sort([readings[1]], activeSensorID: "session").refused, [readings[1].id])
    }

    /// The saved state was lost and the mode is off. The readings of a sensor that has ended still belong to it.
    func testReadingsOfAnEndedSensorAreAcceptedWithoutAnyKnownSensor() {
        let old = profile()
        let phone = phone()
        var end: Date? = at(-1)
        phone.readSensorTime = { $0 == "session" ? (self.at(-5_000), end) : nil }
        func reading(_ session: String) -> DirectWatchBgReading {
            .init(id: old.readingIDPrefix + "5003", physicalSensorSessionId: session, timeStamp: at(-3), mgDl: 100, overlapWindow: 30, isAutomatic: true)
        }
        let readings = [reading(old.physicalSensorSessionId), reading(old.readingIDPrefix + "gone")]
        let sorted = phone.sort(readings, activeSensorID: "next")
        XCTAssertEqual(sorted.earlier.map(\.readings), [[readings[0]]])
        XCTAssertTrue(sorted.refused.isEmpty)
        end = nil
        XCTAssertTrue(phone.sort(readings, activeSensorID: "next").earlier.isEmpty, "it has not ended")
    }

    func testTheRealBluetoothStateIsSent() throws {
        var isOn: Bool? = false
        let phone = phone()
        phone.readBluetooth = { isOn }
        phone.setOn(true)
        XCTAssertFalse(try message().evidence.isBluetoothOn, "switched off before the mode was on")
        XCTAssertEqual(sent.count, 1)
        phone.handle(.bluetooth(isOn: false))
        XCTAssertEqual(sent.count, 1)
        isOn = true
        phone.handle(.bluetooth(isOn: true))
        XCTAssertEqual(sent.count, 2)
        XCTAssertTrue(try message().evidence.isBluetoothOn)

        // Just after a launch it isn't known yet.
        isOn = nil
        let relaunched = self.phone()
        relaunched.readBluetooth = { isOn }
        relaunched.refresh()
        let count = sent.count
        isOn = false
        relaunched.handle(.bluetooth(isOn: false))
        XCTAssertEqual(sent.count, count + 1)
        XCTAssertFalse(try message().evidence.isBluetoothOn)
    }

    func testTheSensorLinkIsSentWhenItChanges() throws {
        var isEnabled: Bool? = true
        let phone = phone()
        phone.readLink = { isEnabled }
        phone.setOn(true)
        XCTAssertTrue(try message().evidence.canCollect)
        sent = []
        phone.linkMayHaveChanged()
        XCTAssertTrue(sent.isEmpty)
        // The Watch is told as soon as it can be.
        isEnabled = false
        canSend = false
        phone.linkMayHaveChanged()
        canSend = true
        phone.linkMayHaveChanged()
        XCTAssertEqual(sent.count, 1)
        XCTAssertFalse(try message().evidence.canCollect)
        phone.refresh()
        XCTAssertEqual(sent.count, 1)
        isEnabled = nil
        phone.linkMayHaveChanged()
        XCTAssertEqual(sent.count, 1)
        XCTAssertFalse(try XCTUnwrap(Auto.PhoneMessage.decode(phone.replyPayload(to: nil))).evidence.isLinkEnabled, "the last known")
        isEnabled = true
        phone.linkMayHaveChanged()
        XCTAssertEqual(sent.count, 2)
        XCTAssertTrue(try message().evidence.canCollect)

        // A message of the Watch launches the iPhone, which doesn't know its sensors yet.
        isEnabled = nil
        let relaunched = self.phone()
        relaunched.readLink = { isEnabled }
        XCTAssertTrue(try XCTUnwrap(Auto.PhoneMessage.decode(relaunched.replyPayload(to: nil))).evidence.canCollect)
        relaunched.linkMayHaveChanged()
        XCTAssertEqual(sent.count, 2)
    }

    func testTheSensorLinkOfTheSavedSensors() throws {
        let context = try makeContext()
        func libre2(_ isEnabled: Bool, usesGen2: Bool = false) -> Libre2 {
            let sensor = Libre2(address: UUID().uuidString, name: "test", alias: nil, nsManagedObjectContext: context)
            sensor.usesGen2 = usesGen2
            sensor.blePeripheral.shouldconnect = isEnabled
            return sensor
        }
        XCTAssertNil(DirectWatchLibre2Phone.isLinkEnabled(nil))
        XCTAssertEqual(DirectWatchLibre2Phone.isLinkEnabled([]), false, "removed")
        XCTAssertEqual(DirectWatchLibre2Phone.isLinkEnabled([libre2(false), libre2(true, usesGen2: true)]), false)
        XCTAssertEqual(DirectWatchLibre2Phone.isLinkEnabled([libre2(false), libre2(true)]), true)
    }

    /// An hour of the Watch arrives after its newest reading. Stored: 0, 5 (hidden), 60. New: every minute between them.
    func testLateReadingsFollowTheFiveMinuteSetting() throws {
        let context = try makeContext()
        let suite = UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        func row(_ minute: Int) -> BgReading {
            BgReading(timeStamp: at(Double(minute)), sensor: nil, calibration: nil, rawData: 100, deviceName: nil, nsManagedObjectContext: context)
        }
        let stored = [row(0), row(5), row(60)]
        stored[1].isSuppressedByFiveMinuteCadence = true
        let new = (1..<60).filter { $0 != 5 }.map(row)
        BgPostProcessingManager.hideExtraReadings(new, among: stored + new, defaults: defaults)
        XCTAssertTrue(new.allSatisfy { !$0.isSuppressedByFiveMinuteCadence }, "the setting is off")
        defaults.useFiveMinuteReadings = true
        defaults.fiveMinuteReadingsStartTimeStamp = at(20)
        BgPostProcessingManager.hideExtraReadings(new, among: stored + new, defaults: defaults)
        XCTAssertTrue(new.filter { $0.timeStamp < at(20) }.allSatisfy { !$0.isSuppressedByFiveMinuteCadence }, "from before the setting")
        defaults.fiveMinuteReadingsStartTimeStamp = nil
        new.forEach { $0.isSuppressedByFiveMinuteCadence = false }
        BgPostProcessingManager.hideExtraReadings(new, among: stored + new, defaults: defaults)
        let visible = (stored + new).filter { !$0.isSuppressedByFiveMinuteCadence }.map(\.timeStamp).sorted()
        XCTAssertTrue(zip(visible, visible.dropFirst()).allSatisfy { (285...600).contains($1.timeIntervalSince($0)) }, "\(visible)")
        XCTAssertEqual(stored.map(\.isSuppressedByFiveMinuteCadence), [false, true, false])
    }

    private func makeContext() throws -> NSManagedObjectContext {
        let model = try XCTUnwrap(NSManagedObjectModel.mergedModel(from: [Bundle(for: BgReading.self)]))
        let coordinator = NSPersistentStoreCoordinator(managedObjectModel: model)
        try coordinator.addPersistentStore(ofType: NSInMemoryStoreType, configurationName: nil, at: nil, options: nil)
        let context = NSManagedObjectContext(concurrencyType: .mainQueueConcurrencyType)
        context.persistentStoreCoordinator = coordinator
        return context
    }

    func testReadingsOfAnEarlierSensorAreStoredOnceWithTheirOwnSensor() throws {
        let context = try makeContext()
        let old = Sensor(startDate: at(-5_000), nsManagedObjectContext: context)
        old.endDate = at(-1)
        _ = Sensor(startDate: at(-1), nsManagedObjectContext: context)
        try context.save()
        var readings = (0..<3).map {
            DirectWatchBgReading(id: "\($0)", physicalSensorSessionId: "session", timeStamp: at(Double($0) - 10), mgDl: 100 + Double($0), overlapWindow: 30,
                                 watchCollectedAt: at(Double($0) - 10), isAutomatic: true)
        }
        func insert() throws -> (confirmed: [String], inserted: [BgReading])? {
            try RootApplicationCoordinator.insertEarlierWatchReadings(readings, sensorID: old.id, deviceName: "device", receivedAt: now, context: context)
        }
        let result = try XCTUnwrap(insert())
        XCTAssertEqual(result.confirmed, ["0", "1", "2"])
        XCTAssertEqual(result.inserted.map(\.calculatedValue), [100, 101, 102])
        XCTAssertTrue(result.inserted.allSatisfy { $0.sensor == old && $0.valueIsFromWatch && $0.isAutomaticWatchReading })
        try context.save()
        // The same batch again is confirmed, but adds nothing.
        readings[0].watchNightscoutOwned = true
        readings[0].uploadDestinations = [DirectWatchUploadDestination.name(DirectWatchPhoneSettings.nightscoutUploadSettings(.standard).destination)]
        let again = try XCTUnwrap(insert())
        XCTAssertEqual(again.confirmed, ["0", "1", "2"])
        XCTAssertTrue(again.inserted.isEmpty)
        XCTAssertTrue(result.inserted[0].watchNightscoutOwned)
        context.delete(old)
        try context.save()
        XCTAssertNil(try RootApplicationCoordinator.insertEarlierWatchReadings(readings, sensorID: "gone", deviceName: "device", receivedAt: now, context: context))
    }

    func testAReplyThatStartsTheModeHasTheAlerts() throws {
        let essentials = Auto.EssentialSettings(alerts: .init(isMgDl: true, urgentLowSchedule: nil, lowSchedule: nil), adjustment: nil)
        let phone = phone()
        phone.readEssentials = { essentials }
        phone.setOn(true)
        XCTAssertEqual(Auto.EssentialSettings.decode(phone.replyPayload(to: nil)), essentials)
        XCTAssertNil(Auto.EssentialSettings.decode(try XCTUnwrap(sent.last)), "all settings are in this one")
        let mode = try message().mode
        phone.receive(report(mode, isEnabled: true))
        XCTAssertNil(Auto.EssentialSettings.decode(phone.replyPayload(to: report(mode, isEnabled: true))))
        XCTAssertEqual(Auto.EssentialSettings.decode(phone.replyPayload(to: nil)), essentials, "the Watch lost its state since the last report")

        // Just after a launch the iPhone doesn't know its sensor yet.
        sensor = .unknown
        let relaunched = self.phone()
        relaunched.refresh()
        XCTAssertEqual(Auto.EssentialSettings.decode(relaunched.replyPayload(to: nil)), essentials)
        phone.setOn(false)
        XCTAssertNil(Auto.EssentialSettings.decode(phone.replyPayload(to: nil)))
    }

    func testWithoutTheSensorsAgeThereIsNoMeeting() throws {
        let phone = phone()
        phone.setOn(true)
        phone.latestReading = { (120, self.now) }
        phone.lowLimit = { 80 }
        var pauses = 0
        phone.letGo = { _ in pauses += 1; return true }
        let request = Auto.MeetingRequest(generation: try message().mode.generation, isFinished: false)
        phone.receive(request)
        XCTAssertEqual(pauses, 0)
        numbers.frameReceived(sensorMinute: 5_000, sensorUID: uid, at: now)
        phone.receive(request)
        XCTAssertEqual(pauses, 1)
    }

    // MARK: - Both devices

    @MainActor private final class SimulatedRadio: DirectWatchAutoHandoffRadio {
        var onEvent: ((Auto.RadioEvent) -> Void)?
        var mayUnlock = false
        var anchor = Auto.Anchor(sensorMinute: 0, receivedAt: .distantPast)
        var phoneNumber: UInt16 = 0
        func begin(anchor: Auto.Anchor, phoneNumber: UInt16, mayUnlock: Bool) { (self.anchor, self.phoneNumber, self.mayUnlock) = (anchor, phoneNumber, mayUnlock) }
        func update(anchor: Auto.Anchor, phoneNumber: UInt16) { (self.anchor, self.phoneNumber) = (anchor, phoneNumber) }
        func stopUnlocking() { mayUnlock = false }
        func checkConnection() {}
        func requestConnection(startDelay: Int) {}
        func disconnect() {}
        func end() async {}
    }

    /// The sensor only accepts rising numbers. Messages get lost or arrive late, the sensor and the switch change, and
    /// either app can end at any time, also between saving a number and using it.
    func testNumbersAlwaysRiseWithLostMessagesNewSensorsAndRestarts() async throws {
        for seed in 1...30 as ClosedRange<UInt64> {
            var random = Random(state: seed)
            func chance(_ percent: Int) -> Bool { Int.random(in: 0..<100, using: &random) < percent }
            now = start
            directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
            let watchDirectory = directory.appendingPathComponent("watch")
            numbers = Auto.PhoneNumbers(directory: directory)
            (sent, stockNumber, isManual) = ([], 0, false)
            let name = UUID().uuidString
            let watchDefaults = try XCTUnwrap(UserDefaults(suiteName: name))
            defer { watchDefaults.removePersistentDomain(forName: name) }
            var currentUID = uid
            var sensorStart = at(-600)
            // Many reconnects before the mode was on: ahead of the sensor's age for hours.
            stockNumber = 2_000
            var highest = stockNumber
            var highestMinute = -1
            var known = (phone: UInt16(0), watch: UInt16(0))
            var lostStockNumber: UInt16?
            var lostWatchNumber: (uid: Data, number: UInt16)?
            var unlocks = (phone: 0, watch: 0)
            sensor = .ready(profile(uid: currentUID))
            var radio: SimulatedRadio?
            func makeWatch() -> DirectWatchAutoHandoffController {
                radio = nil
                let watch = DirectWatchAutoHandoffController(directory: watchDirectory, now: { [unowned self] in self.now }) { _, _, _ in
                    let new = SimulatedRadio()
                    radio = new
                    return new
                }
                watch.launch(isAllowed: true)
                return watch
            }
            var phone = phone()
            var watch = makeWatch()
            func minute() -> Int { Int((now.timeIntervalSince(sensorStart) / 60).rounded()) }
            func use(_ number: UInt16, by device: Auto.Device) {
                // Without a message in between, two devices in the same minute can't know of each other. The sensor refuses that one.
                if number <= highest, minute() == highestMinute { return }
                // Ahead of the sensor's age, only a message can tell a device about the other one's last number.
                if number <= highest, Int(highest) >= minute() * 2 + 1, highest > (device == .phone ? known.phone : known.watch) { return }
                XCTAssertGreaterThan(number, highest, "seed \(seed), \(device), minute \(minute())")
                (highest, highestMinute) = (number, minute())
                if device == .phone { unlocks.phone += 1 } else { unlocks.watch += 1 }
            }
            phone.setOn(true)
            for _ in 0..<600 {
                now += Double.random(in: 20...400, using: &random)
                switch Int.random(in: 0..<10, using: &random) {
                case 0...2:
                    let choice = numbers.next(after: stockNumber, sensorUID: currentUID, unlockCode: 42, at: now)
                    guard choice != .refused(.minuteAlreadyUsed) else { break }
                    let number: UInt16
                    switch choice {
                    case .stock: number = stockNumber + 1
                    case .number(let next): number = next
                    case .refused(let refusal): return XCTFail("seed \(seed): \(refusal)")
                    }
                    // Ended after the number was saved in the mode, before the transmitter saved it.
                    if choice != .stock, chance(10) { break }
                    lostStockNumber = choice == .stock ? nil : stockNumber
                    stockNumber = number
                    if chance(10) { break }
                    use(number, by: .phone)
                    guard chance(80) else { break }
                    // Sensors send close to the second on which their minute starts.
                    numbers.frameReceived(sensorMinute: UInt16(minute()), sensorUID: currentUID, at: sensorStart.addingTimeInterval(Double(minute()) * 60))
                    phone.handle(.frame(sensorMinute: UInt16(minute())))
                    phone.handle(.disconnected(""))
                case 3...5:
                    guard let radio, radio.mayUnlock, watch.isEnabled, let mode = watch.saved?.record.mode else { break }
                    let current = watchDefaults.libreSensorUID == mode.sensorUID ? watchDefaults.libreActiveSensorUnlockCount : 0
                    let store = Auto.NumberStore(directory: watchDirectory, sensorUID: mode.sensorUID, unlockCode: 42)
                    guard case .success(let next) = store.reserve(otherKnownNumber: max(current, radio.phoneNumber), anchor: radio.anchor, at: now, device: .watch),
                          !chance(10) else { break }
                    lostWatchNumber = watchDefaults.libreSensorUID == mode.sensorUID ? (mode.sensorUID, watchDefaults.libreActiveSensorUnlockCount) : nil
                    watchDefaults.libreSensorUID = mode.sensorUID
                    watchDefaults.libreActiveSensorUnlockCount = next.number
                    if mode.sensorUID == currentUID { use(next.number, by: .watch) }
                case 6...7:
                    // Any message, so also an old one that arrives late.
                    guard let payload = chance(70) ? sent.last : sent.randomElement(using: &random), let message = Auto.PhoneMessage.decode(payload) else { break }
                    watch.receive(message, settings: .init(alerts: .init(isMgDl: true, urgentLowSchedule: nil, lowSchedule: nil), isComplete: false), knownPeripheralID: UUID(), isAllowed: true)
                    if message.mode.generation == watch.saved?.record.mode.generation { known.watch = max(known.watch, message.phoneNumber ?? 0) }
                    for _ in 0..<5 { await Task.yield() }
                case 8:
                    if let report = watch.report(from: watchDefaults) {
                        phone.receive(report)
                        if report.sensorUID == currentUID { known.phone = max(known.phone, report.lastNumber) }
                    }
                    if let reply = Auto.PhoneMessage.decode(phone.replyPayload(to: nil)), chance(70) { watch.receive(reply, settings: .init(alerts: .init(isMgDl: true, urgentLowSchedule: nil, lowSchedule: nil), isComplete: false), knownPeripheralID: UUID(), isAllowed: true) }
                    for _ in 0..<5 { await Task.yield() }
                default:
                    if chance(10) {
                        // A new sensor. The scan resets the stock number.
                        currentUID = Data((0..<8).map { _ in UInt8.random(in: 0...255, using: &random) })
                        sensorStart = now
                        (highest, highestMinute, stockNumber, known) = (0, -1, 0, (0, 0))
                        lostStockNumber = nil
                        sensor = .ready(profile(uid: currentUID, session: UUID().uuidString))
                        phone.sensorWasScanned()
                    } else if chance(30) {
                        phone.setOn(!phone.isOn)
                    } else {
                        phone.refresh()
                    }
                }
                if chance(30) {
                    // Settings that were not written yet are lost. Stock numbers have no other place, so those are kept.
                    if let lost = lostStockNumber, chance(50) { stockNumber = lost }
                    numbers = Auto.PhoneNumbers(directory: directory)
                    phone = self.phone()
                }
                if chance(30) {
                    if watchDefaults.libreSensorUID == lostWatchNumber?.uid, let lost = lostWatchNumber, chance(50) { watchDefaults.libreActiveSensorUnlockCount = lost.number }
                    watch = makeWatch()
                }
            }
            XCTAssertGreaterThan(unlocks.phone, 50)
            XCTAssertGreaterThan(unlocks.watch, 5)
        }
    }

    /// Only a sensor that is really gone turns the mode off.
    @MainActor func testAFailedReadOfTheSensorIsNotAMissingSensor() {
        let defaults = UserDefaults.standard
        let before = (defaults.isMaster, defaults.suppressUnLockPayLoad)
        defer { (defaults.isMaster, defaults.suppressUnLockPayLoad) = before }
        (defaults.isMaster, defaults.suppressUnLockPayLoad) = (true, false)
        func failed() throws -> Sensor? { throw CocoaError(.fileReadUnknown) }
        func isUnavailable(_ sensor: DirectWatchAutoHandoffPhone.Sensor) -> Bool { if case .unavailable = sensor { return true } else { return false } }
        XCTAssertFalse(isUnavailable(DirectWatchLibre2Phone.automaticSensor(manager: nil, readActiveSensor: failed, watchID: "watch", savedSerial: "1")))
        XCTAssertTrue(isUnavailable(DirectWatchLibre2Phone.automaticSensor(manager: nil, readActiveSensor: { nil }, watchID: "watch", savedSerial: "1")))
    }

    func testTheSetupScreenCanWaitForAQueueThatWritesASetting() throws {
        let key = "DirectWatchAutoHandoffPhoneTests.setting"
        defer { UserDefaults.standard.removeObject(forKey: key) }
        let timer = PassthroughSubject<Void, Never>()
        let isDone = expectation(description: "The screen was refreshed")
        var result: DispatchTimeoutResult?
        let screen = SettingScreen(key: key, timer: timer.eraseToAnyPublisher()) {
            let isWritten = DispatchSemaphore(value: 0)
            DispatchQueue.global().async {
                UserDefaults.standard.set(1, forKey: key)
                isWritten.signal()
            }
            result = isWritten.wait(timeout: .now() + 2)
            isDone.fulfill()
        }
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let window = UIWindow(windowScene: scene)
        window.rootViewController = UIHostingController(rootView: screen)
        window.isHidden = false
        window.layoutIfNeeded()
        RunLoop.main.run(until: Date().addingTimeInterval(0.2))

        timer.send()

        wait(for: [isDone], timeout: 5)
        window.isHidden = true
        XCTAssertEqual(result, .success)
    }
}

/// As the app does, it shows a setting, so SwiftUI observes all of them.
private struct SettingScreen: View {
    @AppStorage private var setting: Int
    private let timer: AnyPublisher<Void, Never>
    private let refresh: () -> Void

    init(key: String, timer: AnyPublisher<Void, Never>, refresh: @escaping () -> Void) {
        _setting = AppStorage(wrappedValue: 0, key)
        self.timer = timer
        self.refresh = refresh
    }

    var body: some View {
        Text("\(setting)").onReceiveOutsideUpdate(timer, perform: refresh)
    }
}

/// The same numbers in each run, so that a failure can be repeated.
struct Random: RandomNumberGenerator {
    var state: UInt64
    mutating func next() -> UInt64 {
        state = state &* 6_364_136_223_846_793_005 &+ 1_442_695_040_888_963_407
        return (state ^ (state >> 29)) &* 0xBF58_476D_1CE4_E5B9
    }
}
