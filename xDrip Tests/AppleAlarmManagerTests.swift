import XCTest
@testable import xdrip

/// Stands in for Apple's alarm system, so the tests need neither iOS 26 nor the user's permission.
@MainActor
final class FakeAppleAlarmSystem: AppleAlarmSystem {
    var authorized = true
    var grantsAuthorization = true
    var scheduleError: Error?
    /// Runs once iOS holds an alarm, before it answers that the alarm is set.
    var beforeAnswering: ((AppleAlarm) -> Void)?
    /// Alert kinds for which iOS does not answer until `answer(_:)`.
    var heldBack = Set<AlertKind>()
    private var waiting = [AlertKind: CheckedContinuation<Void, Never>]()
    private(set) var scheduled = [AppleAlarm]()
    private(set) var stopped = [UUID]()
    private(set) var cancelled = [UUID]()
    /// Counts every call, so a test can show that Apple's alarm system was never reached.
    private(set) var calls = 0
    /// The alarms held, each with whether it is ringing.
    private(set) var held = [UUID: Bool]()

    var isAuthorized: Bool {
        calls += 1
        return authorized
    }

    func requestAuthorization() async -> Bool {
        calls += 1
        authorized = grantsAuthorization
        return authorized
    }

    func schedule(_ alarm: AppleAlarm) async throws {
        calls += 1
        await Task.yield()
        if heldBack.contains(alarm.kind) {
            await withCheckedContinuation { waiting[alarm.kind] = $0 }
        }
        if let scheduleError { throw scheduleError }
        scheduled.append(alarm)
        held[alarm.id] = false
        beforeAnswering?(alarm)
    }

    func alarms() -> [UUID: Bool] {
        calls += 1
        return held
    }

    func stop(_ id: UUID) {
        calls += 1
        stopped.append(id)
        held[id] = nil
    }

    func cancel(_ id: UUID) {
        calls += 1
        cancelled.append(id)
        held[id] = nil
    }

    /// iOS answers about the alarm of a kind that was held back.
    func answer(_ kind: AlertKind) { waiting.removeValue(forKey: kind)?.resume() }

    /// The moment of an alarm has come.
    func startRinging(_ id: UUID) { held[id] = true }

    /// The alarm has rung and was stopped on the phone.
    func finishRinging(_ id: UUID) { held[id] = nil }

    /// Lets the alarm manager finish what it has started.
    func settled() async {
        for _ in 0..<50 { await Task.yield() }
    }

    func identifier(of kind: AlertKind) -> UUID? {
        scheduled.last { $0.kind == kind }?.id
    }
}

extension XCTestCase {
    /// Switches Apple Alarms for one test and puts the setting back afterwards.
    func setAppleAlarms(_ on: Bool) {
        let key = UserDefaults.Key.appleAlarmsEnabled.rawValue
        let saved = UserDefaults.standard.object(forKey: key)
        UserDefaults.standard.appleAlarmsEnabled = on
        addTeardownBlock { UserDefaults.standard.set(saved, forKey: key) }
    }

    /// Settings of their own for one test, removed afterwards.
    func temporaryDefaults() -> UserDefaults {
        let suite = "AppleAlarmTests.\(UUID().uuidString)"
        addTeardownBlock { UserDefaults().removePersistentDomain(forName: suite) }
        return UserDefaults(suiteName: suite)!
    }
}

@MainActor
final class AppleAlarmManagerTests: XCTestCase {
    private lazy var system = FakeAppleAlarmSystem()
    private lazy var defaults = temporaryDefaults()
    private lazy var now = Date()
    private lazy var manager = AppleAlarmManager(system: system, userDefaults: defaults, now: { [unowned self] in self.now })

    private var presses = [(button: AppleAlarmManager.Button, kind: AlertKind)]()

    private func ring(_ kind: AlertKind, onFailure: @escaping () -> Void = {}) -> Bool {
        manager.ring(kind: kind, title: "Alarm", soundFileName: "xdripalert.aif", onFailure: onFailure)
    }

    private func planMissedReading(afterSeconds: Int = 1800) {
        manager.plan(kind: .missedreading, title: "Missed Reading", soundFileName: nil, afterSeconds: afterSeconds)
    }

    private func recordPresses() {
        manager.onButtonPressed { [unowned self] button, kind in self.presses.append((button, kind)) }
    }

    // MARK: - Ringing now

