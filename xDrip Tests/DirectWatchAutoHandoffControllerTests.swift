import CoreBluetooth
import XCTest
@testable import xdrip

@MainActor
final class DirectWatchAutoHandoffControllerTests: XCTestCase {
    private typealias Auto = DirectWatchAutoHandoff

    private final class Radio: DirectWatchAutoHandoffRadio {
        var onEvent: ((Auto.RadioEvent) -> Void)?
        var peripheralID: UUID?
        var requests: [Int] = []
        var began: [Bool] = []
        var disconnects = 0
        var checks = 0
        var ends = 0
        var anchor: Auto.Anchor?
        var onDisconnect: () -> Void = {}
        var phoneNumber: UInt16 = 0
        var mayUnlock = false
        func begin(anchor: Auto.Anchor, phoneNumber: UInt16, mayUnlock: Bool) {
            began.append(mayUnlock)
            (self.phoneNumber, self.mayUnlock) = (phoneNumber, mayUnlock)
        }
        func update(anchor: Auto.Anchor, phoneNumber: UInt16) { (self.anchor, self.phoneNumber) = (anchor, phoneNumber) }
        func stopUnlocking() { mayUnlock = false }
        func checkConnection() { checks += 1 }
        func requestConnection(startDelay: Int) { requests.append(startDelay) }
        func disconnect() { disconnects += 1; onDisconnect() }
        var onEnd: () async -> Void = {}
        func end() async { await onEnd(); ends += 1 }
    }

    private let start = Date(timeIntervalSince1970: 1_700_000_000)
    private let uid = Data([1, 2, 3, 4, 5, 6, 7, 8])
    private var now = Date()
    private var directory: URL!
    /// Keeps each controller alive for the whole test, as the app does.
    private var controllers: [DirectWatchAutoHandoffController] = []
    private var radios: [Radio] = []
    private var lines: [String] = []
    private var stored: [(reading: DirectWatchBgReading, episode: UUID)] = []
    private var ended: [UUID] = []
    private var canStore = true
    private var radio: Radio { radios.last! }
    private var stateURL: URL { directory.appendingPathComponent("direct-watch-auto-handoff.json") }

    override func setUp() async throws {
        now = start
        directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    }

    override func tearDown() async throws { try? FileManager.default.removeItem(at: directory) }

    private func at(_ minutes: Double) -> Date { start.addingTimeInterval(minutes * 60) }

    private func controller() -> DirectWatchAutoHandoffController {
        let controller = DirectWatchAutoHandoffController(directory: directory, now: { [unowned self] in self.now }) { [unowned self] _, id, _ in
            let radio = Radio()
            radio.peripheralID = id
            self.radios.append(radio)
            return radio
        }
        controllers.append(controller)
        controller.log = { [unowned self] in self.lines.append($0) }
        controller.deliver = { [unowned self] in self.stored.append(($0, $1)); return self.canStore }
        controller.onEpisodeEnded = { [unowned self] in self.ended.append($0) }
        return controller
    }

    private func record(peripheralID: UUID? = UUID()) throws -> Auto.WatchRecord {
        let binding = DirectWatchPolicyControls.Binding(watchID: "watch", deviceID: "TESTSERIAL", sensorSessionID: "session")
        let profile = DirectWatchLibre2Profile(
            binding: binding, sensorStartDate: start, sensorUID: uid, patchInfo: Data(repeating: 1, count: 6),
            advertisementName: "ABBOTTTESTSERIAL", unlockCode: 42, unlockCounter: 0, nonFixedSlopeEnabled: false, webOOPEnabled: true,
            parameters: Libre1DerivedAlgorithmParameters(slope_slope: 0, slope_offset: 0, offset_slope: 0, offset_offset: 0,
                isValidForFooterWithReverseCRCs: 0, extraSlope: 1, extraOffset: 0, sensorSerialNumber: "TESTSERIAL"))
        let mode = Auto.Mode(generation: UUID(), revision: 1, isEnabled: true, sensorUID: uid, profile: try JSONEncoder().encode(profile))
        return .init(mode: mode, peripheralID: peripheralID, anchor: .init(sensorMinute: 5_000, receivedAt: start))
    }

    private static let alerts = DirectWatchAutoHandoffController.Alerts(isMgDl: true, urgentLowSchedule: nil, lowSchedule: nil)

    /// The mode with all that the Watch needs to collect.
    private func ready(peripheralID: UUID? = UUID()) throws -> DirectWatchAutoHandoffController.Saved {
        .init(record: try record(peripheralID: peripheralID), alerts: Self.alerts)
    }

    private func send(_ event: Auto.RadioEvent, _ minutes: Double) { now = at(minutes); radio.onEvent?(event) }

    private func reading(_ minutes: Double, isBackfill: Bool = false) -> DirectWatchBgReading {
        .init(id: "libre2:\(uid.hexEncodedString()):\(5_000 + Int(minutes))", physicalSensorSessionId: "session", timeStamp: at(minutes),
              mgDl: 100, overlapWindow: 30, watchCollectedAt: at(minutes), watchBackfilled: isBackfill)
    }

    private func frame(_ minutes: Double) { send(.sample(reading(minutes)), minutes); send(.frameFinished, minutes) }

    private func connect(_ minutes: Double) {
        send(.connected, minutes)
        send(.numberReserved(1, previous: 0), minutes)
    }

    private func drop(_ minutes: Double) { send(.disconnected(""), minutes); send(.requestNeeded(.disconnected), minutes) }

    private func started() throws -> DirectWatchAutoHandoffController {
        let controller = controller()
        XCTAssertTrue(controller.turnOn(try ready()))
        send(.bluetooth(isOn: true), 0)
        send(.requestNeeded(.disconnected), 0)
        return controller
    }

    private func savedRecord() throws -> Auto.WatchRecord {
        try XCTUnwrap(Auto.load(DirectWatchAutoHandoffController.Saved.self, from: stateURL)).record
    }

    private func logged(_ text: String) -> Bool { lines.contains { $0.contains(text) } }

    // MARK: - Tests

    func testWaitsTakesOverHoldsAndReleases() throws {
        let controller = try started()
        XCTAssertEqual(radio.requests, [0])
        connect(1)
        XCTAssertFalse(controller.isHolding)
        frame(1)
        XCTAssertTrue(controller.isHolding)
        let episode = try XCTUnwrap(controller.collectingEpisode)
        XCTAssertEqual(stored.map(\.episode), [episode])
        XCTAssertEqual(radio.anchor, .init(sensorMinute: 5_001, receivedAt: at(1)))

        for minute in 2...20 { frame(Double(minute)) }
        XCTAssertEqual(radio.disconnects, 0)
        // The saved state must already carry the delay when the radio disconnects.
        var wasSaved = false
        radio.onDisconnect = { [unowned self] in wasSaved = (try? self.savedRecord().phase) == .released }
        frame(21)
        XCTAssertTrue(wasSaved)
        XCTAssertEqual(radio.disconnects, 1)
        XCTAssertEqual(ended, [episode])
        drop(21)
        XCTAssertEqual(radio.requests, [0, 135])
        XCTAssertFalse(controller.isHolding)
        XCTAssertTrue(controller.isEnabled)
    }

    func testTheScreenOnlyWaitsForTheIPhoneDuringItsTurn() throws {
        let controller = try started()
        XCTAssertEqual(controller.displayedState(at: now), .waiting)
        connect(1)
        for minute in 1...21 { frame(Double(minute)) }
        drop(21)
        XCTAssertEqual(controller.displayedState(at: at(22)), .released)
        // The iPhone may have the sensor now, and its news can arrive much later.
        XCTAssertEqual(controller.displayedState(at: at(24)), .waiting)
        XCTAssertEqual(controller.state, .released)
        connect(25)
        frame(25)
        XCTAssertEqual(controller.displayedState(at: at(25)), .holding)
    }

    // MARK: Messages from the iPhone

    private func message(_ mode: Auto.Mode, revision: Double? = nil, isEnabled: Bool = true, generation: UUID? = nil, uid: Data? = nil,
                         measuredAt: Date? = nil, readingAt: Date? = nil,
                         phoneNumber: UInt16? = nil, order: Double? = nil) -> Auto.PhoneMessage {
        let mode = Auto.Mode(generation: generation ?? mode.generation, revision: revision ?? mode.revision, isEnabled: isEnabled,
                             sensorUID: uid ?? mode.sensorUID, profile: mode.profile)
        return .init(mode: mode, anchor: .init(sensorMinute: 5_000, receivedAt: start),
                     evidence: .init(generation: mode.generation, sensorUID: mode.sensorUID, measuredAt: measuredAt ?? now,
                                     isBluetoothOn: true, isLinkEnabled: true, lastOwnReadingAt: readingAt), phoneNumber: phoneNumber, order: order)
    }

    private func receive(_ message: Auto.PhoneMessage, by controller: DirectWatchAutoHandoffController,
                         settings: DirectWatchAutoHandoffController.Settings? = .init(alerts: alerts, isComplete: false), knownPeripheralID: UUID? = nil, isAllowed: Bool? = true) {
        controller.receive(message, settings: settings, knownPeripheralID: knownPeripheralID, isAllowed: isAllowed)
    }