    func testRingSetsOneAlarmTwoSecondsAheadWithItsKindTitleAndSound() async throws {
        let rings = manager.ring(kind: .low, title: "Low Alert", soundFileName: "xdripalert.aif", onFailure: { XCTFail("iOS set the alarm.") })
        await system.settled()
        XCTAssertTrue(rings)
        XCTAssertEqual(system.scheduled.count, 1)
        let alarm = try XCTUnwrap(system.scheduled.first)
        XCTAssertEqual(alarm.kind, .low)
        XCTAssertEqual(alarm.title, "Low Alert")
        XCTAssertEqual(alarm.soundFileName, "xdripalert.aif")
        XCTAssertEqual(alarm.fireDate, now.addingTimeInterval(2))
        XCTAssertTrue(alarm.snoozable)
    }

    func testAlarmWithoutATitleUsesTheTitleOfItsKind() async throws {
        _ = manager.ring(kind: .high, title: "", soundFileName: "xdripalert.aif", onFailure: {})
        await system.settled()
        XCTAssertEqual(try XCTUnwrap(system.scheduled.first).title, AlertKind.high.alertTitle())
    }

    func testKindThatCannotBeSnoozedGetsNoSnoozeButton() async throws {
        _ = ring(.sensorTransmitterFailure)
        await system.settled()
        XCTAssertFalse(try XCTUnwrap(system.scheduled.first).snoozable)
    }

    func testRingWithoutPermissionLeavesTheSoundToTheCaller() async {
        system.authorized = false
        let rings = ring(.low, onFailure: { XCTFail("The caller already plays the sound.") })
        await system.settled()
        XCTAssertFalse(rings)
        XCTAssertTrue(system.scheduled.isEmpty)
    }

    func testRingOnAPhoneWithoutAppleAlarmsLeavesTheSoundToTheCaller() {
        let manager = AppleAlarmManager(system: nil, userDefaults: defaults)
        XCTAssertFalse(manager.ring(kind: .low, title: "Low Alert", soundFileName: "xdripalert.aif", onFailure: {}))
    }

    func testAlarmRefusedByIOSRunsTheFailureStepOnceAndIsNotHeld() async {
        system.scheduleError = CocoaError(.featureUnsupported)
        var failures = 0
        let rings = ring(.low, onFailure: { failures += 1 })
        await system.settled()
        XCTAssertTrue(rings)
        XCTAssertEqual(failures, 1)
        manager.remove(kind: .low)
        XCTAssertTrue(system.cancelled.isEmpty)
        XCTAssertTrue(system.stopped.isEmpty)
    }

    func testAlarmSetTooLateToRingIsTakenAwayAndRunsTheFailureStep() async {
        system.beforeAnswering = { [unowned self] _ in self.now.addTimeInterval(3) }
        var failures = 0
        _ = ring(.low, onFailure: { failures += 1 })
        await system.settled()
        XCTAssertEqual(failures, 1)
        XCTAssertEqual(system.scheduled.count, 1)
        XCTAssertEqual(system.cancelled, system.scheduled.map(\.id))
        XCTAssertTrue(system.held.isEmpty)
    }

    func testAlarmAlreadyRingingWhenIOSAnswersLateIsLeftToRing() async {
        system.beforeAnswering = { [unowned self] alarm in
            self.now.addTimeInterval(3)
            self.system.startRinging(alarm.id)
        }
        _ = ring(.low, onFailure: { XCTFail("The alarm is ringing.") })
        await system.settled()
        XCTAssertTrue(system.stopped.isEmpty)
        XCTAssertEqual(Array(system.held.values), [true])
    }

    func testAlarmThatRangAndWasStoppedBeforeIOSAnsweredDoesNotRunTheFailureStep() async {
        system.beforeAnswering = { [unowned self] alarm in
            self.now.addTimeInterval(3)
            self.system.finishRinging(alarm.id)
        }
        _ = ring(.low, onFailure: { XCTFail("The alarm has rung.") })
        await system.settled()
        XCTAssertEqual(system.scheduled.count, 1)
        XCTAssertTrue(system.stopped.isEmpty)
        XCTAssertTrue(system.cancelled.isEmpty)
    }

    func testAlarmRemovedWhileIOSWasRefusingItDoesNotRunItsFailureStep() async {
        system.scheduleError = CocoaError(.featureUnsupported)
        _ = ring(.low, onFailure: { XCTFail("The alarm was no longer wanted.") })
        manager.remove(kind: .low)
        await system.settled()
    }

    // MARK: - Planning ahead