    func testAMessageTurnsTheModeOnAndTheSensorCanBeMetLater() throws {
        let controller = controller()
        let mode = try record().mode
        receive(message(mode), by: controller, isAllowed: false)
        XCTAssertNil(controller.saved)
        receive(message(mode), by: controller, settings: .init(alerts: Self.alerts, uploadRevision: 7))
        XCTAssertTrue(controller.isEnabled)
        XCTAssertTrue(radios.isEmpty)
        XCTAssertTrue(logged("NOT MET"))
        XCTAssertEqual(controller.saved?.uploadRevision, 7)
        receive(message(mode), by: controller, knownPeripheralID: UUID())
        XCTAssertEqual(radio.began, [true])
        XCTAssertEqual(controller.saved?.uploadRevision, 7)
    }

    func testNewsIsAppliedAndLoggedWithItsAge() throws {
        let controller = try started()
        let mode = try savedRecord().mode
        now = at(10)
        receive(message(mode, measuredAt: at(8), readingAt: at(7)), by: controller)
        XCTAssertEqual(try savedRecord().evidence?.lastOwnReadingAt, at(7))
        XCTAssertTrue(logged("iPhone news, 120 s old: Bluetooth on, sensor link on, last own reading 180 s ago"))
        receive(message(mode, measuredAt: at(6), readingAt: at(5)), by: controller)
        XCTAssertEqual(try savedRecord().evidence?.lastOwnReadingAt, at(7))
        XCTAssertEqual(radios.count, 1)
    }

    func testTurningOffFromTheIPhoneStopsAHoldAndIsConfirmedOnlyWhenTheRequestIsGone() async throws {
        let controller = try started()
        let mode = try savedRecord().mode
        connect(1)
        frame(1)
        receive(message(mode, revision: 2, isEnabled: false), by: controller)
        XCTAssertFalse(controller.isEnabled)
        XCTAssertEqual(ended.count, 1)
        XCTAssertEqual(controller.report()?.isEnabled, true)
        for _ in 0..<100 where controller.saved?.mayHavePendingRequest == true { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertEqual(radio.ends, 1)
        let report = try XCTUnwrap(controller.report())
        XCTAssertFalse(report.isEnabled)
        XCTAssertEqual(report.revision, 2)
        // A delayed older message must not start it again, also after a relaunch.
        receive(message(mode, revision: 1), by: controller)
        let relaunched = self.controller()
        receive(message(mode, revision: 1), by: relaunched)
        XCTAssertFalse(controller.isEnabled || relaunched.isEnabled)
        receive(message(mode, revision: 3), by: relaunched)
        XCTAssertTrue(relaunched.isEnabled)
    }

    func testTurnedOffOnTheWatchStaysOffUntilTheIPhoneTurnsItOnAgain() throws {
        let controller = try started()
        let mode = try savedRecord().mode
        controller.turnOff("manual collection started")
        receive(message(mode), by: controller)
        XCTAssertFalse(controller.isEnabled)
        receive(message(mode, revision: 2), by: controller)
        XCTAssertTrue(controller.isEnabled)
        XCTAssertNotNil(controller.saved?.record.peripheralID)
    }

    func testANewSensorStopsTheOldOneAndMustBeMet() throws {
        let controller = try started()
        connect(1)
        frame(1)
        let old = try savedRecord().mode
        receive(message(old, revision: 2, generation: UUID(), uid: Data([9, 9, 9, 9, 9, 9, 9, 9])), by: controller)
        XCTAssertTrue(controller.isEnabled)
        XCTAssertFalse(controller.isHolding)
        XCTAssertNil(controller.saved?.record.peripheralID)
        XCTAssertEqual(ended.count, 1)
        XCTAssertNil(radio.onEvent)
        XCTAssertEqual(controller.state, .notMet)
    }

    func testTheUploadPermissionEndsWithTheMode() throws {
        let controller = controller()
        let spacing = DirectWatchUploadSpacing(nightscoutMinutes: 4.75, dexcomShareMinutes: 4.75)
        receive(message(try record().mode), by: controller, settings: .init(alerts: Self.alerts, uploadRevision: 7, uploadSpacing: spacing), knownPeripheralID: UUID())
        XCTAssertEqual(controller.saved?.uploadRevision, 7)
        XCTAssertEqual(controller.saved?.uploadSpacing, spacing)
        controller.turnOff("test")
        XCTAssertNil(controller.saved?.uploadRevision)
    }

    // MARK: Radio

    func testReadingsBetweenReleaseAndDisconnectAreIgnored() throws {
        let controller = try started()
        connect(0)
        for minute in stride(from: 0.0, through: 20, by: 4) { frame(minute) }
        XCTAssertEqual(radio.disconnects, 1)
        let count = stored.count
        frame(21)
        XCTAssertEqual(stored.count, count)
        XCTAssertFalse(controller.isHolding)
    }

    func testReturnAfterAReleaseLogsTheTimes() throws {
        _ = try started()
        connect(0)
        for minute in stride(from: 0.0, through: 20, by: 4) { frame(minute) }
        drop(20)
        connect(27)
        XCTAssertTrue(logged("connected, 420 s after the release, delay 135 s, 285 s after its end"))
        frame(27)
        XCTAssertEqual(try savedRecord().failedTries, 1)
        XCTAssertEqual(try savedRecord().costlyReturns, 1)
    }

    func testARelaunchDuringADelayKeepsTheRestOfIt() throws {
        _ = try started()
        connect(0)
        for minute in stride(from: 0.0, through: 20, by: 4) { frame(minute) }
        drop(20)
        now = at(21)
        let relaunched = controller()
        relaunched.launch(isAllowed: true)
        XCTAssertEqual(radio.began, [true])
        send(.requestNeeded(.connecting), 21)
        XCTAssertEqual(radio.requests, [])
        send(.requestNeeded(.disconnected), 21)
        XCTAssertEqual(radio.requests, [75])
    }

    func testARelaunchBeforeTheDisconnectFinishesTheRelease() throws {
        _ = try started()
        connect(0)
        for minute in stride(from: 0.0, through: 20, by: 4) { frame(minute) }
        let relaunched = controller()
        relaunched.launch(isAllowed: true)
        send(.requestNeeded(.connected), 20)
        XCTAssertEqual(radio.disconnects, 1)
        frame(20.5)
        XCTAssertFalse(relaunched.isHolding)
        drop(20.5)
        XCTAssertEqual(radio.requests, [105])
    }

    func testARelaunchWhileHoldingContinuesTheSameHold() throws {
        let first = try started()
        connect(0)
        frame(0)
        let episode = first.collectingEpisode
        let relaunched = controller()
        relaunched.launch(isAllowed: true)
        send(.requestNeeded(.connected), 1)
        send(.stillStreaming, 1)
        frame(1)
        XCTAssertEqual(relaunched.collectingEpisode, episode)
        XCTAssertEqual(radio.disconnects, 0)
    }

    func testASilentLinkFoundAfterARelaunchIsClosed() throws {
        for event in [Auto.RadioEvent.requestNeeded(.connected), .stillStreaming] {
            directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
            _ = try started()
            now = at(100)
            let relaunched = controller()
            relaunched.launch(isAllowed: true)
            send(event, 100)
            XCTAssertEqual(try savedRecord().connectedAt, at(100))
            XCTAssertEqual(try savedRecord().earlyConnections, 0)
            now = at(104)
            relaunched.check("test")
            XCTAssertEqual(radio.disconnects, 0)
            now = at(106)
            relaunched.check("test")
            XCTAssertEqual(radio.disconnects, 1)
        }
    }

    func testAHoldThatContinuesAfterARelaunchKeepsItsConnectionTime() throws {
        _ = try started()
        connect(0)
        frame(0)
        now = at(6)
        let relaunched = controller()
        relaunched.launch(isAllowed: true)
        send(.requestNeeded(.connected), 6)
        XCTAssertEqual(try savedRecord().connectedAt, at(0))
        relaunched.check("test")
        XCTAssertEqual(radio.disconnects, 1)
        XCTAssertEqual(try savedRecord().phase, .released)
    }

    func testALostLinkIsRequestedAgainAtOnce() throws {
        let controller = try started()
        connect(0)
        frame(0)
        let episode = controller.collectingEpisode
        drop(3)
        XCTAssertEqual(radio.requests, [0, 0])
        XCTAssertFalse(controller.isHolding)
        connect(5)
        frame(5)
        XCTAssertEqual(controller.collectingEpisode, episode)
    }

    func testThreeConnectionsWithoutAReadingPause() throws {
        _ = try started()
        for minute in 1...3 { connect(Double(minute)); drop(Double(minute)) }
        XCTAssertEqual(radio.requests, [0, 0, 0, 600])
        XCTAssertTrue(logged("WITHOUT A READING"))
    }

    func testANumberThatWasProbablyTooLowIsLogged() throws {
        _ = try started()
        let hungUp = Auto.describe(CBError(.peripheralDisconnected))
        send(.connected, 1)
        send(.disconnected(hungUp), 1)
        XCTAssertFalse(logged("probably too low"), "no number was sent")
        send(.requestNeeded(.disconnected), 1)
        send(.connected, 2)
        send(.numberReserved(10_005, previous: 10_003), 2)
        send(.disconnected(hungUp), 2)
        XCTAssertTrue(logged("number 10005 probably too low, the sensor hung up at once"))
    }

    func testARefusedNumberWaitsForTheNextMinuteAndIsNotAFailure() throws {
        let controller = try started()
        // Several in a row must not look like delays that don't work.
        for number in 1...4 {
            controller.foreground()
            send(.connected, Double(number))
            send(.numberRefused(.minuteAlreadyUsed, previous: 10_003), Double(number))
            drop(Double(number))
            XCTAssertEqual(radio.requests.count, number, "awake, so it waits")
            controller.background()
            XCTAssertEqual(radio.requests, Array(repeating: 0, count: number + 1), "without a delay before the app is suspended")
        }
        XCTAssertEqual(try savedRecord().connectionsWithoutReading, 0)
        XCTAssertNil(try savedRecord().delayUnavailableUntil)
        XCTAssertTrue(logged("NO UNLOCK"))
    }

    /// Three delayed requests that fail at once.
    private func breakDelays(_ minute: Double) {
        for _ in 0..<3 { send(.failed(", error"), minute); send(.requestNeeded(.disconnected), minute) }
    }

    func testOneFailedDelayedRequestKeepsTheDelay() throws {
        _ = try started()
        connect(0)
        for minute in stride(from: 0.0, through: 20, by: 4) { frame(minute) }
        drop(20)
        send(.failed(", error"), 20)
        send(.requestNeeded(.disconnected), 20)
        XCTAssertEqual(radio.requests, [0, 135, 135])
        XCTAssertNil(try savedRecord().delayUnavailableUntil)
    }

    func testRefusedDelaysStopReleasesInsteadOfLooping() throws {
        let controller = try started()
        connect(0)
        for minute in stride(from: 0.0, through: 20, by: 4) { frame(minute) }
        drop(20)
        breakDelays(20)
        XCTAssertEqual(radio.requests, [0, 135, 135, 135, 0])
        connect(21)
        for minute in stride(from: 21.0, through: 137, by: 4) { frame(minute) }
        XCTAssertEqual(radio.disconnects, 1)
        XCTAssertTrue(controller.isHolding)
        // The iPhone can be back without its news arriving.
        frame(141)
        XCTAssertEqual(radio.disconnects, 2)
        XCTAssertFalse(controller.isHolding)
    }

    func testRepeatedFailuresPauseInsteadOfLooping() throws {
        _ = try started()
        for _ in 0..<3 { send(.failed(""), 1); send(.requestNeeded(.disconnected), 1) }
        XCTAssertEqual(radio.requests, [0, 0, 0, 600])
    }

    func testWithoutDelaysAPauseSubmitsNothing() throws {
        let controller = try started()
        controller.foreground()
        connect(0)
        for minute in stride(from: 0.0, through: 20, by: 4) { frame(minute) }
        drop(20)
        breakDelays(20)
        let count = radio.requests.count
        for minute in 21...23 { connect(Double(minute)); drop(Double(minute)) }
        XCTAssertEqual(radio.requests.count, count + 2)
        XCTAssertTrue(logged("NO REQUEST"))
        send(.requestNeeded(.disconnected), 34)
        XCTAssertEqual(radio.requests.count, count + 3)
        // Before the app is suspended there is always a request, also when it can't have a delay.
        for minute in 35...37 { connect(Double(minute)); drop(Double(minute)) }
        let paused = radio.requests
        controller.background()
        XCTAssertEqual(radio.requests, paused + [0])
        XCTAssertEqual(try savedRecord().earlyConnections, 0)
        connect(38)
        drop(38)
        XCTAssertEqual(radio.requests, paused + [0, 0], "suspended app")
        controller.turnOff("test ended")
    }

    func testBluetoothOffIsALostLink() throws {
        let controller = try started()
        connect(0)
        frame(0)
        send(.bluetooth(isOn: false), 1)
        XCTAssertFalse(controller.isHolding)
        send(.bluetooth(isOn: true), 2)
        send(.requestNeeded(.disconnected), 2)
        XCTAssertEqual(radio.requests, [0, 0])
        XCTAssertEqual(try savedRecord().connectionsWithoutReading, 0)
    }

    func testAnUnhealthyHoldIsReleasedOnAFrameAndOnAWake() throws {
        for onFrame in [true, false] {
            directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
            let controller = try started()
            connect(0)
            frame(0)
            now = at(6)
            if onFrame { frame(6) } else { controller.check("test") }
            XCTAssertEqual(radio.disconnects, 1)
            XCTAssertTrue(logged("UNHEALTHY"))
            drop(6)
            XCTAssertEqual(radio.requests, [0, 135])
            lines = []
        }
        // The late reading was kept.
        XCTAssertEqual(stored.count, 3)
    }

    /// The gap before a low reading is over. Only a link that stays silent is still closed.
    func testALowAfterAGapKeepsTheSensor() throws {
        let controller = try started()
        controller.isLow = { [unowned self] in self.stored.count > 1 }
        connect(0)
        frame(0)
        frame(6)
        XCTAssertTrue(controller.isHolding)
        XCTAssertEqual(radio.disconnects, 0)
        now = at(13)
        controller.check("test")
        XCTAssertEqual(radio.disconnects, 1)
        drop(13)
        XCTAssertEqual(radio.requests, [0, 0], "the Watch asks again at once")
    }

    func testAConnectionThatNeverGivesAReadingIsClosed() throws {
        let controller = try started()
        connect(0)
        now = at(4)
        controller.check("test")
        XCTAssertEqual(radio.disconnects, 0)
        now = at(6)
        controller.check("test")
        XCTAssertEqual(radio.disconnects, 1)
        drop(6)
        XCTAssertEqual(try savedRecord().connectionsWithoutReading, 1)
    }

    /// The iPhone said nothing about its last reading. It only adds what it doesn't have.
    func testHistoryFromBeforeTheTakeoverIsKept() throws {
        _ = try started()
        connect(10)
        send(.sample(reading(10)), 10)
        send(.sample(reading(8, isBackfill: true)), 10)
        send(.frameFinished, 10)
        send(.sample(reading(13)), 13)
        send(.sample(reading(11, isBackfill: true)), 13)
        send(.frameFinished, 13)
        XCTAssertEqual(stored.map(\.reading.timeStamp), [at(10), at(8), at(13), at(11)])
    }

    func testTheDecisionIsLoggedOnlyWhenItsReasonChanges() throws {
        _ = try started()
        connect(0)
        for minute in 0...15 { frame(Double(minute)) }
        XCTAssertEqual(lines.filter { $0.contains("keep:") }.count, 1)
    }

    /// Keeping the sensor would not help, because the Watch could not store readings either.
    func testAReleaseIsCarriedOutAlsoWhenItCannotBeSaved() throws {
        let controller = try started()
        connect(0)
        for minute in stride(from: 0.0, through: 16, by: 4) { frame(minute) }
        try setWritable(false, directory)
        frame(20)
        XCTAssertEqual(radio.disconnects, 1)
        XCTAssertFalse(controller.isHolding)
        drop(20)
        XCTAssertEqual(radio.requests, [0, 135])
        try setWritable(true, directory)
        controller.check("test")
        XCTAssertEqual(try savedRecord().phase, .released)
    }

    func testAReadingThatCannotBeStoredReleasesTheSensorAndKeepsTheMode() throws {
        let controller = try started()
        canStore = false
        connect(0)
        frame(0)
        XCTAssertTrue(controller.isEnabled)
        XCTAssertFalse(controller.isHolding)
        XCTAssertEqual(radio.disconnects, 1)
        XCTAssertEqual(ended.count, 1)
        drop(0)
        XCTAssertEqual(radio.requests, [0, 135])
        canStore = true
        connect(7)
        frame(7)
        XCTAssertTrue(controller.isHolding)
        XCTAssertEqual(radio.disconnects, 1)
    }

    /// The live low before it was saved. Giving up the link would cost the next readings.
    func testHistoryThatCannotBeStoredDoesNotReleaseTheSensor() throws {
        let controller = try started()
        controller.isLow = { true }
        var canAlert = true
        controller.canAlertLow = { canAlert }
        connect(0)
        frame(0)
        send(.sample(reading(16)), 16)
        canStore = false
        send(.sample(reading(8, isBackfill: true)), 16)
        send(.frameFinished, 16)
        XCTAssertEqual(stored.count, 3)
        XCTAssertTrue(logged("recovered reading could not be saved"))
        XCTAssertTrue(controller.isHolding)
        XCTAssertEqual(radio.disconnects, 0)
        frame(17)
        XCTAssertTrue(controller.isHolding, "the Watch still alerts")
        canAlert = false
        frame(18)
        XCTAssertFalse(controller.isHolding, "a live one can't be saved either, and only the iPhone can alert")
    }

    func testTurningOffCancelsTheRequest() async throws {
        let controller = try started()
        controller.turnOff("test")
        try await Task.sleep(for: .milliseconds(50))
        XCTAssertEqual(radio.ends, 1)
        XCTAssertEqual(controller.saved?.mayHavePendingRequest, false)
        // Nothing is left to do at the next launch.
        self.controller().launch(isAllowed: true)
        XCTAssertEqual(radios.count, 1)
    }

    func testAnUnfinishedCancellationIsDoneAtTheNextLaunch() async throws {
        let first = controller()
        XCTAssertTrue(first.turnOn(try ready()))
        // Bluetooth never became ready before the app ended.
        first.turnOff("test")
        XCTAssertEqual(radio.ends, 0)
        let relaunched = controller()
        relaunched.launch(isAllowed: true)
        XCTAssertEqual(radio.began, [false])
        send(.requestNeeded(.connecting), 1)
        XCTAssertEqual(radio.requests, [])
        try await Task.sleep(for: .milliseconds(50))
        XCTAssertEqual(radio.ends, 1)
        XCTAssertEqual(relaunched.saved?.mayHavePendingRequest, false)
    }

    /// The app ends before the request for the previous sensor is cancelled.
    func testTheRequestForThePreviousSensorIsCancelledAfterARelaunch() async throws {
        for isEnabled in [false, true] {
            directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
            let first = try started()
            let (previous, next) = (try XCTUnwrap(savedRecord().peripheralID), UUID())
            radio.onEnd = { try? await Task.sleep(for: .seconds(60)) }
            receive(message(try savedRecord().mode, revision: 5, isEnabled: isEnabled, generation: UUID(), uid: Data(repeating: 9, count: 8)),
                    by: first, knownPeripheralID: isEnabled ? next : nil)

            let relaunched = controller()
            relaunched.launch(isAllowed: true)
            XCTAssertEqual(radio.peripheralID, previous)
            XCTAssertEqual(radio.began, [false])
            XCTAssertEqual(relaunched.report()?.isEnabled, true, "not stopped yet")
            let count = radios.count
            send(.requestNeeded(.connecting), 1)
            for _ in 0..<100 where radios[count - 1].ends == 0 || (isEnabled && radios.count == count) { try await Task.sleep(for: .milliseconds(10)) }
            XCTAssertEqual(radios[count - 1].ends, 1)
            XCTAssertNil(relaunched.saved?.formerSensor)
            XCTAssertEqual(relaunched.report()?.isEnabled, isEnabled)
            XCTAssertEqual(radios.count, isEnabled ? count + 1 : count)
            if isEnabled { XCTAssertEqual(radio.peripheralID, next) }
        }
    }

    func testANewGenerationEndsTheOldRadioFirst() async throws {
        let controller = try started()
        XCTAssertTrue(controller.turnOn(try ready()))
        XCTAssertEqual(radios.count, 1)
        try await Task.sleep(for: .milliseconds(50))
        XCTAssertEqual(radios.count, 2)
        XCTAssertEqual(radios[0].ends, 1)
        XCTAssertNil(radios[0].onEvent)
        XCTAssertEqual(radios[1].began, [true])
        XCTAssertTrue(controller.isEnabled)
    }

    func testAnotherWatchCollectionTurnsTheModeOffAtLaunch() throws {
        _ = try started()
        let relaunched = controller()
        relaunched.launch(isAllowed: false)
        XCTAssertFalse(relaunched.isEnabled)
        XCTAssertEqual(radio.began, [false])
    }

    func testASensorTheWatchHasNotMetIsShown() throws {
        let controller = controller()
        XCTAssertTrue(controller.turnOn(try ready(peripheralID: nil)))
        XCTAssertTrue(radios.isEmpty)
        XCTAssertEqual(controller.state, .notMet)
        XCTAssertTrue(logged("NOT MET"))
    }

    func testAfterMeetingTheSensorTheIPhoneGoesFirst() throws {
        let controller = controller()
        XCTAssertTrue(controller.turnOn(try ready(peripheralID: nil)))
        let sensor = try XCTUnwrap(controller.sensorToMeet)
        XCTAssertEqual(sensor.name, "ABBOTTTESTSERIAL")
        controller.sensorMet(UUID(), generation: UUID())
        XCTAssertEqual(controller.state, .notMet)
        let id = UUID()
        controller.sensorMet(id, generation: sensor.generation)
        XCTAssertEqual(controller.state, .waiting)
        XCTAssertNil(controller.sensorToMeet)
        XCTAssertEqual(try savedRecord().peripheralID, id)
        send(.bluetooth(isOn: true), 0)
        send(.requestNeeded(.disconnected), 0)
        XCTAssertEqual(radio.requests, [135])
    }

    func testASensorThatWatchOSForgotCanBeMetAgain() async throws {
        let controller = try started()
        // The search starts with this change, because the app can be open already.
        var toMeet: [String?] = []
        controller.onChange = { [unowned controller] in toMeet.append(controller.sensorToMeet?.name) }
        send(.sensorUnknown, 1)
        XCTAssertEqual(toMeet, ["ABBOTTTESTSERIAL"])
        let sensor = try XCTUnwrap(controller.sensorToMeet)
        controller.sensorMet(UUID(), generation: sensor.generation)
        for _ in 0..<100 where radios.count < 2 { try await Task.sleep(for: .milliseconds(20)) }
        XCTAssertEqual(radios.count, 2)
        XCTAssertEqual(controller.state, .waiting)
    }

    func testAnUnreadableStateIsOffAndReported() throws {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try Data("broken".utf8).write(to: stateURL)
        let controller = controller()
        controller.launch(isAllowed: true)
        XCTAssertFalse(controller.isEnabled)
        XCTAssertTrue(radios.isEmpty)
        XCTAssertEqual(controller.state, .unreadable)
        XCTAssertTrue(logged("could not be read"))
        // An old message may be from before the mode was turned off.
        let mode = try record().mode
        now = at(10)
        receive(message(mode, measuredAt: at(5)), by: controller, knownPeripheralID: UUID())
        XCTAssertFalse(controller.isEnabled)
        XCTAssertEqual(controller.state, .unreadable)
        receive(message(mode, measuredAt: at(9.5)), by: controller, knownPeripheralID: UUID())
        XCTAssertTrue(controller.isEnabled)
    }

    func testAStateThatCannotBeReadNowIsNotReplaced() throws {
        _ = try started()
        connect(0)
        frame(0)
        let saved = try savedRecord()
        try setReadable(false, stateURL)
        let relaunched = controller()
        relaunched.launch(isAllowed: true)
        XCTAssertEqual(relaunched.state, .unreadable)
        // Also a new message has to wait.
        receive(message(saved.mode, measuredAt: now), by: relaunched, knownPeripheralID: UUID())
        XCTAssertFalse(relaunched.isEnabled)
        try setReadable(true, stateURL)
        XCTAssertEqual(try savedRecord(), saved)
        relaunched.check("test")
        XCTAssertTrue(relaunched.isHolding)
        XCTAssertEqual(radios.count, 2)
    }

    func testAStateThatIsReadableAgainDoesNotCompeteWithAnotherCollection() throws {
        _ = try started()
        try setReadable(false, stateURL)
        let relaunched = controller()
        relaunched.isAllowed = { false }
        relaunched.launch(isAllowed: false)
        try setReadable(true, stateURL)
        relaunched.check("test")
        XCTAssertFalse(relaunched.isEnabled)
        XCTAssertEqual(relaunched.state, .off)
    }

    // MARK: Interruptions

    /// The iPhone counts in the stock way after this confirmation, so it must still be true after a relaunch.
    func testOffIsOnlyConfirmedOnceItIsSaved() async throws {
        let controller = try started()
        var stops = 0
        controller.onStopped = { stops += 1 }
        let mode = try savedRecord().mode
        try setWritable(false, directory)
        receive(message(mode, revision: 9, isEnabled: false), by: controller)
        XCTAssertFalse(controller.isEnabled)
        for _ in 0..<100 where controller.saved?.mayHavePendingRequest == true { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertEqual(controller.saved?.mayHavePendingRequest, false)
        XCTAssertEqual(controller.report(from: try defaults())?.isEnabled, true)
        XCTAssertEqual(stops, 0)
        try setWritable(true, directory)
        controller.check("test")
        XCTAssertEqual(stops, 1)
        XCTAssertEqual(controller.report(from: try defaults())?.isEnabled, false)
        XCTAssertEqual(controller.report(from: try defaults())?.revision, 9)
        XCTAssertFalse(try savedRecord().mode.isEnabled)
    }

    /// The settings are written later than the files, so a relaunch can lose the last number there.
    func testTheReportHasTheHighestNumberOfAllPlaces() async throws {
        let controller = try started()
        let defaults = try defaults()
        defaults.libreSensorUID = uid
        defaults.libreActiveSensorUnlockCount = 100
        let store = Auto.NumberStore(directory: directory, sensorUID: uid, unlockCode: 42)
        let manualURL = Auto.manualNumberURL(directory: directory, sensorUID: uid, unlockCode: 42)
        try DirectWatchSettings.writeJSONAtomically(Auto.Reservation(number: 10_001, minute: 5_000), to: store.url)
        XCTAssertEqual(controller.report(from: defaults)?.lastNumber, 10_001)
        try DirectWatchSettings.writeJSONAtomically(UInt16(10_005), to: manualURL)
        XCTAssertEqual(controller.report(from: defaults)?.lastNumber, 10_005)

        controller.turnOff("test")
        for _ in 0..<100 where controller.saved?.mayHavePendingRequest == true { try await Task.sleep(for: .milliseconds(10)) }
        try setReadable(false, store.url)
        XCTAssertEqual(controller.report(from: defaults)?.isEnabled, true, "a number that can't be read could be higher")
        try setReadable(true, store.url)
        XCTAssertEqual(controller.report(from: defaults)?.isEnabled, false)
        // A damaged file must not block the iPhone for good.
        try Data("broken".utf8).write(to: store.url)
        now = at(20)
        XCTAssertEqual(controller.report(from: defaults)?.isEnabled, false)
        XCTAssertEqual(controller.report(from: defaults)?.lastNumber, 10_041)
    }

    func testALinkFromBeforeARelaunchIsOnlyTrustedOnceItSends() async throws {
        for sends in [false, true] {
            directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
            _ = try started()
            connect(0)
            frame(0)
            now = at(0.2)
            let relaunched = controller()
            relaunched.sleep = { [unowned self] in self.now += $0 }
            relaunched.launch(isAllowed: true)
            send(.requestNeeded(.connected), 0.2)
            send(.stillStreaming, 0.2)
            if sends { frame(0.3) }
            await relaunched.handleWake()
            XCTAssertEqual(radio.disconnects, sends ? 0 : 1)
        }
    }

    func testALinkThatWasSilentWhileTheAppWasNotRunningIsClosedAtOnce() throws {
        _ = try started()
        connect(0)
        frame(0)
        now = at(6)
        controller().launch(isAllowed: true)
        send(.stillStreaming, 6)
        XCTAssertEqual(radio.disconnects, 1)
        drop(6)
        XCTAssertEqual(radio.requests, [0])
    }

    /// The user opens the app for a moment just after a relaunch. Only a reading since then proves that the link is good.
    func testAShortLookAtTheAppDoesNotLeaveASilentLink() throws {
        for sends in [false, true] {
            directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
            _ = try started()
            connect(0)
            frame(0)
            now = at(0.5)
            let relaunched = controller()
            relaunched.launch(isAllowed: true)
            send(.stillStreaming, 0.5)
            relaunched.foreground()
            if sends { frame(1) }
            relaunched.background()
            XCTAssertEqual(radio.disconnects, sends ? 0 : 1)
        }
    }

    /// The sensor answers, but never with a usable value. If it also became silent, nothing would wake the app.
    func testAFrameWithoutAReadingDoesNotProveALink() throws {
        let controller = try started()
        for minute in 1...3 {
            connect(Double(minute))
            send(.frameFinished, Double(minute))
            controller.background()
            XCTAssertEqual(radio.disconnects, minute)
            drop(Double(minute))
        }
        XCTAssertEqual(radio.requests, [0, 0, 0, 600], "a pause, and not a connection every minute")
        connect(13)
        frame(13)
        send(.frameFinished, 14)
        controller.background()
        XCTAssertEqual(radio.disconnects, 3, "a link that gave a reading stays")
    }

    func testALinkThatNoLongerGivesReadingsIsClosed() throws {
        for sendsFrames in [true, false] {
            directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
            let controller = try started()
            controller.foreground()
            connect(0)
            frame(0)
            for minute in 1...4 where sendsFrames { send(.frameFinished, Double(minute)) }
            XCTAssertEqual(radio.disconnects, 0)
            now = at(6)
            if sendsFrames { send(.frameFinished, 6) } else { controller.background() }
            XCTAssertEqual(radio.disconnects, 1)
        }
    }

    /// The wrist goes down just after a connection. The first reading comes some seconds later, or never.
    func testANewLinkGetsTimeForItsFirstReading() async throws {
        for (sends, isCancelled) in [(true, false), (false, false), (false, true)] {
            directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
            let controller = try started()
            var work: (@MainActor () async -> Void)?
            controller.beforeSuspension = { work = $0 }
            var waited = 0.0
            controller.sleep = { [unowned self] in
                waited += $0
                self.now += $0
                if sends, waited == 6 { frame(self.now.timeIntervalSince(self.start) / 60) }
            }
            controller.foreground()
            connect(1)
            now = at(1) + 3
            controller.background()
            XCTAssertEqual(radio.disconnects, 0)
            let task = Task { await work?() }
            if isCancelled { task.cancel() }
            await task.value
            XCTAssertEqual(radio.disconnects, sends ? 0 : 1)
            XCTAssertEqual(waited, isCancelled ? 0.7 : sends ? 6 : 9.7, accuracy: 0.01, "at most 12 s after the connection")
            // An old link gets no extra time.
            if sends { continue }
            drop(2)
            connect(3)
            now = at(3) + 20
            work = nil
            controller.background()
            XCTAssertNil(work)
            XCTAssertEqual(radio.disconnects, 2)
        }
    }

    /// The app is closed again before Bluetooth said anything.
    func testALinkThatIsFoundAfterClosingTheAppIsClosedToo() async throws {
        _ = try started()
        connect(0)
        frame(0)
        now = at(0.5)
        let relaunched = controller()
        relaunched.sleep = { _ in await Task.yield() }
        relaunched.launch(isAllowed: true)
        relaunched.foreground()
        relaunched.background()
        send(.requestNeeded(.connected), 0.5)
        for _ in 0..<100 where radio.disconnects == 0 { try await Task.sleep(for: .milliseconds(5)) }
        XCTAssertEqual(radio.disconnects, 1)
    }

    /// The Watch can't read whether it collects in another way. That must not turn the mode off.
    func testNothingChangesWhileTheOtherCollectionIsUnknown() throws {
        _ = try started()
        let mode = try savedRecord().mode
        let record = try savedRecord()
        for isUnreadable in [false, true] {
            if isUnreadable { try setReadable(false, stateURL) }
            let relaunched = controller()
            relaunched.isAllowed = { nil }
            let count = radios.count
            relaunched.launch(isAllowed: nil)
            if isUnreadable { try setReadable(true, stateURL) }
            relaunched.foreground()
            receive(message(mode, revision: 5), by: relaunched, isAllowed: nil)
            relaunched.background()
            XCTAssertTrue(relaunched.isEnabled)
            XCTAssertEqual(radios.count, count)
            XCTAssertEqual(try savedRecord(), record)
            relaunched.launch(isAllowed: true)
            XCTAssertEqual(radios.count, count + 1)
        }
    }

    /// The readings can't be saved, but the user turned the mode off on the iPhone.
    func testAnOffWorksWhileTheStorageOfTheReadingsFails() throws {
        let controller = try started()
        connect(0)
        frame(0)
        let mode = try savedRecord().mode
        receive(message(mode, revision: 5), by: controller, isAllowed: nil)
        XCTAssertTrue(controller.isEnabled)
        receive(message(mode, revision: 0, isEnabled: false), by: controller, isAllowed: nil)
        XCTAssertTrue(controller.isEnabled, "an older one")
        receive(message(mode, revision: 6, isEnabled: false), by: controller, isAllowed: nil)
        XCTAssertFalse(controller.isEnabled)
        XCTAssertFalse(radio.mayUnlock)
        XCTAssertFalse(try savedRecord().mode.isEnabled)
    }

    /// The app can end after the first save, and then continues with what is in it.
    func testTheFirstSaveOfAModeHasEverythingOfTheMessage() throws {
        let controller = try started()
        let mode = try savedRecord().mode
        receive(message(mode, phoneNumber: 12_000), by: controller)
        var saved: Auto.WatchRecord?
        controller.log = { [unowned self] in if $0.contains(" ON, ") { saved = try? self.savedRecord() } }
        for (revision, number, expected) in [(2.0, nil, 12_000), (3, 12_010, 12_010), (4, 11_000, 12_010)] as [(Double, UInt16?, UInt16)] {
            let next = Auto.Mode(generation: UUID(), revision: revision, isEnabled: true, sensorUID: uid, profile: mode.profile)
            now = at(revision)
            receive(message(next, readingAt: at(1), phoneNumber: number), by: controller)
            XCTAssertEqual(saved?.mode.revision, revision)
            XCTAssertEqual(saved?.phoneNumber, expected)
            XCTAssertNotNil(saved?.anchor)
            XCTAssertEqual(saved?.evidence?.lastOwnReadingAt, at(1))
        }
    }

    /// The lost state may have had a request that watchOS still keeps.
    func testAnOffAfterADamagedStateStillCancelsTheRequest() throws {
        _ = try started()
        let mode = try savedRecord().mode
        try Data("broken".utf8).write(to: stateURL)
        let relaunched = controller()
        relaunched.launch(isAllowed: true)
        receive(message(mode, revision: 2, isEnabled: false), by: relaunched, knownPeripheralID: UUID())
        XCTAssertEqual(radio.began, [false])
        XCTAssertEqual(relaunched.report()?.isEnabled, true)

        // On again, but not ready to start.
        try Data("broken".utf8).write(to: stateURL)
        let second = controller()
        let count = radios.count
        receive(message(mode, revision: 3), by: second, settings: nil, knownPeripheralID: UUID())
        XCTAssertEqual(radios.count, count)
        XCTAssertEqual(second.saved?.mayHavePendingRequest, true)
    }

    func testWithoutAlertsTheWatchIsNotReady() throws {
        let controller = controller()
        let mode = try record().mode
        receive(message(mode), by: controller, settings: nil, knownPeripheralID: UUID())
        XCTAssertEqual(controller.state, .ageUnknown)
        XCTAssertEqual(controller.report()?.needsSettings, true)
        XCTAssertTrue(radios.isEmpty)
        receive(message(mode), by: controller)
        XCTAssertEqual(controller.state, .waiting)
        XCTAssertEqual(radios.count, 1)
    }

    /// Off and relaunched, and the storage fails just then.
    /// The saved state can be read but not written while watchOS starts the app for Bluetooth.
    func testALaunchWithAFullStorageStillAsksForTheSensor() async throws {
        _ = try started()
        try FileManager.default.setAttributes([.posixPermissions: 0o500], ofItemAtPath: directory.path)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: directory.path) }
        let relaunched = controller()
        relaunched.launch(isAllowed: true)
        XCTAssertEqual(radios.map(\.began), [[true], [true]], "the request is saved already")
    }