    func testPlanIsSetForTheMomentAskedAndNeverCloserThanTwoSeconds() async {
        planMissedReading(afterSeconds: 1800)
        await system.settled()
        planMissedReading(afterSeconds: 0)
        await system.settled()
        XCTAssertEqual(system.scheduled.map(\.fireDate), [now.addingTimeInterval(1800), now.addingTimeInterval(2)])
        XCTAssertEqual(system.scheduled.map(\.kind), [.missedreading, .missedreading])
        XCTAssertEqual(system.scheduled.map(\.soundFileName), [nil, nil])
    }

    func testPlanningAgainReplacesTheAlarmPlannedBefore() async {
        planMissedReading()
        await system.settled()
        planMissedReading()
        await system.settled()
        XCTAssertEqual(system.scheduled.count, 2)
        XCTAssertEqual(system.cancelled, Array(system.scheduled.map(\.id).prefix(1)))
        XCTAssertEqual(Array(system.held.keys), Array(system.scheduled.map(\.id).dropFirst()))
    }

    func testPlanWithoutPermissionSetsNothing() async {
        system.authorized = false
        planMissedReading()
        await system.settled()
        XCTAssertTrue(system.scheduled.isEmpty)
    }

    func testAlarmRemovedWhileIOSWasSettingItIsTakenAway() async {
        planMissedReading()
        manager.remove(kind: .missedreading)
        await system.settled()
        XCTAssertEqual(system.scheduled.count, 1)
        XCTAssertEqual(system.cancelled, system.scheduled.map(\.id))
        XCTAssertTrue(system.held.isEmpty)
    }

    func testPlannedAlarmCanBeRemovedAfterARestart() async throws {
        planMissedReading()
        await system.settled()
        let restarted = AppleAlarmManager(system: system, userDefaults: defaults)
        restarted.remove(kind: .missedreading)
        XCTAssertEqual(system.cancelled, [try XCTUnwrap(system.identifier(of: .missedreading))])
    }

    // MARK: - Silencing and removing

    func testSilenceStopsARingingAlarmAndLeavesAPlannedOne() async throws {
        _ = ring(.high)
        planMissedReading()
        await system.settled()
        let high = try XCTUnwrap(system.identifier(of: .high))
        let missedReading = try XCTUnwrap(system.identifier(of: .missedreading))
        system.startRinging(high)
        manager.silence(kind: .missedreading)
        XCTAssertTrue(system.stopped.isEmpty)
        manager.silence(kind: .high)
        XCTAssertEqual(system.stopped, [high])
        XCTAssertTrue(system.cancelled.isEmpty)
        XCTAssertEqual(Array(system.held.keys), [missedReading])
    }

    func testSilencingEveryKindStopsEachRingingAlarmAndLeavesPlannedOnes() async throws {
        _ = ring(.high)
        _ = ring(.notlooping)
        planMissedReading()
        await system.settled()
        let high = try XCTUnwrap(system.identifier(of: .high))
        let notLooping = try XCTUnwrap(system.identifier(of: .notlooping))
        system.startRinging(high)
        system.startRinging(notLooping)
        manager.silence()
        XCTAssertEqual(Set(system.stopped), [high, notLooping])
        XCTAssertTrue(system.cancelled.isEmpty)
        XCTAssertEqual(Array(system.held.keys), [try XCTUnwrap(system.identifier(of: .missedreading))])
    }

    func testRemoveCancelsAPlannedAlarmAndStopsARingingOne() async throws {
        planMissedReading()
        await system.settled()
        let planned = try XCTUnwrap(system.identifier(of: .missedreading))
        manager.remove(kind: .missedreading)
        XCTAssertEqual(system.cancelled, [planned])
        planMissedReading()
        await system.settled()
        let ringing = try XCTUnwrap(system.identifier(of: .missedreading))
        system.startRinging(ringing)
        manager.remove(kind: .missedreading)
        XCTAssertEqual(system.stopped, [ringing])
        XCTAssertTrue(system.held.isEmpty)
    }

    // MARK: - The alarm's buttons

    func testStopReachesTheHandlerOnceForTheAlarmHeld() async throws {
        recordPresses()
        _ = ring(.high)
        await system.settled()
        let high = try XCTUnwrap(system.identifier(of: .high))
        manager.buttonPressed(.stop, kind: .high, id: high)
        manager.buttonPressed(.stop, kind: .high, id: high)
        XCTAssertEqual(presses.map(\.button), [.stop])
        XCTAssertEqual(presses.map(\.kind), [.high])
    }

    func testStopForAnAlarmAlreadyTakenAwayIsIgnored() async throws {
        recordPresses()
        _ = ring(.high)
        await system.settled()
        let high = try XCTUnwrap(system.identifier(of: .high))
        system.startRinging(high)
        manager.silence(kind: .high)
        manager.buttonPressed(.stop, kind: .high, id: high)
        XCTAssertTrue(presses.isEmpty)
    }