    func testABluetoothWakeTriesAgainUntilTheRequestIsSaved() async throws {
        var ready = try ready()
        ready.mayHavePendingRequest = false
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try DirectWatchSettings.writeJSONAtomically(ready, to: stateURL)
        try FileManager.default.setAttributes([.posixPermissions: 0o500], ofItemAtPath: directory.path)
        let controller = controller()
        controller.launch(isAllowed: true)
        XCTAssertTrue(radios.allSatisfy(\.began.isEmpty))
        var sleeps = 0
        controller.sleep = { [unowned self] _ in
            sleeps += 1
            if sleeps == 3 { try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: self.directory.path) }
        }
        await controller.handleWake()
        XCTAssertEqual(radios.flatMap(\.began), [true])
    }

    func testTheRequestIsStillCancelledWhenTheStorageWorksAgain() async throws {
        let first = try started()
        try setWritable(false, directory)
        first.turnOff("test")
        try setWritable(true, directory)
        first.check("test")
        try setWritable(false, directory)
        let relaunched = controller()
        relaunched.launch(isAllowed: true)
        XCTAssertEqual(relaunched.report(from: try defaults())?.isEnabled, true)
        try setWritable(true, directory)
        relaunched.check("test")
        send(.requestNeeded(.disconnected), 0)
        for _ in 0..<100 where relaunched.saved?.mayHavePendingRequest == true { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertEqual(relaunched.report(from: try defaults())?.isEnabled, false)
    }

    /// A manual start that is interrupted here must be finished after a relaunch.
    func testAnotherRadioWaitsAcrossARelaunch() async throws {
        let first = try started()
        XCTAssertTrue(first.holdsBackOtherRadio)
        let relaunched = controller()
        relaunched.launch(isAllowed: false)
        XCTAssertFalse(relaunched.isEnabled)
        XCTAssertTrue(relaunched.holdsBackOtherRadio)
        XCTAssertTrue(relaunched.isStopping)
        send(.requestNeeded(.disconnected), 0)
        await relaunched.waitUntilStopped()
        XCTAssertFalse(relaunched.holdsBackOtherRadio)
    }

    /// The iPhone sends a new generation while the Watch waits. Between the two radios nothing would wake the app.
    func testTheAppStaysAwakeUntilTheNextRadioHasItsRequest() async throws {
        let controller = try started()
        controller.background()
        let first = radio
        first.onEnd = { try? await Task.sleep(for: .milliseconds(50)) }
        var work: (@MainActor () async -> Void)?
        controller.beforeSuspension = { work = $0 }
        controller.sleep = { [unowned self] _ in
            try? await Task.sleep(for: .milliseconds(5))
            if radio !== first, radio.requests.isEmpty { send(.requestNeeded(.disconnected), 1) }
        }
        receive(message(try savedRecord().mode, revision: 2, generation: UUID()), by: controller)
        XCTAssertTrue(radio === first, "never two at once")
        await (try XCTUnwrap(work))()
        XCTAssertFalse(radio === first)
        XCTAssertEqual(radio.requests, [0])
    }

    /// The manual collection starts, and its answer is given, only after the automatic radio is gone, and the app stays awake for it.
    func testAnotherCollectionStartsWhileTheAppIsKeptAwake() async throws {
        for hasTime in [true, false] {
            directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
            let controller = try started()
            var events: [String] = []
            controller.beforeSuspension = { work in
                events.append("awake")
                let task = Task { await work(); events.append("may sleep") }
                if !hasTime { task.cancel() }
            }
            var waits: [TimeInterval] = []
            controller.sleep = {
                waits.append($0)
                if $0 == 1 { events.append("submitting") }
                try? await Task.sleep(for: .milliseconds(5))
            }
            radio.onEnd = { try? await Task.sleep(for: .milliseconds(50)) }
            controller.turnOff("manual collection started")
            XCTAssertTrue(controller.isStopping)
            var attempts = 0
            let start = controller.startOther {
                attempts += 1
                // The numbers can't be read at first.
                XCTAssertFalse(controller.isStopping, "two radios at once")
                guard attempts > 2 else { return nil }
                events.append("started")
                return true
            }
            let isStarted = await start?.value
            events.append("answered")
            XCTAssertEqual(isStarted, hasTime)
            for _ in 0..<100 where !events.contains("started") || !events.contains("may sleep") { try await Task.sleep(for: .milliseconds(10)) }
            XCTAssertEqual(events.first, "awake")
            XCTAssertEqual(waits.contains(5), !hasTime, "the app isn't kept awake any more")
            XCTAssertEqual(radio.ends, 1)
            XCTAssertEqual(events.filter { $0 == "started" }.count, 1, "also when the time was over")
            if hasTime { XCTAssertEqual(events.filter { $0 != "may sleep" }, ["awake", "started", "submitting", "answered"]) }
            XCTAssertNil(controller.startOther { false })
            XCTAssertNil(controller.startOther { true }, "without another radio it starts and answers at once")
            // The start itself can fail, also then. It must not be answered as started.
            var canRead = false
            let retried = try XCTUnwrap(controller.startOther { canRead ? true : nil })
            canRead = true
            let isRetried = await retried.value
            XCTAssertTrue(isRetried)
        }
    }

    func testWithoutTheSensorsAgeTheWatchIsNotReady() throws {
        let mode = try record().mode
        let controller = controller()
        controller.receive(.init(mode: mode, anchor: nil, evidence: message(mode).evidence), settings: .init(alerts: Self.alerts, isComplete: false), knownPeripheralID: UUID(), isAllowed: true)
        XCTAssertEqual(controller.state, .ageUnknown)
        XCTAssertNil(controller.sensorToMeet)
        XCTAssertTrue(radios.isEmpty)
        receive(message(mode), by: controller)
        XCTAssertEqual(controller.state, .waiting)
        XCTAssertEqual(radios.count, 1)
    }

    func testTheAlertsComeWithTheModeAndTheNewestOnesStay() throws {
        func alerts(_ isMgDl: Bool) -> DirectWatchAutoHandoffController.Alerts { .init(isMgDl: isMgDl, urgentLowSchedule: nil, lowSchedule: nil) }
        let controller = controller()
        let mode = try record().mode
        now = at(10)
        receive(message(mode, measuredAt: at(9)), by: controller, settings: .init(alerts: alerts(true), isComplete: false), knownPeripheralID: UUID())
        XCTAssertEqual(controller.alerts, alerts(true))
        XCTAssertEqual(controller.report()?.needsSettings, true, "the upload settings are still missing")
        // The complete settings were written before, and arrive later.
        receive(message(mode, measuredAt: at(8)), by: controller, settings: .init(alerts: alerts(false), uploadRevision: 7))
        XCTAssertEqual(controller.alerts, alerts(true))
        XCTAssertEqual(controller.saved?.uploadRevision, 7)
        XCTAssertNil(controller.report()?.needsSettings)
        XCTAssertEqual(controller.report(hasNoUploadSettings: true)?.needsSettings, true, "an uploader lost them")
        XCTAssertFalse(controller.acceptsSettings(of: message(mode, measuredAt: at(8.5)), isComplete: false))
        controller.compareUploadSettings(with: [7, 7])
        XCTAssertNil(controller.report()?.needsSettings)
        controller.compareUploadSettings(with: [8, 7])
        XCTAssertEqual(controller.saved?.uploadRevision, 8, "the app ended before the second uploader and this controller saved it")
        XCTAssertEqual(controller.report()?.needsSettings, true)
        controller.compareUploadSettings(with: [nil, 7])
        XCTAssertEqual(controller.saved?.uploadRevision, 8)
        controller.uploadSettingsReplaced()
        XCTAssertNil(controller.saved?.uploadRevision)
        XCTAssertEqual(controller.alerts, alerts(true))
    }

    /// The clocks are set back, and a message from before that arrives last.
    func testALateMessageFromBeforeAClockChangeBringsNoOldAlerts() throws {
        func alerts(_ isMgDl: Bool) -> DirectWatchAutoHandoffController.Alerts { .init(isMgDl: isMgDl, urgentLowSchedule: nil, lowSchedule: nil) }
        let defaults = try defaults()
        let (early, late) = (Auto.PhoneMessage.nextOrder(at: at(60), in: defaults), Auto.PhoneMessage.nextOrder(at: at(5), in: defaults))
        XCTAssertGreaterThan(late, early)
        let controller = controller()
        let mode = try record().mode
        now = at(5)
        receive(message(mode, order: late), by: controller, settings: .init(alerts: alerts(true), uploadRevision: 7), knownPeripheralID: UUID())
        let old = message(mode, measuredAt: at(60), order: early)
        XCTAssertFalse(controller.acceptsSettings(of: old))
        for isComplete in [false, true] { receive(old, by: controller, settings: .init(alerts: alerts(false), isComplete: isComplete)) }
        XCTAssertEqual(controller.alerts, alerts(true))
        receive(message(mode, order: Auto.PhoneMessage.nextOrder(at: at(6), in: defaults)), by: controller, settings: .init(alerts: alerts(false), uploadRevision: 8))
        XCTAssertEqual(controller.alerts, alerts(false))
    }

    /// The uploads take the settings before the message is handled.
    func testSettingsAreComparedWithAStateThatIsReadableAgain() throws {
        let first = controller()
        let mode = try record().mode
        now = at(10)
        receive(message(mode, measuredAt: at(10)), by: first, settings: .init(alerts: Self.alerts, uploadRevision: 7), knownPeripheralID: UUID())
        try setReadable(false, stateURL)
        let relaunched = controller()
        relaunched.launch(isAllowed: true)
        XCTAssertFalse(relaunched.acceptsSettings(of: message(mode, measuredAt: at(10))), "what is saved is not known")
        try setReadable(true, stateURL)
        XCTAssertFalse(relaunched.acceptsSettings(of: message(mode, measuredAt: at(9))))
        XCTAssertTrue(relaunched.acceptsSettings(of: message(mode, measuredAt: at(10))))
        // A damaged file is replaced by the next fresh message.
        try Data("broken".utf8).write(to: stateURL)
        let damaged = controller()
        XCTAssertFalse(damaged.acceptsSettings(of: message(mode, measuredAt: at(8))))
        XCTAssertTrue(damaged.acceptsSettings(of: message(mode, measuredAt: at(10))))
    }

    func testAClockSetBackHidesNoSilentLinkAndRepeatsNoPause() throws {
        let controller = try started()
        connect(600)
        frame(600)
        now = at(0)
        controller.check("test")
        XCTAssertEqual(radio.disconnects, 0, "the link gets its full time again")
        now = at(6)
        controller.check("test")
        XCTAssertEqual(radio.disconnects, 1)

        directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let paused = try started()
        for _ in 0..<3 { connect(600); drop(600) }
        now = at(0)
        paused.check("test")
        send(.requestNeeded(.disconnected), 0)
        XCTAssertEqual(radio.requests.last, 600)
        send(.requestNeeded(.disconnected), 8)
        XCTAssertEqual(radio.requests.last, 120)
    }

    func testAStateThatIsReadableAgainContinues() throws {
        _ = try started()
        let data = try Data(contentsOf: stateURL)
        try Data("broken".utf8).write(to: stateURL)
        let relaunched = controller()
        relaunched.launch(isAllowed: true)
        XCTAssertEqual(relaunched.state, .unreadable)
        try data.write(to: stateURL)
        relaunched.check("test")
        XCTAssertTrue(relaunched.isEnabled)
        XCTAssertEqual(radios.count, 2)
    }

    private func defaults() throws -> UserDefaults {
        let name = UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: name))
        addTeardownBlock { defaults.removePersistentDomain(forName: name) }
        return defaults
    }

    func testTheReportOnlyHasTheNumberOfItsOwnSensor() throws {
        let controller = try started()
        let defaults = try defaults()
        defaults.libreActiveSensorUnlockCount = 40_321
        defaults.libreSensorUID = Data(repeating: 9, count: 8)
        XCTAssertEqual(controller.report(from: defaults)?.lastNumber, 0)
        defaults.libreSensorUID = uid
        XCTAssertEqual(controller.report(from: defaults)?.lastNumber, 40_321)
    }

    func testTheWatchLearnsTheIPhonesNumberAndKeepsIt() throws {
        let controller = try started()
        let mode = try savedRecord().mode
        receive(message(mode, phoneNumber: 402), by: controller)
        XCTAssertEqual(radio.phoneNumber, 402)
        receive(message(mode, phoneNumber: 400), by: controller)
        self.controller().launch(isAllowed: true)
        XCTAssertEqual(radio.phoneNumber, 402)
        XCTAssertNotNil(controller.saved)
    }

    func testAnEndedRadioNeverBlocksTheConfirmation() async throws {
        // Off after a change to a sensor that the Watch has not met.
        let controller = try started()
        var stops = 0
        controller.onStopped = { stops += 1 }
        receive(message(try savedRecord().mode, revision: 5, generation: UUID(), uid: Data(repeating: 9, count: 8)), by: controller)
        for _ in 0..<100 where controller.saved?.mayHavePendingRequest == true { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertEqual(controller.saved?.mayHavePendingRequest, false)
        XCTAssertEqual(stops, 0)
        controller.turnOff("test")
        XCTAssertEqual(controller.report()?.isEnabled, false)

        // Off while watchOS doesn't know the sensor, so no further event comes.
        let second = self.controller()
        XCTAssertTrue(second.turnOn(try ready()))
        send(.bluetooth(isOn: true), 0)
        send(.sensorUnknown, 0)
        second.turnOff("test")
        for _ in 0..<100 where second.report()?.isEnabled == true { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertEqual(second.report()?.isEnabled, false)
    }

    func testANewGenerationReplacesARadioThatOnlyWaitsToCancel() async throws {
        let controller = controller()
        XCTAssertTrue(controller.turnOn(try ready()))
        XCTAssertTrue(controller.turnOn(try ready()))
        for _ in 0..<100 where radios.count < 2 { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertEqual(radios.map(\.ends), [1, 0])
        XCTAssertTrue(radio.mayUnlock)
    }

    func testARadioCannotUnlockAfterTheModeIsOff() throws {
        let controller = controller()
        XCTAssertTrue(controller.turnOn(try ready()))
        XCTAssertTrue(radio.mayUnlock)
        controller.turnOff("test")
        XCTAssertFalse(radio.mayUnlock)
        XCTAssertTrue(controller.isStopping)
    }

    func testAHoldWithoutALinkIsNotKept() throws {
        for state in [Auto.LinkState.disconnected, .connecting] {
            directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
            _ = try started()
            connect(1)
            frame(1)
            let relaunched = controller()
            now = at(60)
            relaunched.launch(isAllowed: true)
            send(.requestNeeded(state), 60)
            XCTAssertEqual(relaunched.state, .waiting)
            connect(90)
            frame(90)
            XCTAssertEqual(radio.disconnects, 0, "a new hold, not one of 89 minutes")
        }
    }

    func testASilentLinkIsClosedAlsoWhenTheIPhoneCannotCollect() throws {
        let controller = try started()
        connect(0)
        frame(0)
        let mode = try savedRecord().mode
        now = at(5)
        controller.receive(.init(mode: mode, anchor: nil, evidence: .init(generation: mode.generation, sensorUID: uid, measuredAt: now,
            isBluetoothOn: false, isLinkEnabled: true, lastOwnReadingAt: nil)), settings: .init(alerts: Self.alerts, isComplete: false), knownPeripheralID: nil, isAllowed: true)
        now = at(6)
        controller.check("message")
        XCTAssertEqual(radio.disconnects, 1)
        drop(6)
        XCTAssertEqual(radio.requests, [0, 0], "the Watch asks again at once")
    }

    func testOlderSettingsAndAnotherSensorsAdjustmentAreNotUsed() throws {
        let controller = controller()
        let mode = try record().mode
        let adjustment = WatchCollectionAdjustment(adjustments: [])
        now = at(10)
        receive(message(mode, measuredAt: at(10)), by: controller, settings: .init(adjustment: adjustment, uploadRevision: 7), knownPeripheralID: UUID())
        XCTAssertFalse(controller.acceptsSettings(of: message(mode, measuredAt: at(9))))
        XCTAssertTrue(controller.acceptsSettings(of: message(mode, measuredAt: at(10))))
        receive(message(mode, measuredAt: at(9)), by: controller, settings: .init(uploadRevision: 6))
        XCTAssertEqual(controller.saved?.uploadRevision, 7)
        XCTAssertNil(controller.report()?.needsSettings)
        // A reply without settings brings the next sensor.
        receive(message(mode, revision: 2, generation: UUID(), uid: Data(repeating: 9, count: 8)), by: controller)
        XCTAssertNil(controller.saved?.adjustment)
        XCTAssertEqual(controller.report()?.needsSettings, true)
        XCTAssertFalse(controller.acceptsSettings(of: message(mode, measuredAt: at(11))), "the previous sensor")
    }

    func testTheWatchAsksAgainForSettingsThatAServiceRefused() throws {
        let controller = controller()
        let mode = try record().mode
        now = at(10)
        receive(message(mode, measuredAt: at(9)), by: controller, settings: .init(alerts: Self.alerts, uploadRevision: 7), knownPeripheralID: UUID())
        XCTAssertNil(controller.report()?.needsSettings)
        receive(message(mode, measuredAt: at(10)), by: controller,
                settings: .init(alerts: Self.alerts, uploadRevision: 8, isComplete: false, wasRefused: true))
        XCTAssertEqual(controller.report()?.needsSettings, true)
        receive(message(mode, measuredAt: at(10)), by: controller, settings: .init(alerts: Self.alerts, uploadRevision: 8))
        XCTAssertNil(controller.report()?.needsSettings)
    }

    func testTheMissedReadingAlertCountsFromTheLastWatchReadingUntilTheIPhoneHasANewerOne() throws {
        let controller = try started()
        XCTAssertNil(controller.missedReadingReference)
        connect(0)
        for minute in stride(from: 0.0, through: 20, by: 4) { frame(minute) }
        drop(20)
        XCTAssertFalse(controller.isHolding)
        XCTAssertEqual(controller.missedReadingReference, at(20))
        let mode = try savedRecord().mode
        now = at(22)
        receive(message(mode, readingAt: at(-3)), by: controller)
        XCTAssertEqual(controller.missedReadingReference, at(20))
        now = at(23)
        receive(message(mode, readingAt: at(22.5)), by: controller)
        XCTAssertNil(controller.missedReadingReference)
        connect(30)
        frame(30)
        drop(31)
        XCTAssertEqual(controller.missedReadingReference, at(30))
        controller.turnOff("test")
        XCTAssertNil(controller.missedReadingReference)
    }

    // MARK: Suspension

    /// A Watch that is suspended after each wake. It only gets events from a request or a link that really exists.
    @MainActor private final class SuspendedRadio: DirectWatchAutoHandoffRadio {
        enum Fault: CaseIterable { case none, silent, dropped, refused, failed }
        var onEvent: ((Auto.RadioEvent) -> Void)?
        var state = Auto.LinkState.disconnected
        var requestDue: Date?
        var isSending = false
        var nextFault: () -> Fault = { .none }
        var lateness: TimeInterval = 0
        var refusesDelays = false
        var refusesRequests = false
        var refusesImmediateRequests = false
        private(set) var requestCount = 0
        let clock: () -> Date
        let makeReading: () -> DirectWatchBgReading
        private var queue: [(at: Date, action: () -> Void)] = []

        init(clock: @escaping () -> Date, makeReading: @escaping () -> DirectWatchBgReading) { (self.clock, self.makeReading) = (clock, makeReading) }

        private func later(_ seconds: TimeInterval, _ action: @escaping () -> Void) { queue.append((clock().addingTimeInterval(seconds), action)) }
        /// A callback of the system also wakes the app.
        var nextCallback: Date? { queue.map(\.at).min() }
        func run() {
            while let index = queue.indices.filter({ queue[$0].at <= clock() }).min(by: { queue[$0].at < queue[$1].at }) { queue.remove(at: index).action() }
        }
        private func ask() { onEvent?(.requestNeeded(state)) }
        func begin(anchor: Auto.Anchor, phoneNumber: UInt16, mayUnlock: Bool) {
            later(0) { [self] in
                onEvent?(.bluetooth(isOn: true))
                ask()
                if state == .connected { onEvent?(.stillStreaming) }
            }
            if isSending { later(1) { [self] in if isSending { sendFrame() } } }
        }
        /// The app ended. The link and the request stay, but the sensor can stop sending unnoticed.
        func appEnded(sensorStops: Bool) {
            onEvent = nil
            queue = []
            if state == .disconnecting { (state, isSending) = (.disconnected, false) }
            if sensorStops { isSending = false }
        }
        func update(anchor: Auto.Anchor, phoneNumber: UInt16) {}
        func stopUnlocking() {}
        func end() async {}
        func checkConnection() { later(0) { [self] in ask() } }
        func requestConnection(startDelay: Int) {
            guard state == .disconnected else { return }
            state = .connecting
            requestCount += 1
            guard !refusesRequests, !(refusesImmediateRequests && startDelay == 0), !(refusesDelays && startDelay > 0) else { return later(0.1) { [self] in fail() } }
            requestDue = clock().addingTimeInterval(Double(startDelay) + (startDelay > 0 ? lateness : 5))
        }
        func disconnect() {
            guard state == .connected else { return }
            state = .disconnecting
            later(0.2) { [self] in drop() }
        }
        private func fail() { state = .disconnected; requestDue = nil; onEvent?(.failed("")); ask() }
        private func drop() { state = .disconnected; isSending = false; onEvent?(.disconnected("")); ask() }
        func sendFrame() { onEvent?(.sample(makeReading())); onEvent?(.frameFinished) }
        /// The system carries out the pending request.
        func connect() {
            requestDue = nil
            let fault = nextFault()
            if fault == .failed { return fail() }
            state = .connected
            onEvent?(.connected)
            if fault == .refused {
                onEvent?(.numberRefused(.minuteAlreadyUsed, previous: 1))
                return disconnect()
            }
            onEvent?(.numberReserved(1, previous: 0))
            switch fault {
            case .dropped: later(1) { [self] in if state == .connected { drop() } }
            case .silent: break
            default: later(1) { [self] in if state == .connected { isSending = true; sendFrame() } }
            }
        }
    }

    func testTheWatchReleasesOnlyAfterALow() throws {
        let controller = try started()
        var isLow = true
        controller.isLow = { isLow }
        connect(1)
        for minute in 2...40 { frame(Double(minute)) }
        XCTAssertTrue(controller.isHolding)
        XCTAssertEqual(lines.filter { $0.contains("glucose is low") }.count, 1)
        isLow = false
        frame(41)
        XCTAssertFalse(controller.isHolding)
    }

    /// Without a limit, each refusal would lead to the next request at once, for as long as the wake lasts.
    func testRequestsThatFailAtOnceDoNotKeepTheWatchBusy() async throws {
        let radio = SuspendedRadio(clock: { [unowned self] in self.now }, makeReading: { [unowned self] in self.reading(20) })
        radio.refusesRequests = true
        let controller = DirectWatchAutoHandoffController(directory: directory, now: { [unowned self] in self.now }) { _, _, _ in radio }
        controllers.append(controller)
        controller.sleep = { [unowned self] in
            // In steps, because each callback can lead to the next request.
            for _ in 0..<max(1, Int(($0 * 10).rounded())) {
                self.now += 0.1
                radio.run()
            }
        }
        XCTAssertTrue(controller.turnOn(try ready()))
        await controller.handleWake()
        // Until delays are given up and the pause applies.
        let count = radio.requestCount
        for wake in 1...20 {
            await controller.handleWake()
            XCTAssertLessThanOrEqual(radio.requestCount, count + 3 * wake)
        }
        XCTAssertGreaterThanOrEqual(radio.requestCount, count + 20, "each wake tries again")
        radio.refusesRequests = false
        await controller.handleWake()
        XCTAssertNotNil(radio.requestDue)
    }

    /// The last request before the suspension is refused. No other wake follows, so one with a delay has to wait for the sensor.
    func testARefusedRequestBeforeTheSuspensionLeavesOneWithADelay() async throws {
        let radio = SuspendedRadio(clock: { [unowned self] in self.now }, makeReading: { [unowned self] in self.reading(20) })
        radio.refusesRequests = true
        let controller = DirectWatchAutoHandoffController(directory: directory, now: { [unowned self] in self.now }) { _, _, _ in radio }
        controllers.append(controller)
        controller.sleep = { [unowned self] in
            for _ in 0..<max(1, Int(($0 * 10).rounded())) {
                self.now += 0.1
                radio.run()
            }
        }
        XCTAssertTrue(controller.turnOn(try ready()))
        for _ in 1...20 { await controller.handleWake() }
        XCTAssertNil(radio.requestDue)
        (radio.refusesRequests, radio.refusesImmediateRequests) = (false, true)
        await controller.handleWake()
        XCTAssertGreaterThan(try XCTUnwrap(radio.requestDue), now)
        XCTAssertNil(radio.nextCallback)
    }

    func testASuspendedWatchAlwaysHasARequestOrALinkThatSends() async throws {
        for seed in 1...6 as ClosedRange<UInt64> {
            for refusesDelays in [false, true] {
                directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
                (now, stored) = (start, [])
                var random = Random(state: seed)
                let radio = SuspendedRadio(clock: { [unowned self] in self.now }, makeReading: { [unowned self] in
                    self.reading((self.now.timeIntervalSince(self.start) / 60).rounded())
                })
                radio.lateness = seed % 2 == 0 ? 300 : 0
                radio.refusesDelays = refusesDelays
                var hasFaults = true
                radio.nextFault = { hasFaults && Int.random(in: 0..<3, using: &random) == 0 ? .allCases.randomElement(using: &random)! : .none }
                func makeController() -> DirectWatchAutoHandoffController {
                    let controller = DirectWatchAutoHandoffController(directory: directory, now: { [unowned self] in self.now }) { _, _, _ in radio }
                    controllers.append(controller)
                    controller.deliver = { [unowned self] in self.stored.append(($0, $1)); return true }
                    controller.sleep = { [unowned self] in
                        self.now += $0
                        radio.run()
                    }
                    return controller
                }
                var controller = makeController()
                XCTAssertTrue(controller.turnOn(try ready()))
                await controller.handleWake()
                var nextFrame = now
                var longestGap: TimeInterval = 0
                while now < at(3 * 24 * 60) {
                    if now > at(2 * 24 * 60) { hasFaults = false }
                    if hasFaults, Int.random(in: 0..<60, using: &random) == 0 {
                        // This wake is the only one that a silent link gets.
                        radio.appEnded(sensorStops: Bool.random(using: &random))
                        controller = makeController()
                        controller.launch(isAllowed: true)
                        await controller.handleWake()
                    }
                    if let callback = radio.nextCallback {
                        now = max(now, callback)
                        radio.run()
                    } else if radio.isSending {
                        nextFrame = max(nextFrame + 60, now)
                        now = nextFrame
                        if hasFaults, Int.random(in: 0..<40, using: &random) == 0 { radio.isSending = false; radio.disconnect() } else { radio.sendFrame() }
                    } else if let due = radio.requestDue {
                        now = max(now, due)
                        radio.connect()
                        nextFrame = now
                    } else {
                        return XCTFail("seed \(seed): nothing wakes the Watch, link \(radio.state)")
                    }
                    await controller.handleWake()
                    if now > at(2 * 24 * 60 + 60), let last = stored.last { longestGap = max(longestGap, now.timeIntervalSince(last.reading.timeStamp)) }
                }
                XCTAssertGreaterThan(stored.count, 1_000)
                XCTAssertLessThan(longestGap, 9 * 60, "seed \(seed), refuses delays \(refusesDelays)")
            }
        }
    }
}