    func testSnoozeStopsItsAlarmAndReachesTheHandler() async throws {
        recordPresses()
        _ = ring(.high)
        await system.settled()
        let high = try XCTUnwrap(system.identifier(of: .high))
        system.startRinging(high)
        manager.buttonPressed(.snooze, kind: .high, id: high)
        XCTAssertEqual(system.stopped, [high])
        XCTAssertEqual(presses.map(\.button), [.snooze])
        XCTAssertEqual(presses.map(\.kind), [.high])
    }

    func testPressesMadeBeforeAHandlerIsSetAreKeptForIt() async throws {
        _ = ring(.high)
        await system.settled()
        manager.buttonPressed(.snooze, kind: .high, id: try XCTUnwrap(system.identifier(of: .high)))
        XCTAssertTrue(presses.isEmpty)
        recordPresses()
        XCTAssertEqual(presses.map(\.button), [.snooze])
        XCTAssertEqual(presses.map(\.kind), [.high])
    }

    // MARK: - The switch

    func testTurningOnAsksIOSAndStaysOnWhenAlarmsAreAllowed() async {
        system.authorized = false
        await manager.setEnabled(true)
        XCTAssertTrue(defaults.appleAlarmsEnabled)
    }

    func testTurningOnGoesBackOffWhenIOSRefuses() async {
        system.authorized = false
        system.grantsAuthorization = false
        await manager.setEnabled(true)
        XCTAssertFalse(defaults.appleAlarmsEnabled)
    }

    func testTurningOffRemovesEveryAlarmHeld() async throws {
        await manager.setEnabled(true)
        _ = ring(.high)
        planMissedReading()
        await system.settled()
        let high = try XCTUnwrap(system.identifier(of: .high))
        let missedReading = try XCTUnwrap(system.identifier(of: .missedreading))
        system.startRinging(high)
        await manager.setEnabled(false)
        XCTAssertFalse(defaults.appleAlarmsEnabled)
        XCTAssertEqual(system.stopped, [high])
        XCTAssertEqual(system.cancelled, [missedReading])
        XCTAssertTrue(system.held.isEmpty)
        XCTAssertNil(defaults.object(forKey: AppleAlarmManager.identifiersKey))
    }

    func testAppleAlarmSettingsStayOutOfABackup() {
        XCTAssertFalse(BackupService.isPortableSetting(UserDefaults.Key.appleAlarmsEnabled.rawValue))
        XCTAssertFalse(BackupService.isPortableSetting(AppleAlarmManager.identifiersKey))
    }

    func testAppleAlarmsSwitchIsOfferedWhereAppleAlarmsExist() {
        setAppleAlarms(true)
        let row = SettingsViewAlertSettingsViewModel(rowGroup: .alerts).settingsRows(sectionID: 0).first { $0.id == "alerts.appleAlarms" }
        XCTAssertEqual(row?.title, Texts_SettingsView.appleAlarms)
        XCTAssertEqual(row?.isVisible, AppleAlarmManager.isAvailable)
        guard case let .toggle(isOn, _, _)? = row?.control else {
            return XCTFail("Apple Alarms should be a switch.")
        }
        XCTAssertTrue(isOn())
    }

    func testAlarmSoundSettingsFollowLargeSnoozeScreenUnderAlarmsWithTheirExplanation() {
        let alarms = SettingsViewAlertSettingsViewModel(rowGroup: .alerts)
        XCTAssertEqual(alarms.settingsRows(sectionID: 0).map(\.id), ["alerts.alerts", "alerts.preferLargeSnoozeScreen", "alerts.alarmMinimumVolume", "alerts.appleAlarms"])
        XCTAssertEqual(Texts_SettingsView.appleAlarmsFooter, "Apple Alarms apply to alarms with Override Mute active.")
        let appleAlarmsFooter = AppleAlarmManager.isAvailable ? "\n\n" + Texts_SettingsView.appleAlarmsFooter : ""
        XCTAssertEqual(alarms.settingsSectionFooter(), Texts_SettingsView.alertsSectionFooter + appleAlarmsFooter)
        let volumeTests = SettingsViewAlertSettingsViewModel(rowGroup: .volumeTests)
        XCTAssertEqual(volumeTests.settingsRows(sectionID: 0).map(\.id), ["alerts.volumeTestiOSSound", "alerts.volumeTestSoundPlayer"])
        XCTAssertNil(volumeTests.settingsSectionFooter())
    }
}
